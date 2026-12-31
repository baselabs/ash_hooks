# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.EndpointHealth do
  @moduledoc """
  Computes endpoint health from attempt history and applies an optional
  sustained-failure disable policy.

  Latency percentiles use attempts with a recorded duration, including failed
  request attempts. First-attempt successes count successful attempt 1 rows.
  Eventual successes count deliveries with any successful attempt, including
  attempt 1.

  Use `stats/2` for one endpoint, `stats_by_endpoint/2` for a list of
  endpoints, and `series/2` for a trend. All three count in the data layer,
  without loading attempt rows into application memory. Index the attempt
  table on `[:endpoint_id, :attempted_at]`, after the tenant attribute on a
  multitenant resource. For a `series/2` over every endpoint, also index
  `:attempted_at`.

  Schedule `sweep/3` per endpoint resource. The
  application owns the sweep schedule. The persisted warning time prevents
  early or overlapping sweeps from shortening the warning interval.
  The package does not re-enable disabled endpoints. A failed history read makes
  a sweep incomplete; it cannot be interpreted as evidence of endpoint health.
  """

  require Ash.Expr
  require Ash.Query

  alias AshHooks.{Endpoint, OutboundAttempt, Phase, Tenancy}
  alias Spark.Dsl.Extension
  alias Spark.Options.ValidationError

  @typedoc "One endpoint's trailing-window health."
  @type stats :: %{
          attempts: non_neg_integer(),
          succeeded: non_neg_integer(),
          failed: non_neg_integer(),
          success_rate: float() | nil,
          first_attempt_successes: non_neg_integer(),
          eventual_successes: non_neg_integer(),
          deliveries: non_neg_integer(),
          latency_p50_ms: non_neg_integer() | nil,
          latency_p90_ms: non_neg_integer() | nil,
          latency_p99_ms: non_neg_integer() | nil
        }

  @typedoc "Attempt counts for one time bucket."
  @type bucket :: %{
          starts_at: DateTime.t(),
          attempts: non_neg_integer(),
          succeeded: non_neg_integer(),
          failed: non_neg_integer()
        }

  @typedoc "The attempt window and Ash read options for endpoint statistics."
  @type stats_options :: [
          endpoint_id: term(),
          test: boolean(),
          window_seconds: pos_integer(),
          now: DateTime.t(),
          from: DateTime.t(),
          to: DateTime.t(),
          tenant: term(),
          actor: term(),
          scope: Ash.Scope.t(),
          context: map(),
          tracer: module() | [module()],
          action: atom(),
          authorize?: boolean()
        ]

  @max_endpoints 100
  @max_buckets 744

  @test_option [test: [type: {:in, [nil, true, false]}]]
  @stats_options Spark.Options.new!(@test_option)
  @endpoints_options Spark.Options.new!(
                       [endpoint_ids: [type: {:list, :any}, required: true]] ++ @test_option
                     )
  @series_options Spark.Options.new!(
                    [bucket_seconds: [type: :pos_integer, default: 3_600]] ++ @test_option
                  )

  @doc """
  Computes one endpoint's health over the trailing window of its attempt
  rows (requires an `AshHooks.OutboundAttempt` resource).

  Options: `:endpoint_id` (required), `:window_seconds` (default 86,400),
  `:now` (the application clock), `:from`/`:to` (explicit DateTime bounds),
  and `:tenant`. Without explicit bounds the window ends at `:now`. When
  supplying explicit bounds, provide `:from`; `:to` is optional. Supplying
  `:to` alone returns `{:error, :from_required}`. `:test` is `false` to
  exclude test sends or `true` to count only test sends. Omit it to count both.

  `:actor`, `:scope`, `:context`, and `:tracer` supply Ash read context.
  `:action` names an Ash read action. Omit it or pass `nil` for the primary read.
  `:authorize?` overrides the Ash domain's default. Invalid read options return
  `{:error, %Spark.Options.ValidationError{}}`. Unknown actions or actions of
  the wrong kind return Ash errors.

  Statistics use only the rows the action and its policies admit. A policy
  refusal returns the Ash forbidden error.

  <!-- not-run: These sample statistics require a host attempt resource and stored delivery history. -->

      {:ok, %{attempts: 40, success_rate: 0.925, latency_p50_ms: 120}} =
        AshHooks.EndpointHealth.stats(MyApp.Attempt, endpoint_id: endpoint.id)
  """
  @spec stats(module(), stats_options()) :: {:ok, stats()} | {:error, term()}
  def stats(attempts_mod, opts \\ []) do
    with {:ok, opts, tenant} <- window_options(attempts_mod, opts, @stats_options),
         {:ok, endpoint_id} <- require_endpoint_id(opts[:endpoint_id]) do
      endpoint_stats(attempts_mod, endpoint_id, opts, tenant)
    end
  end

  @doc """
  Computes the health of several endpoints over one window.

  Pass up to #{@max_endpoints} identifiers in `:endpoint_ids`. The other
  options are those of `stats/2`. Returns a map from each identifier, as
  supplied, to its `t:stats/0`. An endpoint without admitted attempts has zero
  counts. A read failure returns the error without partial results.

  <!-- not-run: This call requires a host attempt resource and stored delivery history. -->

      {:ok, by_endpoint} =
        AshHooks.EndpointHealth.stats_by_endpoint(MyApp.Attempt,
          endpoint_ids: Enum.map(endpoints, & &1.id),
          test: false,
          actor: current_user
        )
  """
  @spec stats_by_endpoint(module(), keyword()) ::
          {:ok, %{optional(term()) => stats()}} | {:error, term()}
  def stats_by_endpoint(attempts_mod, opts) do
    with {:ok, opts, tenant} <- window_options(attempts_mod, opts, @endpoints_options),
         {:ok, ids} <- bounded_endpoints(Enum.uniq(opts[:endpoint_ids])) do
      collect(ids, %{}, &put_stats(&2, attempts_mod, &1, opts, tenant))
    end
  end

  defp put_stats(by_endpoint, attempts_mod, id, opts, tenant) do
    with {:ok, stats} <- endpoint_stats(attempts_mod, id, opts, tenant),
         do: {:ok, Map.put(by_endpoint, id, stats)}
  end

  @doc """
  Counts attempts per time bucket for a trend, oldest bucket first.

  `:bucket_seconds` defaults to 3,600. Buckets start at UTC multiples of that
  size, and `starts_at` is the bucket's start. Buckets without attempts have
  zero counts. Only attempts inside the window count, so the first and last
  buckets can be partial and the buckets add up to `stats/2` for the same
  window. A window can span at most #{@max_buckets} buckets.

  `:endpoint_id` limits the series to one endpoint. Omit it to count every
  attempt that the read action and its policies admit. The window, `:test`,
  and read options are those of `stats/2`.

  <!-- not-run: This call requires a host attempt resource and stored delivery history. -->

      {:ok, [%{starts_at: _, attempts: 12, succeeded: 11, failed: 1} | _]} =
        AshHooks.EndpointHealth.series(MyApp.Attempt, endpoint_id: endpoint.id, test: false)
  """
  @spec series(module(), keyword()) :: {:ok, [bucket()]} | {:error, term()}
  def series(attempts_mod, opts \\ []) do
    with {:ok, opts, tenant} <- window_options(attempts_mod, opts, @series_options),
         {:ok, buckets} <- buckets(opts),
         {:ok, series} <- collect(buckets, [], &add_bucket(&2, attempts_mod, &1, opts, tenant)) do
      {:ok, Enum.reverse(series)}
    end
  end

  defp add_bucket(series, attempts_mod, {starts_at, from, to}, opts, tenant) do
    query = window_query(attempts_mod, opts[:endpoint_id], from, to, opts[:test])

    with {:ok, counts} <- outcome_counts(query, tenant, opts),
         do: {:ok, [Map.put(counts, :starts_at, starts_at) | series]}
  end

  defp collect(items, initial, fun) do
    Enum.reduce_while(items, {:ok, initial}, fn item, {:ok, acc} ->
      case fun.(item, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp window_options(attempts_mod, opts, schema) do
    with {:ok, opts} <- Phase.validate_read_options(opts),
         {:ok, validated} <-
           Spark.Options.validate(Keyword.take(opts, Keyword.keys(schema.schema)), schema),
         :ok <- validate_bounds(opts),
         {:ok, tenant} <- Phase.read_tenant(attempts_mod, opts) do
      {from, to} = bounds(opts)
      {:ok, opts |> Keyword.merge(validated) |> Keyword.merge(from: from, to: to), tenant}
    end
  end

  defp bounded_endpoints(ids) do
    cond do
      nil in ids ->
        option_error(:endpoint_ids, nil, "expected endpoint ids without nil")

      length(ids) > @max_endpoints ->
        option_error(
          :endpoint_ids,
          length(ids),
          "expected at most #{@max_endpoints} endpoint ids"
        )

      true ->
        {:ok, ids}
    end
  end

  defp buckets(opts) do
    from = opts[:from]
    to = opts[:to]
    size = opts[:bucket_seconds]
    first = Integer.floor_div(DateTime.to_unix(from), size)
    last = Integer.floor_div(DateTime.to_unix(to), size)

    if last - first < @max_buckets do
      {:ok,
       for index <- first..last//1 do
         starts_at = DateTime.from_unix!(index * size)
         ends_at = DateTime.add(starts_at, size * 1_000_000 - 1, :microsecond)
         {starts_at, Enum.max([starts_at, from], DateTime), Enum.min([ends_at, to], DateTime)}
       end}
    else
      option_error(:bucket_seconds, size, "the window spans more than #{@max_buckets} buckets")
    end
  end

  defp option_error(key, value, message) do
    {:error, ValidationError.exception(key: key, value: value, message: message)}
  end

  @doc """
  Applies the endpoint resource's `auto_disable` policy to enabled endpoints.

  A qualifying endpoint without `disable_warned_at` gets a warning marker and
  `[:ash_hooks, :endpoint, :disable_warning]` telemetry after the marker is
  stored. A qualifying failure can disable only after `warning_interval_seconds`
  (default 60) has elapsed since that marker, including overlapping sweeps.
  Endpoints below the warning thresholds have their warning marker cleared.

  Successful disables emit `[:ash_hooks, :endpoint, :disable]` with reason
  `:sustained_failure`. Counts and telemetry reflect successful writes. A failed
  disable leaves its warning marker available for a later sweep to retry.

  Options: `:now` and `:tenant`. Returns
  `{:ok, %{disabled: n, warned: n, unread: n}}`. Failed history reads do not
  stop other endpoints from being considered. Each increments `unread` and emits
  `[:ash_hooks, :endpoint_health, :read_failed]` with measurement `%{count: 1}`
  and metadata `%{endpoint_id: id, reason: reason}`, with a classified reason
  rather than the storage error contents. That endpoint's status and
  warning marker remain unchanged. A positive `unread` count means the sweep is
  incomplete; repair storage and retry. Counts describe committed writes.
  Endpoint-list read errors return `{:error, reason}` directly. Persisted warning
  markers preserve timing across retries.
  """
  @spec sweep(module(), module(), keyword()) ::
          {:ok,
           %{disabled: non_neg_integer(), warned: non_neg_integer(), unread: non_neg_integer()}}
          | {:error, term()}
  def sweep(endpoints_mod, attempts_mod, opts \\ []) do
    with {:ok, tenant} <- Tenancy.resolve([endpoints_mod, attempts_mod], opts[:tenant]),
         policy when policy != nil <- Endpoint.auto_disable_policy(endpoints_mod),
         {:ok, endpoints} <-
           Phase.run(
             endpoints_mod,
             tenant,
             &Ash.read(&1, authorize?: false, tenant: tenant)
           ) do
      # the ONE enabled-check (mapped switch or injected status)
      {disabled, warned, unread} =
        sweep_endpoints(endpoints, attempts_mod, policy, now(opts), tenant)

      {:ok, %{disabled: disabled, warned: warned, unread: unread}}
    else
      nil -> {:ok, %{disabled: 0, warned: 0, unread: 0}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sweep_endpoints(endpoints, attempts_mod, policy, now, tenant) do
    endpoints
    |> Enum.filter(&Endpoint.enabled?/1)
    |> Enum.reduce({0, 0, 0}, fn endpoint, acc ->
      sweep_one(endpoint, attempts_mod, policy, now, tenant, acc)
    end)
  end

  # The stored warning time starts the minimum interval. Recovery below
  # the warning band clears it so later failures start a new warning cycle.
  defp sweep_one(endpoint, attempts_mod, policy, now, tenant, {disabled, warned, failed_reads}) do
    from = DateTime.add(now, -policy.failure_window_seconds, :second)
    query = window_query(attempts_mod, endpoint_id_of(endpoint), from, now, nil)

    # The sweep evaluates the tenant's whole window independently of reader policies.
    case outcome_counts(query, tenant, authorize?: false) do
      {:ok, %{attempts: total, failed: failed}} ->
        share = share(failed, total)

        {disabled, warned} =
          cond do
            total < policy.warning_min_attempts ->
              clear_warned(endpoint, tenant)
              {disabled, warned}

            total >= policy.min_attempts and share >= policy.failure_share ->
              sustain_failure(endpoint, share, total, now, policy, tenant, {disabled, warned})

            share >= policy.warning_share ->
              {disabled, warned + if(warn(endpoint, share, total, now, tenant), do: 1, else: 0)}

            true ->
              clear_warned(endpoint, tenant)
              {disabled, warned}
          end

        {disabled, warned, failed_reads}

      {:error, reason} ->
        :telemetry.execute(
          [:ash_hooks, :endpoint_health, :read_failed],
          %{count: 1},
          %{
            endpoint_id: endpoint_id_of(endpoint),
            reason: AshHooks.Telemetry.classify_token(reason)
          }
        )

        {disabled, warned, failed_reads + 1}
    end
  end

  # Only a warned endpoint can disable, once the full interval has elapsed.
  defp sustain_failure(endpoint, share, total, now, policy, tenant, {disabled, warned}) do
    if warned_previously?(endpoint) do
      if DateTime.diff(now, endpoint.disable_warned_at, :microsecond) >=
           policy.warning_interval_seconds * 1_000_000 and disable_sustained(endpoint, tenant) do
        clear_warned(endpoint, tenant)
        {disabled + 1, warned}
      else
        {disabled, warned}
      end
    else
      {disabled, warned + if(warn(endpoint, share, total, now, tenant), do: 1, else: 0)}
    end
  end

  defp warned_previously?(endpoint), do: Map.get(endpoint, :disable_warned_at) != nil

  defp warn(endpoint, share, total, now, tenant) do
    if stamp_warned(endpoint, now, tenant) do
      :telemetry.execute(
        [:ash_hooks, :endpoint, :disable_warning],
        %{},
        %{endpoint_id: endpoint_id_of(endpoint), failure_share: share, attempts: total}
      )

      true
    else
      false
    end
  end

  # A concurrent sweep can win the marker, but only its committed write warns.
  defp stamp_warned(endpoint, now, tenant) do
    if warned_previously?(endpoint) do
      false
    else
      Phase.bulk(
        endpoint.__struct__
        |> Ash.Query.do_filter(AshHooks.PrimaryKey.filter(endpoint))
        |> Ash.Query.filter(is_nil(disable_warned_at)),
        tenant,
        &Ash.bulk_update(&1, :mark_disable_warned, %{warned_at: now},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )
      |> committed?()
    end
  end

  # the marker clears on disable and on recovery below the warning band,
  # gated on the value this sweep read, so a concurrent sweeper's stamp
  # is never wiped by stale knowledge. Unstamped endpoints write nothing.
  defp clear_warned(endpoint, tenant) do
    if warned_previously?(endpoint) do
      stamped_at = endpoint.disable_warned_at

      _ =
        Phase.bulk(
          endpoint.__struct__
          |> Ash.Query.do_filter(AshHooks.PrimaryKey.filter(endpoint))
          |> Ash.Query.filter(disable_warned_at == ^stamped_at),
          tenant,
          &Ash.bulk_update(&1, :mark_disable_warned, %{warned_at: nil},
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

  defp disable_sustained(endpoint, tenant) do
    switch =
      Extension.get_opt(endpoint.__struct__, [:endpoint], :status_attribute, nil) ||
        :status

    stamped_at = endpoint.disable_warned_at

    committed =
      Phase.bulk(
        endpoint.__struct__
        |> Ash.Query.do_filter(AshHooks.PrimaryKey.filter(endpoint))
        |> Ash.Query.do_filter(%{switch => Map.fetch!(endpoint, switch)})
        |> Ash.Query.filter(disable_warned_at == ^stamped_at),
        tenant,
        &Ash.bulk_update(&1, :disable, %{},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )
      |> committed?()

    if committed do
      :telemetry.execute(
        [:ash_hooks, :endpoint, :disable],
        %{},
        %{endpoint_id: endpoint_id_of(endpoint), reason: :sustained_failure}
      )
    end

    committed
  end

  defp committed?(%Ash.BulkResult{status: :success, records: [_]}), do: true
  defp committed?(_), do: false

  defp share(0, _total), do: 0.0
  defp share(failed, total), do: failed / total

  defp window_query(attempts_mod, endpoint_id, from, to, test) do
    attempts_mod
    |> Ash.Query.new()
    |> optional_eq(:endpoint_id, endpoint_id)
    |> optional_eq(:test, test)
    |> OutboundAttempt.filter_time_range(from, to)
  end

  defp optional_eq(query, _field, nil), do: query

  defp optional_eq(query, field, value) do
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref == ^value)
    Ash.Query.filter(query, ^expression)
  end

  defp validate_bounds(opts) do
    if is_nil(opts[:from]) and not is_nil(opts[:to]), do: {:error, :from_required}, else: :ok
  end

  defp bounds(opts) do
    case {opts[:from], opts[:to]} do
      {nil, nil} ->
        now = now(opts)
        {DateTime.add(now, -(opts[:window_seconds] || 86_400), :second), now}

      {from, to} ->
        {from, to || now(opts)}
    end
  end

  @succeeded [filter: [outcome: :succeeded]]

  defp outcome_counts(query, tenant, opts) do
    counts = [{:attempts, :count}, {:succeeded, :count, query: @succeeded}]

    with {:ok, counts} <- Phase.aggregate(query, counts, tenant, opts),
         do: {:ok, Map.put(counts, :failed, counts.attempts - counts.succeeded)}
  end

  # A first-attempt success is a delivery whose attempt 1 succeeded. An
  # eventual success is a delivery that succeeded on any attempt.
  defp endpoint_stats(attempts_mod, endpoint_id, opts, tenant) do
    query = window_query(attempts_mod, endpoint_id, opts[:from], opts[:to], opts[:test])
    deliveries = [field: :delivery_pk, uniq?: true]
    first_attempt = [filter: [outcome: :succeeded, attempt: 1]]

    aggregates = [
      {:attempts, :count},
      {:succeeded, :count, query: @succeeded},
      {:first_attempt_successes, :count, deliveries ++ [query: first_attempt]},
      {:eventual_successes, :count, deliveries ++ [query: @succeeded]},
      {:deliveries, :count, deliveries},
      {:latencies, :count, field: :latency_ms}
    ]

    with {:ok, counts} <- Phase.aggregate(query, aggregates, tenant, opts),
         {:ok, latencies} <- percentiles(query, counts.latencies, tenant, opts) do
      %{attempts: attempts, succeeded: succeeded} = counts

      {:ok,
       counts
       |> Map.delete(:latencies)
       |> Map.merge(latencies)
       |> Map.merge(%{
         failed: attempts - succeeded,
         success_rate: succeeded |> share(attempts) |> presence(attempts)
       })}
    end
  end

  # 0/0 is no evidence, not certainty: an empty window reports nil rates
  defp presence(_share, 0), do: nil
  defp presence(share, _total), do: share

  # Nearest-rank percentiles. Each reads only the observation at its rank.
  defp percentiles(query, count, tenant, opts) do
    query =
      query
      |> Ash.Query.filter(not is_nil(latency_ms))
      |> Ash.Query.select([:latency_ms])
      |> Ash.Query.sort(latency_ms: :asc)
      |> Ash.Query.limit(1)

    collect(
      [latency_p50_ms: 0.50, latency_p90_ms: 0.90, latency_p99_ms: 0.99],
      %{},
      fn {name, rank}, acc ->
        with {:ok, latency} <- latency_at(query, ceil(rank * count) - 1, tenant, opts),
             do: {:ok, Map.put(acc, name, latency)}
      end
    )
  end

  defp latency_at(_query, -1, _tenant, _opts), do: {:ok, nil}

  defp latency_at(query, offset, tenant, opts) do
    with {:ok, rows} <- query |> Ash.Query.offset(offset) |> Phase.read(tenant, opts),
         do: {:ok, rows |> Enum.map(& &1.latency_ms) |> List.first()}
  end

  defp require_endpoint_id(nil) do
    alias AshHooks.Errors.Unknown.UnknownError
    {:error, UnknownError.exception(error: "stats requires :endpoint_id")}
  end

  defp require_endpoint_id(id), do: {:ok, id}

  defp endpoint_id_of(endpoint), do: AshHooks.PrimaryKey.scalar!(endpoint)

  defp now(opts),
    do: opts |> Keyword.get(:now, DateTime.utc_now()) |> DateTime.truncate(:microsecond)
end
