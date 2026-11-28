defmodule AshHooks.VerificationKeys.StrictJson do
  @moduledoc false

  @scalar_limit 65_536
  @number_limit 128
  @depth_limit 32

  def decode(bytes) do
    decoders = %{
      array_start: &start(&1, []),
      array_push: fn value, {depth, values} -> {depth, [value | values]} end,
      array_finish: fn {_depth, values}, outer -> {Enum.reverse(values), outer} end,
      object_start: &start(&1, %{}),
      object_push: &put_member/3,
      object_finish: fn {_depth, values}, outer -> {values, outer} end,
      string: &bounded(&1, @scalar_limit),
      integer: &(&1 |> bounded(@number_limit) |> :erlang.binary_to_integer()),
      float: &(&1 |> bounded(@number_limit) |> :erlang.binary_to_float()),
      null: nil
    }

    {value, _acc, rest} = :json.decode(bytes, {0, nil}, decoders)

    if only_json_space?(rest),
      do: {:ok, value},
      else: {:error, :malformed_payload}
  rescue
    _ -> {:error, :malformed_payload}
  catch
    :malformed_payload -> {:error, :malformed_payload}
  end

  defp only_json_space?(<<byte, rest::binary>>) when byte in [9, 10, 13, 32],
    do: only_json_space?(rest)

  defp only_json_space?(<<>>), do: true
  defp only_json_space?(_), do: false

  defp start({depth, _}, empty) when depth < @depth_limit, do: {depth + 1, empty}
  defp start(_acc, _empty), do: throw(:malformed_payload)

  defp put_member(key, value, {depth, members}) do
    if Map.has_key?(members, key), do: throw(:malformed_payload)
    {depth, Map.put(members, key, value)}
  end

  defp bounded(value, limit) when byte_size(value) <= limit, do: value
  defp bounded(_value, _limit), do: throw(:malformed_payload)
end
