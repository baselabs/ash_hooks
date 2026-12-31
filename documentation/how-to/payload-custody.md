<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Keep outbound payloads in host custody

Use payload custody when outbound request bodies belong in your encrypted
store. Configure it on the delivery ledger and on any outbox or event log
used by the same outbound declaration.

## Configure and migrate the ledgers

Set the same `payload_custody` module and options in each participating
ledger's DSL section. The resource verifiers reject mixed storage modes or
different custody configurations.

<!-- not-run: These options go in the host's existing outbound ledger sections. -->
```elixir
outbox do
  payload_custody {MyApp.PayloadStore, scope: "account_id"}
  # Keep the outbox's declarations, routes and retention settings.
end

outbound_event do
  payload_custody {MyApp.PayloadStore, scope: "account_id"}
end

outbound_delivery do
  payload_custody {MyApp.PayloadStore, scope: "account_id"}
end
```

Generate and apply a migration for the affected resources. The option
declares `payload_ref` (1 to 255 UTF-8 bytes), `payload_sha256` (64 lowercase
hex digits), `payload_size` (encoded byte count), and `payload_scope` (up to
255 UTF-8 bytes). The runtime controls writes to these fields. Ledger list
functions return those fields. The schema uses them in place of the
configured payload column.

For existing ledgers, prepare a migration for retained rows before enabling
custody. Preserve each row's original encoded bytes, primary key, tenant,
and scope when moving its body, and finish the backfill before removing the
body column. See [the cutover steps](../topics/support/upgrading.md#upgrade-4-3).
New ledger primary keys must be available to Ash on the client
before insert. The default ledger UUIDs satisfy this requirement.

With `scope: "account_id"`, set `metadata: %{"account_id" => account_id}` on
the event. The value must be a nonempty, bounded UTF-8 string. A missing or
invalid value refuses publication. Omit the option to use a nil scope. For
scoped declarations, use the same `metadata:` option on `AshHooks.Delivery.test_send/2`
and `AshHooks.Delivery.enqueue_test/3`.

## Implement the store

Implement `AshHooks.PayloadCustody`. Every callback receives a context with
these fields.

| Field | Value |
| --- | --- |
| `tenant` | Canonical tenant text, or nil for a single-tenant ledger |
| `kind` | `:outbox`, `:event_log`, or `:delivery` |
| `id` | Complete primary key as an atom-key map. For delete, a list of keys in reference order |
| `scope` | The persisted routing scope or nil |

For a custom tenant type, set `custody_tenant_key: {Module, :canonicalize, []}`
in the custody options. The callback receives the typed tenant attribute
value and must return the same UTF-8 string for values the database treats
as equal.

- In `store(bytes, context)`, save the bytes exactly and return
  `{:ok, ref}` with a new opaque reference. Bind it to the full context.
  Issue a reference per row write, including per-endpoint version variants.
- In `fetch(ref, context)`, return `{:ok, bytes}`, `{:error, :not_found}`
  for an absent payload, or `{:error, :unavailable}` for an outage or
  fenced scope. AshHooks checks the saved digest and byte count. It opens no
  transaction for this call. If your store needs tenant state on its
  connection, such as a PostgreSQL row-security setting, open a transaction in
  `fetch/2` and set that state from `context.tenant`. Without it, the store
  finds no row and the delivery becomes `:dead_letter`.
- In `delete(refs, context)`, delete the identified payloads and return
  `:ok` or `{:error, :unavailable}`. Each call groups refs by tenant, kind,
  and scope. Use the ledger's current write transaction so a failed delete
  rolls back both the prune and any payload deletions in that batch. Treat a
  reference that is already absent as deleted, so retention can remove a row
  whose bytes were lost.

The publish action and batch publication call `store/2` inside the host
transaction. Use the same repository instance so rollback also rolls back
storage. A host whose store writes outside the transaction owns orphan
cleanup after rollback.

The prune functions and the generated `:prune` actions call `delete/2`. An
action of your own that destroys ledger rows must delete their payloads itself.

## When stored bytes are lost

Sending, resending, or recovering a delivery whose bytes are missing or do not
match the saved digest and size moves it to `:dead_letter` with
`payload_custody_missing` or `payload_custody_mismatch`. A resend reaches that
state again until the store returns the saved bytes. While the store answers
`{:error, :unavailable}`, the delivery stays recoverable.

## Read a stored body

`AshHooks.Delivery.fetch_payload/3` reads a delivery through your read policies,
fetches its bytes from the store, and checks them against the saved digest and
size. A store that does not return the saved bytes gives
`:payload_custody_missing`, `:payload_custody_mismatch`, or
`:payload_custody_unavailable`. See
[Read the body that was sent](observe-deliveries.md#read-the-body-that-was-sent).

## Recover deliveries

An attempt fetches and checks its bytes before signing. Native signing,
key refresh, a host signer, and the adapter use that binary. An unavailable
fetch or callback crash takes the retry path as `payload_custody_unavailable`.
An absent payload or changed bytes dead-letter as `payload_custody_missing`
or `payload_custody_mismatch`.

Keep each reference resolvable for the life of its ledger row. Use the
[retention helpers](outbound-recovery.md) to delete ledger rows and their
references together. A replay that creates a missing delivery loads the
event log's payload and stores a fresh reference for the selected version.
