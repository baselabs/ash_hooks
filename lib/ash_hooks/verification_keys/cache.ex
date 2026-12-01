# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.VerificationKeys.Cache do
  @moduledoc """
  Host-supervised, node-local cache of validated remote public keys.

  Add `{AshHooks.VerificationKeys.Cache, []}` to your supervision tree before
  opening remote routes. The cache starts lazily and proactively refreshes
  literal JWKS sets. Runtime enrollments only fetch during verification or
  `warm/1`, using the current configuration. All lookups share the
  same authority and node limits. A publisher must assign a new `kid` when
  rotating material. Known keys remain usable up to their bounded freshness.
  X.509 entries use the admitted URL, refresh on demand and expire no later
  than the signing chain. Failed certificate retrievals are memoized briefly.

  Options narrow the default ceilings: `:max_entries` (1,024), `:max_bytes`
  (8 MiB), `:max_flights` (8), `:max_waiters` (32 per flight), and
  `:starts_per_second` (2 per authority, with a burst of 2). Start one cache
  per node and budget fetches across all nodes of the deployment.
  """

  use GenServer

  alias AshHooks.Egress
  alias AshHooks.RemoteKeyProfile
  alias AshHooks.VerificationKeys.{Jwks, X509}

  @limits [
    max_entries: 1_024,
    max_bytes: 8 * 1_024 * 1_024,
    max_flights: 8,
    max_waiters: 32,
    starts_per_second: 2
  ]
  @options Spark.Options.new!(
             Enum.map(@limits, fn {name, ceiling} ->
               {name, [type: {:in, 1..ceiling}, default: ceiling]}
             end)
           )

  @one_second 1_000
  @tick_ms 100
  @certificate_negative_ms 1_000

  @doc """
  Starts and links the named cache process with the limit overrides in `opts`.

  Returns `{:ok, pid}` or a GenServer startup error, including
  `{:already_started, pid}` when the cache already exists. Invalid limit
  options fail initialization with a `Spark.Options.ValidationError`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Fetches and validates a declared JWKS profile's exact URL within its lookup budget."
  @spec warm(RemoteKeyProfile.t()) :: :ok | {:error, :key_unavailable}
  def warm(%RemoteKeyProfile{format: :jwks} = profile) do
    deadline = now() + profile.timeout_ms

    with {:ok, profile} <- RemoteKeyProfile.resolve(profile) do
      lookup(profile, profile.url, nil, :warm, deadline)
    end
  end

  def warm(%RemoteKeyProfile{format: :x509}), do: unavailable()

  @doc """
  Discards a stopped authority revision and cancels its in-flight refreshes.
  Quiesce routes first when replacing static policy. Ingress separately fences
  mutable enrollment before writing a receipt.
  """
  @spec invalidate(String.t(), pos_integer()) :: :ok | {:error, :key_unavailable}
  def invalidate(authority, revision),
    do: call({:invalidate, {authority, revision}}, @one_second)

  @doc false
  def forget(profile, url, enrollment) do
    resource = {RemoteKeyProfile.namespace(profile), url, enrollment}
    call({:forget, resource}, @one_second)
  end

  @doc false
  def lookup(profile, url, enrollment, selector, deadline) do
    resource = {RemoteKeyProfile.namespace(profile), url, enrollment}
    call({:lookup, resource, profile, selector, deadline}, deadline - now())
  end

  defp call(_message, left) when left <= 0, do: unavailable()

  defp call(message, left) do
    GenServer.call(__MODULE__, message, left)
  catch
    :exit, _ -> unavailable()
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    limits = opts |> Spark.Options.validate!(@options) |> Map.new()

    schedule()
    {:ok, %{limits: limits, entries: %{}, flights: %{}, starts: %{}}}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.flights, fn {_resource, flight} -> Process.exit(flight.pid, :kill) end)
  end

  @impl true
  def handle_call({:lookup, resource, profile, selector, deadline}, from, state) do
    time = now()

    if deadline <= time do
      {:reply, unavailable(), state}
    else
      serve_lookup(state, resource, profile, {from, selector, deadline}, time)
    end
  end

  def handle_call({:invalidate, {authority, revision}}, _from, state) do
    {:reply, :ok,
     discard(state, fn {{id, version, _}, _, _} -> {id, version} == {authority, revision} end)}
  end

  def handle_call({:forget, resource}, _from, state),
    do: {:reply, :ok, discard(state, &(&1 == resource))}

  defp serve_lookup(state, resource, profile, {_from, selector, _deadline} = waiter, time) do
    case cached(state.entries[resource], selector, time) do
      :refresh ->
        wait(state, resource, profile, waiter, time)

      result ->
        {:reply, result, touch(state, resource)}
    end
  end

  defp cached(%{expires: expires, keys: nil}, {:certificate, _}, time) when expires > time,
    do: unavailable()

  defp cached(%{expires: expires, keys: keys}, selector, time) when expires > time do
    case select(keys, selector) do
      {:error, reason} when reason in [:invalid_signature, :key_unavailable] -> :refresh
      result -> result
    end
  end

  defp cached(_entry, _selector, _time), do: :refresh

  defp touch(state, resource) do
    update_in(state.entries[resource].used, fn _ -> System.unique_integer([:monotonic]) end)
  end

  defp wait(state, resource, profile, waiter, time) do
    state = start_flight(state, resource, profile, time)

    case state.flights do
      %{^resource => flight} ->
        waiters = Enum.filter(flight.waiters, fn {_, _, deadline} -> deadline > time end)

        if length(waiters) < state.limits.max_waiters do
          {:noreply, put_in(state.flights[resource].waiters, [waiter | waiters])}
        else
          {:reply, unavailable(), state}
        end

      _ ->
        {:reply, unavailable(), state}
    end
  end

  defp start_flight(state, {{authority, _, _}, url, _} = resource, profile, time) do
    state = prune_starts(state, time)
    starts = Map.get(state.starts, authority, [])

    if can_start?(state, authority, starts) do
      launch(state, resource, profile, url, [time | starts], time)
    else
      state
    end
  end

  defp prune_starts(state, time) do
    starts =
      for {authority, starts} <- state.starts,
          recent = Enum.filter(starts, &(&1 > time - @one_second)),
          recent != [],
          into: %{},
          do: {authority, recent}

    %{state | starts: starts}
  end

  defp can_start?(state, authority, starts) do
    map_size(state.flights) < state.limits.max_flights and
      (starts != [] or map_size(state.starts) < @limits[:max_entries]) and
      length(starts) < state.limits.starts_per_second and
      not Enum.any?(state.flights, fn {{{id, _, _}, _, _}, _flight} -> id == authority end)
  end

  defp launch(state, {{authority, _, _}, _, _} = resource, profile, url, starts, time) do
    owner = self()
    id = make_ref()
    deadline = time + profile.timeout_ms

    {pid, monitor} =
      spawn_monitor(fn ->
        send(owner, {:fetched, resource, id, fetch(profile, url, deadline)})
      end)

    flight = %{pid: pid, monitor: monitor, id: id, profile: profile, waiters: []}

    %{state | starts: Map.put(state.starts, authority, starts)}
    |> put_in([:flights, resource], flight)
  end

  @impl true
  def handle_info({:fetched, resource, id, result}, state) do
    case state.flights do
      %{^resource => %{id: ^id} = flight} -> {:noreply, complete(state, resource, flight, result)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {resource, flight} = Enum.find(state.flights, fn {_, flight} -> flight.monitor == monitor end)
    {:noreply, complete(state, resource, flight, unavailable())}
  end

  def handle_info(:refresh, state) do
    schedule()
    time = now()

    state =
      state.entries
      |> Enum.filter(fn {_, entry} -> entry.refresh_at <= time end)
      |> Enum.sort_by(fn {_, entry} -> entry.refresh_at end)
      |> Enum.reduce(prune_starts(state, time), fn {resource, entry}, acc ->
        start_flight(acc, resource, entry.profile, time)
      end)

    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :refresh, @tick_ms)

  defp complete(state, resource, flight, result) do
    Process.demonitor(flight.monitor, [:flush])
    time = now()
    state = update_in(state.flights, &Map.delete(&1, resource))
    result = consistent(result, state.entries[resource], flight.profile.format)

    Enum.each(flight.waiters, fn {from, selector, deadline} ->
      GenServer.reply(from, answer(result, selector, deadline, time))
    end)

    store(state, resource, flight.profile, result, time)
  end

  defp consistent({:ok, keys, _} = result, %{keys: previous}, :jwks) do
    if Enum.any?(keys, fn {kid, pins} -> Map.get(previous, kid, pins) != pins end),
      do: unavailable(),
      else: result
  end

  defp consistent(result, _previous, _format), do: result

  defp answer({:ok, keys, _}, selector, deadline, time) when time < deadline,
    do: select(keys, selector)

  defp answer(_result, _selector, _deadline, _time), do: unavailable()

  defp select(_keys, :warm), do: :ok

  defp select(%{certificate: {key, expiry}}, {:certificate, fixture_time}) do
    if (fixture_time || System.system_time(:millisecond)) <= expiry,
      do: {:ok, key},
      else: unavailable()
  end

  defp select(keys, {kid, kind}) do
    case keys do
      %{^kid => %{^kind => key}} -> {:ok, key}
      %{^kid => _other_kinds} -> {:error, :algorithm_mismatch}
      _ -> {:error, :invalid_signature}
    end
  end

  defp store(state, resource, _profile, {:ok, _keys, 0}, _time),
    do: update_in(state.entries, &Map.delete(&1, resource))

  defp store(state, resource, profile, {:ok, keys, freshness}, time) do
    refresh_at =
      if profile.format == :jwks and is_nil(profile.enrollment),
        do: time + div(freshness * (70 + :rand.uniform(15)), 100),
        else: :infinity

    store_entry(state, resource, profile, keys, time + freshness, refresh_at)
  end

  defp store(state, resource, %{format: :x509} = profile, {:error, _}, time),
    do: store_entry(state, resource, profile, nil, time + @certificate_negative_ms, :infinity)

  defp store(state, _resource, %{enrollment: module}, {:error, _}, _time) when not is_nil(module),
    do: state

  defp store(state, resource, _profile, {:error, _}, time) do
    case state.entries do
      %{^resource => entry} ->
        put_in(state.entries[resource], %{entry | refresh_at: time + @one_second})

      _ ->
        state
    end
  end

  defp store_entry(state, resource, profile, keys, expires, refresh_at) do
    size = :erlang.external_size({resource, profile, keys})

    entry = %{
      size: size,
      keys: keys,
      expires: expires,
      refresh_at: refresh_at,
      used: System.unique_integer([:monotonic]),
      profile: profile
    }

    if size <= state.limits.max_bytes do
      state = put_in(state.entries[resource], entry)
      bytes = Enum.sum(Enum.map(state.entries, fn {_, entry} -> entry.size end))
      %{state | entries: evict(state.entries, bytes, state.limits)}
    else
      update_in(state.entries, &Map.delete(&1, resource))
    end
  end

  defp evict(entries, bytes, limits)
       when map_size(entries) <= limits.max_entries and bytes <= limits.max_bytes,
       do: entries

  defp evict(entries, bytes, limits) do
    {resource, entry} = Enum.min_by(entries, fn {_, entry} -> entry.used end)
    evict(Map.delete(entries, resource), bytes - entry.size, limits)
  end

  defp discard(state, match?) do
    entries = Map.reject(state.entries, fn {resource, _} -> match?.(resource) end)

    flights =
      Map.reject(state.flights, fn {resource, flight} ->
        match?.(resource) and cancel(flight)
      end)

    %{state | entries: entries, flights: flights}
  end

  defp cancel(flight) do
    Process.demonitor(flight.monitor, [:flush])
    Process.exit(flight.pid, :kill)
    Enum.each(flight.waiters, fn {from, _, _} -> GenServer.reply(from, unavailable()) end)
    true
  end

  defp fetch(profile, url, deadline) do
    with {:ok, destination} <- RemoteKeyProfile.destination(profile, url),
         left when left > 0 <- deadline - now(),
         {:ok, %{status: 200, completion: :complete, body: body, headers: headers}} <-
           Egress.request(
             destination,
             :get,
             url,
             [{"accept", media_type(profile.format)}],
             nil,
             request_options(profile, left)
           ),
         {:ok, keys, max_age} <- parse_material(profile, body),
         true <- now() < deadline do
      {:ok, keys, freshness(headers, min(profile.freshness_ms, max_age))}
    else
      _ -> unavailable()
    end
  end

  defp media_type(:jwks), do: "application/jwk-set+json"
  defp media_type(:x509), do: "application/x-pem-file"

  defp parse_material(%{format: :jwks} = profile, body) do
    with {:ok, keys} <- Jwks.decode(body, profile.algorithms),
         do: {:ok, keys, profile.freshness_ms}
  end

  defp parse_material(%{format: :x509} = profile, body) do
    time = RemoteKeyProfile.validation_time(profile)

    with {:ok, key, expires_ms} <- X509.validate(body, profile, time),
         do: {:ok, %{certificate: {key, expires_ms}}, max(0, expires_ms - time)}
  end

  defp request_options(profile, left) do
    opts = [timeout: left, max_header_bytes: 16_384, max_body_bytes: profile.max_response_bytes]

    case profile.tls_cacerts do
      [] -> opts
      trust -> Keyword.put(opts, :cacerts, trust)
    end
  end

  defp freshness(headers, limit) do
    max_age =
      headers
      |> values("cache-control")
      |> Enum.flat_map(&String.split(&1, ",", trim: true))
      |> Enum.reduce(:none, &cache_directive/2)

    age = headers |> values("age") |> Enum.map(&seconds/1) |> Enum.max(fn -> 0 end)

    case max_age do
      :none -> max(0, expires(headers, limit) - age)
      freshness -> min(limit, max(0, freshness - age))
    end
  end

  defp values(headers, name), do: for({^name, value} <- headers, do: value)

  defp expires(headers, limit) do
    now = :calendar.universal_time() |> :calendar.datetime_to_gregorian_seconds()

    case values(headers, "expires") do
      [] -> limit
      [value] -> min(limit, expires_in(value, now))
      _ -> 0
    end
  end

  defp expires_in(value, now) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{_, _, _}, {_, _, _}} = date ->
        max(0, :calendar.datetime_to_gregorian_seconds(date) - now) * 1_000

      :bad_date ->
        0
    end
  rescue
    _ -> 0
  end

  defp cache_directive(value, freshness) do
    case value |> String.trim() |> String.downcase(:ascii) do
      value when value in ["no-cache", "no-store"] -> 0
      "max-age=" <> value -> min(freshness, seconds(String.trim(value, "\"")))
      _ -> freshness
    end
  end

  defp seconds(value) when byte_size(value) <= 10 do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds * 1_000
      _ -> 0
    end
  end

  defp seconds(_value), do: 0
  defp now, do: System.monotonic_time(:millisecond)
  defp unavailable, do: {:error, :key_unavailable}
end
