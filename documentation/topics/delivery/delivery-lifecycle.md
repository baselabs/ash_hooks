<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Delivery lifecycle and guarantees

This topic explains which state AshHooks persists and what your application
owns. It assumes you know which resource receives or emits a webhook. For
working resources, start with the [tutorial](../../tutorials/get-started.md).

## Inbound receipts and handler retries

The inbound ledger is a database table keyed by source, external event ID,
and any tenant or scope fields. The database's unique index prevents
concurrent deliveries from creating separate receipts for the same event.
Verification uses the exact signed bytes. The ledger retains the digest
and, by default, the decoded payload. Use
[receipt-only retention](../../how-to/handle-inbound-events.md#keep-only-a-receipt)
to handle from the verified request without storing the event data.

An explicit `event_id` extractor takes precedence. If that extractor fails
to return a valid ID, ingress uses the raw-body SHA-256 digest. With no
extractor, ingress calls the provider's `event_identity/2` or
`event_identity/1` if exported. An invalid provider identity fails ingestion.
With neither callback, the fallback is the raw-body SHA-256 digest, or
canonical JSON for a verified JWS payload.

A handler claims a receipt using a time-limited ownership token. Terminal
receipts (processed, permanently failed, or superseded) never run a handler
again. An interrupted owner can lose its claim before recording an effect.
Make business effects idempotent using the logical event identity.

Timestamp windows limit the age of a valid signature that carries a signed
time. Ordinary pruning deletes the receipt and releases its identity.
[Durable replay protection](../../how-to/protect-against-replay.md) can retain a
verified identity after the stored payload is cleared.

## Outbound obligations and retries

Dispatch persists one delivery per event ID and enabled endpoint. With inline
storage, the row holds the exact bytes to sign. With [payload
custody](../../how-to/payload-custody.md), it holds the custody reference and
verification metadata. A queue job wakes the delivery runner. The
row owns the attempt budget, backoff, retry time, and send lease. Delivery
can repeat after a network interruption, so the receiver deduplicates on
`webhook-id`.

The default policy succeeds on 2xx, retries 408, 429, 5xx and transport
failures, refuses redirects, and permanently fails other client errors.
`retryable_statuses` replaces the ordinary retry set. Success, redirect
refusal, and HTTP 410 keep their own rules. Retry-After is bounded. Other
retries use exponential backoff with random delay. A temporary DNS resolution
failure can retry.

A destination that resolves to a denied address fails permanently.

A 410 persists a pending disable before disabling the matching endpoint
configuration. The endpoint snapshot prevents a late 410 from disabling a
replacement configuration. Reconciliation completes interrupted disables,
repairs enqueue gaps, and recovers due retries and expired leases. Keep
application clocks synchronized and schedule reconciliation for every
declaration and tenant.

An outbox adds atomic publication: it records an event in the producer
transaction and fans out after commit. An optional event log supports
retention and replay independently of the delivery rows.

## Resource shape and access

Use the generated fields and identities as a starting point. A
`payload_attribute` option can rename the ledger payload. `prune_action :none`
suppresses the injected destroy action. The endpoint status can map to a host
enable switch. Host-declared compatible attributes keep their declared
constraints and defaults.

Ledger transitions and history sorting use the complete primary key,
including custom or composite keys. Endpoint and subscription references
require a single UUID-compatible key, including UUIDv7. For volume and
access control, define narrow host actions and read policies. Operational
history and endpoint-health reads honor Ash authorization. Internal delivery
and recovery actions are for trusted application code.

Use compatible attribute tenancy across every resource touched by an
operation. This includes optional history, outbox, and registry resources.
Pass the tenant explicitly. Workers serialize the tenant and full delivery
key so a restart can recover the same scope.

## Next steps

- [Recover deliveries and manage retention](../../how-to/outbound-recovery.md).
- [Read delivery history under Ash policies](../../how-to/observe-deliveries.md).
- [Review security guarantees](../support/security-guarantees.md).
