# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyLifecycle do
  @moduledoc false

  alias Ash.Resource.Info, as: ResourceInfo
  alias Spark.Dsl.Extension

  require Ash.Query
  require Ash.Expr

  alias AshHooks.Errors.Invalid.RolledUnderneath
  alias AshHooks.Errors.Unknown.UnknownError
  alias AshHooks.KeyLifecycle.{Hooks, Transaction}
  alias AshHooks.KeyRegistry.{Storage, Transitions}
  alias AshHooks.{Keys, PrimaryKey, Tenancy}

  def fields(:standard) do
    %{
      ref: :secret_ref,
      kind: :secret_kind,
      previous_kind: :previous_secret_kind,
      created_at: :secret_created_at,
      first_used_at: :secret_first_used_at,
      previous_ref: :previous_secret_ref,
      previous_created_at: :previous_secret_created_at,
      previous_first_used_at: :previous_secret_first_used_at,
      retired_at: :previous_secret_retired_at,
      roll: :roll_secret,
      retire: :retire_previous_secret,
      schedule: :schedule_previous_retirement,
      mark_current: :mark_current_secret_used,
      mark_previous: :mark_previous_secret_used,
      option: :key_lifecycle
    }
  end

  def fields(:legacy) do
    %{
      ref: :legacy_secret_ref,
      kind: :legacy_secret_kind,
      previous_kind: :legacy_previous_secret_kind,
      created_at: :legacy_secret_created_at,
      first_used_at: :legacy_secret_first_used_at,
      previous_ref: :legacy_previous_secret_ref,
      previous_created_at: :legacy_previous_secret_created_at,
      previous_first_used_at: :legacy_previous_secret_first_used_at,
      retired_at: :legacy_previous_secret_retired_at,
      roll: :roll_legacy_secret,
      retire: :retire_legacy_previous_secret,
      schedule: :schedule_legacy_previous_retirement,
      mark_current: :mark_legacy_current_secret_used,
      mark_previous: :mark_legacy_previous_secret_used,
      option: :legacy_key_lifecycle
    }
  end

  def fields(slot, resource) do
    fields = fields(slot)

    if Storage.section(resource) == :inbound_source,
      do: %{fields | retire: :expire_previous_secret},
      else: fields
  end

  @spec roll_secret(struct(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), binary()} | {:error, term()}
  def roll_secret(endpoint, opts) do
    resource = endpoint.__struct__

    with {:ok, opts} <- Transaction.options(resource, opts) do
      if Keyword.has_key?(opts, :material) or Keyword.has_key?(opts, :generate) or
           (Storage.custodian(resource) && not Keyword.has_key?(opts, :new_secret_ref)),
         do: Keys.roll(endpoint, opts),
         else: roll_reference(endpoint, Keyword.delete(opts, :new_secret_kind))
    end
  end

  defp roll_reference(endpoint, opts) do
    resource = endpoint.__struct__

    if Storage.custodian(resource) &&
         is_nil(Extension.get_opt(resource, [:endpoint], :secret_resolver)) do
      {:error, :secret_resolver_required}
    else
      with :ok <- validate_roll(resource, opts) do
        Transaction.run(endpoint, :roll_secret, opts, nil, fn ->
          roll_in_transaction(endpoint, opts)
        end)
      end
    end
  end

  def validate_roll(resource, opts) do
    fields = fields(Keyword.get(opts, :slot, :standard), resource)

    with :ok <- require_lifecycle(resource, fields),
         {:ok, _overlap} <- validate_overlap(resource, opts),
         do: :ok
  end

  def roll_in_transaction(endpoint, opts) do
    resource = endpoint.__struct__
    fields = fields(Keyword.get(opts, :slot, :standard), resource)
    expected = Transaction.expected_ref(endpoint, fields, opts)

    with {:ok, current} <- Transaction.read_owner(endpoint, opts[:tenant], true),
         :ok <- Transaction.check_generation(current, expected, fields),
         {:ok, rolled} <- do_roll_secret(current, opts, fields),
         {:ok, retired} <- retire_displaced(current, fields, opts) do
      {:ok, rolled, retired}
    end
  end

  defp do_roll_secret(endpoint, opts, fields) do
    resource = endpoint.__struct__

    with {:ok, new_ref} <- validate_new_secret_ref(endpoint, opts[:new_secret_ref], fields),
         {:ok, overlap} <- validate_overlap(resource, opts),
         rolled_at = Transitions.now(opts),
         :ok <- overlap_available(endpoint, fields, rolled_at) do
      incumbent = Map.fetch!(endpoint, fields.ref)

      params = %{
        new_secret_ref: new_ref,
        old_ref: incumbent,
        old_created_at: Map.fetch!(endpoint, fields.created_at),
        retired_at: scheduled_retirement(incumbent, rolled_at, overlap),
        rolled_at: rolled_at
      }

      params = roll_kind_argument(params, endpoint, fields, opts)

      current_ref = Ash.Expr.ref(fields.ref)
      previous_ref = Ash.Expr.ref(fields.previous_ref)
      deadline = Ash.Expr.ref(fields.retired_at)

      generation =
        if is_nil(incumbent),
          do: Ash.Expr.expr(is_nil(^current_ref)),
          else: Ash.Expr.expr(^current_ref == ^incumbent)

      result =
        resource
        |> Storage.query()
        |> Ash.Query.do_filter(PrimaryKey.filter(endpoint))
        |> Ash.Query.filter(^generation and (is_nil(^previous_ref) or ^deadline <= ^rolled_at))
        |> atomic_write(fields.roll, params, opts)

      case result do
        %Ash.BulkResult{status: :success, records: [rolled]} ->
          emit_roll(resource, endpoint)
          {:ok, rolled}

        %Ash.BulkResult{status: :success, records: []} ->
          {:error, RolledUnderneath.exception([])}

        %Ash.BulkResult{} = result ->
          bulk_error(result)
      end
    end
  end

  defp overlap_available(endpoint, fields, now) do
    case {Map.fetch!(endpoint, fields.previous_ref), Map.fetch!(endpoint, fields.retired_at)} do
      {nil, _deadline} -> :ok
      {_ref, nil} -> {:error, :previous_secret_undated}
      {_ref, deadline} ->
        if DateTime.compare(deadline, now) == :gt, do: {:error, :overlap_active}, else: :ok
    end
  end

  defp emit_roll(resource, endpoint) do
    if Storage.section(resource) == :endpoint do
      :telemetry.execute(
        [:ash_hooks, :endpoint, :roll],
        %{},
        %{endpoint_id: PrimaryKey.scalar!(endpoint)}
      )
    end
  end

  defp roll_kind_argument(params, endpoint, fields, opts) do
    if Storage.custodian(endpoint.__struct__),
      do:
        Map.merge(params, %{
          old_kind: Map.get(endpoint, fields.kind),
          new_kind: opts[:new_secret_kind]
        }),
      else: params
  end

  # An empty incumbent leaves no previous key, so nothing is scheduled.
  defp scheduled_retirement(nil, _rolled_at, _overlap), do: nil

  defp scheduled_retirement(_incumbent, rolled_at, overlap),
    do: DateTime.add(rolled_at, overlap, :second)

  defp validate_overlap(resource, opts) do
    default = Storage.option(resource, :default_overlap_seconds, 86_400)
    # nil means "not given", as before validation existed.
    overlap =
      case Keyword.get(opts, :overlap_seconds) do
        nil -> default
        given -> given
      end

    max = Storage.option(resource, :max_overlap_seconds)

    cond do
      not is_integer(overlap) or overlap < 0 -> {:error, :invalid_overlap}
      max && overlap > max -> {:error, {:overlap_exceeds_max, max}}
      true -> {:ok, overlap}
    end
  end

  @spec schedule_previous_retirement(struct(), term(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def schedule_previous_retirement(endpoint, at, opts) do
    resource = endpoint.__struct__
    fields = fields(Keyword.get(opts, :slot, :standard), resource)

    with {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_lifecycle(resource, fields),
         :ok <- require_previous_secret(endpoint, fields),
         {:ok, at} <- validate_retirement_time(at, Transitions.now(opts), resource) do
      Transaction.run(endpoint, :schedule_previous_retirement, opts, nil, fn ->
        schedule_in_transaction(endpoint, at, fields, opts)
      end)
    end
  end

  defp schedule_in_transaction(endpoint, at, fields, opts) do
    Storage.query(endpoint.__struct__)
    |> Ash.Query.do_filter(PrimaryKey.filter(endpoint))
    |> Ash.Query.do_filter([{fields.previous_ref, Map.fetch!(endpoint, fields.previous_ref)}])
    |> atomic_write(fields.schedule, %{retired_at: at}, opts)
    |> case do
      %Ash.BulkResult{status: :success, records: [scheduled]} -> {:ok, scheduled, []}
      %Ash.BulkResult{status: :success, records: []} -> {:error, :previous_secret_changed}
      %Ash.BulkResult{} = result -> bulk_error(result)
    end
  end

  defp require_previous_secret(endpoint, fields) do
    if is_nil(Map.fetch!(endpoint, fields.previous_ref)),
      do: {:error, :no_previous_secret},
      else: :ok
  end

  defp validate_retirement_time(%DateTime{} = at, now, resource) do
    at = DateTime.truncate(at, :microsecond)
    max = Storage.option(resource, :max_overlap_seconds)

    cond do
      DateTime.compare(at, now) == :lt ->
        {:error, :retirement_in_past}

      max && DateTime.compare(at, DateTime.add(now, max, :second)) == :gt ->
        {:error, {:overlap_exceeds_max, max}}

      true ->
        {:ok, at}
    end
  end

  defp validate_retirement_time(_at, _now, _resource), do: {:error, :invalid_retirement_time}

  @spec expire_previous_secret(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def expire_previous_secret(endpoint, opts) do
    resource = endpoint.__struct__
    fields = fields(Keyword.get(opts, :slot, :standard), resource)

    with {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_lifecycle(resource, fields) do
      Transaction.run(endpoint, :expire_previous_secret, opts, nil, fn ->
        with {:ok, current} <- Transaction.read_owner(endpoint, opts[:tenant], true) do
          expire_unchanged(current, endpoint, opts, fields)
        end
      end)
    end
  end

  defp expire_unchanged(nil, _endpoint, _opts, _fields),
    do: {:error, :previous_secret_changed}

  defp expire_unchanged(current, endpoint, opts, fields) do
    previous = Map.fetch!(endpoint, fields.previous_ref)

    current_previous = Map.fetch!(current, fields.previous_ref)
    hooked? = Hooks.configured?(endpoint.__struct__)

    cond do
      current_previous == previous and (previous || hooked?) ->
        expire_previous_secret_gated(current, opts, fields)

      current_previous != previous and hooked? ->
        {:error, :previous_secret_changed}

      true ->
        with :ok <- Transaction.authorize_noop(current, fields.retire, %{}, opts),
             do: {:ok, endpoint, []}
    end
  end

  defp expire_previous_secret_gated(endpoint, opts, fields) do
    case Map.fetch!(endpoint, fields.previous_ref) do
      nil ->
        with :ok <- Transaction.authorize_noop(endpoint, fields.retire, %{}, opts),
             do: {:ok, endpoint, []}

      ref ->
        expire_reference(endpoint, ref, opts, fields)
    end
  end

  defp expire_reference(endpoint, ref, opts, fields) do
    result =
      Storage.query(endpoint.__struct__)
      |> Ash.Query.do_filter(PrimaryKey.filter(endpoint))
      |> Ash.Query.do_filter([{fields.previous_ref, ref}])
      |> atomic_write(fields.retire, %{retired_at: Transitions.now(opts)}, opts)

    case result do
      %Ash.BulkResult{status: :success, records: [retired]} ->
        with {:ok, refs} <- retire_displaced(endpoint, fields, opts),
             do: {:ok, retired, refs}

      %Ash.BulkResult{status: :success, records: []} ->
        {:ok, endpoint, []}

      %Ash.BulkResult{} ->
        bulk_error(result)
    end
  end

  @spec expire_previous_secrets(module(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def expire_previous_secrets(resource, opts) do
    fields = fields(Keyword.get(opts, :slot, :standard), resource)
    now = opts |> Keyword.get(:now, DateTime.utc_now()) |> DateTime.truncate(:microsecond)

    with :ok <- require_lifecycle(resource, fields),
         {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      if Storage.custodian(resource) do
        custody_sweep(resource, fields, tenant, now, opts)
      else
        byte_sweep(resource, fields, tenant, now)
      end
    end
  end

  defp byte_sweep(resource, fields, tenant, now) do
    result =
      AshHooks.Phase.bulk(
        resource
        |> Ash.Query.filter(
          not is_nil(^Ash.Expr.ref(fields.previous_ref)) and
            ^Ash.Expr.ref(fields.retired_at) <= ^now
        ),
        tenant,
        &Ash.bulk_update(&1, fields.retire, %{retired_at: now},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: records} -> {:ok, length(records)}
      %Ash.BulkResult{} = result -> {:error, List.first(result.errors || []) || result}
    end
  end

  defp retire_displaced(before, fields, opts) do
    ref = Map.get(before, fields.previous_ref)

    if ref && Map.get(before, fields.previous_kind) do
      retire_if_absent(before, ref, opts)
    else
      {:ok, []}
    end
  end

  defp retire_if_absent(before, ref, opts) do
    with {:ok, persisted} <- Transaction.read_owner(before, opts[:tenant], false) do
      if Transitions.holds_ref?(persisted, ref) do
        {:ok, []}
      else
        case Transitions.retire(before.__struct__, ref, Transitions.now(opts), opts) do
          :ok -> {:ok, [ref]}
          {:error, error} -> Ash.DataLayer.rollback(before.__struct__, error)
        end
      end
    else
      {:error, error} -> Ash.DataLayer.rollback(before.__struct__, error)
    end
  end

  defp custody_sweep(resource, fields, tenant, now, opts) do
    query =
      resource
      |> Storage.owner_query(tenant)
      |> Ash.Query.filter(
        not is_nil(^Ash.Expr.ref(fields.previous_ref)) and
          ^Ash.Expr.ref(fields.retired_at) <= ^now
      )

    with :ok <- Storage.check(Storage.registry(resource), resource),
         {:ok, rows} <-
           AshHooks.Phase.run(query, tenant, &Ash.read(&1, authorize?: false, tenant: tenant)) do
      Enum.reduce_while(rows, {:ok, 0}, &expire_candidate(&1, &2, fields, tenant, now, opts))
    end
  end

  defp expire_candidate(row, {:ok, count}, fields, tenant, now, _opts) do
    resource = row.__struct__
    opts = [tenant: tenant, now: now, authorize?: false]

    result =
      Storage.phase(Storage.registry(resource), resource, tenant, fn ->
        with {:ok, current} <- Transaction.read_owner(row, tenant, true),
             {:ok, updated, _retired} <- expire_if_due(current, opts, fields) do
          {:ok, updated}
        end
      end)

    case result do
      {:ok, updated} ->
        expired? = updated && is_nil(Map.get(updated, fields.previous_ref))
        {:cont, {:ok, count + if(expired?, do: 1, else: 0)}}

      error ->
        {:halt, error}
    end
  end

  defp expire_if_due(nil, _opts, _fields), do: {:ok, nil, []}

  defp expire_if_due(current, opts, fields) do
    at = Map.get(current, fields.retired_at)

    if at && DateTime.compare(at, opts[:now]) != :gt,
      do: expire_previous_secret_gated(current, opts, fields),
      else: {:ok, current, []}
  end

  defp atomic_write(query, action, params, opts) do
    resource = query.resource

    access =
      Transaction.access(resource, opts) ++
        [strategy: [:atomic], return_records?: true, return_errors?: true]

    access =
      if Storage.custodian(resource),
        do: access ++ [read_action: :read_custody_owner, authorize_query?: false],
        else: access

    Ash.bulk_update(query, action, params, access)
  end

  defp bulk_error(result), do: {:error, List.first(result.errors || []) || result}

  defp validate_new_secret_ref(endpoint, ref, fields) do
    cond do
      not (is_binary(ref) and ref != "") ->
        {:error, :new_secret_ref_required}

      ref in [Map.get(endpoint, fields.ref), Map.get(endpoint, fields.previous_ref)] ->
        {:error, :same_reference}

      true ->
        {:ok, ref}
    end
  end

  defp require_lifecycle(resource, fields) do
    if ResourceInfo.attribute(resource, fields.created_at) do
      :ok
    else
      {:error, lifecycle_error(resource, fields)}
    end
  end

  defp lifecycle_error(resource, fields) do
    UnknownError.exception(
      error:
        inspect(resource) <>
          " does not carry the key-lifecycle columns; declare `" <>
          Atom.to_string(fields.option) <> " :on` under `endpoint` and migrate its columns"
    )
  end
end
