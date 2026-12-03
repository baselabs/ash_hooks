<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0033: Host actions in key lifecycle transactions

Status: Accepted.

Run optional host actions in the same transaction as key attachment.
Authorize those writes with the caller's scope and roll them back together
on failure.

## Context

A host may need to lock an authorization row before replacing an owner's key
and write an audit or related row after the key is attached. Concurrent
administrative writes must share the key lifecycle transaction and its tenant.

## Decision

The `endpoint` and `inbound_source` sections declare optional generic Ash
actions through `before_key_attach` and `after_key_attach`. The first runs
before an owner lock or write. The second runs after the owner and registry
writes. Both run synchronously in the attachment transaction with typed
inputs and the caller's authorization options. A failure rolls back every
database write in that transaction. Issuance and custody storage precede it.

Atomic owner writes establish the fenced target under lock and let Ash apply
its authorization filters. An authorization filter that excludes the locked
target returns a forbidden error. PostgreSQL and SQLite use the same contract.

The owner's current key reference is the generation fence. Recovery checks
usability after the first hook, under the owner lock. It only replaces an
unusable incumbent and preserves a previous slot unless it is unusable and
its deadline is due.

An exception during commit can leave the outcome unknown. Return the
operation and issued reference, where one exists, for reconciliation. Leave
the issued row for registry reconciliation or timeout.

## Alternative

Ash update action hooks execute within the owner action. A PostgreSQL
`FOR UPDATE` read precedes those hooks, and registry attachment and retirement
can follow the action. The host cannot establish the required lock order or
observe the completed registry writes from a hook on that action.

## Consequences

This amends [ADR 0013](0013-key-custody-issuance-and-durable-disposal.md) to
include host writes in the attachment transaction and to keep unknown commits
eligible for registry reconciliation. It extends the transactional host action
seam in [ADR 0028](0028-host-extension-seams.md) to caller-initiated key
lifecycle changes on both owner types. Scheduled sweeps remain system actions.
