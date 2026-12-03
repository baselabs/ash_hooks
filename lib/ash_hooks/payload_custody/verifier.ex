# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.PayloadCustody.Verifier do
  @moduledoc false

  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias AshHooks.Custody
  alias AshHooks.PayloadCustody.Storage
  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  @ledgers [
    {AshHooks.OutboundOutbox, :outbox, :outbox, :publish},
    {AshHooks.OutboundEvent, :outbound_event, :event_log, :record},
    {AshHooks.OutboundDelivery, :outbound_delivery, :delivery, :dispatch}
  ]

  @options Spark.Options.new!(
             scope: [type: :string],
             custody_tenant_key: [type: :mfa]
           )

  @impl true
  def verify(state) do
    resource = Verifier.get_persisted(state, :module)

    for {extension, section, kind, action} <- @ledgers,
        extension in Spark.extensions(state),
        config = Storage.config(state, kind) do
      verify_ledger!(resource, state, section, kind, action, config)
    end

    :ok
  end

  def verify_flow!(owner, path, declaration, outbox \\ nil) do
    ledgers = [
      {declaration.deliveries, :delivery},
      {declaration.events, :event_log},
      {outbox, :outbox}
    ]

    configs =
      for {resource, kind} <- ledgers,
          not is_nil(resource),
          Code.ensure_compiled(resource) == {:module, resource} do
        case Storage.config(resource, kind) do
          nil -> nil
          {module, opts} -> {module, Map.new(opts)}
        end
      end

    if length(Enum.uniq(configs)) > 1 do
      refuse!(owner, path, "outbound ledgers must agree on payload_custody")
    end
  end

  defp verify_ledger!(resource, state, section, kind, action, {module, opts}) do
    path = [section, :payload_custody]

    with {:ok, opts} <- Spark.Options.validate(opts, @options),
         true <- callbacks?(module),
         true <- valid_scope_key?(opts[:scope]),
         true <- Ash.DataLayer.can?(:transact, resource),
         true <- Custody.tenant_type_supported?(state, opts),
         true <- client_identity?(resource, state, action),
         true <- valid_fields?(resource, state, kind) do
      :ok
    else
      _invalid ->
        refuse!(
          resource,
          path,
          "payload_custody requires a transactional ledger, client-side primary key, " <>
            "canonical tenant, bounded custody fields, and a host implementing store/2, fetch/2, " <>
            "and delete/2"
        )
    end
  end

  defp callbacks?(module) do
    Code.ensure_compiled(module) == {:module, module} and
      Enum.all?([store: 2, fetch: 2, delete: 2], fn {name, arity} ->
        function_exported?(module, name, arity)
      end)
  end

  defp valid_scope_key?(nil), do: true
  defp valid_scope_key?(key), do: match?({:ok, _}, Storage.validate_scope(key))

  defp client_identity?(resource, state, action) do
    %{accept: accepted} = Info.action(resource, action)
    tenant = Verifier.get_option(state, [:multitenancy], :attribute)

    resource
    |> Info.primary_key()
    |> Enum.map(&Info.attribute(resource, &1))
    |> Enum.all?(fn %{name: name, default: default} ->
      not is_nil(default) or name == tenant or name in accepted
    end)
  end

  defp valid_fields?(resource, state, kind) do
    body =
      if kind == :delivery,
        do: Extension.get_opt(state, [:outbound_delivery], :payload_attribute, :payload),
        else: :payload

    is_nil(Info.attribute(resource, body)) and
      Enum.all?(Storage.attributes(Storage.config(state, kind), body), fn {name, type, opts} ->
        actual = Info.attribute(resource, name)
        native = Ash.Type.get_type(type)
        {:ok, constraints} = Ash.Type.init(native, opts[:constraints])
        {:ok, actual_constraints} = Ash.Type.init(actual.type, actual.constraints)

        actual.type == native and actual_constraints == constraints and not actual.writable? and
          is_nil(actual.default) and not actual.primary_key?
      end)
  end

  defp refuse!(owner, path, message),
    do: raise(DslError, module: owner, path: path, message: message)
end
