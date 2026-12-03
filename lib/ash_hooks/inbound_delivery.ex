# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundDelivery do
  @moduledoc """
  Turns the consumer's resource into the inbound webhook ledger, the
  durable deduplication record used by `AshHooks.Ingress`.

  Attach next to the consumer's own data layer:


  <!-- not-run: This ledger fragment requires host attributes, domain, and data layer configuration. -->

      use Ash.Resource,
        data_layer: AshSqlite.DataLayer,
        extensions: [AshHooks, AshHooks.InboundDelivery]

      inbound_delivery do
        scope_identity([:account_id])
      end

  The extension injects the ledger fields (provider, external ids, payload +
  digest, the fenced state machine's status/token/lease/attempts), the
  `unique_ingest` identity spanning provider + external event id + the
  declared scope slots, and the action primitives used by
  `AshHooks.Ingress`.

  These include ingest, terminal malformed recording
  (`:record_malformed`), claim/finalize/renew, payload redaction, bounded
  retention, and explicit legacy identity adoption. `:record_malformed` shares
  `:ingest`'s accept list and no-touch upsert identity, setting new rows to
  `:failed_permanent` with error class `"malformed_payload"`.

  The uniqueness identity must be backed by a unique index on the
  consumer's data layer. Storage-level uniqueness preserves one ledger row
  under concurrent ingests; the lease and token govern handler ownership.

  Scope slots
  must be non-nullable attributes: a nullable slot would make `nil` scope
  values distinct on SQL unique indexes and silently break dedup for
  scope-less redeliveries.

  Provider identity upgrades use
  `AshHooks.Ingress.plan_legacy_identity_adoption/3` and
  `AshHooks.Ingress.adopt_legacy_identity/3`. Adoption keeps one deterministic
  representative per canonical identity and marks every retained sibling
  terminal `:superseded`; those rows cannot be reaped into handler execution.

  Applying adoption requires a transaction-capable data layer and quiesced
  ingress and reapers. See the [ordered upgrade](../topics/support/upgrading.md#adopt-a-canonical-provider-identity).

  Opt in to `retain_replay_identities :on` to support timestamp-free
  authenticated routes. Migrate the nullable `replay_identity` field first.
  Legacy rows leave it null. Protected rows retain their unique-ingest
  identity through `AshHooks.Ingress.compact_replay_receipts/2` and are excluded
  from `AshHooks.Ingress.prune/2`. Compaction clears the terminal receipt's
  payload and handler metadata.

  Restrict direct writes and deletes with host
  action policies and database privileges.

  The injected actions are low-level primitives: the conditional gates
  (claim received rows, retryable failures, or claimed rows whose lease expired; mark/renew only by the
  current token under an unexpired lease) live in the query filters that
  `AshHooks.Ingress` builds. Call the driver APIs to preserve those
  conditions; restrict direct access to the generated machine actions.

  Atomic writes use the private `:ash_hooks_fence_read` action so a host can
  prepare its primary read independently. For authorized compaction, apply the
  maintenance actor's read policy to `:ash_hooks_fence_read` as well as its
  update policy to `:compact_replay_receipt`.

  This ledger stores signed-body digests, event IDs, and scope keys. With
  `payload_retention :ledger`, it also stores decoded provider payloads for
  recovery. With [receipt-only retention](../how-to/handle-inbound-events.md#keep-only-a-receipt),
  the handler gets the verified event from the current request. Define read
  policies in your domain to protect stored data.
  See [Security guarantees](../topics/support/security-guarantees.md) for stored data and host responsibilities.

  Configure `json_decoder` to enforce a JSON policy for this ledger, such as
  duplicate-member rejection. The MFA receives bytes followed by its configured
  arguments and returns `{:ok, map_or_list}` or `{:error, reason}`. The default
  is `{Jason, :decode, []}`. Ingress carries one decoder through each request,
  including JWS protected headers, claims, and the delivered payload. Claims
  and delivery decode the same bytes without caching the result.

  Providers with a host-defined `decode_payload/1` need `decode_payload/2`
  before this option is configured; generated decoders use the policy directly.
  See `AshHooks.Provider.Conformance` for the provider test contract.
  """

  @statuses [
    :received,
    :claimed,
    :processed,
    :failed_retryable,
    :failed_permanent,
    :superseded,
    # ingress_tracking :on only: the pre-verification rejection row (no
    # payload, digest identity) behind Ingress.counts/2
    :failed_verification
  ]

  @doc """
  The fenced state machine's statuses, including terminal `:superseded` rows
  retained by legacy identity adoption.
  """
  @spec statuses() :: list(atom())
  def statuses, do: @statuses

  @scope %Spark.Dsl.Section{
    name: :inbound_delivery,
    describe: """
    Configuration of this resource as the inbound webhook ledger.
    """,
    schema: [
      retain_replay_identities: [
        type: {:in, [:off, :on]},
        default: :off,
        doc:
          "Injects the nullable replay_identity marker and protected admission and compaction actions. Migrate before enabling. Prune only deletes unprotected receipts."
      ],
      record_verified_facts: [
        type: {:in, [:off, :on]},
        default: :off,
        doc:
          "Injects a nullable sensitive verified_facts map. Migrate before enabling. Provider projections are bounded JSON metadata; redaction clears them with the payload."
      ],
      record_provider_alias: [
        type: {:in, [:off, :on]},
        default: :off,
        doc:
          "Injects a nullable provider_alias recorded at ingest. Required by source_record declarations. Migrate the column before enabling; adopt nonterminal old receipts with InboundSource.adopt_provider_alias/4."
      ],
      json_decoder: [
        type: :mfa,
        doc: """
        JSON decoding policy for every request on this ledger. Called as
        `apply(module, function, [bytes | args])`, returning
        `{:ok, map_or_list}` or `{:error, reason}`. Defaults to `Jason.decode/1`.
        Ingress passes the same request-scoped decoder to JWS protected-header,
        claims, and payload decoding. For the payload, errors, exceptions, and
        scalar results are malformed payloads; a refused protected header and
        invalid claim types are invalid signatures.
        Explicit declaration `body_format` still takes precedence. A provider with
        a host-defined `decode_payload/1` must also implement `decode_payload/2`
        when this option is configured. Generated `/1` callbacks are exempt;
        their direct calls always use the default decoder. Hand-written `/2`
        implementations must decode JSON only through the function supplied to them.
        """
      ],
      ingress_tracking: [
        type: {:in, [:off, :on]},
        default: :off,
        doc: """
        With `:on`, injects a `duplicates` counter and attempts to store a
        payload-less `:failed_verification` rejection row per source, scope,
        and raw-body digest. Repeated rejected bodies share one row.
        `failed_verification` counts stored rows, not rejected requests.
        Duplicate accepted deliveries increment `duplicates`. Requires a
        migration for that column.
        """
      ],
      scope_identity: [
        type: {:list, :atom},
        default: [],
        doc: """
        Consumer-declared attributes extending the unique-ingest identity.
        Provider event ids are not globally unique (across accounts etc.), so
        the identity is `[#{inspect(:provider)}, #{inspect(:external_event_id)} | scope_identity]`.
        Each slot must be a non-nullable attribute on this resource (verifier
        rejects otherwise) and its value must be supplied on every ingest.
        """
      ],
      lease_seconds: [
        type: :pos_integer,
        default: 30,
        doc: """
        Default claim lease duration. When a claim's lease expires the row
        becomes claimable again (reaper path); the stale owner can no
        longer mark it.
        """
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@scope],
    transformers: [
      AshHooks.InboundDelivery.Transformers.AddLedgerFields,
      AshHooks.InboundDelivery.Transformers.AddTrackingActions,
      AshHooks.InboundDelivery.Transformers.AddLedgerIdentity,
      AshHooks.InboundDelivery.Transformers.AddFencedActions
    ],
    verifiers: [
      AshHooks.Verifiers.InjectedAttributes,
      AshHooks.Verifiers.MultitenancyNoBypass,
      AshHooks.Verifiers.ProviderJsonDecoder
    ]
end
