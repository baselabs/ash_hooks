# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Ingress do
  @moduledoc """
  The inbound pipeline driver: verify → ingest → claim → handle → mark,
  over a ledger resource carrying the `AshHooks.InboundDelivery` extension.

  `AshHooks.Plug` is the HTTP entry point. `ingest/4` is the lower-level sync
  entry point for custom transports and pipelines, called with the exact raw
  request body. Capture it pre-parser via `AshHooks.BodyReader`, or read it
  before any parser consumes it; parsed params cannot recover those bytes.
  Request context carries the
  signature, request headers, public request method/URI, scope, connection,
  and tenant. It does not accept or forward a request-controlled clock;
  replay-window verification uses the runtime system clock.

    * the ledger commits before handling. `payload_digest` binds a single
      delivery to the signed raw bytes and a member to its normalized signed
      projection. The default `payload_retention :ledger` persists the decoded
      payload for retries and reaping. With `payload_retention :none`, the event
      is handled from a verified request in memory. A redelivery must match
      the receipt's digest before it can claim that event;
    * receipt-only member handling begins after admission commits and shares
      the request deadline. Acknowledgment requires terminal handling of all
      members. Sender redelivery recovers incomplete receipt-only events.
      Signed confirmation controls keep their recovery metadata;
    * a verified body that cannot decode to a map or list is stored by
      `:record_malformed` once its event identity resolves, with placeholder
      payload `%{}`, status `:failed_permanent`, and error class
      `"malformed_payload"`. A provider identity callback that rejects the
      placeholder refuses the request before `:record_malformed` runs (with
      `ingress_tracking :on`, ingress attempts to record the refusal as a
      rejection row). A newly created malformed row is never claimed
      or handled. Its attempts and fencing token stay 0. With ledger
      retention a duplicate can still drive the surviving stored payload;
    * the unique index preserves one row per provider/event/scope identity.
      With the injected writable UUID key, the surviving key distinguishes
      `:created` from `:duplicate`. Custom generated keys use a pre-read;
      concurrent first arrivals may both be reported as `:created`, while
      the stored row and claim remain deduplicated;
    * a claim is a WHERE-gated update (`status == :received`, a
      retryable failure, or an expired lease) that bumps the monotonic
      fencing token, allowing redelivery to recover a stranded row;
    * marks are gated on the caller's token and an unexpired lease; a
      stale owner (superseded or expired) is rejected.

  Returns `{:ok, :created | :duplicate, delivery}`; the delivery's
  `status` carries the outcome (`:processed`, `:failed_retryable`,
  `:failed_permanent`, or retained `:superseded`). Returned retry and permanent
  failures are recorded. Verification and configuration failures do not run the
  handler. With `ingress_tracking :on`, ingress may attempt a rejection-row
  write before returning the error. Paused sources, unavailable custody keys,
  and unrecognized callback failures do not create rejection rows or increase
  the failed-verification count.

  The individual machine steps (`ingest_delivery/2`, `claim_delivery/3`,
  `mark_processed/4`, `mark_failed/6`, `renew/4`, `reap/2`) are public for
  composition and monitoring; a consumer-driven async pipeline (your own
  202-then-claim flow) and the reaper drive the same steps. Each accepts
  the tenancy options; the arities from before 1.2.0 (one fewer argument) keep
  working for single-tenant ledgers.

  Internal ledger operations use `authorize?: false`; callers must restrict
  access to these machine functions. Signature verification gates the sync
  ingest path. Your domain policies govern application read access to decoded
  provider payloads and signed-body digests. See the [security policy](SECURITY.md).
  The returned row can remain `:received` or `:claimed` when this call did not
  obtain ownership. Inspect its status before choosing an HTTP acknowledgment.
  Handler and claimed-receipt parser exceptions, exits, and throws are recorded as
  `:failed_retryable` with error class `"handler_crashed"`, using the current
  claim's fencing token. Both synchronous ingestion and reaping use this path.
  Any handler result outside `{:ok, value}` or a retry/permanent error triple,
  and any unexpected parser result, records `"invalid_handler_result"` as a
  retryable failure. Each recorded failure emits the ingress failure event;
  a stale owner reloads without recording or emitting a failure.

  Routes that declare `replay_protection :durable_identity` verify the signed
  body before reading or reserving its replay identity. Terminal duplicates
  return their existing receipt. Payload retention uses
  `compact_replay_receipts/2` and the replay identity remains reserved after
  compaction.

  Signed-timestamp routes authenticate the send time and apply the same
  freshness policy to initial deliveries and retries. Prune preserves their
  receipt identity through the route's declared retention interval.
  """

  require Ash.Query

  alias Ash.Resource.Info, as: ResourceInfo

  alias AshHooks.{
    ConfirmationPolicy,
    Custody,
    Errors,
    InboundSource,
    Info,
    Phase,
    PrimaryKey,
    Provider,
    RemoteKeyProfile,
    Tenancy,
    VerificationKeys
  }

  alias AshHooks.Errors.Invalid.{
    InvalidSignature,
    MalformedPayload,
    NoWebhookSecret,
    StaleTimestamp,
    UnknownSource
  }

  alias AshHooks.Errors.Unknown.{ReplayStoreUnavailable, UnknownError}

  alias AshHooks.Inbound.{
    BindingEvidence,
    MemberDelivery,
    ResolvedSource,
    RouteBinding,
    VerifiedRouting
  }

  alias AshHooks.InboundDelivery.Changes.SignedTimestampRetention
  alias AshHooks.InboundSource.VerifiedEnrollment
  alias AshHooks.Ingress.BatchResult
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.Provider.{DeliveryContext, SignedTimestamp, VerifiedFacts}
  alias AshHooks.VerificationKeys.{FieldSignature, StrictJson}
  alias AshHooks.VerificationKeys.Source, as: RemoteSource
  alias Spark.Dsl.Extension

  @typedoc """
  The request context. `:signature` is the signature header value for
  providers whose `signature_source/0` is `:header` (the default); `:headers`
  carries the request headers, preferably as the ordered `{name, value}` list
  Plug provides in `conn.req_headers`, or as a map; `:method` and `:request_uri`
  must reproduce the public request values covered by the provider signature;
  `:scope` carries values for the ledger's declared `scope_identity` slots;
  `:connection` is the per-connection provider's secret source argument; and
  `:tenant` is required on multitenant ledgers. Ingress constructs the
  provider verification context from these known keys and never forwards an
  input `:now_ms` clock override. Optional `:host_context` is passed only to
  verification, without persistence or inspection. The provider remains
  responsible for binding any upstream proof to this body, tenant and source.
  A trusted host may provide `:actor` for a durable replay route's ledger
  read and admission actions.
  """
  @type ctx :: %{
          optional(:signature) => String.t(),
          optional(:headers) =>
            [{String.t(), String.t()}] | %{optional(String.t()) => String.t()},
          optional(:method) => String.t() | nil,
          optional(:request_uri) => String.t() | nil,
          optional(:connection) => term(),
          optional(:host_context) => term(),
          optional(:route_binding) => RouteBinding.t(),
          optional(:actor) => term(),
          optional(:scope) => %{optional(atom() | String.t()) => term()},
          optional(:tenant) => term()
        }

  @lease_default_seconds 30
  @reap_page_size 100
  @prune_default_batch_size 100
  @prune_max_batch_size 1_000

  @doc "Builds the legacy provider-identity adoption audit without writing rows."
  @spec plan_legacy_identity_adoption(module(), atom(), keyword()) ::
          {:ok, AshHooks.InboundDelivery.LegacyAdoption.plan()} | {:error, term()}
  defdelegate plan_legacy_identity_adoption(resource, name, opts \\ []),
    to: AshHooks.InboundDelivery.LegacyAdoption,
    as: :plan

  @doc "Applies one reviewed, quiesced provider-identity adoption partition."
  @spec adopt_legacy_identity(module(), atom(), keyword()) ::
          {:ok, AshHooks.InboundDelivery.LegacyAdoption.plan()} | {:error, term()}
  defdelegate adopt_legacy_identity(resource, name, opts \\ []),
    to: AshHooks.InboundDelivery.LegacyAdoption,
    as: :apply

  # ────────────────────────── sync pipeline ──────────────────────────

  @typedoc "Filters, pagination, and Ash read options for inbound delivery history."
  @type list_options :: [
          source: atom(),
          status: [atom()],
          event_type: String.t(),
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
  Lists inbound deliveries by filter with keyset pagination (newest
  first), providing the inbound delivery log.

  Options: `:source` (the inbound declaration's name, e.g. `:orders`),
  `:status` (a list of `AshHooks.InboundDelivery.statuses/0`),
  `:event_type`, `:from` / `:to` (`DateTime` bounds on `inserted_at`),
  `:limit` (positive requested page size, default 50), `:after` (the previous
  page's cursor), and `:tenant`. The resource needs `timestamps()`.

  `:actor`, `:scope`, `:context`, and `:tracer` supply Ash read context.
  `:action` names an Ash read action. Omit it or pass `nil` for the primary read.
  `:authorize?` overrides the Ash domain's default. Invalid read options return
  `{:error, %Spark.Options.ValidationError{}}`. Unknown actions or actions of
  the wrong kind return Ash errors.

  Returns `{:ok, %{records:, next_cursor:}}`.
  The read action must enable keyset pagination. Ash caps the requested size
  at the action's `max_page_size` (default 250). A full page's cursor comes from
  its last returned row. Pass it unchanged as `:after` with the same query.
  A policy refusal returns the Ash forbidden error.
  """
  @spec list(module(), list_options()) ::
          {:ok, %{records: [struct()], next_cursor: binary() | nil}} | {:error, term()}
  def list(resource, opts \\ []) do
    alias AshHooks.Keyset

    with {:ok, opts} <- Phase.validate_read_options(opts),
         {:ok, tenant} <- Phase.read_tenant(resource, opts),
         :ok <- require_list_columns(resource) do
      resource
      |> Ash.Query.new()
      |> list_filters(opts)
      |> Keyset.read_page(opts, :inserted_at, tenant)
    end
  end

  defp require_list_columns(resource) do
    if Ash.Resource.Info.attribute(resource, :inserted_at) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           inspect(resource) <>
             " has no :inserted_at; add `timestamps()` to its attributes " <>
             "(and the columns to its migration) to use the list queries"
       )}
    end
  end

  defp list_filters(query, opts) do
    query
    |> ingress_eq(:provider, opts[:source])
    |> ingress_eq(:external_event_type, opts[:event_type])
    |> ingress_status(opts[:status])
    |> ingress_time_range(opts[:from], opts[:to])
  end

  defp ingress_eq(query, _field, nil), do: query

  defp ingress_eq(query, field, value) do
    require Ash.Expr
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref == ^value)
    Ash.Query.filter(query, ^expression)
  end

  defp ingress_status(query, nil), do: query

  defp ingress_status(query, statuses) when is_list(statuses) do
    require Ash.Expr
    ref = Ash.Expr.ref(:status)
    expression = Ash.Expr.expr(^ref in ^statuses)
    Ash.Query.filter(query, ^expression)
  end

  defp ingress_time_range(query, nil, nil), do: query

  defp ingress_time_range(query, from, to) do
    require Ash.Expr
    time = Ash.Expr.ref(:inserted_at)

    lower = if from, do: Ash.Expr.expr(^time >= ^from)
    upper = if to, do: Ash.Expr.expr(^time <= ^to)

    expression =
      case {lower, upper} do
        {one, nil} -> one
        {nil, one} -> one
        {lower, upper} -> Ash.Expr.expr(^lower and ^upper)
      end

    Ash.Query.filter(query, ^expression)
  end

  @doc """
  Counts observations in the inbound ledger. The `:from` and `:to` bounds
  are inclusive on `inserted_at` and default to the last 24 hours. Use
  `:source` to filter by inbound declaration name. Multitenant ledgers
  require a tenant, supplied through `:tenant` or `:scope`.

  Counts use the rows admitted by the selected Ash read action and its
  policies. Pass `:actor`, `:scope`, `:context`, and `:tracer` for Ash read
  context. Omit `:action` or pass `nil` for the primary read. A boolean
  `:authorize?` overrides the Ash domain's default when permitted.

  Invalid read options return `{:error, %Spark.Options.ValidationError{}}`.
  Action, authorization, and storage failures return Ash errors.

  <!-- not-run: These sample counts require a host ledger with stored receipts and a selected time range. -->

      {:ok,
       %{received: 120, processed: 100, duplicates: 18, failed_verification: 2, handler_failures: 3}} =
        AshHooks.Ingress.counts(MyApp.Ledger, from: an_hour_ago, scope: reader_scope)

  `received` counts the window's accepted rows (rejection rows are excluded
  because a refused request was never received); `processed` and
  `handler_failures` (`:failed_retryable` + `:failed_permanent`) come off
  the statuses. `duplicates` and `failed_verification` require
  `ingress_tracking :on` on the ledger (the `duplicates` counter column
  and the payload-less `:failed_verification` rejection rows); without
  them both report 0. Paused sources, unavailable custody keys, and
  unrecognized callback failures are excluded from rejection rows and their count.
  Window counts run as data-layer count and sum aggregates, without loading
  ledger rows or payloads into application memory. Zero counts mean the read
  succeeded and found no matching observations.
  """
  @spec counts(module(), keyword()) ::
          {:ok,
           %{
             received: non_neg_integer(),
             processed: non_neg_integer(),
             duplicates: non_neg_integer(),
             failed_verification: non_neg_integer(),
             handler_failures: non_neg_integer()
           }}
          | {:error, term()}
  def counts(resource, opts \\ []) do
    with {:ok, opts} <- Phase.validate_read_options(opts),
         {:ok, tenant} <- Phase.read_tenant(resource, opts),
         :ok <- require_timestamps(resource),
         {:ok, counts} <- window_counts(resource, opts, tenant) do
      {:ok, Map.merge(%{duplicates: 0, failed_verification: 0}, counts)}
    end
  end

  defp require_timestamps(resource) do
    if Ash.Resource.Info.attribute(resource, :inserted_at) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           inspect(resource) <>
             " has no :inserted_at; add `timestamps()` to its attributes " <>
             "(and the columns to its migration) to use the window counts"
       )}
    end
  end

  defp window_counts(resource, opts, tenant) do
    now = Keyword.get(opts, :now, DateTime.utc_now()) |> DateTime.truncate(:microsecond)

    from = Keyword.get(opts, :from) || DateTime.add(now, -86_400, :second)
    to = Keyword.get(opts, :to) || now

    query =
      resource
      |> Ash.Query.filter(inserted_at >= ^from and inserted_at <= ^to)
      |> then(fn query ->
        if opts[:source], do: ingress_eq(query, :provider, opts[:source]), else: query
      end)

    case Ash.Helpers.get_action(resource, opts, :read) do
      {:ok, action} ->
        read_opts = opts |> Phase.read_options(tenant) |> Keyword.put(:action, action.name)
        Phase.run(query, tenant, &Ash.aggregate(&1, count_aggregates(resource), read_opts))

      {:error, error} ->
        {:error, Ash.Error.to_error_class(error)}
    end
  rescue
    error -> {:error, Ash.Error.to_error_class(error)}
  end

  defp count_aggregates(resource) do
    counts = [
      {:received, :count, query: [filter: [status: [not_eq: :failed_verification]]]},
      {:processed, :count, query: [filter: [status: :processed]]},
      {:handler_failures, :count,
       query: [filter: [status: [in: [:failed_retryable, :failed_permanent]]]]}
    ]

    if Extension.get_opt(resource, [:inbound_delivery], :ingress_tracking, :off) == :on do
      [
        {:failed_verification, :count, query: [filter: [status: :failed_verification]]},
        {:duplicates, :sum, field: :duplicates, default: 0}
        | counts
      ]
    else
      counts
    end
  end

  @doc """
  Drives one inbound delivery through the full sync pipeline. The tenant
  rides the ctx (`ctx[:tenant]`) and threads every ledger call; the
  dedup identity, the claim fence, and every mark are per-tenant.
  """
  @spec ingest(module(), atom(), binary() | nil, ctx()) ::
          {:ok, :created | :duplicate, struct()} | {:error, term()}
  def ingest(resource, name, raw_body, ctx),
    do: ingest(resource, name, raw_body, ctx, nil, System.monotonic_time())

  @doc """
  Verifies an opted-in member envelope and admits each canonical source group
  independently, within the declaration's total admission budget. Captured
  bytes, trusted route binding, and a scoped system actor enter through the
  same context as verified single ingress. Schedule `reap/2` for ledger
  retention. Receipt-only members run after commit within the same deadline.
  The result requires redelivery while any member is still non-terminal.
  """
  @spec ingest_batch(module(), atom(), binary() | nil, ctx()) :: BatchResult.outcome()
  def ingest_batch(resource, name, raw_body, ctx),
    do: ingest_batch(resource, name, raw_body, ctx, System.monotonic_time())

  @doc false
  def ingest_batch(resource, name, raw_body, ctx, started) do
    with {:ok, %{delivery: {:members, _}} = inbound} <- fetch_inbound(resource, name),
         :ok <- VerificationKeys.outside_transaction(resource, inbound.source_record),
         deadline = MemberDelivery.deadline(inbound, started),
         :ok <- VerificationKeys.remaining(deadline) do
      ctx = Map.put(ctx, :json_decoder, inbound_decoder(inbound, ledger_decoder(resource)))

      request = %{
        resource: resource,
        inbound: inbound,
        body: raw_body,
        context: ctx,
        started: started
      }

      MemberDelivery.run([resource, inbound.source_record], deadline, fn progress ->
        admit_batch(request, deadline, progress)
      end)
    else
      {:ok, _single} -> {:error, UnknownSource.exception([])}
      {:error, reason} -> {:error, Errors.from_reason(reason, provider: name)}
    end
  end

  defp admit_batch(request, deadline, progress) do
    %{inbound: inbound, body: body} = request

    with {:ok, route} <- verified_route(request),
         {:ok, decoded} <- decode_binding_body(request),
         {:ok, input, kind} <- MemberDelivery.input(inbound, decoded),
         {:ok, _source, verification} <- verify_authority(request, route),
         {facts, signed_at_ms} = verification_projection(verification),
         {:ok, members} <- MemberDelivery.project(inbound, decoded, {input, kind}, facts, route) do
      emit_verify(inbound.name, :ok, nil, request.started)

      request =
        Map.merge(request, %{deadline: deadline, signed_at_ms: signed_at_ms, route: route})

      admit_member_groups(request, members, :crypto.hash(:sha256, body), progress)
    else
      {:error, reason} ->
        emit_verify(inbound.name, :invalid, verify_error_class(reason), request.started)
        {:error, Errors.from_reason(reason, provider: inbound.name)}
    end
  end

  defp admit_member_groups(request, members, body_sha256, progress) do
    count = length(members)
    result = %BatchResult{}
    progress.(result, count)

    {groups, result, pending} =
      members
      |> Enum.group_by(& &1.projection.subject)
      |> Enum.sort_by(fn {subject, _} -> subject.id end)
      |> Enum.reduce({%{}, result, count}, fn {subject, candidates}, acc ->
        resolved = resolve_member_source(request, subject)
        {groups, result, pending} = route_members(resolved, acc, request, candidates, body_sha256)
        progress.(result, pending)
        {groups, result, pending}
      end)

    {result, 0} =
      groups
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({result, pending}, fn {_key, group}, {result, pending} ->
        {result, work} = persist_member_group(request, group, result)
        pending = pending - length(group.members)
        progress.(result, pending + length(work))

        :telemetry.execute(
          [:ash_hooks, :ingress, :batch_group],
          %{members: length(group.members)},
          %{}
        )

        result = handle_admitted_members(request, Enum.reverse(work), result, pending, progress)
        {result, pending}
      end)

    {:ok, result}
  end

  defp handle_admitted_members(_request, [], result, _pending, _progress), do: result

  defp handle_admitted_members(request, [item | rest], result, pending, progress) do
    {member, delivery, ref, outcome} = item

    env = %{
      inbound: request.inbound,
      tenant: ref.tenant,
      provider_alias: ref.provider_alias,
      payload: member.payload,
      digest: member.digest,
      verified_facts: member.projection.facts
    }

    result =
      with :ok <- VerificationKeys.remaining(request.deadline),
           {:ok, _, %{status: status}} when status in [:processed, :failed_permanent] <-
             drive(request.resource, env, delivery, outcome == :admitted) do
        result
      else
        _ -> BatchResult.add(result, :dependency_unavailable, 1)
      end

    progress.(result, pending + length(rest))
    handle_admitted_members(request, rest, result, pending, progress)
  end

  defp resolve_member_source(
         %{resource: resource, inbound: inbound, route: route} = request,
         subject
       ) do
    with :ok <- VerificationKeys.remaining(request.deadline),
         {:ok, ref} <- VerifiedRouting.resolve_subject(inbound, subject, route),
         {:ok, ref} <- constrain_enrollment(resource, inbound, route, ref),
         {:ok, canonical_tenant} <- cast_tenant(resource, ref.tenant),
         :ok <- VerificationKeys.remaining(request.deadline),
         {:ok, row} <-
           VerifiedEnrollment.read_member(
             resource,
             inbound,
             ref,
             subject,
             request.context[:actor],
             MemberDelivery.remaining(request.deadline)
           ) do
      {:ok, {canonical_tenant, PrimaryKey.map(row)}, ref, row}
    end
  end

  defp route_members({:ok, key, ref, row}, acc, request, members, digest) do
    Enum.reduce(members, acc, fn member, {groups, result, pending} ->
      case member_destination(request, ref, row, member.projection, digest) do
        :ok ->
          group = %{ref: ref, row: row, members: [member]}
          groups = Map.update(groups, key, group, &%{&1 | members: [member | &1.members]})
          {groups, result, pending}

        {:error, reason} ->
          {groups, BatchResult.add(result, member_error(reason), 1), pending - 1}
      end
    end)
  end

  defp route_members({:error, reason}, {groups, result, pending}, _request, members, _digest) do
    count = length(members)
    {groups, BatchResult.add(result, member_error(reason), count), pending - count}
  end

  defp member_destination(request, ref, row, projection, digest) do
    evidence = %BindingEvidence{
      subject: projection.subject,
      topic: projection.topic,
      body_sha256: digest
    }

    with :ok <- match_topic(request.route.topic, evidence.topic),
         true <- evidence.topic == row.verified_topic do
      assert_enrollment(request.resource, request.inbound, request.route, ref, evidence)
    else
      _ -> {:error, :unknown_source}
    end
  end

  defp persist_member_group(request, %{ref: ref, row: row, members: members}, result) do
    outcome =
      with :ok <- VerificationKeys.remaining(request.deadline) do
        VerifiedEnrollment.persist_members(
          request.resource,
          row,
          ref.tenant,
          request.context[:actor],
          MemberDelivery.remaining(request.deadline),
          fn -> admit_fresh_members(request, ref, members) end
        )
      end

    case outcome do
      {:ok, counts, work} ->
        result =
          result
          |> BatchResult.add(:admitted, counts.admitted)
          |> BatchResult.add(:duplicates, counts.duplicates)

        {result, work}

      {:error, reason} ->
        {BatchResult.add(result, member_error(reason), length(members)), []}
    end
  end

  defp admit_fresh_members(request, ref, members) do
    with :ok <- member_freshness(request), do: insert_members(request, ref, members)
  end

  defp member_freshness(%{inbound: %{replay_protection: :durable_identity}}), do: :ok

  defp member_freshness(request) do
    case signed_timestamp_fresh(request.signed_at_ms, request.inbound.replay_protection) do
      :ok -> :ok
      {:error, reason} -> {:error, Errors.from_reason(reason, provider: request.inbound.name)}
    end
  end

  defp member_error(:unknown_source), do: :unknown_source
  defp member_error(%UnknownSource{}), do: :unknown_source
  defp member_error(%StaleTimestamp{}), do: :stale_timestamp
  defp member_error(:invalid_signature), do: :malformed_payload
  defp member_error(_reason), do: :dependency_unavailable

  defp insert_members(request, ref, members) do
    members
    |> Enum.sort_by(& &1.digest)
    |> Enum.reduce_while({:ok, %BatchResult{}, []}, fn member, {:ok, counts, work} ->
      case insert_member(request, ref, member) do
        {:ok, outcome, row} ->
          work = receipt_work(request.inbound, {member, row, ref, outcome}, work)
          {:cont, {:ok, BatchResult.add(counts, outcome, 1), work}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Receipt-only members are handled after their group commits; a terminal
  # survivor needs no handling.
  defp receipt_work(%{payload_retention: :none}, {_member, row, _ref, _outcome} = item, work)
       when row.status not in [:processed, :failed_permanent],
       do: [item | work]

  defp receipt_work(_inbound, _item, work), do: work

  # The no-touch unique upsert returns the surviving row on conflict, so the
  # outcome comes from the same evidence as single deliveries: a supplied ID
  # compared with the survivor, or an identity read under the group's held
  # enrollment guard.
  defp insert_member(request, ref, member) do
    with :ok <- VerificationKeys.remaining(request.deadline) do
      input = member_input(request.inbound, ref, member)

      if AshHooks.Info.writable_id?(request.resource) and
           Ash.Resource.Info.primary_key(request.resource) == [:id] do
        create_member_with_id(request, ref, input)
      else
        create_member_after_read(request, ref, input)
      end
    end
  end

  defp create_member_with_id(request, ref, input) do
    id = Ash.UUID.generate()

    case create_member(request, ref, Map.put(input, :id, id)) do
      {:ok, %{id: ^id} = row} -> {:ok, :admitted, row}
      {:ok, survivor} -> {:ok, :duplicates, survivor}
      {:error, _} = error -> error
    end
  end

  defp create_member_after_read(request, ref, input) do
    with {:ok, found} <- read_member(request, ref, input) do
      if is_nil(found),
        do: member_created(create_member(request, ref, input)),
        else: {:ok, :duplicates, found}
    end
  end

  defp member_created({:ok, row}), do: {:ok, :admitted, row}
  defp member_created({:error, _} = error), do: error

  defp read_member(request, ref, input) do
    request.resource
    |> Ash.Query.do_filter(
      [provider: input.provider, external_event_id: input.external_event_id] ++
        Map.to_list(ref.scope)
    )
    |> Ash.read_one(member_access(request, ref))
  end

  defp create_member(request, ref, input) do
    options = [
      action: member_action(request.inbound.replay_protection),
      touch_update_defaults?: false
    ]

    Ash.create(request.resource, input, options ++ member_access(request, ref))
  end

  defp member_access(request, ref) do
    [
      actor: request.context[:actor],
      authorize?: true,
      tenant: ref.tenant,
      context: Phase.context(request.resource),
      timeout: MemberDelivery.remaining(request.deadline)
    ]
  end

  defp member_action(:durable_identity), do: :ingest_protected_member
  defp member_action(_signed_timestamp), do: :ingest_member

  defp member_input(inbound, ref, member) do
    context = %DeliveryContext{
      tenant: ref.tenant,
      source: inbound.name,
      scope: ref.scope,
      provider_alias: ref.provider_alias,
      verified_facts: member.projection.facts
    }

    {payload, facts} = retained_event(inbound, member.payload, member.projection.facts)

    input =
      Map.merge(ref.scope, %{
        provider: inbound.name,
        provider_alias: ref.provider_alias,
        external_event_id: MemberDelivery.identity(ref.id, member.digest),
        external_event_type: receipt_event_type(inbound.provider, member.payload, context),
        payload: payload,
        payload_digest: member.digest
      })

    if facts, do: Map.put(input, :verified_facts, facts), else: input
  end

  @doc false
  def ingest_with_source(resource, name, raw_body, ctx, started \\ System.monotonic_time()) do
    case Info.inbound(resource, name) do
      %{source_resolution: {:verified, _}, provider: provider} ->
        {provider, ingest(resource, name, raw_body, ctx, nil, started)}

      _ ->
        case resolve_source(resource, name, Map.to_list(ctx)) do
          {:ok, source} = resolution ->
            {source.provider, ingest(resource, name, raw_body, ctx, resolution, started)}

          {:error, _} = error ->
            {nil, error}
        end
    end
  end

  defp ingest(resource, name, raw_body, ctx, resolution, started) do
    with :ok <- preflight_single_transaction(resource, name),
         {:ok, ctx} <- preflight_tenant(resource, name, ctx),
         {:ok, env} <- resolve_and_verify(resource, name, raw_body, ctx, resolution, started),
         {:ok, created?, delivery} <- admit_verified(resource, env) do
      drive(resource, env, delivery, created?)
    end
  end

  defp preflight_single_transaction(resource, name) do
    case Info.inbound(resource, name) do
      %{payload_retention: :none, source_record: source} ->
        with {:error, reason} <- VerificationKeys.outside_transaction(resource, source) do
          {:error, Errors.from_reason(reason, provider: name)}
        end

      _ ->
        :ok
    end
  end

  defp preflight_tenant(resource, name, ctx) do
    case Info.inbound(resource, name) do
      %{source_resolution: {:verified, _}} ->
        {:ok, ctx}

      _ ->
        with {:ok, tenant} <- Tenancy.resolve([resource], ctx[:tenant]),
             do: {:ok, Map.put(ctx, :tenant, tenant)}
    end
  end

  # the verify event wraps resolution + signature verification; the
  # reason is the fixed error class atom, never the raw error payload.
  defp resolve_and_verify(resource, name, raw_body, ctx, resolution, started) do
    case resolve(resource, name, raw_body, ctx, resolution, started) do
      {:ok, _env} = ok ->
        emit_verify(name, :ok, nil, started)
        ok

      {:error, reason} ->
        emit_verify(name, :invalid, verify_error_class(reason), started)

        unless protected_declaration?(resource, name) do
          record_rejection(resource, name, raw_body, ctx, reason)
        end

        {:error, reason}
    end
  end

  # a paused source is an operator state, not a failed verification; the
  # verify telemetry keeps its honest label and no rejection row records
  defp verify_error_class(:source_paused), do: :source_paused
  defp verify_error_class(error), do: error_class(error)

  # The failed-verification rejection row (ingress_tracking :on): the
  # digest identity (repeated bad deliveries dedup), a CONSTANT payload
  # marker (never the unverified request bytes) and the count surface
  # behind counts/2. Failures here never change the refusal outcome.
  defp record_rejection(_resource, _name, _raw_body, _ctx, :source_paused), do: :ok

  defp record_rejection(_resource, _name, _raw_body, _ctx, %module{})
       when module in [AshHooks.Errors.Unknown.KeyUnavailable, UnknownError], do: :ok

  defp record_rejection(resource, name, raw_body, ctx, _reason) do
    if Ash.Resource.Info.action(resource, :record_rejection) do
      input =
        %{
          provider: name,
          external_event_id: "verify:" <> content_digest(raw_body || ""),
          external_event_type: nil,
          payload: Jason.encode!(%{"rejected" => true}),
          payload_digest: content_digest(raw_body || "")
        }
        |> Map.merge(receipt_scope(resource, Map.new(ctx[:scope] || %{})))

      _ =
        AshHooks.Phase.run(
          resource,
          ctx[:tenant],
          &Ash.create(&1.resource, input,
            context: AshHooks.Phase.context(resource),
            action: :record_rejection,
            authorize?: false,
            tenant: ctx[:tenant]
          )
        )
    end

    :ok
  end

  defp emit_verify(source, outcome, reason, started) do
    :telemetry.execute(
      [:ash_hooks, :ingress, :verify],
      %{
        duration_ms:
          System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
      },
      %{source: source, outcome: outcome, reason: reason}
    )
  end

  for {module, token} <- [
        {AshHooks.Errors.Invalid.InvalidSignature, :invalid_signature},
        {AshHooks.Errors.Invalid.NoWebhookSecret, :no_webhook_secret},
        {AshHooks.Errors.Invalid.StaleTimestamp, :stale_timestamp},
        {AshHooks.Errors.Invalid.UnknownEventType, :unknown_event_type},
        {AshHooks.Errors.Invalid.MalformedPayload, :malformed_payload},
        {AshHooks.Errors.Invalid.UnknownSource, :unknown_source},
        {AshHooks.Errors.Invalid.KeyKindMismatch, :key_kind_mismatch},
        {AshHooks.Errors.Invalid.UnknownKey, :unknown_key},
        {AshHooks.Errors.Unknown.KeyUnavailable, :key_unavailable},
        {ReplayStoreUnavailable, :dependency_unavailable}
      ] do
    defp error_class(%unquote(module){}), do: unquote(token)
  end

  defp error_class(_), do: :unknown_error

  # The duplicate counter (ingress_tracking :on): bumped on every
  # duplicate ingest through the gated machine action; failures never
  # change the duplicate outcome
  defp count_duplicate(resource, delivery, tenant) do
    if Ash.Resource.Info.action(resource, :count_duplicate) do
      _ =
        AshHooks.Phase.bulk(
          resource
          |> Ash.Query.do_filter(AshHooks.PrimaryKey.filter(delivery)),
          tenant,
          &Ash.bulk_update(&1, :count_duplicate, %{},
            authorize?: false,
            return_records?: false,
            return_errors?: false,
            strategy: [:atomic],
            tenant: tenant
          )
        )

      :ok
    end
  end

  @doc """
  Persists the signed-body digest and, with ledger retention, the decoded
  payload before handling via the no-touch unique upsert. Returns
  `{:ok, created?, row}` or `{:error, reason}`.
  For a writable `:id` primary key, compares the surviving ID with a fresh
  client-generated ID. Other primary keys use a preliminary identity read;
  concurrent inserts or rows hidden by a read filter can be reported as created
  even when the database upsert deduplicates them. The env carries the resolved
  tenant (`env[:tenant]`). `env[:decode_result]` is `:ok` for decoded payloads
  (the default when omitted), or `{:error, :malformed_payload}` to record a
  terminal malformed row via `:record_malformed`. Both actions preserve the
  surviving row on conflict and share duplicate classification and telemetry.
  Signed-timestamp, durable and retired declarations require the verified ingress entry point.
  """
  @spec ingest_delivery(module(), map()) :: {:ok, boolean(), struct()} | {:error, term()}
  def ingest_delivery(resource, env) do
    with {:ok, tenant} <- Tenancy.resolve([resource], env[:tenant]) do
      if protected_declaration?(resource, env[:name]) do
        {:error, :protected_admission_required}
      else
        ingest_delivery!(resource, Map.delete(env, :replay_protection), tenant)
      end
    end
  end

  defp admit_verified(resource, %{verified_record: %_{} = row} = env) do
    VerifiedEnrollment.persist(resource, row, env.tenant, env.actor, fn ->
      persist_verified(resource, env)
    end)
  end

  defp admit_verified(resource, %{remote_record: %_{} = row} = env) do
    RemoteSource.persist(resource, row, env.tenant, env.actor, fn ->
      persist_verified(resource, env)
    end)
  end

  defp admit_verified(resource, %{local_record: {%_{} = row, key}} = env) do
    InboundSource.persist_verified(row, key, env.tenant, fn ->
      persist_verified(resource, env)
    end)
  end

  defp admit_verified(resource, env), do: persist_verified(resource, env)

  defp persist_verified(resource, %{replay_protection: :durable_identity} = env) do
    case replay_storage(fn -> fetch_ingested(resource, env, env.tenant) end) do
      {:ok, delivery} ->
        classify_and_emit(env, false, delivery)

      :missing ->
        decoded = if Map.has_key?(env, :payload), do: env, else: decode_verified(env)
        replay_storage(fn -> ingest_delivery!(resource, decoded, env.tenant) end)

      {:error, _error} = error ->
        error
    end
  end

  defp persist_verified(resource, %{replay_protection: {:signed_timestamp, _, _, _}} = env) do
    time = VerificationKeys.verification_time(env.field_profile)

    case signed_timestamp_fresh(env.signed_at_ms, env.replay_protection, time) do
      :ok -> persist_signed_receipt(resource, env)
      {:error, reason} -> {:error, Errors.from_reason(reason, provider: env.name)}
    end
  end

  defp persist_verified(resource, %{verified_record: %_{}} = env),
    do: replay_storage(fn -> ingest_delivery!(resource, env, env.tenant) end)

  defp persist_verified(resource, env), do: ingest_delivery(resource, env)

  defp persist_signed_receipt(resource, %{confirmation: {policy, control}} = env) do
    replay_storage(
      fn ->
        ConfirmationPolicy.admit(policy, resource, env.tenant, fn ->
          admit_signed_control(resource, policy, control, env)
        end)
      end,
      &confirmation_store_error/1
    )
  end

  defp persist_signed_receipt(resource, env), do: ingest_delivery!(resource, env, env.tenant)

  defp admit_signed_control(resource, policy, control, env) do
    with {:ok, created?, row} <- ingest_delivery!(resource, env, env.tenant),
         :ok <- stage_confirmation(policy, control, created?, row, env) do
      {:ok, created?, row}
    end
  end

  defp stage_confirmation(policy, control, true, row, env) do
    ConfirmationPolicy.stage(
      policy,
      row.payload["TopicArn"],
      row.payload["confirmation_reference"],
      control.fields["Token"],
      env.tenant,
      env.actor
    )
  end

  defp stage_confirmation(_policy, _token, _created?, _row, _env), do: :ok

  defp protected_declaration?(resource, name) do
    case receipt_declaration(resource, name) do
      nil -> false
      inbound -> protected_inbound?(inbound)
    end
  end

  defp receipt_declaration(resource, name) when is_binary(name) do
    Enum.find(Info.webhooks(resource), fn declaration ->
      is_struct(declaration, AshHooks.Inbound) and Atom.to_string(declaration.name) == name
    end)
  end

  defp receipt_declaration(resource, name), do: Info.inbound(resource, name)

  defp protected_inbound?(inbound) do
    inbound.replay_protection != :legacy or inbound.source_resolution != :route or
      inbound.event_context == :verified_facts
  end

  defp replay_storage(operation, on_error \\ &replay_store_error/1) do
    case operation.() do
      {:error, reason} -> on_error.(reason)
      result -> result
    end
  rescue
    error in [Ash.Error.Unknown, DBConnection.ConnectionError, Exqlite.Error, Postgrex.Error] ->
      replay_store_error(error)
  end

  defp confirmation_store_error(:unknown_source), do: {:error, UnknownSource.exception([])}
  defp confirmation_store_error(reason), do: replay_store_error(reason)

  defp replay_store_error(_reason), do: {:error, ReplayStoreUnavailable.exception([])}

  defp ingest_delivery!(resource, env, tenant) do
    inbound = receipt_declaration(resource, env.name)

    {payload, facts} =
      if control_receipt?(resource, inbound, env.external_event_id) do
        {env.payload, env[:verified_facts]}
      else
        retained_event(inbound, env.payload, env[:verified_facts])
      end

    input =
      %{
        provider: env.name,
        external_event_id: env.external_event_id,
        external_event_type: env.type_string,
        payload: payload,
        payload_digest: env.digest
      }
      |> Map.merge(receipt_scope(resource, env.scope))

    input =
      if record_provider_alias?(resource),
        do: Map.put(input, :provider_alias, env[:provider_alias]),
        else: input

    input =
      if Extension.get_opt(resource, [:inbound_delivery], :record_verified_facts, :off) == :on,
        do: Map.put(input, :verified_facts, facts),
        else: input

    cond do
      AshHooks.Info.writable_id?(resource) and Ash.Resource.Info.primary_key(resource) == [:id] ->
        ingest_with_supplied_id(resource, input, env, tenant)

      env[:replay_protection] == :durable_identity ->
        pre_read_create(resource, input, env, tenant)

      true ->
        # Custom/generated keys use a preliminary identity read for the
        # created/duplicate label. The upsert and claim still fence races.
        ingest_with_pre_read(resource, input, env, tenant)
    end
  end

  defp retained_event(%{payload_retention: :none}, _payload, _facts), do: {%{}, nil}
  defp retained_event(_inbound, payload, facts), do: {payload, facts}

  defp receipt_scope(resource, scope) do
    if retain_replay_identities?(resource) do
      slots = AshHooks.InboundDelivery.Info.inbound_delivery_scope_identity!(resource)
      Map.take(scope, Enum.flat_map(slots, &[&1, Atom.to_string(&1)]))
    else
      scope
    end
  end

  defp ingest_with_supplied_id(resource, input, env, tenant) do
    id = Ash.UUID.generate()
    input = Map.put(input, :id, id)

    AshHooks.Contention.run(fn ->
      case AshHooks.Phase.run(
             resource,
             tenant,
             &Ash.create(&1.resource, input, ingest_options(resource, env, tenant))
           ) do
        {:ok, delivery} ->
          classify_ingest(env, delivery.id == id, delivery)

        {:error, error} ->
          {:error, error}
      end
    end)
  end

  defp ingest_with_pre_read(resource, input, env, tenant) do
    case fetch_ingested(resource, env, tenant) do
      {:ok, delivery} -> classify_ingest(env, false, delivery)
      :missing -> pre_read_create(resource, input, env, tenant)
      {:error, error} -> {:error, error}
    end
  end

  defp pre_read_create(resource, input, env, tenant) do
    AshHooks.Contention.run(fn ->
      AshHooks.Phase.run(
        resource,
        tenant,
        &Ash.create(&1.resource, input, ingest_options(resource, env, tenant))
      )
    end)
    |> case do
      {:ok, delivery} -> classify_ingest(env, true, delivery)
      {:error, error} -> {:error, error}
    end
  end

  defp ingest_options(resource, env, tenant) do
    [context: Phase.context(resource), action: ingest_action(env)] ++ ingest_access(env, tenant)
  end

  defp ingest_access(%{replay_protection: :durable_identity} = env, tenant),
    do: [authorize?: true, actor: env.actor, tenant: tenant]

  defp ingest_access(%{verified_record: %_{}} = env, tenant),
    do: [authorize?: true, actor: env.actor, tenant: tenant]

  defp ingest_access(%{remote_identity: id} = env, tenant) when is_binary(id),
    do: [authorize?: true, actor: env.actor, tenant: tenant]

  defp ingest_access(_env, tenant), do: [authorize?: false, tenant: tenant]

  defp ingest_action(%{
         replay_protection: :durable_identity,
         decode_result: {:error, :malformed_payload}
       }),
       do: :record_protected_malformed

  defp ingest_action(%{replay_protection: :durable_identity}), do: :ingest_protected
  defp ingest_action(%{decode_result: {:error, :malformed_payload}}), do: :record_malformed
  defp ingest_action(_env), do: :ingest

  # the pre-read matches the FULL unique_ingest identity in SQL (provider
  # + external_event_id + every scope slot): filtering the scope in
  # memory would read every sibling scope's row for the same external id
  # into the process; scope slots exist precisely because external ids
  # repeat across accounts/connections
  defp fetch_ingested(resource, env, tenant) do
    result =
      AshHooks.Contention.run(fn ->
        AshHooks.Phase.run(
          resource
          |> Ash.Query.do_filter(
            [provider: env.name, external_event_id: env.external_event_id] ++
              Map.to_list(env.scope)
          ),
          tenant,
          &Ash.read_one(&1, ingest_access(env, tenant))
        )
      end)

    case result do
      {:ok, nil} -> :missing
      {:ok, row} -> {:ok, row}
      {:error, error} -> {:error, error}
    end
  end

  defp classify_ingest(%{confirmation: {_, _}, payload: attempted}, _created?, delivery),
    do: {:ok, delivery.payload == attempted, delivery}

  defp classify_ingest(env, created?, delivery), do: classify_and_emit(env, created?, delivery)

  defp classify_and_emit(%{replay_protection: :durable_identity}, _created?, %{
         replay_identity: nil
       }),
       do: {:error, ReplayStoreUnavailable.exception([])}

  defp classify_and_emit(env, created?, delivery) do
    if created? == false, do: count_duplicate(delivery.__struct__, delivery, env[:tenant])

    :telemetry.execute(
      [:ash_hooks, :ingress, :dedup],
      %{},
      %{source: env.name, outcome: if(created?, do: :created, else: :duplicate)}
    )

    if created? and delivery.status == :failed_permanent, do: emit_failure(delivery)
    {:ok, created?, delivery}
  end

  defp emit_failure(row) do
    :telemetry.execute(
      [:ash_hooks, :ingress, :failure],
      %{count: 1},
      %{
        source: row.provider,
        error_class: row.error_class,
        permanent?: row.status == :failed_permanent
      }
    )
  end

  @doc """
  Claims a delivery: WHERE-gated on `status == :received`, a re-driveable
  failure, or an EXPIRED lease. Bumps the fencing token atomically and
  takes a fresh lease. A live foreign lease (or a terminal row) returns
  `{:error, :lease_held}`. `:tenant` scopes the claim (required on
  multitenant ledgers).
  """
  @spec claim_delivery(module(), term(), keyword()) ::
          {:ok, non_neg_integer(), struct()} | {:error, :lease_held | term()}
  def claim_delivery(resource, delivery_id, opts \\ []),
    do: claim(resource, delivery_id, opts, nil)

  defp claim(resource, delivery_id, opts, adoption_alias) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         {:ok, key} <- normalize_primary_key(resource, delivery_id) do
      # `now` and the lease are recomputed on EVERY attempt: a retry that
      # spends contention time sleeping must not grant a lease that is
      # shorter than configured or already expired.
      result =
        AshHooks.Contention.run(fn ->
          attempt_now = now()
          lease_expires_at = DateTime.add(attempt_now, lease_seconds(resource), :second)

          AshHooks.Phase.bulk(
            resource
            |> Ash.Query.do_filter(key)
            |> claim_alias_filter(adoption_alias)
            |> ingress_eq(:provider_alias, opts[:expected_provider_alias])
            |> ingress_eq(:payload_digest, opts[:expected_digest])
            |> claimable_filter(attempt_now),
            tenant,
            &Ash.bulk_update(&1, :claim, %{lease_expires_at: lease_expires_at},
              authorize?: false,
              return_records?: true,
              return_errors?: true,
              strategy: [:atomic],
              tenant: tenant,
              atomic_update: adoption_update(adoption_alias)
            )
          )
        end)

      case result do
        %Ash.BulkResult{status: :success, records: [delivery]} ->
          :telemetry.execute(
            [:ash_hooks, :ingress, :claim],
            %{},
            %{source: delivery.provider, outcome: :claimed}
          )

          {:ok, delivery.fencing_token, delivery}

        %Ash.BulkResult{status: :success, records: []} ->
          :telemetry.execute(
            [:ash_hooks, :ingress, :claim],
            %{},
            %{source: nil, outcome: :lease_held}
          )

          {:error, :lease_held}

        %Ash.BulkResult{errors: [error | _]} ->
          {:error, error}
      end
    end
  end

  @cutoff_options Spark.Options.new!(older_than: [type: {:struct, DateTime}, required: true])

  @doc """
  Retention hook: deletes one bounded batch of TERMINAL ledger rows
  (`:processed`, `:failed_permanent`, `:superseded`) older than `older_than`, by the resource's
  `inserted_at` (add Ash `timestamps()` to the resource and its
  migration). Non-terminal rows are never deleted; retryable and
  lease-held deliveries keep their dedup identity and re-drive path.

  Deleting a terminal row re-opens its dedup identity: a replayed
  delivery of the same webhook processes again (inbound), and on the
  outbound side, a re-emission of the same event re-dispatches and
  double-sends. Set the TTL beyond any replay/re-emission horizon.
  Protected receipts are excluded from every prune cutoff.
  Signed-timestamp receipts must also be strictly older than their declaration's
  retention interval measured from the package clock, regardless of `older_than`.
  `:batch_size` defaults to 100 and is capped at 1,000. Only primary-key
  columns are selected before deletion. Returns `{:ok, deleted_count}` for
  this batch; call again until it returns a count below the requested size.
  """
  @spec prune(module(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune(resource, opts) do
    batch_size = Keyword.get(opts, :batch_size, @prune_default_batch_size)

    cutoff_opts = Keyword.take(opts, [:older_than])

    with {:ok, cutoff} <- Spark.Options.validate(cutoff_opts, @cutoff_options),
         older_than = normalize_cutoff(cutoff[:older_than]),
         {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         :ok <- require_timestamps!(resource),
         :ok <- validate_prune_batch_size(batch_size) do
      require Ash.Query

      primary_key = Ash.Resource.Info.primary_key(resource)

      result =
        AshHooks.Contention.run(fn ->
          AshHooks.Phase.bulk(
            resource
            |> Ash.Query.filter(
              status in [:processed, :failed_permanent, :superseded] and
                inserted_at < ^older_than
            )
            |> legacy_prune_filter(resource)
            |> Ash.Query.do_filter(SignedTimestampRetention.filter(resource))
            |> Ash.Query.sort(primary_key)
            |> Ash.Query.limit(batch_size)
            |> Ash.Query.select(primary_key),
            tenant,
            &Ash.bulk_destroy(&1, :prune, %{},
              authorize?: false,
              return_records?: true,
              return_errors?: true,
              strategy: [:atomic],
              tenant: tenant
            )
          )
        end)

      case result do
        %Ash.BulkResult{status: :success, records: rows} -> {:ok, length(rows)}
        %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      end
    end
  end

  defp legacy_prune_filter(query, resource) do
    if retain_replay_identities?(resource),
      do: Ash.Query.filter(query, is_nil(replay_identity)),
      else: query
  end

  @doc """
  Compacts one bounded batch of protected terminal receipts inserted before
  `:older_than`. The payload becomes an empty object and handler metadata
  is cleared. The first receipt's identity, terminal state, and insertion
  time are retained. Repeated runs skip compacted rows.

  Pass `:tenant` for a multitenant ledger and `:actor` for its compaction
  policy. `:batch_size` defaults to 100 and is capped at 1,000.
  """
  @spec compact_replay_receipts(module(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def compact_replay_receipts(resource, opts) do
    batch_size = Keyword.get(opts, :batch_size, @prune_default_batch_size)

    cutoff_opts = Keyword.take(opts, [:older_than])

    with {:ok, cutoff} <- Spark.Options.validate(cutoff_opts, @cutoff_options),
         cutoff = normalize_cutoff(cutoff[:older_than]),
         {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         :ok <- require_replay_retention(resource),
         :ok <- require_timestamps!(resource),
         :ok <- validate_prune_batch_size(batch_size) do
      primary_key = Ash.Resource.Info.primary_key(resource)

      result =
        AshHooks.Contention.run(fn ->
          Phase.bulk(
            resource
            |> Ash.Query.filter(
              replay_identity == :retained and
                status in [:processed, :failed_permanent, :superseded] and
                inserted_at < ^cutoff
            )
            |> Ash.Query.sort(primary_key)
            |> Ash.Query.limit(batch_size)
            |> Ash.Query.select(primary_key),
            tenant,
            &Ash.bulk_update(&1, :compact_replay_receipt, %{},
              actor: opts[:actor],
              authorize?: true,
              return_records?: true,
              return_errors?: true,
              strategy: [:atomic],
              tenant: tenant
            )
          )
        end)

      case result do
        %Ash.BulkResult{status: :success, records: rows} -> {:ok, length(rows)}
        %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      end
    end
  end

  defp require_replay_retention(resource) do
    if retain_replay_identities?(resource), do: :ok, else: {:error, :replay_retention_not_enabled}
  end

  defp retain_replay_identities?(resource),
    do: Extension.get_opt(resource, [:inbound_delivery], :retain_replay_identities, :off) == :on

  @doc """
  Retention field-redaction hook: replaces the stored payload of a
  CLAIMED delivery with `redactor.(payload)` under the caller's token
  and an unexpired lease (the `mark_processed/3` fence). The row keeps
  its dedup identity; only the payload changes. `payload_digest` is
  deliberately NOT updated (it binds the ORIGINAL signed bytes for the
  audit trail).

  The redactor (`{m, f}` | 1-arity fun) receives the stored payload
  (map or list, including event batches) and returns the
  replacement (same type) or nil to leave it unchanged. A crashing or
  invalid redactor returns an error and leaves the payload UNCHANGED
  (preserving the audit record so the caller may retry). Redact,
  then mark promptly: a lease expiry between redact and mark re-drives
  the row with the redacted payload. Protected receipts use terminal
  `compact_replay_receipts/2`. A receipt-only route returns
  `{:ok, delivery}` with an empty payload and no verified facts after checking
  the claim fence. It skips the redactor and leaves the stored receipt unchanged.
  """
  @spec redact_payload(module(), term(), non_neg_integer(), term(), keyword()) ::
          :ok
          | {:ok, struct()}
          | {:error, :stale_token | :redactor_crash | :invalid_redactor_result | term()}
  def redact_payload(resource, delivery_id, token, redactor, opts \\ []) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         {:ok, key} <- normalize_primary_key(resource, delivery_id),
         {:ok, delivery} <- read_by_key(resource, key, tenant),
         :ok <- check_fence(delivery, token) do
      inbound = Info.inbound(resource, delivery.provider)
      redact_retained(inbound, delivery, {resource, key, token, redactor, tenant})
    end
  end

  defp redact_retained(%{payload_retention: :none}, delivery, _request) do
    receipt = %{delivery | payload: %{}}

    receipt =
      if Map.has_key?(receipt, :verified_facts),
        do: %{receipt | verified_facts: nil},
        else: receipt

    {:ok, receipt}
  end

  defp redact_retained(_inbound, delivery, {resource, key, token, redactor, tenant}) do
    with :ok <- allow_claimed_redaction(resource, delivery) do
      apply_redactor(redactor, delivery.payload, resource, key, token, tenant)
    end
  end

  defp allow_claimed_redaction(resource, delivery) do
    case fetch_inbound(resource, delivery.provider) do
      {:ok, %{event_context: :verified_facts}} ->
        {:error, :protected_receipt}

      _ ->
        if retain_replay_identities?(resource) and not is_nil(delivery.replay_identity),
          do: {:error, :protected_receipt},
          else: :ok
    end
  end

  defp check_fence(delivery, token) do
    if fence_valid?(delivery, token), do: :ok, else: {:error, :stale_token}
  end

  defp fence_valid?(delivery, token) do
    delivery.fencing_token == token and delivery.status == :claimed and
      DateTime.compare(delivery.lease_expires_at, now()) == :gt
  end

  defp apply_redactor(redactor, payload, resource, delivery_id, token, tenant) do
    case redactor_fun(redactor).(payload) do
      nil ->
        :ok

      new_payload when is_map(new_payload) or is_list(new_payload) ->
        gated_update(
          resource,
          delivery_id,
          token,
          :redact_payload,
          %{payload: new_payload},
          tenant
        )

      _other ->
        {:error, :invalid_redactor_result}
    end
  rescue
    _ -> {:error, :redactor_crash}
  catch
    :exit, _ -> {:error, :redactor_crash}
    :throw, _ -> {:error, :redactor_crash}
  end

  defp redactor_fun({m, f}) when is_atom(m) and is_atom(f), do: &apply(m, f, [&1])
  defp redactor_fun(fun) when is_function(fun, 1), do: fun

  # sqlite stores timestamps as ISO8601 TEXT compared LEXICALLY; a
  # second-truncated cutoff would sort AFTER same-second usec rows and
  # delete them early. Normalizing to microsecond precision keeps the
  # lexical and chronological orders identical (adversarial finding).
  defp normalize_cutoff(%DateTime{} = dt), do: DateTime.truncate(dt, :microsecond)

  defp require_timestamps!(resource) do
    if Ash.Resource.Info.attribute(resource, :inserted_at) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           inspect(resource) <>
             " has no :inserted_at; add `timestamps()` to its attributes " <>
             "(and the inserted_at/updated_at columns to its migration) to use the retention hooks"
       )}
    end
  end

  defp validate_prune_batch_size(size)
       when is_integer(size) and size > 0 and size <= @prune_max_batch_size,
       do: :ok

  defp validate_prune_batch_size(_size) do
    {:error,
     UnknownError.exception(
       error: "batch_size must be an integer from 1 through #{@prune_max_batch_size}"
     )}
  end

  @doc """
  Marks a claimed delivery processed, gated on the caller's token under an
  unexpired lease. `:tenant` scopes the mark (required on multitenant
  ledgers).
  """
  @spec mark_processed(module(), term(), non_neg_integer(), keyword()) ::
          :ok | {:error, :stale_token | term()}
  def mark_processed(resource, delivery_id, token, opts \\ []) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      gated_update(resource, delivery_id, token, :mark_processed, %{}, tenant)
    end
  end

  @doc """
  Marks a claimed delivery failed, using the same token/lease gate as
  `mark_processed/4`. `permanent?` selects `:failed_permanent` over
  `:failed_retryable`.
  """
  @spec mark_failed(module(), term(), non_neg_integer(), String.t(), boolean(), keyword()) ::
          :ok | {:error, :stale_token | term()}
  def mark_failed(resource, delivery_id, token, error_class, permanent?, opts \\ []) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      gated_update(
        resource,
        delivery_id,
        token,
        :mark_failed,
        %{error_class: error_class, permanent?: permanent?},
        tenant
      )
    end
  end

  @doc """
  Extends the caller's lease, gated on the caller's token under an
  unexpired lease.
  """
  @spec renew(module(), term(), non_neg_integer(), keyword()) ::
          :ok | {:error, :stale_token | term()}
  def renew(resource, delivery_id, token, opts \\ []) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      gated_update(
        resource,
        delivery_id,
        token,
        :renew,
        %{
          lease_expires_at: DateTime.add(now(), lease_seconds(resource), :second)
        },
        tenant
      )
    end
  end

  @doc """
  Re-drives retryable failures, expired claims, and received receipts.
  A single receipt stranded before claim is eligible once its `:inserted_at`
  is older than the `lease_seconds` interval set in `inbound_delivery`.
  Without an insertion timestamp, recovery of that receipt relies on a
  sender retry. Received member and automated confirmation receipts are
  eligible immediately. Receipt-only events require sender redelivery.

  The sweep reads candidate keys in bounded pages and returns the number
  re-driven. Pass the authorized worker `:actor` for confirmation
  reconciliation. Pass `:tenant` to scope the sweep. Omitting it on a
  multitenant ledger returns `{:error, :tenant_required}`. To sweep multiple
  tenants, use `AshHooks.reap_all/2`.

  Rows that cannot be re-driven (inbound declaration removed, provider
  unresolved) are skipped without stopping the sweep. Handler and parser
  exceptions, exits, and throws are recorded as retryable failures and count as
  re-driven when that write succeeds. One failing row never stops the remaining
  rows.
  """
  @spec reap(module(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :tenant_required | :tenancy_mismatch}
  def reap(resource, opts \\ []) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      primary_key = ResourceInfo.primary_key(resource)
      cutoff = now()

      query =
        resource
        |> claim_alias_filter(nil)
        |> recovery_filter(resource, cutoff)
        |> Ash.Query.sort(primary_key)
        |> Ash.Query.select(primary_key)

      reap_pages(query, tenant, opts[:actor], [limit: @reap_page_size], 0)
    end
  end

  defp reap_pages(query, tenant, actor, page, count) do
    AshHooks.Contention.run(fn ->
      Phase.read(query, tenant, [action: :ash_hooks_fence_read, authorize?: false], page)
    end)
    |> case do
      {:ok, %Ash.Page.Keyset{results: rows, more?: more?}} ->
        driven =
          Enum.count(rows, &match?({:ok, _}, safe_redrive(query.resource, &1, tenant, actor)))

        if more? do
          cursor = List.last(rows).__metadata__.keyset

          reap_pages(
            query,
            tenant,
            actor,
            [limit: @reap_page_size, after: cursor],
            count + driven
          )
        else
          {:ok, count + driven}
        end

      {:error, error} ->
        raise error
    end
  end

  defp claimable_filter(query, now) do
    Ash.Query.filter(
      query,
      status in [:received, :failed_retryable] or
        (status == :claimed and lease_expires_at < ^now)
    )
  end

  defp recovery_filter(query, resource, now) do
    declarations = Info.webhooks(resource)

    providers =
      for %AshHooks.Inbound{name: name, payload_retention: :ledger} <- declarations, do: name

    field_controls =
      for %{name: name, payload_retention: :none} = inbound <- declarations,
          VerificationKeys.field_profile(resource, inbound) != nil,
          do: name

    received = received_recovery_filter(resource, declarations, now)

    query
    |> recovery_providers(providers, field_controls)
    |> Ash.Query.filter(
      status == :failed_retryable or
        (status == :claimed and lease_expires_at < ^now) or
        (status == :received and ^received)
    )
  end

  defp recovery_providers(query, providers, []),
    do: Ash.Query.filter(query, provider in ^providers)

  defp recovery_providers(query, providers, field_controls) do
    prefix = FieldSignature.control_prefix()

    Ash.Query.filter(
      query,
      provider in ^providers or
        (provider in ^field_controls and string_starts_with(external_event_id, ^prefix))
    )
  end

  defp received_recovery_filter(resource, declarations, now) do
    require Ash.Expr

    members =
      for %AshHooks.Inbound{name: name, delivery: {:members, _}} <- declarations, do: name

    confirmations =
      for %AshHooks.Inbound{name: name, verified_control: {:confirm_subscription, _}} <-
            declarations,
          do: name

    stale =
      if ResourceInfo.attribute(resource, :inserted_at) do
        cutoff = DateTime.add(now, -lease_seconds(resource), :second)
        Ash.Expr.expr(inserted_at < ^cutoff)
      else
        false
      end

    Ash.Expr.expr(
      ^stale or provider in ^members or
        (provider in ^confirmations and external_event_type == "SubscriptionConfirmation")
    )
  end

  # Provider callbacks are contained in handling_outcome. The redrive also
  # runs the host's own code on the ledger (resource changes and hooks on
  # the claim and mark actions), which Ash re-raises; its raises, throws,
  # and exits fail only this row.
  defp safe_redrive(resource, row, tenant, actor) do
    redrive(resource, row, tenant, actor)
  rescue
    _reason -> {:error, :redrive_crashed}
  catch
    kind, _reason when kind in [:exit, :throw] -> {:error, :redrive_crashed}
  end

  # ────────────────────────── internals ──────────────────────────

  defp drive(_resource, %{confirmation: {_, _}} = env, delivery, created?) do
    {:ok, ^created?, ^delivery} = classify_and_emit(env, created?, delivery)
    {:ok, result(created?), delivery}
  end

  defp drive(
         _resource,
         %{replay_protection: :durable_identity},
         %{status: status} = delivery,
         created?
       )
       when status in [:processed, :failed_permanent, :superseded],
       do: {:ok, result(created?), delivery}

  defp drive(_resource, %{decode_result: {:error, :malformed_payload}}, delivery, true),
    do: {:ok, :created, delivery}

  defp drive(resource, %{inbound: %{payload_retention: :none}} = env, delivery, created?) do
    cond do
      control_receipt?(resource, env.inbound, delivery.external_event_id) ->
        claim_and_handle(resource, env, delivery, created?, nil)

      delivery.status in [:processed, :failed_permanent, :superseded] ->
        {:ok, result(created?), delivery}

      env.digest != delivery.payload_digest or match?({:error, _}, env[:decode_result]) ->
        {:ok, :duplicate, delivery}

      true ->
        facts =
          if env.inbound.event_context == :verified_facts, do: env[:verified_facts]

        claim_and_handle(resource, env, delivery, created?, {env.payload, facts, env.digest})
    end
  end

  defp drive(resource, env, delivery, created?) do
    claim_and_handle(resource, env, delivery, created?, nil)
  end

  defp claim_and_handle(resource, env, delivery, created?, request_event) do
    key = PrimaryKey.map(delivery)
    expected_digest = if request_event, do: env.digest

    {adoption_alias, expected_alias} = claim_aliases(env, delivery, request_event)

    opts = [
      tenant: env[:tenant],
      expected_digest: expected_digest,
      expected_provider_alias: expected_alias
    ]

    case claim(resource, key, opts, adoption_alias) do
      {:error, :lease_held} when request_event != nil ->
        with {:ok, row} <- reload(resource, key, env[:tenant]), do: {:ok, result(created?), row}

      {:error, :lease_held} ->
        {:ok, result(created?), delivery}

      {:error, error} ->
        {:error, error}

      {:ok, _token, claimed} ->
        with {:ok, handling_env} <- row_env(resource, claimed, env[:tenant], request_event),
             {:ok, final} <- handle_and_mark(resource, handling_env, key, claimed) do
          {:ok, result(created?), final}
        end
    end
  end

  # A verified request can supply the alias for its own pre-cutover receipt;
  # otherwise a retry must verify with the alias already on the receipt.
  defp claim_aliases(env, delivery, request_event) do
    cond do
      is_nil(request_event) or is_nil(env.inbound.source_record) -> {nil, nil}
      is_nil(Map.get(delivery, :provider_alias)) -> {env[:provider_alias], nil}
      true -> {nil, env[:provider_alias]}
    end
  end

  defp handle_and_mark(resource, env, delivery_id, claimed, actor \\ nil) do
    tenant = env[:tenant]

    case handling_outcome(resource, env, delivery_id, claimed, actor) do
      :processed ->
        gated_update(resource, delivery_id, claimed.fencing_token, :mark_processed, %{}, tenant)

      {:failed, error_class, permanent?} ->
        gated_update(
          resource,
          delivery_id,
          claimed.fencing_token,
          :mark_failed,
          %{error_class: error_class, permanent?: permanent?},
          tenant
        )
    end
    |> case do
      :ok -> reload(resource, delivery_id, tenant)
      {:error, :stale_token} -> reload(resource, delivery_id, tenant)
      {:error, error} -> {:error, error}
    end
  end

  defp handling_outcome(resource, env, delivery_id, claimed, actor) do
    if control_receipt?(resource, env.inbound, claimed.external_event_id) do
      confirm_claim(resource, env, delivery_id, claimed, actor)
    else
      handling_outcome(env)
    end
  end

  defp control_receipt?(resource, inbound, id) do
    FieldSignature.control_id?(id) and VerificationKeys.field_profile(resource, inbound) != nil
  end

  defp confirm_claim(resource, env, delivery_id, claimed, actor) do
    case {env.inbound.verified_control, claimed.payload} do
      {{:confirm_subscription, name}, %{"confirmation_reference" => _, "TopicArn" => _}} ->
        policy = Info.confirmation_policy(resource, name)
        run_confirmation(resource, env, policy, delivery_id, claimed, actor)

      {_, %{"Type" => "UnsubscribeConfirmation"}} ->
        :processed

      {:manual, _payload} ->
        :processed

      _ ->
        {:failed, "confirmation_unavailable", false}
    end
  end

  defp run_confirmation(resource, env, policy, delivery_id, claimed, actor) do
    %{"confirmation_reference" => reference, "TopicArn" => topic} = claimed.payload
    %{inbound: inbound, tenant: tenant} = env

    # Renewal follows reconciliation and fences the send with a lease longer
    # than the egress deadline.
    renew_claim = fn ->
      renew(resource, delivery_id, claimed.fencing_token, tenant: tenant)
    end

    with :ok <- VerificationKeys.outside_transaction(resource, policy.resource),
         :ok <- VerificationKeys.confirm_topic(resource, inbound, topic) do
      ConfirmationPolicy.run(policy, topic, reference, tenant, actor, renew_claim)
    else
      {:error, _} -> {:failed, "confirmation_unavailable", false}
    end
  end

  defp handling_outcome(env) do
    context = %{env.context | delivery_id: nil, external_event_id: nil}

    case parse_event_type(env.provider, env.payload, context) do
      {:ok, parsed_type} -> handling_outcome(parsed_type, env)
      :crashed -> {:failed, "handler_crashed", false}
    end
  rescue
    _reason -> {:failed, "handler_crashed", false}
  catch
    kind, _reason when kind in [:exit, :throw] -> {:failed, "handler_crashed", false}
  end

  defp handling_outcome({:ok, type}, env) when is_atom(type) do
    case Provider.handle_event(env.provider, type, env.payload, env.context) do
      {:ok, _value} ->
        :processed

      {:error, :retry, term} ->
        {:failed, handler_error_class(env.inbound, :retry, term), false}

      {:error, :permanent, term} ->
        {:failed, handler_error_class(env.inbound, :permanent, term), true}

      _ ->
        {:failed, "invalid_handler_result", false}
    end
  end

  defp handling_outcome({:error, reason}, _env)
       when reason in [:unknown_event_type, :malformed_payload],
       do: {:failed, Atom.to_string(reason), true}

  defp handling_outcome(_parsed_type, _env), do: {:failed, "invalid_handler_result", false}

  defp handler_error_class(%{payload_retention: :none}, :retry, _term), do: "handler_retry"

  defp handler_error_class(%{payload_retention: :none}, :permanent, _term),
    do: "handler_permanent"

  defp handler_error_class(_inbound, _outcome, term), do: error_class_string(term)

  defp row_env(resource, row, tenant, request_event) do
    with {:ok, inbound} <- fetch_inbound(resource, row.provider),
         {:ok, provider} <- receipt_provider(inbound, row),
         {:ok, payload, facts} <- handling_event(resource, inbound, row, request_event) do
      scope =
        resource
        |> Extension.get_opt([:inbound_delivery], :scope_identity, [])
        |> Map.new(&{&1, Map.fetch!(row, &1)})

      key = PrimaryKey.map(row)

      delivery_id =
        case Map.values(key) do
          [value] -> value
          _ -> key
        end

      context = %DeliveryContext{
        tenant: Tenancy.from_row(row),
        source: row.provider,
        scope: scope,
        provider_alias: if(inbound.source_record, do: row.provider_alias),
        delivery_id: delivery_id,
        external_event_id: row.external_event_id,
        verified_facts: facts
      }

      {:ok,
       %{
         name: row.provider,
         inbound: inbound,
         provider: provider,
         payload: payload,
         digest: row.payload_digest,
         external_event_id: row.external_event_id,
         scope: scope,
         tenant: tenant,
         context: context
       }}
    end
  end

  defp handling_event(_resource, %{payload_retention: :none}, row, {payload, facts, digest})
       when digest == row.payload_digest,
       do: {:ok, payload, facts}

  defp handling_event(resource, %{payload_retention: :none} = inbound, row, _request_event) do
    if control_receipt?(resource, inbound, row.external_event_id),
      do: {:ok, row.payload, Map.get(row, :verified_facts)},
      else: {:error, :verified_request_required}
  end

  defp handling_event(_resource, _inbound, row, _request_event),
    do: {:ok, row.payload, Map.get(row, :verified_facts)}

  defp receipt_provider(%{source_record: nil} = inbound, row),
    do: resolve_provider(inbound, row.provider)

  defp receipt_provider(inbound, row),
    do: source_provider(inbound.source_record, row.provider_alias)

  # Recovery needs only the receipt and the compile-time provider allowlist.
  defp redrive(resource, row, tenant, actor) do
    key = PrimaryKey.map(row)

    with {:ok, _token, claimed} <- claim_delivery(resource, key, tenant: tenant),
         do: drive_claimed(resource, claimed, tenant, actor)
  end

  defp drive_claimed(resource, claimed, tenant, actor \\ nil) do
    with {:ok, env} <- row_env(resource, claimed, tenant, nil),
         do: handle_and_mark(resource, env, PrimaryKey.map(claimed), claimed, actor)
  end

  defp record_provider_alias?(resource),
    do: Extension.get_opt(resource, [:inbound_delivery], :record_provider_alias, :off) == :on

  defp source_record_names(resource) do
    resource
    |> Extension.get_entities([:webhooks])
    |> Enum.filter(&(is_struct(&1, AshHooks.Inbound) and not is_nil(&1.source_record)))
    |> Enum.map(& &1.name)
  end

  defp claim_alias_filter(query, adoption_alias) do
    case adoption_alias do
      nil ->
        resource = Ash.Query.new(query).resource
        names = source_record_names(resource)

        if names == [],
          do: query,
          else: Ash.Query.filter(query, provider not in ^names or not is_nil(provider_alias))

      _alias ->
        Ash.Query.filter(query, is_nil(provider_alias))
    end
  end

  defp adoption_update(adoption_alias) do
    case adoption_alias do
      nil -> %{}
      alias -> %{provider_alias: alias}
    end
  end

  @doc false
  def adopt_provider_alias(source, name, alias, opts) do
    ledger = Storage.option(source, :ledger)
    limit = Keyword.get(opts, :limit, 100)

    with :ok <- Phase.outside_transaction(ledger),
         {:ok, tenant} <- Tenancy.resolve([ledger, source], opts[:tenant]),
         :ok <- adoption_target(source, ledger, name, alias, opts, limit),
         {:ok, rows} <- adoption_rows(ledger, name, tenant, limit) do
      result = Enum.reduce_while(rows, {:ok, 0}, &adopt_row(ledger, tenant, alias, &1, &2))

      with {:ok, driven} <- result,
           {:ok, remaining} <- adoption_remaining(ledger, name, tenant),
           do: {:ok, %{driven: driven, remaining: remaining}}
    end
  end

  defp adopt_row(ledger, tenant, alias, row, {:ok, count}) do
    case claim(ledger, PrimaryKey.map(row), [tenant: tenant], alias) do
      {:ok, _, claimed} ->
        _ = drive_claimed(ledger, claimed, tenant)
        {:cont, {:ok, count + 1}}

      {:error, :lease_held} ->
        {:cont, {:ok, count}}

      error ->
        {:halt, error}
    end
  end

  defp adoption_target(source, ledger, name, alias, opts, limit) do
    inbound = Info.inbound(ledger, name)
    providers = Storage.option(source, :providers)

    cond do
      not (is_integer(limit) and limit > 0) ->
        {:error, :invalid_limit}

      is_nil(inbound) or inbound.source_record != source ->
        {:error, :source_mismatch}

      not Keyword.has_key?(providers, alias) ->
        {:error, :provider_mismatch}

      opts[:expected_provider] && opts[:expected_provider] != providers[alias] ->
        {:error, :provider_mismatch}

      true ->
        :ok
    end
  end

  defp adoption_rows(ledger, name, tenant, limit) do
    at = now()

    Phase.run(
      ledger
      |> alias_adoption_filter(name)
      |> Ash.Query.filter(
        is_nil(provider_alias) and
          (status in [:received, :failed_retryable] or
             (status == :claimed and lease_expires_at < ^at))
      )
      |> Ash.Query.limit(limit),
      tenant,
      &Ash.read(&1, authorize?: false, tenant: tenant)
    )
  end

  defp adoption_remaining(ledger, name, tenant) do
    Phase.run(
      ledger
      |> alias_adoption_filter(name)
      |> Ash.Query.filter(
        is_nil(provider_alias) and
          status in [:received, :failed_retryable, :claimed]
      ),
      tenant,
      &Ash.count(&1, authorize?: false, tenant: tenant)
    )
  end

  defp alias_adoption_filter(ledger, name) do
    case Info.inbound(ledger, name) do
      %{payload_retention: :none} -> Ash.Query.filter(ledger, false)
      _ -> Ash.Query.filter(ledger, provider == ^name)
    end
  end

  defp reload(resource, delivery_id, tenant) do
    # the reload after a successful mark must not crash the caller for a
    # delivered-and-processed event under read contention (consumer journal
    # modes can block readers on writers)
    AshHooks.Contention.run(fn -> read_by_key(resource, delivery_id, tenant) end)
  end

  defp gated_update(resource, delivery_id, token, action, input, tenant) do
    with {:ok, key} <- normalize_primary_key(resource, delivery_id) do
      result =
        AshHooks.Contention.run(fn ->
          AshHooks.Phase.bulk(
            resource
            |> Ash.Query.do_filter(key)
            |> Ash.Query.filter(
              fencing_token == ^token and status == :claimed and lease_expires_at > ^now()
            ),
            tenant,
            &Ash.bulk_update(&1, action, input,
              authorize?: false,
              return_records?: true,
              return_errors?: true,
              strategy: [:atomic],
              tenant: tenant
            )
          )
        end)

      finalize_update(result, action)
    end
  end

  defp finalize_update(%Ash.BulkResult{status: :success, records: [row]}, action) do
    if action == :mark_failed, do: emit_failure(row)
    :ok
  end

  defp finalize_update(%Ash.BulkResult{status: :success, records: []}, _action),
    do: {:error, :stale_token}

  defp finalize_update(%Ash.BulkResult{errors: [error | _]}, _action), do: {:error, error}

  defp read_by_key(resource, key, tenant) do
    AshHooks.Phase.run(
      resource
      |> Ash.Query.do_filter(key),
      tenant,
      &Ash.read_one(&1, authorize?: false, tenant: tenant)
    )
    |> case do
      {:ok, nil} -> {:error, :not_found}
      result -> result
    end
  end

  defp normalize_primary_key(resource, %resource{} = record),
    do: {:ok, PrimaryKey.map(record)}

  defp normalize_primary_key(resource, key) when is_map(key) do
    key
    |> PrimaryKey.encode()
    |> then(&PrimaryKey.decode(resource, &1))
  rescue
    ArgumentError -> {:error, :invalid_primary_key}
  end

  defp normalize_primary_key(resource, value) do
    case Ash.Resource.Info.primary_key(resource) do
      [name] -> PrimaryKey.decode(resource, %{Atom.to_string(name) => value})
      _composite -> {:error, :primary_key_mismatch}
    end
  end

  defp result(true), do: :created
  defp result(false), do: :duplicate

  # Resolve, verify, decode, and prepare the identity before any ledger write.
  # A signature-valid but undecodable body persists as `%{}` for providers
  # without a stable-identity callback and is recorded permanently malformed
  # when inserted, without a claim. The decode verdict stays separate from
  # the parsed event type so the placeholder cannot erase it. A provider
  # identity callback may reject that decoded
  # shape explicitly; ingress never substitutes the raw digest after a
  # callback error.
  defp ledger_decoder(resource) do
    {module, function, args} =
      Extension.get_opt(resource, [:inbound_delivery], :json_decoder, {Jason, :decode, []})

    fn bytes ->
      Provider.decode_json(bytes, fn input -> apply(module, function, [input | args]) end)
    end
  end

  defp resolve(resource, name, raw_body, ctx, resolution, started) do
    with {:ok, inbound} <- fetch_inbound(resource, name),
         :ok <- single_delivery(inbound),
         decoder = inbound_decoder(inbound, ledger_decoder(resource)),
         ctx = Map.put(ctx, :json_decoder, decoder),
         :ok <- admission_open(inbound),
         {:ok, resolved, verification, ctx} <-
           resolve_request(resource, inbound, raw_body, ctx, resolution, started) do
      digest = content_digest(raw_body)
      {facts, signed_at_ms} = verification_projection(verification)

      context = %DeliveryContext{
        tenant: ctx[:tenant],
        source: name,
        scope: resolved.scope,
        provider_alias: resolved.provider_alias,
        verified_facts: if(inbound.event_context == :verified_facts, do: facts)
      }

      env = %{
        name: name,
        provider: resolved.provider,
        provider_alias: resolved.provider_alias,
        signed_at_ms: signed_at_ms,
        verified_facts: facts,
        inbound: inbound,
        raw_body: raw_body,
        digest: digest,
        decoder: decoder,
        context: context,
        scope: resolved.scope,
        tenant: ctx[:tenant],
        actor: ctx[:actor],
        remote_record:
          if(VerificationKeys.remote?(inbound) and inbound.source_resolution == :route,
            do: resolved.record
          ),
        verified_record: if(inbound.source_resolution != :route, do: resolved.record),
        local_record: if(resolved.verified_key, do: {resolved.record, resolved.verified_key}),
        remote_identity: resolved.remote_identity,
        field_profile: VerificationKeys.field_profile(resource, inbound),
        replay_protection: inbound.replay_protection
      }

      prepare_receipt(resource, env, resolved.verified_control)
    end
  end

  defp single_delivery(%{delivery: :single}), do: :ok
  defp single_delivery(_inbound), do: {:error, UnknownSource.exception([])}

  defp resolve_request(
         resource,
         %{source_resolution: {:verified, _}} = inbound,
         body,
         ctx,
         _,
         started
       ) do
    request = %{resource: resource, inbound: inbound, body: body, context: ctx, started: started}

    with {:ok, route} <- verified_route(request),
         {:ok, source, verification} <- verify_authority(request, route),
         {:ok, row, ref, verification} <- verified_enrollment(request, route, verification) do
      source = %{source | record: row, provider_alias: ref.provider_alias, scope: ref.scope}
      ctx = Map.put(ctx, :tenant, ref.tenant)
      {:ok, source, verification, ctx}
    else
      {:error, reason} -> {:error, Errors.from_reason(reason, provider: inbound.name)}
    end
  end

  defp resolve_request(resource, inbound, body, ctx, resolution, started) do
    with {:ok, resolved} <- resolution || request_source(resource, inbound, ctx),
         :ok <- resolved_pause(resolved),
         :ok <- check_replay_window(inbound, resolved.provider, inbound.name),
         :ok <- check_raw_body(body, inbound.name),
         {:ok, resolved, verification} <-
           verify_inbound(resource, resolved, body, ctx, inbound, started) do
      {:ok, resolved, verification, ctx}
    end
  end

  defp verified_route(%{resource: resource, inbound: inbound, body: body, context: ctx}) do
    route = ctx[:route_binding]

    with :ok <- check_raw_body(body, inbound.name),
         :ok <- VerificationKeys.check_body(%{max_body_bytes: 1_048_576}, body),
         true <- VerifiedRouting.route?(route, inbound.name),
         true <- route_authority?(resource, inbound, route),
         true <- is_nil(ctx[:scope]) or (is_map(ctx[:scope]) and not is_struct(ctx[:scope])),
         :ok <- VerificationKeys.outside_transaction(resource, inbound.source_record),
         {:ok, scope} <- cast_scope(resource, route.scope, :partial),
         {:ok, explicit_scope} <- cast_scope(resource, ctx[:scope], :partial),
         true <- compatible_scope?(scope, explicit_scope),
         tenant = route.tenant || ctx[:tenant],
         true <- tenant_matches?(resource, ctx[:tenant], tenant) do
      {:ok, %{route | tenant: tenant, scope: Map.merge(scope, explicit_scope)}}
    else
      false -> {:error, :unknown_source}
      error -> error
    end
  end

  defp route_authority?(resource, %{verification_keys: {:remote, _}} = inbound, route),
    do: VerificationKeys.profile(resource, inbound).authority == route.authority

  defp route_authority?(_resource, _inbound, _route), do: true

  defp verify_authority(%{inbound: inbound} = request, route) do
    source = %ResolvedSource{name: inbound.name, provider: inbound.provider}

    ctx =
      request.context
      |> Map.put(:tenant, route.tenant)
      |> Map.put(:bound_topic, route.topic)

    case inbound.verification_keys do
      {:remote, _} ->
        verify_inbound(request.resource, source, request.body, ctx, inbound, request.started)

      {:custody, _} ->
        with {:ok, keys} <- VerifiedRouting.keys(inbound, route, request.resource),
             {:ok, verification} <-
               verify_authority_keys(source, request.body, ctx, inbound, keys) do
          {:ok, source, verification}
        end
    end
  end

  defp verify_authority_keys(source, body, ctx, inbound, [current | overlap]) do
    case verify(source.provider, body, ctx, inbound, current, source.name) do
      {:error, %InvalidSignature{}} when overlap != [] ->
        verify(source.provider, body, ctx, inbound, hd(overlap), source.name)

      result ->
        result
    end
  end

  defp verified_enrollment(
         %{resource: resource, inbound: inbound, context: ctx} = request,
         route,
         verification
       ) do
    {facts, _signed_at} = verification_projection(verification)

    with {:ok, evidence} <-
           VerifiedRouting.evidence(
             inbound.provider,
             request.body,
             facts,
             ctx[:host_context],
             fn -> decode_binding_body(request) end
           ),
         :ok <- match_topic(route.topic, evidence.topic),
         verification = binding_facts(verification, evidence, inbound),
         {persisted, _signed_at} = verification_projection(verification),
         true <- is_nil(persisted) or VerifiedFacts.valid?(persisted),
         {:ok, ref} <- VerifiedRouting.resolve(inbound, evidence, route),
         {:ok, ref} <- constrain_enrollment(resource, inbound, route, ref),
         :ok <- assert_enrollment(resource, inbound, route, ref, evidence),
         {:ok, row} <- VerifiedEnrollment.read(resource, inbound, ref, evidence, ctx[:actor]) do
      {:ok, row, ref, verification}
    else
      false -> {:error, :malformed_payload}
      error -> error
    end
  end

  defp match_topic(topic, covered) when topic in [nil, covered], do: :ok
  defp match_topic(_topic, _covered), do: {:error, :unknown_source}

  defp decode_binding_body(%{
         inbound: %{verification_keys: {:remote, _}},
         body: body,
         context: ctx
       }) do
    with [_, payload, _] <- :binary.split(body, ".", [:global]),
         {:ok, bytes} <- Base.url_decode64(payload, padding: false) do
      ctx.json_decoder.(bytes)
    else
      _ -> {:error, :malformed_payload}
    end
  end

  defp decode_binding_body(%{body: body, context: ctx}), do: ctx.json_decoder.(body)

  defp constrain_enrollment(resource, inbound, route, ref) do
    with {:ok, tenant} <- Tenancy.resolve([resource, inbound.source_record], ref.tenant),
         {:ok, _cast} <- cast_tenant(resource, tenant),
         true <- tenant_matches?(resource, route.tenant, tenant),
         {:ok, scope} <- cast_scope(resource, ref.scope),
         true <- Map.take(scope, Map.keys(route.scope)) == route.scope do
      {:ok, %{ref | tenant: tenant, scope: scope}}
    else
      _ -> {:error, :unknown_source}
    end
  end

  defp assert_enrollment(resource, inbound, route, ref, evidence) do
    enrolled = %{route | tenant: ref.tenant, scope: ref.scope, topic: evidence.topic}

    case evidence.destination do
      nil ->
        VerifiedRouting.assert_binding(inbound.provider, evidence, enrolled, nil)

      %RouteBinding{} = proof ->
        with true <- VerifiedRouting.route?(proof, inbound.name),
             true <- tenant_matches?(resource, proof.tenant, enrolled.tenant),
             true <- is_nil(proof.tenant) == is_nil(enrolled.tenant),
             {:ok, scope} <- cast_scope(resource, proof.scope) do
          normalized = %{proof | tenant: enrolled.tenant, scope: scope}
          VerifiedRouting.assert_binding(inbound.provider, evidence, enrolled, normalized)
        else
          _ -> {:error, :invalid_signature}
        end
    end
  end

  defp tenant_matches?(_resource, nil, _tenant), do: true

  defp tenant_matches?(resource, requested, tenant) do
    with {:ok, bound} <- cast_tenant(resource, requested),
         {:ok, admitted} <- cast_tenant(resource, tenant) do
      attribute = ResourceInfo.attribute(resource, ResourceInfo.multitenancy_attribute(resource))
      Ash.Type.equal?(attribute.type, bound, admitted, attribute.constraints)
    else
      _ -> false
    end
  end

  defp cast_tenant(resource, tenant) do
    case ResourceInfo.multitenancy_attribute(resource) do
      nil when is_nil(tenant) ->
        {:ok, nil}

      name when not is_nil(name) and not is_nil(tenant) ->
        attribute = ResourceInfo.attribute(resource, name)
        {module, function, args} = ResourceInfo.multitenancy_parse_attribute(resource)
        parsed = apply(module, function, [Ash.ToTenant.to_tenant(tenant, resource) | args])

        with {:ok, value} <-
               Ash.Type.cast_input(attribute.type, parsed, attribute.constraints),
             {:ok, value} when not is_nil(value) <-
               Ash.Type.apply_constraints(attribute.type, value, attribute.constraints) do
          {:ok, value}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp compatible_scope?(left, right),
    do: Map.take(left, Map.keys(right)) == Map.take(right, Map.keys(left))

  defp binding_facts(%SignedTimestamp{} = projection, evidence, inbound),
    do: %{projection | facts: binding_facts(projection.facts, evidence, inbound)}

  defp binding_facts(facts, %{destination: %RouteBinding{}} = evidence, %{
         event_context: :verified_facts
       }) do
    Map.put(facts || %{}, "ash_hooks_binding", %{
      "subject" => evidence.subject.id,
      "topic" => evidence.topic
    })
  end

  defp binding_facts(facts, _evidence, _inbound), do: facts

  defp inbound_decoder(%{delivery: {:members, _}}, decoder),
    do: VerificationKeys.decoder(decoder, &StrictJson.decode_members/1)

  defp inbound_decoder(%{verification_keys: {:remote, _}}, decoder),
    do: VerificationKeys.decoder(decoder)

  defp inbound_decoder(%{source_resolution: {:verified, _}}, decoder),
    do: VerificationKeys.decoder(decoder)

  defp inbound_decoder(_inbound, decoder), do: decoder

  defp verification_projection(%SignedTimestamp{facts: facts, unix_ms: sent_at}),
    do: {facts, sent_at}

  defp verification_projection(facts), do: {facts, nil}

  defp prepare_receipt(resource, env, %FieldSignature{} = control) do
    env =
      Map.merge(env, %{
        external_event_id: env.remote_identity,
        type_string: control.facts["Type"],
        payload: control.facts,
        raw_body: nil
      })

    case {control.facts["Type"], env.inbound.verified_control} do
      {"SubscriptionConfirmation", {:confirm_subscription, name}} ->
        policy = Info.confirmation_policy(resource, name)

        prepare_confirmation_receipt(policy, env, control)

      _ ->
        {:ok, env}
    end
  end

  defp prepare_receipt(_resource, %{field_profile: %_{}} = env, nil) do
    env = decode_verified(env)
    {:ok, Map.put(env, :external_event_id, env.remote_identity)}
  end

  defp prepare_receipt(_resource, env, nil), do: prepare_identity(env)

  defp prepare_confirmation_receipt(policy, env, control) do
    case ConfirmationPolicy.validate_control(policy, control.fields) do
      :ok ->
        payload = Map.put(env.payload, "confirmation_reference", Ash.UUID.generate())
        {:ok, Map.merge(env, %{confirmation: {policy, control}, payload: payload})}

      {:error, reason} ->
        {:error, Errors.from_reason(reason, provider: env.name)}
    end
  end

  defp prepare_identity(%{replay_protection: :durable_identity} = env) do
    id = env.remote_identity || "body-sha256:v1:" <> env.digest
    env = if env.inbound.payload_retention == :none, do: decode_verified(env), else: env
    {:ok, Map.put(env, :external_event_id, id)}
  end

  defp prepare_identity(env) do
    env = decode_verified(env)

    with {:ok, id} <-
           external_event_id(
             env.inbound,
             env.provider,
             env.payload,
             env.digest,
             env.name,
             env.context
           ) do
      {:ok, Map.put(env, :external_event_id, id)}
    end
  end

  defp decode_verified(env) do
    {payload, type, decode_result} =
      decode_and_parse(
        env.provider,
        env.raw_body,
        env.inbound.body_format,
        env.decoder,
        env.context
      )

    Map.merge(env, %{
      payload: payload,
      decode_result: decode_result,
      type_string: type
    })
  end

  defp admission_open(%{replay_protection: :retired}), do: {:error, UnknownSource.exception([])}
  defp admission_open(_inbound), do: :ok

  @doc """
  Resolves one inbound declaration, casting and constraining scope before a
  source lookup. A source row is read in a tenant phase; an absent row returns
  `UnknownSource`. Declarations without `source_record` perform no source read.
  Options: `:tenant`, `:scope`. Legacy callers can pass the returned struct as
  `:resolved_source` to ingest for the same request. Durable and signed-timestamp
  routes resolve their source within ingress and ignore caller-supplied snapshots.
  """
  @spec resolve_source(module(), atom(), keyword()) ::
          {:ok, AshHooks.Inbound.ResolvedSource.t()} | {:error, term()}
  def resolve_source(resource, name, opts \\ []) do
    with {:ok, inbound} <- fetch_inbound(resource, name),
         :ok <- admission_open(inbound),
         :ok <- route_resolution(inbound),
         {:ok, scope} <- cast_scope(resource, opts[:scope]),
         {:ok, tenant} <-
           Tenancy.resolve(
             Enum.reject([resource, inbound.source_record], &is_nil/1),
             opts[:tenant]
           ) do
      resolve_source_snapshot(resource, inbound, scope, tenant, opts[:actor])
    end
  end

  defp route_resolution(%{source_resolution: :route}), do: :ok
  defp route_resolution(_), do: {:error, :protected_admission_required}

  defp resolve_source_snapshot(
         resource,
         %{verification_keys: {:remote, _}} = inbound,
         scope,
         tenant,
         actor
       ) do
    result =
      with :ok <- VerificationKeys.outside_transaction(resource, inbound.source_record) do
        resolve_declaration(resource, inbound, scope, tenant, authorize?: true, actor: actor)
      end

    case result do
      {:ok, _source} = result -> result
      {:error, %UnknownSource{}} = error -> error
      {:error, _reason} -> {:error, Errors.from_reason(:key_unavailable, [])}
    end
  end

  defp resolve_source_snapshot(resource, inbound, scope, tenant, _actor),
    do: resolve_declaration(resource, inbound, scope, tenant, authorize?: false)

  defp resolve_declaration(_resource, %{source_record: source} = inbound, scope, tenant, access)
       when not is_nil(source),
       do: source_from_row(inbound, scope, tenant, access)

  defp resolve_declaration(_resource, inbound, scope, tenant, _access) do
    with {:ok, provider} <- resolve_provider(inbound, inbound.name) do
      {:ok,
       %ResolvedSource{
         name: inbound.name,
         provider: provider,
         scope: scope,
         paused?: check_paused(inbound, inbound.name, tenant) != :ok
       }}
    end
  end

  defp request_source(
         _resource,
         %{name: name, replay_protection: :legacy},
         %{resolved_source: %ResolvedSource{name: name} = source}
       ),
       do: {:ok, source}

  defp request_source(resource, inbound, ctx),
    do: resolve_source(resource, inbound.name, Map.to_list(ctx))

  defp resolved_pause(%ResolvedSource{paused?: true}), do: {:error, :source_paused}
  defp resolved_pause(_), do: :ok

  defp source_from_row(inbound, scope, tenant, access) do
    source = inbound.source_record
    source_attribute = Storage.option(source, :source_attribute, :source)

    Phase.run(source, tenant, fn ->
      query =
        source
        |> RemoteSource.query(tenant)
        |> Ash.Query.do_filter(scope)
        |> Ash.Query.do_filter(%{source_attribute => inbound.name})

      with {:ok, row} <- Ash.read_one(query, [tenant: tenant] ++ access),
           do: resolved_row(inbound, row, scope)
    end)
  end

  defp resolved_row(_inbound, nil, _scope),
    do: {:error, UnknownSource.exception([])}

  defp resolved_row(%{verification_keys: {:remote, _}} = inbound, row, scope) do
    with {:ok, provider} <- source_provider(inbound.source_record, row.provider),
         :ok <- check_remote_provider(inbound.provider, provider) do
      {:ok,
       %ResolvedSource{
         name: inbound.name,
         provider_alias: row.provider,
         provider: provider,
         scope: scope,
         paused?: row.paused,
         remote_url: row.remote_key_url,
         remote_audience: row.remote_key_audience,
         record: row
       }}
    end
  end

  defp resolved_row(inbound, row, scope) do
    tenant = Tenancy.from_row(row)

    with {:ok, provider} <- source_provider(inbound.source_record, row.provider),
         :ok <- check_enrolled_provider(inbound, provider),
         {:ok, canonical} <-
           Custody.canonical_tenant(
             tenant,
             row.__struct__,
             Custody.tenant_options(row.__struct__)
           ) do
      keys =
        for {field, kind} <- InboundSource.active_key_slots(row),
            ref = Map.get(row, field),
            not is_nil(ref),
            do: %Custody.Key{
              ref: ref,
              kind: Map.get(row, kind),
              tenant: canonical,
              custodian: Storage.custodian(row.__struct__)
            }

      {:ok,
       %ResolvedSource{
         name: inbound.name,
         provider_alias: row.provider,
         provider: provider,
         scope: scope,
         paused?: row.paused,
         keys: keys,
         public_key:
           if(row.public_key,
             do: %Custody.PublicKey{kind: row.public_key_kind, key: row.public_key}
           ),
         record: row
       }}
    end
  end

  defp check_remote_provider(pinned, provider) when pinned in [nil, provider], do: :ok
  defp check_remote_provider(_pinned, _provider), do: {:error, UnknownSource.exception([])}

  defp check_enrolled_provider(
         %{replay_protection: :durable_identity, provider: pinned},
         provider
       ) do
    if (is_nil(pinned) or pinned == provider) and Provider.body_only_mac?(provider),
      do: :ok,
      else: {:error, UnknownSource.exception([])}
  end

  defp check_enrolled_provider(
         %{replay_protection: {:signed_timestamp, _, _, _}, provider: pinned},
         provider
       )
       when not is_nil(pinned) and pinned != provider,
       do: {:error, UnknownSource.exception([])}

  defp check_enrolled_provider(_inbound, _provider), do: :ok

  defp source_provider(source, alias) do
    case Keyword.fetch(Storage.option(source, :providers), alias) do
      {:ok, provider} ->
        resolve_provider(%{provider: provider}, nil)

      :error ->
        {:error, UnknownError.exception(error: "source provider alias is outside its allowlist")}
    end
  end

  defp verify_inbound(
         ledger,
         source,
         body,
         ctx,
         %{verification_keys: {:remote, _}} = inbound,
         started
       ) do
    profile = VerificationKeys.profile(ledger, inbound)
    deadline = VerificationKeys.deadline(profile, started)

    with :ok <- VerificationKeys.remaining(deadline),
         :ok <- VerificationKeys.check_body(profile, body),
         :ok <- check_remote_enrollment(source.record, profile),
         {:ok, profile} <- RemoteKeyProfile.resolve(profile),
         {:ok, verify_ctx} <- verification_context(ctx, inbound),
         verify_ctx = remote_context(verify_ctx, ctx, profile, body),
         {:ok, candidate} <- VerificationKeys.prepare(profile, source, body, verify_ctx),
         :ok <- VerificationKeys.check_exclusive(ledger, inbound, profile, candidate),
         {:ok, key} <- VerificationKeys.key(profile, source.record, candidate, deadline),
         {:ok, facts} <- remote_verdict(source, body, verify_ctx, key, inbound, deadline),
         {:ok, identity, control} <- VerificationKeys.authenticated(candidate, profile, deadline) do
      {:ok, %{source | remote_identity: identity, verified_control: control}, facts}
    else
      {:error, reason} -> {:error, Errors.from_reason(reason, provider: source.name)}
    end
  end

  defp verify_inbound(_ledger, source, body, ctx, inbound, _started),
    do: verify_resolved(source, body, ctx, inbound)

  defp remote_context(verify_ctx, request_ctx, %{format: :x509} = profile, body) do
    verify_ctx
    |> Map.put(:signature, body)
    |> Map.put(:bound_topic, request_ctx[:bound_topic])
    |> Map.put(:verification_time_ms, VerificationKeys.verification_time(profile))
  end

  defp remote_context(verify_ctx, _request_ctx, _profile, body),
    do: %{verify_ctx | signature: body}

  defp remote_verdict(source, body, ctx, key, inbound, deadline) do
    verdict = provider_verdict(source.provider, body, ctx, key, source.name, inbound)
    with :ok <- VerificationKeys.remaining(deadline), do: verdict
  end

  defp check_remote_enrollment(nil, _profile), do: :ok

  defp check_remote_enrollment(
         %{
           remote_key_revision: revision,
           remote_key_trust_revision: trust,
           remote_key_url: url,
           remote_key_audience: audience
         },
         %{trust_revision: trust}
       )
       when revision > 0 and is_binary(url) and is_binary(audience),
       do: :ok

  defp check_remote_enrollment(_row, _profile), do: {:error, :key_unavailable}

  defp verify_resolved(source, body, ctx, inbound) do
    case verify_source_keys(source, body, ctx, inbound) do
      {:error, %AshHooks.Errors.Invalid.UnknownKey{ref: ref} = reason}
      when not is_nil(source.record) and is_binary(ref) ->
        refresh_source_keys(source, body, ctx, inbound, reason)

      {:ok, facts, key} ->
        {:ok, %{source | verified_key: key}, facts}

      error ->
        error
    end
  end

  defp refresh_source_keys(source, body, ctx, inbound, reason) do
    ledger = Storage.option(source.record.__struct__, :ledger)

    with {:ok, fresh} <-
           resolve_source(ledger, source.name, tenant: ctx[:tenant], scope: source.scope),
         false <- Enum.any?(fresh.keys, &(&1.ref == reason.ref)) do
      with :ok <- resolved_pause(fresh),
           :ok <- check_replay_window(inbound, fresh.provider, source.name),
           {:ok, facts, key} <- verify_source_keys(fresh, body, ctx, inbound),
           do: {:ok, %{fresh | verified_key: key}, facts}
    else
      true -> {:error, reason}
      error -> error
    end
  end

  defp verify_source_keys(%ResolvedSource{record: nil} = source, body, ctx, inbound) do
    with {:ok, secret} <- resolve_secret(source.provider, inbound, source.name, ctx),
         {:ok, facts} <- verify(source.provider, body, ctx, inbound, secret, source.name),
         do: {:ok, facts, nil}
  end

  defp verify_source_keys(
         %ResolvedSource{keys: [], public_key: public_key, name: name},
         _body,
         _ctx,
         %{replay_protection: :durable_identity}
       )
       when not is_nil(public_key),
       do: {:error, InvalidSignature.exception(provider: name)}

  defp verify_source_keys(
         %ResolvedSource{keys: [], public_key: %Custody.PublicKey{} = key} = source,
         body,
         ctx,
         inbound
       ) do
    with {:ok, facts} <-
           verify(
             source.provider,
             body,
             ctx,
             %{inbound | previous_secret: nil},
             key,
             source.name
           ),
         do: {:ok, facts, key}
  end

  defp verify_source_keys(%ResolvedSource{keys: [], name: name}, _body, _ctx, _inbound),
    do: secret_error(name)

  defp verify_source_keys(source, body, ctx, inbound) do
    Enum.reduce_while(source.keys, {:error, nil}, fn key, {:error, failure} ->
      case verify(source.provider, body, ctx, %{inbound | previous_secret: nil}, key, source.name) do
        {:ok, facts} ->
          {:halt, verified_source_facts(source.record, key, ctx[:tenant], facts)}

        {:error, %UnknownError{}} = error ->
          {:halt, error}

        {:error, reason} ->
          {:cont, {:error, source_key_failure(failure, reason, source.name)}}
      end
    end)
  end

  defp verified_source_facts(record, key, tenant, facts) do
    with :ok <- stamp_source_used(record, key.ref, tenant), do: {:ok, facts, key}
  end

  defp source_key_failure(nil, reason, _name), do: reason

  defp source_key_failure(failure, reason, name),
    do: overlap_failure(failure, {:error, reason}, name)

  defp stamp_source_used(row, ref, tenant) do
    {field, stamp, action} =
      if row.secret_ref == ref,
        do: {:secret_ref, :secret_first_used_at, :mark_current_secret_used},
        else: {:previous_secret_ref, :previous_secret_first_used_at, :mark_previous_secret_used}

    if Map.get(row, stamp) do
      :ok
    else
      query =
        row.__struct__
        |> Storage.owner_query(tenant)
        |> Ash.Query.do_filter(PrimaryKey.filter(row))
        |> Ash.Query.do_filter(%{field => ref, stamp => [is_nil: true]})

      case Phase.bulk(
             query,
             tenant,
             &Ash.bulk_update(&1, action, %{used_at: DateTime.utc_now()},
               authorize?: false,
               tenant: tenant,
               strategy: [:atomic],
               return_errors?: true
             )
           ) do
        %Ash.BulkResult{status: :success} -> :ok
        %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      end
    end
  end

  # The pause switch: while the declared source resolves true, every
  # request is refused BEFORE verification, persistence, or handling;
  # A 5xx response asks the sender to retry; recovery depends on its retry policy.
  defp check_paused(inbound, _name, tenant) do
    if inbound.paused && resolve_paused(inbound.paused, tenant) == true do
      {:error, :source_paused}
    else
      :ok
    end
  end

  defp resolve_paused({m, f, a}, _tenant), do: apply(m, f, a)

  defp resolve_paused({:app_env, [app | keys]}, _tenant),
    do: keys |> env_walk(Application.get_all_env(app)) |> truthy()

  defp resolve_paused(fun, _tenant) when is_function(fun, 0), do: truthy(fun.())

  defp resolve_paused(fun, tenant) when is_function(fun, 1) and not is_nil(tenant),
    do: truthy(fun.(tenant))

  defp resolve_paused(_other, _tenant), do: false

  defp truthy(true), do: true
  defp truthy(_other), do: false

  # Batch senders deliver top-level JSON ARRAYS; providers that
  # only accept maps fail lists closed through their own catch-all clauses
  # ({:error, :malformed_payload}); the shape decision belongs to the
  # provider, not the pipeline.
  defp decode_and_parse(provider, raw_body, format, decoder, context) do
    case Provider.decode_payload(provider, raw_body, format, decoder) do
      {:ok, payload} when is_map(payload) or is_list(payload) ->
        {payload, receipt_event_type(provider, payload, context), :ok}

      {:ok, _scalar} ->
        {%{}, nil, {:error, :malformed_payload}}

      {:error, _} ->
        {%{}, nil, {:error, :malformed_payload}}
    end
  end

  # A type extraction failure still permits admission. The claim reparses
  # the event and records the outcome.
  defp receipt_event_type(provider, payload, context) do
    case parse_event_type(provider, payload, context) do
      {:ok, result} -> type_string(result)
      :crashed -> nil
    end
  end

  defp parse_event_type(provider, payload, context) do
    {:ok, Provider.parse_event_type(provider, payload, context)}
  rescue
    _reason -> :crashed
  catch
    kind, _reason when kind in [:exit, :throw] -> :crashed
  end

  defp fetch_inbound(resource, name) do
    case Info.inbound(resource, name) do
      nil ->
        {:error,
         UnknownError.exception(
           error:
             "no inbound #{inspect(name)} declaration on #{inspect(resource)}; add one under `webhooks`"
         )}

      inbound ->
        {:ok, inbound}
    end
  end

  defp resolve_provider(inbound, _name) do
    candidate = inbound.provider

    if Code.ensure_loaded?(candidate) and function_exported?(candidate, :verify_signature, 3) do
      {:ok, candidate}
    else
      {:error,
       UnknownError.exception(
         error:
           "provider #{inspect(candidate)} does not exist or does not implement " <>
             "AshHooks.Provider; set the `provider` option on the inbound declaration"
       )}
    end
  end

  # Runtime backstop for the compile-time verifier: a window on a
  # timestamp-less scheme silently verifies replays forever; reject before
  # anything runs. The verifier cannot see providers that were not loadable
  # at compile time; this check always can.
  defp check_replay_window(%{replay_window_seconds: nil}, _provider, _name), do: :ok

  defp check_replay_window(%{replay_window_seconds: window}, provider, name) do
    if Provider.timestamp_header(provider) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           "inbound #{inspect(name)} declares replay_window_seconds=#{window} but " <>
             "#{inspect(provider)} declares no timestamp header " <>
             "(AshHooks.Provider.timestamp_header/1 is nil); remove the window or implement the callback"
       )}
    end
  end

  defp resolve_secret(provider, inbound, name, ctx) do
    if Provider.secret_scope(provider) == :per_connection do
      # the tenant rides the per-connection resolution: an overriding
      # webhook_signing_secret/2 resolves per-tenant custody; a /1-only
      # provider ignores it and compiles unchanged
      case Provider.webhook_signing_secret(provider, ctx[:connection], ctx[:tenant]) do
        {:ok, secret} when is_binary(secret) and byte_size(secret) > 0 -> {:ok, secret}
        _else -> secret_error(name)
      end
    else
      resolve_secret_source(inbound.secret, name, ctx[:tenant])
    end
  end

  defp resolve_secret_source({m, f, a}, name, _tenant) do
    case apply(m, f, a) do
      {:ok, secret} when is_binary(secret) and byte_size(secret) > 0 -> {:ok, secret}
      _else -> secret_error(name)
    end
  end

  defp resolve_secret_source({:app_env, [app | rest]}, name, _tenant) do
    value = get_in(Application.get_all_env(app), rest)

    case value do
      secret when is_binary(secret) and byte_size(secret) > 0 -> {:ok, secret}
      _else -> secret_error(name)
    end
  end

  # the 0-arity source is app-global; the 1-arity source resolves the
  # TENANT's secret (arity dispatch on literal fns is unambiguous)
  defp resolve_secret_source(fun, name, _tenant) when is_function(fun, 0) do
    case fun.() do
      {:ok, secret} when is_binary(secret) and byte_size(secret) > 0 -> {:ok, secret}
      _else -> secret_error(name)
    end
  end

  defp resolve_secret_source(fun, name, tenant) when is_function(fun, 1) do
    case fun.(tenant) do
      {:ok, secret} when is_binary(secret) and byte_size(secret) > 0 -> {:ok, secret}
      _else -> secret_error(name)
    end
  end

  defp secret_error(name), do: {:error, NoWebhookSecret.exception(provider: name)}

  defp check_raw_body(raw_body, _name) when is_binary(raw_body), do: :ok

  defp check_raw_body(_missing, name),
    do: {:error, MalformedPayload.exception(provider: name, detail: "no raw body")}

  # A missing/malformed signature header is attacker-controlled input: it
  # must fail closed as a tuple, never reach a provider guard as a crash
  # (default_verify_signature/4 would FunctionClauseError on non-binary).
  defp verify(provider, raw_body, ctx, inbound, secret, name) do
    source = Provider.signature_source(provider)

    if is_binary(ctx[:signature]) or source in [:body, :request] do
      ctx =
        if source == :body and not is_binary(ctx[:signature]),
          do: Map.put(ctx, :signature, raw_body),
          else: ctx

      verify_request(provider, raw_body, ctx, inbound, secret, name)
    else
      {:error, Errors.from_reason(:invalid_signature, provider: name)}
    end
  end

  defp verify_request(provider, raw_body, ctx, inbound, secret, name) do
    case verification_context(ctx, inbound) do
      {:ok, verify_ctx} ->
        case provider_verdict(provider, raw_body, verify_ctx, secret, name, inbound) do
          {:ok, facts} ->
            {:ok, facts}

          {:error, %UnknownError{}} = error ->
            error

          {:error, reason} ->
            verify_with_previous(provider, raw_body, verify_ctx, inbound, reason, name)
        end

      {:error, :invalid_signature} ->
        {:error, Errors.from_reason(:invalid_signature, provider: name)}
    end
  end

  defp verification_context(ctx, inbound) do
    case request_headers(ctx[:headers]) do
      {:ok, headers, header_list} ->
        context =
          %{
            signature: ctx[:signature],
            headers: headers,
            header_list: header_list,
            method: ctx[:method],
            request_uri: ctx[:request_uri],
            tenant: ctx[:tenant],
            host_context: ctx[:host_context],
            json_decoder: ctx.json_decoder
          }
          |> put_replay_context(inbound)

        {:ok, context}

      :error ->
        {:error, :invalid_signature}
    end
  end

  # Provider callbacks own admission. Opaque host context is never retained in errors.
  defp provider_verdict(provider, body, context, key, name, inbound) do
    provider.verify_signature(body, context, key)
    |> verification_result(inbound.replay_protection, name, context[:verification_time_ms])
  rescue
    _ -> {:error, Errors.from_reason(:unknown_error, provider: name)}
  catch
    _, _ -> {:error, Errors.from_reason(:unknown_error, provider: name)}
  end

  defp verification_result({:error, _reason} = error, _policy, _name, _time), do: error

  defp verification_result(result, {:signed_timestamp, _, _, _} = policy, name, time),
    do: signed_timestamp_result(result, policy, name, time || System.system_time(:millisecond))

  defp verification_result(:ok, _policy, _name, _time), do: {:ok, nil}
  defp verification_result({:ok, facts}, _policy, name, _time), do: checked_facts(facts, name)

  defp verification_result(_result, _policy, name, _time),
    do: {:error, Errors.from_reason(:unknown_error, provider: name)}

  defp signed_timestamp_result({:ok, %SignedTimestamp{} = projection}, policy, name, time) do
    with true <- SignedTimestamp.valid_time?(projection.unix_ms),
         :ok <- signed_timestamp_fresh(projection.unix_ms, policy, time),
         {:ok, _facts} <- checked_projection_facts(projection.facts, name) do
      {:ok, projection}
    else
      false -> {:error, :invalid_signature}
      error -> error
    end
  end

  defp signed_timestamp_result(_result, _policy, _name, _time), do: {:error, :invalid_signature}

  defp signed_timestamp_fresh(unix_ms, policy, time \\ System.system_time(:millisecond)) do
    if SignedTimestamp.fresh?(unix_ms, time, policy),
      do: :ok,
      else: {:error, :stale_timestamp}
  end

  defp checked_projection_facts(nil, _name), do: {:ok, nil}
  defp checked_projection_facts(facts, name), do: checked_facts(facts, name)

  defp checked_facts(facts, name) do
    if VerifiedFacts.valid?(facts),
      do: {:ok, facts},
      else: {:error, Errors.from_reason(:unknown_error, provider: name)}
  end

  # A host map passes through unchanged, as in 2.x (its own construction
  # decided how repeated lines were kept); `header_list` carries its binary
  # entries only. An ordered list keeps every line for
  # `header_list` and joins repeated names with ", " (RFC 9110 field-line
  # combination) for the map. Anything else is not a header set: fail closed.
  defp request_headers(nil), do: {:ok, %{}, []}

  defp request_headers(headers) when is_map(headers) do
    lines =
      for {name, value} when is_binary(name) and is_binary(value) <- headers, do: {name, value}

    {:ok, headers, lines}
  end

  defp request_headers(headers) when is_list(headers) do
    with {:ok, lines} <- header_lines(headers, []) do
      map =
        lines
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {name, values} -> {name, Enum.join(values, ", ")} end)

      {:ok, map, lines}
    end
  end

  defp request_headers(_headers), do: :error

  defp header_lines([], lines), do: {:ok, Enum.reverse(lines)}

  defp header_lines([{name, value} | rest], lines) when is_binary(name) and is_binary(value),
    do: header_lines(rest, [{String.downcase(name, :ascii), value} | lines])

  defp header_lines(_headers, _lines), do: :error

  # The rotation overlap: when the declaration carries a previous_secret
  # source, a failing current-key verification retries the rotated-out key
  # so both keys verify until the option is removed (the window's end).
  # When both fail, the current key's failure is the answer unless it is an
  # invalid signature and the previous key could not be checked at all (an
  # unavailable, unknown or wrong-kind key, or an unrecognized failure):
  # then the previous key's failure is reported, as
  # `AshHooks.Provider.Signature.verification_result/1` ranks a key list, so
  # a request signed with the previous key is never answered as forged.
  defp verify_with_previous(
         _provider,
         _raw_body,
         _verify_ctx,
         %{previous_secret: nil},
         reason,
         name
       ) do
    {:error, Errors.from_reason(reason, provider: name)}
  end

  defp verify_with_previous(provider, raw_body, verify_ctx, inbound, reason, name) do
    case resolve_previous_secret(inbound, %{tenant: verify_ctx[:tenant]}) do
      {:ok, previous} ->
        case provider_verdict(provider, raw_body, verify_ctx, previous, name, inbound) do
          {:ok, facts} -> {:ok, facts}
          {:error, %UnknownError{}} = error -> error
          previous_result -> {:error, overlap_failure(reason, previous_result, name)}
        end

      _no_previous ->
        {:error, Errors.from_reason(reason, provider: name)}
    end
  end

  defp overlap_failure(reason, previous_result, name) do
    current = Errors.from_reason(reason, provider: name)

    {:error, previous_reason} = previous_result
    previous = Errors.from_reason(previous_reason, provider: name)

    if is_struct(current, InvalidSignature) and not is_struct(previous, InvalidSignature),
      do: previous,
      else: current
  end

  defp resolve_previous_secret(%{previous_secret: source}, ctx) do
    tenant = ctx[:tenant]

    case source do
      {m, f, a} ->
        apply(m, f, a) |> as_secret()

      {:app_env, [app | keys]} ->
        value = env_walk(keys, Application.get_all_env(app))
        as_secret(if is_binary(value), do: {:ok, value}, else: value)

      fun when is_function(fun, 0) ->
        fun.() |> as_secret()

      fun when is_function(fun, 1) and not is_nil(tenant) ->
        fun.(tenant) |> as_secret()

      _ ->
        {:error, :no_webhook_secret}
    end
  end

  defp as_secret({:ok, secret}) when is_binary(secret) and secret != "", do: {:ok, secret}
  defp as_secret(_), do: {:error, :no_webhook_secret}

  # an app_env walk that steps off the tree (a missing intermediate key)
  # resolves nothing, never a crash on operator config
  defp env_walk(_keys, nil), do: nil
  defp env_walk([], acc), do: acc
  defp env_walk([key | rest], acc) when is_list(acc), do: env_walk(rest, Keyword.get(acc, key))
  defp env_walk(_keys, _not_a_keyword), do: nil

  defp put_replay_context(verify_ctx, %{replay_protection: {:signed_timestamp, _, _, _}}),
    do: Map.put(verify_ctx, :signed_timestamp?, true)

  defp put_replay_context(verify_ctx, %{replay_window_seconds: nil}), do: verify_ctx

  defp put_replay_context(verify_ctx, %{replay_window_seconds: window}),
    do: Map.put(verify_ctx, :replay_window_seconds, window)

  # Scope carries values for the DECLARED slots and nothing else: keys are
  # taken by allowlist, so caller scope data can never overwrite the
  # verified ledger identity fields, and unknown keys
  # are rejected rather than silently shaping the ingest input.
  defp cast_scope(resource, supplied, mode \\ :complete) do
    scope = Map.new(supplied || %{})
    declared = AshHooks.InboundDelivery.Info.inbound_delivery_scope_identity!(resource)
    known = Enum.flat_map(declared, &[&1, Atom.to_string(&1)])

    if Enum.any?(Map.keys(scope), &(&1 not in known)) do
      {:error,
       MalformedPayload.exception(
         detail: "unknown scope keys: scope carries only declared scope_identity slots"
       )}
    else
      selected =
        if mode == :partial,
          do:
            Enum.filter(
              declared,
              &(Map.has_key?(scope, &1) or Map.has_key?(scope, Atom.to_string(&1)))
            ),
          else: declared

      Enum.reduce_while(selected, {:ok, %{}}, &cast_scope_value(resource, scope, &1, &2))
    end
  end

  defp cast_scope_value(resource, scope, name, {:ok, values}) do
    value = Map.get(scope, name, Map.get(scope, Atom.to_string(name)))
    attribute = Ash.Resource.Info.attribute(resource, name)

    with false <- is_nil(value),
         {:ok, cast} <- Ash.Type.cast_input(attribute.type, value, attribute.constraints),
         {:ok, cast} <- Ash.Type.apply_constraints(attribute.type, cast, attribute.constraints),
         false <- is_nil(cast) do
      {:cont, {:ok, Map.put(values, name, cast)}}
    else
      _ ->
        {:halt,
         {:error,
          MalformedPayload.exception(
            detail: "missing or invalid scope value for #{inspect(name)}"
          )}}
    end
  end

  defp content_digest(raw_body),
    do: :crypto.hash(:sha256, raw_body) |> Base.encode16(case: :lower)

  defp external_event_id(%{event_id: extractor}, _provider, payload, digest, _name, _context)
       when is_function(extractor, 1) do
    id =
      case extractor.(payload) do
        # Preserve the established host-extractor contract: invalid results
        # use the raw digest, and overlong strings hash to the bounded column.
        {:ok, id} when is_binary(id) and byte_size(id) <= 255 -> id
        {:ok, id} when is_binary(id) -> content_digest(id)
        _else -> digest
      end

    {:ok, id}
  end

  defp external_event_id(_inbound, provider, payload, digest, name, context) do
    case Provider.event_identity(provider, payload, context) do
      :not_supported ->
        {:ok, digest}

      {:ok, id} when is_binary(id) and byte_size(id) > 0 and byte_size(id) <= 255 ->
        {:ok, id}

      _invalid_result ->
        provider_identity_error(name)
    end
  end

  defp provider_identity_error(name) do
    {:error,
     MalformedPayload.exception(
       provider: name,
       detail: "provider event identity callback rejected the decoded payload"
     )}
  end

  defp type_string({:ok, type}) when is_atom(type), do: Atom.to_string(type)
  defp type_string(_), do: nil

  # error_class is a bounded classification field, never an arbitrary dump:
  # binaries truncate, atoms name themselves, and structures (which can carry
  # payloads or secrets) classify without their contents. The attribute itself carries no max_length; the cap bounds
  # what reaches the TEXT column in any counting mode. Invalid UTF-8
  # collapses to the [binary] placeholder (the redaction floor's convention):
  # the :string write would reject invalid bytes and the failure would never
  # be recorded, leaving the delivery re-drivable.
  defp error_class_string(term) when is_binary(term) do
    if String.valid?(term), do: AshHooks.BoundedText.cap(term, 255), else: "[binary]"
  end

  defp error_class_string(term) when is_atom(term), do: Atom.to_string(term)
  defp error_class_string(_term), do: "unclassified"

  # Second-truncated UTC: sqlite stores TEXT ISO8601 and compares lexically;
  # uniform (fraction-less) precision keeps lexical == chronological.
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp lease_seconds(resource) do
    Extension.get_opt(
      resource,
      [:inbound_delivery],
      :lease_seconds,
      @lease_default_seconds
    )
  end
end
