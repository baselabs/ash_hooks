<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Publish webhooks in a transaction

Record the event in the producer's transaction and fan out after commit.
Start with an [outbound declaration](../tutorials/get-started.md#create-an-outbound-delivery)
and a transactional AshPostgres or AshSqlite repository. For SQLite, enable
`write_transactions?/0` on the write repository.

## Declare and migrate the outbox

Add an Ash resource with the `AshHooks.OutboundOutbox` extension and a
primary read. Use the same attribute tenancy and write repository as the
producer. This outbox admits the order event from the tutorial and names
the worker that queues its deliveries.

<!-- not-run: The outbox DSL fragment needs the host outbox resource and its configured worker. -->
```elixir
outbox do
  declarations [{MyApp.Order, :order_paid}]
  delivery_routes default: {MyApp.WebhookDeliveryWorker, :enqueue}
  trigger {MyApp.WebhookDeliveryWorker, :enqueue_fanout}
  deduplication_horizon_seconds 604_800
end
```

Add `outbox: MyApp.WebhookPublication` to that worker. For polling, declare
a route with a nil enqueue callback and omit the trigger. Drive delivery
rows separately as described in the [outbound tutorial](../tutorials/get-started.md#create-an-outbound-delivery).

Generate and apply the data-layer migration. Inspect the `unique_publication`
index for the event ID and, on a tenanted resource, its tenant attribute.
Keep PostgreSQL outbox metadata as native `json`. A restricted database role
needs INSERT, UPDATE, and visibility of the returned row for the upsert.
Use the [migration details](../../UPGRADING.md#add-and-migrate-the-outbox)
for indexes, repository checks, policies, and grants.

## Publish from an Ash action

Use `AshHooks.Changes.Publish` in the producer action. Its builder receives
the result record and changeset context and returns `{:ok, event}` or an
error. Construct the event with `AshHooks.Event.new/1`, using a stable ID and
exact payload bytes.

<!-- not-run: This change fragment needs the migrated outbox and a host result-to-event builder. -->
```elixir
change {AshHooks.Changes.Publish,
        outbox: MyApp.WebhookPublication,
        declaration: {MyApp.Order, :order_paid},
        build: {MyApp.Events, :order_paid},
        route: :default}
```

A known refusal appears as `AshHooks.Errors.Invalid.Publication` inside the
Ash invalid error. The action rolls back. Direct calls to `AshHooks.publish/4`
return `{:ok, :accepted}`, `{:ok, :duplicate}`, or `{:error, reason}`. In an
enclosing transaction on another resource, supply `:caller_resource` and
the `:dynamic_repo` when selecting a dynamic instance. The outbox and
producer must share the connection, repository, and instance.

## Schedule fanout and retention

Schedule `AshHooks.fanout_pending/3` for each tenant even if a trigger
is configured. The trigger reduces latency. The sweep recovers due work
when notifications or jobs fail. Keep `AshHooks.reconcile_pending/3` for
the separate delivery obligations.

Prune completed outbox rows with `AshHooks.OutboundOutbox.prune/2` after
the configured deduplication horizon. Failed publications stay available
for inspection and rearm. Retention and access to the event log are
separate from outbox ownership.

## Next steps

See [outbound recovery](outbound-recovery.md) to replay retained events and
[delivery history](observe-deliveries.md) to diagnose delivery failures.
