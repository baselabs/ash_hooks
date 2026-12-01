# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundDelivery.Transformers.AddLedgerFields do
  @moduledoc false
  # Injects the ledger attributes (and a client-writable uuid primary key
  # when the resource declares none; created/duplicate classification
  # compares the surviving row's id against the caller-generated one).
  #
  # Also fail-closes on scope slots before anything consumes them: each
  # declared slot must exist as a non-nullable attribute, and must not
  # collide with an injected ledger field. A nullable slot would make nil
  # scope values distinct on SQL unique indexes and silently break dedup for
  # scope-less redeliveries; a colliding slot would let caller scope data
  # replace verified identity fields.
  use Spark.Dsl.Transformer

  alias Ash.Resource.Builder
  alias AshHooks.InboundDelivery
  alias Spark.Dsl.{Extension, Transformer}
  alias Spark.Error.DslError

  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.CachePrimaryKey), do: true
  def before?(Ash.Resource.Transformers.AttributesByName), do: true
  def before?(_), do: false

  def transform(dsl_state) do
    with :ok <- check_scope_slots(dsl_state),
         {:ok, dsl_state} <- add_primary_key(dsl_state),
         {:ok, dsl_state} <- add_attributes(dsl_state),
         :ok <- validate_primary_key_sources(dsl_state) do
      {:ok, dsl_state}
    end
  end

  def attributes_spec(state) do
    optional = [
      {:retain_replay_identities,
       {:replay_identity, :atom, [constraints: [one_of: [:retained, :compacted]]]}},
      {:record_verified_facts, {:verified_facts, :map, [sensitive?: true]}},
      {:record_provider_alias, {:provider_alias, :atom, []}},
      {:ingress_tracking, {:duplicates, :integer, [allow_nil?: false, default: 0]}}
    ]

    attributes_spec() ++
      for {option, spec} <- optional,
          Extension.get_opt(state, [:inbound_delivery], option, :off) == :on,
          do: spec
  end

  defp check_scope_slots(dsl_state) do
    resource = Transformer.get_persisted(dsl_state, :resource)

    scope = Extension.get_opt(dsl_state, [:inbound_delivery], :scope_identity, [])

    attributes =
      dsl_state
      |> Transformer.get_entities([:attributes])
      |> Map.new(&{&1.name, &1})

    Enum.reduce_while(scope, :ok, fn slot, :ok ->
      attribute = attributes[slot]

      cond do
        slot in [:id | reserved_fields(dsl_state)] ->
          {:halt,
           {:error,
            DslError.exception(
              module: resource,
              path: [:inbound_delivery, :scope_identity],
              message:
                "scope_identity slot #{inspect(slot)} collides with an injected ledger field; scope slots extend the identity and cannot replace it"
            )}}

        is_nil(attribute) ->
          {:halt,
           {:error,
            DslError.exception(
              module: resource,
              path: [:inbound_delivery, :scope_identity],
              message:
                "scope_identity slot #{inspect(slot)} is not an attribute on this resource; declare it under `attributes` (it participates in the unique_ingest identity)"
            )}}

        attribute.allow_nil? ->
          {:halt,
           {:error,
            DslError.exception(
              module: resource,
              path: [:inbound_delivery, :scope_identity],
              message:
                "scope_identity slot #{inspect(slot)} must be allow_nil?: false; a nullable slot makes nil scope values distinct on SQL unique indexes and silently breaks redelivery dedup"
            )}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp add_primary_key(dsl_state) do
    has_pk? =
      dsl_state
      |> Transformer.get_entities([:attributes])
      |> Enum.any?(&(&1.primary_key? == true))

    if has_pk? do
      {:ok, dsl_state}
    else
      Builder.add_new_attribute(dsl_state, :id, :uuid,
        primary_key?: true,
        writable?: true,
        allow_nil?: false,
        default: &Ash.UUID.generate/0
      )
    end
  end

  defp add_attributes(dsl_state) do
    Enum.reduce_while(attributes_spec(dsl_state), {:ok, dsl_state}, fn {name, type, opts},
                                                                       {:ok, dsl_state} ->
      {:cont, Builder.add_new_attribute(dsl_state, name, type, opts)}
    end)
  end

  defp reserved_fields(state) do
    fields = [:verified_facts | Enum.map(attributes_spec(), &elem(&1, 0))]

    fields =
      if Extension.get_opt(state, [:inbound_delivery], :record_provider_alias, :off) == :on,
        do: [:provider_alias | fields],
        else: fields

    if Extension.get_opt(state, [:inbound_delivery], :retain_replay_identities, :off) == :on,
      do: [:replay_identity | fields],
      else: fields
  end

  defp validate_primary_key_sources(dsl_state) do
    resource = Transformer.get_persisted(dsl_state, :resource)
    scope = Extension.get_opt(dsl_state, [:inbound_delivery], :scope_identity, [])

    primary_key =
      dsl_state
      |> Transformer.get_entities([:attributes])
      |> Enum.filter(& &1.primary_key?)

    supplied =
      [
        :provider,
        :external_event_id,
        :external_event_type,
        :payload,
        :payload_digest
        | scope
      ]
      |> MapSet.new()
      |> maybe_put_supplied_id(primary_key)

    unobtainable =
      primary_key
      |> Enum.reject(fn attribute ->
        attribute.generated? or not is_nil(attribute.default) or
          (attribute.writable? and MapSet.member?(supplied, attribute.name))
      end)

    case unobtainable do
      [] ->
        :ok

      attributes ->
        names = Enum.map(attributes, & &1.name)

        {:error,
         DslError.exception(
           module: resource,
           path: [:inbound_delivery],
           message:
             "primary key components #{inspect(names)} are unobtainable during ingest; " <>
               "give each component a default/data-layer generator or declare it as a non-null scope_identity input"
         )}
    end
  end

  defp maybe_put_supplied_id(supplied, [%{name: :id}]), do: MapSet.put(supplied, :id)
  defp maybe_put_supplied_id(supplied, _primary_key), do: supplied

  defp attributes_spec do
    [
      {:provider, :atom, [allow_nil?: false]},
      {:external_event_id, :string, [allow_nil?: false, constraints: [max_length: 255]]},
      {:external_event_type, :string, []},
      {:payload, AshHooks.InboundDelivery.Payload, [allow_nil?: false]},
      {:payload_digest, :string, [allow_nil?: false]},
      {:status, :atom,
       [allow_nil?: false, default: :received, constraints: [one_of: InboundDelivery.statuses()]]},
      {:fencing_token, :integer, [allow_nil?: false, default: 0]},
      {:lease_expires_at, :utc_datetime_usec, []},
      {:error_class, :string, []},
      {:attempts, :integer, [allow_nil?: false, default: 0]}
    ]
  end
end
