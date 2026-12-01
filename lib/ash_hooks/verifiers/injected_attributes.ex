# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.InjectedAttributes do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Ash.Resource.Builder
  alias Ash.Type.NewType
  alias AshHooks.Endpoint.Url
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @families [
    {AshHooks.Subscription, :subscription,
     AshHooks.Subscription.Transformers.AddSubscriptionFields},
    {AshHooks.Endpoint, :endpoint, AshHooks.Endpoint.Transformers.AddEndpointFields},
    {AshHooks.OutboundDelivery, :outbound_delivery,
     AshHooks.OutboundDelivery.Transformers.AddDeliveryFields},
    {AshHooks.OutboundAttempt, :outbound_attempt,
     AshHooks.OutboundAttempt.Transformers.AddAttemptFields},
    {AshHooks.OutboundEvent, :outbound_event, AshHooks.OutboundEvent.Transformers.AddEventFields},
    {AshHooks.InboundDelivery, :inbound_delivery,
     AshHooks.InboundDelivery.Transformers.AddLedgerFields},
    {AshHooks.InboundSource, :inbound_source,
     AshHooks.InboundSource.Transformers.AddSourceFields},
    {AshHooks.KeyRegistry, :key_registry, AshHooks.KeyRegistry.Transformers.AddRegistry},
    {AshHooks.OutboundOutbox, :outbox, AshHooks.OutboundOutbox.Transformers.AddOutbox}
  ]

  def verify(state) do
    for {extension, section, transformer} <- @families,
        extension in Spark.extensions(state) do
      verify_attributes!(state, section, transformer.attributes_spec(state))
    end

    :ok
  end

  def verify_attributes!(state, section, specs) do
    for {name, type, opts} <- specs do
      {:ok, expected} = Builder.build_attribute(name, type, opts)
      actual = Enum.find(Verifier.get_entities(state, [:attributes]), &(&1.name == name))
      verify_attribute!(state, section, actual, expected)
    end

    :ok
  end

  defp verify_attribute!(state, section, actual, expected) do
    nullable = nullability(section, expected)

    unless accepted_type?(section, actual, expected) and
             (nullable == :either or actual.allow_nil? == (nullable == :nullable)) and
             accepted_constraints?(section, actual, expected) do
      raise DslError,
        module: Verifier.get_persisted(state, :module),
        path: [section, :attributes, actual.name],
        message:
          "attribute #{inspect(actual.name)} declares #{inspect(actual.type)}, " <>
            "allow_nil?: #{inspect(actual.allow_nil?)}, constraints: #{inspect(actual.constraints)}; " <>
            "must match accepted shapes: #{accepted_types(section, expected)}; #{inspect(nullable)} nullability"
    end

    verify_storage!(state, section, actual)
  end

  defp verify_storage!(state, :subscription, %{name: :event_types} = attribute) do
    if Verifier.get_persisted(state, :data_layer) == AshSqlite.DataLayer and
         type_matches?(attribute.type, {:array, Ash.Type.Term}) do
      raise DslError,
        module: Verifier.get_persisted(state, :module),
        path: [:subscription, :attributes, :event_types],
        message:
          "attribute :event_types declares #{inspect(attribute.type)}, " <>
            "allow_nil?: #{inspect(attribute.allow_nil?)}; Term storage uses " <>
            ":erlang.term_to_binary, which ecto_sqlite3's JSON array encoding cannot carry. " <>
            "Use {:array, :string} or {:array, :atom}, including element NewTypes, on AshSqlite.DataLayer."
    end
  end

  defp verify_storage!(_state, _section, _attribute), do: :ok

  # The consumer owns filters. Both nil and a map have defined matching semantics.
  defp nullability(:subscription, %{name: name})
       when name in [:event_types, :event_filters, :signing_mode],
       do: :either

  defp nullability(:endpoint, %{name: name})
       when name in [:status, :response_capture, :response_capture_retention_seconds],
       do: :either

  defp nullability(_section, %{allow_nil?: false}), do: :required
  # Other nullable fields are cleared or supplied as nil by package actions.
  defp nullability(_section, _expected), do: :nullable

  # OutboundReferences owns reference storage validation against the joined key.
  defp accepted_type?(_section, _actual, %{name: name})
       when name in [:endpoint_id, :subscription_id],
       do: true

  defp accepted_type?(:subscription, %{type: actual}, %{name: :event_types}) do
    type_matches?(actual, {:array, Ash.Type.String}) or
      type_matches?(actual, {:array, Ash.Type.Atom}) or
      type_matches?(actual, {:array, Ash.Type.Term})
  end

  defp accepted_type?(:subscription, %{type: actual}, %{name: :event_filters}),
    do: type_matches?(actual, Ash.Type.Map)

  defp accepted_type?(_section, %{type: actual}, %{type: expected}) do
    native = Ash.Type.get_type(expected)

    type_matches?(actual, native) or
      (native in [AshHooks.Endpoint.SecretRef, Url] and
         type_matches?(actual, Ash.Type.String))
  end

  defp type_matches?({:array, actual}, {:array, native}), do: type_matches?(actual, native)

  defp type_matches?(actual, native) do
    actual == native or
      (NewType.new_type?(actual) and type_matches?(actual.subtype_of(), native))
  end

  defp accepted_constraints?(:outbox, %{name: :metadata} = actual, _expected),
    do: actual.type == Ash.Type.Map and not Keyword.has_key?(actual.constraints, :fields)

  defp accepted_constraints?(:endpoint, %{name: :url} = actual, expected) do
    schemes = Keyword.fetch!(expected.constraints, :schemes)

    if type_matches?(actual.type, Url) do
      {:ok, constraints} = Ash.Type.init(actual.type, actual.constraints)
      constraints = url_constraints(actual.type, constraints)
      MapSet.new(Keyword.fetch!(constraints, :schemes)) == MapSet.new(schemes)
    else
      Url.default_schemes() -- schemes == []
    end
  end

  defp accepted_constraints?(:inbound_delivery, %{name: :replay_identity} = actual, expected) do
    {:ok, expected_constraints} = Ash.Type.init(expected.type, expected.constraints)
    {:ok, actual_constraints} = Ash.Type.init(actual.type, actual.constraints)

    actual.type == Ash.Type.Atom and actual_constraints == expected_constraints and
      is_nil(actual.default) and not actual.primary_key?
  end

  # Scope identity, provider aliases and replay context carry fixed fields.
  defp accepted_constraints?(section, actual, expected)
       when (section == :inbound_source and not expected.allow_nil?) or
              (section == :outbound_event and expected.name == :replay_context) do
    {:ok, expected_constraints} = Ash.Type.init(expected.type, expected.constraints)
    {:ok, actual_constraints} = Ash.Type.init(actual.type, actual.constraints)
    expected_constraints == actual_constraints
  end

  defp accepted_constraints?(_section, _actual, _expected), do: true

  defp url_constraints(Url, constraints), do: constraints
  defp url_constraints(type, constraints), do: NewType.constraints(type, constraints)

  defp accepted_types(:outbox, %{name: :metadata}),
    do: "unmodified :map without a :fields constraint"

  defp accepted_types(:subscription, %{name: :event_types}),
    do: "{:array, :string}, {:array, :atom} or {:array, :term}, including native NewType subtypes"

  defp accepted_types(:subscription, %{name: :event_filters}),
    do: ":map or a native NewType subtype"

  defp accepted_types(:endpoint, %{name: :url, constraints: constraints}) do
    "AshHooks.Endpoint.Url or a Url NewType with #{inspect(constraints)} " <>
      "(:string and String NewTypes require both destination schemes)"
  end

  defp accepted_types(_section, %{type: AshHooks.Endpoint.SecretRef}),
    do: "AshHooks.Endpoint.SecretRef or :string, including native NewType subtypes"

  defp accepted_types(_section, %{name: name}) when name in [:endpoint_id, :subscription_id],
    do: "a UUID-storage-compatible reference"

  defp accepted_types(_section, expected),
    do: "#{inspect(expected.type)}, including native NewType subtypes"
end
