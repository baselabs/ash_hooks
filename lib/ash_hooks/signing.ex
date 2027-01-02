# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Signing do
  @moduledoc """
  Standard Webhooks signing and verification. `v1` (HMAC-SHA256) and `v1a`
  (Ed25519) sign `msg_id.timestamp.payload`. `v2a` signs the raw SHA-256 digest
  of `endpoint_id.msg_id.timestamp.payload` with pure Ed25519.

  Pass the exact payload bytes. `headers/4` assembles the webhook ID,
  timestamp, and signatures; `verify/4` validates those headers against the
  received bytes and enforces a timestamp tolerance by default.

  Secret formats:

    * symmetric: `whsec_` + base64 of 24 to 64 random bytes (prefix optional,
      matching the references). `sign/4` enforces the 24 to 64 byte band (the
      emitter's length bound); verification accepts nonempty decoded symmetric
      secrets, including shorter keys, and rejects malformed base64.
    * asymmetric: `whsk_` + base64 of the 32-byte ed25519 seed (signing),
      `whpk_` + base64 of the 32-byte public key (verification). Prefixes are
      required; they are what `verify/4` dispatches on.

  Supply `:key_format` to use a vendor encoding. Existing Standard Webhooks
  keys remain accepted. Use `decode_key/2` to import an encoded key as bytes.

  Invalid signing option sets raise `Spark.Options.ValidationError`.
  `headers_for_mode/5` emits `:standard`, `:dual` (Standard Webhooks and
  legacy), or `:legacy` headers for the delivery runtime. Rotation options
  include the previous key's signature alongside the current signature.

  Signing and header builders also accept `AshHooks.Custody.Key` values.
  Their kind selects v1 or v1a independently for each slot. Custody failures
  return `{:error, classified_error}`; sender-only kinds return
  `{:error, :kind_not_allowed}` before custody is called. Byte clauses retain
  their existing values and exceptions.
  """

  alias AshHooks.Custody
  alias AshHooks.Custody.{Fingerprint, Key}
  alias AshHooks.KeyFormat
  alias AshHooks.Legacy
  alias AshHooks.Provider.Signature
  alias Spark.Options.ValidationError

  @secret_prefix "whsec_"
  @priv_prefix "whsk_"
  @pub_prefix "whpk_"
  @id_prefix "msg_"
  @default_tolerance 300

  @ed25519_curve {:namedCurve, {1, 3, 101, 112}}

  @typep verified :: {:ok, %{id: String.t(), timestamp: integer()}}

  @type verify_reason ::
          :missing_header
          | :invalid_timestamp
          | :timestamp_out_of_tolerance
          | :invalid_signature
          | :invalid_secret
          | :invalid_endpoint_id

  @doc """
  Displays a spec key's fingerprint as `SHA256:` plus unpadded base64url.

  The digest is the first 16 bytes of
  `SHA-256("ash_hooks key fingerprint v1\\0" <> kind_label <> "\\0" <> key_bytes)`.
  `whsec_` uses the label `standard_webhooks.v1` and its 24 to 64 decoded
  HMAC bytes. `whsk_` and `whpk_` use `standard_webhooks.v1a` and the Ed25519
  public key, deriving it first for a 32-byte seed. Both halves of a pair
  therefore display the same fingerprint. Other inputs return
  `{:error, :not_a_spec_key}`.

  Safe to show for securely generated keys. This truncated, domain-separated
  hash does not protect weak or predictable secrets from offline guessing.
  It is distinct from `AshHooks.Telemetry.fingerprint/1`, which is for
  correlation only. Opaque custody keys use `AshHooks.Custody.display_fingerprint/1`.
  """
  @spec display_fingerprint(term()) :: {:ok, String.t()} | {:error, :not_a_spec_key}
  def display_fingerprint(@secret_prefix <> encoded) do
    case decode_b64(encoded) do
      {:ok, bytes} when byte_size(bytes) in 24..64 ->
        {:ok,
         bytes
         |> then(&Fingerprint.digest({:standard_webhooks, :v1}, &1))
         |> Fingerprint.display()}

      _ ->
        {:error, :not_a_spec_key}
    end
  end

  def display_fingerprint(@priv_prefix <> _ = key) do
    case decode_asymmetric_secret(key, @priv_prefix) do
      {:ok, seed} ->
        {public, _} = :crypto.generate_key(:eddsa, :ed25519, seed)

        {:ok,
         public
         |> then(&Fingerprint.digest({:standard_webhooks, :v1a}, &1))
         |> Fingerprint.display()}

      _ ->
        {:error, :not_a_spec_key}
    end
  end

  def display_fingerprint(@pub_prefix <> _ = key) do
    case decode_asymmetric_secret(key, @pub_prefix) do
      {:ok, public} ->
        {:ok,
         public
         |> then(&Fingerprint.digest({:standard_webhooks, :v1a}, &1))
         |> Fingerprint.display()}

      _ ->
        {:error, :not_a_spec_key}
    end
  end

  def display_fingerprint(_), do: {:error, :not_a_spec_key}

  @doc """
  Displays the same fingerprint as `display_fingerprint/1`, also accepting
  keys with the configured `:key_format`.
  """
  @spec display_fingerprint(term(), keyword()) :: {:ok, String.t()} | {:error, :not_a_spec_key}
  def display_fingerprint(key, opts) do
    case KeyFormat.decode(key, opts[:key_format], :prefixed) do
      {:ok, type, bytes} -> display_fingerprint(KeyFormat.standard_key(type, bytes))
      :error -> {:error, :not_a_spec_key}
    end
  end

  @doc """
  Decodes an encoded key into its type and bytes. Accepts Standard Webhooks
  keys, unprefixed Base64 HMAC keys, and keys in the optional `:key_format`.
  Malformed values return `{:error, :invalid_key}`.
  """
  @spec decode_key(term(), keyword()) ::
          {:ok, KeyFormat.key_type(), binary()} | {:error, :invalid_key}
  def decode_key(key, opts \\ []) do
    case KeyFormat.decode(key, opts[:key_format]) do
      {:ok, _, _} = decoded -> decoded
      :error -> {:error, :invalid_key}
    end
  end

  # -- Signing -------------------------------------------------------

  @doc """
  Signs the canonical string with HMAC-SHA256 under a decoded byte secret,
  returning `"v1," <> base64(mac)`. A custody key selects v1 HMAC or v1a
  Ed25519 from its kind and returns the corresponding signature string.
  Custody failures return classified package errors; sender-only kinds return
  `{:error, :kind_not_allowed}`.

  Raises `ArgumentError` on invalid inputs; the send path fails loud on
  config or programming errors.
  """
  @spec sign(String.t(), integer(), binary(), String.t() | Key.t()) ::
          String.t() | {:error, struct() | :kind_not_allowed}
  def sign(_msg_id, _unix_ts, _payload, %Key{kind: {:sender_hmac, _}}),
    do: {:error, :kind_not_allowed}

  def sign(msg_id, unix_ts, payload, %Key{kind: {:standard_webhooks, version}} = key)
      when is_binary(msg_id) and msg_id != "" and is_integer(unix_ts) and unix_ts > 0 and
             is_binary(payload) and version in [:v1, :v1a] do
    if String.contains?(msg_id, "."),
      do: raise(ArgumentError, "msg_id must not contain \".\", the canonical-string delimiter")

    with {:ok, signature} <- Custody.sign(key, to_sign(msg_id, unix_ts, payload)),
         do: Atom.to_string(version) <> "," <> Base.encode64(signature)
  end

  def sign(_msg_id, _unix_ts, _payload, %Key{}),
    do: AshHooks.Errors.from_custody_result({:error, :kind_mismatch})

  def sign(msg_id, unix_ts, payload, whsec)
      when is_binary(msg_id) and msg_id != "" and is_integer(unix_ts) and unix_ts > 0 and
             is_binary(payload) and is_binary(whsec) do
    if String.contains?(msg_id, ".") do
      raise ArgumentError,
            "msg_id must not contain \".\", the canonical-string delimiter"
    end

    secret = decode_symmetric_secret!(whsec, 24..64)
    mac = :crypto.mac(:hmac, :sha256, secret, to_sign(msg_id, unix_ts, payload))
    "v1," <> Base.encode64(mac)
  end

  @doc "Signs as in `sign/4`, also accepting a vendor HMAC key via `:key_format`."
  @spec sign(String.t(), integer(), binary(), String.t() | Key.t(), keyword()) ::
          String.t() | {:error, struct() | :kind_not_allowed}
  def sign(msg_id, unix_ts, payload, key, opts),
    do: sign(msg_id, unix_ts, payload, signing_key!(key, :hmac_secret, opts[:key_format]))

  @doc """
  Signs the canonical string with ed25519 under the seed decoded from a
  `whsk_` byte secret, returning `"v1a," <> base64(signature)`. Invalid byte
  inputs raise `ArgumentError`. Custody keys delegate to `sign/4`: their kind
  selects v1 or v1a, and failures return its classified errors or
  `{:error, :kind_not_allowed}`.
  """
  @spec sign_ed25519(String.t(), integer(), binary(), String.t() | Key.t()) ::
          String.t() | {:error, struct() | :kind_not_allowed}
  def sign_ed25519(msg_id, unix_ts, payload, %Key{} = key),
    do: sign(msg_id, unix_ts, payload, key)

  def sign_ed25519(msg_id, unix_ts, payload, whsk)
      when is_binary(msg_id) and msg_id != "" and is_integer(unix_ts) and unix_ts > 0 and
             is_binary(payload) and is_binary(whsk) do
    if String.contains?(msg_id, ".") do
      raise ArgumentError,
            "msg_id must not contain \".\", the canonical-string delimiter"
    end

    signature = sign_ed25519_bytes(to_sign(msg_id, unix_ts, payload), whsk)
    "v1a," <> Base.encode64(signature)
  end

  @doc "Signs as in `sign_ed25519/4`, also accepting a vendor seed via `:key_format`."
  @spec sign_ed25519(String.t(), integer(), binary(), String.t() | Key.t(), keyword()) ::
          String.t() | {:error, struct() | :kind_not_allowed}
  def sign_ed25519(msg_id, unix_ts, payload, key, opts),
    do:
      sign_ed25519(
        msg_id,
        unix_ts,
        payload,
        signing_key!(key, :ed25519_private, opts[:key_format])
      )

  @doc """
  Returns the raw 32-byte SHA-256 digest signed by Standard Webhooks v2a.
  Use the producer-assigned endpoint ID, which must be nonempty and undotted.
  The message ID follows the same delimiter rule as `sign_ed25519/4`.
  """
  @spec v2a_digest(String.t(), String.t(), pos_integer(), binary()) :: <<_::256>>
  def v2a_digest(endpoint_id, msg_id, unix_ts, payload)
      when is_binary(msg_id) and msg_id != "" and is_integer(unix_ts) and unix_ts > 0 and
             is_binary(payload) do
    unless valid_endpoint_id?(endpoint_id) do
      raise ArgumentError, "endpoint_id must be nonempty and must not contain the delimiter \".\""
    end

    if :binary.match(msg_id, ".") != :nomatch do
      raise ArgumentError, "msg_id must not contain \".\", the canonical-string delimiter"
    end

    digest_for_endpoint(endpoint_id, msg_id, unix_ts, payload)
  end

  @doc """
  Signs the raw 32-byte v2a digest with the seed in a `whsk_` key. Returns the
  raw 64-byte Ed25519 signature. Custody providers can sign the same digest
  with Ed25519 without exporting a key.
  """
  @spec sign_digest(<<_::256>>, String.t()) :: <<_::512>>
  def sign_digest(<<_::256>> = digest, whsk) when is_binary(whsk),
    do: sign_ed25519_bytes(digest, whsk)

  @doc "Signs as in `sign_digest/2`, also accepting a vendor seed via `:key_format`."
  @spec sign_digest(<<_::256>>, String.t(), keyword()) :: <<_::512>>
  def sign_digest(digest, key, opts),
    do: sign_digest(digest, signing_key!(key, :ed25519_private, opts[:key_format]))

  @doc """
  Returns a Standard Webhooks `v2a,` signature entry using a `whsk_` key.
  Validates the endpoint ID and canonical input as in `v2a_digest/4`.
  """
  @spec sign_v2a(String.t(), String.t(), pos_integer(), binary(), String.t()) :: String.t()
  def sign_v2a(endpoint_id, msg_id, unix_ts, payload, whsk) do
    digest = v2a_digest(endpoint_id, msg_id, unix_ts, payload)
    "v2a," <> Base.encode64(sign_digest(digest, whsk))
  end

  @doc "Signs as in `sign_v2a/5`, also accepting a vendor seed via `:key_format`."
  @spec sign_v2a(String.t(), String.t(), pos_integer(), binary(), String.t(), keyword()) ::
          String.t()
  def sign_v2a(endpoint_id, msg_id, unix_ts, payload, key, opts) do
    digest = v2a_digest(endpoint_id, msg_id, unix_ts, payload)
    "v2a," <> Base.encode64(sign_digest(digest, key, opts))
  end

  defp signing_key!(key, _type, nil), do: key

  defp signing_key!(%Key{} = key, _type, format) do
    validate_format!(format)
    key
  end

  defp signing_key!(key, type, format) do
    case KeyFormat.decode(key, format) do
      {:ok, ^type, bytes} -> KeyFormat.standard_key(type, bytes)
      _ -> raise ArgumentError, "invalid signing key"
    end
  end

  @doc false
  @spec valid_endpoint_id?(term()) :: boolean()
  def valid_endpoint_id?(id),
    do: is_binary(id) and id != "" and :binary.match(id, ".") == :nomatch

  defp sign_ed25519_bytes(input, whsk) do
    seed = decode_asymmetric_secret!(whsk, @priv_prefix)
    private = {:ECPrivateKey, :ecPrivkeyVer1, seed, @ed25519_curve, :asn1_NOVALUE, :asn1_NOVALUE}
    :public_key.sign(input, :none, private)
  end

  defp digest_for_endpoint(endpoint_id, id, ts, payload),
    do: :crypto.hash(:sha256, [endpoint_id, ?., to_sign(id, ts, payload)])

  # -- Verification --------------------------------------------------

  @doc """
  Verifies a webhook's `webhook-id` / `webhook-timestamp` /
  `webhook-signature` headers against the raw payload.

  Accepts one key or a nonempty list of trusted keys for rotation. `whpk_`
  keys verify `v1a` entries by default and `v2a` entries when given
  `endpoint_id:`. Each public key verifies only the selected version.
  Symmetric keys verify `v1` entries.

  `headers` is a map with lowercased header names as string keys
  and single binary values (`"webhook-id"`, `"webhook-timestamp"`,
  `"webhook-signature"`), the shape Plug and the inbound seam supply after
  normalization. Mixed-case keys or multi-value header lists are
  `{:error, :missing_header}` (fail closed); callers normalize before this
  boundary.

  Options:

    * `:endpoint_id`: enables v2a verification for Ed25519 keys. Supply the
      producer-assigned ID from trusted configuration.
    * `:key_format`: optional vendor key format module.
    * `:now`: integer unix seconds (default `System.system_time(:second)`).
    * `:tolerance`: allowed `|now - timestamp|` in seconds (default 300).
    * `:ignore_timestamp`: skip the tolerance check (dead-letter re-drives,
      offline verification); the timestamp must still parse.

  Signature verification precedes the timestamp window check.
  A bad signature returns `:invalid_signature` even when the timestamp is stale.

  Returns `{:ok, %{id: id, timestamp: ts}}` or `{:error, reason}`. Never
  raises on hostile input.
  """
  @spec verify(binary(), map(), String.t() | [String.t()], keyword()) ::
          verified() | {:error, verify_reason()}
  def verify(payload, headers, secret, opts \\ [])

  def verify(_payload, _headers, [], _opts), do: {:error, :invalid_secret}

  def verify(payload, headers, [_ | _] = keys, opts) when is_list(keys) do
    keys
    |> Enum.map(&verify(payload, headers, &1, opts))
    |> Signature.verification_result()
  end

  def verify(payload, headers, key, opts)
      when is_binary(payload) and is_map(headers) and is_binary(key) do
    case Keyword.pop(opts, :key_format) do
      {nil, opts} -> verify_standard(payload, headers, key, opts)
      {format, opts} -> verify_formatted(payload, headers, key, opts, format)
    end
  end

  def verify(_payload, _headers, _key, _opts), do: {:error, :invalid_secret}

  defp verify_formatted(payload, headers, key, opts, format) do
    case KeyFormat.decode(key, format) do
      {:ok, type, bytes} when type in [:hmac_secret, :ed25519_public] ->
        verify_standard(payload, headers, KeyFormat.standard_key(type, bytes), opts)

      _ ->
        {:error, :invalid_secret}
    end
  end

  defp verify_standard(payload, headers, @pub_prefix <> _ = whpk, opts)
       when is_binary(payload) and is_map(headers) and is_binary(whpk) do
    with {:ok, public_key} <- normalize_public_key(whpk),
         {:ok, id, ts, signature_header} <- required_headers(headers),
         {:ok, version, signed} <- public_input(id, ts, payload, opts),
         true <-
           Enum.any?(
             signature_entries(signature_header, version),
             &asymmetric_match?(public_key, signed, &1)
           ) || {:error, :invalid_signature},
         :ok <- check_timestamp(ts, opts) do
      {:ok, %{id: id, timestamp: ts}}
    end
  end

  defp verify_standard(payload, headers, whsec, opts) do
    with {:ok, id, ts, signature_header} <- required_headers(headers),
         {:ok, secret} <- decode_verify_secret(whsec),
         expected = :crypto.mac(:hmac, :sha256, secret, to_sign(id, ts, payload)),
         true <-
           Enum.any?(signature_entries(signature_header, "v1"), &symmetric_match?(expected, &1)) ||
             {:error, :invalid_signature},
         :ok <- check_timestamp(ts, opts) do
      {:ok, %{id: id, timestamp: ts}}
    end
  end

  defp public_input(id, ts, payload, opts) do
    case Keyword.fetch(opts, :endpoint_id) do
      :error ->
        {:ok, "v1a", to_sign(id, ts, payload)}

      {:ok, endpoint_id} ->
        cond do
          not valid_endpoint_id?(endpoint_id) -> {:error, :invalid_endpoint_id}
          not valid_endpoint_id?(id) or ts <= 0 -> {:error, :invalid_signature}
          true -> {:ok, "v2a", digest_for_endpoint(endpoint_id, id, ts, payload)}
        end
    end
  end

  @doc false
  @spec verify_custody(binary(), map(), Key.t(), keyword()) :: verified() | {:error, term()}
  def verify_custody(payload, headers, %Key{kind: {:standard_webhooks, version}} = key, opts)
      when version in [:v1, :v1a] do
    with {:ok, id, ts, signatures} <- required_headers(headers),
         signed = to_sign(id, ts, payload),
         :ok <- verify_custody_entries(signatures, version, key, signed),
         :ok <- check_timestamp(ts, opts) do
      {:ok, %{id: id, timestamp: ts}}
    end
  end

  def verify_custody(_payload, _headers, %Key{}, _opts),
    do: AshHooks.Errors.from_custody_result({:error, :kind_mismatch})

  defp verify_custody_entries(signatures, version, key, signed) do
    size = if version == :v1, do: 32, else: 64

    results =
      for signature <- signature_entries(signatures, Atom.to_string(version)),
          {:ok, bytes} <- [decode_b64(signature)],
          byte_size(bytes) == size do
        Custody.verify(key, signed, bytes)
      end

    Signature.verification_result(results)
  end

  # -- Header assembly -----------------------------------------------

  @standard_key_type {:or, [nil, :string, {:struct, Key}]}
  @standard_keys [:whsec, :previous_whsec, :whsk, :previous_whsk]
  @standard_schema Enum.map(@standard_keys, &{&1, [type: @standard_key_type]})
  @legacy_schema [
    legacy_secret: [type: {:custom, __MODULE__, :validate_legacy_key, []}, required: true],
    legacy_previous_secret: [type: @standard_key_type]
  ]
  @format_schema [key_format: [type: :module]]
  @standard_options Spark.Options.new!(@standard_schema ++ @format_schema)
  @legacy_options Spark.Options.new!(@legacy_schema ++ @format_schema)
  @dual_options Spark.Options.new!(@standard_schema ++ @legacy_schema ++ @format_schema)

  @doc """
  The three Standard Webhooks headers. `:whsec` and/or `:whsk` select the
  signature schemes; `:previous_whsec` / `:previous_whsk`
  append the rotated-out key's signature (space-delimited, per the spec's
  zero-downtime rotation, symmetric and asymmetric alike). Pass `:key_format`
  when using encoded vendor keys.
  """
  @spec headers(String.t(), integer(), binary(), keyword() | Key.t()) ::
          %{String.t() => String.t()} | {:error, struct() | :kind_not_allowed}
  def headers(msg_id, unix_ts, payload, opts \\ [])

  def headers(msg_id, unix_ts, payload, %Key{} = key),
    do: headers(msg_id, unix_ts, payload, whsec: key)

  def headers(msg_id, unix_ts, payload, opts) do
    opts = validate_header_options(opts, @standard_options)
    standard_headers(msg_id, unix_ts, payload, opts)
  end

  defp standard_headers(msg_id, unix_ts, payload, opts) do
    if Enum.all?(@standard_keys, &is_nil(opts[&1])) do
      raise ValidationError,
        message:
          "headers/4 needs at least one of :whsec, :previous_whsec, :whsk or :previous_whsk"
    end

    args = [msg_id, unix_ts, payload]
    format = Keyword.take(opts, [:key_format])

    signatures =
      []
      |> append_signature(&sign/5, args, opts[:whsec], format)
      |> append_signature(&sign/5, args, opts[:previous_whsec], format)
      |> append_signature(&sign_ed25519/5, args, opts[:whsk], format)
      |> append_signature(&sign_ed25519/5, args, opts[:previous_whsk], format)

    case signatures do
      {:error, _} = error ->
        error

      signatures ->
        %{
          "webhook-id" => msg_id,
          "webhook-timestamp" => Integer.to_string(unix_ts),
          "webhook-signature" => Enum.join(signatures, " ")
        }
    end
  end

  @doc """
  The headers produced for each signing mode:

    * `:standard`: the three SW headers.
    * `:dual`: SW headers PLUS the byte-identical legacy envelope
      (`x-webhook-signature`, via `AshHooks.Legacy`); requires
      `:legacy_secret` (dual MEANS both envelopes).
    * `:legacy`: the legacy envelope only.

  Legacy options: `:legacy_secret`, `:legacy_previous_secret`. SW options:
  `:whsec`, `:whsk`, `:previous_whsec`, `:previous_whsk`, and `:key_format`.
  """
  @spec headers_for_mode(:legacy | :dual | :standard, String.t(), integer(), binary(), keyword()) ::
          %{String.t() => String.t()} | {:error, struct() | :kind_not_allowed}
  def headers_for_mode(mode, msg_id, unix_ts, body, opts)

  def headers_for_mode(:standard, msg_id, unix_ts, body, opts),
    do: headers(msg_id, unix_ts, body, opts)

  def headers_for_mode(:legacy, _msg_id, unix_ts, body, opts) do
    opts = validate_header_options(opts, @legacy_options)
    Legacy.headers(opts[:legacy_secret], opts[:legacy_previous_secret], body, unix_ts)
  end

  def headers_for_mode(:dual, msg_id, unix_ts, body, opts) do
    opts = validate_header_options(opts, @dual_options)

    with standard when is_map(standard) <- standard_headers(msg_id, unix_ts, body, opts),
         legacy when is_map(legacy) <-
           Legacy.headers(opts[:legacy_secret], opts[:legacy_previous_secret], body, unix_ts),
         do: Map.merge(standard, legacy)
  end

  defp validate_header_options(opts, schema) do
    unless Keyword.keyword?(opts), do: raise(ValidationError, message: "expected signing options")
    opts = Spark.Options.validate!(opts, schema)
    validate_format!(opts[:key_format])
    opts
  end

  defp validate_format!(format) do
    if KeyFormat.prefixes(format) == :error, do: raise(ArgumentError, "invalid key format")
  end

  @doc false
  def validate_legacy_key(%Key{} = key), do: {:ok, key}
  def validate_legacy_key(bytes) when is_binary(bytes) and bytes != "", do: {:ok, bytes}
  def validate_legacy_key(_), do: {:error, "expected nonempty key bytes or a custody key"}

  # -- Generation ----------------------------------------------------

  @doc """
  Generates a fresh HMAC secret. Pass a size from 24 to 64 bytes, or a
  `:key_format` option for a 32-byte secret. The default encoding is `whsec_`.
  """
  @spec generate_secret(pos_integer() | keyword()) :: String.t()
  def generate_secret(bytes_or_opts \\ 32)

  def generate_secret(opts) when is_list(opts), do: generate_secret(32, opts)
  def generate_secret(bytes) when bytes in 24..64, do: generate_secret(bytes, [])

  @doc "Generates a fresh symmetric secret in the optional `:key_format`."
  @spec generate_secret(pos_integer(), keyword()) :: String.t()
  def generate_secret(bytes, opts) when bytes in 24..64 do
    encode_key!(:hmac_secret, :crypto.strong_rand_bytes(bytes), opts[:key_format])
  end

  @doc "A fresh ed25519 keypair as `{whsk, whpk}`."
  @spec generate_signing_keypair() :: {String.t(), String.t()}
  def generate_signing_keypair, do: generate_signing_keypair([])

  @doc "Generates a fresh Ed25519 keypair in the optional `:key_format`."
  @spec generate_signing_keypair(keyword()) :: {String.t(), String.t()}
  def generate_signing_keypair(opts) do
    seed = :crypto.strong_rand_bytes(32)
    {public_key, _} = :crypto.generate_key(:eddsa, :ed25519, seed)
    format = opts[:key_format]

    {encode_key!(:ed25519_private, seed, format),
     encode_key!(:ed25519_public, public_key, format)}
  end

  defp encode_key!(type, bytes, format) do
    case KeyFormat.encode(type, bytes, format) do
      {:ok, value} -> value
      {:error, :invalid_key_format} -> raise ArgumentError, "invalid key format"
    end
  end

  @doc "A fresh `msg_`-prefixed webhook id (URL-safe, never contains `.`)."
  @spec generate_msg_id() :: String.t()
  def generate_msg_id do
    @id_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  end

  # -- Internals -----------------------------------------------------

  defp to_sign(msg_id, unix_ts, payload) do
    IO.iodata_to_binary([msg_id, ?., Integer.to_string(unix_ts), ?., payload])
  end

  defp symmetric_match?(expected, signature) do
    case decode_b64(signature) do
      {:ok, sig_bytes} ->
        byte_size(expected) == byte_size(sig_bytes) and
          :crypto.hash_equals(expected, sig_bytes)

      :error ->
        false
    end
  end

  defp asymmetric_match?(public_key, signed, signature) do
    case decode_b64(signature) do
      {:ok, sig_bytes} ->
        verify_key = {{:ECPoint, public_key}, @ed25519_curve}

        byte_size(sig_bytes) == 64 and
          :public_key.verify(signed, :none, sig_bytes, verify_key)

      :error ->
        false
    end
  end

  defp signature_entries(signature_header, version) do
    signature_header
    |> String.split(" ", trim: true)
    |> Enum.flat_map(fn entry ->
      case String.split(entry, ",", parts: 2) do
        [^version, signature] -> [signature]
        _other -> []
      end
    end)
  end

  defp required_headers(headers) do
    id = header(headers, "webhook-id")
    ts = header(headers, "webhook-timestamp")
    signature = header(headers, "webhook-signature")

    if id && ts && signature do
      case Integer.parse(ts) do
        {unix_ts, ""} when is_integer(unix_ts) -> {:ok, id, unix_ts, signature}
        _other -> {:error, :invalid_timestamp}
      end
    else
      {:error, :missing_header}
    end
  end

  defp header(headers, name) do
    case Map.fetch(headers, name) do
      {:ok, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp check_timestamp(ts, opts) do
    if opts[:ignore_timestamp] do
      :ok
    else
      now = Keyword.get(opts, :now, System.system_time(:second))
      tolerance = Keyword.get(opts, :tolerance, @default_tolerance)

      if abs(now - ts) <= tolerance do
        :ok
      else
        {:error, :timestamp_out_of_tolerance}
      end
    end
  end

  defp decode_verify_secret(whsec) do
    case decode_b64(strip_prefix(whsec, @secret_prefix)) do
      {:ok, secret} when byte_size(secret) > 0 -> {:ok, secret}
      :error -> {:error, :invalid_secret}
    end
  end

  defp decode_symmetric_secret!(whsec, bytes_range) do
    secret =
      whsec
      |> strip_prefix(@secret_prefix)
      |> decode_b64!()

    unless byte_size(secret) in bytes_range do
      raise ArgumentError,
            "symmetric secret must decode to #{inspect(bytes_range)} bytes " <>
              "(whsec_ base64), got #{byte_size(secret)}"
    end

    secret
  end

  defp decode_asymmetric_secret!(prefixed, prefix) do
    case decode_asymmetric_secret(prefixed, prefix) do
      {:ok, decoded} ->
        decoded

      {:error, reason} ->
        raise ArgumentError, reason
    end
  end

  # Non-raising twin for the verify path: a malformed key is a fail-closed
  # {:error, :invalid_secret}, never an exception.
  defp normalize_public_key(whpk) do
    case decode_asymmetric_secret(whpk, @pub_prefix) do
      {:ok, public_key} -> {:ok, public_key}
      {:error, _reason} -> {:error, :invalid_secret}
    end
  end

  defp decode_asymmetric_secret(prefixed, prefix) do
    if String.starts_with?(prefixed, prefix) do
      case prefixed |> strip_prefix(prefix) |> decode_b64() do
        {:ok, decoded} when byte_size(decoded) == 32 ->
          {:ok, decoded}

        {:ok, _wrong_size} ->
          {:error, "#{prefix} key must decode to exactly 32 bytes (base64 ed25519)"}

        :error ->
          {:error, "#{prefix} key is not valid base64"}
      end
    else
      {:error, "asymmetric key must be #{prefix}-prefixed base64"}
    end
  end

  defp strip_prefix(value, prefix), do: String.replace_prefix(value, prefix, "")

  defp decode_b64!(encoded) do
    case decode_b64(encoded) do
      {:ok, decoded} -> decoded
      # Never echo the value; it may be live secret material.
      :error -> raise ArgumentError, "secret is not valid base64 (#{byte_size(encoded)} bytes)"
    end
  end

  # Tolerate unpadded base64 like the python reference; `padding: false`
  # accepts any correct unpadded length (appending "==" only rescues
  # length ≡ 2 mod 4, wrongly rejecting the unpadded 32-byte secret form).
  defp decode_b64(encoded) when is_binary(encoded) and encoded != "" do
    case Base.decode64(encoded) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> Base.decode64(encoded, padding: false)
    end
  end

  defp decode_b64(_other), do: :error

  defp append_signature({:error, _} = error, _sign, _args, _key, _format), do: error
  defp append_signature(list, _sign, _args, nil, _format), do: list

  defp append_signature(list, sign, args, secret, format) do
    case apply(sign, args ++ [secret, format]) do
      {:error, _} = error -> error
      signature -> list ++ [signature]
    end
  end
end
