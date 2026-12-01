# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.VerificationKeys.Jws do
  @moduledoc false

  alias AshHooks.RemoteKeyProfile
  alias AshHooks.VerificationKeys.Jwks

  @enforce_keys [:kid, :kind, :claims]
  defstruct @enforce_keys

  def candidate(body, decoder, kinds) do
    with {:ok, header, encoded_claims, encoded_signature} <- parts(body),
         {:ok, kid, kind} <- protected_key(header, decoder, List.wrap(kinds)),
         {:ok, signature} <- segment(encoded_signature, 683),
         true <- signature_size?(kind, byte_size(signature)),
         {:ok, claims_bytes} <- segment(encoded_claims, 1_048_576),
         {:ok, claims} when is_map(claims) <- decoder.(claims_bytes) do
      {:ok, %__MODULE__{kid: kid, kind: kind, claims: claims}}
    else
      _ -> invalid()
    end
  end

  def kid(body, decoder, kind) do
    with {:ok, header, _payload, _signature} <- parts(body),
         {:ok, kid, ^kind} <- protected_key(header, decoder, [kind]) do
      {:ok, {:kid, kid}}
    end
  end

  def bound?(%__MODULE__{claims: %{"iss" => issuer, "aud" => audience}}, issuer, audience)
      when is_binary(audience),
      do: true

  def bound?(%__MODULE__{claims: %{"iss" => issuer, "aud" => [audience]}}, issuer, audience)
      when is_binary(audience),
      do: true

  def bound?(_candidate, _issuer, _audience), do: false

  defp parts(body) do
    with [header, rest] <- :binary.split(body, "."),
         [claims, signature] <- :binary.split(rest, ".") do
      {:ok, header, claims, signature}
    else
      _ -> invalid()
    end
  end

  defp protected_key(header, decoder, kinds) do
    with {:ok, bytes} <- segment(header, 4_096),
         {:ok, %{"kid" => kid, "alg" => alg} = protected} when is_binary(alg) <-
           decoder.(bytes),
         kind when not is_nil(kind) <- Enum.find(kinds, &(Jwks.algorithm(&1) == alg)),
         true <- RemoteKeyProfile.identifier?(kid, 128),
         true <- allowed_extensions?(protected) do
      {:ok, kid, kind}
    else
      _ -> invalid()
    end
  end

  defp allowed_extensions?(protected) do
    Map.get(protected, "crit", []) == [] and Map.get(protected, "b64", true) == true
  end

  defp signature_size?(kind, size) when kind in [:ed25519, :ecdsa_p256_sha256], do: size == 64
  defp signature_size?(:ecdsa_p384_sha384, size), do: size == 96
  defp signature_size?(_rsa, size), do: size in 256..512

  defp segment(encoded, limit) when byte_size(encoded) in 1..limit//1 do
    case Base.url_decode64(encoded, padding: false) do
      {:ok, bytes} ->
        if Base.url_encode64(bytes, padding: false) == encoded, do: {:ok, bytes}, else: :error

      :error ->
        :error
    end
  end

  defp segment(_encoded, _limit), do: :error
  defp invalid, do: {:error, :invalid_signature}
end
