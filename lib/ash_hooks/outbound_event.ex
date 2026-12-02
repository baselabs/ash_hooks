# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundEvent do
  @moduledoc """
  Turns the consumer's resource into the outbound EVENT log: exactly one
  row per dispatched event (its id, type, declared payload version, time,
  and exact payload bytes), recorded whether or not any endpoint was
  enabled (or existed), with its own retention.


  <!-- not-run: These fragments require a host event resource and the enclosing producer declaration. -->

      use Ash.Resource,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshHooks.OutboundEvent]

      # and on the emitting resource's declaration:
      outbound :order_paid do
        events MyApp.OutboundEvent
      end

  The dispatcher writes through the injected `:record` machine action (an
  idempotent no-touch upsert on the event id); a log write failure never
  stops the fanout; it surfaces as `[:ash_hooks, :event, :record_failed]`
  telemetry. The delivery ledger remains the delivery contract; this log
  is the source of record for what was EMITTED, the answer behind "what
  did we send, ever, that endpoint X never received?".

  Rows carry the exact payload bytes you dispatched; govern read access
  with your own policies. The resource needs `timestamps()` (the event's
  time is `inserted_at`), and your migration carries the table plus the
  `unique_event` index on `[:event_uuid]`.

  Enable `outbound_event do replay_context(:on) end` to record context
  for filtered replay and payload-version pins. Migrate the event table to
  add the nullable `:replay_context` map column before enabling it. The
  default is `:off`. The column stores only metadata keys listed in the
  declaration's subscription resource `filter_attributes`, the list of
  keys covered at capture, and payload-version information.

  Metadata
  uses the outbox's portable JSON limits (32 levels and 1 MiB). If it
  cannot be captured within those limits, the event is still logged.

  Policy obligation: protect the injected `:record` create and `:prune`
  destroy actions wherever your domain exposes the resource; the
  runtime's internal calls bypass authorization by design.
  """

  require Ash.Query

  alias AshHooks.{Catalog, Delivery, Dispatcher, Event, Keyset, PrimaryKey, Tenancy}
  alias AshHooks.Errors.Unknown.UnknownError
  alias AshHooks.OutboundOutbox.Metadata
  alias Spark.Dsl.Extension

  # ────────────────────────── queries + retention ──────────────────────────

  @typedoc "Filters, pagination, and Ash read options for the outbound event log."
  @type list_options :: [
          event_type: String.t(),
          event_uuid: String.t(),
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
  Lists logged events by filter with keyset pagination (newest first).

  Options: `:event_type`, `:event_uuid`, `:from` / `:to` (`DateTime`
  bounds on `inserted_at`, inclusive), `:limit` (positive requested page size,
  default 50), `:after` (the previous page's cursor), and `:tenant` (the tenancy
  pre-flight applies).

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
    with {:ok, opts} <- AshHooks.Phase.validate_read_options(opts),
         {:ok, tenant} <- AshHooks.Phase.read_tenant(resource, opts),
         :ok <- require_timestamps(resource) do
      resource
      |> Ash.Query.new()
      |> list_filters(opts)
      |> Keyset.read_page(opts, :inserted_at, tenant)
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
             "(and the columns to its migration) to use the event log"
       )}
    end
  end

  defp list_filters(query, opts) do
    query
    |> optional_eq(:event_type, opts[:event_type])
    |> optional_eq(:event_uuid, opts[:event_uuid])
    |> time_range(opts[:from], opts[:to])
  end

  defp optional_eq(query, _field, nil), do: query

  defp optional_eq(query, field, value) do
    require Ash.Expr
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref == ^value)
    Ash.Query.filter(query, ^expression)
  end

  defp time_range(query, nil, nil), do: query

  defp time_range(query, from, to) do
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

  @cutoff_options Spark.Options.new!(older_than: [type: {:struct, DateTime}, required: true])

  @doc """
  The event log's own retention hook: deletes logged events older than
  `older_than`, by `inserted_at`, in batches (`:batch_size`, default 500).
  Returns `{:ok, deleted_count}`.
  """
  @spec prune(module(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune(resource, opts) do
    cutoff_opts = Keyword.take(opts, [:older_than])

    with {:ok, cutoff} <- Spark.Options.validate(cutoff_opts, @cutoff_options),
         older_than = DateTime.truncate(cutoff[:older_than], :microsecond),
         {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         :ok <- require_timestamps(resource) do
      prune_batches(resource, older_than, tenant, Keyword.get(opts, :batch_size, 500), 0)
    end
  end

  defp prune_batches(resource, older_than, tenant, batch_size, total)
       when is_integer(batch_size) and batch_size > 0 and batch_size <= 5_000 do
    result =
      AshHooks.Phase.bulk(
        resource
        |> Ash.Query.filter(inserted_at < ^older_than)
        |> Ash.Query.limit(batch_size),
        tenant,
        &Ash.bulk_destroy(&1, :prune, %{},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: []} ->
        {:ok, total}

      %Ash.BulkResult{status: :success, records: rows} when length(rows) < batch_size ->
        {:ok, total + length(rows)}

      %Ash.BulkResult{status: :success, records: rows} ->
        prune_batches(resource, older_than, tenant, batch_size, total + length(rows))

      %Ash.BulkResult{} = result ->
        {:error, List.first(result.errors || []) || result}
    end
  end

  defp prune_batches(_resource, _older_than, _tenant, _batch_size, _total),
    do: {:error, :invalid_batch_size}

  # ────────────────────────── replay ──────────────────────────

  @doc false
  def capture_context(subscriptions, event) do
    keys =
      subscriptions
      |> Extension.get_opt([:subscription], :filter_attributes, [])
      |> Enum.map(&Atom.to_string/1)
      |> Enum.uniq()

    projected = Map.take(event.metadata, keys)

    with {:ok, encoded} <- Metadata.encode(projected),
         {:ok, _bounded_keys} <- Metadata.encode(%{"keys" => keys}) do
      %{
        metadata_json: encoded,
        captured_keys: keys,
        complete: projected === event.metadata,
        event_version: event.version
      }
    else
      :error -> %{complete: false, event_version: event.version}
    end
  end

  @rate_options Spark.Options.new!(per_second: [type: :pos_integer])

  @doc """
  Replays selected logged events to one endpoint, preserving event IDs.

  Options: required `:deliveries`, `:endpoints`, `:requested_by`, and
  `declaration: {Emitter, :event_name}` identifying the outbound declaration.
  The declaration must use the supplied event log, deliveries, and endpoints.
  Optional: `:enqueue`, `:enqueue_key`, `:tenant`, `:event_uuid`, `:event_type`,
  `:from`, `:to`, `:dry_run`, `:limit` (default 100, maximum 1,000), and
  `:per_second` (positive integer, default 50).

  A missing delivery is created only for a currently enabled endpoint
  with an active subscription matching the event type, wildcard policy and
  captured metadata. The logged declaration source must match the requested
  declaration. Version and signing mode disagreements at the winning rank return
  `:conflicting_subscriptions`. An active, type-matching subscription
  that requires filters returns `:replay_metadata_unavailable` per event
  if the row predates capture, capture is off, the metadata exceeded
  the capture limits, or an incomplete capture omits a newly declared
  filter key. Unfiltered subscriptions can use those rows.

  A pin to the recorded payload version uses the logged bytes.
  A pin to another version uses
  the declaration's variant builder when the original event can be
  reconstructed. A pinned delivery without sufficient context returns
  `:replay_payload_unavailable`. Variant builders should compute bytes
  deterministically from the event.

  New deliveries store the declaration and enqueue route. The enqueue
  callback receives `(delivery, event)` with the selected payload.
  Enable `resend_tracking :on` to persist `last_resend_by` and `last_resend_at`.
  Existing terminal rows use `AshHooks.Delivery.resend/2` with the same tenant
  and requester. Nonterminal existing rows are skipped.

  Dry run returns `{:ok, %{count: n}}` for missing deliveries that pass
  the same checks. It writes nothing and does not enqueue or rearm rows.
  Normal replay returns `{:ok, %{created: n, re_sent: n, skipped: n, errors: list}}`.
  Skipped counts live, nonterminal deliveries and missing deliveries
  with no eligible endpoint or subscription. Failures append their
  error terms to `errors` in processing order. An enqueue failure is a
  failure, not a count: a created row's failed, raising or invalid
  enqueue marks it `:enqueue_failed` (as dispatch does) and appends
  `{:enqueue_failed, reason}`, or `{:mark_failed, reason}` when that mark
  fails; a re-armed terminal row whose enqueue fails stays re-armed and
  appends `{:enqueue_failed, reason}`. Both `reason` forms are the
  classification dispatch records. `reconcile_pending/3` recovers both. A delivery read error never
  causes an attempt to create a replay row. Batches are spaced one second
  apart according to `:per_second`. Repeated calls can select skipped or
  failed rows again. This API returns no pagination cursor.
  """
  @spec replay(module(), struct(), keyword()) ::
          {:ok,
           %{
             created: non_neg_integer(),
             re_sent: non_neg_integer(),
             skipped: non_neg_integer(),
             errors: [term()]
           }}
          | {:ok, %{count: non_neg_integer()}}
          | {:error, term()}
  def replay(resource, endpoint, opts) do
    with {:ok, _rate} <- Spark.Options.validate(Keyword.take(opts, [:per_second]), @rate_options),
         {:ok, requested_by} <- validate_requested_by(opts[:requested_by]),
         {:ok, deliveries} <- require_module(opts[:deliveries], :deliveries),
         {:ok, endpoints} <- require_module(opts[:endpoints], :endpoints),
         {:ok, tenant} <-
           Tenancy.resolve([resource, endpoint.__struct__, deliveries, endpoints], opts[:tenant]),
         {:ok, {emitter, name}, declaration} <-
           replay_declaration(resource, endpoint.__struct__, deliveries, endpoints, opts),
         {:ok, tenant} <- Tenancy.resolve([resource, declaration.subscriptions], tenant),
         {:ok, events} <- replay_targets(resource, opts, tenant),
         {:ok, route} <- AshHooks.OutboundBinding.route(opts[:enqueue], opts) do
      opts =
        Keyword.merge(opts,
          declaration: declaration,
          dispatch_source: AshHooks.OutboundBinding.source(emitter, name, endpoints),
          dispatch_route: route
        )

      run_event = &replay_one(&1, endpoint, deliveries, endpoints, requested_by, opts, tenant)

      if opts[:dry_run] do
        {:ok, %{count: Enum.count(events, &(run_event.(&1) == :created))}}
      else
        replay_events(events, run_event, opts[:per_second] || 50)
      end
    end
  end

  defp replay_events(events, run_event, per_second) do
    summary = %{created: 0, re_sent: 0, skipped: 0, errors: []}

    summary =
      events
      |> Enum.chunk_every(per_second)
      |> Enum.with_index()
      |> Enum.reduce(summary, fn {batch, index}, counts ->
        if index > 0, do: Process.sleep(1_000)

        Enum.reduce(batch, counts, fn logged, acc -> tally(acc, run_event.(logged)) end)
      end)

    {:ok, Map.update!(summary, :errors, &Enum.reverse/1)}
  end

  defp replay_one(logged, endpoint, deliveries, endpoints, requested_by, opts, tenant) do
    cond do
      logged.event_type != Atom.to_string(opts[:declaration].name) ->
        :skipped

      logged.dispatch_source != opts[:dispatch_source] ->
        {:error, :declaration_mismatch}

      true ->
        replay_bound(logged, endpoint, deliveries, endpoints, requested_by, opts, tenant)
    end
  end

  defp replay_bound(logged, endpoint, deliveries, endpoints, requested_by, opts, tenant) do
    case fetch_delivery(deliveries, endpoint, logged, tenant) do
      :missing ->
        replay_missing(logged, endpoint, deliveries, requested_by, opts, tenant)

      {:ok, row} when row.dispatch_source != logged.dispatch_source ->
        {:error, :declaration_mismatch}

      {:ok, %{status: status} = row} when status in [:succeeded, :dead_letter] ->
        if opts[:dry_run],
          do: :skipped,
          else: resend_terminal(row, requested_by, endpoints, opts, tenant)

      {:ok, _live_row} ->
        :skipped

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp replay_missing(logged, endpoint, deliveries, requested_by, opts, tenant) do
    entity = opts[:declaration]
    endpoint_id = PrimaryKey.scalar!(endpoint)

    with {:match, endpoint} <-
           Dispatcher.resolve_endpoint(endpoint.__struct__, endpoint_id, tenant),
         {:ok, event, context} <- replay_event(logged),
         {:ok, subscription, version, mode} <-
           Dispatcher.replay_subscription(entity, endpoint, event, context, tenant),
         {:ok, payload} <- replay_payload(event, entity, version, context) do
      if opts[:dry_run] do
        :created
      else
        event = %{event | payload: payload, version: version}
        selection = {subscription, mode}
        persist_replay(deliveries, endpoint, selection, event, requested_by, opts, tenant)
      end
    else
      :skip -> :skipped
      {:error, _reason} = error -> error
    end
  end

  defp persist_replay(deliveries, endpoint, subscription, event, requested_by, opts, tenant) do
    result =
      create_replay_row(deliveries, endpoint, subscription, event, requested_by, opts, tenant)

    with {:ok, row} <- result,
         :ok <- replay_row_binding(row, opts) do
      :telemetry.execute(
        [:ash_hooks, :delivery, :resend],
        %{},
        %{endpoint_id: row.endpoint_id, event_uuid: event.id, requested_by: requested_by}
      )

      replay_enqueue(deliveries, row, opts[:enqueue], tenant)
    end
  end

  defp replay_row_binding(row, opts) do
    cond do
      row.dispatch_source != opts[:dispatch_source] -> {:error, :declaration_mismatch}
      row.dispatch_route != opts[:dispatch_route] -> {:error, :dispatch_route_conflict}
      true -> :ok
    end
  end

  defp replay_enqueue(_deliveries, _row, nil, _tenant), do: :created

  defp replay_enqueue(deliveries, row, enqueue, tenant) do
    case Dispatcher.enqueue_persisted(deliveries, row, enqueue, tenant) do
      %{status: :created} -> :created
      %{status: status, error: reason} -> {:error, {status, reason}}
    end
  end

  defp replay_event(%resource{} = logged) do
    context =
      case {AshHooks.OutboundEvent.Info.outbound_event_replay_context!(resource),
            Map.get(logged, :replay_context)} do
        {:on, %{complete: complete} = context} when is_boolean(complete) -> context
        _ -> nil
      end

    with {:ok, event} <-
           Event.new(
             id: logged.event_uuid,
             type: logged.event_type,
             payload: logged.payload,
             version: logged.version
           ) do
      event = %{
        event
        | fact_id: logged.fact_id,
          metadata: decode_metadata(context)
      }

      {:ok, event, context}
    end
  end

  defp decode_metadata(%{metadata_json: encoded}) when is_binary(encoded) do
    case Jason.decode(encoded) do
      {:ok, metadata} when is_map(metadata) -> metadata
      _ -> nil
    end
  end

  defp decode_metadata(_context), do: nil

  defp replay_payload(event, entity, version, context) do
    if version == (event.version || entity.version) or
         (context && context.complete && is_map(event.metadata)) do
      Catalog.render(event, entity, version)
    else
      {:error, :replay_payload_unavailable}
    end
  end

  defp resend_terminal(row, requested_by, endpoints, opts, tenant) do
    case Delivery.resend(row,
           requested_by: requested_by,
           endpoints: endpoints,
           enqueue: opts[:enqueue],
           tenant: tenant
         ) do
      {:ok, %{enqueue: {:error, reason}}} -> {:error, {:enqueue_failed, reason}}
      {:ok, _} -> :re_sent
      {:error, reason} -> {:error, reason}
    end
  end

  defp tally(acc, {:error, reason}), do: Map.update!(acc, :errors, &[reason | &1])
  defp tally(acc, outcome), do: Map.update!(acc, outcome, &(&1 + 1))

  defp replay_declaration(resource, endpoint_module, deliveries, endpoints, opts)
       when endpoint_module == endpoints do
    case opts[:declaration] do
      {emitter, name} when is_atom(emitter) and is_atom(name) ->
        with %{events: ^resource, deliveries: ^deliveries} = entity <-
               AshHooks.Info.outbound(emitter, name),
             ^endpoints <-
               Extension.get_opt(entity.subscriptions, [:subscription], :endpoint_resource, nil) do
          {:ok, {emitter, name}, entity}
        else
          _ -> {:error, :declaration_mismatch}
        end

      _ ->
        {:error, :declaration_required}
    end
  end

  defp replay_declaration(_resource, _endpoint_module, _deliveries, _endpoints, _opts),
    do: {:error, :declaration_mismatch}

  defp fetch_delivery(deliveries, endpoint, logged, tenant) do
    require Ash.Expr

    ref = Ash.Expr.ref(:endpoint_id)
    uuid = Ash.Expr.ref(:event_uuid)

    expression =
      Ash.Expr.expr(^ref == ^PrimaryKey.scalar!(endpoint) and ^uuid == ^logged.event_uuid)

    AshHooks.Phase.run(
      deliveries
      |> Ash.Query.do_filter(expression),
      tenant,
      &Ash.read_one(&1, authorize?: false, tenant: tenant)
    )
    |> case do
      {:ok, nil} -> :missing
      {:ok, row} -> {:ok, row}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_replay_row(
         deliveries,
         endpoint,
         {subscription, mode},
         event,
         actor,
         opts,
         tenant
       ) do
    input =
      %{
        event_uuid: event.id,
        fact_id: event.fact_id,
        event_type: event.type,
        payload_version: event.version,
        endpoint_id: PrimaryKey.scalar!(endpoint),
        subscription_id: PrimaryKey.scalar!(subscription),
        signing_mode: mode,
        dispatch_source: opts[:dispatch_source],
        dispatch_route: opts[:dispatch_route]
      }
      |> Map.put(AshHooks.Info.payload_attribute(deliveries), event.payload)

    changeset =
      Ash.Changeset.for_create(deliveries, :dispatch, input, authorize?: false, tenant: tenant)

    changeset =
      if Ash.Resource.Info.attribute(deliveries, :last_resend_by) do
        Ash.Changeset.force_change_attributes(changeset,
          last_resend_by: actor,
          last_resend_at: DateTime.utc_now()
        )
      else
        changeset
      end

    AshHooks.Phase.run(deliveries, tenant, fn ->
      Ash.create(changeset,
        context: AshHooks.Phase.context(deliveries),
        authorize?: false,
        tenant: tenant
      )
    end)
  end

  defp replay_targets(resource, opts, tenant) do
    limit = Keyword.get(opts, :limit, 100)

    with :ok <- validate_replay_limit(limit) do
      cond do
        is_binary(uuid = opts[:event_uuid]) ->
          single_target(resource, uuid, tenant)

        is_binary(type = opts[:event_type]) ->
          AshHooks.Phase.run(
            resource
            |> Ash.Query.filter(event_type == ^type)
            |> replay_time_filters(opts)
            |> Ash.Query.sort(inserted_at: :asc)
            |> Ash.Query.limit(limit),
            tenant,
            &Ash.read(&1, authorize?: false, tenant: tenant)
          )

        true ->
          {:error, :event_filter_required}
      end
    end
  end

  defp replay_time_filters(query, opts) do
    query
    |> replay_bound(:inserted_at, opts[:from], :>=)
    |> replay_bound(:inserted_at, opts[:to], :<=)
  end

  defp replay_bound(query, _field, nil, _op), do: query

  defp replay_bound(query, field, bound, op) do
    require Ash.Expr
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref >= ^bound)
    expression = if op == :<=, do: Ash.Expr.expr(^ref <= ^bound), else: expression
    Ash.Query.filter(query, ^expression)
  end

  defp single_target(resource, uuid, tenant) do
    AshHooks.Phase.run(
      resource
      |> Ash.Query.filter(event_uuid == ^uuid),
      tenant,
      &Ash.read_one(&1, authorize?: false, tenant: tenant)
    )
    |> case do
      {:ok, nil} -> {:error, :event_not_found}
      {:ok, logged} -> {:ok, [logged]}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_replay_limit(limit) when is_integer(limit) and limit in 1..1_000, do: :ok
  defp validate_replay_limit(_invalid), do: {:error, :invalid_limit}

  defp validate_requested_by(requested_by)
       when is_binary(requested_by) and requested_by != "" and byte_size(requested_by) <= 255,
       do: {:ok, requested_by}

  defp validate_requested_by(_invalid), do: {:error, :requested_by_required}

  defp require_module(module, _name) when is_atom(module) and not is_nil(module),
    do: {:ok, module}

  defp require_module(_invalid, name),
    do: {:error, UnknownError.exception(error: "replay requires the #{inspect(name)} resource")}

  @section %Spark.Dsl.Section{
    name: :outbound_event,
    describe: "Configuration of the outbound event log.",
    schema: [
      replay_context: [
        type: {:in, [:off, :on]},
        default: :off,
        doc: "Persist the declared filter metadata and payload-version context for replay."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@section],
    transformers: [
      AshHooks.OutboundEvent.Transformers.AddEventFields,
      AshHooks.OutboundEvent.Transformers.AddEventIdentity,
      AshHooks.OutboundEvent.Transformers.AddEventActions
    ],
    verifiers: [AshHooks.Verifiers.InjectedAttributes, AshHooks.Verifiers.MultitenancyNoBypass]
end
