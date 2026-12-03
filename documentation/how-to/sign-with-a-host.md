<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Sign requests with a host signer

Use a host signer for a receiver that expects a protocol-specific signature.
Start with an [outbound declaration](../tutorials/get-started.md#create-an-outbound-delivery)
and the receiver's documented signing contract.

## Host signing and exact prepared requests

Declare a module implementing `AshHooks.Signer` with the endpoint's `signer`
option. Its `sign/2` callback receives an `AshHooks.Http.Request` and a context
with `delivery`, `endpoint`, `attempt`, `event_id`, `tenant` and `custody_tenant`.
Native signatures and `delivery_headers` are already present. The callback runs
outside package database phases and inside the common attempt deadline.
Dispatch, generated workers, test sends, resends and replay all use this path.
With [payload custody](payload-custody.md), the claimed attempt fetches and
checks its body before native or host signing.

Return a nonempty ordered list of new header lines and metadata containing
`key_refs` in `{:ok, headers, %{key_refs: refs}}`. Supply one to eight
nonempty UTF-8 references, each at most 255 bytes. Return `:skip` for an
endpoint that uses native signing alone, `{:error, :retry}` for a retryable
failure or `{:error, :terminal}` to dead-letter before transport.

Raises, throws, exits, malformed results, empty headers or references,
reserved names and collisions with existing headers retry as `signer_failed`.
Callback contents never enter stored errors or telemetry. Failed signing
records neither request latency nor key provenance and stamps no native first
use.

List every host-owned attribute that determines signing in `signer_attributes`,
including key references and scheme selection. Spark requires real, nonsensitive
attributes whose stored values can be read and compared through their Ash types.
The 410 snapshot records these values; conditional disablement compares typed
values and protects an endpoint if the configuration changed or an old snapshot
omits a declared attribute. Store opaque references rather than key material.

### Host-only endpoints and custody transitions

`native_signing :required` is the default and retains the existing schema and
native key requirement. Set `native_signing :optional` only with a signer and
after relaxing `secret_ref` NOT NULL. The selected delivery mode uses occupied
native slots only. With no native references, native preparation adds only
`webhook-id` and `webhook-timestamp`; the host signer must then sign. A skipped
host signer with no native signature retries as `unsigned`.

An optional-native custody resource can create a host-only endpoint through
its ordinary create action, without issuing a native key. Use
`AshHooks.Endpoint.enable_native_signing/2` to issue and attach a native
standard or legacy slot, with `generate:` or `material:` and explicit
`tenant:`.

Use `AshHooks.Endpoint.disable_native_signing/2` to detach all native slots
and retire their custody references for durable disposal through the registry.
The host's attributes remain on the row. Continue the registry sweeper until
every retired reference is destroyed. Re-enabling issues a fresh reference.
Run issuance and mode transitions after any enclosing transaction commits.

Resolve host signing keys under the explicit `tenant`. When the endpoint declares
a custodian, `custody_tenant` is its canonical custody tenant; otherwise it is nil
and the host owns canonicalization. Never resolve a reference globally or borrow
another tenant's key because its reference string matches.

### Adapter obligation

The prepared request carries the uppercase method, original URL, exact escaped
path and query (`/` for an empty path), complete ordered header lines, and exact
body bytes. Authority, connection close, content type and byte content length are
present before signing. Signers append lines; they cannot replace a package or
existing header. Header names are compared case-insensitively for collisions.

`AshHooks.Http` and `AshHooks.Transport` expose optional `send_prepared/2`.
Implementing it promises the exact request line, header lines in the supplied
order and body, with no added headers or framing. Bounded implements this
contract. Httpc does not implement it: raw-listener qualification found that
`:httpc` rewrites percent escapes in the signed target even with
`headers_as_is`.

A signer-configured endpoint using an adapter without that callback
dead-letters as `adapter_cannot_send_prepared` before the signer runs,
including when the signer would return `:skip`.

Legacy `request/5` still takes a map. Existing custom adapters continue to serve
endpoints without a host signer. A prepared-capable adapter is selected whenever
available; with every option off, Bounded's prepared and legacy paths send the
same bytes. Redirect, destination validation, TLS and response bounds still apply.

### Signing provenance

After migrating the attempt table's nullable string array, set
`record_signing_provenance :on` in `outbound_attempt`. `signing_key_refs`
records the native slots actually used in signing order, followed by the host
signer's references, on success, transport failure and 410 recovery. The
singular `signing_key_ref` names the current key of the selected native mode,
or the first host reference for host-only signing.

Signing telemetry reports duration and a fixed outcome through `[:ash_hooks,
:delivery, :sign]` without callback contents.

New event-log replay rows select the endpoint's matching subscription signing
mode under the same tenant, reading every page of the consumer's primary read
action. Replay skips missing deliveries with no eligible subscription and
reports conflicting matching modes as a per-event error.

## Next steps

Keep prepared request bytes intact when [configuring the transport](configure-outbound-transport.md).
