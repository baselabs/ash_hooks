<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Inspect delivery history and endpoint health

Inspect delivery history and inbound counts under your Ash read policies.
For outbound monitoring, start with the attempt resource and migration in the
[outbound tutorial](../tutorials/get-started.md#create-an-outbound-delivery).

## Migrate and configure sustained-failure disablement

Merge this into the endpoint section beside `version_pinning :on`:

<!-- tested: operations-health-options -->
```elixir
endpoint do
  auto_disable do
    failure_window_seconds 3_600
    failure_share 0.95
    min_attempts 10
    warning_interval_seconds 120
  end
end
```

Add the marker column before deploying that declaration:

<!-- tested: operations-migration -->
```elixir
alter table(:webhook_endpoints) do
  add :disable_warned_at, :utc_datetime_usec
end
```

Query health and schedule sweeps through trusted application code:

<!-- tested: operations-health -->
```elixir
{:ok, health} =
  AshHooks.EndpointHealth.stats(MyApp.OutboundAttempt,
    endpoint_id: endpoint.id,
    window_seconds: 3_600
  )

sweep_result = AshHooks.EndpointHealth.sweep(MyApp.WebhookEndpoint, MyApp.OutboundAttempt)

case sweep_result do
  {:ok, %{unread: 0} = counts} -> {:complete, counts}
  {:ok, counts} -> {:retry_storage, counts}
  {:error, reason} -> {:retry_storage, reason}
end
```

Schedule a sweep per tenant, passing `tenant:` to both health calls, the
worker, and direct runner. A qualifying endpoint first gets a persisted
warning marker and `[:ash_hooks, :endpoint, :disable_warning]` telemetry.
Sustained failures can disable it only after the full 120 seconds, including
overlapping sweeps. The application owns scheduling and operator notification.

Observe disable telemetry with reason `:sustained_failure`; an endpoint below
the warning band clears its marker. A failed history read emits `[:ash_hooks,
:endpoint_health, :read_failed]` and increments `unread`, preserving that
endpoint's status and warning marker. An endpoint-list read failure returns an
error. Sweep counts describe committed writes and unread histories; a positive
`unread` count means an incomplete sweep. Repair storage and retry.

Persisted warning times preserve the interval.

After investigating and repairing a disabled receiver, authorize an operator
and use the application's endpoint update action to set `status: :enabled`.
The package never reenables it automatically. Pending sends check current
endpoint state; rearm terminal deliveries with `Delivery.resend/2` or the
retained-event replay in the recovery guide. Protect disable, reenable,
replay, and history reads with application policies.

Prune attempt history only after the window needed for health and incident
investigation.

## Compare endpoints and draw a trend

`AshHooks.EndpointHealth.stats_by_endpoint/2` returns the same statistics for
up to 100 endpoints. `AshHooks.EndpointHealth.series/2` returns attempt,
success, and failure counts per time bucket, oldest first, including empty
buckets. Pass `test: false` to leave out test sends.

<!-- not-run: These calls need stored attempts, a page of endpoints, and an authorized reader scope. -->
```elixir
{:ok, by_endpoint} =
  AshHooks.EndpointHealth.stats_by_endpoint(MyApp.OutboundAttempt,
    endpoint_ids: Enum.map(endpoints, & &1.id),
    test: false,
    scope: reader_scope
  )

{:ok, hourly} =
  AshHooks.EndpointHealth.series(MyApp.OutboundAttempt,
    endpoint_id: endpoint.id,
    window_seconds: 86_400,
    bucket_seconds: 3_600,
    test: false,
    scope: reader_scope
  )
```

The database does the counting, with a few short queries per endpoint and one
or two per bucket. Index the attempt table for them. On a multitenant table,
put the tenant column first in each index. The second index serves a series
over every endpoint.

<!-- not-run: This changes an adopter's database schema. -->
```elixir
create index(:outbound_attempts, [:endpoint_id, :attempted_at])
create index(:outbound_attempts, [:attempted_at])
```

## Scope history and health to a reader

Enable `Ash.Policy.Authorizer` and declare a read policy on each resource whose
rows readers can access. If the resource has a host-managed `owner_id`, this
policy admits rows owned by the current reader.

<!-- not-run: This fragment requires a host history resource with an owner_id attribute. -->
```elixir
policies do
  policy action_type(:read) do
    authorize_if expr(owner_id == ^actor(:id))
  end
end
```

Pass `actor: current_user` to `AshHooks.Ingress.list/2`, `AshHooks.Ingress.counts/2`,
`AshHooks.OutboundEvent.list/2`, `AshHooks.Delivery.list/2`,
`AshHooks.Delivery.fetch_payload/3`, `AshHooks.OutboundAttempt.list/2`,
`AshHooks.EndpointHealth.stats/2`, `AshHooks.EndpointHealth.stats_by_endpoint/2`,
`AshHooks.EndpointHealth.series/2`,
`AshHooks.OutboundOutbox.list/2`, or `AshHooks.KeyRegistry.pending/2`. On
multitenant resources, also supply a tenant.

The primary read action is the default. To select another read action, pass
`action: :your_read_action`. Use actions that can run without required arguments.

For history lists, enable `pagination keyset?: true` on custom actions. Ash's
generated read actions already support keysets. For statistics, select an
action that allows an unpaginated read. Use action filters for additional row
selection. The lists sort newest first and break ties with the complete
primary key. They request 50 rows by default and Ash caps the size at the
action's `max_page_size` (default 250).

The Ash domain determines the authorization default. An explicit boolean
`:authorize?` overrides it when the domain permits an override. Use `:scope`
to pass Ash reader context, or set `:actor`, `:tenant`, `:context`, and
`:tracer` directly. A policy refusal returns the Ash forbidden error.
Statistics use the admitted attempts. A full page's `next_cursor` comes from
its last returned row, even when it is the last nonempty page.

Rows excluded by policies do not affect the cursor. Scheduled health sweeps
use all attempts in the tenant's window through the system read.

## Count inbound observations

Pass your reader's Ash scope to `AshHooks.Ingress.counts/2`. Select an inbound
declaration with `:source` and an inclusive window with `:from` and `:to`.
The data layer counts only ledger rows admitted by the read action and its policies.
See `AshHooks.Ingress.counts/2` for the returned counters and tracking options.

<!-- not-run: This call needs a configured inbound ledger, an authorized reader scope, and a time window. -->
```elixir
{:ok, counts} = AshHooks.Ingress.counts(MyApp.InboundDelivery, scope: reader_scope, from: since)
```

## Record and inspect attempts

Pass `attempts:` to the worker or direct runner. History records the actual
request duration and signing-key reference for HTTP 410 responses. If a history
write fails, telemetry reports the error and the delivery result rolls back, so
recovery sends the delivery again with the same `webhook-id`.

Find the deliveries of one event by the `webhook-id` that a receiver reports,
or by the latest response status:

<!-- not-run: These calls need stored deliveries and an authorized reader scope. -->
```elixir
AshHooks.Delivery.list(MyApp.OutboundDelivery, event_uuid: webhook_id, scope: reader_scope)
AshHooks.Delivery.list(MyApp.OutboundDelivery, response_status: 500..599, scope: reader_scope)
```

Pass a list function's opaque `:next_cursor` back as `:after` using the same
filters and read action. Keep separate cursors for separate queries. Start at
the first page after upgrading from 3.x. Invalid read-option types return a
`Spark.Options.ValidationError`; an invalid binary cursor returns
`{:error, :invalid_cursor}`.

Response snippets contain status and content-type summaries by default. Opt
in on the endpoint for bounded, redacted body capture in attempt history. For
a direct diagnostic run, `snippet_capture: true` allows capture on the delivery
row. Wait until a retryable delivery is due. Rearm a terminal delivery with
`AshHooks.Delivery.resend/2` before rerunning it.

## Read the body that was sent

`AshHooks.Delivery.fetch_payload/3` returns the exact stored bytes that every
attempt of a delivery sends. It works for a body on the delivery row and for a
body in [payload custody](payload-custody.md). Pass a delivery's primary key or
an attempt's `delivery_pk`.

<!-- not-run: This call needs a stored attempt and an authorized reader scope. -->
```elixir
{:ok, body} =
  AshHooks.Delivery.fetch_payload(MyApp.OutboundDelivery, attempt.delivery_pk,
    scope: reader_scope
  )
```

Your read policies apply. A missing delivery, a filtered row, and another
tenant's delivery all return `{:error, :not_found}`.

The `webhook-timestamp` and `webhook-signature` of an attempt are not stored,
on purpose. With the body, they form a complete signed request that anyone who
can read the history could replay while the receiver still accepts the
timestamp. The `webhook-id` is the delivery's `event_uuid`, and
`signing_key_ref` names the key that signed. An attempt's `attempted_at` is the
time its result was recorded, which differs from the signed timestamp.

## Expire captured response text

An endpoint's `response_capture_retention_seconds` sets how long its captured
response text may stay. The default is 30 days. Schedule
`AshHooks.ResponseCapture.expire/2` for each tenant to enforce it. Text stays
until the first call after its period ends.

<!-- not-run: This scheduled call needs the host's endpoint, delivery, and attempt resources. -->
```elixir
{:ok, %{attempts: _, deliveries: _}} =
  AshHooks.ResponseCapture.expire(MyApp.OutboundDelivery,
    endpoints: MyApp.WebhookEndpoint,
    attempts: MyApp.OutboundAttempt
  )
```

The call removes the captured body and headers from expired attempts and any
captured text from delivery rows. Status, reason, latency, and signing-key
references stay, so statistics do not change. On error, repair storage and
call it again.

## Observe telemetry

Attach exact names from `AshHooks.Telemetry` with `:telemetry.attach_many/4`.
The [tutorial](../tutorials/get-started.md#observing-telemetry) includes a
handler for delivery and ingress events. Events omit request bodies, payloads,
and secrets. Monitored delivery and finalization tasks inherit the caller tracer.

## Next steps

Follow [delivery recovery](outbound-recovery.md) to rearm terminal work and retain event identities.
