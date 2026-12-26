# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Egress.PrivateRanges do
  @moduledoc false
  # The CIDR ranges an enrolled egress destination may resolve into. A range
  # is {address bits, network, prefix length}. Every range must sit inside
  # private, shared, loopback or unique-local space, so no enrollment can name
  # public, link-local, multicast or unspecified addresses.

  import Bitwise

  @type range :: {32 | 128, non_neg_integer(), 0..128}

  # 10/8, 172.16/12, 192.168/16, 100.64/10 (RFC 6598, used by overlay and pod
  # networks), 127/8, ::1/128 and fc00::/7.
  @private [
    {32, 0x0A00_0000, 8},
    {32, 0xAC10_0000, 12},
    {32, 0xC0A8_0000, 16},
    {32, 0x6440_0000, 10},
    {32, 0x7F00_0000, 8},
    {128, 1, 128},
    {128, 0xFC00 <<< 112, 7}
  ]

  # Cloud instance services inside those spaces: AWS answers metadata, DNS and
  # time under fd00:ec2::/32, Google Cloud answers metadata at fd20:ce::254, and
  # Alibaba Cloud answers metadata at 100.100.100.200.
  # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html
  # https://docs.cloud.google.com/compute/docs/metadata/querying-metadata
  # https://www.alibabacloud.com/help/en/ecs/user-guide/view-instance-metadata
  @metadata [
    {128, 0xFD00_0EC2 <<< 96, 32},
    {128, 0xFD20_00CE <<< 96 ||| 0x254, 128},
    {32, 0x6464_64C8, 32}
  ]

  @doc false
  @spec parse(term()) :: {:ok, [range()] | nil} | {:error, :invalid_private_ranges}
  def parse(nil), do: {:ok, nil}

  def parse([_ | _] = cidrs) do
    ranges = Enum.map(cidrs, &parse_range/1)
    if Enum.all?(ranges, &admitted?/1), do: {:ok, ranges}, else: {:error, :invalid_private_ranges}
  end

  def parse(_other), do: {:error, :invalid_private_ranges}

  @doc false
  @spec all_within?([:inet.ip_address()], [range()]) :: boolean()
  def all_within?(addresses, ranges) do
    Enum.all?(addresses, fn address ->
      {bits, value} = address |> unmap() |> integer()
      Enum.any?(ranges, &inside?({bits, value, bits}, &1))
    end)
  end

  # Host bits must be zero, so "10.20.0.1/16" is refused as a likely mistake.
  defp parse_range(cidr) when is_binary(cidr) do
    with [_, host, length] <- Regex.run(~r/\A([0-9a-fA-F:.]+)\/(0|[1-9][0-9]{0,2})\z/, cidr),
         {:ok, address} <- :inet.parse_strict_address(String.to_charlist(host)),
         {bits, value} = integer(address),
         prefix = String.to_integer(length),
         true <- prefix <= bits and rem(value, 1 <<< (bits - prefix)) == 0 do
      {bits, value, prefix}
    else
      _malformed -> :error
    end
  end

  defp parse_range(_other), do: :error

  defp admitted?(range) do
    Enum.any?(@private, &inside?(range, &1)) and
      not Enum.any?(@metadata, &(inside?(range, &1) or inside?(&1, range)))
  end

  defp inside?({bits, value, prefix}, {bits, network, length}) when prefix >= length,
    do: value >>> (bits - length) == network >>> (bits - length)

  defp inside?(_range, _other), do: false

  # A resolver may answer an IPv4 address in IPv4-mapped IPv6 form. Other
  # embedded forms (IPv4-compatible, NAT64) stay IPv6 and match no range.
  defp unmap({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: {high >>> 8, band(high, 0xFF), low >>> 8, band(low, 0xFF)}

  defp unmap(address), do: address

  defp integer(address) when tuple_size(address) == 4,
    do: {32, address |> Tuple.to_list() |> Integer.undigits(256)}

  defp integer(address) when tuple_size(address) == 8,
    do: {128, address |> Tuple.to_list() |> Integer.undigits(65_536)}
end
