<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Version and filter outbound events

Use this guide to declare outbound payload versions, pin deliveries, and
filter subscriptions in an AshHooks integration. It extends the application
from [Get started](../tutorials/get-started.md) and [event recovery](outbound-recovery.md).
Use a new declaration when a migration needs two wire identities.

## Declare versions and filterable metadata

Add this section to `MyApp.WebhookEndpoint`:

<!-- tested: contracts-endpoint-options -->
```elixir
endpoint do
  version_pinning :on
end
```

Add `filter_attributes` to the existing `MyApp.WebhookSubscription` section:

<!-- tested: contracts-subscription-options -->
```elixir
subscription do
  endpoint_resource MyApp.WebhookEndpoint
  filter_attributes [:region]
end
```

Declare each version and its transforms. Each callback takes the source
struct and a context with `:fact_id`, `:type`, `:occurred_at` and `:tenant`.
Declare a transform for every ordered pair of different versions.

<!-- tested: contracts-payload-builder -->
```elixir
defmodule MyApp.OrderPaidV1 do
  use Ash.TypedStruct

  typed_struct do
    field :order_id, :string,
      allow_nil?: false,
      constraints: [max_length: 255, length_count: :codepoints, trim?: false, allow_empty?: true]
  end
end

defmodule MyApp.OrderPaidV2 do
  use Ash.TypedStruct

  typed_struct do
    field :order_id, :string,
      allow_nil?: false,
      constraints: [max_length: 255, length_count: :codepoints, trim?: false, allow_empty?: true]

    field :schema_version, :integer, allow_nil?: false, constraints: [min: 2, max: 2]
  end
end

defmodule MyApp.PayloadVersions do
  def v1_to_v2(data, _context) do
    {:ok, MyApp.OrderPaidV2.new!(order_id: data.order_id, schema_version: 2)}
  end

  def v2_to_v1(data, _context) do
    {:ok, MyApp.OrderPaidV1.new!(order_id: data.order_id)}
  end
end
```

Replace `MyApp.Order`'s `webhooks` section with:

<!-- tested: contracts-outbound-options -->
```elixir
webhooks do
  outbound :order_paid do
    subscriptions MyApp.WebhookSubscription
    deliveries MyApp.OutboundDelivery
    events MyApp.OutboundEvent
    description "An order reached the paid state."
    version 2
    payload_version 1, data: MyApp.OrderPaidV1, example: %{order_id: "order-1"}
    payload_version 2, data: MyApp.OrderPaidV2, example: %{order_id: "order-1", schema_version: 2}
    transform from: 1, to: 2, via: {MyApp.PayloadVersions, :v1_to_v2}
    transform from: 2, to: 1, via: {MyApp.PayloadVersions, :v2_to_v1}
  end
end
```

Migrate both optional columns before deploying those declarations:

<!-- tested: contracts-migration -->
```elixir
alter table(:webhook_endpoints) do
  add :pinned_payload_version, :integer
end

alter table(:webhook_subscriptions) do
  add :event_filters, :map
end
```

## Build a picker and dispatch matching payloads

Use `AshHooks.Catalog.entries/1` or `entry/2` for the declaration and its
typed examples. The producer supplies the occurrence time from its durable
fact. AshHooks validates the typed data, then encodes the closed
`{type, timestamp, data, version}` body.

Run this in a fresh tutorial database. Set `PUBLIC_WEBHOOK_TEST_URL` to a receiver
you control and store a generated signing secret in `OUTBOUND_WEBHOOK_SECRET`
for the resolver from get started. The URL must be safe for the chosen transport.

<!-- tested: contracts-dispatch -->
```elixir
{:ok, [catalog_entry]} = AshHooks.Catalog.entries(MyApp.Order)
{:ok, ^catalog_entry} = AshHooks.Catalog.entry(MyApp.Order, :order_paid)

{:ok, endpoint} =
  Ash.create(
    MyApp.WebhookEndpoint,
    %{
      url: System.fetch_env!("PUBLIC_WEBHOOK_TEST_URL"),
      secret_ref: "outbound-main",
      pinned_payload_version: 1
    },
    authorize?: false
  )

{:ok, _subscription} =
  Ash.create(
    MyApp.WebhookSubscription,
    %{
      endpoint_id: endpoint.id,
      event_types: ["order_paid"],
      event_filters: %{"region" => ["us", "ca"]}
    },
    authorize?: false
  )

{:ok, event} =
  AshHooks.Event.new(
    id: "msg_contract-order-1",
    type: :order_paid,
    data: MyApp.OrderPaidV2.new!(order_id: "order-1", schema_version: 2),
    occurred_at: ~U[2026-11-14 12:00:00.000000Z],
    metadata: %{"region" => "us"}
  )

{:ok, [%{status: :deferred}]} = AshHooks.dispatch(MyApp.Order, :order_paid, event)

{:ok, %{records: [delivery]}} =
  AshHooks.Delivery.list(MyApp.OutboundDelivery, endpoint_id: endpoint.id)

%{"data" => %{"order_id" => "order-1"}, "version" => 1} = Jason.decode!(delivery.payload)

{:ok, excluded} =
  AshHooks.Event.new(
    id: "msg_contract-order-2",
    type: :order_paid,
    data: event.data,
    occurred_at: event.occurred_at,
    metadata: %{"region" => "eu"}
  )

{:ok, []} = AshHooks.dispatch(MyApp.Order, :order_paid, excluded)
```

All filter keys must name a declared attribute and match. A nonempty list
matches any member. The write check refuses undeclared keys and empty or
improper lists. Metadata keys are strings. Metadata is unsigned context, not
part of the wire payload. The event log retains the original payload bytes
even when a filter excludes every endpoint. Delivery rows retain the selected
variant.

No pin, or a pin to version 2, uses the original bytes. An unsupported pin fails
that endpoint with `:unknown_pinned_version` before a delivery is written. A
transform failure or result outside its target contract fails with `:invalid_variant`.
Repair the pin or transform and dispatch the same event ID again; existing rows
keep their original bytes. Do not delete delivery history to negotiate a version.

## Pin a subscription

Set `version_pinning :on` in the subscription DSL. Generate the migration for
its nullable `pinned_payload_version` and `payload_pins` array of typed maps.
Accept the attributes in the host's subscription write actions. Each list
contains up to 64 maps with a distinct `event_type` and positive `version`.

<!-- not-run: These attributes belong in the host subscription action input. -->
```elixir
%{
  pinned_payload_version: 2,
  payload_pins: [%{event_type: "order_paid", version: 1}]
}
```

Across matching subscriptions for an endpoint, a per-type pin outranks a
subscription-wide pin, then the endpoint pin, then the accepted base version.
An unpinned subscription gets the original bytes of the accepted version
even after a new declaration default deploys.

If the winning candidates disagree on version or signing mode, only that
endpoint fails. Otherwise the lowest subscription ID wins the tie. Recovery uses the selected version and
bytes after the delivery row exists.

## Create outbound rows yourself

Use `AshHooks.dispatch/4` or the outbox when they fit. Host code that creates
delivery or event-log rows itself must store the body AshHooks would have
written. A create refuses any other body with `:invalid_payload_data`.

Call `AshHooks.encode_event/4` with the same event you would dispatch. It
writes nothing. Pass `:version` to apply the declared transform, and `:tenant`
when the resources are multitenant.

<!-- tested: contracts-encode -->
```elixir
{:ok, message} = AshHooks.encode_event(MyApp.Order, :order_paid, event, version: 1)

{:ok, direct_delivery} =
  Ash.create(
    MyApp.OutboundDelivery,
    %{
      endpoint_id: endpoint.id,
      event_uuid: message.id,
      fact_id: message.fact_id,
      event_type: message.type,
      payload_version: message.version,
      payload: message.payload,
      signing_mode: :standard,
      dispatch_source:
        AshHooks.OutboundBinding.source(MyApp.Order, :order_paid, MyApp.WebhookEndpoint)
    },
    action: :dispatch,
    authorize?: false
  )
```

`AshHooks.reconcile_pending/3` enqueues the new `:pending` row. An event-log
`:record` create takes the same fields, except that its version field is
`version` and it has no endpoint or signing mode. Log the event's own version
there, without a `:version` option.

A SQL writer receives `message.payload` as a parameter and stores it
unchanged. Do not build the body in SQL. Field order, null members and the
timestamp precision are part of the stored contract. A SQL insert skips the
create check, so a wrong body is sent as stored, and event-log replay refuses it.

## Queue a catalog test

Enable `test_tracking :on` on the delivery resource and migrate its `test`
column if it is absent. Call `AshHooks.Delivery.enqueue_test/3` with an endpoint,
declaration and a named or keyed recovery route. The payload comes from the
declaration example or a typed `:data` override. The endpoint pin applies by
default. With `:subscription`, pass the caller's `:actor` or `:scope`. The
subscription must be readable in the same tenant and belong to the endpoint.

<!-- not-run: This call needs the host delivery worker, endpoint and declaration. -->
```elixir
{:ok, row} =
  AshHooks.Delivery.enqueue_test(endpoint, {MyApp.Order, :order_paid},
    enqueue: {MyApp.WebhookDeliveryWorker, :enqueue}
  )
```

The call returns a pending row. A failing transform returns `:invalid_variant`. Where the queue shares the delivery
transaction, the job commits with the row. Schedule
`AshHooks.reconcile_pending/3` for each declaration and tenant to recover rows
that commit without a job. The separate `test_send/2` call sends synchronously.

## Export the contract

Pass an OTP app or a list of Ash domains to `AshHooks.OpenApi.webhooks/1`.
In the host's AshOaskit spec module, merge the catalog into the generated
document.

<!-- not-run: This callback belongs in the host AshOaskit spec module. -->
```elixir
def modify_spec(spec), do: AshHooks.OpenApi.merge!(spec, [MyApp.Domain])
```

Every component describes the full body and has the name `<type>.v<n>`.
`AshHooks.OpenApi.json_schema/3` returns the RFC 8785 bytes of that same
component. Names with different content cause a conflict.

## Choose a data type

| Type | Declaration and wire value |
| --- | --- |
| String | Set `max_length`, `length_count: :codepoints`, `trim?: false` and `allow_empty?: true`. Set `min_length` for a nonempty string. |
| Integer | Set `min` and `max` within the JSON safe integer range. JSON integer. |
| Decimal | Set `precision` and `scale`. The optional minimum is zero. A normal-notation string carries exactly `scale` fraction digits. |
| Boolean and atom | JSON boolean or a string from the atom's declared `one_of` set. |
| Date, UTC date-time, UUID | ISO date, UTC date-time with `Z` and the declared precision, or lowercase hyphenated UUID. |
| Typed struct | Closed object with every field present. Nullable fields use explicit null. |
| Array | Set `max_length` and disallow nil items. Its item type follows these same rules. |
| Union | Each variant is a typed struct with a declared tag and tag value. The tagged variant object appears directly. |

Keep contract depth at or below 32, including the envelope. The encoded
body is limited to 1 MiB. To send tests, use a dedicated endpoint. Test
messages have the same body and headers as production messages.

## Next steps

See [event recovery](outbound-recovery.md) for replaying events with the stored filter and version inputs.
