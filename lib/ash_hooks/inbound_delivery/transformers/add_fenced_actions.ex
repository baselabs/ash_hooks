# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundDelivery.Transformers.AddFencedActions do
  @moduledoc false
  # Injects the fenced-machine action primitives. The conditional gates do
  # NOT live here; they live in the query filters AshHooks.Ingress builds
  # (WHERE-gated updates are the portable fence; see the extension moduledoc).
  use Spark.Dsl.Transformer
  import Ash.Expr, only: [expr: 1, arg: 1]

  alias Ash.Resource.Builder
  alias Ash.Resource.Change.Builtins
  alias AshHooks.Inbound
  alias AshHooks.InboundDelivery.Changes.SignedTimestampRetention
  alias Spark.Dsl.{Extension, Transformer}

  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.CacheActionInputs), do: true
  def before?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def before?(Ash.Resource.Transformers.RequireUniqueActionNames), do: true
  def before?(_), do: false

  # the :ingest accept list keys off the resource's PK shape; the
  # fields transformer must have injected (or the consumer declared) it
  # first; Spark's topological order does NOT follow the extension's
  # list order
  def after?(AshHooks.InboundDelivery.Transformers.AddLedgerFields), do: true
  def after?(_), do: false

  def transform(dsl_state) do
    scope = Extension.get_opt(dsl_state, [:inbound_delivery], :scope_identity, [])

    scope =
      if Extension.get_opt(dsl_state, [:inbound_delivery], :record_provider_alias, :off) == :on,
        do: [:provider_alias | scope],
        else: scope

    facts? =
      Extension.get_opt(dsl_state, [:inbound_delivery], :record_verified_facts, :off) == :on

    retain? =
      Extension.get_opt(dsl_state, [:inbound_delivery], :retain_replay_identities, :off) == :on

    scope = if facts?, do: [:verified_facts | scope], else: scope

    writable_id? = writable_id_pk?(dsl_state)

    with {:ok, fence_read} <- build_fence_read(),
         {:ok, ingest} <- build_ingest(scope, writable_id?, :ingest),
         {:ok, record_malformed} <-
           build_ingest(scope, writable_id?, :record_malformed),
         {:ok, claim} <- build_claim(retain?),
         {:ok, mark_processed} <- build_mark_processed(retain?),
         {:ok, mark_failed} <- build_mark_failed(retain?),
         {:ok, renew} <- build_renew(retain?),
         {:ok, adopt_legacy_identity} <- build_adopt_legacy_identity(retain?),
         {:ok, redact_payload} <- build_redact_payload(facts?, retain?, dsl_state),
         {:ok, prune} <- build_prune(retain?) do
      # the accept-list decision is PERSISTED for the runtime: the
      # Ingress reads the SAME answer, never a re-derived predicate that
      # could disagree with the compiled action (composite PKs and
      # non-:id PKs make naive ":id exists and is writable" diverge)
      dsl_state = Transformer.persist(dsl_state, :id_accepted?, writable_id?)

      {:ok, dsl_state} = add(dsl_state, :read, fence_read)
      {:ok, dsl_state} = add(dsl_state, :create, ingest)
      {:ok, dsl_state} = add(dsl_state, :create, record_malformed)
      {:ok, dsl_state} = add(dsl_state, :update, claim)
      {:ok, dsl_state} = add(dsl_state, :update, mark_processed)
      {:ok, dsl_state} = add(dsl_state, :update, redact_payload)
      {:ok, dsl_state} = add(dsl_state, :destroy, prune)
      {:ok, dsl_state} = add(dsl_state, :update, mark_failed)
      {:ok, dsl_state} = add(dsl_state, :update, renew)
      {:ok, dsl_state} = add(dsl_state, :update, adopt_legacy_identity)

      with {:ok, dsl_state} <- add_replay_actions(dsl_state, scope, writable_id?, retain?) do
        add_member_actions(dsl_state, scope, writable_id?)
      end
    end
  end

  # `:id` rides the accept list exactly when the resource HAS a
  # writable `:id` attribute: the shapes that always worked (the
  # package-injected PK; a consumer's writable `:id` beside a differently
  # named PK) keep it, and only the shapes Ash's ValidateAccept rejects
  # (uuid_v7_primary_key & other non-writable ids) drop it. For those the
  # runtime classifies created/duplicate by an identity pre-read instead.
  @doc false
  def writable_id_pk?(dsl_state) do
    case dsl_state |> Transformer.get_entities([:attributes]) |> Enum.find(&(&1.name == :id)) do
      %{writable?: true} -> true
      _ -> false
    end
  end

  # Bulk writes stream through this read when they cannot run as one atomic
  # query, so it carries the optional keyset pagination of Ash's default read.
  defp build_fence_read do
    Builder.build_action(:read, :ash_hooks_fence_read,
      public?: false,
      pagination: Builder.build_pagination(required?: false, keyset?: true)
    )
  end

  defp build_prune(retain?) do
    Builder.build_action(:destroy, :prune,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      changes: [change(SignedTimestampRetention) | legacy_only(retain?)]
    )
  end

  defp add(dsl_state, _type, entity) do
    {:ok, Transformer.add_entity(dsl_state, [:actions], entity)}
  end

  # No-touch upsert: on conflict nothing is updated; the surviving row is
  # returned, so created/duplicate classification compares ids (when the
  # PK is writable; otherwise Ingress pre-reads the identity).
  # Touching observability columns on conflict is the consumer's choice
  # via their own action; the primitive keeps the fence minimal.
  defp build_ingest(scope, id_accepted, name) do
    changes =
      if name in [:record_malformed, :record_protected_malformed] do
        [
          change(Builtins.set_attribute(:status, :failed_permanent)),
          change(Builtins.set_attribute(:error_class, "malformed_payload"))
        ]
      else
        []
      end

    changes =
      if name in [:ingest_protected, :record_protected_malformed, :ingest_protected_member],
        do: [change(Builtins.set_attribute(:replay_identity, :retained)) | changes],
        else: changes

    Builder.build_action(:create, name,
      upsert?: true,
      upsert_identity: :unique_ingest,
      upsert_fields: [],
      changes: changes,
      accept:
        maybe_accept_id(id_accepted, [
          :provider,
          :external_event_id,
          :external_event_type,
          :payload,
          :payload_digest | scope
        ])
    )
  end

  defp add_member_actions(state, scope, writable_id?) do
    actions =
      for %Inbound{delivery: {:members, _}, replay_protection: replay} <-
            Transformer.get_entities(state, [:webhooks]),
          uniq: true do
        if replay == :durable_identity, do: :ingest_protected_member, else: :ingest_member
      end

    state =
      Enum.reduce(actions, state, fn name, current ->
        {:ok, ingest} = build_ingest(scope, writable_id?, name)
        Transformer.add_entity(current, [:actions], %{ingest | public?: false})
      end)

    {:ok, state}
  end

  defp maybe_accept_id(true, accept), do: [:id | accept]
  defp maybe_accept_id(false, accept), do: accept

  defp build_claim(retain?) do
    gate =
      if retain? do
        [
          change(
            Builtins.filter(
              expr(is_nil(replay_identity) or status in [:received, :claimed, :failed_retryable])
            )
          )
        ]
      else
        []
      end

    Builder.build_action(:update, :claim,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      arguments: [argument(:lease_expires_at, :utc_datetime_usec, allow_nil?: false)],
      changes:
        gate ++
          [
            change(Builtins.atomic_update(:fencing_token, expr(fencing_token + 1))),
            change(Builtins.atomic_update(:attempts, expr(attempts + 1))),
            change(Builtins.set_attribute(:status, :claimed)),
            change(Builtins.set_attribute(:lease_expires_at, Ash.Expr.arg(:lease_expires_at)))
          ]
    )
  end

  # the retention field-redaction hook: replaces the stored payload
  # under the caller's claim fence (Ingress.redact_payload/4 gates the
  # WHERE; the action itself is a plain primitive, the fence pattern)
  defp build_redact_payload(facts?, retain?, state) do
    protected =
      for %Inbound{name: name} = inbound <- Transformer.get_entities(state, [:webhooks]),
          inbound.event_context == :verified_facts or inbound.payload_retention == :none,
          do: Atom.to_string(name)

    {:ok, payload_set} =
      Builder.build_action_change(Builtins.set_attribute(:payload, arg(:payload)))

    {:ok, payload_arg} =
      Builder.build_action_argument(:payload, AshHooks.InboundDelivery.Payload, allow_nil?: false)

    Builder.build_action(:update, :redact_payload,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      arguments: [payload_arg],
      changes:
        legacy_only(retain?) ++
          protect_redaction(protected) ++
          [payload_set] ++
          if(facts?, do: [change(Builtins.set_attribute(:verified_facts, nil))], else: [])
    )
  end

  defp protect_redaction([]), do: []
  defp protect_redaction(names), do: [change(Builtins.filter(expr(provider not in ^names)))]

  defp build_mark_processed(retain?) do
    Builder.build_action(:update, :mark_processed,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      changes:
        claimed_only(retain?) ++
          [
            change(Builtins.set_attribute(:status, :processed)),
            change(Builtins.set_attribute(:error_class, nil))
          ]
    )
  end

  defp build_mark_failed(retain?) do
    Builder.build_action(:update, :mark_failed,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      arguments: [
        argument(:error_class, :string, allow_nil?: false),
        argument(:permanent?, :boolean, allow_nil?: false, default: false)
      ],
      changes:
        claimed_only(retain?) ++
          [
            change(
              Builtins.atomic_update(
                :status,
                expr(
                  if ^arg(:permanent?) do
                    :failed_permanent
                  else
                    :failed_retryable
                  end
                )
              )
            ),
            change(Builtins.set_attribute(:error_class, Ash.Expr.arg(:error_class)))
          ]
    )
  end

  defp build_renew(retain?) do
    Builder.build_action(:update, :renew,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      arguments: [argument(:lease_expires_at, :utc_datetime_usec, allow_nil?: false)],
      changes:
        claimed_only(retain?) ++
          [
            change(Builtins.set_attribute(:lease_expires_at, Ash.Expr.arg(:lease_expires_at)))
          ]
    )
  end

  defp build_adopt_legacy_identity(retain?) do
    Builder.build_action(:update, :adopt_legacy_identity,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      arguments: [
        argument(:external_event_id, :string,
          allow_nil?: false,
          constraints: [max_length: 255]
        ),
        argument(:status, :atom,
          allow_nil?: false,
          constraints: [one_of: AshHooks.InboundDelivery.statuses()]
        ),
        argument(:error_class, :string, [])
      ],
      changes:
        legacy_only(retain?) ++
          [
            change(Builtins.set_attribute(:external_event_id, arg(:external_event_id))),
            change(Builtins.set_attribute(:status, arg(:status))),
            change(Builtins.set_attribute(:error_class, arg(:error_class)))
          ]
    )
  end

  defp legacy_only(false), do: []
  defp legacy_only(true), do: [change(Builtins.filter(expr(is_nil(replay_identity))))]

  defp claimed_only(false), do: []

  defp claimed_only(true),
    do: [change(Builtins.filter(expr(is_nil(replay_identity) or status == :claimed)))]

  defp add_replay_actions(state, _scope, _writable_id?, false), do: {:ok, state}

  defp add_replay_actions(state, scope, writable_id?, true) do
    metadata = Enum.filter([:verified_facts, :provider_alias], &(&1 in scope))

    with {:ok, ingest} <- build_ingest(scope, writable_id?, :ingest_protected),
         {:ok, malformed} <- build_ingest(scope, writable_id?, :record_protected_malformed),
         {:ok, compact} <- build_compact(metadata) do
      {:ok, state} = add(state, :create, ingest)
      {:ok, state} = add(state, :create, malformed)
      add(state, :update, compact)
    end
  end

  defp build_compact(metadata) do
    clear = [:external_event_type, :error_class, :lease_expires_at | metadata]

    Builder.build_action(:update, :compact_replay_receipt,
      atomic_upgrade_with: :ash_hooks_fence_read,
      accept: [],
      changes: [
        change(
          Builtins.filter(
            expr(
              replay_identity == :retained and
                status in [:processed, :failed_permanent, :superseded]
            )
          )
        ),
        change(Builtins.set_attribute(:replay_identity, :compacted)),
        change(Builtins.set_attribute(:payload, %{}))
        | Enum.map(clear, &change(Builtins.set_attribute(&1, nil)))
      ]
    )
  end

  defp argument(name, type, opts) do
    {:ok, entity} = Builder.build_action_argument(name, type, opts)
    entity
  end

  defp change(ref) do
    {:ok, entity} = Builder.build_action_change(ref)
    entity
  end
end
