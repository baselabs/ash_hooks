<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Handle verified inbound events

Classify verified events, apply your application's JSON policy, run an
idempotent handler, and answer in the sender's response format. Start with
a [configured provider](verify-any-sender.md) and a ledger. HTTP response
callbacks require [the Plug](receive-http.md).

## Request-scoped JSON policy

Set ledger `inbound_delivery` option `json_decoder` to an MFA such as
`{MyApp.JsonPolicy, :decode, []}`. It receives bytes followed by its arguments
and returns `{:ok, map_or_list}` or `{:error, reason}`. The default is
`{Jason, :decode, []}`. Ingress uses one decoder policy for JWS protected
headers, claims, and delivery payloads. Scope is cast and constrained before
verification, including routes without source records.

Every required scope field must be present and nonnil; invalid scope is
`MalformedPayload`.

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

Generated JWS decoders honor the request policy without a host override;
direct `decode_payload/1` calls use Jason.
`AshHooks.Provider.Scheme.decode_payload/3` accepts the decoder as its third
argument. Direct `AshHooks.Provider.Signature.jws/3` calls accept
`json_decoder:` for protected headers and claims. Never decode a token in
place of verifying it first.

Explicit declaration `body_format` takes precedence over provider decoding,
then provider `body_format/0`, then JSON. An explicit format on a JWS route
decodes the token as that format rather than extracting claims.

Run `AshHooks.Provider.Conformance` with `provider: YourProvider` in consumer
ExUnit tests. It checks that `/2` uses the supplied decoder; envelope
providers supply a matching `payload:`. ExUnit is not a runtime dependency.
The [Livebook](../livebooks/get-started.livemd) runs both policy enforcement
and provider conformance. Decoder errors, exceptions, and scalar results are
malformed payloads.

A refused JWS protected header cannot be verified and is an invalid signature;
malformed claim types also remain invalid signatures.

## Classifying events and running your actions

Providers that keep the generated `parse_event_type` callback classify verified
requests as `:webhook` and keep the sender's event names in the payload. Override
`parse_event_type/1` and
`handle_event/2` to map event names to your own atoms and run idempotent
application actions. This example returns the classified event; the
[get-started application](../tutorials/get-started.md#declare-the-resources) shows a database update:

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

## Keep only a receipt

Set `payload_retention :none` inside an inbound declaration to keep decoded
event data out of the ledger and its backups. AshHooks stores an empty object
in the payload column. The receipt still records the event identity, type,
scope, digest, and processing state. The handler gets the verified event and
any enabled verified facts from the current request. Handler errors use fixed
classes, `handler_retry` and `handler_permanent`.

Allow sender redelivery through your signing and replay policy. A single
delivery must repeat the exact raw body. A new signature can accompany those
same bytes. For member delivery, the normalized signed projection must match
even if the sender reorders or re-signs the batch. A different digest under
the same identity is a duplicate and does not run the handler.

Receipt-only members run after their source group commits and within
`admission_timeout_ms`. The Plug acknowledges only when every member
is processed or permanently failed. A timeout, retryable handler failure,
or live lease returns 503 with `Retry-After`. A worker killed after claim
leaves a lease that a verified redelivery can take over once it expires.

Use the logical event identity to make your business effect idempotent.
`reap/2` and provider-alias adoption skip receipt-only events. Signed
confirmation controls still keep protocol metadata for reconciliation.
With a live claim, `redact_payload/5` returns the receipt unchanged without
calling the redactor. An expired claim gets `{:error, :stale_token}`.

Call `AshHooks.Ingress.ingest/4` for these routes outside any database
transaction. A rollback after the handler ran would lose the receipt that a
redelivery needs, so ingress refuses the call and does not run the handler.

To change an existing route, follow
[the cutover steps](../topics/support/upgrading.md#upgrade-4-2).

## Decide in the response

Some senders wait for an answer: they post a request, such as an authorization
check, and act on the decision in the response body. That answer cannot wait for
a background handler, so this path does not use ingress or the ledger. The host
verifies the signature in its own Plug, decides in its own code, and writes the
decision into the response. No ledger row is written and nothing is retried.

The plug below receives a Standard Webhooks request. It takes the exact raw
bytes from `AshHooks.BodyReader` when the endpoint's parser has cached them,
and otherwise reads the body itself up to a fixed limit. It passes exactly the
three signed headers to `AshHooks.Signing.verify/4`; a missing or repeated
header fails closed.

For an endpoint-bound v2a sender, use the producer's trusted endpoint ID
with the public keys. See
[Standard Webhooks verification](verify-any-sender.md#standard-webhooks).

The verification key belongs to the tenant: each tenant's key comes from the
host, and the tenant was resolved by an earlier plug, exactly as for any other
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
has one and `:error` otherwise. The key is the tenant's `whsec_` secret, or
the sender's `whpk_` public key for a sender that signs with ed25519;
`verify/4` selects the scheme from the prefix. An unknown tenant, a bad
signature and a stale timestamp all answer 401 with no decision. A body that
cannot be read or is not JSON answers 400, and one over the limit answers 413.

Mount the plug behind the same tenant resolution and the same
`AshHooks.BodyReader` configuration as the [webhook
plug](receive-http.md#mount-the-plug).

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
[Lower-level request context](verify-any-sender.md#direct-request-context), the tenant's keys and
the same scheme options a provider declares. It returns `:ok` or an error.

## Verification results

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
digest-only rejection row. Paused sources, unavailable custody, and
unrecognized callback failures do not create those rows or increase
failed-verification counts. Answer `:invalid_signature` and `:stale_timestamp`
with a 4xx response.

Return 5xx for missing secrets, paused sources, and retryable handler
failures. Acknowledge terminal permanent failures with 200 and expose them to
operators.

## Next steps

Set up [source records](configure-inbound-sources.md) when provider selection or keys vary by enrolled route.
