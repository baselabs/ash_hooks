<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0017: Generic providers and signature primitives

Status: Accepted November 15, 2026; amended November 16, 2026.

Require inbound declarations to select a provider explicitly or through a
source allowlist. Supply validated signature schemes and primitives that
providers can use for sender-specific protocols.

## Context

Senders share cryptographic mechanisms while varying their signing contracts.
The package supplies generic primitives; hosts own sender configuration and business handling.

## Decision

Every inbound declaration names its provider explicitly, or names a source
resource whose provider aliases select from a compile-time allowlist (ADR 0014).
A declaration with neither fails at compilation rather than resolving a module
from the declaration name.
Names define durable ledger identity; replacing an implementation
does not justify changing that name or silently changing existing identities.

`use AshHooks.Provider, verify: [...]` generates callbacks from validated
[Scheme](../../lib/ash_hooks/provider/scheme.ex) configuration. Supported
primitives include HMAC, RSA with fixed padding and digest, ECDSA with fixed
curve and signature format, Ed25519, and compact JWS.

Configuration specifies signature source and encoding, key decoding, exact
signed input, timestamps,
and tolerance. Structured headers admit a bounded number of candidate signatures.
Generated callbacks can be overridden for a host protocol.

The default `AshHooks.Provider.Event` uses the fixed `:webhook` type and keeps
sender event names in the payload, without converting them into atoms. Hosts
override event parsing and handling to apply their own domain classification.

[AshHooks.Provider.Signature](../../lib/ash_hooks/provider/signature.ex)
exposes the primitives for hand-written verification. JWS requires a host-pinned
algorithm matching its protected header, unpadded base64url segments, and the
standard encoded signing input. Unsecured algorithms, unsupported critical
headers, and unencoded payloads fail closed; key-location headers do not supply
trusted keys.

Time claims are checked after authentication. Request-based
signature callbacks can inspect ordered request header lines without requiring
a separate signature context value.

Configured JWS providers decode the authenticated payload and derive their
default identity from its full canonical JSON. Explicit declaration identity
extractors retain precedence; provider identity errors fail closed. ADR-0012
records canonical payload identity. ADR-0016 owns
the shared JSON policy and decoder precedence.

- Requiring every provider to reimplement cryptography duplicates validation and
  encoding rules. Public primitives support protocols that need custom input
  construction without duplicating those mechanisms.

The declared SNS v2 field scheme pins RSA PKCS#1 SHA-256 and the canonical
fields for each message type. Ingress validates the version and raw
certificate selector under the enrolled topic before egress. The provider
projects only covered facts and time. The receipt fence binds the signed
topic, type and message ID. Legacy challenge callbacks retain their order.

## Consequences

Moving from removed modules is a major-version migration. Hosts supply provider
modules, protocol configuration, and tests for their sender's actual contract.
Preserving an old identity normalization requires an explicit host callback and
audited adoption where needed. The package maintains generic configuration,
signature primitives, and their classified failure contracts.

## Covered send timestamps

Signed-timestamp replay protection requires an explicit provider origin and
protocol limits. A declarative scheme proves coverage from its signed input.
A custom verifier declares body or protected-header coverage, supplies protocol
vectors, and returns a typed Unix millisecond projection from the successful
verification run.

Ingress checks its policy against the provider's bounds and
uses the runtime clock for freshness. The legacy header-window contract still
delegates freshness to the provider.

## Authenticated single-delivery selectors

Providers declare typed subject and topic selectors in the signed JSON or
verified facts. A provider using independent ingress proof declares that
mode and explicitly accepts the proof for the enrolled destination.
Unsigned topic headers have no dispatch role. The optional verified event
context gives initial parsing and identity callbacks the facts recorded on
the first receipt.
