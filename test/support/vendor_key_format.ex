# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.VendorKeyFormat do
  @moduledoc false
  @behaviour AshHooks.KeyFormat

  @prefixes %{
    hmac_secret: "vendor_hmac_",
    ed25519_private: "vendor_seed_",
    ed25519_public: "vendor_pub_"
  }

  @impl true
  def prefixes, do: Map.values(@prefixes)

  @impl true
  def encode(type, bytes) do
    @prefixes[type] <> Base.url_encode64(bytes, padding: false) <> "." <> checksum(bytes)
  end

  @impl true
  def decode(value) do
    with {type, prefix} <-
           Enum.find(@prefixes, fn {_, prefix} -> String.starts_with?(value, prefix) end),
         [encoded, check] <- value |> String.replace_prefix(prefix, "") |> String.split("."),
         {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         true <- check == checksum(bytes) do
      {:ok, type, bytes}
    else
      _ -> :error
    end
  end

  def invalid_checksum(key), do: key <> "0"

  defp checksum(bytes), do: Base.encode16(<<:erlang.crc32(bytes)::32>>, case: :lower)
end

defmodule AshHooks.Test.FailingKeyFormat do
  @moduledoc false
  alias AshHooks.Test.VendorKeyFormat

  def prefixes do
    if Process.get(__MODULE__) == :bad_prefixes, do: raise("key format unavailable")
    VendorKeyFormat.prefixes()
  end

  def encode(type, bytes) do
    if Process.get(__MODULE__) == :non_roundtrip,
      do: VendorKeyFormat.encode(type, bytes),
      else: respond(bytes)
  end

  def decode(value), do: respond(value)

  defp respond(value) do
    case Process.get(__MODULE__) do
      :raise -> raise ArgumentError, "unusable key " <> Base.encode64(value)
      :throw -> throw(value)
      :garbage -> {:unsupported, value}
      :unprefixed -> Base.encode64(value)
      :wrong_bytes -> {:ok, :hmac_secret, <<>>}
      :wrong_type -> {:ok, :unsupported, value}
      :wrong_size -> {:ok, :ed25519_public, <<1>>}
      :non_roundtrip -> {:ok, :hmac_secret, <<1>>}
    end
  end
end
