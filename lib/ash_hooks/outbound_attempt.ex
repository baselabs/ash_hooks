# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundAttempt do
  @moduledoc """
  Turns the consumer's resource into the outbound attempt history: one
  durable row per delivery attempt, written by the delivery runtime beside
  its fenced result transitions.


  <!-- not-run: This resource fragment requires host PostgreSQL configuration and a database migration. -->

      use Ash.Resource,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshHooks.OutboundAttempt]

  The extension injects the encoded delivery key (`delivery_pk`),
  `endpoint_id`, `event_uuid`, `event_type`, the attempt number (`attempt`),
  the outcome (`:succeeded | :failed_retryable | :dead_letter`), the
  classified `reason`, `response_status`, `response_snippet`,
  `response_headers` (allowlisted capture only), `latency_ms`,
  `signing_key_ref` (a store reference), `test`, and `attempted_at`.

  An attempted request records its duration and signing-key reference,
  including an HTTP 410 response. If a stored 410 disablement lacks those
  values, finalization records both as nil.

  The `unique_attempt` identity on `[:delivery_pk, :attempt]` makes history
  writes idempotent per attempt. Add the matching unique index in your
  migration.

  `outbound_attempt do record_signing_provenance :on end` additionally injects
  nullable `signing_key_refs`, the ordered native and host references that
  actually signed the request. Migrate before enabling it. Pre-send failures
  have no signing references or latency; recovered 410s retain the original
  attempt's provenance rather than reading current endpoint configuration.

  Response bodies are never stored here unless the ENDPOINT opted in per
  row (`response_capture_attributes :on` on the endpoint resource and
  `response_capture: true` on the row): an opted-in capture bounds the
  bytes by the endpoint's `response_capture_max_bytes`, passes the
  package's redaction floor, and keeps only response header names in the
  endpoint's `response_header_allowlist`. Schedule
  `AshHooks.ResponseCapture.expire/2` to remove captured text when the
  endpoint's retention period ends.

  Without capture, the snippet is
  the fixed no-body summary grammar and `response_headers` is nil.

  The runtime writes through the injected `:record` machine action
  (`authorize?: false`) in the same transaction as the delivery's result,
  so a delivery that reads as settled always has its attempt row. Declare
  both resources on the same repository. A history write failure rolls
  the result back and surfaces as `[:ash_hooks, :attempt, :record_failed]`
  telemetry; the delivery keeps its previous state for recovery, and a
  re-send carries the same `webhook-id`. The
  delivery row remains the delivery contract; this ledger is the audit
  trail behind the delivery log, health computation, and resend views.

  Read access is yours to govern; the package injects no read policies.
  Rows carry response summaries and (only under per-endpoint opt-in)
  redacted response material.

  Policy obligation: protect the injected `:record` create,
  `:expire_capture` update, and `:prune` destroy actions wherever your domain exposes the resource; the
  runtime's internal calls bypass authorization by design.
  """

  alias AshHooks.Keyset

  require Ash.Expr
  require Ash.Query

  @outcomes [:succeeded, :failed_retryable, :dead_letter]

  @doc """
  The attempt outcomes, mirroring the delivery runtime's result states.
  """
  @spec outcomes() :: list(atom())
  def outcomes, do: @outcomes

  @typedoc "Filters, pagination, and Ash read options for attempt history."
  @type list_options :: [
          endpoint_id: term(),
          outcome: [atom()],
          event_type: String.t(),
          event_uuid: String.t(),
          test: boolean(),
          delivery_pk: map(),
          from: DateTime.t(),
          to: DateTime.t(),
          limit: pos_integer(),
          after: String.t(),
          tenant: term(),
          actor: term(),
          scope: Ash.Scope.t(),
          context: map(),
          tracer: module() | [module()],
          action: atom(),
          authorize?: boolean()
        ]

  @doc """
  Lists attempt rows by filter with keyset pagination (newest first).

  Options:

    * `:endpoint_id`: one endpoint's attempts.
    * `:outcome`: a list of outcomes (e.g. `[:failed_retryable, :dead_letter]`).
    * `:event_type` / `:event_uuid`: the event's type or exact identity.
    * `:test`: `true`/`false`: filter attempts to (or exclude) test sends.
    * `:delivery_pk`: attempts of one delivery (the row's encoded key map).
    * `:from` / `:to`: `DateTime` bounds on `attempted_at` (inclusive).
    * `:limit`: positive requested page size (default 50). Ash caps it at
      the read action's `max_page_size` (default 250).
    * `:after`: the cursor from a previous page's `:next_cursor` (a
      malformed cursor is `{:error, :invalid_cursor}`, never a raise).
    * `:tenant`: required on multitenant resources (the named
      `{:error, :tenant_required}` pre-flight otherwise).
    * `:actor`, `:scope`, `:context`, and `:tracer`: Ash read context.
    * `:action`: the Ash read action name. Omit it or pass `nil` for the primary read.
    * `:authorize?`: an override of the Ash domain's default.

  Invalid read options return `{:error, %Spark.Options.ValidationError{}}`.
  Unknown actions or actions of the wrong kind return Ash errors.

  Returns `{:ok, %{records: [row], next_cursor: binary | nil}}`.
  The read action must enable keyset pagination. A full page's cursor comes
  from its last returned row. Pass it unchanged as `:after` with the same query.
  A policy refusal returns the Ash forbidden error.
  """
  @spec list(module(), list_options()) ::
          {:ok, %{records: [struct()], next_cursor: binary() | nil}} | {:error, term()}
  def list(resource, opts \\ []) do
    with {:ok, opts} <- AshHooks.Phase.validate_read_options(opts),
         {:ok, tenant} <- AshHooks.Phase.read_tenant(resource, opts) do
      resource
      |> Ash.Query.new()
      |> attempt_filters(opts)
      |> Keyset.read_page(opts, :attempted_at, tenant)
    end
  end

  defp attempt_filters(query, opts) do
    query
    |> optional_eq(:endpoint_id, opts[:endpoint_id])
    |> optional_eq(:event_type, opts[:event_type])
    |> optional_eq(:event_uuid, opts[:event_uuid])
    |> optional_eq(:delivery_pk, opts[:delivery_pk])
    |> optional_eq(:test, opts[:test])
    |> optional_in(:outcome, opts[:outcome])
    |> filter_time_range(opts[:from], opts[:to])
  end

  defp optional_eq(query, _field, nil), do: query

  defp optional_eq(query, field, value) do
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref == ^value)
    Ash.Query.filter(query, ^expression)
  end

  defp optional_in(query, _field, nil), do: query

  defp optional_in(query, field, values) when is_list(values) do
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref in ^values)
    Ash.Query.filter(query, ^expression)
  end

  @doc false
  def filter_time_range(query, nil, nil), do: query

  def filter_time_range(query, from, to) do
    {time, from, to} = attempt_time_bounds(Ash.DataLayer.data_layer(query.resource), from, to)

    lower = if from, do: Ash.Expr.expr(^time >= ^from)
    upper = if to, do: Ash.Expr.expr(^time <= ^to)

    expression =
      case {lower, upper} do
        {one, nil} -> one
        {nil, one} -> one
        {lower, upper} -> Ash.Expr.expr(^lower and ^upper)
      end

    if expression, do: Ash.Query.filter(query, ^expression), else: query
  end

  defp attempt_time_bounds(AshSqlite.DataLayer, from, to) do
    # SQLite stores both ISO 8601 and space-separated UTC timestamps as text.
    # Parse whole seconds and fractional microseconds separately to preserve precision.
    time =
      Ash.Expr.expr(
        fragment(
          """
          unixepoch(substr(?, 1, 19)) * 1000000 +
          CASE WHEN substr(?, 20, 1) IN ('.', ',') THEN
            CAST(round(CAST('.' || substr(?, 21, 6) AS REAL) * 1000000) AS INTEGER)
          ELSE 0 END
          """,
          attempted_at,
          attempted_at,
          attempted_at
        )
      )

    {time, unix_microseconds(from), unix_microseconds(to)}
  end

  defp attempt_time_bounds(_data_layer, from, to), do: {Ash.Expr.ref(:attempted_at), from, to}

  defp unix_microseconds(nil), do: nil
  defp unix_microseconds(time), do: DateTime.to_unix(time, :microsecond)

  @scope %Spark.Dsl.Section{
    name: :outbound_attempt,
    schema: [
      record_signing_provenance: [
        type: {:in, [:off, :on]},
        default: :off,
        doc:
          "Injects nullable signing_key_refs, every native and host key reference actually used by an attempt. Migrate before enabling."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@scope],
    transformers: [
      AshHooks.OutboundAttempt.Transformers.AddAttemptFields,
      AshHooks.OutboundAttempt.Transformers.AddAttemptIdentity,
      AshHooks.OutboundAttempt.Transformers.AddAttemptActions
    ],
    verifiers: [AshHooks.Verifiers.InjectedAttributes, AshHooks.Verifiers.MultitenancyNoBypass]
end
