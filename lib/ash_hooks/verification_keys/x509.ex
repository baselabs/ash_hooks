# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.VerificationKeys.X509 do
  @moduledoc false

  import Bitwise, only: [bsl: 2]

  alias AshHooks.Custody.PublicKey

  @san {2, 5, 29, 17}
  @key_usage {2, 5, 29, 15}
  @constraints {2, 5, 29, 19}

  def bundle(certs) when length(certs) <= 7 do
    Enum.reduce_while(certs, {:ok, []}, fn bytes, {:ok, result} ->
      with {:ok, {:cert, der, _} = cert} <- certificate(bytes),
           {:BasicConstraints, true, _} <- extension(cert, @constraints) do
        {:cont, {:ok, [der | result]}}
      else
        _ -> {:halt, {:error, :invalid_certificate}}
      end
    end)
  end

  def bundle(_certs), do: {:error, :invalid_certificate}

  def validate(bytes, trust, now_ms) do
    with {:ok, leaf} <- certificate(bytes),
         {:ok, key} <- signing_key(leaf),
         intermediates = decode_certificates(trust.intermediates),
         {:ok, expiry_ms} <- validate_path([leaf], intermediates, anchors(trust.anchors), now_ms),
         {:ok, pin} <- PublicKey.new(key, :rsa_pkcs1_sha256) do
      {:ok, pin, expiry_ms}
    else
      _ -> {:error, :invalid_certificate}
    end
  rescue
    _ -> {:error, :invalid_certificate}
  end

  defp certificate(bytes) when is_binary(bytes) and byte_size(bytes) in 1..16_384 do
    der =
      case bytes do
        "-----BEGIN CERTIFICATE-----" <> _ ->
          [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(bytes)
          der

        _ ->
          bytes
      end

    {:ok, decoded(der)}
  rescue
    _ -> {:error, :invalid_certificate}
  end

  defp certificate(_bytes), do: {:error, :invalid_certificate}

  defp signing_key({:cert, _, {:OTPCertificate, tbs, _, _}} = cert) do
    with {:OTPSubjectPublicKeyInfo, _, {:RSAPublicKey, modulus, exponent} = key} <- elem(tbs, 7),
         true <- modulus >= bsl(1, 2_047) and modulus < bsl(1, 4_096),
         true <- exponent >= 3 and rem(exponent, 2) == 1 and exponent < bsl(1, 32),
         true <- {:dNSName, ~c"sns.amazonaws.com"} in List.wrap(extension(cert, @san)),
         true <- :digitalSignature in List.wrap(extension(cert, @key_usage)),
         false <- match?({:BasicConstraints, true, _}, extension(cert, @constraints)) do
      {:ok, key}
    end
  end

  defp extension({:cert, _, {:OTPCertificate, tbs, _, _}}, oid) do
    case elem(tbs, 10) do
      :asn1_NOVALUE ->
        nil

      extensions ->
        Enum.find_value(extensions, fn
          {:Extension, ^oid, _, value} -> value
          _ -> nil
        end)
    end
  end

  defp decoded(der), do: {:cert, der, :public_key.pkix_decode_cert(der, :otp)}
  defp decode_certificates(ders), do: Enum.map(ders, &decoded/1)

  defp anchors([]), do: :public_key.cacerts_get()
  defp anchors(ders), do: decode_certificates(ders)

  defp validate_path([current | _] = chain, intermediates, anchors, time) do
    anchors
    |> Enum.find_value(fn anchor ->
      with true <- issued_by?(current, anchor),
           {:ok, _} = valid <- valid_path(anchor, chain, time) do
        valid
      else
        _ -> nil
      end
    end)
    |> case do
      {:ok, _} = result -> result
      nil -> extend_path(current, chain, intermediates, anchors, time)
    end
  end

  # An issuer is selected by subject and public key. Refuse ambiguous declared
  # paths so adversarial leaf names cannot expand work across permutations.
  defp extend_path(current, chain, intermediates, anchors, time) do
    issuers =
      Enum.filter(intermediates, fn issuer ->
        issued_by?(current, issuer) and
          match?({:ok, _}, valid_path(issuer, [current], time))
      end)

    case issuers do
      [issuer] ->
        validate_path([issuer | chain], List.delete(intermediates, issuer), anchors, time)

      _ ->
        {:error, :invalid_certificate}
    end
  end

  defp issued_by?({:cert, _, cert}, {:cert, _, issuer}),
    do: :public_key.pkix_is_issuer(cert, issuer)

  defp valid_path(anchor, chain, time) do
    with {:ok, expiry} <- validity([anchor | chain], time),
         {:ok, _} <-
           :public_key.pkix_path_validation(anchor, chain, verify_fun: {&verify_event/3, nil}) do
      {:ok, expiry}
    end
  end

  # Every certified validity period was checked against the supplied clock.
  # Only the redundant wall-clock event can be overridden.
  defp verify_event(_cert, {:bad_cert, :cert_expired}, state), do: {:valid, state}
  defp verify_event(_cert, {:bad_cert, _} = reason, _state), do: {:fail, reason}
  defp verify_event(_cert, {:extension, _}, state), do: {:unknown, state}
  defp verify_event(_cert, valid, state) when valid in [:valid, :valid_peer], do: {:valid, state}

  defp validity(certs, now_ms) do
    Enum.reduce_while(certs, {:ok, :infinity}, fn {:cert, _, {:OTPCertificate, tbs, _, _}},
                                                  {:ok, expiry} ->
      {:Validity, start, finish} = elem(tbs, 5)

      with {:ok, first} <- time(start),
           {:ok, last} <- time(finish),
           true <- now_ms >= first and now_ms <= last do
        {:cont, {:ok, min(expiry, last)}}
      else
        _ -> {:halt, {:error, :invalid_certificate}}
      end
    end)
  end

  defp time({:utcTime, value}) do
    <<year::binary-size(2), rest::binary>> = List.to_string(value)
    century = if year < "50", do: "20", else: "19"
    time({:generalTime, String.to_charlist(century <> year <> rest)})
  end

  defp time({:generalTime, value}) do
    <<year::binary-size(4), month::binary-size(2), day::binary-size(2), hour::binary-size(2),
      minute::binary-size(2), second::binary-size(2), "Z">> = List.to_string(value)

    case DateTime.from_iso8601("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}Z") do
      {:ok, date, 0} -> {:ok, DateTime.to_unix(date, :millisecond)}
      _ -> {:error, :invalid_certificate}
    end
  end
end
