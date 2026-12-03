<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Verify with enrolled remote keys

Enroll an SNS or JWKS signing authority before accepting messages that refer
to remote keys. Start with the sender's trust and signing configuration and
an Ash resource on which to declare the profile. For HTTP delivery, also
configure the [inbound ledger and Plug](receive-http.md).

## Amazon SNS SignatureVersion 2

Set the topic's `SignatureVersion` to `2`. Declare `:line` for notifications
whose Message fits on one line or `:json` when the topic delivers one complete
JSON value in Message. The signature covers the decoded string as sent, including
its JSON whitespace. Notification handlers receive only covered fields. Set up
the provider for the commercial AWS partition as follows.

<!-- tested: verify-sns-v2-provider -->
```elixir
defmodule MyApp.Webhooks.Sns do
  use AshHooks.Provider,
    verify: [
      algorithm: :rsa_pkcs1_sha256,
      signature: {:sns_v2, :line},
      signed_timestamp: {{:body_field, "Timestamp"}, 86_400, 60, 5}
    ]
end
```

Start `{AshHooks.VerificationKeys.Cache, []}` under the application's
supervisor. Add the following to the ledger. Set the exact topic ARN and
regional confirmation origin for your enrollment. Supply the public signing
intermediate certificates for your enrolled publisher as DER or PEM loaded
from a host-managed trust bundle.

The example uses [Amazon RSA 2048 M04](
https://www.amazontrust.com/repository/Amazon-RSA-2048-M04.pem), the
intermediate used by the captured signing chain. An omitted `anchors` option
uses the OTP trust store.

<!-- not-run: This resource fragment needs the host's signing intermediates and transactional subscription resource. -->
```elixir
webhooks do
  remote_key_profile :sns_signing do
    format :x509
    partition :aws
    authority "notification-topics"
    trust_revision 1
    topics ["arn:aws:sns:us-east-2:111122223333:notifications"]
    algorithms [:rsa_pkcs1_sha256]
    intermediates [File.read!("priv/trust/Amazon-RSA-2048-M04.pem")]
  end

  confirmation_policy :subscription do
    url "https://sns.us-east-2.amazonaws.com/"
    resource MyApp.WebhookSubscription
    pending :admit_confirmation
    reconcile :reconcile_confirmation
  end

  inbound :notifications do
    provider MyApp.Webhooks.Sns
    verification_keys {:remote, :sns_signing}
    verified_control {:confirm_subscription, :subscription}
    replay_protection {:signed_timestamp, 3600, 60, 3665}
  end
end
```

Use `source_resolution {:verified, mfa}` with a verified source record for
tenanted ledgers. The provider projects the signed TopicArn as both the
verified subject (kind `:topic`) and the topic. Bind the authorized enrollment
to the canonical tenant, alias, and scope. Configure the Plug resolver to
return a trusted route binding and ingress actor. Direct ingress passes the
same values in its context.

Both paths authenticate the signature and freshness before resolving the
enrolled source.

The signing leaf comes from the exact regional HTTPS certificate URL for the
enrolled topic. Ingress uses the declared signing intermediates and CA trust,
checks the `sns.amazonaws.com` SAN and signing key usage, then supplies the
RSA key to the verifier. TLS peer validation uses separate trust. Ingress
fetches no URLs from the certificate. Update the host trust bundle and advance
its revision when intermediates rotate.

Cache entries last at most an hour or until the chain expires, and revocation
is limited by the configured freshness. Quiesce the routes and invalidate the
old namespace before re-enabling changed trust. Only the `aws` partition is
supported.

To automate confirmation, use Ash actions on the same transactional repository
as the ledger. Define `:admit_confirmation` as a boolean action taking
`:topic_arn`, `:reference` and a sensitive `:token`, all bounded strings.
Under the tenant transaction, lock and authorize the pending subscription for
the signed topic. Store the token in protected host storage under the supplied
opaque reference.

Return `{:ok, true}` only when the protected reference and the receipt can
commit together. An ineligible pending subscription returns `{:ok, false}`.

Define `:reconcile_confirmation` as an Ash `:struct` action constrained to
`AshHooks.ConfirmationPolicy.Reconciliation`. It receives the bounded topic
and reference. Resolve provider state before permitting a confirmation GET.
Return `:confirmed` after the provider has applied the effect, `:expired` when
the token is no longer usable, or `:unknown` while an earlier attempt might
have applied.

Return `:send` with the recovered token only after establishing that sending
is safe. Run `AshHooks.Ingress.reap/2` on each enrolled tenant with the
authorized worker `:actor`. A successful admission acknowledges the committed
receipt. Reconciliation and the GET run in recovery with a fenced claim,
including for routes that set `payload_retention :none` for event data.

Choose `verified_control :manual` to acknowledge signed controls with safe
receipt metadata and manage confirmation through your own provider
administration. An UnsubscribeConfirmation records a verified notice and
authorizes no subscription change. Keep token storage, raw messages, signed
SubscribeURL and confirmation responses out of host diagnostics.

#### Enroll a topic per installation

When one release serves installations with different SNS topics, set the
topic in the host's runtime configuration. Replace the profile's `topics`
option with `enrollment MyApp.Webhooks.Enrollment`.

<!-- not-run: The host sets its SNS topic ARN under :sns_topic_arn in runtime configuration. -->
```elixir
defmodule MyApp.Webhooks.Enrollment do
  @behaviour AshHooks.RemoteKeyProfile.Enrollment

  @impl true
  def enrollment(:sns_signing) do
    [topics: [Application.fetch_env!(:my_app, :sns_topic_arn)]]
  end
end
```

Ingress checks the current enrollment before fetching or using a key.
The profile still declares the AWS partition, signing algorithms, and
certificate trust. A JWKS profile can use the same behavior to supply
its `url`, `issuer`, and `audience` at runtime.

## Verify with a remote JWKS

Start the cache as a child of the host supervisor.

<!-- not-run: Start this child in the host application's supervision tree. -->
```elixir
{AshHooks.VerificationKeys.Cache, []}
```

Configure the sender's algorithm and covered send time. This example expects
an Ed25519 compact JWS whose payload has a Unix millisecond `sent_at` claim.

<!-- not-run: Define this provider in the host application with its sender's protocol limits. -->
```elixir
defmodule MyApp.Webhooks.Publisher do
  use AshHooks.Provider,
    verify: [
      algorithm: :ed25519,
      signature: :jws_body,
      signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 2}
    ]
end
```

On an unscoped, single-tenant ledger with an `inserted_at` timestamp, enroll
the exact issuer, deployment audience, algorithm and HTTPS key-set URL.

<!-- not-run: This declaration requires a host ledger and an enrolled sender. -->
```elixir
webhooks do
  remote_key_profile :publisher do
    authority "publisher"
    trust_revision 1
    algorithms [:ed25519]
    url "https://keys.example.com/webhooks/jwks.json"
    issuer "https://publisher.example.com"
    audience "myapp-production-webhooks"
  end

  inbound :publisher do
    provider MyApp.Webhooks.Publisher
    verification_keys {:remote, :publisher}
    replay_protection {:signed_timestamp, 120, 10, 132}
  end
end
```

Use one audience per enrollment. Ingress requires the exact audience as a
string or a single-element array in the signed payload. Its case-sensitive
protected `kid` selects public material from the enrolled set. Ingress ignores
`jku`, `x5u`, embedded keys and certificates in the JWS header. The route's
JSON decoder must agree with the strict parse of the protected header and
claims.

A hand-written verifier declares `remote_key_algorithm/0` and
`verification_key_selector/2` and verifies the compact JWS using the supplied
`AshHooks.Custody.PublicKey`.

For tenant or scope routes, add `source_record` to the inbound declaration,
enable `record_provider_alias :on` on the ledger and declare
`remote_verification :on` on the source. Use the same transactional SQLite or
PostgreSQL write repository for both resources. Follow the [migration
notes](../topics/support/upgrading.md#remote-jws-verification).

Create a source with a host Ash action, then call
`AshHooks.InboundSource.enroll_remote_keys(source, url, audience, tenant:
tenant)` from the authorized enrollment path. The URL must use the profile's
HTTPS origin. The source's audience remains fixed across URL and trust
revisions. Pass the trusted tenant and configured scope into ingress.

Authorize the scoped system actor to read the source, guard its revision, and
admit the receipt. Pause and revision changes serialize with receipt
admission.

If the sender has no covered send time, use `replay_protection :durable_identity`,
`source_binding :authenticated`, and a ledger with
`retain_replay_identities :on`. The digest of the authenticated JWS payload
survives permitted receipt compaction. An older first presentation can still
be admitted while the sender's key is trusted.

The cache can warm a declaration profile with
`AshHooks.VerificationKeys.Cache.warm/1`. Cache freshness is capped at five
minutes and can be shortened by the host or publisher. Give rotated keys new
IDs and publish them before use. Known keys can verify during a publisher
outage until their snapshot expires. A missing key is a signature refusal only
after a completed authoritative refresh.

Fetch failure, cooldown or saturation yields `KeyUnavailable`. Plug answers
503 with `Webhook-Error-Code: dependency_unavailable` and `Retry-After`.

For a static trust-policy change, quiesce the routes, invalidate the old
authority revision on each node, and serve the changed declaration with an
advanced `trust_revision`. Re-enroll any source records before resuming their
routes. Keep the same audience for the same enrollment and allocate a new
audience for a new ownership assignment. Redrive uses the first receipt's
payload and provider alias.

## Verify outside Ingress

Use `AshHooks.RemoteKeyProfile.verify/4` for provider messages received through
another transport, such as a queue, stream or file drop. Declare the profile
on a resource and start `AshHooks.VerificationKeys.Cache` under your supervisor.
An inbound route declaration is optional. Call the verifier outside a database
transaction, with the provider's original body and the profile chosen by your
application.

The returned `AshHooks.RemoteKeyProfile.Verified` contains the enrolled
source, the same identity Ingress derives, and the payload. For SNS, it
includes the signed send time and only the envelope fields the signature
covers, including subscription confirmations. Unsigned fields such as
`MessageAttributes` are left out. For compact JWS it includes the verified
claims and leaves `signed_at_ms` unset.

The issuer's signed `exp` and `nbf` limits still apply.

Your consumer owns replay protection, acceptable message age, retention and
control handling. Verification does not write a delivery receipt or run a
handler. You can use the returned `identity` in your consumer's receipt store.

## Next steps

Review the [security guarantees](../topics/support/security-guarantees.md) for the verification,
transport, and storage boundaries AshHooks enforces.

Configure [replay protection](protect-against-replay.md) and [source records](configure-inbound-sources.md) where your application needs them.
