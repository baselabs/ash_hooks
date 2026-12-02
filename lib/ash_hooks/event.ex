# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Event do
  @moduledoc """
  A typed outbound fact submitted to publish or immediate dispatch.

  Use a stable fact ID and the occurrence time recorded with that fact. The
  declaration selects the data type, payload version and wire ID. AshHooks
  encodes the body from the declared contract.

  <!-- not-run: Requires a host order and the declared OrderPaid data type. -->

      {:ok, event} =
        AshHooks.Event.new(
          id: "msg_order-" <> to_string(order.id),
          type: :"order.paid",
          occurred_at: order.paid_at,
          data: MyApp.OrderPaid.new!(order_id: order.id)
        )

      AshHooks.dispatch(MyApp.Order, :"order.paid", event)

  Omit the ID to generate a new one. A supplied ID must be nonempty UTF-8 of
  at most 255 bytes without dots, spaces or control characters. Specify a
  positive version to select a declared base version. Metadata is unsigned
  routing context and defaults to an empty map.
  """

  alias AshHooks.Custody
  alias AshHooks.Type.EventType

  defstruct [:id, :type, :data, :occurred_at, :version, metadata: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          type: String.t(),
          data: struct(),
          occurred_at: DateTime.t(),
          version: pos_integer() | nil,
          metadata: map()
        }

  @doc """
  Builds a validated event. Returns `{:ok, %AshHooks.Event{}}` or
  `{:error, reason}`. Never raises on caller input.
  """
  @spec new(keyword() | map()) :: {:ok, t()} | {:error, String.t() | :invalid_payload_data}
  def new(attrs) when is_map(attrs), do: build(Map.to_list(attrs))

  def new(attrs) when is_list(attrs) do
    if Enum.all?(attrs, &match?({_, _}, &1)) do
      build(attrs)
    else
      {:error, "event attributes must be a map or a keyword list"}
    end
  end

  def new(_other), do: {:error, "event attributes must be a map or a keyword list"}

  defp build(attrs) do
    attrs = Map.new(attrs)

    with {:ok, id} <- cast_id(attrs),
         {:ok, type} <- cast_type(attrs),
         {:ok, data} <- cast_data(attrs),
         {:ok, occurred_at} <- cast_occurred_at(attrs),
         {:ok, metadata} <- cast_metadata(attrs),
         {:ok, version} <- cast_version(Map.get(attrs, :version)) do
      {:ok,
       %__MODULE__{
         id: id,
         type: type,
         data: data,
         occurred_at: occurred_at,
         metadata: metadata,
         version: version
       }}
    end
  end

  defp cast_version(version) when is_nil(version) or (is_integer(version) and version > 0),
    do: {:ok, version}

  defp cast_version(_invalid), do: {:error, "event version must be a positive integer"}

  @doc false
  def wire_id(event, outbound, resource, tenant),
    do: derive_wire_id(outbound.wire_id, event, resource, tenant)

  defp derive_wire_id(:fact, event, _resource, _tenant), do: {:ok, event.id}

  defp derive_wire_id(:derived, event, resource, tenant) do
    with {:ok, scope} <- wire_scope(resource, tenant) do
      bytes = Jason.encode!(["ash_hooks.event_id", 1, scope, event.id, event.type])
      digest = :crypto.hash(:sha256, bytes)
      {:ok, "msg_" <> Base.encode32(digest, case: :lower, padding: false)}
    end
  end

  defp wire_scope(resource, tenant) do
    case Custody.canonical_tenant(tenant, resource) do
      {:ok, nil} -> {:ok, ["global"]}
      {:ok, value} -> {:ok, ["tenant", value]}
      {:error, _reason} -> {:error, :invalid_tenant}
    end
  end

  defp cast_id(%{id: nil}), do: {:ok, AshHooks.Signing.generate_msg_id()}
  defp cast_id(attrs) when is_map_key(attrs, :id), do: validate_id(attrs.id)
  defp cast_id(_attrs), do: {:ok, AshHooks.Signing.generate_msg_id()}

  # Ids and types are bounded to the ledger's 255-char columns and ids to
  # header-safe characters: the id becomes the `webhook-id` HTTP header at
  # send time, and CR/LF/space in it is a header-injection surface handed
  # to the delivery runtime.
  @doc false
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_nil(id_validation_error(id))

  @doc false
  def validate_id(id) do
    case id_validation_error(id) do
      nil -> {:ok, id}
      reason -> {:error, reason}
    end
  end

  defp id_validation_error(id) when is_binary(id) do
    cond do
      id == "" ->
        "event id must not be empty"

      String.contains?(id, ".") ->
        "event id must not contain a dot (\".\"), the canonical-string delimiter"

      byte_size(id) > 255 ->
        "event id must be at most 255 bytes (the ledger column bound)"

      not String.valid?(id) ->
        "event id must be valid UTF-8 (it becomes an HTTP header)"

      contains_control_character?(id) or String.contains?(id, " ") ->
        "event id must not contain whitespace or control characters (it becomes an HTTP header)"

      true ->
        nil
    end
  end

  defp id_validation_error(_other), do: "event id must be a binary"

  defp contains_control_character?(binary) do
    binary
    |> String.to_charlist()
    |> Enum.any?(&(&1 <= 31 or &1 in 127..159))
  end

  defp cast_type(%{type: type}) when is_atom(type) and not is_nil(type),
    do: cast_type(%{type: Atom.to_string(type)})

  defp cast_type(%{type: type}) when is_binary(type) and type != "" do
    case Ash.Type.cast_input(EventType, type) do
      {:error, [message: _message, max: max]} ->
        {:error, "event type must be at most #{max} bytes"}

      result ->
        result
    end
  end

  defp cast_type(_other), do: {:error, "event type is required (atom or non-empty binary)"}

  defp cast_data(%{data: data}) when is_struct(data), do: {:ok, data}
  defp cast_data(_attrs), do: {:error, :invalid_payload_data}

  defp cast_occurred_at(%{
         occurred_at:
           %DateTime{calendar: Calendar.ISO, time_zone: "Etc/UTC", utc_offset: 0, std_offset: 0} =
             time
       }),
       do: {:ok, time}

  defp cast_occurred_at(_attrs), do: {:error, :invalid_payload_data}

  defp cast_metadata(%{metadata: metadata}) when is_map(metadata), do: {:ok, metadata}
  defp cast_metadata(%{metadata: _other}), do: {:error, "event metadata must be a map"}
  defp cast_metadata(_attrs), do: {:ok, %{}}
end
