<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

[![Hex](https://img.shields.io/hexpm/v/ash_hooks.svg)](https://hex.pm/packages/ash_hooks)
[![HexDocs](https://img.shields.io/badge/docs-HexDocs-purple)](https://hexdocs.pm/ash_hooks)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/license/mit)
[![REUSE](https://api.reuse.software/badge/github.com/baselabs/ash_hooks)](https://api.reuse.software/info/github.com/baselabs/ash_hooks)
[![CI](https://github.com/baselabs/ash_hooks/actions/workflows/ci.yml/badge.svg)](https://github.com/baselabs/ash_hooks/actions/workflows/ci.yml)

# AshHooks

AshHooks adds inbound and outbound webhooks to [Ash Framework](https://hexdocs.pm/ash) resources.

- Verify incoming signatures and use a database ledger to deduplicate events and record handler outcomes.
- Sign outbound deliveries using [Standard Webhooks](https://www.standardwebhooks.com/), with per-endpoint retry and delivery history.

## Installation

In an Ash application with Igniter, run:

<!-- not-run: The installer changes the dependencies, formatter, and endpoint of the adopter's project. -->
```sh
mix igniter.install ash_hooks
```

For manual installation, add the dependency to `mix.exs` and add `:ash_hooks`
to `import_deps` in `.formatter.exs`.

<!-- not-run: This dependency entry belongs inside the host project's deps list. -->
```elixir
{:ash_hooks, "~> 4.0"}
```

### Requirements

| Dependency | Version | Used for |
| --- | --- | --- |
| Elixir | `~> 1.20` | Required |
| Erlang/OTP | 28 or 29 | Required |
| Ash | `>= 3.38.1 and < 4.0.0-0` | Required |
| Spark | `>= 2.7.6 and < 3.0.0-0` | Required |
| Oban | `~> 2.24` | Optional generated delivery worker |
| Plug | `>= 1.20.4 and < 2.0.0-0` | Optional HTTP ingress and raw-body reader |
| Req | `~> 0.7.5` | Optional pinned-egress adapter |

> **Required Ash configuration.** Set the string length counting mode in
> `config/config.exs` before compiling your resources.
>
> <!-- not-run: This setting belongs after import Config in the host configuration. -->
> ```elixir
> config :ash, default_string_length_count: :codepoints
> ```

## Receive a webhook

Given an inbound ledger, a declared provider, and the bytes and headers from
the request, ingest the delivery through the ledger.

<!-- not-run: This call needs the registered ledger, provider, and a real signed request. -->
```elixir
AshHooks.Ingress.ingest(MyApp.WebhookLedger, :orders, raw_body, %{
  headers: request_headers,
  scope: %{account_id: account_id}
})
```

Follow the [tutorial](documentation/tutorials/get-started.md#verify-and-handle-an-incoming-event)
to create the ledger and provider, then [mount the Plug](documentation/how-to/receive-http.md)
to receive HTTP requests.

## Send a webhook

Given an outbound declaration, a subscribed endpoint, and a running worker,
dispatch the event for signed delivery. Reuse the ID when retrying the same event.

<!-- not-run: This call needs the emitting resource, subscribed endpoint, and supervised worker from the tutorial. -->
```elixir
{:ok, event} =
  AshHooks.Event.new(
    id: "msg_order-" <> order.id,
    type: :order_paid,
    payload: Jason.encode!(%{order_id: order.id})
  )

AshHooks.dispatch(MyApp.Order, :order_paid, event,
  enqueue: {MyApp.WebhookDeliveryWorker, :enqueue}
)
```

Follow the [outbound tutorial](documentation/tutorials/get-started.md#create-an-outbound-delivery)
to configure the signing key and worker. The Livebook also shows direct delivery without Oban.

## Documentation

- **Tutorials** [Get started](documentation/tutorials/get-started.md) · [Livebook](documentation/livebooks/get-started.livemd) · [Tenant adoption](documentation/tutorials/tenancy-adoption-checklist.md)
- **How-to** [Integration and operations guides](documentation/how-to/index.md)
- **Topics** [Delivery lifecycle and guarantees](documentation/topics/delivery-lifecycle.md)
- **Reference** [DSL options](documentation/dsls/DSL-AshHooks.md) · [Modules and functions](https://hexdocs.pm/ash_hooks/api-reference.html) · [Agent usage rules](usage-rules.md) · [Upgrading](UPGRADING.md)

## Support

Use [GitHub Issues](https://github.com/baselabs/ash_hooks/issues) for questions
and bug reports. Include your AshHooks version and a reproducible example.

## Security

Use the [private reporting process](SECURITY.md) for vulnerabilities. See
[delivery retention](documentation/how-to/outbound-recovery.md#own-retention-and-tenant-boundaries)
for keeping payloads and delivery identities.

## Contributing

See [Contributing](CONTRIBUTING.md) and the [Code of Conduct](CODE_OF_CONDUCT.md).

## License

[MIT](https://opensource.org/license/mit).
