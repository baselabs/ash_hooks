# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Payload do
  @moduledoc false

  alias AshHooks.Payload.Type
  alias Jason.OrderedObject
  alias Spark.Dsl.Extension

  @max_bytes 1_048_576

  defstruct [:type, :version, :data, :example]

  def max_bytes, do: @max_bytes

  def contracts(emitter, name) do
    emitter
    |> Extension.get_persisted(:ash_hooks_payloads, %{})
    |> Map.get(name, %{})
  end

  def fetch(contracts, version) do
    case Map.fetch(contracts, version) do
      {:ok, _contract} = result -> result
      :error -> {:error, :retired_payload_version}
    end
  end

  def compile(type, declaration) do
    if declaration.version > 9_007_199_254_740_991 do
      raise ArgumentError, "payload version exceeds the JSON safe integer range"
    end

    node = Type.compile(declaration.data)

    %__MODULE__{
      type: type,
      version: declaration.version,
      data: node,
      example: declaration.example
    }
  end

  def example(%__MODULE__{data: node, example: example}) when is_struct(example) do
    case Type.admit(node, example) do
      {:ok, _wire} -> {:ok, example}
      _invalid -> {:error, :invalid_payload_data}
    end
  end

  def example(%__MODULE__{data: node, example: example}) when is_map(example) do
    with {:ok, wire} <- normalize_example(node, example),
         {:ok, typed} <- Type.decode(node, wire),
         {:ok, ^wire} <- Type.admit(node, typed) do
      {:ok, typed}
    else
      _invalid -> {:error, :invalid_payload_data}
    end
  end

  def example(_contract), do: {:error, :invalid_payload_data}

  defp normalize_example({:object, _module, fields}, map)
       when is_map(map) and map_size(map) == length(fields) do
    fields
    |> Enum.reduce_while({:ok, []}, fn {field, key, node, _nullable?}, {:ok, acc} ->
      with {:ok, value} <- fetch_example(map, field, key),
           {:ok, wire} <- normalize_example(node, value) do
        {:cont, {:ok, [{key, wire} | acc]}}
      else
        _invalid -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, OrderedObject.new(Enum.reverse(reversed))}
      :error -> :error
    end
  end

  defp normalize_example({:object, _module, _fields}, map) when is_map(map), do: :error

  defp normalize_example({:array, item, _, _}, values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case normalize_example(item, value) do
        {:ok, wire} -> {:cont, {:ok, [wire | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp normalize_example({:union, variants}, map) when is_map(map) do
    variants
    |> Enum.flat_map(fn {_name, key, tag, {:object, _module, fields} = node} ->
      {field, ^key, _, _} = List.keyfind(fields, key, 1)

      with {:ok, ^tag} <- fetch_example(map, field, key),
           {:ok, wire} <- normalize_example(node, map) do
        [wire]
      else
        _invalid -> []
      end
    end)
    |> case do
      [wire] -> {:ok, wire}
      _invalid -> :error
    end
  end

  defp normalize_example(_node, value), do: {:ok, value}

  defp fetch_example(map, nil, string) do
    keys =
      Enum.filter(Map.keys(map), fn
        key when is_atom(key) -> Atom.to_string(key) == string
        key -> key == string
      end)

    case keys do
      [key] -> Map.fetch(map, key)
      _ambiguous_or_missing -> :error
    end
  end

  defp fetch_example(map, atom, string) do
    case {Map.fetch(map, atom), Map.fetch(map, string)} do
      {{:ok, value}, :error} -> {:ok, value}
      {:error, {:ok, value}} -> {:ok, value}
      _invalid -> :error
    end
  end

  def encode(%__MODULE__{} = contract, data, occurred_at) do
    with {:ok, wire} <- Type.admit(contract.data, data),
         timestamp <- Type.timestamp(occurred_at, 6),
         {:ok, _datetime} <- Type.decode(:utc_datetime_usec, timestamp),
         {:ok, encoded} <- Jason.encode_to_iodata(envelope(contract, timestamp, wire)),
         true <- IO.iodata_length(encoded) <= @max_bytes do
      {:ok, IO.iodata_to_binary(encoded)}
    else
      _invalid -> {:error, :invalid_payload_data}
    end
  rescue
    _error -> {:error, :invalid_payload_data}
  end

  def decode(%__MODULE__{} = contract, bytes)
      when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    type = contract.type
    version = contract.version

    with true <- bounded_depth?(bytes),
         {:ok,
          %OrderedObject{
            values: [
              {"type", ^type},
              {"timestamp", timestamp},
              {"data", wire},
              {"version", ^version}
            ]
          }} <- Jason.decode(bytes, objects: :ordered_objects),
         {:ok, occurred_at} <- Type.decode(:utc_datetime_usec, timestamp),
         {:ok, data} <- Type.decode(contract.data, wire),
         {:ok, ^bytes} <- encode(contract, data, occurred_at) do
      {:ok, data, occurred_at}
    else
      _invalid -> {:error, :invalid_payload_data}
    end
  rescue
    _error -> {:error, :invalid_payload_data}
  end

  def decode(_contract, _bytes), do: {:error, :invalid_payload_data}

  @doc false
  # A row without a fact ID was written before 4.0. Its producer serialized
  # the same four envelope members itself, in its encoder's member order.
  # Such bytes are admitted as stored when they are exactly the compact JSON
  # of what they parse to and the members match the declared contract.
  def decode_stored(contract, bytes, nil) do
    with {:error, _reason} <- decode(contract, bytes), do: decode_unordered(contract, bytes)
  end

  def decode_stored(contract, bytes, _fact_id), do: decode(contract, bytes)

  defp decode_unordered(%__MODULE__{} = contract, bytes)
       when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    type = contract.type
    version = contract.version

    with true <- bounded_depth?(bytes),
         {:ok, %OrderedObject{values: pairs} = object} <-
           Jason.decode(bytes, objects: :ordered_objects),
         {:ok, ^bytes} <- Jason.encode(object),
         members = Map.new(pairs),
         true <- map_size(members) == length(pairs),
         %{"type" => ^type, "timestamp" => timestamp, "data" => wire, "version" => ^version} <-
           members,
         4 <- map_size(members),
         {:ok, occurred_at} <- Type.decode(:utc_datetime_usec, timestamp),
         {:ok, wire} <- Type.order(contract.data, wire),
         {:ok, data} <- Type.decode(contract.data, wire) do
      {:ok, data, occurred_at}
    else
      _invalid -> {:error, :invalid_payload_data}
    end
  end

  defp decode_unordered(_contract, _bytes), do: {:error, :invalid_payload_data}

  def schema(contract) do
    Type.object_schema([
      {"type", %{"type" => "string", "const" => contract.type}},
      {"timestamp", Type.schema(:utc_datetime_usec)},
      {"data", Type.schema(contract.data)},
      {"version", %{"type" => "integer", "const" => contract.version}}
    ])
  end

  defp envelope(contract, timestamp, data) do
    OrderedObject.new([
      {"type", contract.type},
      {"timestamp", timestamp},
      {"data", data},
      {"version", contract.version}
    ])
  end

  # Check container depth before handing bytes to the decoder. Quoted
  # delimiters and escaped quotes are data, including in member names.
  defp bounded_depth?(bytes), do: depth(bytes, 0, false)
  defp depth("", 0, false), do: true
  defp depth("", _level, _quoted?), do: false
  defp depth(<<92, _escaped, rest::binary>>, level, true), do: depth(rest, level, true)
  defp depth(<<34, rest::binary>>, level, quoted?), do: depth(rest, level, not quoted?)

  defp depth(<<open, rest::binary>>, level, false) when open in [123, 91],
    do: level < 32 and depth(rest, level + 1, false)

  defp depth(<<close, rest::binary>>, level, false) when close in [125, 93],
    do: level > 0 and depth(rest, level - 1, false)

  defp depth(<<_byte, rest::binary>>, level, quoted?), do: depth(rest, level, quoted?)
end
