# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.V2aSigningTest do
  use ExUnit.Case, async: true

  alias AshHooks.Custody.PublicKey
  alias AshHooks.Errors.Invalid.KeyKindMismatch
  alias AshHooks.Provider.Scheme
  alias AshHooks.Signing

  defmodule StandardProvider do
    use AshHooks.Provider, verify: [algorithm: :standard_webhooks]
  end

  defmodule StructContext do
    defstruct [:headers]
  end

  @endpoint "ep_2fVZdC8Kx9TR4ZoCqHWt3NnLgRb"
  @id "msg_2KWPBgLlAfxdpx2AI54pPJ85f4W"
  @ts 1_674_087_231
  @payload ~s({"type":"contact.created","timestamp":"2022-11-03T20:26:10.344522Z","data":{"id":"1f81eb52-5198-4599-803e-771906343485"}})
  @signature "v2a,kG9XaxZjAEpKB8KeQQb5G1Xp73YH5Rf5gxoWe7cg1kYMiyspdtZXe9w+dAwKeOurAwxfqmlOG/QR4m9s37DzAg=="

  test "the published Standard Webhooks v2a example verifies with its pinned endpoint ID" do
    public = "whpk_" <> "uWKK13PfwqyOgrqT0OrWKcS2uVD7e89+oUKnkoPjx7w="
    headers = headers(@signature)

    assert {:ok, %{id: @id, timestamp: @ts}} =
             Signing.verify(@payload, headers, public, now: @ts, endpoint_id: @endpoint)

    assert {:error, :invalid_signature} =
             Signing.verify(@payload, headers, public, now: @ts, endpoint_id: "second-endpoint")

    assert {:error, :invalid_signature} = Signing.verify(@payload, headers, public, now: @ts)
  end

  test "the signing helpers produce the published digest and pure Ed25519 signature" do
    seed = "whsk_" <> "4uKPjji/dhB8w6GW3YYDnIMYvXcdHrvH6lidTr4Z+EY="
    digest = Signing.v2a_digest(@endpoint, @id, @ts, @payload)
    assert Base.encode64(digest) == "YXCi5iN+rjB+iEb6bvg1XbWbVBL+r2S+as3k3n1Ih/A="
    assert "v2a," <> Base.encode64(Signing.sign_digest(digest, seed)) == @signature
    assert Signing.sign_v2a(@endpoint, @id, @ts, @payload, seed) == @signature

    for endpoint <- ["", "invalid.id"], do: assert_invalid_endpoint(endpoint, seed)

    assert_raise ArgumentError, ~r/msg_id/, fn ->
      Signing.sign_v2a(@endpoint, "invalid.id", @ts, @payload, seed)
    end
  end

  test "verification tries rotation keys and never falls back to v1a for a v2a pin" do
    {public, secret} = pair()
    {other, _} = pair()
    v1a = Signing.sign_ed25519(@id, @ts, @payload, secret)
    v2a = Signing.sign_v2a(@endpoint, @id, @ts, @payload, secret)

    opts = [now: @ts, endpoint_id: @endpoint]

    assert {:ok, %{id: @id}} =
             Signing.verify(@payload, headers(v1a <> " " <> v2a), [other, public], opts)

    assert {:error, :invalid_signature} = Signing.verify(@payload, headers(v1a), public, opts)
    assert {:error, :invalid_signature} = Signing.verify(@payload, headers(v2a), [other], opts)
    assert {:error, :invalid_secret} = Signing.verify(@payload, headers(v2a), [], opts)

    for endpoint <- [nil, "", "invalid.id"] do
      assert {:error, :invalid_endpoint_id} =
               Signing.verify(@payload, headers(v2a), public, endpoint_id: endpoint, now: @ts)
    end
  end

  test "v2a refuses ambiguous framing, missing headers, and malformed entries" do
    {public, secret} = pair()

    for {id, timestamp} <- [{"", @ts}, {"ambiguous.id", @ts}, {@id, 0}] do
      digest = :crypto.hash(:sha256, "#{@endpoint}.#{id}.#{timestamp}.#{@payload}")
      signature = "v2a," <> Base.encode64(Signing.sign_digest(digest, secret))

      headers = %{
        headers(signature)
        | "webhook-id" => id,
          "webhook-timestamp" => Integer.to_string(timestamp)
      }

      assert {:error, :invalid_signature} =
               Signing.verify(@payload, headers, public, now: @ts, endpoint_id: @endpoint)
    end

    for signature <- ["v2a,!", "v2a," <> Base.encode64(<<0::8>>)] do
      assert {:error, :invalid_signature} =
               Signing.verify(@payload, headers(signature), public,
                 now: @ts,
                 endpoint_id: @endpoint
               )
    end

    assert {:error, :missing_header} =
             Signing.verify(@payload, %{}, public, now: @ts, endpoint_id: @endpoint)

    assert {:error, :invalid_signature} = StandardProvider.verify_signature(@payload, %{}, public)

    assert {:error, :invalid_signature} =
             StandardProvider.verify_signature(@payload, context("v2a,"), :untyped)

    assert {:error, :invalid_signature} =
             StandardProvider.verify_signature(nil, context("v2a,"), public)

    assert {:error, :invalid_secret} = Signing.verify(@payload, %{}, :untyped)
  end

  test "the generated scheme uses the trusted key kind for both the version and input" do
    {public, secret} = pair()
    {other, _} = pair()
    symmetric = Signing.generate_secret()
    v1 = Signing.sign(@id, @ts, @payload, symmetric)
    v1a = Signing.sign_ed25519(@id, @ts, @payload, secret)
    v2a = Signing.sign_v2a(@endpoint, @id, @ts, @payload, secret)

    assert {:ok, v1a_pin} = PublicKey.new(public, {:standard_webhooks, :v1a})
    assert {:ok, v2a_pin} = PublicKey.new([other, public], {:standard_webhooks, :v2a, @endpoint})
    assert {:ok, single_pin} = PublicKey.new(public, {:standard_webhooks, :v2a, @endpoint})

    for {signature, key} <- [
          {v1, symmetric},
          {v1a, public},
          {v1a <> " " <> v2a, v1a_pin},
          {v1a <> " " <> v2a, v2a_pin},
          {v2a, single_pin}
        ] do
      assert :ok = StandardProvider.verify_signature(@payload, context(signature), key)
    end

    for {signature, key} <- [{v1a, v2a_pin}, {v2a, v1a_pin}, {v2a, public}, {v1, v1a_pin}] do
      assert {:error, :invalid_signature} =
               StandardProvider.verify_signature(@payload, context(signature), key)
    end

    assert {:error, :stale_timestamp} =
             StandardProvider.verify_signature(
               @payload,
               %{context(v2a) | now_ms: (@ts + 301) * 1000},
               v2a_pin
             )

    assert {:error, :no_webhook_secret} =
             StandardProvider.verify_signature(@payload, context(v2a), [])

    assert {:error, %KeyKindMismatch{}} =
             StandardProvider.verify_signature(@payload, context(v2a), %PublicKey{
               kind: :ed25519,
               key: public
             })
  end

  test "Standard Webhooks declares its own fields and refuses incompatible options" do
    assert StandardProvider.timestamp_header() == "webhook-timestamp"

    # The signature also spans the ID and timestamp, so tenant routing from the
    # body stays refused, as it is for the equivalent explicit scheme.
    refute Scheme.covers_body?(StandardProvider.__ash_hooks_scheme__())

    for option <- [
          signature: {:header, "x-custom"},
          signed_input: :body,
          encoding: :base64,
          ecdsa_format: :der,
          key_prefix: "whpk_",
          key_encoding: :raw,
          timestamp: {:header, "x-custom"},
          timestamp_unit: :seconds,
          signed_timestamp: {:timestamp, 60, 5, 0}
        ] do
      assert_raise Spark.Options.ValidationError, fn ->
        Scheme.new!([{:algorithm, :standard_webhooks}, option])
      end
    end

    assert_raise Spark.Options.ValidationError, fn -> Scheme.new!(algorithm: :ed25519) end
  end

  test "a pin never matches a stored key of another kind" do
    {public, _} = pair()
    {:ok, pin} = PublicKey.new(public, {:standard_webhooks, :v1a})

    assert PublicKey.matches?(pin, {:standard_webhooks, :v1a}, public)
    refute PublicKey.matches?(pin, {:standard_webhooks, :v2a, @endpoint}, public)
  end

  test "a context that cannot be read is refused instead of raising" do
    public = "whpk_" <> "uWKK13PfwqyOgrqT0OrWKcS2uVD7e89+oUKnkoPjx7w="
    {:ok, pin} = PublicKey.new(public, {:standard_webhooks, :v2a, @endpoint})
    headers = headers(@signature)
    opts = [algorithm: :standard_webhooks]

    assert :ok = Scheme.verify(@payload, %{headers: headers, now_ms: @ts * 1000}, pin, opts)

    assert {:error, :invalid_signature} =
             Scheme.verify(@payload, %StructContext{headers: headers}, pin, opts)
  end

  test "a v2a pin requires one to eight valid public keys and an undotted endpoint ID" do
    {public, _} = pair()
    kind = {:standard_webhooks, :v2a, @endpoint}

    assert {:ok, %PublicKey{key: keys}} = PublicKey.new(List.duplicate(public, 8), kind)
    assert length(keys) == 8

    for material <- [[], List.duplicate(public, 9), [public, nil], "whpk_invalid", nil] do
      assert {:error, %KeyKindMismatch{}} = PublicKey.new(material, kind)
    end

    for id <- [nil, "", "dotted.id"] do
      assert {:error, %KeyKindMismatch{}} =
               PublicKey.new(public, {:standard_webhooks, :v2a, id})
    end
  end

  defp assert_invalid_endpoint(endpoint, seed) do
    assert_raise ArgumentError, ~r/endpoint_id/, fn ->
      Signing.sign_v2a(endpoint, @id, @ts, @payload, seed)
    end
  end

  defp pair do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    {"whpk_" <> Base.encode64(public), "whsk_" <> Base.encode64(private)}
  end

  defp context(signature), do: %{headers: headers(signature), now_ms: @ts * 1000}

  defp headers(signature) do
    %{
      "webhook-id" => @id,
      "webhook-timestamp" => Integer.to_string(@ts),
      "webhook-signature" => signature
    }
  end
end
