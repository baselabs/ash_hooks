<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Sign requests with a host signer

Use a host signer for Standard Webhooks v2a or a receiver that expects a custom signature.
Start with an [outbound declaration](../tutorials/get-started.md#create-an-outbound-delivery)
and the receiver's documented signing contract.

## Sign endpoint-bound Standard Webhooks with v2a

Choose a stable, producer-assigned endpoint ID. An endpoint with a UUID
primary key can use it directly. With a custom ID, declare
`v2a_endpoint_id_attribute`. Use a non-null UUID, UUIDv7, or string with a
single-field, unfiltered identity that is unique across tenants, unless
the attribute is the sole primary key. Exclude it from every update
action's accepted attributes. Keep it unique for the lifetime of the endpoint
across all resources and schemas that share the key. A string primary key
under schema multitenancy alone guarantees uniqueness only within its schema.

Before enabling a custom string ID, query each applicable table or schema.
For example, run `SELECT endpoint_id FROM webhook_endpoints WHERE endpoint_id = '' OR endpoint_id LIKE '%.%';`
with your table and column names. Resolve every match before enabling v2a
or add a UUID attribute. An empty or dotted ID dead-letters with
`invalid_endpoint_id` before the signer runs.

Implement `AshHooks.V2aSigner` to sign the supplied 32-byte digest. The callback
receives the delivery context and `endpoint_id`. Configure a KMS or HSM for
pure Ed25519 over those bytes. This example uses a host keyring that returns
`{:ok, [{key_ref, whsk}]}` or a retryable or terminal error.

<!-- tested: sign-endpoint-bound-digest -->
```elixir
defmodule MyApp.Webhooks.EndpointSigner do
  @behaviour AshHooks.V2aSigner

  @impl true
  def sign(digest, %{tenant: tenant}) do
    with {:ok, keys} <- MyApp.WebhookKeyring.signing_keys(tenant) do
      {:ok,
       Enum.map(keys, fn {ref, secret} ->
         %{signature: AshHooks.Signing.sign_digest(digest, secret), key_ref: ref}
       end)}
    end
  end
end
```

<!-- tested: enable-endpoint-bound-signing -->
```elixir
endpoint do
  v2a_signer MyApp.Webhooks.EndpointSigner
end
```

Give the receiver the value of `AshHooks.Endpoint.v2a_endpoint_id(endpoint)`
with the public keys through its enrollment process. The webhook carries no
endpoint ID header. The same Ed25519 key can sign for multiple endpoints.
Register each receiver's own endpoint ID when
[pinning the public keys](configure-inbound-sources.md#pin-an-endpoint-bound-public-key).

### Sign with a key held in custody or an HSM

The callback gets the digest and no key material, so the private key can stay
where it is held. With a [key custodian](key-custody.md), ask it to sign the
digest. This signer uses an endpoint's Ed25519 custody keys: the current key and,
during a roll, the previous key until it expires. It skips v2a for endpoints
with no Ed25519 custody key.

<!-- tested: sign-endpoint-bound-custody -->
```elixir
defmodule MyApp.Webhooks.CustodySigner do
  @behaviour AshHooks.V2aSigner

  @kind {:standard_webhooks, :v1a}

  @impl true
  def sign(digest, %{endpoint: endpoint, custody_tenant: tenant}) do
    keys = [{endpoint.secret_kind, endpoint.secret_ref} | previous_key(endpoint)]

    case for({@kind, ref} <- keys, do: ref) do
      [] -> :skip
      refs -> sign_each(refs, tenant, digest, [])
    end
  end

  defp previous_key(endpoint) do
    expires_at = endpoint.previous_secret_retired_at

    if expires_at && DateTime.compare(expires_at, DateTime.utc_now()) != :gt,
      do: [],
      else: [{endpoint.previous_secret_kind, endpoint.previous_secret_ref}]
  end

  defp sign_each([], _tenant, _digest, entries), do: {:ok, Enum.reverse(entries)}

  defp sign_each([ref | refs], tenant, digest, entries) do
    case MyApp.WebhookCustodian.sign(ref, tenant, @kind, digest) do
      {:ok, signature} ->
        sign_each(refs, tenant, digest, [%{signature: signature, key_ref: ref} | entries])

      {:error, :unavailable} ->
        {:error, :retry}

      {:error, _} ->
        {:error, :terminal}
    end
  end
end
```

The custody kind stays `{:standard_webhooks, :v1a}` because both versions use
the same Ed25519 key. These endpoints also send a v1a signature. To use one key
for every endpoint, or a key generated inside an HSM that cannot be exported,
call the HSM from the callback and return its 64-byte Ed25519 signature with
your own key reference.

### Deliver and rotate

Use `:standard` or `:dual` delivery mode. The sender appends v2a entries to
`webhook-signature` after any v1 and v1a entries, so you can keep v1a active
until the receiver changes its pin. To rotate v2a keys, return up to four
signatures with their key references, including the current and overlapping
keys. After receivers trust the new key, stop returning entries for the old
one. For per-row opt-in, return `:skip`. List signing configuration fields in
`signer_attributes` to cover them with the 410 fence.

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
native key requirement. To use only a host signer, configure `signer` or
`v2a_signer`, relax `secret_ref` NOT NULL, and set `native_signing :optional`.
The selected delivery mode uses occupied native slots only. Without a native
or host signature, the attempt retries as `unsigned`.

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
records every reference used by the attempt on success, transport failure,
and 410 recovery. The singular `signing_key_ref` names the current key of the
selected native mode when used, or the first used reference otherwise. Only
native key slots receive first-use stamps.

Signing telemetry reports duration and a fixed outcome through `[:ash_hooks,
:delivery, :sign]` without callback contents.

New event-log replay rows select the endpoint's matching subscription signing
mode under the same tenant, reading every page of the consumer's primary read
action. Replay skips missing deliveries with no eligible subscription and
reports conflicting matching modes as a per-event error.

## Next steps

Keep prepared request bytes intact when [configuring the transport](configure-outbound-transport.md).
