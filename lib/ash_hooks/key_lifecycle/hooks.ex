# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyLifecycle.Hooks do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias AshHooks.{Custody, KeyLifecycle, PrimaryKey}
  alias AshHooks.Endpoint.SecretRef
  alias AshHooks.KeyRegistry.Storage
  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  @operations [
    :create_with_key,
    :create_source,
    :roll_secret,
    :reissue_secret,
    :recover_secret,
    :enable_native_signing,
    :disable_native_signing,
    :adopt_keys,
    :schedule_previous_retirement,
    :expire_previous_secret
  ]

  def section do
    %Spark.Dsl.Section{
      name: :key_lifecycle,
      describe: "Host actions that run inside caller-initiated key lifecycle transactions.",
      schema: [
        before_attach: [
          type: :atom,
          doc: "Generic action on this resource. Runs before the owner is locked or written."
        ],
        after_attach: [
          type: :atom,
          doc: "Generic action on this resource. Runs after the owner and registry writes."
        ]
      ]
    }
  end

  @impl true
  def verify(state) do
    resource = Verifier.get_persisted(state, :module)

    Enum.reduce_while([:before_attach, :after_attach], :ok, fn hook, :ok ->
      case action(state, hook) do
        nil -> {:cont, :ok}
        name -> verify_hook(state, resource, hook, name)
      end
    end)
  end

  defp verify_hook(state, resource, hook, name) do
    if Storage.supported?(state) and valid_action?(Info.action(state, name), hook, resource) do
      {:cont, :ok}
    else
      {:halt,
       {:error,
        DslError.exception(
          module: resource,
          path: [:key_lifecycle, hook],
          message:
            "requires a generic action on this resource with the key lifecycle arguments " <>
              "and transactional PostgreSQL or SQLite storage"
        )}}
    end
  end

  defp valid_action?(%{type: :action, arguments: arguments}, hook, resource) do
    required = %{
      operation: {Ash.Type.Atom, false},
      tenant: {Ash.Type.String, true},
      identity: {Ash.Type.Map, true},
      context: {Ash.Type.Map, false}
    }

    required =
      if hook == :after_attach do
        Map.merge(required, %{record: {Ash.Type.Struct, false}, facts: {Ash.Type.Map, false}})
      else
        required
      end

    length(arguments) == map_size(required) and
      Enum.all?(arguments, fn argument ->
        argument.public? and
          required[argument.name] == {argument.type, argument.allow_nil?} and
          valid_constraints?(argument, resource)
      end)
  end

  defp valid_action?(_action, _hook, _resource), do: false

  defp valid_constraints?(%{name: :operation, constraints: constraints}, _resource),
    do: Enum.sort(constraints[:one_of] || []) == Enum.sort(@operations)

  defp valid_constraints?(%{name: :record, constraints: constraints}, resource),
    do: constraints[:instance_of] == resource

  defp valid_constraints?(_argument, _resource), do: true

  def action(resource, name), do: Extension.get_opt(resource, [:key_lifecycle], name)
  def configured?(resource),
    do: action(resource, :before_attach) || action(resource, :after_attach)

  def before(resource, owner, operation, opts),
    do: run(resource, :before_attach, owner, operation, opts, %{})

  def after_write(resource, owner, operation, record, retired, opts) do
    case action(resource, :after_attach) do
      nil ->
        :ok

      name ->
        arguments = after_arguments(record, retired, operation, opts)
        invoke(resource, name, owner, operation, opts, arguments)
    end
  end

  defp after_arguments(record, retired, operation, opts) do
    fields = KeyLifecycle.fields(Keyword.get(opts, :slot, :standard), record.__struct__)
    record = hide_malformed_refs(record)

    facts = %{
      operation: operation,
      current_ref: Map.get(record, fields.ref),
      current_kind: Map.get(record, fields.kind),
      previous_ref: Map.get(record, fields.previous_ref),
      previous_expires_at: Map.get(record, fields.retired_at),
      retired_refs: Enum.filter(retired, &safe_ref?/1)
    }

    %{record: record, facts: facts}
  end

  defp hide_malformed_refs(record) do
    Enum.reduce([:standard, :legacy], record, fn slot, row ->
      fields = KeyLifecycle.fields(slot)

      Enum.reduce([fields.ref, fields.previous_ref], row, fn field, row ->
        ref = Map.get(row, field)
        if is_nil(ref) or safe_ref?(ref), do: row, else: Map.put(row, field, nil)
      end)
    end)
  end

  defp safe_ref?(ref), do: is_binary(ref) and match?({:ok, _}, SecretRef.cast_input(ref, []))

  defp run(resource, hook, owner, operation, opts, extra) do
    case action(resource, hook) do
      nil -> :ok
      name -> invoke(resource, name, owner, operation, opts, extra)
    end
  end

  defp invoke(resource, name, owner, operation, opts, extra) do
    with {:ok, tenant} <-
           Custody.canonical_tenant(opts[:tenant], resource, Custody.tenant_options(resource)) do
      access = AshHooks.KeyLifecycle.Transaction.access(resource, opts)

      input =
        Map.merge(extra, %{
          operation: operation,
          tenant: tenant,
          identity: if(owner, do: PrimaryKey.map(owner)),
          context: caller_context(opts)
        })

      case resource |> Ash.ActionInput.for_action(name, input, access) |> Ash.run_action() do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, error} -> {:error, error}
      end
    end
  end

  defp caller_context(opts) do
    case opts[:scope] && Ash.Scope.ToOpts.get_context(opts[:scope]) do
      {:ok, scope_context} ->
        Ash.Helpers.deep_merge_maps(scope_context || %{}, opts[:context] || %{})

      _ ->
        opts[:context] || %{}
    end
  end
end
