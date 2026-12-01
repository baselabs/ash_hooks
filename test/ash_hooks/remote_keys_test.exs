# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.RemoteKeysTest do
  use ExUnit.Case, async: true

  alias AshHooks.Custody.PublicKey
  alias AshHooks.RemoteKeyProfile
  alias AshHooks.VerificationKeys.{Jwks, Jws, StrictJson}

  test "an exact HTTPS destination and bounded policy are enrolled before DNS" do
    assert {:ok, profile} = RemoteKeyProfile.validate(profile())
    assert {:ok, destination} = RemoteKeyProfile.destination(profile, profile.url)
    assert destination.path_prefix == "/jwks"

    for url <- [
          "http://keys.example.com/jwks",
          "https://127.0.0.1/jwks",
          "https://keys.example.com/jwks#other",
          "https://user@keys.example.com/jwks",
          "https://keys.example.com/a/%2e%2e/jwks"
        ] do
      assert {:error, _} = RemoteKeyProfile.validate(%{profile() | url: url})
    end

    assert {:error, _} =
             RemoteKeyProfile.destination(profile, "https://other.example.com/jwks")

    assert {:error, _} = RemoteKeyProfile.validate(%{profile() | timeout_ms: 2_001})

    assert {:error, _} =
             RemoteKeyProfile.validate(%{profile() | algorithms: [:ed25519, :ed25519]})

    assert {:error, _} = RemoteKeyProfile.validate(%{profile() | algorithms: [:hmac_sha256]})
    assert {:error, _} = RemoteKeyProfile.validate(%{profile() | algorithms: []})

    assert {:error, _} =
             RemoteKeyProfile.validate(%{profile() | algorithms: List.duplicate(:ed25519, 10)})

    assert {:error, _} =
             RemoteKeyProfile.validate(%{
               profile()
               | url: "https://example.org/" <> String.duplicate("p", 2_048)
             })
  end

  test "profile inspection omits enrollment values and TLS trust anchors" do
    profile = %{profile() | topics: ["private-topic"], tls_cacerts: ["private-trust-anchor"]}
    rendered = inspect(profile)

    assert rendered =~ "authority:"
    assert rendered =~ "sender"

    for field <- [:url, :issuer, :audience] do
      refute rendered =~ Map.fetch!(profile, field)
    end

    refute rendered =~ "private-topic"
    refute rendered =~ "private-trust-anchor"
  end

  test "strict decoding rejects escaped duplicate keys, excess depth and oversized scalars" do
    assert {:ok, %{"a" => [%{}, [], 1, 1.5, nil, true]}} =
             StrictJson.decode(~s({"a":[{},[],1,1.5,null,true]}) <> "\n\t ")

    for bytes <- [
          ~S({"kid":"a","\u006bid":"b"}),
          String.duplicate("[", 33) <> String.duplicate("]", 33),
          ~s(") <> String.duplicate("a", 65_537) <> ~s("),
          String.duplicate("1", 129),
          ~s({"a": 1} nope),
          <<255>>
        ] do
      assert {:error, :malformed_payload} = StrictJson.decode(bytes)
    end
  end

  test "JWKS validates every public key and its metadata before offering a key" do
    {public, _private} = :crypto.generate_key(:eddsa, :ed25519)
    jwk = %{"kid" => "current", "kty" => "OKP", "crv" => "Ed25519", "x" => encode(public)}

    assert {:ok, %{"current" => %{ed25519: %PublicKey{key: ^public}}}} =
             Jwks.decode(encode_jwks([jwk]), [:ed25519])

    assert {:ok, %{}} = Jwks.decode(encode_jwks([]), [:ed25519])

    for keys <- [
          [jwk, jwk],
          [%{jwk | "kty" => "oct"}],
          [%{jwk | "crv" => "X25519"}],
          [%{jwk | "x" => encode(<<1>>)}],
          [%{jwk | "x" => String.duplicate("*", 43)}],
          [Map.delete(jwk, "kid")],
          [Map.put(jwk, "d", "private")],
          [Map.put(jwk, "use", "enc")],
          [Map.put(jwk, "alg", "ES256")],
          [Map.put(jwk, "key_ops", ["verify", "sign"])],
          [Map.put(jwk, "kid", String.duplicate("a", 129))],
          List.duplicate(jwk, 33)
        ] do
      assert {:error, :invalid_key_set} = Jwks.decode(encode_jwks(keys), [:ed25519])
    end

    assert {:error, :invalid_key_set} =
             Jwks.decode(~s({"keys":[{"kid":"a","kid":"b"}]}), [:ed25519])
  end

  test "RSA modulus and exponent are bounded, canonical public integers" do
    rsa = :public_key.generate_key({:rsa, 2_048, 65_537})
    modulus = elem(rsa, 2)
    exponent = elem(rsa, 3)

    jwk = %{
      "kid" => "rsa",
      "kty" => "RSA",
      "alg" => "PS256",
      "n" => encode(:binary.encode_unsigned(modulus)),
      "e" => encode(:binary.encode_unsigned(exponent))
    }

    assert {:ok,
            %{"rsa" => %{rsa_pss_sha256: %PublicKey{key: {:RSAPublicKey, ^modulus, ^exponent}}}}} =
             Jwks.decode(encode_jwks([jwk]), [:rsa_pss_sha256, :rsa_pkcs1_sha256])

    for changed <- [
          %{jwk | "e" => encode(<<2>>)},
          %{jwk | "e" => encode(<<0, 3>>)},
          %{jwk | "n" => encode(<<255>>)},
          %{jwk | "n" => encode(<<1, 1::4096>>)}
        ] do
      assert {:error, :invalid_key_set} = Jwks.decode(encode_jwks([changed]), [:rsa_pss_sha256])
    end
  end

  test "EC coordinates must have the full declared width and form a point on the declared curve" do
    for {curve, label, size, kind} <- [
          {:secp256r1, "P-256", 32, :ecdsa_p256_sha256},
          {:secp384r1, "P-384", 48, :ecdsa_p384_sha384}
        ] do
      {<<4, x::binary-size(size), y::binary-size(size)>>, _} = :crypto.generate_key(:ecdh, curve)
      jwk = %{"kid" => "ec", "kty" => "EC", "crv" => label, "x" => encode(x), "y" => encode(y)}
      assert {:ok, %{"ec" => %{^kind => %PublicKey{}}}} = Jwks.decode(encode_jwks([jwk]), [kind])

      zeros = encode(:binary.copy(<<0>>, size))

      for bad <- [%{jwk | "y" => encode(<<0>>)}, %{jwk | "x" => zeros, "y" => zeros}] do
        assert {:error, :invalid_key_set} = Jwks.decode(encode_jwks([bad]), [kind])
      end
    end
  end

  test "compact JWS preflight enforces the P-384 and RSA signature widths" do
    claims = %{"iss" => "issuer", "aud" => "deployment"}
    p384 = :ecdsa_p384_sha384
    p384_input = jws_input(p384, claims)
    {_public, private} = :crypto.generate_key(:ecdh, :secp384r1)
    der = :crypto.sign(:ecdsa, :sha384, p384_input, [private, :secp384r1])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)

    rsa = :rsa_pkcs1_sha256
    rsa_input = jws_input(rsa, claims)
    private = :public_key.generate_key({:rsa, 2_048, 65_537})

    for {kind, input, signature} <- [
          {p384, p384_input, <<r::384, s::384>>},
          {rsa, rsa_input, :public_key.sign(rsa_input, :sha256, private)}
        ] do
      assert {:ok, %Jws{kid: "current", claims: ^claims}} =
               Jws.candidate(input <> "." <> encode(signature), &StrictJson.decode/1, kind)

      for invalid <- [<<>>, binary_part(signature, 1, byte_size(signature) - 1)] do
        assert {:error, :invalid_signature} =
                 Jws.candidate(input <> "." <> encode(invalid), &StrictJson.decode/1, kind)
      end
    end
  end

  defp jws_input(kind, claims) do
    header = %{"alg" => Jwks.algorithm(kind), "kid" => "current"}
    Enum.map_join([header, claims], ".", &(&1 |> Jason.encode!() |> encode()))
  end

  defp encode_jwks(keys), do: Jason.encode!(%{"keys" => keys})
  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)

  defp profile do
    %RemoteKeyProfile{
      name: :sender,
      authority: "sender",
      trust_revision: 1,
      url: "https://keys.example.com/jwks",
      issuer: "issuer",
      audience: "deployment",
      algorithms: [:ed25519]
    }
  end
end

defmodule AshHooks.RemoteKeyLoopbackSeamTest do
  use ExUnit.Case, async: false

  alias AshHooks.RemoteKeyProfile

  test "allow_loopback? is accepted in :test and refused in any other Mix environment" do
    profile = %RemoteKeyProfile{
      name: :publisher,
      authority: "publisher",
      trust_revision: 1,
      format: :jwks,
      url: "https://localhost:4443/keys",
      issuer: "publisher",
      audience: "deployment",
      algorithms: [:ed25519],
      allow_loopback?: true
    }

    assert {:ok, _} = RemoteKeyProfile.validate(profile)
    Mix.env(:dev)

    assert {:error, "allow_loopback? is the loopback test seam; refusing it outside :test"} =
             RemoteKeyProfile.validate(profile)
  after
    Mix.env(:test)
  end

  test "fixture_time_ms is accepted in :test and refused in other Mix environments" do
    profile = %{x509_profile() | fixture_time_ms: 0}

    assert {:ok, _} = RemoteKeyProfile.validate(profile)
    Mix.env(:dev)

    assert {:error, "fixture_time_ms is the test clock; refusing it outside :test"} =
             RemoteKeyProfile.validate(profile)
  after
    Mix.env(:test)
  end

  test "fixture_port is accepted in :test and refused in other Mix environments" do
    profile = %{x509_profile() | fixture_port: 8443, allow_loopback?: true}

    assert {:ok, _} = RemoteKeyProfile.validate(profile)
    Mix.env(:dev)

    assert {:error, "fixture_port is the test HTTPS port; refusing it outside :test"} =
             RemoteKeyProfile.validate(profile)
  after
    Mix.env(:test)
  end

  defp x509_profile do
    %RemoteKeyProfile{
      name: :publisher,
      authority: "publisher",
      trust_revision: 1,
      format: :x509,
      partition: :aws,
      algorithms: [:rsa_pkcs1_sha256],
      topics: ["arn:aws:sns:us-east-2:111122223333:events"]
    }
  end
end
