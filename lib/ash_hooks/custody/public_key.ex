# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Custody.PublicKey do
  @moduledoc """
  A pinned sender public key with its host-selected asymmetric algorithm.

  Unlike `AshHooks.Custody.Key`, this value contains public verification
  material and never calls a custodian. Providers receive this struct rather
  than untyped bytes. HMAC verifiers refuse it with `KeyKindMismatch`.

  `new/2` validates the key before a source is created or updated. Kinds are
  `{:standard_webhooks, :v1a}` for a `whpk_` Ed25519 key,
  `{:standard_webhooks, :v2a, endpoint_id}` for one to eight `whpk_` keys pinned
  to a producer-assigned endpoint ID, `:ed25519`,
  `:rsa_pkcs1_sha256`, `:rsa_pkcs1_sha384`, `:rsa_pkcs1_sha512`,
  `:rsa_pss_sha256`, `:rsa_pss_sha384`, `:rsa_pss_sha512`,
  `:ecdsa_p256_sha256`, and `:ecdsa_p384_sha384`. The kind pins the digest,
  RSA padding, and ECDSA curve as well as the key family.
  """

  alias AshHooks.KeyFormat
  alias AshHooks.Provider.Signature.Key
  alias AshHooks.Signing

  @enforce_keys [:kind, :key]
  defstruct [:kind, :key]

  @type kind ::
          {:standard_webhooks, :v1a}
          | {:standard_webhooks, :v2a, String.t()}
          | :ed25519
          | :rsa_pkcs1_sha256
          | :rsa_pkcs1_sha384
          | :rsa_pkcs1_sha512
          | :rsa_pss_sha256
          | :rsa_pss_sha384
          | :rsa_pss_sha512
          | :ecdsa_p256_sha256
          | :ecdsa_p384_sha384
  @type t :: %__MODULE__{kind: kind(), key: term()}

  @p256 {1, 2, 840, 10_045, 3, 1, 7}
  @p384 {1, 3, 132, 0, 34}
  @algorithms %{
    rsa_pkcs1_sha256: {:rsa, :sha256, :pkcs1_v1_5},
    rsa_pkcs1_sha384: {:rsa, :sha384, :pkcs1_v1_5},
    rsa_pkcs1_sha512: {:rsa, :sha512, :pkcs1_v1_5},
    rsa_pss_sha256: {:rsa, :sha256, :pss},
    rsa_pss_sha384: {:rsa, :sha384, :pss},
    rsa_pss_sha512: {:rsa, :sha512, :pss},
    ecdsa_p256_sha256: {{:ecdsa, @p256}, :sha256, nil},
    ecdsa_p384_sha384: {{:ecdsa, @p384}, :sha384, nil},
    ed25519: {:ed25519, :none, nil}
  }

  @doc """
  Validates public verification material for one of the supported asymmetric
  kinds listed in the module contract. Returns `{:ok, public_key}` or
  `{:error, %AshHooks.Errors.Invalid.KeyKindMismatch{}}` when the kind or
  material is invalid or does not match.
  """
  @spec new(term(), term()) :: {:ok, t()} | {:error, struct()}
  def new(key, {:standard_webhooks, :v2a, endpoint_id} = kind) do
    with true <- Signing.valid_endpoint_id?(endpoint_id),
         keys when length(keys) in 1..8 <- List.wrap(key),
         true <- Enum.all?(keys, &match?({:ok, _}, standard_material(&1))) do
      {:ok, %__MODULE__{kind: kind, key: key}}
    else
      _ -> mismatch()
    end
  end

  def new(key, kind) do
    pin = %__MODULE__{kind: kind, key: key}
    with {:ok, _} <- decode(pin, algorithm(kind)), do: {:ok, pin}
  end

  @doc false
  @spec new(term(), term(), module() | nil) :: {:ok, t()} | {:error, struct()}
  def new(key, kind, nil), do: new(key, kind)

  def new(keys, {:standard_webhooks, :v2a, _} = kind, format) when length(keys) in 1..8,
    do: new(Enum.map(keys, &normalize_standard(&1, format)), kind)

  def new(key, {:standard_webhooks, :v2a, _} = kind, format),
    do: new(normalize_standard(key, format), kind)

  def new(key, {:standard_webhooks, :v1a} = kind, format),
    do: new(normalize_standard(key, format), kind)

  def new(key, kind, _format), do: new(key, kind)

  defp normalize_standard(value, format) do
    case KeyFormat.decode(value, format, :prefixed) do
      {:ok, :ed25519_public, key} -> KeyFormat.standard_key(:ed25519_public, key)
      _ -> nil
    end
  end

  @doc false
  def candidates(%__MODULE__{kind: {:standard_webhooks, :v2a, _}, key: keys} = pin)
      when length(keys) in 1..8,
      do: Enum.map(keys, &%{pin | key: &1})

  def candidates(%__MODULE__{} = pin), do: [pin]

  @doc false
  def matches?(%__MODULE__{kind: {:standard_webhooks, :v2a, _} = kind, key: key}, kind, stored),
    do: key in List.wrap(stored)

  def matches?(%__MODULE__{kind: kind, key: key}, kind, stored), do: key == stored
  def matches?(%__MODULE__{}, _kind, _stored), do: false

  @doc false
  def decode(%__MODULE__{} = pin, {type, _, _} = algorithm) do
    with true <- algorithm(pin.kind) == algorithm,
         {:ok, key} <- material(pin),
         {:ok, decoded} <- Key.decode(key, type) do
      {:ok, decoded}
    else
      _ -> mismatch()
    end
  end

  def decode(%__MODULE__{}, _), do: mismatch()

  defp algorithm({:standard_webhooks, :v1a}), do: {:ed25519, :none, nil}
  defp algorithm(kind), do: Map.get(@algorithms, kind)

  defp material(%{kind: {:standard_webhooks, :v1a}, key: key}), do: standard_material(key)
  defp material(%{key: key}), do: {:ok, key}

  defp standard_material("whpk_" <> encoded) do
    case Base.decode64(encoded) do
      {:ok, key} when byte_size(key) == 32 -> {:ok, key}
      _ -> :error
    end
  end

  defp standard_material(_key), do: :error
  defp mismatch, do: AshHooks.Errors.from_custody_result({:error, :kind_mismatch})
end
