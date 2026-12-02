# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Changes.ValidatePayload do
  @moduledoc false

  use Ash.Resource.Change

  alias AshHooks.Errors.Invalid.Publication
  alias AshHooks.{Info, OutboundBinding, Outbox, Payload}
  alias AshHooks.OutboundOutbox.Metadata
  alias Spark.Dsl.Extension

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case validate(changeset, opts[:storage]) do
        :ok ->
          changeset

        {:error, reason} ->
          Ash.Changeset.add_error(changeset, Publication.exception(reason: reason))
      end
    end)
  end

  defp validate(changeset, storage) do
    source = Ash.Changeset.get_attribute(changeset, :dispatch_source)
    type = Ash.Changeset.get_attribute(changeset, :event_type)
    {version_attribute, payload_attribute} = attributes(changeset.resource, storage)
    version = Ash.Changeset.get_attribute(changeset, version_attribute)
    bytes = Ash.Changeset.get_attribute(changeset, payload_attribute)

    with :ok <- validate_metadata(changeset, storage),
         {:ok, emitter, name} <- OutboundBinding.declaration(source),
         %{subscriptions: subscriptions} = declaration <- Info.outbound(emitter, name),
         true <- type == Atom.to_string(name),
         true <- owns_storage?(storage, changeset.resource, emitter, declaration),
         endpoint when is_atom(endpoint) and not is_nil(endpoint) <-
           Extension.get_opt(subscriptions, [:subscription], :endpoint_resource, nil),
         ^source <- OutboundBinding.source(emitter, name, endpoint),
         {:ok, contract} <- Payload.fetch(Payload.contracts(emitter, name), version),
         {:ok, _data, _occurred_at} <- Payload.decode(contract, bytes) do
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

  defp attributes(resource, :delivery), do: {:payload_version, Info.payload_attribute(resource)}
  defp attributes(_resource, _storage), do: {:version, :payload}

  defp owns_storage?(:delivery, resource, _emitter, declaration),
    do: declaration.deliveries == resource

  defp owns_storage?(:event, resource, _emitter, declaration), do: declaration.events == resource

  defp owns_storage?(:outbox, resource, emitter, declaration),
    do: {emitter, declaration.name} in Outbox.option(resource, :declarations)
end
