# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyFormat do
  @moduledoc """
  Encodes Standard Webhooks key material for display and exchange.

  A format declares its prefixes and translates between strings and decoded
  bytes. Each prefix must be at least four bytes, contain a character outside
  the standard Base64 alphabet and padding, and be disjoint in both directions
  from every other prefix and from `whsec_`, `whsk_`, and `whpk_`.

  Use the same prefixes for the lifetime of the format. Decode only your
  declared prefixes and check the checksum before returning bytes. A declined
  vendor key stays invalid. AshHooks handles the Standard Webhooks encodings
  separately. See [Declare a vendor key format](declare-a-vendor-key-format.md).
  """

  @type key_type :: :hmac_secret | :ed25519_private | :ed25519_public

  @callback encode(key_type(), binary()) :: String.t()
  @callback decode(String.t()) :: {:ok, key_type(), binary()} | :error
  @callback prefixes() :: [String.t()]

  @standard [
    hmac_secret: "whsec_",
    ed25519_private: "whsk_",
    ed25519_public: "whpk_"
  ]
  @standard_prefixes Keyword.values(@standard)

  @doc false
  def prefixes(nil), do: {:ok, []}

  def prefixes(format) when is_atom(format) do
    with true <- Code.ensure_loaded?(format),
         true <- function_exported?(format, :encode, 2) and function_exported?(format, :decode, 1),
         {:ok, [_ | _] = prefixes} when is_list(prefixes) <- invoke(format, :prefixes, []),
         true <- Enum.all?(prefixes, &valid_prefix?/1),
         true <- disjoint?(prefixes ++ @standard_prefixes) do
      {:ok, prefixes}
    else
      _ -> :error
    end
  end

  def prefixes(_), do: :error

  @doc false
  def reference_prefixes(format) do
    with {:ok, prefixes} <- prefixes(format), do: {:ok, @standard_prefixes ++ prefixes}
  end

  @doc false
  def standard_key(type, bytes), do: Keyword.fetch!(@standard, type) <> Base.encode64(bytes)

  @doc false
  def encode(type, bytes, nil), do: {:ok, standard_key(type, bytes)}

  def encode(type, bytes, format) do
    with {:ok, prefixes} <- prefixes(format),
         {:ok, value} when is_binary(value) <- invoke(format, :encode, [type, bytes]),
         true <- String.starts_with?(value, prefixes),
         {:ok, ^type, ^bytes} <- decode_vendor(format, value) do
      {:ok, value}
    else
      _ -> {:error, :invalid_key_format}
    end
  end

  @doc false
  def decode(value, format, mode \\ :allow_unprefixed)

  def decode(value, format, mode) when is_binary(value) do
    with {:ok, prefixes} <- prefixes(format) do
      if String.starts_with?(value, prefixes),
        do: decode_vendor(format, value),
        else: decode_standard(value, mode)
    end
  end

  def decode(_value, _format, _mode), do: :error

  defp decode_vendor(format, value) do
    with {:ok, {:ok, type, bytes}} <- invoke(format, :decode, [value]),
         true <- valid_bytes?(type, bytes) do
      {:ok, type, bytes}
    else
      _ -> :error
    end
  end

  defp decode_standard(value, mode) do
    case Enum.find(@standard, fn {_, prefix} -> String.starts_with?(value, prefix) end) do
      {type, prefix} -> decode_base64(type, String.replace_prefix(value, prefix, ""))
      nil when mode == :allow_unprefixed -> decode_base64(:hmac_secret, value)
      nil -> :error
    end
  end

  defp decode_base64(type, encoded) do
    result =
      case Base.decode64(encoded) do
        :error -> Base.decode64(encoded, padding: false)
        decoded -> decoded
      end

    with {:ok, bytes} <- result, true <- valid_bytes?(type, bytes) do
      {:ok, type, bytes}
    else
      _ -> :error
    end
  end

  defp valid_bytes?(:hmac_secret, bytes), do: is_binary(bytes) and bytes != ""

  defp valid_bytes?(type, bytes) when type in [:ed25519_private, :ed25519_public],
    do: is_binary(bytes) and byte_size(bytes) == 32

  defp valid_bytes?(_type, _bytes), do: false

  defp valid_prefix?(prefix) do
    is_binary(prefix) and byte_size(prefix) >= 4 and
      :binary.bin_to_list(prefix)
      |> Enum.any?(fn char ->
        char not in ?A..?Z and char not in ?a..?z and char not in ?0..?9 and
          char not in [?+, ?/, ?=]
      end)
  end

  defp disjoint?([]), do: true

  defp disjoint?([prefix | rest]) do
    Enum.all?(rest, fn other ->
      not String.starts_with?(prefix, other) and not String.starts_with?(other, prefix)
    end) and disjoint?(rest)
  end

  defp invoke(format, callback, args) do
    {:ok, apply(format, callback, args)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
