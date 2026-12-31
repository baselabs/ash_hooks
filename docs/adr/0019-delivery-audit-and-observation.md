<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0019: Delivery audit and observation

Status: Accepted November 15, 2026; amended November 17 and December 31, 2026.

Keep the delivery row authoritative and record separate attempt and event
history. Expose that history through tenant-aware, policy-controlled reads.

## Context

Delivery state, attempts, event history, and stored rejections answer different questions.
Optional observation must preserve send results and fanout without overstating stored evidence.

## Decision

The outbound delivery row remains the authoritative delivery contract.
[AshHooks.OutboundAttempt](../../lib/ash_hooks/outbound_attempt.ex) records
one idempotent audit row per complete delivery key and lifetime attempt number,
after the fenced result transition succeeds. It records outcome, classified
reason, HTTP status, request latency, signing-key reference, and test marker.

No signing material is stored. Attempted requests include transport and
certificate failures and 410 disable recovery; paths that make no request have
no request latency or signing reference. Older stored disable obligations may
lack those fields.

[AshHooks.OutboundEvent](../../lib/ash_hooks/outbound_event.ex) records each
dispatched event idempotently, independently of whether any endpoint receives
it. The row holds event identity, type, declared version, time, and exact emitted
payload bytes.

Event-log write failures do not stop fanout. An attempt-history row commits
in the same transaction as the delivery result it records, and its write
failure rolls that result back for recovery to send again. Failures emit
`[:ash_hooks, :event, :record_failed]` or
`[:ash_hooks, :attempt, :record_failed]` with classified reasons. Neither
optional write can replace the delivery ledger's ownership or result fence.

Response capture is off by default. Per-endpoint capture requires explicit
columns and a row opt-in, byte bounds, package redaction, and a closed response
header allowlist. Direct diagnostic capture also passes the redaction floor;
a failing host redactor leaves a sanitized summary. The package does not
persist inbound request headers.

Delivery, attempt, inbound receipt, and event list APIs use tenant preflight
and newest-first Ash keyset pagination with the complete primary key as the
tiebreak, including composite primary keys. History list actions enable
keyset pagination and cap the page size at their `max_page_size` (default 250).

An undecodable binary cursor returns `:invalid_cursor`, and a full last page
still carries a cursor. Delivery, inbound receipt, and event lists require
`inserted_at`. Attempt lists order by `attempted_at`.

Event logs have
independent retention. Pruning deliveries with joined attempt history rolls back the batch
if history deletion fails.

With `ingress_tracking :on`,
[Ingress.counts/2](../../lib/ash_hooks/ingress.ex) counts stored rejection rows
and persisted duplicate counters. Rejections contain a placeholder and a
raw-body digest identity, not the rejected body. A failed rejection write
does not change the refusal.

Paused sources, custody unavailability, and unknown
callback failures create no rejection rows and do not increase the verification
failure count. Counts therefore describe stored observations, not all requests.

`Delivery.test_send/2` creates a fresh signed synthetic event directly for one
live endpoint, bypassing subscription lookup entirely. It uses the selected
type and signing mode, defaults to standard signing and one attempt, and drives
the normal runtime and optional history. Delivery test tracking is opt-in;
history carries the test marker. ADR-0020 owns resend, replay, and health policy.

Optional attempt and event-history failures must not change the authoritative delivery
outcome or block fanout. Telemetry alone does not retain queryable per-attempt history
or replayable event bytes. Counts describe stored rows, not every refusal callback.
Diagnostic sends target the selected endpoint directly rather than depend on
subscriptions.

## Consequences

Hosts opt into and migrate audit resources, govern payload and captured-response
access, and schedule retention. Missing audit rows are observable but possible;
health and replay can use only the history actually retained. Receiver-facing
delivery remains at-least-once, and test sends reach real configured transports.

## Amendment: November 17, 2026

Optional signing provenance records all native and host key references used by an attempt, including HTTP failures and durable 410 recovery. The singular reference names the selected signing mode. Signer failures are pre-send failures with no request latency or key reference; signing telemetry reports duration and a fixed outcome. See [ADR 0028](0028-host-extension-seams.md).

## Amendment: December 31, 2026

[Delivery.fetch_payload/3](../../lib/ash_hooks/delivery.ex) reads the stored body through the host's read policies. The history does not keep the sent `webhook-timestamp` or `webhook-signature`: with the body they form a complete replayable request.

[ResponseCapture.expire/2](../../lib/ash_hooks/response_capture.ex) enforces each endpoint's retention period for captured response text. The host schedules it, as it schedules the retention helpers. A finalized 410 keeps its captured text on the attempt row only.
