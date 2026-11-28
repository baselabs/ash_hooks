defmodule AshHooks.VerificationKeys.Jwks do
  @moduledoc false

  alias AshHooks.Custody.PublicKey
  alias AshHooks.RemoteKeyProfile
  alias AshHooks.VerificationKeys.StrictJson

  @rsa [
    rsa_pkcs1_sha256: "RS256",
    rsa_pkcs1_sha384: "RS384",
    rsa_pkcs1_sha512: "RS512",
    rsa_pss_sha256: "PS256",
    rsa_pss_sha384: "PS384",
    rsa_pss_sha512: "PS512"
  ]
  @ec [ecdsa_p256_sha256: "ES256", ecdsa_p384_sha384: "ES384"]
  @algorithms Map.new(@rsa ++ @ec ++ [ed25519: "EdDSA"])
  @private_fields ~w(d p q dp dq qi oth k)

  def algorithm(kind), do: @algorithms[kind]

  def algorithms?(kinds) do
    length(kinds) in 1..map_size(@algorithms) and
      Enum.uniq(kinds) == kinds and Enum.all?(kinds, &Map.has_key?(@algorithms, &1))
  end

  def decode(bytes, algorithms) do
    case StrictJson.decode(bytes) do
      {:ok, %{"keys" => keys}} when is_list(keys) and length(keys) <= 32 ->
        Enum.reduce_while(keys, {:ok, %{}}, &insert(&1, &2, algorithms))

      _ ->
        invalid()
    end
  end

  defp insert(%{"kid" => kid} = jwk, {:ok, keys}, algorithms) do
    with false <- Map.has_key?(keys, kid),
         true <- RemoteKeyProfile.identifier?(kid, 128),
         true <- allowed_usage?(jwk),
         {:ok, material, kinds} <- material(jwk),
         compatible when compatible != [] <- Enum.filter(kinds, &compatible?(jwk, &1, algorithms)),
         {:ok, pins} <- pins(material, compatible) do
      {:cont, {:ok, Map.put(keys, :binary.copy(kid), pins)}}
    else
      _ -> {:halt, invalid()}
    end
  end

  defp insert(_jwk, _keys, _algorithms), do: {:halt, invalid()}

  defp allowed_usage?(jwk) do
    Map.get(jwk, "use", "sig") == "sig" and
      Map.get(jwk, "key_ops", ["verify"]) == ["verify"] and
      not Enum.any?(@private_fields, &Map.has_key?(jwk, &1))
  end

  defp compatible?(jwk, kind, algorithms),
    do: kind in algorithms and Map.get(jwk, "alg", @algorithms[kind]) == @algorithms[kind]

  defp pins(material, kinds) do
    Enum.reduce(kinds, {:ok, %{}}, fn kind, {:ok, pins} ->
      {:ok, pin} = PublicKey.new(material, kind)
      {:ok, Map.put(pins, kind, pin)}
    end)
  end

  defp material(%{"kty" => "RSA", "n" => n, "e" => e}) do
    with {:ok, <<first, _::binary>> = modulus} when first > 0 <- segment(n, 683),
         true <- valid_modulus?(modulus, first),
         {:ok, <<head, _::binary>> = exponent} when head > 0 <- segment(e, 6),
         value <- :binary.decode_unsigned(exponent),
         true <- value in 3..4_294_967_295 and rem(value, 2) == 1 do
      {:ok, {:RSAPublicKey, :binary.decode_unsigned(modulus), value}, Keyword.keys(@rsa)}
    else
      _ -> invalid()
    end
  end

  defp material(%{"kty" => "EC", "crv" => "P-256", "x" => x, "y" => y}),
    do: ec(x, y, :secp256r1, {1, 2, 840, 10_045, 3, 1, 7}, 32, :ecdsa_p256_sha256)

  defp material(%{"kty" => "EC", "crv" => "P-384", "x" => x, "y" => y}),
    do: ec(x, y, :secp384r1, {1, 3, 132, 0, 34}, 48, :ecdsa_p384_sha384)

  defp material(%{"kty" => "OKP", "crv" => "Ed25519", "x" => x}) do
    case segment(x, 43) do
      {:ok, <<_::256>> = key} -> {:ok, key, [:ed25519]}
      _ -> invalid()
    end
  end

  defp material(_), do: invalid()

  defp valid_modulus?(modulus, first) do
    size = byte_size(modulus)
    (size in 257..512 or (size == 256 and first >= 128)) and rem(:binary.last(modulus), 2) == 1
  end

  defp ec(x, y, curve, oid, size, kind) do
    with {:ok, xb} when byte_size(xb) == size <- segment(x, 64),
         {:ok, yb} when byte_size(yb) == size <- segment(y, 64),
         true <- on_curve?(curve, :binary.decode_unsigned(xb), :binary.decode_unsigned(yb)) do
      {:ok, {{:ECPoint, <<4, xb::binary, yb::binary>>}, {:namedCurve, oid}}, [kind]}
    else
      _ -> invalid()
    end
  end

  defp on_curve?(curve, x, y) do
    {{:prime_field, field}, {a, b, _seed}, _base, _order, _cofactor} = :crypto.ec_curve(curve)
    p = :binary.decode_unsigned(field)
    a = :binary.decode_unsigned(a)
    b = :binary.decode_unsigned(b)
    x < p and y < p and rem(y * y, p) == rem(x * x * x + a * x + b, p)
  end

  defp invalid, do: {:error, :invalid_key_set}

  defp segment(value, limit) when is_binary(value) and byte_size(value) in 1..limit do
    case Base.url_decode64(value, padding: false) do
      {:ok, bytes} ->
        if Base.url_encode64(bytes, padding: false) == value, do: {:ok, bytes}, else: :error

      :error ->
        :error
    end
  end

  defp segment(_value, _limit), do: :error
end
