<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0032: Ingress-owned remote verification

Status: Accepted.

Let ingress fetch and validate enrolled remote keys while the provider
authenticates the message. Use bounded caching and bind the authenticated
source before tenant receipt admission.

## Context

An inbound sender can rotate public signing keys at an HTTPS endpoint and
select a key by its protected JWS key ID. An unauthenticated request supplies
the ID. The host controls the issuer, audience, endpoint and algorithms.
Tenant routes must check their current enrollment at receipt admission.

## Decision

Ingress selects a named verification profile from the compiled declaration.
For source-record mode it reads the keyless source under the explicit tenant
and cast scope. Ingress fetches the exact enrolled URL through pinned egress
and gives the provider one validated, typed public key. The provider owns
signature verification and the authenticated timestamp projection. Ingress
checks the exact issuer and single audience and enforces the replay mode.

The host-supervised node-local cache coalesces bounded demand and proactive
refresh. A known key is usable within its freshness window. An authoritative
refresh can refuse a missing selector. Fetch failure, cooldown, saturation
and hard expiry are retryable. Publishers assign a new `kid` at rotation.

Fetches run outside tenant transactions. Before persisting a remote
source-record receipt, an Ash atomic conditional update serializes admission
against source pause and enrollment changes in the same write repository.
The receipt keeps its authenticated payload and provider alias for recovery.
Redrive reads the receipt under its tenant.

## Alternatives

A provider-owned fetcher would couple the protocol parser to network and
trust policy. Ingress owns retrieval so it can enforce destination, budget,
algorithm and cache rules uniformly. A warm-only cache would leave a new
publisher key unusable until the next scheduled refresh. The shared cache
supports demand on cold start and rotation.

## Verification-first authority and source binding

A verification-first route selects its own enrolled JWKS profile or custody
authority before verification. It resolves the authenticated subject after
verification and freshness. The final source cannot select the signing key
or its network location. The tenant source's guarded revision participates
in the receipt transaction.

## Verified member boundary

A declaration opts into member delivery with a hard member count and
admission deadline. Ingress authenticates the envelope before it validates
the complete projection and resolves enrolled subjects. Each canonical
source group gets a separate revision-guarded transaction. Only its member
payloads and facts reach that tenant's ledger. The first receipt governs
redrive, with no further key lookup or source resolution.

A provider-owned delivery plan could coordinate every protocol-specific
decision in one callback. The pure projection keeps source binding,
deadlines, transactional admission and fenced recovery inside the package.

A single envelope transaction would couple the availability of unrelated
tenants and would require storing or holding tenant data together. Separate
source transactions provide bounded partial admission and allow a sender
retry to converge on the committed member identities.

## X.509 and signed controls

An SNS v2 profile enrolls exact commercial AWS topic ARNs and CA material.
Ingress resolves bounded certificate caches per admitted URL and bounds
failed lookups with the same authority limits. The scheme authenticates the
type-specific canonical fields and signed time. A separate policy may admit
a verified confirmation to the tenant receipt transaction. The reaper
reconciles provider state before performing the pinned GET.
