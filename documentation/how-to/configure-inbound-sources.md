<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Configure inbound source records

Store per-source provider aliases, pause state, and verification keys on an
Ash resource. Start with a working [inbound ledger](../tutorials/get-started.md)
and your application's tenant and routing rules. Use [key custody](key-custody.md)
if the source owns signing material.

## Receive with an inbound source resource

Use `AshHooks.InboundSource` when the application owns inbound rotation,
retirement, provider selection, and pause on an Ash resource. Keep the host's
storage, policies, and multitenancy. Configure its `inbound_source` section
with `ledger`, `key_registry`, `custodian`, a `providers` alias-to-module
allowlist, and locally declared `scope` tuples. The default declaration-name
attribute is `:source`; `source_attribute` can rename it.

The generated identity combines that attribute and scope under tenancy. See
the [source DSL](../dsls/DSL-AshHooks.InboundSource.md) for options and
`AshHooks.InboundSource` for the injected columns, identity, and actions.

The source, ledger, and registry share transactional storage and tenancy.
Source and ledger tenant attribute names and types must agree; scope names,
types, constraints, and nonnullable attributes must match the ledger's
`scope_identity`. Migrate all injected columns.

Set ledger `record_provider_alias :on`, migrate its nullable `provider_alias`
atom column, and set the inbound declaration's `source_record` to the source
resource. A row stores a provider alias, never a module from request data.
Restrict injected machine actions and authorize callers before lifecycle
functions, which use `authorize?: false`.

With `source_resource`, `source_name`, `account_id`, `provider_alias`, and `tenant`
resolved by the application, generate a sender's HMAC key and rotate it:

<!-- tested: inbound-source-lifecycle -->
```elixir
{:ok, source, initial_disclosure} =
  AshHooks.InboundSource.create_source(
    source_resource,
    %{source: source_name, account_id: account_id, provider: provider_alias},
    tenant: tenant,
    generate: {:standard_webhooks, :v1}
  )

{:ok, source, next_disclosure} =
  AshHooks.InboundSource.roll_secret(source,
    tenant: tenant,
    generate: {:standard_webhooks, :v1},
    overlap_seconds: 3600
  )

{:ok, source} = AshHooks.InboundSource.expire_previous_secret(source, tenant: tenant)
```

Deliver each disclosure securely once. It is never persisted, logged, or
emitted in telemetry. Rotation admits the previous key only until its dated
retirement time, and a second roll refuses while that overlap remains active.
A lost current disclosure uses `reissue_secret/2`, preserving the previous key
and its deadline. Import sender-issued bytes with `material:` and `kind:`;
only standard v1 can be generated.

For asymmetric senders, register their public key with `register_public_key/3`
and a required asymmetric `kind:`. Both creation and registration validate
that the key decodes under that kind before writing. Kinds are
`{:standard_webhooks, :v1a}` for `whpk_`, `:ed25519`, the six RSA PKCS1/PSS
algorithms, the two ECDSA curve/digest algorithms named by
`AshHooks.Provider.Scheme`, and endpoint-bound v2a pins. Private keys stay
with the sender. An active custody key takes precedence over a public pin.

Providers receive an `AshHooks.Custody.PublicKey` struct that pins the
algorithm, digest, padding, and curve. HMAC refuses this value with
`KeyKindMismatch` (HTTP 500), so a provider alias cannot turn published public
bytes into an HMAC secret.

## Pin an endpoint-bound public key

Select a provider using the
[Standard Webhooks scheme](verify-any-sender.md#standard-webhooks). Obtain the
endpoint ID from the producer through enrollment. A v2a pin accepts one
`whpk_` key or a list of one to eight. Use the same endpoint ID when updating
the key list for a rotation.

<!-- tested: inbound-source-endpoint-bound-pin -->
```elixir
kind = {:standard_webhooks, :v2a, endpoint_id}

{:ok, source} =
  AshHooks.InboundSource.create_source(
    source_resource,
    %{source: source_name, account_id: account_id, provider: provider_alias},
    tenant: tenant,
    public_key: current_public_key,
    kind: kind
  )

{:ok, source} =
  AshHooks.InboundSource.register_public_key(source, [next_public_key, current_public_key],
    tenant: tenant,
    kind: kind
  )
```

Creation and registration return `{:error, :active_custody_key}` if the source
has a current or unexpired previous custody key. Use a source without active
custody keys for v2a. After verification, receipt admission checks that the
matched key is still in the source's pin. Adding a key keeps in-flight requests
eligible. Removing the matching key prevents their admission.

## Resolve a source for ingress

Direct callers can call `AshHooks.Ingress.resolve_source/3` with ledger, name,
`tenant:`, and `scope:`. The returned `AshHooks.Inbound.ResolvedSource`
contains cast scope, selected provider and alias, pause state, admitted
custody keys, and a separate pinned public key. On legacy routes, pass it as
`:resolved_source` in the ingest context for that same request. Durable routes
resolve the source inside ingress.

The [Livebook](../livebooks/get-started.livemd#inbound-source-records) runs
the legacy path.

On legacy routes, Plug resolves the source before handshake, then uses its
selected provider for verification and response policy. Missing source rows
return 404. Other resolution failures retain the declaration's handshake and
response path. On durable routes, Plug checks the method first and ingress
resolves the source once for verification and response policy.

On lookup failure the pinned provider, when configured, receives the error
before the host's `:respond` callback and the default response. A replay
storage failure uses the default 503 with `Retry-After` and
`Webhook-Error-Code: dependency_unavailable`. A reference destroyed after
resolution triggers one fresh source read; verification retries only when the
owner no longer admits the failed reference.

A still-admitted reference unknown to custody remains `UnknownKey`. Paused
rows still reach the provider's paused response policy. With ledger retention,
claimed receipts use their stored provider alias, payload, and scope. Recovery
can continue after a source is deleted, paused, or rotated. During migration, run
`adopt_provider_alias/4` outside an outer transaction with the old module as
`expected_provider:` until `remaining` is zero.

See [the upgrade procedure](../topics/support/upgrading.md) for cutover ordering.

With ledger retention, schedule `AshHooks.Ingress.reap/2` for each tenant to recover retryable
receipts and expired claims. For a single receipt stranded before claim,
the reaper waits until its `:inserted_at` is older than one lease interval.
Set that interval with `lease_seconds` in `inbound_delivery`. Without an
insertion timestamp, recovery of that receipt relies on a sender retry.

Providers may implement `parse_event_type/2`, `event_identity/2`, and
`handle_event/3` to receive `AshHooks.Provider.DeliveryContext`. These arities
are preferred; existing arities still work. The context documents which fields
are available at parsing, identity, and handling, including recovery. Tenant,
source, cast scope, and provider alias exist at every phase; persisted
delivery and external event IDs exist only at handling.

Headers are absent from this durable context. Recovery reconstructs it from
the receipt.

## Verified facts and upstream proof

A provider's `verify_signature/3` may return `{:ok, facts}` instead of `:ok`.
Facts are a projection chosen by the provider: use string keys and JSON
values, with at most eight levels of nesting and 8 KiB encoded. Invalid facts
fail closed as `unknown_error`, including when recording is off. Never include
credentials, signatures, raw signature parameters or a complete upstream
verification struct.

Select bounded metadata such as the credited key reference, covered fields or
a provider principal identifier.

With `payload_retention :ledger`, set `record_verified_facts :on` in the
ledger's `inbound_delivery` section after migrating its nullable sensitive map.
The first authenticated receipt
owns its facts across duplicate requests, key rotation and recovery. Handlers
read them from `context.verified_facts`; inspection of that context hides the
field. Retention deletes the facts with the receipt, and payload redaction
clears them.

When recording is off, valid facts still admit a request and are discarded.
`verified_facts` is reserved and cannot be a scope identity component. On a [receipt-only route](handle-inbound-events.md#keep-only-a-receipt) with
`event_context :verified_facts`, the handler reads the facts of the current
request and the ledger stores none.

An earlier verifier can pass an opaque result as `host_context` in the Plug
resolver's returned map, or in the context passed to `Ingress.ingest/4`.
It reaches only the provider's verification context. It is never persisted or
included in a package error, telemetry event or inspection. The provider remains
the admission authority: supplying a context term does not authenticate a request.

A provider that reuses upstream proof must bind it to this exact body's digest,
the resolved tenant and the source policy, including the source key it credits.
It must refuse a proof for another body, tenant, source or key. The upstream
verifier should consume a one-time nonce once; the provider checks the bound
proof instead of repeating that operation. Treat request URI and forwarding
headers as untrusted unless the host's ingress policy established them.

### Verify before resolving a source

Use a verification-first route when a trusted authority signs deliveries for
multiple enrollments. Pin the provider and its source alias on the inbound
declaration. Use a new declaration or drain its existing receipts before
changing the facts, alias, or identity contract.

<!-- not-run: The declaration uses host enrollment and custody modules. -->

```elixir
inbound :orders do
  provider MyApp.OrdersWebhook
  source_record MyApp.WebhookSource
  source_alias :orders
  source_resolution {:verified, {MyApp.WebhookIndex, :resolve, []}}
  verification_keys {:custody, {MyApp.WebhookKeys, :verification_handles, []}}
  custody_authority {:installation, MyApp.Custodian, {:sender_hmac, :sha256}}
  source_binding :authenticated
  event_context :verified_facts
  replay_protection :durable_identity
end
```

With an inbound ledger, enable `record_provider_alias :on` and
`record_verified_facts :on`. For durable byte identities also enable
`retain_replay_identities :on`. Use `verified_enrollment :on` on the source in
the same transactional SQLite or PostgreSQL repository.

Migrate `verified_authority`, `verified_enrollment_id`, `verified_subject_id`,
and `verified_subject_kind` as required text columns, `verified_topic` as
nullable text, and `verified_revision` as a required integer defaulting to
one. Use bigint for the revision on Postgres. Add the tenant-local
`unique_source` index and the all-tenant `unique_verified_enrollment` index.

Authorize the enrollment create, renewal, pause and resume as administrative
operations. Give the ingress actor access to `:read_inbound_source`,
`:guard_verified_enrollment`, and the applicable ledger admission actions. The
handler lease and recovery keep the existing ledger machine contract.

A trusted Plug resolver or direct caller provides an
`AshHooks.Inbound.RouteBinding` as `:route_binding`. Set the declaration and
an immutable authority ID. Bind the route's tenant, scope and topic when it
names a particular destination. The custody MFA receives this binding and
returns one current handle and optionally one overlap handle.

Use `"installation:" <> authority` as the installation namespace, or
`{:tenant, custodian, kind}` with the prebound canonical Ash tenant. Provision
each authority with its own signing material. Custody retains the material and
verifies through opaque handles.

For JWKS, set `verification_keys {:remote, profile_name}` in place of the
custody options. Use the profile's authority ID in the route binding and
specify its audience. The profile's URL supplies the key before any source
lookup. A verification-first source has no per-source key URL.

The provider declares coverage with `verification_coverage/0`. For example,
`{:body, :account, "account_id", "topic"}` selects UTF-8 identifiers from
signed JSON. A handwritten verifier can return the same shape with `:facts`
for authenticated fact projections. Test the selected fields with independent
signature vectors. A provider with independent ingress proof declares
`{:independent, :account}` and implements `assert_source_binding/2`.

The trusted ingress supplies a `BindingEvidence` in `:host_context`,
containing the SHA-256 of the exact body, a subject, a topic and the
independently authenticated full enrolled destination. Ingress exposes its
subject and topic under `verified_facts["ash_hooks_binding"]` when verified
event context is enabled.

The source resolver gets the verified subject and route binding with the
authenticated topic. Use a host-authorized index with a native unique identity
for the authority and authenticated subject, including its topic where the
protocol enrolls topics separately. Return an `AshHooks.Inbound.EnrollmentRef`
with the immutable ID, revision, authority, pinned provider alias, tenant and
cast scope values. The tenant row is authoritative.

Pause it before revoking its index entry. Advance the source revision before
publishing a renewed ref. Keep old enrollment IDs and ownership immutable. An
authenticated request that races the revision change receives a retryable
refusal.

Network retries re-enter admission. With ledger retention, a duplicate keeps
the original payload and facts. Fenced recovery from the ledger uses that
receipt directly without source lookup, custody lookup or network work.

### Admit a signed member envelope

For a sender that signs one array containing events for multiple enrolled
accounts, add the following options inside a verification-first inbound
declaration. Start with a fresh declaration or drain its earlier receipts
before changing identity semantics.

<!-- not-run: These options require an enrolled member verifier and a host recovery schedule. -->

```elixir
delivery {:members, 100}
admission_timeout_ms 4_500
event_context :verified_facts
replay_protection {:signed_timestamp, 300, 10, 86_410}
```

The example uses a sender that accepts a five-minute signature window, ten
seconds of future skew, and retries with fresh signatures over 24 hours.
Declare ten seconds of clock allowance in `signed_timestamp_coverage/0`
and return `86_400` from `member_retry_horizon/0`. A protocol without
covered send time must use `replay_protection :durable_identity` and retain
its replay identities.

Declare `{:members, :account}` in `verification_coverage/0` for a top-level
array. For a signed object containing the array, add its field name as the
third element. In `verified_members/3`, validate the enrolled application
identity across the whole envelope, then return one
`AshHooks.Inbound.VerifiedMember` for each zero-based array index.

Project each signed account and optional topic, bound the facts to that
member, and list its stable object fields. Include all signed fields that
distinguish semantic events, even when a sender supplies an event ID. Omit
documented retry metadata from that list. Ingress reads and encodes the
selected fields itself, retaining explicit nulls and the order of arrays
inside each event. Member JSON integers must fit a signed 64-bit integer.

Fractional numbers must round-trip without a change to their decimal value.

Use the method, exact captured bytes, and enrolled public URI in the verifier
when the protocol signs them. Apply only the sender's specified URI decoding.
For an app-signed example see the [HubSpot v3 request
signature](https://developers.hubspot.com/docs/apps/developer-platform/build-apps/authentication/request-validation#validate-the-v3-request-signature).
Qualify the signature family of the actual subscription.

Its signed app, portal, subscription, object, occurrence, event ID, event type
and remaining stable fields distinguish events. The attempt counter belongs to
the delivery attempt. Use independently generated positive and negative
vectors.

The resolver receives the trusted route and resolves each distinct subject
once. Its index maps the authority and subject to one canonical enrollment.
The tenant source checks each member's covered topic and the route's tenant
and scope constraints. Configure your ingress actor's policies for the source
read, revision guard and ledger's `:ingest_member` action
(`:ingest_protected_member` for retained identities).

Configure database checkout and host callback timeouts within the admission
budget. Mount the Plug before body parsing on this path so its admission timer
includes capture, and keep the trusted route resolver and request URI builder
bounded. Use a new route key namespace and enrollment when changing ownership.

Direct callers use `AshHooks.Ingress.ingest_batch/4`. Plug uses the same entry
point. With ledger retention, it answers 200 after every member is admitted or
deduplicated. A temporary failure answers 503 with `Retry-After`. A malformed
envelope answers 400 and absent or out-of-scope enrollments answer 404. The
optional provider `response_batch/1` supplies the representation for the
enforced status.

Successful groups survive an interrupted or partially refused envelope.

With ledger retention, schedule `AshHooks.Ingress.reap/2` for every batch tenant or use
`AshHooks.reap_all/2` with the host's tenant inventory. Reaping claims
received rows, retries retryable failures, and takes over expired claims.
It runs the handler from the first stored member payload, alias, scope and
facts. Include the receipt or external event identity in idempotent handler
effects. With [receipt-only retention](handle-inbound-events.md#keep-only-a-receipt),
acknowledgment follows terminal handling and recovery depends on redelivery.

## Next steps

Use [replay protection](protect-against-replay.md) and follow the [row-security tutorial](../tutorials/row-security.md) for PostgreSQL tenant policies.
