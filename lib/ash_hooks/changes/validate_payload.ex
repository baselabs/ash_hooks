# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Changes.ValidatePayload do
  @moduledoc false

  use Ash.Resource.Change

  alias AshHooks.Errors.Invalid.Publication
  alias AshHooks.{Info, OutboundBinding, Outbox, Payload}
  alias AshHooks.OutboundOutbox.Metadata
  alias AshHooks.PayloadCustody.Storage
  alias Spark.Dsl.Extension

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      kind = opts[:storage]
      config = Storage.config(changeset.resource, kind)
      bytes = payload(changeset, kind, config)

      case validate_and_store(changeset, kind, bytes, config) do
        %Ash.Changeset{} = changeset ->
          changeset

        {:error, reason} ->
          Ash.Changeset.add_error(changeset, Publication.exception(reason: reason))
      end
    end)
  end

  defp validate_and_store(changeset, kind, bytes, config) do
    with :ok <- validate(changeset, kind, bytes) do
      if config, do: Storage.store(changeset, kind, bytes, config), else: changeset
    end
  end

  defp payload(changeset, kind, nil) do
    attribute =
      if kind == :delivery, do: Info.payload_attribute(changeset.resource), else: :payload

    Ash.Changeset.get_attribute(changeset, attribute)
  end

  defp payload(changeset, _kind, _config), do: Ash.Changeset.get_argument(changeset, :payload)

  defp validate(changeset, storage, bytes) do
    source = Ash.Changeset.get_attribute(changeset, :dispatch_source)
    type = Ash.Changeset.get_attribute(changeset, :event_type)
    version_attribute = if storage == :delivery, do: :payload_version, else: :version
    version = Ash.Changeset.get_attribute(changeset, version_attribute)

    with :ok <- validate_metadata(changeset, storage),
         {:ok, emitter, name} <- OutboundBinding.declaration(source),
         %{subscriptions: subscriptions} = declaration <- Info.outbound(emitter, name),
         true <- type == Atom.to_string(name),
         true <- owns_storage?(storage, changeset.resource, emitter, declaration),
         endpoint when is_atom(endpoint) and not is_nil(endpoint) <-
           Extension.get_opt(subscriptions, [:subscription], :endpoint_resource, nil),
         ^source <- OutboundBinding.source(emitter, name, endpoint),
         {:ok, contract} <- Payload.fetch(Payload.contracts(emitter, name), version),
         fact_id = Ash.Changeset.get_attribute(changeset, :fact_id),
         {:ok, _data, _occurred_at} <- Payload.decode_stored(contract, bytes, fact_id) do
      :ok
    else
      {:error, :retired_payload_version} = error -> error
      _invalid -> {:error, :invalid_payload_data}
    end
  end

  defp validate_metadata(changeset, :outbox) do
    if Ash.Changeset.get_attribute(changeset, :format_version) == 2,
      do: Metadata.validate(Ash.Changeset.get_attribute(changeset, :metadata)),
      else: {:error, :invalid_payload_data}
  end

  defp validate_metadata(_changeset, _storage), do: :ok

  defp owns_storage?(:delivery, resource, _emitter, declaration),
    do: declaration.deliveries == resource

  defp owns_storage?(:event_log, resource, _emitter, declaration),
    do: declaration.events == resource

  defp owns_storage?(:outbox, resource, emitter, declaration),
    do: {emitter, declaration.name} in Outbox.option(resource, :declarations)
end
