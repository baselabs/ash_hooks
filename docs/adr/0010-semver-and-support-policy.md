<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0010: Semantic versioning and support

Status: Accepted August 22, 2026; amended November 15, 2026.

Version the public package contract with semantic versioning. The support
policy governs deprecations, security fixes, and dependency floors.

## Context

Applications need stable public contracts, predictable migrations, and a
supported dependency window.

## Decision

ash_hooks follows semantic versioning over its public surface:

- The `webhooks` DSL, options and defaults; injected resource attributes,
  actions, identities, and their names and semantics.
- Public functions, event structs, resource types, behaviors and callbacks;
  telemetry event names and payloads; error classes; worker macro options;
  and the installer task.
- Provider schemes, signature and event primitives, HMAC configuration,
  pinned JWS algorithms, and request-based signature sources.
- Optional HTTP ingress and exact body exchange, provider handshake and
  response callbacks, and default HTTP response mapping. HTTP modules require
  their optional dependency.
- Custody keys, public keys, conformance and registries, canonical tenants,
  fingerprints, issuance, disposal, endpoint adoption, and reissue.
- Inbound sources and resolved snapshots, delivery context, provider conformance,
  source resolution, alias recovery, contextual callbacks, ledger `json_decoder`,
  and `decode_payload/2`.
- Outbound attempts, events, health, transport, destination policy, catalog,
  keysets, resend, replay, test sends, capture, filters, payload-version pins,
  runtime worker budgets, key lifecycle, and subscription pause declarations.
- Transactional publication and outbox recovery
  ([ADR 0029](0029-transactional-publish-and-query-matching.md)).
- Pinned egress, including buffered and streaming requests, completion and sent
  classifications, and the optional Req adapter ([ADR 0031](0031-pinned-egress.md)).
- Public additions on existing modules, including `AshHooks.Ssrf.resolve_host_public/2`,
  `AshHooks.Tenancy.from_row/1`, and the unknown-source, key-kind-mismatch,
  unknown-key, and key-unavailable error types.

Modules marked `@moduledoc false`, private helpers, exact error-message text,
DSL reference formatting, and explicitly internal interfaces are outside that
surface. The internal database phase implementation is not a public API.

1. Removal, rename, semantic reversal, or a new required argument on the covered
   surface is allowed in a major release.
2. A path already deprecated keeps working with a notice for at least two
   minor releases before removal. The [upgrading guide](../../documentation/topics/support/upgrading.md) provides the migration.
3. Safety corrections use patch or minor releases, including when an application
   depends on unsafe behavior. Record them under "Fixed" in `CHANGELOG.md`.
4. The newest minor receives fixes. CI qualifies a locked consumer graph at the
   declared minimums. Raising a supported floor requires a minor release and an
   [upgrade note](../../documentation/topics/support/upgrading.md). The floors are listed on the
   [Compatibility](../../documentation/topics/support/compatibility.md) page.
5. Security fixes ship as patches on the supported minor. See the
   [security policy](../../SECURITY.md).

## Consequences

Adopters can constrain AshHooks to their current major and use
[Upgrading](../../documentation/topics/support/upgrading.md) to assess migrations. The public contract includes generic provider APIs; applications
supply their own sender-specific implementations as described in
[the provider decision](0017-generic-providers-and-signature-primitives.md).
