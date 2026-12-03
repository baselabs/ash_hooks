# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Outbox do
  @moduledoc false

  require Ash.Query

  alias Ash.Actions.Helpers
  alias AshHooks.Changes.Publish
  alias AshHooks.{Event, Info, OutboundBinding, Phase, PrimaryKey, RepoBinding, Tenancy}
  alias AshHooks.Outbound.Message
  alias AshHooks.OutboundOutbox.{Metadata, Notifier}
  alias AshHooks.Payload
  alias Spark.Dsl.Extension

  def option(resource, key),
    do: Map.get(AshHooks.OutboundOutbox.Info.outbox_options(resource), key)

  def publish(resource, declaration, event, opts) do
    tenant = opts[:tenant]

    with {:ok, catalog} <- catalog(resource),
         {:ok, entry} <- publication(resource, catalog, declaration, event, opts),
         {:ok, disposition, notifications} <- persist(resource, entry, opts) do
      observe_duplicate(entry, disposition)
      notify(resource, disposition, notifications, opts)
    else
      {:error, reason} = error ->
        emit(:publish, %{event_uuid: event_id(event)}, :refused, tenant, reason)
        error
    end
  end

  def publish_batch(resource, entries, opts) do
    with :ok <- validate_batch(entries),
         {:ok, catalog} <- catalog(resource),
         {:ok, publications} <- prepare_batch(resource, catalog, entries, opts),
         :ok <- validate_wire_ids(publications),
         {:ok, {dispositions, notifications}} <- persist_batch(resource, publications, opts) do
      publications
      |> Enum.zip(dispositions)
      |> Enum.each(fn {entry, disposition} -> observe_duplicate(entry, disposition) end)

      notify(resource, dispositions, notifications, opts)
    else
      {:error, reason} = error ->
        if Ash.DataLayer.in_transaction?(resource),
          do: Ash.DataLayer.rollback(resource, Publish.rollback_error(reason, opts)),
          else: error
    end
  end

  # A duplicate reports the result of comparing a retry. It has no commit
  # notification because it did not admit a publication.
  defp observe_duplicate(entry, :duplicate),
    do: emit(:publish, entry.input, :duplicate, entry.tenant)

  defp observe_duplicate(_entry, _disposition), do: :ok

  defp validate_batch([{{_emitter, _name}, %Event{id: fact_id}} | _] = entries) do
    collected =
      Enum.reduce_while(entries, MapSet.new(), fn
        {declaration, %Event{id: ^fact_id}}, seen ->
          if MapSet.member?(seen, declaration),
            do: {:halt, :error},
            else: {:cont, MapSet.put(seen, declaration)}

        _entry, _seen ->
          {:halt, :error}
      end)

    if collected != :error and Event.valid_id?(fact_id),
      do: :ok,
      else: {:error, :invalid_publication_batch}
  end

  defp validate_batch(_entries), do: {:error, :invalid_publication_batch}

  defp prepare_batch(resource, catalog, entries, opts) do
    Enum.reduce_while(entries, {:ok, []}, fn {declaration, event}, {:ok, acc} ->
      case publication(resource, catalog, declaration, event, opts) do
        {:ok, entry} ->
          {:cont, {:ok, [entry | acc]}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, publications} -> {:ok, Enum.reverse(publications)}
      {:error, _reason} = error -> error
    end
  end

  defp validate_wire_ids(publications) do
    ids = Enum.map(publications, & &1.input.event_uuid)
    if Enum.uniq(ids) == ids, do: :ok, else: {:error, :publication_id_collision}
  end

  defp persist_batch(resource, [%{tenant: tenant} | _] = publications, opts) do
    Phase.run(resource, tenant, fn ->
      persist_entries(resource, publications, opts)
    end)
  end

  defp persist_entries(resource, publications, opts) do
    publications
    |> Enum.reduce_while({:ok, [], []}, fn entry, acc ->
      persist_entry(resource, entry, opts, acc)
    end)
    |> case do
      {:ok, outcomes, notifications} ->
        {:ok, {Enum.reverse(outcomes), Enum.reverse(notifications)}}

      {:error, _reason} = error ->
        error
    end
  end

  defp persist_entry(resource, entry, opts, {:ok, outcomes, notifications}) do
    case persist(resource, entry, opts) do
      {:ok, outcome, emitted} ->
        {:cont, {:ok, [outcome | outcomes], Enum.reverse(emitted, notifications)}}

      {:error, _reason} = error ->
        {:halt, error}
    end
  end

  defp publication(resource, catalog, declaration, event, opts) do
    emit(:publish, %{event_uuid: event_id(event)}, :attempt, opts[:tenant])

    with {:ok, emitter, name, entity, endpoint} <- catalog_entry(catalog, declaration),
         {:ok, event} <- event(event, name),
         :ok <- Metadata.validate(event.metadata),
         {:ok, tenant} <- tenant(resource, entity, endpoint, opts),
         :ok <- atomicity(resource, opts[:caller_resource], opts),
         {:ok, route} <- publication_route(resource, Keyword.get(opts, :route, :default)),
         {:ok, id} <- Event.wire_id(event, entity, entity.deliveries, tenant),
         {:ok, existing} <- fetch(resource, id, tenant) do
      input = %{
        event_uuid: id,
        fact_id: event.id,
        event_type: event.type,
        metadata: event.metadata,
        format_version: 2,
        acceptance_token: Ash.UUID.generate(),
        next_attempt_at: now(),
        dispatch_source: OutboundBinding.source(emitter, name, endpoint),
        dispatch_route: route
      }

      entry = %{
        input: input,
        tenant: tenant,
        event: event,
        contracts: Payload.contracts(emitter, name)
      }

      prepare_version(entry, existing, event.version || entity.version)
    end
  end

  defp prepare_version(entry, nil, version) do
    with {:ok, input} <- encode_input(entry, version) do
      {:ok, %{entry | input: input}}
    end
  end

  defp prepare_version(entry, existing, _default) do
    with :ok <- compare_publication(entry, existing) do
      {:ok, Map.put(entry, :duplicate?, true)}
    end
  end

  defp encode_input(entry, version) do
    with {:ok, message} <-
           Message.encode(entry.event, entry.contracts, version, entry.input.event_uuid) do
      {:ok, Map.merge(entry.input, %{payload: message.payload, version: version})}
    end
  end

  defp catalog(resource) do
    entries =
      resource
      |> option(:declarations)
      |> Enum.flat_map(fn entry ->
        case declaration(entry) do
          {:ok, emitter, name, entity, endpoint} ->
            [{{emitter, name}, {:ok, emitter, name, entity, endpoint}}]

          {:error, :unknown_declaration} ->
            []
        end
      end)
      |> Map.new()

    types =
      Enum.map(entries, fn {{_, name}, {:ok, _, _, entity, _}} ->
        {entity.subscriptions, name}
      end)

    if Enum.uniq(types) == types,
      do: {:ok, entries},
      else: {:error, :duplicate_subscription_event_type}
  end

  defp catalog_entry(catalog, declaration),
    do: Map.get(catalog, declaration, {:error, :unknown_declaration})

  defp persist(_resource, %{duplicate?: true}, _opts), do: {:ok, :duplicate, []}

  defp persist(resource, entry, opts) do
    context = Map.merge(opts[:context] || %{}, Phase.context(resource))

    result =
      Ash.create(resource, entry.input,
        action: :publish,
        authorize?: false,
        tenant: entry.tenant,
        context: context,
        return_notifications?: true,
        rollback_on_error?: false
      )

    case result do
      {:ok, row, notifications} when row.acceptance_token == entry.input.acceptance_token ->
        notifications = Enum.flat_map(notifications, &route_notification(&1, resource, Notifier))
        {:ok, :accepted, notifications}

      {:ok, row, _notifications} ->
        with :ok <- compare_publication(entry, row), do: {:ok, :duplicate, []}

      {:error, _reason} = error ->
        error
    end
  end

  defp notify(resource, disposition, notifications, opts) do
    # Mirror Ash's notification modes, including host notifications. These
    # internal helpers are qualified at exact Ash 3.38.1 and in latest-Ash CI.
    cond do
      opts[:return_notifications?] ->
        {:ok, disposition, notifications}

      Process.get(:ash_started_transaction?) ->
        Helpers.queue_notifications(notifications)
        {:ok, disposition}

      true ->
        unsent = Ash.Notifier.notify(notifications)
        action = Ash.Resource.Info.action(resource, :publish)
        Helpers.warn_missed!(resource, action, %{resource_notifications: unsent})
        {:ok, disposition}
    end
  end

  defp route_notification(notification, resource, notifier) do
    targets = List.wrap(notification.for)

    if notification.resource == resource and notifier in targets do
      # An Ash transaction may be nested inside a raw repository transaction.
      # Our notifier checks physical commit before emitting its hint.
      own = %{notification | resource: nil, for: [notifier]}

      case List.delete(targets, notifier) do
        [] -> [own]
        other -> [%{notification | for: other}, own]
      end
    else
      [notification]
    end
  end

  defp compare_publication(entry, existing) do
    keys = [:dispatch_source, :dispatch_route, :event_type, :metadata]

    with true <- Map.take(existing, keys) === Map.take(entry.input, keys),
         true <- is_nil(entry.event.version) or existing.version == entry.event.version,
         {:ok, input} <- encode_input(entry, existing.version),
         true <- input.payload == existing.payload do
      :ok
    else
      _mismatch -> {:error, :publication_conflict}
    end
  end

  def atomicity(resource, caller, opts) do
    layer = Ash.DataLayer.data_layer(resource)

    cond do
      layer not in [AshPostgres.DataLayer, AshSqlite.DataLayer] or
          not Ash.DataLayer.can?(:transact, resource) ->
        {:error, :nontransactional_outbox}

      caller_mismatch?(caller, resource, layer) ->
        {:error, :publication_repository_mismatch}

      get_in(opts[:context] || %{}, [:data_layer, :repo]) not in [nil, Phase.repo(resource)] ->
        {:error, :publication_repository_mismatch}

      opts[:dynamic_repo] && opts[:dynamic_repo] != Phase.repo(resource).get_dynamic_repo() ->
        {:error, :publication_repository_mismatch}

      true ->
        :ok
    end
  end

  defp caller_mismatch?(nil, _resource, _layer), do: false

  defp caller_mismatch?(caller, resource, layer),
    do: Ash.DataLayer.data_layer(caller) != layer or Phase.repo(caller) != Phase.repo(resource)

  def fanout(resource, id, opts) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         :ok <- Phase.outside_transaction(resource) do
      case fetch(resource, id, tenant) do
        {:ok, nil} ->
          emit(:claim, %{event_uuid: id}, :missing, tenant)
          :missing

        {:ok, %{state: state} = row} when state in [:done, :failed] ->
          emit(:claim, row, state, tenant)
          state

        {:ok, row} ->
          claim(row, tenant, opts[:repo_binding])

        {:error, reason} ->
          emit(:claim, %{event_uuid: id}, :error, tenant, reason)
          {:error, reason}
      end
    end
  end

  defp claim(row, tenant, host_binding) do
    time = now()
    token = Ash.UUID.generate()
    lease = lease_expiry(row, time)

    row
    |> owned_query()
    |> Ash.Query.filter(
      state == :pending and (is_nil(next_attempt_at) or next_attempt_at <= ^time) and
        (is_nil(lease_expires_at) or lease_expires_at <= ^time)
    )
    |> update(:claim, %{claim_token: token, lease_expires_at: lease}, tenant)
    |> case do
      {:ok, nil} ->
        emit(:claim, row, :busy, tenant)
        :busy

      {:ok, claimed} ->
        emit(:publish, claimed, :accepted, tenant)
        emit(:claim, claimed, :claimed, tenant)
        run(claimed, tenant, host_binding)

      {:error, reason} ->
        emit(:claim, row, :error, tenant, reason)
        {:error, reason}
    end
  end

  defp run(row, tenant, host_binding) do
    owner = self()
    binding = RepoBinding.capture_child(dispatch_resources(row.__struct__), host_binding)

    reply = Process.alias()
    {pid, monitor} = spawn_monitor(fn -> run_child(owner, reply, binding, row, tenant) end)
    timeout = option(row.__struct__, :fanout_timeout)

    result = await_runner({pid, monitor, reply}, row, tenant, timeout)

    Process.unalias(reply)
    Process.demonitor(monitor, [:flush])

    case result do
      :stale -> stale_claim(row, tenant)
      {:renewal_failed, reason} -> {:error, {:publication_transition_failed, reason}}
      other -> complete(row, tenant, other)
    end
  end

  defp await_runner(runner, row, tenant, timeout) do
    receive_runner(
      runner,
      timeout,
      fn -> continue_runner(runner, row, tenant, timeout) end,
      fn -> await_stopped_runner(runner) end
    )
  end

  defp continue_runner({pid, monitor, reply} = runner, row, tenant, timeout) do
    with {:ok, %{lease_expires_at: lease} = renewed} <- renew(row, tenant),
         :gt <- DateTime.compare(lease, now()) do
      send(pid, {reply, :continue})
      await_runner(runner, renewed, tenant, timeout)
    else
      {:error, reason} ->
        stop_runner(pid, monitor)
        {:renewal_failed, reason}

      _expired_or_replaced ->
        stop_runner(pid, monitor)
        :stale
    end
  end

  defp await_stopped_runner({pid, monitor, _reply} = runner) do
    stop_runner(pid, monitor)

    # A result or an unacknowledged progress report can precede the DOWN.
    timed_out = fn -> {:error, :fanout_timeout} end
    receive_runner(runner, 0, timed_out, timed_out)
  end

  defp receive_runner({pid, monitor, reply}, timeout, on_progress, on_timeout) do
    receive do
      {^reply, :progress} -> on_progress.()
      {^reply, :result, result} -> result
      {:DOWN, ^monitor, :process, ^pid, _reason} -> {:error, :fanout_crashed}
    after
      timeout -> on_timeout.()
    end
  end

  defp stop_runner(pid, monitor) do
    Process.exit(pid, :kill)

    # Keep the publication claim until the runner has stopped.
    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  defp run_child(owner, reply, binding, row, tenant) do
    # The child installs its guardian before doing storage work, so owner death
    # cannot fall between starting the runner and establishing its ownership.
    runner = self()
    spawn(fn -> guard(owner, runner, reply) end)

    receive do
      {^reply, :guarded} -> :ok
    end

    progress = fn -> report_progress(reply) end

    result =
      with :ok <- RepoBinding.install_child(binding) do
        safely(fn -> dispatch(row, tenant, progress) end)
      end

    send(reply, {reply, :result, result})
  end

  defp report_progress(reply) do
    send(reply, {reply, :progress})

    # A page only starts after the owner has extended its live claim.
    receive do
      {^reply, :continue} -> :ok
    end
  end

  defp guard(owner, runner, reply) do
    owner_ref = Process.monitor(owner)
    runner_ref = Process.monitor(runner)
    send(runner, {reply, :guarded})

    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> Process.exit(runner, :kill)
      {:DOWN, ^runner_ref, :process, ^runner, _reason} -> :ok
    end
  end

  def dispatch_resources(resource) do
    resources =
      Enum.flat_map(option(resource, :declarations), fn entry ->
        case declaration(entry) do
          {:ok, emitter, _, entity, endpoint} ->
            [emitter, entity.subscriptions, entity.deliveries, entity.events, endpoint]

          {:error, :unknown_declaration} ->
            []
        end
      end)

    [resource | resources]
  end

  defp dispatch(row, tenant, progress) do
    with {:ok, emitter, name, _entity, _endpoint} <- stored_declaration(row),
         message = Message.publication(row, row.metadata),
         {:ok, decoded_base} <- publication_source(row, message, Payload.contracts(emitter, name)),
         {:ok, callback} <- stored_route(row) do
      AshHooks.Dispatcher.dispatch_publication(
        emitter,
        name,
        message,
        decoded_base,
        [tenant: tenant, enqueue: callback],
        progress
      )
    end
  end

  # A format-2 base error belongs to missing deliveries. Already-admitted
  # deliveries can still be recovered from their saved bytes.
  defp publication_source(%{format_version: 2}, message, contracts),
    do: {:ok, Message.decode(message, contracts)}

  defp publication_source(%{format_version: 1}, message, contracts) do
    with :ok <- Metadata.validate(message.metadata),
         true <-
           Event.valid_id?(message.id) and is_integer(message.version) and message.version > 0,
         {:ok, _data, _occurred_at} = decoded_base <- Message.decode(message, contracts) do
      {:ok, decoded_base}
    else
      {:error, :retired_payload_version} = error -> error
      _invalid -> {:error, :invalid_publication_content}
    end
  end

  defp publication_source(_row, _message, _contracts),
    do: {:error, :unsupported_publication_format}

  @permanent_failures [
    :unsupported_publication_format,
    :invalid_publication_content,
    :invalid_payload_data,
    :invalid_variant,
    :retired_payload_version
  ]

  defp complete(row, tenant, {:ok, results}) do
    failed =
      Enum.find(results, &(&1.error in @permanent_failures)) ||
        Enum.find(results, &(&1.status not in [:created, :duplicate, :reconciled, :deferred]))

    case failed do
      nil -> transition(row, tenant, :finish, %{completed_at: now()}, :done)
      result -> retry(row, tenant, result.error || :fanout_incomplete)
    end
  end

  defp complete(row, tenant, {:error, reason}), do: retry(row, tenant, reason)

  defp retry(row, tenant, reason) do
    error = AshHooks.Telemetry.classify_token(reason)

    if reason in @permanent_failures or
         row.attempts >= option(row.__struct__, :fanout_max_attempts) do
      transition(row, tenant, :park, %{failed_at: now(), last_error: error}, :failed)
    else
      delay =
        min(
          option(row.__struct__, :fanout_max_backoff_seconds),
          option(row.__struct__, :fanout_base_backoff_seconds) *
            Integer.pow(2, min(row.attempts - 1, 30))
        )

      transition(
        row,
        tenant,
        :release,
        %{next_attempt_at: DateTime.add(now(), delay, :second), last_error: error},
        {:pending, reason}
      )
    end
  end

  defp renew(row, tenant) do
    time = now()
    input = %{claim_token: row.claim_token, lease_expires_at: lease_expiry(row, time)}
    update(live_claim_query(row, time), :ash_hooks_renew, input, tenant)
  end

  defp lease_expiry(row, time),
    do: DateTime.add(time, option(row.__struct__, :fanout_lease_seconds), :second)

  defp transition(row, tenant, action, input, outcome) do
    row
    |> live_claim_query(now())
    |> update(action, Map.put(input, :claim_token, row.claim_token), tenant)
    |> case do
      {:ok, nil} ->
        stale_claim(row, tenant)

      {:ok, updated} ->
        {status, reason} = if is_tuple(outcome), do: outcome, else: {outcome, updated.last_error}
        emit(:result, updated, status, tenant, reason)
        outcome

      {:error, reason} ->
        {:error, {:publication_transition_failed, reason}}
    end
  end

  defp live_claim_query(row, time) do
    row
    |> owned_query()
    |> Ash.Query.filter(
      state == :pending and claim_token == ^row.claim_token and lease_expires_at > ^time
    )
  end

  defp stale_claim(row, tenant) do
    emit(:claim, row, :stale, tenant)
    :stale
  end

  def fanout_pending(resource, batch_size, opts) do
    tenant = opts[:tenant]

    with {:ok, tenant} <- Tenancy.resolve([resource], tenant),
         :ok <- Phase.outside_transaction(resource),
         {:ok, rows} <-
           list(resource, tenant: tenant, batch_size: batch_size, due?: true, authorize?: false) do
      summary = %{done: 0, pending: 0, failed: 0, busy: 0, stale: 0, missing: 0, errors: []}

      summary = Enum.reduce(rows, summary, &sweep_result(&1, tenant, &2))

      emit(:sweep, %{}, :complete, tenant)
      {:ok, summary}
    else
      {:error, reason} = error ->
        emit(:sweep, %{}, :error, tenant, reason)
        error
    end
  end

  defp sweep_result(row, tenant, summary) do
    case safely(fn -> fanout(row.__struct__, row.event_uuid, tenant: tenant) end) do
      {:pending, _reason} -> Map.update!(summary, :pending, &(&1 + 1))
      {:error, error} -> Map.update!(summary, :errors, &[error | &1])
      outcome -> Map.update!(summary, outcome, &(&1 + 1))
    end
  end

  def rearm(resource, id, opts) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         {:ok, row} <- fetch(resource, id, tenant) do
      rearm_row(row, tenant)
    end
  end

  defp rearm_row(nil, _tenant), do: {:error, :publication_missing}

  defp rearm_row(row, tenant) do
    row
    |> owned_query()
    |> Ash.Query.filter(state == :failed)
    |> update(:rearm, %{next_attempt_at: now()}, tenant)
    |> case do
      {:ok, nil} ->
        {:error, :publication_not_failed}

      {:ok, updated} ->
        emit(:rearm, updated, :pending, tenant)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def list(resource, opts) do
    with {:ok, opts} <- Phase.validate_read_options(opts),
         {:ok, tenant} <- Phase.read_tenant(resource, opts),
         state = Keyword.get(opts, :state, :pending),
         limit = Keyword.get(opts, :batch_size, 100),
         true <- state in [:pending, :failed] and is_integer(limit) and limit in 1..5_000 do
      time = now()

      query =
        resource
        |> Ash.Query.filter(state == ^state)
        |> Ash.Query.sort(next_attempt_at: :asc, event_uuid: :asc)
        |> Ash.Query.limit(limit)

      query =
        if opts[:due?],
          do:
            Ash.Query.filter(
              query,
              (is_nil(next_attempt_at) or next_attempt_at <= ^time) and
                (is_nil(lease_expires_at) or lease_expires_at <= ^time)
            ),
          else: query

      Phase.read(query, tenant, opts)
    else
      false -> {:error, :invalid_outbox_query}
      {:error, reason} -> {:error, reason}
    end
  end

  def prune(resource, opts) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      limit = Keyword.get(opts, :batch_size, 500)
      cutoff = DateTime.add(now(), -option(resource, :deduplication_horizon_seconds), :second)

      query =
        resource
        |> Ash.Query.filter(state == :done and completed_at < ^cutoff)
        |> Ash.Query.limit(limit)

      case Phase.bulk(
             query,
             tenant,
             &Ash.bulk_destroy(&1, :prune, %{},
               authorize?: false,
               tenant: tenant,
               strategy: [:atomic],
               return_records?: true,
               return_errors?: true
             )
           ) do
        %Ash.BulkResult{status: :success, records: rows} -> {:ok, length(rows)}
        %Ash.BulkResult{} = result -> {:error, List.first(result.errors || []) || result}
      end
    end
  end

  defp fetch(resource, id, tenant),
    do:
      Phase.run(
        Ash.Query.filter(resource, event_uuid == ^id),
        tenant,
        &Ash.read_one(&1, authorize?: false, tenant: tenant)
      )

  defp owned_query(row) do
    row.__struct__
    |> Ash.Query.do_filter(PrimaryKey.filter(row))
    |> Ash.Query.filter(
      dispatch_source == ^row.dispatch_source and dispatch_route == ^row.dispatch_route
    )
  end

  defp update(query, action, input, tenant) do
    case Phase.bulk(
           query,
           tenant,
           &Ash.bulk_update(&1, action, input,
             authorize?: false,
             tenant: tenant,
             strategy: [:atomic],
             return_records?: true,
             return_errors?: true
           )
         ) do
      %Ash.BulkResult{status: :success, records: [row]} -> {:ok, row}
      %Ash.BulkResult{status: :success, records: []} -> {:ok, nil}
      %Ash.BulkResult{} = result -> {:error, List.first(result.errors || []) || result}
    end
  end

  defp declaration({emitter, name}) do
    case Info.outbound(emitter, name) do
      %{subscriptions: subscriptions, deliveries: deliveries} = entity
      when not is_nil(subscriptions) and not is_nil(deliveries) ->
        endpoint = Extension.get_opt(subscriptions, [:subscription], :endpoint_resource)
        {:ok, emitter, name, entity, endpoint}

      _unknown ->
        {:error, :unknown_declaration}
    end
  end

  defp stored_declaration(row) do
    with {:ok, entries} <- catalog(row.__struct__) do
      Enum.find_value(entries, {:error, :unknown_declaration}, fn {_key, declaration} ->
        declaration_for_source(declaration, row.dispatch_source)
      end)
    end
  end

  defp declaration_for_source({:ok, emitter, name, _entity, endpoint} = declaration, source) do
    if OutboundBinding.source(emitter, name, endpoint) == source, do: declaration
  end

  defp publication_route(resource, name) do
    routes = option(resource, :delivery_routes)
    name = if is_atom(name), do: Atom.to_string(name), else: name

    case Enum.find(routes, fn {key, _value} -> Atom.to_string(key) == name end) do
      nil -> {:error, :unresolved_route}
      {_key, callback} -> OutboundBinding.route(callback, [])
    end
  end

  defp stored_route(row) do
    Enum.find_value(
      option(row.__struct__, :delivery_routes),
      {:error, :unresolved_route},
      fn {_name, callback} ->
        if OutboundBinding.route(callback, []) == {:ok, row.dispatch_route}, do: {:ok, callback}
      end
    )
  end

  defp tenant(resource, entity, endpoint, opts),
    do:
      Tenancy.resolve(
        Enum.reject(
          [resource, entity.subscriptions, entity.deliveries, endpoint, entity.events],
          &is_nil/1
        ),
        opts[:tenant]
      )

  defp event(%Event{} = event, name) do
    with true <- Event.valid_id?(event.id),
         {:ok, checked} <- Event.new(Map.from_struct(event)),
         true <- checked.type == Atom.to_string(name) do
      {:ok, checked}
    else
      {:error, :invalid_payload_data} = error -> error
      _invalid -> {:error, :invalid_event}
    end
  end

  defp event(_event, _name), do: {:error, :invalid_event}
  defp event_id(%Event{id: id}), do: id
  defp event_id(_event), do: nil
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)

  defp safely(operation) do
    operation.()
  rescue
    _error -> {:error, :fanout_crashed}
  catch
    _kind, _reason -> {:error, :fanout_crashed}
  end

  def emit(event, row, outcome, tenant, reason \\ nil) do
    :telemetry.execute([:ash_hooks, :outbox, event], %{count: 1}, %{
      event_uuid: Map.get(row, :event_uuid),
      outcome: outcome,
      reason: if(reason, do: AshHooks.Telemetry.classify_token(reason)),
      tenant: tenant
    })
  end
end
