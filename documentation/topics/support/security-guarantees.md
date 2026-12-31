<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Security guarantees

Use this topic to understand what AshHooks enforces when you configure inbound
verification, outbound delivery, or access to stored webhook data. See the
[security policy](../../../SECURITY.md) to report a vulnerability privately.

## Inbound verification

- The package's byte-key HMAC verifier checks lengths and compares MAC bytes in
  constant time. Custodians must provide the same full-MAC comparison guarantee
  for opaque keys. Public-key verification uses OTP's cryptographic functions.
  Give `AshHooks.Ingress` the exact raw body. It verifies before decoding the payload.
- Verification fails closed: a missing, malformed, or undecodable signature, key, header,
  or signed-input part returns a classified error from the packaged signature functions
  and validated scheme verifier. Application providers and secret resolvers must
  provide their own error handling. Errors omit key and signature bytes.
- Inbound DSL secret options accept resolver sources rather than literal binaries.
  Byte-based verification obtains secrets from callbacks. Opaque custody keys sign
  and verify through custodian callbacks without returning secret material.
  Persisted endpoint rows contain references and reject known secret-material prefixes.
- Timestamped schemes enforce their replay windows before handler execution, and only
  after the signature verifies. For schemes that sign no timestamp, retained ledger
  identities prevent repeated handling. Leases and fencing tokens prevent a stale or
  superseded owner from marking a newer claim complete.
- Inbound headers are not stored. A digest of the signed raw body and, by default,
  the decoded payload remain in the ledger until the host applies redaction or
  retention policies. [Receipt-only routes](../../how-to/handle-inbound-events.md#keep-only-a-receipt)
  store no event payload.
- Outbound ledgers store the exact body they send. With
  [payload custody](../../how-to/payload-custody.md), the body stays in the host's
  store, and the ledger keeps a reference, digest, size, and scope.

### Local pinned-key verification

Supply keys and algorithms through trusted provider configuration, resolver
sources, or custody. The local verifier takes its keys from those sources and
ignores request-supplied key locators. A local X.509 certificate supplies the
pinned public key. Chain, validity period, and revocation checks are outside
that local verification path.

For compact JWS, the verifier enforces the configured algorithm. It rejects
`none`, an algorithm mismatch, a nonempty `crit` header, `b64: false`
payloads, and padded segments.

### Enrolled remote verification

An enrolled profile authorizes a JWKS endpoint or an SNS signing certificate
locator. JWKS uses the profile's HTTPS URL. SNS accepts the exact regional
certificate locator for the enrolled topic. Fetches use pinned egress with
bounded response size and time.

Remote SNS verification validates the signing chain and validity period,
the leaf identity, and signing key usage. It uses the configured signing
trust and performs a separate TLS peer check on the fetch. Cache freshness
limits how long fetched keys can be reused. See
[Verify with enrolled remote keys](../../how-to/verify-remote-keys.md).

## Outbound requests

- The default `AshHooks.Http.Bounded` adapter caps response headers, retained
  bodies, interim responses, connection setup time, and the entire operation.
  See `AshHooks.Http.Bounded` for the limits. At the body cap, it returns the
  retained prefix and closes the connection.
- The adapter returns redirects to the delivery state machine as refusals
  without following them.
- Endpoint writes validate the URL. At send time the destination check
  rejects metadata hosts and non-global addresses. DNS validation requires
  every returned address to be public. The adapter pins the connection to a
  validated address while TLS and the Host header use the original name.
- A consumer `:destination_policy` may allow or deny ahead of the packaged
  send-time gate. An `:allow` replaces that gate for the URL. Adapter-level
  resolution and pinning still apply. A `:deny` is terminal, and a policy
  callback failure retries.
- `AshHooks.Egress` applies the same resolve-and-pin, TLS, IP-SAN and certificate-pin
  checks to host requests. Each send must match its enrolled destination before any I/O,
  resolves once, never follows a redirect, never resends, and reports whether request
  bytes may have left. Its telemetry carries no host, path, headers or bodies.
- An egress destination requires public addresses unless its enrollment names
  `:private_ranges`. Every resolved IPv4 and IPv6 address must then be inside those
  ranges. The ranges can cover only private, shared, loopback and unique-local space
  without known cloud metadata addresses, and no per-request option can change them. Webhook
  endpoints have no such option.
- TLS uses the OTP trust store unless the host supplies a CA bundle. Hostnames use the
  normal certificate hostname check. Literal HTTPS addresses must match an `iPAddress`
  subject alternative name.
- HTTP methods come from a finite supported set. Header names must be valid HTTP tokens;
  header values and event identifiers must be valid UTF-8 and cannot contain control
  bytes. Validation happens before serialization in both bundled adapters.
- `AshHooks.Http.Httpc` remains available, but OTP may assemble a non-2xx body before the
  package can truncate it. It also refuses literal-IP HTTPS because it cannot enforce the
  IP subject-alternative-name check. Use the bounded adapter when these guarantees matter.

## Delivery state and stored data

- Each delivery attempt has a finite deadline covering endpoint reads, secret
  resolution, signing, transport, response handling, and the result write. Attempt and
  enqueue tokens, finite leases, durable source and route ownership, and endpoint snapshots
  prevent stale workers from committing a result or disabling a replacement endpoint.
- Response bodies are not stored by default. Explicit diagnostic capture runs through a
  bounded redaction pipeline before persistence.
- Telemetry contains identifiers, counts, states, and classified reasons. Secret
  material is not emitted.
- The package performs internal state transitions with authorization disabled. Consumer
  read and write surfaces remain governed by the host application's Ash policies.

## Host responsibilities

Host application policies, migrations, secret-manager controls, queue scheduling, and
receiver-side deduplication are outside the package's enforcement boundary. Custom HTTP
adapters and explicit destination-validation or bound overrides replace the corresponding
built-in guarantee and should be assessed as part of the host application.
