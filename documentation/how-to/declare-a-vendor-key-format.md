<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Declare a vendor key format

Use a vendor prefix and checksum when distributing Standard Webhooks keys
to customers. A secret scanner can use both to identify keys issued by your
service. Signing and verification still use the decoded key bytes.

## Define the format

Implement `AshHooks.KeyFormat`. Use stable, distinct prefixes for HMAC
secrets, Ed25519 seeds, and Ed25519 public keys. Each prefix needs at least
four bytes and a character outside the standard Base64 alphabet and its
padding. No prefix may start with another prefix, including the reserved
`whsec_`, `whsk_`, and `whpk_` prefixes.

This format uses unpadded Base64url and a CRC-32 checksum over the decoded
bytes. The checksum lets a scanner confirm a match. Webhook signatures
authenticate requests.

<!-- tested: vendor-key-format-module -->
```elixir
defmodule MyApp.WebhookKeyFormat do
  @behaviour AshHooks.KeyFormat

  @types [
    hmac_secret: "myco_hmac_",
    ed25519_private: "myco_seed_",
    ed25519_public: "myco_pub_"
  ]

  @impl true
  def prefixes, do: Keyword.values(@types)

  @impl true
  def encode(type, bytes) do
    Keyword.fetch!(@types, type) <>
      Base.url_encode64(bytes, padding: false) <> "." <> checksum(bytes)
  end

  @impl true
  def decode(value) do
    with {type, prefix} <-
           Enum.find(@types, fn {_, prefix} -> String.starts_with?(value, prefix) end),
         [encoded, check] <- value |> String.replace_prefix(prefix, "") |> String.split("."),
         {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         true <- check == checksum(bytes) do
      {:ok, type, bytes}
    else
      _ -> :error
    end
  end

  defp checksum(bytes), do: Base.encode16(<<:erlang.crc32(bytes)::32>>, case: :lower)
end
```

## Configure the resources

Add the format to the existing `endpoint` section.

<!-- tested: vendor-key-format-endpoint -->
```elixir
endpoint do
  key_format MyApp.WebhookKeyFormat
end
```

The endpoint issues one-time Standard Webhooks disclosures in this format.
Endpoint `material:` imports and byte resolvers accept the vendor format,
Standard Webhooks keys, and existing unprefixed Base64 HMAC keys. Keep your
stored references outside the key prefix namespace. AshHooks rejects pasted
vendor keys in reference fields and lifecycle arguments, including legacy
references. The legacy signing slot uses raw bytes for imports, resolvers,
and disclosures.

On a local inbound source, add the same option to the existing
`inbound_source` section. It controls generated-key disclosure and accepts
vendor-encoded Ed25519 pins in `public_key:`. Stored Standard Webhooks
public pins use `whpk_`, including a v2a rotation list. Pass decoded bytes to
inbound `material:` and `previous:`, even when those bytes look like Base64.

## Verify and import keys

Use `key_format:` with `AshHooks.Signing.verify/4` or with the
`algorithm: :standard_webhooks` provider scheme when a trusted key is
configured as an encoded string.

A receiver using a stock Standard Webhooks library must convert the key to
`whsec_` or `whpk_` first. Use `AshHooks.Signing.decode_key/2` to get the
bytes and the key type. Use the same decoded HMAC bytes for an inbound
`material:` import.

<!-- tested: vendor-key-format-convert -->
```elixir
{:ok, :hmac_secret, bytes} =
  AshHooks.Signing.decode_key(issued_key, key_format: MyApp.WebhookKeyFormat)

standard_key = "whsec_" <> Base.encode64(bytes)
```
