# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundOutbox do
  @moduledoc """
  A transactional publication ledger, separate from `AshHooks.OutboundEvent`.

  Opt in on an AshPostgres or transactional AshSqlite resource. Declare a
  primary read action, compatible attribute tenancy, and the outbound
  declarations and delivery routes that this outbox may resolve. Route names
  are stored as strings and looked up in that closed configuration; stored
  data is never converted to atoms or executable terms.

  <!-- not-run: This resource fragment needs a host repository, declaration, and worker. -->

      use Ash.Resource, extensions: [AshHooks.OutboundOutbox]

      outbox do
        declarations [{MyApp.Emitter, :changed}]
        delivery_routes default: {MyApp.Worker, :enqueue}, polling: nil
        trigger {MyApp.Worker, :enqueue_fanout}
        deduplication_horizon_seconds 604_800
      end

  Generate and apply a migration, including the tenant-leading
  `unique_publication` identity index, before publishing. PostgreSQL metadata
  uses native `json` to preserve integer and float kinds; keep that generated
  column type. Subscription filters still use `jsonb`. The extension declares
  tenant-leading partial indexes on `next_attempt_at` for pending rows and
  `failed_at` for failed rows in the data layer's migration configuration.

  Publishing reads the publication identity inside the caller's transaction.
  First acceptance uses two statements, the read and an upsert. A duplicate
  that already exists uses one statement. The upsert requires both INSERT and
  UPDATE grants and row security policies. Host hooks, notifiers, database
  triggers, and payload custody may issue additional statements.

  Schedule `AshHooks.fanout_pending/3` separately for every tenant. The trigger
  only reduces latency. Raw repository transactions, returned notifications the
  caller never sends, bulk suppression, and writes outside the publish action
  rely on that sweep. With `return_notifications?: true`, `AshHooks.publish/4`
  returns `{:ok, disposition, notifications}` for the caller to send after
  commit.

  Host notifiers and host hook notifications follow Ash's ordinary
  rules, including missed-notification warnings and errors.
  Inspection uses `list/2`; `prune/2` deletes only completed rows older than
  the configured deduplication horizon. Reusing an ID after pruning is a new
  publication. Failed rows remain inspectable and can be rearmed.
  """

  @section %Spark.Dsl.Section{
    name: :outbox,
    describe: "Transactional publications and their host-declared fanout routes.",
    schema: [
      payload_custody: [
        type: {:tuple, [:atom, :keyword_list]},
        doc:
          "Host payload custody as {module, options}. Options may name a routing metadata key with :scope."
      ],
      declarations: [
        type: {:list, {:tuple, [:atom, :atom]}},
        required: true,
        doc: "The closed list of {resource, outbound_name} declarations this outbox resolves."
      ],
      delivery_routes: [
        type: :keyword_list,
        required: true,
        doc:
          "Named two-argument enqueue callbacks, or nil for a polling route. Names are persisted as strings."
      ],
      trigger: [
        type: {:tuple, [:atom, :atom]},
        doc:
          "Optional callback receiving (outbox_row, tenant) after physical commit. Failures leave the publication pending."
      ],
      deduplication_horizon_seconds: [
        type: :pos_integer,
        required: true,
        doc: "Minimum completed-row retention. Pruning permits later reuse of the event ID."
      ],
      fanout_timeout: [
        type: :pos_integer,
        default: 25_000,
        doc:
          "Maximum milliseconds without a completed fanout page, including delivery admissions. Must be below the lease."
      ],
      fanout_lease_seconds: [
        type: :pos_integer,
        default: 30,
        doc: "Claim lease in seconds. The owner renews it after each completed fanout page."
      ],
      fanout_max_attempts: [
        type: :pos_integer,
        default: 400,
        doc: "Attempts before parking. The default capped backoff spans more than 24 hours."
      ],
      fanout_base_backoff_seconds: [
        type: :pos_integer,
        default: 2,
        doc: "Initial exponential retry delay in seconds."
      ],
      fanout_max_backoff_seconds: [
        type: :pos_integer,
        default: 240,
        doc: "Retry delay ceiling, below delivery reconciliation's default 300-second cutoff."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@section],
    transformers: [AshHooks.OutboundOutbox.Transformers.AddOutbox],
    verifiers: [
      AshHooks.Verifiers.InjectedAttributes,
      AshHooks.PayloadCustody.Verifier,
      AshHooks.Verifiers.MultitenancyNoBypass,
      AshHooks.OutboundOutbox.Verifier
    ]

  @doc """
  Lists pending or failed publications for one tenant, oldest due first.

  Pass `:actor`, `:scope`, `:context`, and `:tracer` for Ash read context.
  `:action` selects an unpaginated Ash read action and defaults to the
  primary read. `:authorize?` overrides the Ash domain's default when
  permitted. Invalid read options return `{:error, %Spark.Options.ValidationError{}}`.
  """
  @spec list(module(), keyword()) :: {:ok, [struct()]} | {:error, term()}
  defdelegate list(resource, opts \\ []), to: AshHooks.Outbox

  @doc "Deletes completed publications beyond the configured horizon; pending and failed rows survive."
  @spec prune(module(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate prune(resource, opts \\ []), to: AshHooks.Outbox
end
