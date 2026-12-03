# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.PayloadCustody.Storage do
  @moduledoc false

  use Ash.Resource.Change

  alias Ash.Error.Unknown.UnknownError
  alias Ash.Resource.{Builder, Info}
  alias AshHooks.{Custody, Payload, Phase, PrimaryKey}
  alias Spark.Dsl.Extension

  @kinds [outbox: :outbox, event_log: :outbound_event, delivery: :outbound_delivery]
  @ref_limit 255
  @scope_limit 255

  # Transformers and verifiers pass DSL state. At runtime, leave non-resource
  # modules to the caller's per-endpoint containment.
  def config(resource_or_state, kind) do
    if is_map(resource_or_state) or Info.resource?(resource_or_state),
      do: Extension.get_opt(resource_or_state, [Keyword.fetch!(@kinds, kind)], :payload_custody)
  end

  def attributes(nil, name), do: [{name, :binary, [allow_nil?: false]}]

  def attributes({_module, opts}, _name) do
    [
      {:payload_ref, :string, field(false, string_constraints(@ref_limit))},
      {:payload_sha256, :string, field(false, min_length: 64, max_length: 64, trim?: false)},
      {:payload_size, :integer, field(false, min: 1, max: Payload.max_bytes())},
      {:payload_scope, :string, field(is_nil(opts[:scope]), string_constraints(@scope_limit))}
    ]
  end

  defp field(nullable?, constraints),
    do: [allow_nil?: nullable?, writable?: false, constraints: constraints]

  defp string_constraints(limit),
    do: [min_length: 1, max_length: limit, length_count: :bytes, trim?: false, allow_empty?: true]

  def action_inputs(nil, name, _kind), do: [accept: [name]]

  def action_inputs({_module, opts}, _name, kind) do
    {:ok, body} =
      Builder.build_action_argument(:payload, :binary, allow_nil?: false, sensitive?: true)

    arguments =
      if kind != :outbox and opts[:scope] do
        {:ok, scope} =
          Builder.build_action_argument(:payload_scope, :string,
            allow_nil?: false,
            constraints: string_constraints(@scope_limit)
          )

        [body, scope]
      else
        [body]
      end

    [accept: [], arguments: arguments]
  end

  def input(resource, kind, bytes, scope) do
    case config(resource, kind) do
      nil ->
        %{body_attribute(resource, kind) => bytes}

      {_module, opts} ->
        if opts[:scope], do: %{payload: bytes, payload_scope: scope}, else: %{payload: bytes}
    end
  end

  def scope({_module, opts}, metadata) do
    case opts[:scope] do
      nil -> {:ok, nil}
      key -> validate_scope(Map.get(metadata, key))
    end
  end

  def scope(nil, _metadata), do: {:ok, nil}

  def validate_scope(value) do
    if bounded_text?(value, @scope_limit),
      do: {:ok, value},
      else: {:error, :invalid_payload_scope}
  end

  defp body_attribute(resource, :delivery), do: AshHooks.Info.payload_attribute(resource)
  defp body_attribute(_resource, _kind), do: :payload

  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  def equal?(row, bytes) do
    case config(row.__struct__, :outbox) do
      nil ->
        row.payload == bytes

      {_module, _opts} ->
        row.payload_size == byte_size(bytes) and row.payload_sha256 == digest(bytes)
    end
  end

  def fetch(%resource{} = row, kind, tenant), do: fetch(config(resource, kind), row, kind, tenant)

  defp fetch(nil, %resource{} = row, kind, _tenant),
    do: {:ok, Map.fetch!(row, body_attribute(resource, kind))}

  defp fetch({module, opts}, %resource{} = row, kind, tenant) do
    with {:ok, context} <-
           context(resource, kind, tenant, PrimaryKey.map(row), row.payload_scope, opts) do
      fetch_verified(module, row, context)
    end
  end

  defp fetch_verified(module, row, context) do
    case invoke(module, :fetch, [row.payload_ref, context]) do
      {:ok, bytes} when is_binary(bytes) ->
        if byte_size(bytes) == row.payload_size and digest(bytes) == row.payload_sha256,
          do: {:ok, bytes},
          else: {:error, :payload_custody_mismatch}

      {:error, :not_found} ->
        {:error, :payload_custody_missing}

      _unavailable ->
        {:error, :payload_custody_unavailable}
    end
  end

  def store(changeset, kind, bytes, {module, opts} = config) do
    resource = changeset.resource

    with true <- Ash.DataLayer.in_transaction?(resource),
         {:ok, scope} <- create_scope(changeset, kind, config),
         {:ok, key} <- changeset_key(changeset),
         {:ok, context} <- context(resource, kind, changeset.tenant, key, scope, opts),
         {:ok, ref} <- invoke(module, :store, [bytes, context]),
         true <- bounded_text?(ref, @ref_limit) do
      changeset
      |> Ash.Changeset.force_change_attributes(
        payload_ref: ref,
        payload_sha256: digest(bytes),
        payload_size: byte_size(bytes),
        payload_scope: scope
      )
      |> Ash.Changeset.after_action(fn _changeset, row ->
        release_if_unused(row, module, ref, context)
      end)
    else
      {:error, :invalid_payload_scope} = error -> error
      _unavailable -> {:error, :payload_custody_unavailable}
    end
  end

  # A no-touch upsert can return the row written by another caller.
  defp release_if_unused(%{payload_ref: ref} = row, _module, ref, _context), do: {:ok, row}

  defp release_if_unused(row, module, ref, context) do
    case delete(module, [ref], %{context | id: [context.id]}) do
      :ok -> {:ok, row}
      {:error, reason} -> Phase.rollback(row.__struct__, reason)
    end
  end

  defp create_scope(changeset, :outbox, config),
    do: scope(config, Ash.Changeset.get_attribute(changeset, :metadata))

  defp create_scope(changeset, _kind, {_module, opts}) do
    if opts[:scope],
      do: validate_scope(Ash.Changeset.get_argument(changeset, :payload_scope)),
      else: {:ok, nil}
  end

  defp changeset_key(changeset) do
    key =
      Map.new(Info.primary_key(changeset.resource), fn name ->
        {name, Ash.Changeset.get_attribute(changeset, name)}
      end)

    if Enum.any?(key, fn {_name, value} -> is_nil(value) end),
      do: {:error, :missing_payload_custody_identity},
      else: {:ok, key}
  end

  def prune_changes(state, kind) do
    if config(state, kind) do
      {:ok, change} = Builder.build_action_change({__MODULE__, kind: kind})
      [change]
    else
      []
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, row ->
      case delete_pruned(changeset, opts[:kind], changeset.tenant, [row]) do
        :ok -> {:ok, row}
        {:error, reason} -> {:error, prune_error(reason)}
      end
    end)
  end

  @impl true
  def atomic(_changeset, _opts, _context), do: :ok

  @impl true
  def after_batch([], _opts, _context), do: :ok

  def after_batch([{changeset, _row} | _] = batch, opts, context) do
    rows = Enum.map(batch, &elem(&1, 1))

    case delete_pruned(changeset, opts[:kind], context.tenant, rows) do
      :ok -> :ok
      {:error, reason} -> [{:error, prune_error(reason)}]
    end
  end

  def prune(query, kind, tenant, after_destroy \\ fn _rows -> :ok end) do
    if config(query.resource, kind) do
      prune_custody(query, tenant, after_destroy)
    else
      with {:ok, rows} <- destroy(query, tenant, []),
           :ok <- after_destroy.(rows) do
        {:ok, rows}
      end
    end
  end

  defp destroy(query, tenant, opts) do
    case Phase.bulk(query, tenant, fn query ->
           Ash.bulk_destroy(
             query,
             :prune,
             %{},
             [
               authorize?: false,
               return_records?: true,
               return_errors?: true,
               strategy: [:atomic],
               tenant: tenant
             ] ++ opts
           )
         end) do
      %Ash.BulkResult{status: :success, records: rows} -> {:ok, rows}
      %Ash.BulkResult{} = failure -> {:error, List.first(failure.errors || []) || failure}
    end
  end

  defp prune_custody(query, tenant, after_destroy) do
    resource = query.resource

    Phase.run(resource, tenant, fn ->
      # The outer phase rolls back the action and history together. Pass the
      # existing history cleanup into the action so it runs before custody deletion.
      case destroy(query, tenant,
             context: %{ash_hooks_prune_history: after_destroy},
             rollback_on_error?: false
           ) do
        {:ok, _rows} = result -> result
        {:error, reason} -> Phase.rollback(resource, prune_reason(reason))
      end
    end)
  end

  defp delete_pruned(changeset, kind, tenant, rows) do
    resource = changeset.resource
    {module, opts} = config(resource, kind)
    after_destroy = Map.get(changeset.context, :ash_hooks_prune_history, fn _rows -> :ok end)

    with {:ok, canonical} <- Custody.canonical_tenant(tenant, resource, opts),
         :ok <- after_destroy.(rows) do
      delete_groups(module, kind, canonical, rows)
    end
  end

  defp prune_error(reason), do: UnknownError.exception(field: __MODULE__, value: reason)

  defp prune_reason(%Ash.Error.Unknown{errors: [error]}), do: prune_reason(error)
  defp prune_reason(%UnknownError{field: __MODULE__, value: reason}), do: reason
  defp prune_reason(error), do: error

  defp delete_groups(module, kind, tenant, rows) do
    rows
    |> Enum.group_by(& &1.payload_scope)
    |> Enum.reduce_while(:ok, fn {scope, group}, :ok ->
      context = %{
        kind: kind,
        tenant: tenant,
        id: Enum.map(group, &PrimaryKey.map/1),
        scope: scope
      }

      case delete(module, Enum.map(group, & &1.payload_ref), context) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp delete(module, refs, context) do
    if invoke(module, :delete, [refs, context]) == :ok,
      do: :ok,
      else: {:error, :payload_custody_unavailable}
  end

  defp context(resource, kind, tenant, id, scope, opts) do
    with {:ok, canonical} <- Custody.canonical_tenant(tenant, resource, opts) do
      {:ok, %{tenant: canonical, kind: kind, id: id, scope: scope}}
    end
  end

  defp bounded_text?(value, limit),
    do:
      is_binary(value) and byte_size(value) in 1..limit and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp invoke(module, callback, args) do
    apply(module, callback, args)
  rescue
    _error -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end
end
