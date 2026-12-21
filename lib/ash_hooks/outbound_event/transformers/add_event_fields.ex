# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundEvent.Transformers.AddEventFields do
  @moduledoc false
  # Injects the event-log attributes and a client-writable uuid primary
  # key when the resource declares none (the ledger pattern).
  use Spark.Dsl.Transformer

  alias Ash.Resource.Builder
  alias AshHooks.OutboundOutbox.Metadata
  alias AshHooks.PayloadCustody.Storage
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Transformer

  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.CachePrimaryKey), do: true
  def before?(Ash.Resource.Transformers.AttributesByName), do: true
  def before?(_), do: false

  def transform(dsl_state) do
    with {:ok, dsl_state} <- add_primary_key(dsl_state) do
      Enum.reduce(attributes_spec(dsl_state), {:ok, dsl_state}, fn {name, type, opts}, result ->
        Builder.add_new_attribute(result, name, type, opts)
      end)
    end
  end

  defp add_primary_key(dsl_state) do
    has_pk? =
      dsl_state
      |> Transformer.get_entities([:attributes])
      |> Enum.any?(& &1.primary_key?)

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

  def attributes_spec(state) do
    storage = Storage.attributes(Storage.config(state, :event_log), :payload)

    [
      {:event_uuid, :string, [allow_nil?: false, constraints: [max_length: 255]]},
      {:fact_id, :string, [constraints: [max_length: 255, length_count: :bytes, trim?: false]]},
      {:event_type, AshHooks.Type.EventType, [allow_nil?: false]},
      # A 3.x record action does not write the source. During a rolling
      # upgrade or rollback its rows take the unbound marker, which replay
      # refuses until the host backfills the emitting declaration's source.
      {:dispatch_source, :string, [allow_nil?: false, default: "v1:direct:unbound"]},
      {:version, :integer, [constraints: [min: 1]]}
    ] ++ storage ++ replay_fields(state)
  end

  defp replay_fields(state) do
    if Extension.get_opt(state, [:outbound_event], :replay_context, :off) == :on do
      # Keeping the encoded metadata as a string preserves exact numeric types
      # across SQL JSON storage and in-memory data layers.
      [
        {:replay_context, :map,
         [
           sensitive?: true,
           constraints: [
             fields: [
               metadata_json: [
                 type: :string,
                 constraints: [trim?: false, max_length: Metadata.max_bytes()]
               ],
               captured_keys: [
                 type: {:array, :string},
                 constraints: [
                   max_length: Metadata.max_bytes(),
                   items: [trim?: false, allow_empty?: true]
                 ]
               ],
               complete: [type: :boolean, allow_nil?: false],
               event_version: [type: :integer, constraints: [min: 1]]
             ]
           ]
         ]}
      ]
    else
      []
    end
  end
end
