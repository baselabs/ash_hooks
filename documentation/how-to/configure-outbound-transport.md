<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Configure outbound destinations and transport

Require HTTPS, apply destination policy, or supply a transport for a
webhook route. Start with the [outbound tutorial](../tutorials/get-started.md#create-an-outbound-delivery)
and a controlled receiver.

## Require HTTPS for webhook endpoints

To require HTTPS, add `destination_schemes [:https]` inside the
`endpoint` block of your webhook endpoint resource. The generated
`url` attribute enforces it on creation and update. A declared
`AshHooks.Endpoint.Url` attribute or subtype must use the same schemes.
For a consumer action argument of that type, set
`constraints: [schemes: [:https]]` on the argument.

Delivery applies the resource rule to stored URLs, including rows
registered before the change. HTTP deliveries dead-letter as
`destination_denied` on their first attempt. Update those URLs to HTTPS
before enabling the declaration to continue sending to those receivers.
The default permits both HTTP and HTTPS.

## Keep destination policy and transport decisions explicit

This policy admits normal HTTPS destinations to the package's public-address
check. It denies other schemes. The transport implements the native
`c:AshHooks.Transport.request/5` contract and applies an application timeout while
retaining the bounded adapter's DNS validation, TLS, connection pinning, and
response limits. Replace its body with your own protocol when adopting another
transport, preserving the same result contract.

<!-- tested: operations-transport -->
```elixir
defmodule MyApp.WebhookNetwork do
  @behaviour AshHooks.DestinationPolicy
  @behaviour AshHooks.Transport

  @impl AshHooks.DestinationPolicy
  def check("https://" <> _rest, _context), do: :default
  def check(_url, _context), do: :deny

  def transport(_endpoint, _tenant), do: __MODULE__

  @impl AshHooks.Transport
  def request(method, url, headers, body, opts) do
    AshHooks.Http.Bounded.request(method, url, headers, body, Keyword.put(opts, :timeout, 5_000))
  end
end
```

Wire both callbacks into the worker macro, or use this direct-run configuration.
It runs the `delivery` from the catalog example and records real attempt history:

<!-- tested: operations-send -->
```elixir
run_config = [
  deliveries: MyApp.OutboundDelivery,
  endpoints: MyApp.WebhookEndpoint,
  attempts: MyApp.OutboundAttempt,
  secret_resolver: {MyApp.Secrets, :webhook_secret},
  destination_policy: {MyApp.WebhookNetwork, :check},
  transport: {MyApp.WebhookNetwork, :transport}
]

:ok = AshHooks.Delivery.run(%{"delivery_pk" => AshHooks.PrimaryKey.encode(delivery)}, run_config)
sent_delivery = Ash.get!(MyApp.OutboundDelivery, delivery.id, authorize?: false)
```

A policy receives `endpoint_id` and `tenant`. `:deny` dead-letters without sending;
`:default` runs the package's public-address gate. `:allow` bypasses that gate,
so reserve it for an explicit application trust decision. The HTTP adapter's own
address validation still applies. A non-HTTP transport must enforce its own
connection boundary. Keep validation enabled for untrusted destinations.

A policy exception or invalid result retries as `destination_policy_failed`. A
resolver exception or invalid transport retries as `transport_resolution`; it
does not silently fall back to HTTP. The runtime classifies transport results:
2xx succeeds, 408/429/5xx and transport errors retry, redirects are refused,
other 4xx dead-letter, and 410 records the endpoint-disable obligation.

The runner returns `:ok` after recording the outcome, or a snooze/error when
execution cannot finish. Read the persisted delivery to inspect `status` and
`last_error`.

Set `certificate_pin` to add a certificate or public-key digest check on HTTPS
using `AshHooks.Http.Bounded`. Use `delivery_headers` for application metadata;
signing, content type, and framing headers are reserved. A transport resolver
that raises, throws, exits, or returns an invalid module records a retryable
`transport_resolution` failure.

For HTTP clients outside delivery, follow the [pinned egress tutorial](../tutorials/pinned-egress.md).
A custom connection must validate destinations on each connect, reconnect,
redirect, and failover. Connect to an address returned by
`AshHooks.Ssrf.resolve_host_public/2` and retain the hostname for TLS.

## Next steps

Review the [security guarantees](../topics/support/security-guarantees.md) for the verification,
transport, and storage boundaries AshHooks enforces.

Use [telemetry and attempt history](observe-deliveries.md) to track failures.
