<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Protect inbound routes against replay

Set a freshness window for senders that sign their timestamps, or retain an
authenticated body identity for a body-only MAC. Start with an
[inbound ledger](../tutorials/get-started.md) and the sender's signing contract.

## Timestamps and replay

When `timestamp` is set, a request verifies only if the signature is valid and
the timestamp is within `tolerance_seconds` of the clock, in either direction.
The signature is always checked first: a fresh timestamp never makes an invalid
signature acceptable, and a request with an invalid signature reports
`:invalid_signature` even when its timestamp is also stale.

A `replay_window_seconds` on the inbound declaration overrides the tolerance.
It needs a timestamp that ingress can name, so it works with `{:header, name}`
and `{:signature_field, key}` timestamps and is rejected at compile time for a
scheme without one. A timestamp read by a host function still uses
`tolerance_seconds`.

Deduplication on the ledger is the replay defense for schemes that sign no
timestamp. Ordinary prune releases a deleted receipt's identity.

## Retain replay identities

With a body-only MAC, a valid signature can remain valid after payload
retention. Enable `retain_replay_identities :on` on a SQLite or PostgreSQL
inbound ledger after applying the
[migration and cutover instructions](../topics/support/upgrading.md#durable-replay-identities).
On each enrolled route, set `replay_protection :durable_identity` and
`source_binding :authenticated`.

A durable route requires a provider without a pre-verification `handshake/1`
callback. The DSL checks the pinned provider, or every selectable source alias
when the route leaves the provider unpinned.

Provision independent signing material for each enrollment and topic,
including overlap keys. Use one canonical ledger declaration, tenant and cast
scope for every URL or entry point serving that enrollment. A ledger with
scope slots uses `source_record` for scoped keys. A tenant-scoped declaration
without scope slots can use tenant-aware key functions.

For source records with a mixed provider allowlist, set `provider` to the
body-only MAC provider used by this route. A host that cannot guarantee key
exclusivity needs independently authenticated binding before it can serve this
mode. An unsigned header or path can select a candidate route for
verification. The enrolled key authenticates its destination and topic. Derive
the event type from the signed payload or the authenticated enrollment.

Use a generated body-only HMAC scheme or implement `verification_coverage/0`
on a hand-written body-only MAC verifier and qualify it with conformance
vectors. The protected route uses an exact-body identity across key rotation.
Byte-identical deliveries in the same enrollment share a receipt. If the
sender must distinguish such events, use a protocol that authenticates a
distinct delivery identity.

An unseen valid body has no authenticated send age.

Allow the trusted system actor to read receipts and run `:ingest_protected`
and `:record_protected_malformed` within its tenant and scope. Allow the
maintenance actor to run `:compact_replay_receipt` in its tenant, and to read
through the private `:ash_hooks_fence_read` action that compaction selects its
rows with. Ingress accepts an actor in trusted request context, including
context from the Plug resolver. Keep the generated write actions private.

Use Ash policies and database grants, row policies or triggers to restrict the
ingestion and maintenance roles. Those roles must be unable to delete
protected rows or rewrite their marker, enrollment or external event ID. Give
release authority only to the audited maintenance role.

Schedule `AshHooks.Ingress.compact_replay_receipts/2` with an `:older_than`
cutoff based on first receipt time. Pass `:tenant` and `:actor` where
required. Each call clears payload and handler metadata from a bounded batch
of terminal protected receipts. Ordinary `Ingress.prune/2` still removes
eligible legacy receipts. Plan separate budgets for payloads and retained
identities.

A storage refusal requests a sender retry without running a handler for the
unreserved identity.

To retire an authority, stop and drain admission on all nodes and close all
equivalent verifying paths, including overlap keys. Declare `replay_protection
:retired` and reserve the enrollment namespace against reuse. After verifying
the irreversible closure and draining recoverable work, an authorized
maintenance role can remove that enrollment's protected rows under an audit
record.

Record the tenant, declaration, scope, closure evidence and rows affected.
Compaction and normal prune do not release them.

## Enforce a signed send time

Use signed-timestamp replay protection when the sender authenticates its send
time and the receiver needs a receipt retention floor. For a top-level JSON
timestamp stored as Unix milliseconds, configure the field and protocol limits
in the provider. For example, a sender might allow 120 seconds of age, 20
seconds of future skew, and a three-second allowance for receiver clock differences.

<!-- not-run: This provider and inbound declaration depend on the sender's contract and host ledger. -->
```elixir
defmodule MyApp.Webhooks.SignedOrders do
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-orders-signature"},
      signed_timestamp: {{:body_field, "sent_at"}, 120, 20, 3}
    ]
end

# Inside the inbound ledger's webhooks block:
inbound :orders do
  provider MyApp.Webhooks.SignedOrders
  secret {:app_env, [:my_app, :webhook_secret]}
  replay_protection {:signed_timestamp, 120, 20, 143}
end
```

For a signed header or structured signature field, use
`signed_timestamp: {:timestamp, 120, 20, 3}` with a matching `timestamp:`
option and `signed_input: [:timestamp, ".", :body]`. The separator must begin
with a non-digit byte. Use `timestamp_unit: :milliseconds` when the header
carries milliseconds. The JSON body recipe reads its covered field through
the ledger's configured decoder after verification.

For other canonicalization rules, implement `signed_timestamp_coverage/0`
and return `{:ok, %AshHooks.Provider.SignedTimestamp{unix_ms: time}}` from
`verify_signature/3` when `ctx[:signed_timestamp?]` is true. Authenticate
the exact input before projecting the time. Test that changing the time
invalidates the signature. Set the coverage origin to `:body` or
`:protected_header` according to the actual protocol.

Ingress accepts timestamps at both ends of the declared age and future skew
window. `Ingress.prune/2` deletes terminal receipts only after the retention
interval measured from their first insertion, and only before the caller's
cutoff. Keep longer retention when the sender can freshly sign a retry of the
same event. A signed-timestamp route uses verified ingress for every delivery.
Configure a separate legacy route for a sender's unsigned handshake.

## Next steps

See the [delivery lifecycle](../topics/delivery/delivery-lifecycle.md) for the
relationship between replay protection, deduplication, and handler retries.
