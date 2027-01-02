# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyFormatTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias AshHooks.Provider.Scheme
  alias AshHooks.Signing
  alias AshHooks.Test.{Dsl, FailingKeyFormat, VendorKeyFormat}

  defmodule VendorProvider do
    use AshHooks.Provider,
      verify: [algorithm: :standard_webhooks, key_format: VendorKeyFormat]
  end

  @opts [key_format: VendorKeyFormat]
  @id "message"
  @endpoint "endpoint"
  @time 1_800_000_000
  @body "{}"

  test "round trips each vendor key type and signs the same bytes as the standard encodings" do
    hmac = Signing.generate_secret(@opts)
    {private, public} = Signing.generate_signing_keypair(@opts)

    assert {:ok, :hmac_secret, <<_::256>> = secret} = Signing.decode_key(hmac, @opts)
    assert {:ok, :ed25519_private, <<_::256>> = seed} = Signing.decode_key(private, @opts)
    assert {:ok, :ed25519_public, <<_::256>> = ed_public} = Signing.decode_key(public, @opts)
    assert {^ed_public, _} = :crypto.generate_key(:eddsa, :ed25519, seed)

    standard = "whsec_" <> Base.encode64(secret)
    standard_private = "whsk_" <> Base.encode64(seed)
    standard_public = "whpk_" <> Base.encode64(ed_public)

    assert Signing.sign(@id, @time, @body, hmac, @opts) ==
             Signing.sign(@id, @time, @body, standard)

    assert Signing.sign_ed25519(@id, @time, @body, private, @opts) ==
             Signing.sign_ed25519(@id, @time, @body, standard_private)

    digest = Signing.v2a_digest(@endpoint, @id, @time, @body)

    assert Signing.sign_digest(digest, private, @opts) ==
             Signing.sign_digest(digest, standard_private)

    assert Signing.display_fingerprint(hmac, @opts) == Signing.display_fingerprint(standard)

    assert Signing.display_fingerprint(private, @opts) ==
             Signing.display_fingerprint(standard_public)

    assert Signing.display_fingerprint(public, @opts) ==
             Signing.display_fingerprint(standard_public)

    headers = Signing.headers(@id, @time, @body, @opts ++ [whsec: hmac, whsk: private])
    opts = [now: @time] ++ @opts

    for key <- [hmac, standard, Base.encode64(secret, padding: false), public, standard_public] do
      assert {:ok, %{id: @id, timestamp: @time}} = Signing.verify(@body, headers, key, opts)
    end

    signature = Signing.sign_v2a(@endpoint, @id, @time, @body, private, @opts)
    headers = %{headers | "webhook-signature" => signature}

    assert {:ok, _} =
             Signing.verify(
               @body,
               headers,
               [standard_public, public],
               opts ++ [endpoint_id: @endpoint]
             )

    assert {:error, :invalid_signature} = Signing.verify(@body, headers, public, opts)

    assert Signing.headers_for_mode(
             :dual,
             @id,
             @time,
             @body,
             @opts ++ [whsec: hmac, legacy_secret: secret]
           ) ==
             Signing.headers_for_mode(:dual, @id, @time, @body,
               whsec: standard,
               legacy_secret: secret
             )
  end

  test "bad checksums and wrong key roles are refused" do
    hmac = VendorKeyFormat.encode(:hmac_secret, :crypto.strong_rand_bytes(32))
    invalid = VendorKeyFormat.invalid_checksum(hmac)
    {private, public} = Signing.generate_signing_keypair()
    headers = Signing.headers(@id, @time, @body, whsk: private)

    assert {:error, :invalid_key} = Signing.decode_key(invalid, @opts)
    assert {:error, :invalid_key} = Signing.decode_key(nil, @opts)
    assert {:ok, :ed25519_private, <<_::256>>} = Signing.decode_key(private, @opts)

    assert {:error, :invalid_secret} = Signing.verify(@body, headers, invalid, @opts)
    assert {:error, :invalid_secret} = Signing.verify(@body, headers, private, @opts)
    assert {:error, :not_a_spec_key} = Signing.display_fingerprint(invalid, @opts)

    assert {:error, :not_a_spec_key} =
             Signing.display_fingerprint(Base.encode64(:crypto.strong_rand_bytes(32)), @opts)

    for key <- [invalid, public] do
      error = assert_raise ArgumentError, fn -> Signing.sign(@id, @time, @body, key, @opts) end
      refute Exception.message(error) =~ key
    end
  end

  test "the Standard Webhooks scheme verifies vendor byte keys with a trusted format" do
    secret = :crypto.strong_rand_bytes(32)
    hmac = VendorKeyFormat.encode(:hmac_secret, secret)
    {private, public} = Signing.generate_signing_keypair(@opts)

    headers =
      Signing.headers(@id, @time, @body,
        whsec: "whsec_" <> Base.encode64(secret),
        whsk: private,
        key_format: VendorKeyFormat
      )

    ctx = %{headers: headers, now_ms: @time * 1000}
    opts = [algorithm: :standard_webhooks] ++ @opts

    for key <- [hmac, public, "whsec_" <> Base.encode64(secret)] do
      assert :ok = Scheme.verify(@body, ctx, key, opts)
      assert :ok = VendorProvider.verify_signature(@body, ctx, key)
    end

    for key <- [VendorKeyFormat.invalid_checksum(hmac), private, Base.encode64(secret)] do
      assert {:error, :invalid_signature} = Scheme.verify(@body, ctx, key, opts)
    end
  end

  test "rejects malformed or overlapping prefix declarations in the DSL and at Signing entry points" do
    for prefixes <- [
          ["vendor_", "vendor_key_"],
          ["vendor_key_", "vendor_"],
          ["whse"],
          ["whsec_extended_"],
          ["whpk_"],
          ["k_"],
          ["abcd"],
          ["abcd="],
          [],
          :invalid,
          [nil]
        ] do
      format = dynamic_format(prefixes)
      resource = Module.concat(format, Endpoint)
      opts = [key_format: format]

      assert [{^resource, [%Spark.Error.DslError{path: [:endpoint, :key_format]}]}] =
               Dsl.errors(fn -> compile_endpoint(resource, format) end)

      assert_invalid_format(opts)
    end

    assert_invalid_format(key_format: MissingFormat)

    assert {:error, :invalid_key} =
             Signing.decode_key(Signing.generate_secret(), key_format: "invalid")
  end

  test "broken callbacks are contained without logging key material" do
    secret = VendorKeyFormat.encode(:hmac_secret, :crypto.strong_rand_bytes(32))

    log =
      capture_log(fn ->
        Enum.each(
          [
            :raise,
            :throw,
            :garbage,
            :unprefixed,
            :wrong_bytes,
            :wrong_type,
            :wrong_size,
            :bad_prefixes
          ],
          &assert_broken_callback(&1, secret)
        )

        Process.put(FailingKeyFormat, :non_roundtrip)

        assert_raise ArgumentError, fn ->
          Signing.generate_secret(32, key_format: FailingKeyFormat)
        end
      end)

    refute log =~ secret
    refute log =~ Base.encode64(secret)
  end

  defp assert_broken_callback(failure, secret) do
    opts = [key_format: FailingKeyFormat]
    Process.put(FailingKeyFormat, failure)
    assert {:error, :invalid_key} = Signing.decode_key(secret, opts)
    assert {:error, :invalid_secret} = Signing.verify(@body, %{}, secret, opts)

    error = assert_raise ArgumentError, fn -> Signing.sign(@id, @time, @body, secret, opts) end
    refute Exception.message(error) =~ secret
    refute Exception.message(error) =~ Base.encode64(secret)
    assert_raise ArgumentError, fn -> Signing.generate_secret(32, opts) end
  end

  defp assert_invalid_format(opts) do
    key = Signing.generate_secret()
    assert {:error, :invalid_key} = Signing.decode_key(key, opts)
    assert {:error, :invalid_secret} = Signing.verify(@body, %{}, key, opts)

    assert_raise ArgumentError, fn -> Signing.generate_secret(32, opts) end
    assert_raise ArgumentError, fn -> Signing.headers(@id, @time, @body, [whsec: key] ++ opts) end

    assert_raise Spark.Options.ValidationError, fn ->
      Scheme.new!([algorithm: :standard_webhooks] ++ opts)
    end
  end

  defp compile_endpoint(resource, format) do
    Module.create(
      resource,
      quote do
        use Ash.Resource,
          domain: nil,
          validate_domain_inclusion?: false,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshHooks.Endpoint]

        endpoint do
          key_format unquote(format)
        end

        actions do
          defaults [:read, create: :*]
        end
      end,
      Macro.Env.location(__ENV__)
    )
  end

  defp dynamic_format(prefixes) do
    module = Module.concat(__MODULE__, "Format#{System.unique_integer([:positive])}")

    on_exit(fn ->
      for compiled <- [Module.concat(module, Endpoint), module] do
        :code.purge(compiled)
        :code.delete(compiled)
      end
    end)

    Module.create(
      module,
      quote do
        def prefixes, do: unquote(Macro.escape(prefixes))
        def encode(type, key), do: AshHooks.Test.VendorKeyFormat.encode(type, key)
        def decode(key), do: AshHooks.Test.VendorKeyFormat.decode(key)
      end,
      Macro.Env.location(__ENV__)
    )

    module
  end
end
