<!--
SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>

SPDX-License-Identifier: MIT
-->

# Verify any sender

ash_hooks verifies inbound webhooks from any sender. You describe the sender's
signature scheme in one small provider module, and the package does the
cryptography: constant-time comparison, replay windows, key rotation, and
fail-closed handling of every malformed input.

The host declares every provider. Use the sender's published signing contract
to choose the scheme and configure the inbound route.

## The shape of a provider

A provider is a module that implements `AshHooks.Provider`. For most senders,
configuration is enough:

<!-- tested: verify-orders-provider -->
```elixir
defmodule MyApp.Webhooks.Orders do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-orders-signature"},
      encoding: :hex
    ]
end
```

`use AshHooks.Provider, verify: [...]` checks the options when your module
compiles and generates these callbacks:

- `verify_signature/3`, which verifies with the configured scheme;
- `timestamp_header/0` and `signature_source/0`, which tell ingress where the
  timestamp and signature live;
- `parse_event_type/1` and `handle_event/2`, which classify every verified
  request as `:webhook` and return an `AshHooks.Provider.Event`;
- `decode_payload/1` and `event_identity/1`, for senders that sign a JWS (JSON
  Web Signature) body.

Every generated callback can be overridden. Declare this module as `provider`
when the declaration supplies its own key sources. Alternatively, use
`source_record` to select it from a source resource's allowlist.
The complete ledger and secret-source declaration is in the
[get-started application](get-started.md#declare-the-resources).

The inbound name (`:orders`) is the source's identity in the ledger. It is not a
module name and resolves nothing by convention.

### Receive with the plug

Forward HTTP webhook routes to `AshHooks.Plug`, with `resource:` and either a
fixed `source:` or a `resolve:` MFA for the application's inbound route.
Configure `AshHooks.BodyReader`
on any preceding `Plug.Parsers`. The plug supplies exact raw bytes, ordered
request headers and the method. Set `request_uri:` to a configured public base
URL or an MFA returning the full public URI when the signature covers it. See
the [get-started tutorial](get-started.md) for routing and tenant resolution.

A hand-written provider whose `verify_signature/3` reads `ctx.signature` keeps the
default `:header` signature source. Tell the plug which header carries it:

<!-- tested: verify-any-sender-signature-header -->
```elixir
forward "/webhooks/billing", AshHooks.Plug,
  resource: MyApp.WebhookLedger,
  source: :billing,
  signature_header: "x-billing-signature"
```

A resolver may instead return `:signature_header` with the source. Exactly one
line of that header must be present; none or several are refused as unsigned.

### Lower-level request context

Configured providers read their signature and timestamp from the request
headers, so a direct `Ingress.ingest/4` caller passes the headers, the exact raw
body, and, when the scheme signs them, the method and the public request URL:

Call `AshHooks.Ingress.ingest/4` with the ledger resource, inbound source name,
exact raw body, and a context containing `headers: conn.req_headers`, `method: conn.method`,
and the configured public `request_uri`. Include the scope and tenant for resources
that require them. The [get-started application](get-started.md#verify-and-handle-an-incoming-event)
executes direct ingestion against its database.

Pass `conn.req_headers` as it is: an ordered list that keeps every header line.
Providers receive it twice. `ctx.headers` is a map in which repeated header
lines are joined with `", "`. Use `ctx.header_list` when the signing contract
needs individual header lines;
`ctx.header_list` keeps each line separately, in arrival order. A map you build
yourself is passed through unchanged, but it has already lost repeated lines.
Configured header names are matched without regard to case.

`request_uri` must be the URL the sender signed. Behind a TLS-terminating proxy,
`conn` carries the internal scheme, host, and port, so build the public URL from
a base URL you configure:

<!-- tested: verify-public-url-in-application -->
```elixir
def public_url(conn) do
  base = Application.fetch_env!(:my_app, :public_webhook_base_url)
  query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
  base <> conn.request_path <> query
end
```

Never derive the public URL from a forwarded header the sender or an
intermediary controls.

## Configuration reference

The full option reference lives in `AshHooks.Provider.Scheme`. In short:

| Option | Values | Default |
| --- | --- | --- |
| `algorithm` | `:hmac_sha1`, `:hmac_sha256`, `:hmac_sha384`, `:hmac_sha512`, `:rsa_pkcs1_sha256`, `:rsa_pkcs1_sha384`, `:rsa_pkcs1_sha512`, `:rsa_pss_sha256`, `:rsa_pss_sha384`, `:rsa_pss_sha512`, `:ecdsa_p256_sha256`, `:ecdsa_p384_sha384`, `:ed25519` | required |
| `signature` | `{:header, name}`, `{:header, name, prefix: "..."}`, `{:structured_header, name, signature_key: "...", pair_separator: ",", key_value_separator: "="}`, `:jws_body` | required |
| `encoding` | `:hex` (lowercase), `:hex_upper`, `:hex_any`, `:base64`, `:base64url` | `:hex` for HMAC, `:base64` for public keys |
| `ecdsa_format` | `:der`, `:raw` (fixed-width `r \|\| s`) | `:der` |
| `key_encoding` | `:raw`, `:hex`, `:base64`, `:base64url` | `:raw` |
| `key_prefix` | a literal prefix to strip from the secret, such as `"whsec_"` | none |
| `signed_input` | `:body`, a list of parts, `{module, function}`, or a 2-arity function | `:body` |
| `timestamp` | `{:header, name}`, `{:signature_field, key}`, `{module, function}`, or a 2-arity function | none |
| `timestamp_unit` | `:seconds`, `:milliseconds` | `:seconds` |
| `tolerance_seconds` | positive integer, symmetric about the clock | `300` |

Signed-input parts are concatenated with no separator. A part is a literal
binary, `:body` (the exact raw bytes), `:timestamp` (the timestamp text exactly as
received), `:method`, `:url` (the `request_uri` you passed, unchanged), `:path`
(its path component, without the query, not decoded), `{:header, name}`, or
`{:base64, part}`. A missing header, method, or URL makes verification fail;
it never substitutes an empty value.

Options are part of your code. Never build them from the request.

### Keys

The inbound `secret` source supplies the key. For HMAC (hash-based message
authentication code) it is the shared secret, decoded according to
`key_encoding` after `key_prefix` is removed. For RSA, ECDSA (elliptic curve
digital signature algorithm), and Ed25519 it is the sender's public key,
PEM-encoded: a `PUBLIC KEY`, an
`RSA PUBLIC KEY`, or a `CERTIFICATE`. A certificate is used only as a container
for the key you pinned; ash_hooks does not check its chain, expiry, or
revocation. An Ed25519 key can also be its 32 raw bytes, decoded with
`key_encoding`.

Local keys come from your configuration. Remote verification requires an
enrolled profile that constrains candidate keys to approved destinations.

Custody sources supply an `AshHooks.Custody.Key`, alone or in a rotation list
with byte keys. Encodings and prefixes apply to byte keys only; custody already
holds decoded material and asserts its stored kind. Source records can instead
supply an `AshHooks.Custody.PublicKey`, which pins the algorithm, digest, RSA
padding, and ECDSA curve. An HMAC provider refuses that struct. See
[key custody and lifecycle](key-custody.md) for the host custodian and registry.

### Amazon SNS SignatureVersion 2

Set the topic's `SignatureVersion` to `2`. Declare `:line` for notifications
whose Message fits on one line or `:json` when the topic delivers one complete
JSON value in Message. The signature covers the decoded string as sent, including
its JSON whitespace. Notification handlers receive only covered fields. Set up
the provider for the commercial AWS partition as follows.

<!-- tested: verify-sns-v2-provider -->
```elixir
defmodule MyApp.Webhooks.Sns do
  use AshHooks.Provider,
    verify: [
      algorithm: :rsa_pkcs1_sha256,
      signature: {:sns_v2, :line},
      signed_timestamp: {{:body_field, "Timestamp"}, 86_400, 60, 5}
    ]
end
```

Start `{AshHooks.VerificationKeys.Cache, []}` under the application's
supervisor. Add the following to the ledger. Set the exact topic ARN and
regional confirmation origin for your enrollment. Supply the public signing
intermediate certificates for your enrolled publisher as DER or PEM loaded
from a host-managed trust bundle. The example uses [Amazon RSA 2048 M04](
https://www.amazontrust.com/repository/Amazon-RSA-2048-M04.pem), the intermediate
used by the captured signing chain. An omitted `anchors` option uses the OTP
trust store.

<!-- not-run: This resource fragment needs the host's signing intermediates and transactional subscription resource. -->
```elixir
webhooks do
  remote_key_profile :sns_signing do
    format :x509
    partition :aws
    authority "notification-topics"
    trust_revision 1
    topics ["arn:aws:sns:us-east-2:111122223333:notifications"]
    algorithms [:rsa_pkcs1_sha256]
    intermediates [File.read!("priv/trust/Amazon-RSA-2048-M04.pem")]
  end

  confirmation_policy :subscription do
    url "https://sns.us-east-2.amazonaws.com/"
    resource MyApp.WebhookSubscription
    pending :admit_confirmation
    reconcile :reconcile_confirmation
  end

  inbound :notifications do
    provider MyApp.Webhooks.Sns
    verification_keys {:remote, :sns_signing}
    verified_control {:confirm_subscription, :subscription}
    replay_protection {:signed_timestamp, 3600, 60, 3665}
  end
end
```

Use `source_resolution {:verified, mfa}` with a verified source record for
tenanted ledgers. The provider projects the signed TopicArn as both the
verified subject (kind `:topic`) and the topic. Bind the authorized enrollment
to the canonical tenant, alias, and scope. Configure the Plug resolver to
return a trusted route binding and ingress actor. Direct ingress passes the
same values in its context. Both paths authenticate the signature and
freshness before resolving the enrolled source.

The signing leaf comes from the exact regional HTTPS certificate URL for the
enrolled topic. Ingress uses the declared signing intermediates and CA trust,
checks the `sns.amazonaws.com` SAN and signing key usage, then supplies the
RSA key to the verifier. TLS peer validation uses separate trust. Ingress
fetches no URLs from the certificate. Update the host trust bundle and
advance its revision when intermediates rotate. Cache entries last at most an
hour or until the chain expires, and revocation is limited by the configured
freshness. Quiesce the routes and invalidate the old namespace before
re-enabling changed trust. Only the `aws` partition is supported.

To automate confirmation, use Ash actions on the same transactional
repository as the ledger. Define `:admit_confirmation` as a boolean action
taking `:topic_arn`, `:reference` and a sensitive `:token`, all bounded strings.
Under the tenant transaction, lock and authorize the pending subscription
for the signed topic. Store the token in protected host storage under the
supplied opaque reference. Return `{:ok, true}` only when the protected
reference and the receipt can commit together. An ineligible pending
subscription returns `{:ok, false}`.

Define `:reconcile_confirmation` as an Ash `:struct` action constrained to
`AshHooks.ConfirmationPolicy.Reconciliation`. It receives the bounded topic
and reference. Resolve provider state before permitting a confirmation GET.
Return `:confirmed` after the provider has applied the effect, `:expired`
when the token is no longer usable, or `:unknown` while an earlier attempt
might have applied. Return `:send` with the recovered token only after
establishing that sending is safe. Run `AshHooks.Ingress.reap/2` on each
enrolled tenant with the authorized worker `:actor`. A successful admission
acknowledges the committed receipt. Reconciliation and the GET run in
recovery with a fenced claim.

Choose `verified_control :manual` to acknowledge signed controls with safe
receipt metadata and manage confirmation through your own provider
administration. An UnsubscribeConfirmation records a verified notice and
authorizes no subscription change. Keep token storage, raw messages, signed
SubscribeURL and confirmation responses out of host diagnostics.

#### Enroll a topic per installation

When one release serves installations with different SNS topics, set the
topic in the host's runtime configuration. Replace the profile's `topics`
option with `enrollment MyApp.Webhooks.Enrollment`.

<!-- not-run: The host sets its SNS topic ARN under :sns_topic_arn in runtime configuration. -->
```elixir
defmodule MyApp.Webhooks.Enrollment do
  @behaviour AshHooks.RemoteKeyProfile.Enrollment

  @impl true
  def enrollment(:sns_signing) do
    [topics: [Application.fetch_env!(:my_app, :sns_topic_arn)]]
  end
end
```

Ingress checks the current enrollment before fetching or using a key.
The profile still declares the AWS partition, signing algorithms, and
certificate trust. A JWKS profile can use the same behavior to supply
its `url`, `issuer`, and `audience` at runtime.

### Timestamps and replay

When `timestamp` is set, a request verifies only if the signature is valid and
the timestamp is within `tolerance_seconds` of the clock, in either direction.
The signature is always checked first: a fresh timestamp never makes an invalid
signature acceptable, and a request with an invalid signature reports
`:invalid_signature` even when its timestamp is also stale.

A `replay_window_seconds` on the inbound declaration overrides the tolerance.
It needs a timestamp that ingress can name, so it works with `{:header, name}`
and `{:signature_field, key}` timestamps and is rejected at compile time for a
scheme without one. A timestamp read by a host function still uses
`tolerance_seconds`.

Deduplication on the ledger is the replay defense for schemes that sign no
timestamp. Ordinary prune releases a deleted receipt's identity.

### Retain replay identities

With a body-only MAC, a valid signature can remain valid after payload
retention. Enable `retain_replay_identities :on` on a SQLite or PostgreSQL
inbound ledger after applying the
[migration and cutover instructions](../../UPGRADING.md#durable-replay-identities).
On each enrolled route, set `replay_protection :durable_identity` and
`source_binding :authenticated`.

A durable route requires a provider without a pre-verification `handshake/1`
callback. The DSL checks the pinned provider, or every selectable source alias
when the route leaves the provider unpinned.

Provision independent signing material for each enrollment and topic,
including overlap keys. Use one canonical ledger declaration, tenant and
cast scope for every URL or entry point serving that enrollment. A ledger
with scope slots uses `source_record` for scoped keys. A tenant-scoped
declaration without scope slots can use tenant-aware key functions.
For source records with a mixed provider allowlist, set `provider` to the
body-only MAC provider used by this route. A host that cannot guarantee
key exclusivity needs independently authenticated binding before it can
serve this mode. An unsigned header or path can select a candidate route
for verification. The enrolled key authenticates its destination and topic.
Derive the event type from the signed payload or the authenticated enrollment.

Use a generated body-only HMAC scheme or implement
`verification_coverage/0` on a hand-written body-only MAC verifier and
qualify it with conformance vectors. The protected route uses an exact-body
identity across key rotation. Byte-identical deliveries in the same
enrollment share a receipt. If the sender must distinguish such events,
use a protocol that authenticates a distinct delivery identity. An unseen
valid body has no authenticated send age.

Allow the trusted system actor to read receipts and run `:ingest_protected`
and `:record_protected_malformed` within its tenant and scope. Allow the
maintenance actor to run `:compact_replay_receipt` in its tenant, and to
read through the private `:ash_hooks_fence_read` action that compaction
selects its rows with. Ingress accepts an actor in trusted request context, including context from the
Plug resolver. Keep the generated write actions private. Use Ash policies
and database grants, row policies or triggers to restrict the ingestion and
maintenance roles. Those roles must be unable to delete protected rows or
rewrite their marker, enrollment or external event ID. Give release
authority only to the audited maintenance role.

Schedule `AshHooks.Ingress.compact_replay_receipts/2` with an `:older_than`
cutoff based on first receipt time. Pass `:tenant` and `:actor` where
required. Each call clears payload and handler metadata from a bounded batch
of terminal protected receipts. Ordinary `Ingress.prune/2` still removes
eligible legacy receipts. Plan separate budgets for payloads and retained
identities. A storage refusal requests a sender retry without running a
handler for the unreserved identity.

To retire an authority, stop and drain admission on all nodes and close all
equivalent verifying paths, including overlap keys. Declare
`replay_protection :retired` and reserve the enrollment namespace against
reuse. After verifying the irreversible closure and draining recoverable
work, an authorized maintenance role can remove that enrollment's protected
rows under an audit record. Record the tenant, declaration, scope, closure
evidence and rows affected. Compaction and normal prune do not release them.

### Results

Byte-key verification returns `:ok` or the atom errors below. Custody and pinned
public keys may also return classified `InvalidSignature`, `KeyKindMismatch`,
`UnknownKey`, `KeyUnavailable`, or `UnknownError` values. Match those error
structs on custody paths rather than expecting byte-path atom errors. Results
never include key or signature bytes:

- `{:error, :invalid_signature}`: missing, malformed, or wrong signature, or a
  part of the signed input is missing;
- `{:error, :no_webhook_secret}`: the secret source returned no usable key;
- `{:error, :stale_timestamp}`: a valid signature outside the replay window.

Ingress turns these into `AshHooks.Errors` values before it writes a delivery
row. With `ingress_tracking :on`, authentication refusals may record a
digest-only rejection row. Paused sources, unavailable custody, and unrecognized
callback failures do not create those rows or increase failed-verification
counts. Answer `:invalid_signature` and `:stale_timestamp` with a 4xx
response. Return 5xx for missing secrets, paused sources, and retryable handler
failures. Acknowledge terminal permanent failures with 200 and expose them to
operators.

## Request-scoped JSON policy

Set ledger `inbound_delivery` option `json_decoder` to an MFA such as
`{MyApp.JsonPolicy, :decode, []}`. It receives bytes followed by its arguments
and returns `{:ok, map_or_list}` or `{:error, reason}`. The default is
`{Jason, :decode, []}`. Ingress uses one decoder policy for JWS protected headers,
claims, and delivery payloads. Scope is cast and constrained before verification,
including routes without source records. Every required scope field must be
present and nonnil; invalid scope is `MalformedPayload`.

A provider with a host-defined `decode_payload/1` must implement `/2` before its
ledger configures `json_decoder`, including when configuring the default MFA.
This covers a declaration's `provider` and every module in its source resource's
provider allowlist; the ledger refuses to compile otherwise.
Use the supplied function for every JSON layer of an envelope. This provider
keeps its direct-call behavior and honors request policy:

<!-- tested: verify-json-policy-provider -->
```elixir
defmodule MyApp.Webhooks.JsonPolicy do
  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-orders-signature"}]

  @impl true
  def decode_payload(bytes), do: Jason.decode(bytes)

  @impl true
  def decode_payload(bytes, json_decoder), do: json_decoder.(bytes)
end
```

Generated JWS decoders honor the request policy without a host override; direct
`decode_payload/1` calls use Jason. `AshHooks.Provider.Scheme.decode_payload/3`
accepts the decoder as its third argument. Direct
`AshHooks.Provider.Signature.jws/3` calls accept `json_decoder:` for protected
headers and claims. Never decode a token in place of verifying it first.
Explicit declaration `body_format` takes precedence over provider decoding,
then provider `body_format/0`, then JSON. An explicit format on a JWS route
decodes the token as that format rather than extracting claims.

Run `AshHooks.Provider.Conformance` with `provider: YourProvider` in consumer
ExUnit tests. It checks that `/2` uses the supplied decoder; envelope providers
supply a matching `payload:`. ExUnit is not a runtime dependency. The
[Livebook](../livebooks/get-started.livemd) runs both policy enforcement and
provider conformance. Decoder errors, exceptions, and scalar results are
malformed payloads. A refused JWS protected header cannot be verified and is an
invalid signature; malformed claim types also remain invalid signatures.

## Recipes

Each `use AshHooks.Provider` fragment below belongs inside a provider module.
These fragments are compiled inside complete provider modules and exercised in
a real application. Complete module blocks can be placed in their own files.

### HMAC of the body in a header

The most common shape: an HMAC over the exact raw body, hex or base64 encoded,
in one header.

<!-- tested: verify-shop-provider -->
```elixir
defmodule MyApp.Webhooks.Shop do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-shop-signature"},
      encoding: :base64
    ]
end
```

This example verifies a base64-encoded HMAC-SHA256 of the exact request body.

### A signature header with a fixed prefix

Some senders put the algorithm name in front of the signature.

<!-- tested: verify-prefixed-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :hmac_sha256,
    signature: {:header, "x-hook-signature", prefix: "sha256="},
    encoding: :hex
  ]
```

This example expects `sha256=` before a lowercase hexadecimal signature.
The prefix is matched without regard to ASCII case and is not part of the
signature.

### A secret delivered as hex or base64

When the sender's documentation says to decode the secret before using it as
the HMAC key, set `key_encoding`.

<!-- tested: verify-encoded-key-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :hmac_sha256,
    signature: {:header, "x-encoded-key-signature"},
    encoding: :hex,
    key_encoding: :hex
  ]
```

This example decodes a hexadecimal secret before computing the HMAC.

### A timestamp and signatures in one header

A structured header carries `key=value` pairs: a timestamp and one or more
signatures. Any listed signature that verifies is accepted, which lets the sender
rotate keys.

<!-- tested: verify-structured-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :hmac_sha256,
    signature: {:structured_header, "x-payments-signature", signature_key: "v1"},
    timestamp: {:signature_field, "t"},
    signed_input: [:timestamp, ".", :body],
    tolerance_seconds: 300
  ]
```

This example uses the secret unchanged and signs `timestamp.body`. It accepts
any valid `v1` signature in the structured header.

### Standard Webhooks

[Standard Webhooks](https://www.standardwebhooks.com) senders sign
`id.timestamp.body` and send a space-separated list of `v1,<base64>` signatures.

<!-- tested: verify-standard-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :hmac_sha256,
    signature:
      {:structured_header, "webhook-signature",
       signature_key: "v1", pair_separator: " ", key_value_separator: ","},
    encoding: :base64,
    key_prefix: "whsec_",
    key_encoding: :base64,
    timestamp: {:header, "webhook-timestamp"},
    signed_input: [{:header, "webhook-id"}, ".", :timestamp, ".", :body]
  ]
```

For the asymmetric `v1a` variant, use `algorithm: :ed25519`,
`signature_key: "v1a"`, and `key_prefix: "whpk_"`; the secret source returns the
sender's public key.

ash_hooks signs its outbound webhooks using Standard Webhooks. Configure
inbound key decoding according to the sender's documented key format.

### Method, URL, body, and timestamp

Some senders sign the request line as well as the body. The signed parts are
listed in order:

<!-- tested: verify-request-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :hmac_sha256,
    signature: {:header, "x-request-signature"},
    encoding: :base64,
    timestamp: {:header, "x-request-timestamp"},
    timestamp_unit: :milliseconds,
    signed_input: [:method, :url, :body, :timestamp]
  ]
```

Some application-defined schemes transform selected URL escapes before signing.
Implement that transformation in a trusted `signed_input` function:

<!-- tested: verify-crm-provider -->
```elixir
defmodule MyApp.Webhooks.Crm do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-request-signature"},
      encoding: :base64,
      timestamp: {:header, "x-request-timestamp"},
      timestamp_unit: :milliseconds,
      signed_input: {__MODULE__, :signed_input}
    ]

  alias AshHooks.Provider.Signature

  @decoded %{
    "%3A" => ":",
    "%2F" => "/",
    "%3F" => "?",
    "%40" => "@",
    "%21" => "!",
    "%24" => "$",
    "%27" => "'",
    "%28" => "(",
    "%29" => ")",
    "%2A" => "*",
    "%2C" => ",",
    "%3B" => ";"
  }

  def signed_input(raw_body, ctx) do
    with method when is_binary(method) <- ctx[:method],
         uri when is_binary(uri) <- ctx[:request_uri],
         timestamp when is_binary(timestamp) <- Signature.header(ctx, "x-request-timestamp") do
      method <> decode(uri) <> raw_body <> timestamp
    end
  end

  defp decode(uri) do
    Regex.replace(~r/%(?:3A|2F|3F|40|21|24|27|28|29|2A|2C|3B)/i, uri, fn escape ->
      Map.fetch!(@decoded, String.upcase(escape))
    end)
  end
end
```

A function that returns anything other than a binary, or raises, fails
verification.

### Sorted form fields

This application-defined example uses HMAC-SHA1 over the public URL and sorted
form fields. Its JSON variant verifies a body digest before signing the URL.

<!-- tested: verify-form-provider -->
```elixir
defmodule MyApp.Webhooks.Voice do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha1,
      signature: {:header, "x-form-signature"},
      encoding: :base64,
      signed_input: {__MODULE__, :signed_input}
    ]

  alias AshHooks.Provider.Signature

  def signed_input(raw_body, %{request_uri: url}) when is_binary(url) do
    query = URI.parse(url).query || ""

    case for {"body_digest", hash} <- URI.query_decoder(query), do: hash do
      [] ->
        url <> form_suffix(raw_body)

      [hash] ->
        digest = Base.encode16(:crypto.hash(:sha256, raw_body), case: :lower)
        if Signature.compare(digest, hash) == :ok, do: url

      _ ->
        nil
    end
  end

  def signed_input(_raw_body, _ctx), do: nil

  defp form_suffix(raw_body) do
    raw_body
    |> URI.query_decoder()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, values} ->
      values |> Enum.uniq() |> Enum.sort() |> Enum.map(&[name, &1])
    end)
    |> IO.iodata_to_binary()
  end
end
```

Declare `body_format :form` on the inbound route (or implement `body_format/0`)
so the verified form body is decoded into the ledger payload.

### A signature over selected payload fields

This example authenticates selected payload fields and derives its delivery
identity from the authenticated event ID.

<!-- tested: verify-fields-provider -->
```elixir
defmodule MyApp.Webhooks.Store do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-fields-signature"},
      encoding: :base64,
      signed_input: {__MODULE__, :signed_input}
    ]

  def signed_input(raw_body, _ctx) do
    with {:ok, %{"created_at" => created, "event_id" => id}} <- Jason.decode(raw_body),
         true <- is_integer(created) and created >= 0,
         {:ok, id} <- event_id(id) do
      Integer.to_string(created) <> "." <> id
    end
  end

  # Deduplicate on the signed id: unsigned fields must not mint a new identity.
  @impl true
  def event_identity(%{"event_id" => id}), do: event_id(id)
  def event_identity(_payload), do: {:error, :malformed_payload}

  defp event_id(id) when is_binary(id) and id != "", do: {:ok, id}
  defp event_id(id) when is_integer(id) and id >= 0, do: {:ok, Integer.to_string(id)}
  defp event_id(_id), do: {:error, :malformed_payload}
end
```

**Fields outside the signed input are not authenticated.** Treat them as hints
and fetch authoritative data from the sender's API before acting on them.

### An RSA signature header

For public-key schemes, the secret source returns the sender's public key as
PEM. This example verifies an RSA PKCS#1 v1.5 signature with SHA-256 over the
base64-encoded request body:

<!-- tested: verify-rsa-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :rsa_pkcs1_sha256,
    signature: {:header, "x-rsa-signature"},
    encoding: :base64,
    signed_input: [{:base64, :body}]
  ]
```

RSA-PSS, ECDSA, and Ed25519 work the same way with their `algorithm` values.
ECDSA signatures are DER by default; set `ecdsa_format: :raw` for the
fixed-width `r || s` form.

### A JWS or JWT as the body

Some senders deliver a compact JWS, often a JWT (JSON Web Token), as the whole
body. Your configuration selects the algorithm. Verification rejects a token whose
protected `alg` header does not match. A token whose header names a different algorithm, `none`, a critical
extension, or an unencoded payload is rejected. So is a token with padded
segments. When the payload is a JSON object with `exp` or `nbf` claims, they are
enforced.

<!-- tested: verify-jws-provider-in-application -->
```elixir
use AshHooks.Provider,
  verify: [
    algorithm: :rsa_pkcs1_sha256,
    signature: :jws_body
  ]
```

The generated `decode_payload/1` stores the verified JWS payload in the ledger,
and ingress needs no signature header. The generated `event_identity/1`
deduplicates on the SHA-256 of the verified payload encoded as canonical JSON
with object keys sorted and array order preserved (`AshHooks.Provider.Scheme.payload_identity/1`),
so the same signed content counts once even if it arrives with a differently
encoded signature. The example pins RS256 and loads a PEM-encoded RSA public key
from the secret source.

The ledger's `inbound_delivery.json_decoder` sets the JSON policy for each
request. It is an MFA called with the JSON bytes followed by its configured
arguments, returning `{:ok, map_or_list}` or `{:error, reason}`; the default
is `{Jason, :decode, []}`. The same function decodes the protected header,
claims, and delivered payload. Claims and delivery decode the same payload
bytes without caching a value between callbacks. A payload the decoder refuses
is a malformed payload; a protected header it refuses is an invalid signature,
as are invalid `exp` or `nbf` types.

A host-written verifier receives this function as `ctx.json_decoder`.
Generated payload decoders use it even when verification is overridden.
Direct calls to the generated `decode_payload/1` use `Jason.decode/1`.
Providers overriding that decoder must add `decode_payload/2` before a ledger
configures `json_decoder`, and decode JSON only through the supplied function.
Use `AshHooks.Provider.Conformance` in provider tests to enforce that contract.
See the tested migration example in `UPGRADING.md`.

### Enforce a signed send time

Use signed-timestamp replay protection when the sender authenticates its send
time and the receiver needs a receipt retention floor. For a top-level JSON
timestamp stored as Unix milliseconds, configure the field and protocol limits
in the provider. For example, a sender might allow 120 seconds of age, 20
seconds of future skew, and a three-second allowance for receiver clock differences.

<!-- not-run: This provider and inbound declaration depend on the sender's contract and host ledger. -->
```elixir
defmodule MyApp.Webhooks.SignedOrders do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-orders-signature"},
      signed_timestamp: {{:body_field, "sent_at"}, 120, 20, 3}
    ]
end

# Inside the inbound ledger's webhooks block:
inbound :orders do
  provider MyApp.Webhooks.SignedOrders
  secret {:app_env, [:my_app, :webhook_secret]}
  replay_protection {:signed_timestamp, 120, 20, 143}
end
```

For a signed header or structured signature field, use
`signed_timestamp: {:timestamp, 120, 20, 3}` with a matching `timestamp:`
option and `signed_input: [:timestamp, ".", :body]`. The separator must begin
with a non-digit byte. Use `timestamp_unit: :milliseconds` when the header
carries milliseconds. The JSON body recipe reads its covered field through
the ledger's configured decoder after verification.

For other canonicalization rules, implement `signed_timestamp_coverage/0`
and return `{:ok, %AshHooks.Provider.SignedTimestamp{unix_ms: time}}` from
`verify_signature/3` when `ctx[:signed_timestamp?]` is true. Authenticate
the exact input before projecting the time. Test that changing the time
invalidates the signature. Set the coverage origin to `:body` or
`:protected_header` according to the actual protocol.

Ingress accepts timestamps at both ends of the declared age and future skew
window. `Ingress.prune/2` deletes terminal receipts only after the retention
interval measured from their first insertion, and only before the caller's
cutoff. Keep longer retention when the sender can freshly sign a retry of the
same event. A signed-timestamp route uses verified ingress for every delivery.
Configure a separate legacy route for a sender's unsigned handshake.

### A timestamp in another format

When the timestamp is not Unix seconds or milliseconds, read it with a host
function that returns `{:ok, unix_seconds}` or `:error`. This example also
signs a header value and the request path:

<!-- tested: verify-date-provider -->
```elixir
defmodule MyApp.Webhooks.Parcels do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-dated-signature", prefix: "sha256="},
      encoding: :hex_any,
      signed_input: [{:header, "x-timestamp"}, :method, :path, :body],
      timestamp: {__MODULE__, :timestamp},
      tolerance_seconds: 60
    ]

  alias AshHooks.Provider.Signature

  # "Tue, 19 Aug 2025 20:37:09 -0000" (RFC 2822 with a numeric offset)
  def timestamp(_raw_body, ctx) do
    with value when is_binary(value) <- Signature.header(ctx, "x-timestamp"),
         [_, day, month, year, time, sign, hours, minutes] <-
           Regex.run(
             ~r/\A\w{3}, (\d{1,2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) ([+-])(\d{2})(\d{2})\z/,
             value
           ),
         month when is_integer(month) <- month_number(month),
         {:ok, date} <- Date.new(String.to_integer(year), month, String.to_integer(day)),
         {:ok, time} <- Time.from_iso8601(time),
         {:ok, datetime} <- DateTime.new(date, time) do
      offset = String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60
      offset = if sign == "-", do: -offset, else: offset
      {:ok, DateTime.to_unix(datetime) - offset}
    else
      _ -> :error
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  defp month_number(name), do: Enum.find_index(@months, &(&1 == name)) |> then(&(&1 && &1 + 1))
end
```

This example parses an RFC 2822 timestamp and signs the timestamp header,
method, path, and body.
A signed path must come from your own routing (`request_uri`), never from a
header the sender controls.

### Two schemes on one route

Override `verify_signature/3` and call `AshHooks.Provider.Scheme.verify/4` when
a route must choose between schemes, for example while a sender migrates from
one version to the next:

<!-- tested: verify-migrating-provider -->
```elixir
defmodule MyApp.Webhooks.Migrating do
  use AshHooks.Provider
  alias AshHooks.Provider.{Event, Scheme, Signature}

  @impl true
  def verify_signature(raw_body, ctx, secret) do
    if Signature.header(ctx, "x-signature-v2"),
      do: Scheme.verify(raw_body, ctx, secret, v2()),
      else: Scheme.verify(raw_body, ctx, secret, v1())
  end

  @impl true
  def signature_source, do: :request

  @impl true
  defdelegate parse_event_type(payload), to: Event, as: :parse
  @impl true
  defdelegate handle_event(type, payload), to: Event, as: :build

  defp v1, do: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

  defp v2,
    do: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-signature-v2"},
      timestamp: {:header, "x-timestamp"},
      signed_input: [:timestamp, ".", :body]
    ]
end
```

A present newer header is authoritative here: a request carrying a bad v2
signature never falls back to v1. `signature_source/0` returning `:request`
tells ingress that the provider reads its own signature from the headers.

### HTTP Message Signatures (RFC 9421) with RequestSeal

Use [RequestSeal](https://hex.pm/packages/request_seal) with
`{:request_seal, "~> 1.0"}` for HTTP Message Signatures (RFC 9421). Its
`RequestSeal.AshHooks` adapter integrates verification into a provider.
Follow its [webhooks guide](https://hexdocs.pm/request_seal/ash-hooks.html) for
the policy and key resolver.

Pass the exact public request URL and `conn.req_headers` to ingress so the adapter
can reconstruct covered components and individual header lines. Configure body
integrity checks and required signed components in the policy. The ash_hooks
ledger deduplicates deliveries; configure a RequestSeal replay store when each
signature nonce must be accepted only once. A policy with `replay: :not_required`
relies on the ledger for delivery deduplication and does not provide nonce reuse
protection.

### Verify with a remote JWKS

Start the cache as a child of the host supervisor.

<!-- not-run: Start this child in the host application's supervision tree. -->
```elixir
{AshHooks.VerificationKeys.Cache, []}
```

Configure the sender's algorithm and covered send time. This example expects
an Ed25519 compact JWS whose payload has a Unix millisecond `sent_at` claim.

<!-- not-run: Define this provider in the host application with its sender's protocol limits. -->
```elixir
defmodule MyApp.Webhooks.Publisher do
  use AshHooks.Provider,
    verify: [
      algorithm: :ed25519,
      signature: :jws_body,
      signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 2}
    ]
end
```

On an unscoped, single-tenant ledger with an `inserted_at` timestamp, enroll
the exact issuer, deployment audience, algorithm and HTTPS key-set URL.

<!-- not-run: This declaration requires a host ledger and an enrolled sender. -->
```elixir
webhooks do
  remote_key_profile :publisher do
    authority "publisher"
    trust_revision 1
    algorithms [:ed25519]
    url "https://keys.example.com/webhooks/jwks.json"
    issuer "https://publisher.example.com"
    audience "myapp-production-webhooks"
  end

  inbound :publisher do
    provider MyApp.Webhooks.Publisher
    verification_keys {:remote, :publisher}
    replay_protection {:signed_timestamp, 120, 10, 132}
  end
end
```

Use one audience per enrollment. Ingress requires the exact audience as a
string or a single-element array in the signed payload. Its case-sensitive
protected `kid` selects public material from the enrolled set. Ingress ignores
`jku`, `x5u`, embedded keys and certificates in the JWS header. The route's
JSON decoder must agree with the strict parse of the protected header and
claims. A hand-written verifier declares `remote_key_algorithm/0` and
`verification_key_selector/2` and verifies the compact JWS using the supplied
`AshHooks.Custody.PublicKey`.

For tenant or scope routes, add `source_record` to the inbound declaration,
enable `record_provider_alias :on` on the ledger and declare
`remote_verification :on` on the source. Use the same transactional
SQLite or PostgreSQL write repository for both resources. Follow the
[migration notes](../../UPGRADING.md#remote-jws-verification). Create a source
with a host Ash action, then call
`AshHooks.InboundSource.enroll_remote_keys(source, url, audience, tenant: tenant)`
from the authorized enrollment path. The URL must use the profile's HTTPS
origin. The source's audience remains fixed across URL and trust revisions.
Pass the trusted tenant and configured scope into ingress. Authorize the
scoped system actor to read the source, guard its revision, and admit the
receipt. Pause and revision changes serialize with receipt admission.

If the sender has no covered send time, use `replay_protection :durable_identity`,
`source_binding :authenticated`, and a ledger with
`retain_replay_identities :on`. The digest of the authenticated JWS payload
survives permitted receipt compaction. An older first presentation can still
be admitted while the sender's key is trusted.

The cache can warm a declaration profile with
`AshHooks.VerificationKeys.Cache.warm/1`. Cache freshness is capped at five
minutes and can be shortened by the host or publisher. Give rotated keys new
IDs and publish them before use. Known keys can verify during a publisher
outage until their snapshot expires. A missing key is a signature refusal
only after a completed authoritative refresh. Fetch failure, cooldown or
saturation yields `KeyUnavailable`. Plug answers 503 with
`Webhook-Error-Code: dependency_unavailable` and `Retry-After`.

For a static trust-policy change, quiesce the routes, invalidate the old
authority revision on each node, and serve the changed declaration with an
advanced `trust_revision`. Re-enroll any source records before resuming their
routes. Keep the same audience for the same enrollment and allocate a new
audience for a new ownership assignment. Redrive uses the first receipt's
payload and provider alias.

### Verify outside Ingress

Use `AshHooks.RemoteKeyProfile.verify/4` for provider messages received through
another transport, such as a queue, stream or file drop. Declare the profile
on a resource and start `AshHooks.VerificationKeys.Cache` under your supervisor.
An inbound route declaration is optional. Call the verifier outside a database
transaction, with the provider's original body and the profile chosen by your
application.

The returned `AshHooks.RemoteKeyProfile.Verified` contains the enrolled source,
the same identity Ingress derives, and the payload. For SNS, it includes the
signed send time and only the envelope fields the signature covers, including
subscription confirmations. Unsigned fields such as `MessageAttributes` are
left out. For compact JWS it includes
the verified claims and leaves `signed_at_ms` unset. The issuer's signed `exp`
and `nbf` limits still apply.

Your consumer owns replay protection, acceptable message age, retention and
control handling. Verification does not write a delivery receipt or run a
handler. You can use the returned `identity` in your consumer's receipt store.

## Key rotation

For declaration-level key sources, rotate a shared secret or public key without
dropping deliveries:

- On an inbound declaration without `source_record`, add `previous_secret` with the outgoing key's
  source. Both keys verify until you remove it.
- Structured headers can carry several signatures; any one that verifies is
  accepted.
- `AshHooks.Provider.Scheme.verify/4` and the `AshHooks.Provider.Signature`
  functions accept a list of keys.

Add `previous_secret` beside `secret` in the inbound declaration, using the
same resolver shapes for the outgoing key. Both values can use tenant-aware
sources. Remove the previous source when the overlap period ends. For source records,
`roll_secret/2` sets a dated previous custody key. The deadline excludes it even
before the expiry sweep runs; schedule both source expiry and registry disposal.
Public-key registration replaces the pinned key without an automatic overlap.
See [the key guide](key-custody.md#own-inbound-source-keys).

## Classifying events and running your actions

Providers that keep the generated `parse_event_type` callback classify verified
requests as `:webhook` and keep the sender's event names in the payload. Override
`parse_event_type/1` and
`handle_event/2` to map event names to your own atoms and run idempotent
application actions. This example returns the classified event; the
[get-started application](get-started.md#declare-the-resources) shows a database update:

<!-- tested: verify-classification-provider -->
```elixir
defmodule MyApp.Webhooks.Orders do
  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-orders-signature"}]

  @types %{"order.paid" => :order_paid, "order.refunded" => :order_refunded}

  @impl true
  def parse_event_type(%{"type" => type}) do
    case Map.fetch(@types, type) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, :unknown_event_type}
    end
  end

  def parse_event_type(_payload), do: {:error, :malformed_payload}

  @impl true
  def handle_event(:order_paid, payload),
    do: {:ok, %AshHooks.Provider.Event{type: :order_paid, payload: payload}}

  def handle_event(:order_refunded, payload),
    do: {:ok, %AshHooks.Provider.Event{type: :order_refunded, payload: payload}}
end
```

Map event names with an explicit table; never call `String.to_atom/1` on request
data. An unknown type is recorded as a permanent failure, so it does not retry
forever. Write `handle_event/2` so that running it twice for the same event is
harmless: the ledger deduplicates deliveries, but a crash after your side effect
and before the ledger update re-runs the handler on redelivery.

An explicit `event_id` extractor takes precedence. Otherwise ingress uses
`event_identity/2` when exported, then `event_identity/1`. With neither callback,
it uses the raw-body digest. Configured JWS-body providers supply their generated
identity from canonical JSON of the verified payload.

## When configuration is not enough

Implement `verify_signature/3` yourself. The building blocks are public in
`AshHooks.Provider.Signature`:

- `hmac/4`, `rsa/4`, `ecdsa/4`, `ed25519/4`, and `jws/3` verify signatures;
- `compare/2` compares two binaries in constant time;
- `header/2` reads a request header without regard to case;
- `check_timestamp/3` applies a symmetric replay window.

<!-- tested: verify-custom-provider -->
```elixir
defmodule MyApp.Webhooks.Custom do
  use AshHooks.Provider
  alias AshHooks.Provider.{Event, Signature}

  @impl true
  def verify_signature(raw_body, ctx, secret) do
    with nonce when is_binary(nonce) <- Signature.header(ctx, "x-nonce"),
         signature when is_binary(signature) <- Signature.header(ctx, "x-signature") do
      Signature.hmac(nonce <> ":" <> raw_body, signature, secret, digest: :sha512)
    else
      _ -> {:error, :invalid_signature}
    end
  end

  @impl true
  def signature_source, do: :request

  @impl true
  defdelegate parse_event_type(payload), to: Event, as: :parse
  @impl true
  defdelegate handle_event(type, payload), to: Event, as: :build
end
```

Hold your own implementation to the same rules: verify the exact raw bytes,
compare in constant time, take keys and options only from your code, and return
an error tuple for every malformed input.

## Test your provider

Test with the sender's published known-answer vectors where they exist, and
with signatures you compute yourself:

<!-- tested: verify-provider-test-in-application -->
```elixir
test "accepts a signed body and rejects a changed byte" do
  secret = :crypto.strong_rand_bytes(32)
  body = ~s({"type":"order.paid","id":"evt_1"})
  signature = :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
  ctx = %{headers: %{"x-orders-signature" => signature}}

  assert :ok = MyApp.Webhooks.Orders.verify_signature(body, ctx, secret)

  assert {:error, :invalid_signature} =
           MyApp.Webhooks.Orders.verify_signature(body <> " ", ctx, secret)
end
```

Direct calls accept a `:now_ms` entry in the context to pin the clock for
timestamp tests. Ingress never forwards it from a request.

## Receive with an inbound source resource

Use `AshHooks.InboundSource` when the application owns inbound rotation,
retirement, provider selection, and pause on an Ash resource. Keep the host's
storage, policies, and multitenancy. Configure its `inbound_source` section with
`ledger`, `key_registry`, `custodian`, a `providers` alias-to-module allowlist,
and locally declared `scope` tuples. The default declaration-name attribute is
`:source`; `source_attribute` can rename it. The generated identity combines
that attribute and scope under tenancy. See the
[source DSL](../dsls/DSL-AshHooks.InboundSource.md) for options and
`AshHooks.InboundSource` for the injected columns, identity, and actions.

The source, ledger, and registry share transactional storage and tenancy. Source
and ledger tenant attribute names and types must agree; scope names, types,
constraints, and nonnullable attributes must match the ledger's `scope_identity`.
Migrate all injected columns. Set ledger `record_provider_alias :on`, migrate
its nullable `provider_alias` atom column, and set the inbound declaration's
`source_record` to the source resource. A row stores a provider alias, never a
module from request data. Restrict injected machine actions and authorize callers
before lifecycle functions, which use `authorize?: false`.

With `source_resource`, `source_name`, `account_id`, `provider_alias`, and `tenant`
resolved by the application, generate a sender's HMAC key and rotate it:

<!-- tested: inbound-source-lifecycle -->
```elixir
{:ok, source, initial_disclosure} =
  AshHooks.InboundSource.create_source(
    source_resource,
    %{source: source_name, account_id: account_id, provider: provider_alias},
    tenant: tenant,
    generate: {:standard_webhooks, :v1}
  )

{:ok, source, next_disclosure} =
  AshHooks.InboundSource.roll_secret(source,
    tenant: tenant,
    generate: {:standard_webhooks, :v1},
    overlap_seconds: 3600
  )

{:ok, source} = AshHooks.InboundSource.expire_previous_secret(source, tenant: tenant)
```

Deliver each disclosure securely once. It is never persisted, logged, or emitted
in telemetry. Rotation admits the previous key only until its dated retirement
time, and a second roll refuses while that overlap remains active. A lost
current disclosure uses `reissue_secret/2`, preserving the previous key and its
deadline. Import sender-issued bytes with `material:` and `kind:`; only standard
v1 can be generated. For asymmetric senders, register their public key with
`register_public_key/3` and a required asymmetric `kind:`. Both creation and
registration validate that the key decodes under that kind before writing.
Kinds are `{:standard_webhooks, :v1a}` for `whpk_`, `:ed25519`, the six RSA
PKCS1/PSS algorithms, and the two ECDSA curve/digest algorithms named by
`AshHooks.Provider.Scheme`. Private keys stay with the sender. Providers receive
an `AshHooks.Custody.PublicKey` struct that pins the algorithm, digest, padding,
and curve. HMAC refuses this value with `KeyKindMismatch` (HTTP 500), so a
provider alias cannot turn published public bytes into an HMAC secret.

Direct callers can call `AshHooks.Ingress.resolve_source/3` with ledger, name,
`tenant:`, and `scope:`. The returned `AshHooks.Inbound.ResolvedSource` contains
cast scope, selected provider and alias, pause state, admitted custody keys, and
a separate pinned public key. On legacy routes, pass it as `:resolved_source`
in the ingest context for that same request. Durable routes resolve the source
inside ingress. The [Livebook](../livebooks/get-started.livemd#inbound-source-records)
runs the legacy path.

On legacy routes, Plug resolves the source before handshake, then uses its
selected provider for verification and response policy. Missing source rows
return 404. Other resolution failures retain the declaration's handshake and
response path. On durable routes, Plug checks the method first and ingress
resolves the source once for verification and response policy. On lookup
failure the pinned provider, when configured, receives the error before the
host's `:respond` callback and the default response. A replay storage failure
uses the default 503 with `Retry-After` and
`Webhook-Error-Code: dependency_unavailable`.
A reference destroyed after resolution triggers one fresh source read; verification
retries only when the owner no longer admits the failed reference. A still-admitted
reference unknown to custody remains `UnknownKey`. Paused rows still
reach the provider's paused response policy. Claimed receipts use their stored
provider alias, payload, and scope, so source deletion, pause, or rotation does
not stop recovery. During migration, run `adopt_provider_alias/4` outside an
outer transaction with the old module as `expected_provider:` until `remaining`
is zero. See [the upgrade procedure](../../UPGRADING.md) for cutover ordering.

Providers may implement `parse_event_type/2`, `event_identity/2`, and
`handle_event/3` to receive `AshHooks.Provider.DeliveryContext`. These arities are
preferred; existing arities still work. The context documents which fields are
available at parsing, identity, and handling, including recovery. Tenant, source,
cast scope, and provider alias exist at every phase; persisted delivery and
external event IDs exist only at handling. Headers are absent from this durable
context. Recovery reconstructs it from the receipt.

## Decide in the response

Some senders wait for an answer: they post a request, such as an authorization
check, and act on the decision in the response body. That answer cannot wait for
a background handler, so this path does not use ingress or the ledger. The host
verifies the signature in its own Plug, decides in its own code, and writes the
decision into the response. No ledger row is written and nothing is retried.

The plug below receives a Standard Webhooks request. It takes the exact raw bytes
from `AshHooks.BodyReader` when the endpoint's parser has cached them, and
otherwise reads the body itself up to a fixed limit. It passes exactly the three
signed headers to `AshHooks.Signing.verify/4`; a missing or repeated header fails
closed. The verification key belongs to the tenant: each tenant's key comes from
the host, and the tenant was resolved by an earlier plug, exactly as for any other
tenant-scoped route.

<!-- tested: verify-sync-decision-plug -->
```elixir
defmodule MyAppWeb.DecisionPlug do
  @behaviour Plug

  import Plug.Conn

  @max_body 64_000
  @signed ["webhook-id", "webhook-timestamp", "webhook-signature"]

  @impl true
  def init(options), do: options

  @impl true
  def call(conn, _options) do
    tenant = conn.assigns.tenant

    with {:ok, raw, conn} <- raw_body(conn),
         {:ok, headers} <- signed_headers(conn),
         {:ok, key} <- MyApp.DecisionKeys.verification_key(tenant),
         {:ok, %{id: webhook_id}} <- AshHooks.Signing.verify(raw, headers, key),
         {:ok, request} <- Jason.decode(raw) do
      decision = MyApp.Decisions.decide(tenant, webhook_id, request)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(decision))
      |> halt()
    else
      {:too_large, conn} -> conn |> send_resp(413, "") |> halt()
      :unreadable -> conn |> send_resp(400, "") |> halt()
      {:error, %Jason.DecodeError{}} -> conn |> send_resp(400, "") |> halt()
      _refused -> conn |> send_resp(401, "") |> halt()
    end
  end

  defp raw_body(conn) do
    case AshHooks.BodyReader.raw_body(conn) do
      nil -> read(conn)
      raw when byte_size(raw) <= @max_body -> {:ok, raw, conn}
      _oversized -> {:too_large, conn}
    end
  end

  defp read(conn) do
    case read_body(conn, length: @max_body) do
      {:ok, raw, conn} -> {:ok, raw, conn}
      {:more, _partial, conn} -> {:too_large, conn}
      {:error, _reason} -> :unreadable
    end
  end

  defp signed_headers(conn) do
    Enum.reduce_while(@signed, {:ok, %{}}, fn name, {:ok, headers} ->
      case get_req_header(conn, name) do
        [value] -> {:cont, {:ok, Map.put(headers, name, value)}}
        _none_or_repeated -> {:halt, {:error, :missing_header}}
      end
    end)
  end
end
```

`MyApp.DecisionKeys.verification_key/1` returns `{:ok, key}` for a tenant that
has one and `:error` otherwise. The key is the tenant's `whsec_` secret, or the
sender's `whpk_` public key for a sender that signs with ed25519; `verify/4`
selects the scheme from the prefix. An unknown tenant, a bad signature and a stale
timestamp all answer 401 with no decision. A body that cannot be read or is not
JSON answers 400, and one over the limit answers 413. Mount the plug behind the same tenant
resolution and the same `AshHooks.BodyReader` configuration as the
[webhook plug](#receive-with-the-plug).

The response is not authenticated. ash_hooks verifies the request; it does not
sign the answer. The sender can trust the decision only as far as it trusts the
TLS connection to your host. When the sender needs a signed answer, sign it with a
scheme the sender verifies.

Without the ledger there is no deduplication. `verify/4` refuses a timestamp
outside its tolerance (300 seconds by default), but a request replayed inside
that window verifies again. The plug therefore passes the `webhook-id` to the
decision: make the decision the same for the same ID, or record the ID and refuse
a second use.

For a sender with another signature scheme, call `AshHooks.Provider.Scheme.verify/4`
in place of `AshHooks.Signing.verify/4`. Pass it the exact body, a context with
the request's headers, method and public URL, as in
[Lower-level request context](#lower-level-request-context), the tenant's keys and
the same scheme options a provider declares. It returns `:ok` or an error.

## Verified facts and upstream proof

A provider's `verify_signature/3` may return `{:ok, facts}` instead of `:ok`.
Facts are a projection chosen by the provider: use string keys and JSON values,
with at most eight levels of nesting and 8 KiB encoded. Invalid facts fail closed
as `unknown_error`, including when recording is off. Never include credentials,
signatures, raw signature parameters or a complete upstream verification struct.
Select bounded metadata such as the credited key reference, covered fields or
a provider principal identifier.

Set `record_verified_facts :on` in the ledger's `inbound_delivery` section after
migrating its nullable sensitive map. The first authenticated receipt owns its
facts across duplicate requests, key rotation and recovery. Handlers read them
from `context.verified_facts`; inspection of that context hides the field.
Retention deletes the facts with the receipt, and payload redaction clears them.
When recording is off, valid facts still admit a request and are discarded.
`verified_facts` is reserved and cannot be a scope identity component.

An earlier verifier can pass an opaque result as `host_context` in the Plug
resolver's returned map, or in the context passed to `Ingress.ingest/4`.
It reaches only the provider's verification context. It is never persisted or
included in a package error, telemetry event or inspection. The provider remains
the admission authority: supplying a context term does not authenticate a request.

A provider that reuses upstream proof must bind it to this exact body's digest,
the resolved tenant and the source policy, including the source key it credits.
It must refuse a proof for another body, tenant, source or key. The upstream
verifier should consume a one-time nonce once; the provider checks the bound
proof instead of repeating that operation. Treat request URI and forwarding
headers as untrusted unless the host's ingress policy established them.

### Verify before resolving a source

Use a verification-first route when a trusted authority signs deliveries for
multiple enrollments. Pin the provider and its source alias on the inbound
declaration. Use a new declaration or drain its existing receipts before
changing the facts, alias, or identity contract.

<!-- not-run: The declaration uses host enrollment and custody modules. -->

```elixir
inbound :orders do
  provider MyApp.OrdersWebhook
  source_record MyApp.WebhookSource
  source_alias :orders
  source_resolution {:verified, {MyApp.WebhookIndex, :resolve, []}}
  verification_keys {:custody, {MyApp.WebhookKeys, :verification_handles, []}}
  custody_authority {:installation, MyApp.Custodian, {:sender_hmac, :sha256}}
  source_binding :authenticated
  event_context :verified_facts
  replay_protection :durable_identity
end
```

With an inbound ledger, enable `record_provider_alias :on` and
`record_verified_facts :on`. For durable byte identities also enable
`retain_replay_identities :on`. Use `verified_enrollment :on` on the source
in the same transactional SQLite or PostgreSQL repository. Migrate
`verified_authority`, `verified_enrollment_id`, `verified_subject_id`,
and `verified_subject_kind` as required text columns, `verified_topic` as
nullable text, and `verified_revision` as a required integer defaulting to
one. Use bigint for the revision on Postgres. Add the tenant-local
`unique_source` index and the all-tenant `unique_verified_enrollment`
index. Authorize the enrollment create, renewal, pause and resume as
administrative operations. Give the ingress actor access to
`:read_inbound_source`, `:guard_verified_enrollment`, and the applicable ledger
admission actions. The handler lease and recovery keep the existing ledger
machine contract.

A trusted Plug resolver or direct caller provides an
`AshHooks.Inbound.RouteBinding` as `:route_binding`. Set the declaration and
an immutable authority ID. Bind the route's tenant, scope and topic when it
names a particular destination. The custody MFA receives this binding and
returns one current handle and optionally one overlap handle. Use
`"installation:" <> authority` as the installation namespace, or
`{:tenant, custodian, kind}` with the prebound canonical Ash tenant. Provision
each authority with its own signing material. Custody retains the material
and verifies through opaque handles.

For JWKS, set `verification_keys {:remote, profile_name}` in place of the
custody options. Use the profile's authority ID in the route binding and
specify its audience. The profile's URL supplies the key before any source
lookup. A verification-first source has no per-source key URL.

The provider declares coverage with `verification_coverage/0`. For example,
`{:body, :account, "account_id", "topic"}` selects UTF-8 identifiers from
signed JSON. A handwritten verifier can return the same shape with
`:facts` for authenticated fact projections. Test the selected fields
with independent signature vectors. A provider with independent ingress
proof declares `{:independent, :account}` and implements
`assert_source_binding/2`. The trusted ingress supplies a
`BindingEvidence` in `:host_context`, containing the SHA-256 of the exact
body, a subject, a topic and the independently authenticated full enrolled
destination. Ingress exposes its subject and topic under
`verified_facts["ash_hooks_binding"]` when verified event context is enabled.

The source resolver gets the verified subject and route binding with the
authenticated topic. Use a host-authorized index with a native unique
identity for the authority and authenticated subject, including its topic
where the protocol enrolls topics separately. Return an
`AshHooks.Inbound.EnrollmentRef` with the immutable ID, revision, authority,
pinned provider alias, tenant and cast scope values. The tenant row is
authoritative. Pause it before revoking its index entry. Advance the source
revision before publishing a renewed ref. Keep old enrollment IDs and
ownership immutable. An authenticated request that races the revision
change receives a retryable refusal.

Network retries re-enter admission. A duplicate keeps the original payload
and facts. Fenced redrive uses that receipt directly and does no source
lookup, custody lookup or network work.

### Admit a signed member envelope

For a sender that signs one array containing events for multiple enrolled
accounts, add the following options inside a verification-first inbound
declaration. Start with a fresh declaration or drain its earlier receipts
before changing identity semantics.

<!-- not-run: These options require an enrolled member verifier and a host recovery schedule. -->

```elixir
delivery {:members, 100}
admission_timeout_ms 4_500
event_context :verified_facts
replay_protection {:signed_timestamp, 300, 10, 86_410}
```

The example uses a sender that accepts a five-minute signature window, ten
seconds of future skew, and retries with fresh signatures over 24 hours.
Declare ten seconds of clock allowance in `signed_timestamp_coverage/0`
and return `86_400` from `member_retry_horizon/0`. A protocol without
covered send time must use `replay_protection :durable_identity` and retain
its replay identities.

Declare `{:members, :account}` in `verification_coverage/0` for a top-level
array. For a signed object containing the array, add its field name as the
third element. In `verified_members/3`, validate the enrolled application
identity across the whole envelope, then return one
`AshHooks.Inbound.VerifiedMember` for each zero-based array index. Project
each signed account and optional topic, bound the facts to that member,
and list its stable object fields. Include all signed fields that distinguish
semantic events, even when a sender supplies an event ID. Omit documented
retry metadata from that list. Ingress reads and encodes the selected
fields itself, retaining explicit nulls and the order of arrays inside
each event. Member JSON integers must fit a signed 64-bit integer.
Fractional numbers must round-trip without a change to their decimal value.

Use the method, exact captured bytes, and enrolled public URI in the
verifier when the protocol signs them. Apply only the sender's specified URI
decoding. For an app-signed example see the
[HubSpot v3 request signature](https://developers.hubspot.com/docs/apps/developer-platform/build-apps/authentication/request-validation#validate-the-v3-request-signature).
Qualify the signature family of the actual subscription. Its signed app,
portal, subscription, object, occurrence, event ID, event type and remaining
stable fields distinguish events. The attempt counter belongs to the
delivery attempt. Use independently generated positive and negative vectors.

The resolver receives the trusted route and resolves each distinct subject
once. Its index maps the authority and subject to one canonical enrollment.
The tenant source checks each member's covered topic and the route's tenant
and scope constraints. Configure your ingress actor's policies for the
source read, revision guard and ledger's `:ingest_member` action
(`:ingest_protected_member` for retained identities). Configure database
checkout and host callback timeouts within the admission budget. Mount the
Plug before body parsing on this path so its admission timer includes
capture, and keep the trusted route resolver and request URI builder
bounded. Use a new route key namespace and enrollment when changing
ownership.

Direct callers use `AshHooks.Ingress.ingest_batch/4`. Plug uses the same
entry point and answers 200 only after every member is admitted or
deduplicated. A temporary failure answers 503 with `Retry-After`. Otherwise
a malformed envelope answers 400 and absent or out-of-scope enrollments
answer 404. The optional provider `response_batch/1` supplies the
representation for the enforced status. Successful groups survive an
interrupted or partially refused envelope.

Schedule `AshHooks.Ingress.reap/2` for every batch tenant or use
`AshHooks.reap_all/2` with the host's tenant inventory. Reaping claims
received rows, retries retryable failures, and takes over expired claims.
It runs the handler from the first stored member payload, alias, scope and
facts. Include the receipt or external event identity in idempotent handler
effects. An HTTP acknowledgment confirms the receipt commit.
