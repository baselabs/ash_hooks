# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundEvent.Transformers.AddEventActions do
  @moduledoc false
  # Injects the event-log machine actions: :record (the dispatcher's
  # idempotent no-touch upsert) and :prune (the retention destroy).
  use Spark.Dsl.Transformer

  alias Ash.Resource.Builder
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Transformer

  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.CacheActionInputs), do: true
  def before?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def before?(Ash.Resource.Transformers.RequireUniqueActionNames), do: true
  def before?(_), do: false

  def transform(dsl_state) do
    with {:ok, record} <- build_record(dsl_state),
         {:ok, dsl_state} <-
           Builder.add_change(dsl_state, {AshHooks.Changes.ValidatePayload, storage: :event},
             on: [:create]
           ),
         {:ok, prune} <- Builder.build_action(:destroy, :prune, accept: []),
         {:ok, dsl_state} <- add(dsl_state, record) do
      add(dsl_state, prune)
    end
  end

  # No-touch upsert: a re-dispatch of the same event id returns the
  # surviving row; the log records each event exactly once.
  defp build_record(dsl_state) do
    accept = [:event_uuid, :fact_id, :event_type, :dispatch_source, :version, :payload]

    accept =
      if Extension.get_opt(dsl_state, [:outbound_event], :replay_context, :off) == :on,
        do: accept ++ [:replay_context],
        else: accept

    Builder.build_action(:create, :record,
      upsert?: true,
      upsert_identity: :unique_event,
      upsert_fields: [],
      accept: accept
    )
  end

  defp add(dsl_state, entity), do: {:ok, Transformer.add_entity(dsl_state, [:actions], entity)}
end
