# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Dispatcher do
  @moduledoc """
  Creates one durable delivery for each matching enabled endpoint, then calls
  the configured queue callback. A failure for one endpoint does not stop
  the others.


  <!-- not-run: This dispatch fragment requires a host order, producer resource, and enqueue implementation. -->

      {:ok, event} =
        AshHooks.Event.new(
          type: :order_paid,
          occurred_at: order.paid_at,
          data: MyApp.OrderPaid.new!(order_id: order.id),
          # Deterministic: derived from the artifact's stable id, so a
          # re-fired producer matches the existing delivery row (the
          # {endpoint_id, event_uuid} dedup) instead of fanning out a
          # duplicate POST per sweep
          id: "msg_order-" <> order.id
        )

      AshHooks.dispatch(Order, :order_paid, event, enqueue: {MyRuntime, :enqueue})

  Each row stores two ownership identifiers. `dispatch_source` binds the row
  to this outbound declaration and endpoint resource. `dispatch_route` binds
  it to the enqueue callback. A duplicate with a different source or route
  fails explicitly; it cannot silently adopt another declaration or queue.
  Named callbacks and external captures normalize to one route. Anonymous
  callbacks need a stable `:enqueue_key` for periodic recovery. Without one,
  dispatch can enqueue immediately, but recovery reports `:unresolved_route`.

  The runtime contract:

    * every matching enabled endpoint gets a delivery row unique on
      `{endpoint_id, event_uuid}`. The worker's queue identity adds the
      complete delivery key, resource modules, source, route, and tenant;
    * the row persists before enqueue, including payload bytes,
      so a later runtime can sign and send from the ledger of record
      alone;
    * one endpoint's enqueue failure or raise records `:enqueue_failed`
      on its row and never stops the others (the fanout-isolation
      guarantee);
    * re-dispatching an `:enqueue_failed` event conditionally moves that row
      back to `:pending`; only the dispatcher that wins the update calls the
      enqueuer. Scheduled reconciliation uses a separate enqueue token and
      30-second lease, so a crashed claimant becomes recoverable without
      borrowing the send lease or retry schedule;
    * with no `:enqueue` configured the rows persist `:pending` and the
      results say `:deferred`; the durable ledger IS the source of
      truth; the delivery runtime (`AshHooks.Delivery`) drives pending
      rows from there.

  Global failures (unknown outbound declaration, an invalid event or enqueue
  route, missing DSL module options, or an unreadable subscription set) return
  `{:error, reason}`. If a later subscription page fails to load, earlier
  pages may already have admitted and enqueued deliveries. Re-dispatch with
  the same source and route reuses those rows by endpoint and event identity.

  Divergent pins or signing modes at the winning rank fail the affected
  endpoint. Subscriptions are read through the
  consumer's primary read action and endpoints through their resource's
  `get`. Internal dispatcher reads bypass authorization. Application policies
  govern exposed reads; only trusted application code should call dispatch.

  With `subscription.pausable :on`, paused subscriptions are skipped before
  endpoint resolution or delivery creation. Existing delivery rows continue
  through delivery and recovery; pausing does not cancel them.
  """

  require Ash.Expr
  require Ash.Query

  alias AshHooks.{
    Catalog,
    Event,
    Info,
    OutboundBinding,
    OutboundEvent,
    PrimaryKey,
    Subscription,
    Tenancy
  }

  alias AshHooks.Errors.Unknown.UnknownError
  alias AshHooks.Outbound.Message
  alias AshHooks.OutboundOutbox.Metadata
  alias AshHooks.PayloadCustody.Storage
  alias AshHooks.Subscription.Query
  alias AshHooks.Type.EventType
  alias Spark.Dsl.Extension

  @fanout_page_size 100

  @typedoc """
  The dispatch result contract (public since 1.2.0): one map per endpoint.
  """
  @type dispatch_result :: %{
          endpoint_id: term(),
          subscription_id: term(),
          status:
            :created
            | :duplicate
            | :deferred
            | :enqueue_failed
            | :mark_failed
            | :endpoint_error
            | :reconciled,
          error: term()
        }

  @doc """
  Fans one event out to every matching subscription's enabled endpoint.
  Returns `{:ok, results}`: one map per matching enabled endpoint, plus an
  `:endpoint_error` entry for each subscription whose endpoint lookup fails
  for a reason other than `NotFound`
  (`%{endpoint_id:, subscription_id:, status:, error:}` with `status` in
  `:created | :duplicate | :deferred | :enqueue_failed | :mark_failed |
  :endpoint_error`), or `{:error, reason}` for global failures.

  Options:

    * `:enqueue`: the enqueue seam: a 2-arity function
      (`fn delivery, event -> :ok | {:error, term}`) or a `{module, function}`
      pair applied as `apply(module, function, [delivery, event])`. The
      callback event carries the stored bytes, wire ID and payload version,
      with empty metadata. The worker macro uses `AshHooks.Delivery.run/2`.
      With no callback, dispatch persists `:pending` rows
      and returns `:deferred` results.
    * `:enqueue_key`: stable, nonempty binary (up to 512 bytes) or atom
      identity for an anonymous enqueue callback. Supply it when periodic
      recovery must reconstruct that route.
    * `:tenant`: the dispatch tenant. On multitenant resources (the
      tenancy contract: every touched resource declares attribute
      multitenancy over the same attribute) this scopes the fanout, the
      endpoint resolution, and every ledger write to the tenant; omitting
      it there is `{:error, :tenant_required}` before any data access.
      On single-tenant resources the option is inert.
  """
  @spec dispatch(module(), atom(), Event.t() | term(), keyword()) ::
          {:ok, [dispatch_result()]} | {:error, term()}
  def dispatch(resource, name, event, opts \\ []),
    do: dispatch_event(resource, name, event, opts, :fact, nil)

  @doc false
  def encode_event(resource, name, event, opts) do
    contracts = AshHooks.Payload.contracts(resource, name)

    with {:ok, entity} <- fetch_outbound(resource, name),
         {:ok, subs_mod} <- resolve_module(entity, :subscriptions),
         {:ok, deliv_mod} <- resolve_module(entity, :deliveries),
         {:ok, endpoint_mod} <- resolve_endpoint_resource(subs_mod),
         {:ok, tenant} <- resolve_tenant(entity, subs_mod, endpoint_mod, deliv_mod, opts),
         {:ok, message, decoded_base} <-
           represent(:fact, event, entity, contracts, deliv_mod, tenant),
         version = opts[:version] || message.version,
         :ok <- validate_pin(1, version, contracts),
         {:ok, payload} <-
           Catalog.render(message, entity, contracts, version, tenant, decoded_base) do
      {:ok, %{message | version: version, payload: payload}}
    end
  end

  defp resolve_tenant(entity, subs_mod, endpoint_mod, deliv_mod, opts) do
    Tenancy.resolve(
      Enum.reject([subs_mod, endpoint_mod, deliv_mod, entity.events], &is_nil/1),
      opts[:tenant]
    )
  end

  @doc false
  def dispatch_publication(resource, name, message, decoded_base, opts, progress),
    do:
      dispatch_event(
        resource,
        name,
        message,
        Keyword.put(opts, :outbox_admission?, true),
        {:wire, decoded_base},
        progress
      )

  defp dispatch_event(resource, name, event, opts, identity, progress) do
    contracts = AshHooks.Payload.contracts(resource, name)

    with {:ok, entity} <- fetch_outbound(resource, name),
         {:ok, subs_mod} <- resolve_module(entity, :subscriptions),
         {:ok, deliv_mod} <- resolve_module(entity, :deliveries),
         {:ok, endpoint_mod} <- resolve_endpoint_resource(subs_mod),
         {:ok, route} <- OutboundBinding.route(opts[:enqueue], opts),
         {:ok, tenant} <- resolve_tenant(entity, subs_mod, endpoint_mod, deliv_mod, opts),
         {:ok, message, decoded_base} <-
           represent(identity, event, entity, contracts, deliv_mod, tenant),
         {:ok, scope} <- payload_scope(identity, deliv_mod, message, opts),
         keys = Enum.uniq([:endpoint_id | Ash.Resource.Info.primary_key(subs_mod)]),
         query =
           subs_mod
           |> Query.select(message, entity.wildcard)
           |> Ash.Query.sort(keys)
           |> bounded_page(@fanout_page_size),
         {:ok, page} <- read_page(query, tenant) do
      binding = %{
        source: OutboundBinding.source(resource, name, endpoint_mod),
        route: route,
        contracts: contracts,
        decoded_base: decoded_base,
        payload_scope: scope
      }

      record_dispatched_event(entity, message, binding, tenant)

      dispatch = &dispatch_one(deliv_mod, message, &1, opts, entity, binding, tenant)

      admit = fn subscriptions, acc ->
        subscriptions
        |> Enum.filter(&(subscription_match(&1, message, entity.wildcard, :all) == :match))
        |> resolve_group(endpoint_mod, tenant, acc, dispatch)
      end

      dispatch_pages(query, Enum.reverse(keys), tenant, page, admit, progress, {nil, {[], []}})
    end
  end

  defp payload_scope({:wire, _decoded_base}, _deliveries, _message, opts),
    do: {:ok, opts[:payload_scope]}

  defp payload_scope(:fact, deliveries, message, _opts),
    do: Storage.scope(Storage.config(deliveries, :delivery), message.metadata)

  defp represent(
         {:wire, decoded_base},
         %Message{} = message,
         _entity,
         _contracts,
         _deliv_mod,
         _tenant
       ),
       do: {:ok, message, decoded_base}

  defp represent(:fact, %Event{} = event, entity, contracts, deliv_mod, tenant) do
    with {:ok, event} <- cast_event(event),
         :ok <- check_type_alignment(entity.name, event),
         :ok <- Metadata.validate(event.metadata),
         {:ok, wire_id} <- Event.wire_id(event, entity, deliv_mod, tenant),
         {:ok, message} <-
           Message.encode(event, contracts, event.version || entity.version, wire_id) do
      {:ok, message, Message.decode(message, contracts)}
    end
  end

  defp represent(:fact, event, _entity, _contracts, _deliv_mod, _tenant), do: cast_event(event)

  # The event log: exactly one row per dispatched event, best-effort; a
  # failed log write never stops the fanout (the delivery ledger remains
  # the delivery contract); it surfaces as telemetry instead.
  defp record_dispatched_event(entity, event, binding, tenant) do
    case Map.get(entity, :events) do
      nil ->
        :ok

      events_mod ->
        input = %{
          event_uuid: event.id,
          fact_id: event.fact_id,
          event_type: event.type,
          dispatch_source: binding.source,
          version: event.version || entity.version
        }

        storage = Storage.input(events_mod, :event_log, event.payload, binding.payload_scope)
        input = Map.merge(input, storage)

        input =
          if Extension.get_opt(events_mod, [:outbound_event], :replay_context, :off) == :on do
            context = OutboundEvent.capture_context(entity.subscriptions, event)
            Map.put(input, :replay_context, context)
          else
            input
          end

        case AshHooks.Phase.run(
               events_mod,
               tenant,
               &Ash.create(&1.resource, input,
                 context: AshHooks.Phase.context(events_mod),
                 action: :record,
                 authorize?: false,
                 tenant: tenant
               )
             ) do
          {:ok, _logged} ->
            :ok

          {:error, reason} ->
            :telemetry.execute(
              [:ash_hooks, :event, :record_failed],
              %{},
              %{
                event_uuid: event.id,
                reason: AshHooks.Telemetry.classify_token(reason)
              }
            )

            :ok
        end
    end
  end

  # The declaration resolves configuration (resource modules, signing-mode
  # default); the event's type routes subscriptions. Letting the two
  # diverge routes one declaration's resources at another type's
  # subscribers; fail closed on the mismatch.
  defp check_type_alignment(name, %Event{type: type}) do
    if type == Atom.to_string(name) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           "event type #{inspect(type)} does not match the outbound #{inspect(name)} declaration; dispatch through the declaration named for the type"
       )}
    end
  end

  # ────────────────────────── per-endpoint machine ──────────────────────────

  defp dispatch_one(
         deliv_mod,
         event,
         [{first, endpoint} | _] = matches,
         opts,
         entity,
         binding,
         tenant
       ) do
    endpoint_id = PrimaryKey.scalar!(endpoint)

    case fetch_delivery(deliv_mod, endpoint_id, event.id, tenant) do
      {:ok, row} ->
        dispatch_row(deliv_mod, row, :duplicate, binding, opts, tenant)

      :missing ->
        admit_endpoint(deliv_mod, event, matches, entity, binding, opts, tenant)

      {:error, reason} ->
        result(endpoint, first, :endpoint_error, reason)
    end
  rescue
    reason -> result(endpoint, first, :endpoint_error, error_string(reason))
  catch
    kind, reason -> result(endpoint, first, :endpoint_error, error_string({kind, reason}))
  end

  defp admit_endpoint(deliv_mod, event, matches, entity, binding, opts, tenant) do
    {first, endpoint} = hd(matches)

    with {:ok, subscription, version, mode} <-
           select_subscription(matches, event, entity, binding.contracts),
         {:ok, payload} <-
           Catalog.render(event, entity, binding.contracts, version, tenant, binding.decoded_base),
         {:ok, row, disposition} <-
           insert_delivery(
             deliv_mod,
             admission_input(event, subscription, endpoint, version, mode, binding, payload),
             tenant
           ) do
      dispatch_row(deliv_mod, row, disposition, binding, opts, tenant)
    else
      {:error, reason} -> result(endpoint, first, :endpoint_error, reason)
    end
  end

  defp dispatch_row(deliv_mod, row, disposition, binding, opts, tenant) do
    case validate_binding(row, binding) do
      :ok when disposition == :created ->
        result = enqueue(deliv_mod, row, opts, tenant)
        reconcile_result(row, result.status, result.error)

      :ok ->
        repair(deliv_mod, row, opts, tenant)

      {:error, reason} ->
        reconcile_result(row, :endpoint_error, reason)
    end
  end

  defp repair(deliv_mod, row, opts, tenant) do
    cond do
      opts[:outbox_admission?] ->
        result = readmit(deliv_mod, row, opts, tenant)
        reconcile_result(row, result.status, result.error)

      row.status == :enqueue_failed ->
        repair_dispatch(deliv_mod, row, opts, tenant)

      true ->
        reconcile_result(row, :duplicate, nil)
    end
  end

  # A failed enqueue gets one more attempt through the claim-then-enqueue CAS.
  defp repair_dispatch(deliv_mod, row, opts, tenant) do
    deliv_mod
    |> claim_for_enqueue_result(row, tenant)
    |> claimed_row(deliv_mod, row, tenant)
    |> case do
      {:won, reloaded} ->
        result = enqueue(deliv_mod, reloaded, opts, tenant)
        reconcile_result(reloaded, result.status, result.error)

      {:lost, :race} ->
        reconcile_result(row, :duplicate, nil)

      {:lost, reason} ->
        reconcile_result(row, :endpoint_error, reason)
    end
  end

  # {:won, row} | {:lost, :race} (another dispatcher flipped it first) |
  # {:lost, reason} (claim errored, or the reload after a won claim failed)
  defp claimed_row(%Ash.BulkResult{status: :success, records: [_]}, deliv_mod, row, tenant) do
    case reload(deliv_mod, row, tenant) do
      nil -> {:lost, :claim_lost_on_reload}
      reloaded -> {:won, reloaded}
    end
  end

  defp claimed_row(%Ash.BulkResult{status: :success, records: []}, _deliv_mod, _row, _tenant),
    do: {:lost, :race}

  defp claimed_row(other, _deliv_mod, _row_id, _tenant), do: {:lost, other}

  # The repair CAS: WHERE-gated on :enqueue_failed, so of N concurrent
  # re-dispatchers exactly one wins the :pending flip (bulk_update's
  # matched-records count is the win signal; the stale loser re-reads and
  # sees the row someone else already claimed).
  defp claim_for_enqueue_result(deliv_mod, row, tenant) do
    AshHooks.Contention.run(fn ->
      AshHooks.Phase.bulk(
        deliv_mod
        |> Ash.Query.do_filter(PrimaryKey.filter(row))
        |> Ash.Query.filter(status == :enqueue_failed),
        tenant,
        &Ash.bulk_update(&1, :requeue, %{},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )
    end)
  end

  defp admission_input(event, subscription, endpoint, version, mode, binding, payload) do
    %{
      event_uuid: event.id,
      fact_id: event.fact_id,
      event_type: event.type,
      payload_version: version,
      endpoint_id: PrimaryKey.scalar!(endpoint),
      subscription_id: PrimaryKey.scalar!(subscription),
      signing_mode: mode,
      dispatch_source: binding.source,
      dispatch_route: binding.route,
      payload: payload,
      payload_scope: binding.payload_scope
    }
  end

  defp insert_delivery(deliv_mod, input, tenant) do
    {payload, input} = Map.pop!(input, :payload)
    {scope, input} = Map.pop!(input, :payload_scope)
    input = Map.merge(input, Storage.input(deliv_mod, :delivery, payload, scope))

    if Info.writable_id?(deliv_mod) and Ash.Resource.Info.primary_key(deliv_mod) == [:id] do
      dispatch_with_supplied_id(deliv_mod, input, tenant)
    else
      create_pre_read_row(deliv_mod, input, tenant)
    end
  end

  defp dispatch_with_supplied_id(deliv_mod, input, tenant) do
    id = Ash.UUID.generate()

    with {:ok, row} <- create_dispatch_row(deliv_mod, Map.put(input, :id, id), tenant, []) do
      {:ok, row, if(row.id == id, do: :created, else: :duplicate)}
    end
  end

  defp create_pre_read_row(deliv_mod, input, tenant) do
    # The conflict key always has an event UUID. A false condition makes a
    # racing insert return the winner's row with skipped-upsert metadata.
    opts = [upsert_condition: Ash.Expr.expr(is_nil(event_uuid)), return_skipped_upsert?: true]

    case create_dispatch_row(deliv_mod, input, tenant, opts) do
      {:ok, %{__metadata__: %{upsert_skipped: true}} = row} -> {:ok, row, :duplicate}
      {:ok, row} -> {:ok, row, :created}
      {:error, _reason} = error -> error
    end
  end

  defp create_dispatch_row(deliv_mod, input, tenant, opts) do
    context = AshHooks.Phase.context(deliv_mod)
    opts = [context: context, action: :dispatch, authorize?: false, tenant: tenant] ++ opts

    AshHooks.Contention.run(fn ->
      AshHooks.Phase.run(deliv_mod, tenant, &Ash.create(&1.resource, input, opts))
    end)
  end

  defp fetch_delivery(deliv_mod, endpoint_id, event_uuid, tenant) do
    result =
      AshHooks.Contention.run(fn ->
        AshHooks.Phase.run(
          deliv_mod
          |> Ash.Query.filter(endpoint_id == ^endpoint_id and event_uuid == ^event_uuid),
          tenant,
          &Ash.read_one(&1, authorize?: false, tenant: tenant)
        )
      end)

    case result do
      {:ok, nil} -> :missing
      {:ok, row} -> {:ok, row}
      {:error, reason} -> {:error, reason}
    end
  end

  defp enqueue(deliv_mod, row, opts, tenant) do
    if opts[:outbox_admission?] && opts[:enqueue] do
      readmit(deliv_mod, row, opts, tenant)
    else
      enqueue_dispatch(deliv_mod, row, opts, tenant)
    end
  end

  # Replay creates its row outside dispatch; this applies the same
  # contained enqueue and :enqueue_failed marking to that persisted row.
  @doc false
  def enqueue_persisted(deliv_mod, row, enqueue, tenant),
    do: enqueue_dispatch(deliv_mod, row, [enqueue: enqueue], tenant)

  defp enqueue_dispatch(deliv_mod, row, opts, tenant) do
    case enqueue_result(opts[:enqueue], row, tenant) do
      :ok ->
        %{status: :created, error: nil}

      :deferred ->
        %{status: :deferred, error: nil}

      {:dead_letter, _settled, reason} ->
        enqueue_failed(row, reason)

      {:error, reason} ->
        case mark_enqueue_failed(deliv_mod, row, reason, tenant) do
          :ok ->
            enqueue_failed(row, reason)

          {:error, mark_error} ->
            %{status: :mark_failed, error: {:enqueue, reason, :mark, mark_error}}
        end
    end
  end

  defp enqueue_failed(row, reason) do
    :telemetry.execute(
      [:ash_hooks, :dispatch, :enqueue_failed],
      %{},
      %{endpoint_id: row.endpoint_id, event_uuid: row.event_uuid, reason: reason}
    )

    %{status: :enqueue_failed, error: reason}
  end

  defp readmit(deliv_mod, row, opts, tenant) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    cond do
      is_nil(opts[:enqueue]) ->
        %{status: :duplicate, error: nil}

      admission_settled?(row, now) ->
        %{status: :duplicate, error: nil}

      true ->
        cutoff = DateTime.add(now, 1, :second)

        case claim_enqueue(deliv_mod, row, cutoff, tenant) do
          {:ok, claimed} ->
            result =
              reconcile_enqueue_result(
                deliv_mod,
                claimed,
                enqueue_result(opts[:enqueue], claimed, tenant),
                tenant
              )

            Map.take(result, [:status, :error])

          {:error, reason} ->
            %{status: :endpoint_error, error: reason}
        end
    end
  end

  defp admission_settled?(row, now),
    do:
      row.status in [:succeeded, :dead_letter] or
        (is_nil(row.enqueue_token) and live_enqueue_lease?(row.enqueue_lease_expires_at, now)) or
        (row.status == :sending and live_enqueue_lease?(row.send_lease_expires_at, now))

  defp live_enqueue_lease?(nil, _now), do: false
  defp live_enqueue_lease?(lease, now), do: DateTime.compare(lease, now) == :gt

  defp result(endpoint, subscription, status, error) do
    %{
      endpoint_id: PrimaryKey.scalar!(endpoint),
      subscription_id: PrimaryKey.scalar!(subscription),
      status: status,
      error: error
    }
  end

  @doc false
  def enqueue_result(nil, _row, _tenant), do: :deferred

  def enqueue_result(enqueuer, row, tenant) when is_function(enqueuer, 2) do
    case Message.delivery(row, tenant) do
      {:ok, message} ->
        case safe_enqueuer(enqueuer, row, message) do
          :ok -> :ok
          {:error, reason} -> {:error, error_string(reason)}
          _other -> {:error, :invalid_enqueue_result}
        end

      {:error, reason} when reason in [:payload_custody_missing, :payload_custody_mismatch] ->
        dead_letter_lost_payload(row, reason, tenant)

      {:error, _reason} = error ->
        error
    end
  end

  def enqueue_result({m, f}, row, tenant) when is_atom(m) and is_atom(f) do
    enqueue_result(&apply(m, f, [&1, &2]), row, tenant)
  end

  # No later attempt can send bytes that custody lost. The fence covers the
  # state this enqueue attempt observed, so a concurrent owner wins.
  defp dead_letter_lost_payload(row, reason, tenant) do
    error = error_string(reason)

    fence =
      for field <- [:status, :attempt_token, :enqueue_token] do
        case Map.fetch!(row, field) do
          nil -> {field, [is_nil: true]}
          value -> {field, [eq: value]}
        end
      end

    result =
      AshHooks.Contention.run(fn ->
        AshHooks.Phase.bulk(
          row.__struct__
          |> Ash.Query.do_filter(PrimaryKey.filter(row))
          |> Ash.Query.do_filter(fence),
          tenant,
          &Ash.bulk_update(
            &1,
            :mark_send_failed,
            %{
              error: error,
              dead_letter?: true,
              response_status: row.response_status,
              response_snippet: row.response_snippet
            },
            authorize?: false,
            return_records?: true,
            return_errors?: true,
            strategy: [:atomic],
            tenant: tenant
          )
        )
      end)

    case bulk_one(result, :stale_row) do
      {:ok, settled} ->
        :telemetry.execute(
          [:ash_hooks, :delivery, :dead_letter],
          %{},
          %{
            endpoint_id: settled.endpoint_id,
            event_uuid: settled.event_uuid,
            reason: error,
            response_status: settled.response_status
          }
        )

        {:dead_letter, settled, reason}

      {:error, _stale} ->
        {:error, reason}
    end
  end

  defp safe_enqueuer(enqueuer, row, event) do
    enqueuer.(row, event)
  rescue
    reason -> {:error, {:raised, reason}}
  catch
    # exits (queue-client GenServer.call timeouts) and throws escape
    # `rescue`; they are enqueue failures like any other.
    :exit, reason -> {:error, {:exit, reason}}
    :throw, value -> {:error, {:throw, value}}
  end

  # Gated on :pending (the state an enqueue attempt owns): a late failure
  # can never overwrite a row a successful enqueue (or the send runtime)
  # already moved on.
  defp mark_enqueue_failed(deliv_mod, row, reason, tenant) do
    result =
      AshHooks.Contention.run(fn ->
        # the reason arrives ALREADY classified (enqueue_result applied
        # error_string); re-classifying would mangle the prefixed forms
        AshHooks.Phase.bulk(
          deliv_mod
          |> Ash.Query.do_filter(PrimaryKey.filter(row))
          |> Ash.Query.filter(status == :pending),
          tenant,
          &Ash.bulk_update(&1, :mark_enqueue_failed, %{error: reason},
            authorize?: false,
            return_records?: true,
            return_errors?: true,
            strategy: [:atomic],
            tenant: tenant
          )
        )
      end)

    case bulk_one(result, :stale_row) do
      {:ok, _row} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp reload(deliv_mod, row, tenant) do
    case AshHooks.Contention.run(fn ->
           AshHooks.Phase.run(
             deliv_mod
             |> Ash.Query.do_filter(PrimaryKey.filter(row)),
             tenant,
             &Ash.read_one(&1, authorize?: false, tenant: tenant)
           )
         end) do
      {:ok, row} when not is_nil(row) -> row
      _missing_or_error -> nil
    end
  end

  defp validate_binding(row, binding) do
    cond do
      row.dispatch_source != binding.source -> {:error, :dispatch_source_conflict}
      row.dispatch_route != binding.route -> {:error, :dispatch_route_conflict}
      true -> :ok
    end
  end

  # ────────────────────────── match + validate ──────────────────────────

  # The pre-flight needs the endpoint module too (the tenancy contract
  # spans every touched resource), so resolution moved out of the match;
  # an undeclared endpoint_resource is a global failure before data access.
  defp resolve_endpoint_resource(subs_mod) do
    case Extension.get_opt(subs_mod, [:subscription], :endpoint_resource, nil) do
      nil ->
        {:error,
         UnknownError.exception(
           error:
             "#{inspect(subs_mod)} declares no subscription.endpoint_resource, so the dispatcher cannot resolve endpoints"
         )}

      module when is_atom(module) ->
        {:ok, module}
    end
  end

  defp subscription_match(subscription, event, policy, coverage) do
    pausable? =
      Extension.get_opt(subscription.__struct__, [:subscription], :pausable, :off) == :on

    if (not pausable? or not subscription.paused) and
         Subscription.matches?(subscription, event.type, policy) do
      filter_match(subscription, event.metadata, coverage)
    else
      :skip
    end
  end

  defp filter_match(subscription, metadata, :all) when is_map(metadata) do
    if Subscription.matches_filters?(subscription, metadata), do: :match, else: :skip
  end

  defp filter_match(subscription, metadata, coverage) do
    case Map.get(subscription, :event_filters) do
      filters when is_map(filters) and not is_struct(filters) and map_size(filters) > 0 ->
        unavailable? =
          is_nil(metadata) or
            Enum.any?(filters, fn {key, _value} ->
              not MapSet.member?(coverage, to_string(key))
            end)

        if unavailable?,
          do: {:error, :replay_metadata_unavailable},
          else: filter_match(subscription, metadata, :all)

      _ ->
        filter_match(subscription, metadata || %{}, :all)
    end
  end

  @doc false
  def replay_subscription(entity, endpoint, event, context, tenant, contracts) do
    endpoint_id = PrimaryKey.scalar!(endpoint)

    coverage =
      case context do
        %{complete: true} -> :all
        %{captured_keys: keys} when is_list(keys) -> MapSet.new(keys)
        _ -> MapSet.new()
      end

    # A filter that needs an uncaptured key must reach the replay matcher.
    query_event = if coverage == :all, do: event, else: %{event | metadata: nil}

    query =
      entity.subscriptions
      |> Query.select(query_event, entity.wildcard)
      |> Ash.Query.filter(endpoint_id == ^endpoint_id)

    with {:ok, subscriptions} <- read_subscriptions(query, tenant),
         {:ok, matches} <-
           replay_matches(subscriptions, endpoint, event, entity.wildcard, coverage) do
      select_subscription(matches, event, entity, contracts)
    end
  end

  defp replay_matches(subscriptions, endpoint, event, policy, coverage) do
    Enum.reduce_while(subscriptions, {:ok, []}, fn subscription, {:ok, matches} ->
      case subscription_match(subscription, event, policy, coverage) do
        :match -> {:cont, {:ok, [{subscription, endpoint} | matches]}}
        :skip -> {:cont, {:ok, matches}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp read_subscriptions(query, tenant) do
    case read_page(query, tenant) do
      {:ok, subscriptions} -> collect_pages(subscriptions, [], query.resource, tenant)
      {:error, error} -> {:error, error}
    end
  end

  defp collect_pages(%{results: results, more?: true} = page, acc, resource, tenant) do
    result =
      AshHooks.Contention.run(fn ->
        AshHooks.Phase.run(resource, tenant, fn -> Ash.page(page, :next) end)
      end)

    with {:ok, next} <- result do
      collect_pages(next, [results | acc], resource, tenant)
    end
  end

  defp collect_pages(%{results: results}, acc, _resource, _tenant),
    do: {:ok, acc |> Enum.reverse() |> Enum.concat() |> Kernel.++(results)}

  defp collect_pages(subscriptions, [], _resource, _tenant) when is_list(subscriptions),
    do: {:ok, subscriptions}

  defp dispatch_pages(query, keys, tenant, page, admit, progress, state) do
    {rows, more?} = page_rows(page, @fanout_page_size)

    {carry, acc} =
      rows
      |> Enum.chunk_by(& &1.endpoint_id)
      |> Enum.reduce(state, fn [first | _] = group, {carry, acc} ->
        case carry do
          {id, prior} when id == first.endpoint_id ->
            {{id, Enum.reverse(group, prior)}, acc}

          _ ->
            {{first.endpoint_id, Enum.reverse(group)}, admit_group(carry, acc, admit)}
        end
      end)

    if more? do
      if progress, do: progress.()

      with {:ok, next} <- read_page(after_key(query, keys, List.last(rows)), tenant) do
        dispatch_pages(query, keys, tenant, next, admit, progress, {carry, acc})
      end
    else
      {errors, results} = admit_group(carry, acc, admit)
      if progress, do: progress.()
      {:ok, Enum.reverse(errors, Enum.reverse(results))}
    end
  end

  # The trailing group may continue on the next page. Keep its rows in
  # reverse order until its end so it needs only one endpoint resolution.
  defp admit_group(nil, acc, _admit), do: acc
  defp admit_group({_id, rows}, acc, admit), do: admit.(Enum.reverse(rows), acc)

  defp resolve_group([], _endpoint_mod, _tenant, acc, _dispatch), do: acc

  defp resolve_group(
         [first | _] = subscriptions,
         endpoint_mod,
         tenant,
         {errors, results},
         dispatch
       ) do
    case resolve_endpoint(endpoint_mod, first.endpoint_id, tenant) do
      {:match, endpoint} ->
        pairs = Enum.map(subscriptions, &{&1, endpoint})
        {errors, [dispatch.(pairs) | results]}

      :skip ->
        {errors, results}

      {:error, reason} ->
        errors = Enum.reduce(subscriptions, errors, &[entry(&1, reason) | &2])
        {errors, results}
    end
  end

  # A cross-tenant endpoint_id resolves NotFound under the dispatch's
  # tenant (the tenant filter rides the get) and classifies as the SAME
  # misconfiguration skip a gone endpoint gets: tenant-enforced, no new
  # outcome shape.
  @doc false
  def resolve_endpoint(endpoint_mod, endpoint_id, tenant) do
    case AshHooks.Contention.run(fn ->
           AshHooks.Phase.run(
             endpoint_mod,
             tenant,
             &Ash.get(&1.resource, endpoint_id,
               authorize?: false,
               tenant: tenant,
               context: AshHooks.Phase.context(endpoint_mod)
             )
           )
         end) do
      # the single enabled check: the injected status attribute or the
      # consumer-mapped switch; exactly one attribute decides
      {:ok, endpoint} ->
        if AshHooks.Endpoint.enabled?(endpoint), do: {:match, endpoint}, else: :skip

      {:error, %Ash.Error.Invalid{errors: reasons} = error} ->
        if Enum.all?(reasons, &is_struct(&1, Ash.Error.Query.NotFound)) do
          # a GONE endpoint row is a configuration state, not a failure:
          # skip by design (no row, no entry), same as disabled
          :skip
        else
          {:error, error}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp entry(subscription, error) do
    %{
      endpoint_id: subscription.endpoint_id,
      subscription_id: PrimaryKey.scalar!(subscription),
      status: :endpoint_error,
      error: error
    }
  end

  defp select_subscription([], _event, _entity, _contracts), do: :skip

  defp select_subscription(matches, event, entity, contracts) do
    ranks =
      matches
      |> Enum.map(fn {subscription, endpoint} ->
        {rank, version} = payload_pin(subscription, endpoint, event, entity)
        {rank, {subscription, version, signing_mode(subscription, entity)}}
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    rank = Enum.max(Map.keys(ranks))
    winners = Map.fetch!(ranks, rank)

    case Enum.uniq_by(winners, fn {_subscription, version, mode} -> {version, mode} end) do
      [_winner] ->
        {subscription, version, mode} =
          Enum.min_by(winners, fn {subscription, _, _} -> PrimaryKey.scalar!(subscription) end)

        with :ok <- validate_pin(rank, version, contracts), do: {:ok, subscription, version, mode}

      _conflict ->
        {:error, :conflicting_subscriptions}
    end
  end

  @doc false
  def validate_pin(rank, version, contracts) do
    if rank > 0 and not Map.has_key?(contracts, version),
      do: {:error, :unknown_pinned_version},
      else: :ok
  end

  @doc false
  def payload_pin(subscription, endpoint, event, entity) do
    pins = Map.get(subscription || %{}, :payload_pins) || []
    type = event.type

    pin =
      Enum.find_value(pins, fn
        %{event_type: ^type, version: version} -> version
        _other -> nil
      end)

    subscription_version = Map.get(subscription || %{}, :pinned_payload_version)
    endpoint_version = Map.get(endpoint, :pinned_payload_version)

    cond do
      pin -> {3, pin}
      subscription_version -> {2, subscription_version}
      endpoint_version -> {1, endpoint_version}
      true -> {0, event.version || entity.version}
    end
  end

  @doc false
  def signing_mode(subscription, entity),
    do: Map.get(subscription || %{}, :signing_mode) || entity.signing_mode || :standard

  # ────────────────────────── orphan-pending reconciliation ──────────────────────────

  # 5 minutes: far beyond any enqueue window, so a live enqueue cannot be
  # raced by a reconciler with the default cutoff (the ordering caveat the
  # tenancy design documents: a cutoff overlapping enqueue latency would
  # claim rows whose enqueue is merely slow; the CAS discipline itself is
  # the residual protection there).
  @reconcile_default_cutoff_seconds 300
  @reconcile_page_size 100
  @enqueue_lease_seconds 30

  @type reconciliation_result ::
          dispatch_result()
          | %{endpoint_id: nil, subscription_id: nil, status: :read_error, error: term()}

  @doc """
  Recovers source-owned delivery rows: stale `:pending`, `:enqueue_failed`,
  due `:failed_retryable`, expired `:sending`, and `:disable_pending`.
  Future retries and live send leases are ineligible.

  Each row is claimed with a separate enqueue token and a 30-second lease in the
  same atomic update that checks its state and due time. Successful durable
  admission releases the token and PARKS the enqueue lease for one 30-second
  horizon (the row stays unclaimable while concurrent sweeps from the same
  recovery window are in flight; a sweep inside that horizon sees the row as a
  contended `:duplicate`); the row's delivery state, attempts, retry time, send
  lease, and `last_error` diagnostic are preserved. A failed enqueue releases
  the claim fully and records its bounded error. A delivery whose payload
  custody bytes are missing or corrupt becomes `:dead_letter`. A crash leaves a
  reclaimable lease. The enqueue
  seam must remain idempotent because an external effect can occur before a
  crashed claimant clears its lease.

  Reconciliation validates the stored declaration source and route. A
  deferred unbound route may bind once to a named callback or to an anonymous
  callback carrying the same stable `:enqueue_key`. An unkeyed anonymous route
  returns `:unresolved_route` and is never rebound implicitly.

  Options: `:older_than` (staleness cutoff; default now minus 5 minutes),
  `:tenant` (the pre-flight applies), `:enqueue`, and `:enqueue_key`. The seam
  receives the event reconstructed from the row, never nil. The resource
  must carry `inserted_at` (the retention hooks' requirement).

  Keep the cutoff beyond normal enqueue latency. The default cutoff moves
  with the clock; periodic recovery is a host scheduling obligation.

  A read failure after a completed page adds a final `:read_error` entry with
  nil endpoint and subscription IDs. Earlier admissions remain in the result.
  """
  @spec reconcile_pending(module(), atom(), keyword()) ::
          {:ok, [reconciliation_result()]} | {:error, term()}
  def reconcile_pending(resource, name, opts \\ []) do
    with {:ok, entity} <- fetch_outbound(resource, name),
         {:ok, deliv_mod} <- resolve_module(entity, :deliveries),
         {:ok, subs_mod} <- resolve_module(entity, :subscriptions),
         {:ok, endpoint_mod} <- resolve_endpoint_resource(subs_mod),
         {:ok, route} <- OutboundBinding.route(opts[:enqueue], opts),
         {:ok, tenant} <-
           Tenancy.resolve([subs_mod, endpoint_mod, deliv_mod], opts[:tenant]),
         :ok <- require_timestamps(deliv_mod) do
      recovery_cutoff = cutoff(opts)
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      source = OutboundBinding.source(resource, name, endpoint_mod)
      keys = Ash.Resource.Info.primary_key(deliv_mod)

      query =
        deliv_mod
        |> Ash.Query.filter(dispatch_source == ^source)
        |> recovery_candidate_filter(recovery_cutoff, now)
        |> Ash.Query.sort(keys)
        |> bounded_page(@reconcile_page_size)

      reconcile_pages(query, Enum.reverse(keys), nil, tenant, [], fn row ->
        reconcile_one(deliv_mod, row, route, opts, recovery_cutoff, tenant)
      end)
    end
  end

  defp cutoff(opts) do
    DateTime.truncate(opts[:older_than] || default_cutoff(), :microsecond)
  end

  defp default_cutoff do
    DateTime.add(DateTime.utc_now(), -@reconcile_default_cutoff_seconds, :second)
  end

  defp require_timestamps(deliv_mod) do
    if Ash.Resource.Info.attribute(deliv_mod, :inserted_at) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           inspect(deliv_mod) <>
             " has no :inserted_at; add `timestamps()` to its attributes " <>
             "(and the columns to its migration) to use the retention hooks"
       )}
    end
  end

  defp reconcile_pages(query, reversed_keys, cursor, tenant, acc, reconcile) do
    result = read_page(after_key(query, reversed_keys, cursor), tenant)

    case result do
      {:ok, page} ->
        {rows, more?} = page_rows(page, @reconcile_page_size)
        acc = Enum.reduce(rows, acc, fn row, acc -> [reconcile.(row) | acc] end)

        if more? do
          reconcile_pages(query, reversed_keys, List.last(rows), tenant, acc, reconcile)
        else
          {:ok, Enum.reverse(acc)}
        end

      {:error, _} when acc == [] ->
        result

      {:error, reason} ->
        error = %{endpoint_id: nil, subscription_id: nil, status: :read_error, error: reason}
        {:ok, Enum.reverse([error | acc])}
    end
  end

  defp read_page(query, tenant) do
    AshHooks.Contention.run(fn ->
      AshHooks.Phase.run(query, tenant, &Ash.read(&1, authorize?: false, tenant: tenant))
    end)
  end

  # Ash calculates more? from the page request. A smaller raw query limit
  # would truncate the lookahead when the read action has a larger default.
  defp bounded_page(query, limit) do
    case Ash.Resource.Info.primary_action(query.resource, :read) do
      %{pagination: %{}} -> Ash.Query.page(query, limit: limit)
      _ -> Ash.Query.limit(query, limit)
    end
  end

  defp page_rows(%{results: rows, more?: more?}, _limit), do: {rows, more?}
  defp page_rows(rows, limit) when is_list(rows), do: {rows, length(rows) == limit}

  # Pause and enqueue can remove rows from their candidate sets. Advance by
  # the full sort key even when a host action only offers offset pagination.
  defp after_key(query, _keys, nil), do: query

  defp after_key(query, reversed_keys, row) do
    predicate =
      Enum.reduce(reversed_keys, false, fn key, tail ->
        field = Ash.Expr.ref(key)
        value = Map.fetch!(row, key)
        Ash.Expr.expr(^field > ^value or (^field == ^value and ^tail))
      end)

    Ash.Query.do_filter(query, predicate)
  end

  defp recovery_candidate_filter(query, cutoff, now) do
    filters = [
      pending_recovery_filter(cutoff),
      Ash.Expr.expr(status in [:enqueue_failed, :disable_pending]),
      retry_recovery_filter(now),
      sending_recovery_filter(now)
    ]

    filter = Enum.reduce(filters, fn expression, acc -> Ash.Expr.expr(^acc or ^expression) end)
    Ash.Query.do_filter(query, filter)
  end

  defp pending_recovery_filter(cutoff),
    do: Ash.Expr.expr(status == :pending and inserted_at < ^cutoff)

  defp retry_recovery_filter(now),
    do:
      Ash.Expr.expr(
        status == :failed_retryable and
          (is_nil(next_attempt_at) or next_attempt_at <= ^now)
      )

  defp sending_recovery_filter(now),
    do:
      Ash.Expr.expr(
        status == :sending and
          (is_nil(send_lease_expires_at) or send_lease_expires_at <= ^now)
      )

  defp reconcile_one(deliv_mod, row, route, opts, cutoff, tenant) do
    with {:ok, row} <- bind_or_validate_route(deliv_mod, row, route, tenant),
         {:ok, claimed} <- claim_enqueue(deliv_mod, row, cutoff, tenant) do
      reconcile_claimed(deliv_mod, claimed, opts, tenant)
    else
      {:error, :enqueue_contended} -> reconcile_result(row, :duplicate, :enqueue_contended)
      {:error, reason} -> reconcile_result(row, :enqueue_failed, reason)
    end
  end

  defp reconcile_claimed(deliv_mod, claimed, opts, tenant) do
    reconcile_enqueue_result(
      deliv_mod,
      claimed,
      enqueue_result(opts[:enqueue], claimed, tenant),
      tenant
    )
  end

  defp reconcile_enqueue_result(deliv_mod, claimed, result, tenant) do
    case result do
      :ok ->
        # A successful release PRESERVES the row's failure diagnostic by replaying
        # its current value; re-admission is a transport event, not a delivery
        # outcome; only the {:error, _} branch (a fresh enqueue failure) writes a
        # new failure diagnostic.
        release_reconcile_claim(deliv_mod, claimed, claimed.last_error, :reconciled, nil, tenant)

      {:dead_letter, settled, reason} ->
        reconcile_result(settled, :enqueue_failed, reason)

      # enqueue_result already classified the reason; re-classifying would
      # collapse "throw: ..." and "exit: ..." to "unclassified", unlike dispatch
      {:error, reason} ->
        release_reconcile_claim(
          deliv_mod,
          claimed,
          if(is_binary(reason), do: reason, else: error_string(reason)),
          :enqueue_failed,
          reason,
          tenant
        )
    end
  end

  defp release_reconcile_claim(deliv_mod, claimed, error, status, reason, tenant) do
    # The park decision is the explicit enqueue outcome (:reconciled admitted
    # durably), never the error string, which on success carries the
    # PRESERVED diagnostic.
    enqueue_succeeded? = match?(:reconciled, status)

    case release_enqueue(deliv_mod, claimed, error, tenant, enqueue_succeeded?) do
      :ok -> reconcile_result(claimed, status, reason)
      {:error, release_reason} -> reconcile_result(claimed, :endpoint_error, release_reason)
    end
  end

  defp bind_or_validate_route(_deliv_mod, _row, route, _tenant)
       when route in ["v1:route:unbound", "v1:route:anonymous:unkeyed"],
       do: {:error, :unresolved_route}

  defp bind_or_validate_route(deliv_mod, row, route, tenant) do
    cond do
      row.dispatch_route == route ->
        {:ok, row}

      row.dispatch_route == OutboundBinding.unbound_route() ->
        result =
          AshHooks.Phase.bulk(
            deliv_mod
            |> Ash.Query.do_filter(PrimaryKey.filter(row))
            |> Ash.Query.filter(
              dispatch_source == ^row.dispatch_source and
                dispatch_route == ^OutboundBinding.unbound_route()
            ),
            tenant,
            &Ash.bulk_update(&1, :bind_dispatch_route, %{dispatch_route: route},
              authorize?: false,
              return_records?: true,
              return_errors?: true,
              strategy: [:atomic],
              tenant: tenant
            )
          )

        bulk_one(result, :dispatch_route_conflict)

      row.dispatch_route == OutboundBinding.unkeyed_route() ->
        {:error, :unresolved_route}

      true ->
        {:error, :dispatch_route_conflict}
    end
  end

  defp claim_enqueue(deliv_mod, row, cutoff, tenant) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    token = Ash.UUID.generate()
    lease = DateTime.add(now, @enqueue_lease_seconds, :second)

    result =
      AshHooks.Phase.bulk(
        deliv_mod
        |> Ash.Query.do_filter(PrimaryKey.filter(row))
        |> Ash.Query.filter(
          dispatch_source == ^row.dispatch_source and dispatch_route == ^row.dispatch_route and
            (is_nil(enqueue_lease_expires_at) or enqueue_lease_expires_at <= ^now)
        )
        |> recovery_state_filter(row.status, cutoff, now),
        tenant,
        &Ash.bulk_update(
          &1,
          :claim_enqueue,
          %{enqueue_token: token, enqueue_lease_expires_at: lease},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    bulk_one(result, :enqueue_contended)
  end

  defp recovery_state_filter(query, :pending, cutoff, _now),
    do: Ash.Query.filter(query, status == :pending and inserted_at < ^cutoff)

  defp recovery_state_filter(query, :enqueue_failed, _cutoff, _now),
    do: Ash.Query.filter(query, status == :enqueue_failed)

  defp recovery_state_filter(query, :failed_retryable, _cutoff, now),
    do:
      Ash.Query.filter(
        query,
        status == :failed_retryable and
          (is_nil(next_attempt_at) or next_attempt_at <= ^now)
      )

  defp recovery_state_filter(query, :sending, _cutoff, now),
    do:
      Ash.Query.filter(
        query,
        status == :sending and
          (is_nil(send_lease_expires_at) or send_lease_expires_at <= ^now)
      )

  defp recovery_state_filter(query, :disable_pending, _cutoff, _now),
    do: Ash.Query.filter(query, status == :disable_pending)

  defp release_enqueue(deliv_mod, row, error, tenant, enqueue_succeeded?) do
    # A SUCCESSFUL enqueue parks the lease for one horizon: the row stays
    # unclaimable while CONCURRENT sweeps from the same recovery window are
    # still in flight, so admission is exactly-once per recovery window at the
    # seam. The park decision is the explicit enqueue outcome, never the
    # error string, which on success carries the PRESERVED diagnostic. A
    # failed enqueue releases fully (the next sweep must re-claim it).
    parked =
      if enqueue_succeeded? do
        DateTime.add(
          DateTime.utc_now() |> DateTime.truncate(:microsecond),
          @enqueue_lease_seconds,
          :second
        )
      else
        nil
      end

    result =
      AshHooks.Phase.bulk(
        deliv_mod
        |> Ash.Query.do_filter(PrimaryKey.filter(row))
        |> Ash.Query.filter(
          dispatch_source == ^row.dispatch_source and enqueue_token == ^row.enqueue_token
        ),
        tenant,
        &Ash.bulk_update(
          &1,
          :release_enqueue,
          %{error: error, enqueue_lease_expires_at: parked},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case bulk_one(result, :stale_enqueue_claim) do
      {:ok, _row} ->
        :ok

      {:error, :stale_enqueue_claim} ->
        # A terminal/retryable outcome between claim and release CLEARS the
        # enqueue claim in the same statement, so the release matching zero
        # rows here means the worker already finished the row: benign
        # completion, never a release failure. Only a row that is STILL
        # live-claimed is a genuine stale claim.
        classify_stale_claim(deliv_mod, row, tenant)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp classify_stale_claim(deliv_mod, row, tenant) do
    case reload(deliv_mod, row, tenant) do
      # The claim was released by an outcome (terminal, retryable, or the stored
      # 410 obligation): benign completion. A live token is genuine contention;
      # a row that vanished or could not be reloaded is its own (distinguishable)
      # failure, never silently one of the other two.
      %{enqueue_token: nil} -> :ok
      %{} -> {:error, :stale_enqueue_claim}
      nil -> {:error, :enqueue_reload_failed}
    end
  end

  defp bulk_one(%Ash.BulkResult{status: :success, records: [row]}, _empty), do: {:ok, row}
  defp bulk_one(%Ash.BulkResult{status: :success, records: []}, empty), do: {:error, empty}

  defp bulk_one(%Ash.BulkResult{} = result, _empty),
    do: {:error, List.first(result.errors || []) || result}

  defp reconcile_result(row, status, error) do
    %{
      endpoint_id: row.endpoint_id,
      subscription_id: row.subscription_id,
      status: status,
      error: error
    }
  end

  # ────────────────────────── resolution ──────────────────────────

  defp fetch_outbound(resource, name) do
    case Info.outbound(resource, name) do
      nil ->
        {:error,
         UnknownError.exception(
           error:
             "no outbound #{inspect(name)} declaration on #{inspect(resource)}; add one under `webhooks`"
         )}

      entity ->
        {:ok, entity}
    end
  end

  # A struct is not proof of validation: callers can construct
  # %AshHooks.Event{} directly, bypassing Event.new/1's contract checks;
  # re-validate the fields (a dot-bearing id would otherwise persist and
  # break the signing delimiter invariant downstream).
  defp cast_event(%Event{} = event) do
    with :ok <- check_event_field(event.id, "id", &valid_event_id?/1),
         :ok <- check_event_field(event.type, "type", &EventType.valid?/1),
         :ok <- check_event_field(event.metadata, "metadata", &is_map/1),
         :ok <- check_event_field(event.version, "version", &valid_event_version?/1) do
      {:ok, event}
    end
  end

  defp cast_event(_other),
    do:
      {:error,
       UnknownError.exception(
         error: "event must be an %AshHooks.Event{}; build one with AshHooks.Event.new/1"
       )}

  defp check_event_field(value, name, predicate) do
    if predicate.(value) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           "event #{name} is invalid; build events through AshHooks.Event.new/1 (raw struct construction bypasses its validation)"
       )}
    end
  end

  # Byte bounds, not String.length (graphemes): the injected event_uuid /
  # event_type attributes carry max_length: 255, which under Ash 3.33's
  # :codepoints mode counts codepoints; a grapheme-counted guard passed
  # 255 combining-grapheme values the ledger then rejected, failing every
  # endpoint's :dispatch create. Bytes bound codepoints and graphemes
  # alike; the inbound side already bounds bytes (ingress external ids).
  defp valid_event_version?(nil), do: true
  defp valid_event_version?(version), do: is_integer(version) and version > 0

  defp valid_event_id?(id), do: Event.valid_id?(id)

  defp resolve_module(entity, key) do
    case Map.get(entity, key) do
      nil ->
        {:error,
         UnknownError.exception(
           error:
             "the outbound #{inspect(entity.name)} declaration is missing its #{inspect(key)} resource module; set `#{key}(Module)` under `outbound`"
         )}

      module when is_atom(module) ->
        {:ok, module}
    end
  end

  defp error_string({:raised, reason}), do: error_string(reason)

  # exit/throw reasons classify without their contents; a thrown term can
  # carry payload or secret material (the bounded-classification rule).
  # Byte cap so the 255 constraint holds in any counting mode.
  defp error_string({:exit, reason}) when is_atom(reason),
    do:
      ("exit: " <> AshHooks.Telemetry.classify_token(reason))
      |> AshHooks.BoundedText.cap(255)

  defp error_string({:exit, _reason}), do: "exit: unclassified"

  # contents route through the shared contents-free classifier (the
  # enqueue_failed EVENT and the ledger write share this floor; a thrown
  # or messaged term can carry secret material).
  # The cap covers the 7-byte prefix too: classify_token alone can return
  # 255, and "throw: " <> 255 violated last_error's max_length in every
  # counting mode, failing the enqueue-failure ledger write itself.
  defp error_string({:throw, value}) when is_binary(value),
    do: AshHooks.BoundedText.cap("throw: " <> AshHooks.Telemetry.classify_token(value), 255)

  defp error_string({:throw, _value}), do: "throw: unclassified"

  # Classification runs outside the seam's rescue, so it must be total: a
  # map that only claims to be an exception falls to the clause below, and an
  # exception whose message/1 throws or exits classifies without its contents.
  defp error_string(%module{__exception__: true} = exception) when is_atom(module) do
    AshHooks.Telemetry.classify_token(Exception.message(exception))
  catch
    _kind, _reason -> "unclassified"
  end

  defp error_string(term), do: AshHooks.Telemetry.classify_token(term)
end
