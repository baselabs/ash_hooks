<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0034: Event representations and declaration migration

Status: accepted

Allow a durable fact to produce separate webhook identities during a
declaration migration. Preserve the original wire identity and control how
wildcard subscriptions select each new declaration.

## Context

Receivers deduplicate by `webhook-id`. During a payload migration, one fact can
produce two declarations that a receiver must be able to process independently.
Existing subscriptions that select `*` need an explicit boundary around newly
introduced types. Subscribers also need to select payload versions independently.

## Decision

A producer supplies a fact ID in `Event.id`. A declaration with `wire_id :fact`
uses that value as the delivery ID. Keep this mode on the original declaration
to preserve IDs already accepted by previous releases. A new declaration uses
`wire_id :derived` and must declare its wildcard policy explicitly. Set
`wildcard :exclude` when its receivers must subscribe by name. Reserve the name
`*` for subscription selection.

Derived IDs use the compact Jason JSON encoding of the following array.

    ["ash_hooks.event_id", 1, scope, fact_id, event_type]

The scope is `["global"]` or `["tenant", tenant_value]`. The tenant value is
canonical UTF-8 text. UUIDs are lowercase and hyphenated, integers are decimal
text, and strings keep their exact value. Case-insensitive strings are
lowercased. Unsupported values return `:invalid_tenant`. Hash the JSON bytes
with SHA-256.

Encode the digest in lowercase Base32 without padding and prepend `msg_`.
The resulting 56-byte value is used as `event_uuid` in storage and
`webhook-id` on the wire. The nullable `fact_id` column correlates
representations across outbox, event log and delivery rows. Existing keys and
queued job arguments continue to use `event_uuid`.

| Compact JSON input | Derived wire ID |
| --- | --- |
| `["ash_hooks.event_id",1,["global"],"fact_42","order.paid_v2"]` | `msg_vb6ogylkivmd2d5otbmdjsdy42bbk22zpnvfxo5crfnqpwmsnufq` |
| `["ash_hooks.event_id",1,["tenant","7"],"fact_42","order.paid_v2"]` | `msg_5ay3zatthobhbf3jtcykoi3eb3inxv5ekjv5k333mcc2lld42brq` |
| `["ash_hooks.event_id",1,["tenant","ffffffff-ffff-4fff-bfff-ffffffffffff"],"fact_42","order.paid_v2"]` | `msg_64prgk6vhfrwdt7bdjsr5ronoayf4ob7h6xrgynen7ypwdfga5aa` |

A batch checks IDs for collisions before any upsert and admits the entries in
one transaction. Each publication stores its original bytes and base version.
Retries compare a version only when the caller supplies one. Outbox catalogs
refuse ambiguous event names in the same subscription resource.

Subscriber state is read only during fanout. A delivery row is the admission
record for an endpoint. Its bytes, selected version and signing mode drive
all enqueue callbacks and subsequent attempts. Earlier rows with an unknown
version still supply their saved bytes. Event-log replay checks the recorded
declaration source. Replay of a missing delivery admits a new row under the
current pins and retains the original wire ID.

A subscription stores its per-type pins as typed maps. Each pin has a
distinct event type and a positive version.

The highest eligible pin rank for each endpoint is a per-type subscription
pin, a subscription-wide pin, the endpoint pin, then the base version of the
bytes already accepted. At the highest rank, disagreement on version or
effective signing mode refuses that endpoint. Equal candidates use the lowest
subscription ID. An unpinned recipient of a publication accepted at v1 gets
those bytes even when the deployed declaration defaults to v2.

A catalog test send admits a pending, source-bound delivery. Verified
same-repository Oban insertion can join the caller's tenant transaction.
Otherwise a committed hint may enqueue it. Per-tenant reconciliation recovers
the row after a missed hint. Test admission never adds an event-log row.

## Consequences

The original declaration can be published again beside its successor without
changing the ID its receivers already use. Including the event type in every
ledger and job key was rejected because earlier jobs cannot resolve that key
unambiguously. Copying current subscriber state into the outbox was rejected
because it would bind admission to subscriber state that may use another
repository and would put subscription reads back into the producer transaction.

Upgrade the event, delivery and outbox tables before deploying these resource
declarations. The [upgrade guide](../../documentation/topics/support/upgrading.md#outbound-representation-storage)
covers the provenance backfill.

## Amendment for typed outbound payloads

AshHooks encodes the base bytes from declared typed data. Implicit-version
retries use the accepted base version. A transform selects an ordered pair
of source and target versions. See
[ADR 0035](0035-typed-outbound-payloads-and-the-owned-envelope.md).
