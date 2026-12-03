<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Receive webhooks over HTTP

Mount `AshHooks.Plug` to verify incoming HTTP requests and write a delivery
receipt. Start with the [inbound ledger tutorial](../tutorials/get-started.md)
and add Plug to your project. The examples below use Phoenix.

<a id="mounting-the-plug"></a>

## Mount the plug

Configure the raw-body reader in your Phoenix endpoint before the router.

<!-- tested: readme-install-endpoint -->
```elixir
plug Plug.Parsers,
  parsers: [:json],
  pass: ["*/*"],
  body_reader: {AshHooks.BodyReader, :read_body, []},
  json_decoder: Phoenix.json_library()
```

`mix igniter.install ash_hooks` attempts to add this reader. Review the result.
Pass `[only: ["/webhooks"]]` as the reader's third element to cache only webhook
routes. An existing body reader can call `AshHooks.BodyReader.put_raw_body/2`
with the complete bytes before parsing. Never reconstruct signed bytes from params.

Use a fixed source for a single-tenant ledger without scope fields. The
Payments provider is declared in the [signature guide](verify-any-sender.md#structured-signatures).

<!-- tested: readme-fixed-source -->
```elixir
# MyAppWeb.Endpoint, before the router
plug Plug.Parsers,
  parsers: [:urlencoded, :multipart, :json],
  pass: ["*/*"],
  json_decoder: Jason,
  body_reader: {AshHooks.BodyReader, :read_body, [only: ["/webhooks"]]}

# MyAppWeb.Router
forward "/webhooks/payments", AshHooks.Plug,
  resource: MyApp.WebhookLedger,
  source: :payments,
  request_uri: "https://hooks.example.com"
```

The plug verifies, stores the decoded payload and signed-byte digest, deduplicates,
claims the row under a time-limited ownership token, runs the handler, and records
the result. Configure it outside browser/session/CSRF pipelines. Default responses:

| Outcome | HTTP status |
| --- | --- |
| Terminal row: processed, permanently failed, or superseded | 200 |
| Pending, claimed elsewhere, or retryable row | 500 |
| Invalid signature, stale timestamp, or malformed payload error | 400 |
| Unknown source record | 404 |
| Unknown key or key-kind mismatch | 500 |
| Missing secret, paused source, unavailable key, or other ingest failure | 503 |
| Resolver not found or unavailable | 404 or 503 |
| Disallowed method or oversized direct read | 405 or 413 |

For receipt-only events, a custom 2xx response for a non-terminal receipt
becomes a retryable 503. Receipt-only member routes also use 503 while any
member still needs handling.

Default 503s include `retry-after: 60`; configure `retry_after:` to change it.
POST is the default method. Direct reads allow 8,000,000 bytes by default;
preceding parsers have their own limits. Missing or repeated signature headers
yield an unsigned-request error. With `ingress_tracking :on`, rejected
requests may store one digest row per source, scope, and body, rather than one
row per request.

Paused sources, unavailable custody keys, and unrecognized callback failures
do not create those rows or increase failed-verification counts.

For a scoped or multitenant ledger, use `resolve: {module, function, args}` to
resolve the application's inbound route and return `source`, `tenant`, `scope`, and `connection`.
Never trust path strings as tenants or convert them into module names. The scope
keys must match `scope_identity`; include them in the database unique index.

`request_uri:` accepts a configured public base URL or a callback returning the
full public URI. It never trusts the connection's internal host, scheme, or port.
Configured providers read their own headers.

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

The Plug calls the provider's `handshake/1` only on legacy delivery routes,
before method and signature checks. Configure a separate legacy route if
your sender needs this callback.

Response precedence is provider `response/1`, then the plug's `respond:` callback,
then `AshHooks.Plug.default_response/2`. A `refuse:` callback can customize refusal
headers and body while preserving the status and required headers.

## Next steps

Review the [security guarantees](../topics/support/security-guarantees.md) for the verification,
transport, and storage boundaries AshHooks enforces.

Set up [handler callbacks](handle-inbound-events.md) or [resolve source records](configure-inbound-sources.md) for scoped routes.
