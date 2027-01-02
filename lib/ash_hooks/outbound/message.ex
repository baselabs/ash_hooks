# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Outbound.Message do
  @moduledoc """
  An encoded outbound representation passed to enqueue callbacks.

  The delivery row owns the message ID, selected version and payload
  identity. The callback receives the exact bytes. Older rows may have an
  unknown version. A message reconstructed from a delivery has empty metadata.

  Recovery of a `:disable_pending` delivery finishes an endpoint disable and
  sends no request. Its payload is empty when payload custody lost the bytes.
  """

  alias AshHooks.{Event, Payload}
  alias AshHooks.PayloadCustody.Storage
  alias AshHooks.Type.EventType

  defstruct [:id, :fact_id, :type, :version, :payload, metadata: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          fact_id: String.t() | nil,
          type: String.t(),
          version: pos_integer() | nil,
          payload: binary(),
          metadata: map()
        }

  @doc false
  def encode(%Event{} = event, contracts, version, wire_id) do
    with {:ok, contract} <- Payload.fetch(contracts, version),
         {:ok, payload} <- Payload.encode(contract, event.data, event.occurred_at) do
      {:ok,
       %__MODULE__{
         id: wire_id,
         fact_id: event.id,
         type: event.type,
         version: version,
         payload: payload,
         metadata: event.metadata
       }}
    end
  end

  @doc false
  def delivery(row, tenant) do
    with {:ok, id} <- Event.validate_id(row.event_uuid),
         true <- EventType.valid?(row.event_type),
         {:ok, payload} <- delivery_payload(row, tenant) do
      {:ok,
       %__MODULE__{
         id: id,
         fact_id: row.fact_id,
         type: row.event_type,
         version: row.payload_version,
         payload: payload
       }}
    else
      {:error, _reason} = error -> error
      false -> {:error, :invalid_event}
    end
  end

  defp delivery_payload(row, tenant) do
    case Storage.fetch(row, :delivery, tenant) do
      {:ok, payload} when is_binary(payload) and byte_size(payload) > 0 ->
        {:ok, payload}

      {:ok, _empty} ->
        {:error, :invalid_event}

      {:error, reason}
      when reason in [:payload_custody_missing, :payload_custody_mismatch] and
             row.status == :disable_pending ->
        {:ok, ""}

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  def publication(row, metadata, bytes) do
    %__MODULE__{
      id: row.event_uuid,
      fact_id: row.fact_id,
      type: row.event_type,
      version: row.version,
      payload: bytes,
      metadata: metadata
    }
  end

  @doc false
  def decode(%__MODULE__{} = message, contracts) do
    with {:ok, contract} <- Payload.fetch(contracts, message.version),
         true <- message.type == contract.type,
         {:ok, data, occurred_at} <-
           Payload.decode_stored(contract, message.payload, message.fact_id) do
      {:ok, data, occurred_at}
    else
      false -> {:error, :invalid_payload_data}
      {:error, _reason} = error -> error
    end
  end
end
