# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.OutboundReferences do
  @moduledoc false

  use Spark.Dsl.Verifier

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshHooks.Changes.Publish
  alias AshHooks.PayloadCustody.Verifier, as: PayloadCustody
  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  @uuid_storage :uuid

  @impl true
  def verify(dsl_state) do
    verify_subscription(dsl_state)
    verify_outbound_declarations(dsl_state)
    verify_publish_changes(dsl_state)
    :ok
  end

  defp verify_publish_changes(state) do
    owner = Verifier.get_persisted(state, :module)
    layer = Verifier.get_persisted(state, :data_layer)

    for action <- Verifier.get_entities(state, [:actions]),
        %{change: {Publish, opts}} <- Map.get(action, :changes, []) do
      outbox = publish_outbox!(opts, owner, action.name)
      Code.ensure_compiled!(outbox)
      verify_publish_custody!(state, outbox, owner, action.name)
      outbox_layer = Ash.DataLayer.data_layer(outbox)

      owner_repo =
        case layer do
          AshPostgres.DataLayer -> Extension.get_opt(state, [:postgres], :repo)
          AshSqlite.DataLayer -> Extension.get_opt(state, [:sqlite], :repo)
          _other -> nil
        end

      if layer != outbox_layer or not transactional_repo?(layer, owner_repo) or
           not Ash.DataLayer.can?(:transact, outbox) or not compatible_repo?(owner_repo, outbox) do
        raise DslError,
          module: owner,
          path: [:actions, action.name],
          message:
            "Publish requires the same transactional data layer and write repository as its outbox"
      end
    end
  end

  defp verify_publish_custody!(state, outbox, owner, action) do
    bindings = AshHooks.Outbox.option(outbox, :declarations) || []

    for %AshHooks.Outbound{} = declaration <- Verifier.get_entities(state, [:webhooks]),
        {owner, declaration.name} in bindings do
      PayloadCustody.verify_flow!(owner, [:actions, action], declaration, outbox)
    end
  end

  defp publish_outbox!(opts, owner, action_name) do
    case Publish.validate_options(opts) do
      {:ok, opts} ->
        opts[:outbox]

      {:error, error} ->
        raise DslError,
          module: owner,
          path: [:actions, action_name],
          message: Exception.message(error)
    end
  end

  defp transactional_repo?(AshSqlite.DataLayer, repo) when is_atom(repo),
    do: Code.ensure_loaded?(repo) and repo.write_transactions?()

  defp transactional_repo?(_layer, _repo), do: true

  defp compatible_repo?(nil, _outbox), do: false
  defp compatible_repo?(repo, outbox) when is_atom(repo), do: repo == AshHooks.Phase.repo(outbox)
  defp compatible_repo?(_repo, _outbox), do: true

  defp verify_subscription(dsl_state) do
    case Verifier.get_option(dsl_state, [:subscription], :endpoint_resource, nil) do
      nil ->
        :ok

      endpoint_resource ->
        subscription_resource = Verifier.get_persisted(dsl_state, :module)

        endpoint_key =
          single_uuid_key!(
            endpoint_resource,
            :endpoint,
            subscription_resource,
            [:subscription, :endpoint_resource]
          )

        _subscription_key =
          single_uuid_key!(
            Verifier.get_entities(dsl_state, [:attributes]),
            :subscription,
            subscription_resource,
            [:attributes]
          )

        reference =
          dsl_state
          |> Verifier.get_entities([:attributes])
          |> Enum.find(&(&1.name == :endpoint_id))

        require_compatible_reference!(
          reference,
          endpoint_key,
          :subscription,
          :endpoint_id,
          :endpoint,
          subscription_resource,
          [:subscription, :endpoint_resource]
        )
    end
  end

  defp verify_outbound_declarations(dsl_state) do
    owner = Verifier.get_persisted(dsl_state, :module)

    dsl_state
    |> Verifier.get_entities([:webhooks])
    |> Enum.filter(&is_struct(&1, AshHooks.Outbound))
    |> Enum.each(&verify_outbound_declaration(&1, owner))
  end

  defp verify_outbound_declaration(
         %{subscriptions: subscriptions, deliveries: deliveries} = declaration,
         owner
       ) do
    path = [:webhooks, :outbound, declaration.name]
    verify_outbound_identity!(declaration, owner, path)
    PayloadCustody.verify_flow!(owner, path, declaration)

    if resource?(subscriptions) and resource?(deliveries) do
      endpoint = Extension.get_opt(subscriptions, [:subscription], :endpoint_resource, nil)

      if resource?(endpoint) do
        endpoint_key = single_uuid_key!(endpoint, :endpoint, owner, path)
        subscription_key = single_uuid_key!(subscriptions, :subscription, owner, path)

        require_compatible_reference!(
          ResourceInfo.attribute(subscriptions, :endpoint_id),
          endpoint_key,
          :subscription,
          :endpoint_id,
          :endpoint,
          owner,
          path
        )

        require_compatible_reference!(
          ResourceInfo.attribute(deliveries, :endpoint_id),
          endpoint_key,
          :delivery,
          :endpoint_id,
          :endpoint,
          owner,
          path
        )

        require_compatible_reference!(
          ResourceInfo.attribute(deliveries, :subscription_id),
          subscription_key,
          :delivery,
          :subscription_id,
          :subscription,
          owner,
          path
        )
      end
    end
  end

  defp verify_outbound_identity!(declaration, owner, path) do
    cond do
      declaration.name == :* ->
        raise DslError, module: owner, path: path, message: "outbound event name * is reserved"

      declaration.wire_id == :derived and is_nil(declaration.wildcard) ->
        raise DslError,
          module: owner,
          path: path,
          message: "derived wire IDs require an explicit wildcard policy"

      true ->
        :ok
    end
  end

  defp resource?(resource) when is_atom(resource) do
    Code.ensure_compiled(resource) == {:module, resource} and ResourceInfo.resource?(resource)
  end

  defp single_uuid_key!(resource, role, owner, path) when is_atom(resource) do
    if resource?(resource) do
      keys =
        resource
        |> ResourceInfo.primary_key()
        |> Enum.map(&ResourceInfo.attribute(resource, &1))

      single_uuid_key!(keys, role, owner, path)
    else
      raise key_error(owner, path, role, [])
    end
  end

  defp single_uuid_key!(attributes, role, owner, path) when is_list(attributes) do
    keys = Enum.filter(attributes, & &1.primary_key?)

    case keys do
      [key] ->
        if storage_type(key) == @uuid_storage do
          key
        else
          raise key_error(owner, path, role, keys)
        end

      _ ->
        raise key_error(owner, path, role, keys)
    end
  end

  defp require_compatible_reference!(
         reference,
         key,
         reference_role,
         reference_name,
         key_role,
         owner,
         path
       ) do
    if reference && storage_type(reference) == storage_type(key) do
      :ok
    else
      actual = if reference, do: inspect(storage_type(reference)), else: "missing"

      raise DslError,
        module: owner,
        path: path,
        message:
          "#{reference_role} reference #{inspect(reference_name)} has storage type #{actual}; " <>
            "it must match the #{key_role} primary key #{inspect(key.name)} storage type " <>
            "#{inspect(storage_type(key))}. Redeclare #{inspect(reference_name)} with a " <>
            "compatible Ash type or restore the injected UUID reference."
    end
  end

  defp key_error(owner, path, role, keys) do
    descriptions = Enum.map(keys, &{&1.name, storage_type(&1)})

    DslError.exception(
      module: owner,
      path: path,
      message:
        "#{role} resource must declare exactly one UUID-storage-compatible primary key " <>
          "because outbound reference fields store one UUID scalar; found #{inspect(descriptions)}. " <>
          "Use one :uuid or :uuid_v7 primary key under any name. Composite and non-UUID keys " <>
          "cannot be represented by the outbound reference columns."
    )
  end

  defp storage_type(attribute),
    do: Ash.Type.storage_type(attribute.type, attribute.constraints)
end
