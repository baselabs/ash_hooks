<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0035: Typed outbound payloads and the owned envelope

Status: accepted

Encode a fixed Standard Webhooks envelope from declared, typed payload
versions. Use those declarations for validation, examples, and generated
JSON Schema.

## Context

Outbound producers need bounded, versioned data and a receiver contract
generated from the declarations that enforce it. Host-encoded bytes made the
envelope and data validation depend on the caller.

## Decision

AshHooks encodes a closed Standard Webhooks body with ordered keys
`type`, `timestamp`, `data` and `version`. The message ID stays in
`webhook-id`. The timestamp comes from the producer's durable fact as UTC
with six fractional digits. A test delivery uses the same body and headers.

Each declared version names an `Ash.TypedStruct` and an example. Spark
compiles a contract used by encoding, decoding and JSON Schema export.
The closed type set and wire mappings are described in
[Version and filter outbound events](../../documentation/how-to/outbound-contracts.md).
Objects are closed and every field appears, including explicit nulls.
Tagged unions have a flat variant object with a constant discriminator.

Admission checks typed values by Ash input casting and constraint application.
The accepted value must be unchanged. Decoding checks the size and depth,
rejects duplicate members and requires the wire value to match the declared
type. Encoding the decoded value must reproduce the stored bytes. An Ash
change enforces the contract on storage creates, including direct creates.

A publication retry compares its input against the accepted base version.
An explicit version that differs is a conflict. Fanout uses the accepted base
bytes and runs source-to-target transforms for other versions. Each transform
names its callback with `via: {Module, :function}`. The callback receives the
source struct, fact ID, type, occurrence time and tenant. Metadata remains
bounded, unsigned routing context.

`AshHooks.OpenApi.webhooks/1` exports full, self-contained
`<type>.v<n>` components. `merge/2` and `merge!/2` refuse different content
under an existing name. `json_schema/3` encodes the same component as
RFC 8785 canonical JSON.

## Consequences

Fresh publications use format 2. Pending format-1 rows must conform at
their stored version or park. Admitted deliveries retain their bytes,
IDs and queued arguments. Hosts move pins explicitly and drain on 3.x
before switching producers, as described in [Upgrading](../../documentation/topics/support/upgrading.md).
