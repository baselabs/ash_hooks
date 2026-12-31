# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.EndpointHealthTest do
  @moduledoc """
  Endpoint health: per-endpoint success rate and latency percentiles over
  a window, computed from the attempt history; and the sustained-failure
  auto-disable policy — a configurable duration and failure share beside
  the existing 410 rule — with telemetry BEFORE and WHEN it disables.
  Re-enabling stays an explicit application action.
  """

  defmodule Endpoint do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EndpointHealthTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("health_endpoints")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end

    endpoint do
      auto_disable do
        failure_window_seconds(3_600)
        failure_share(0.5)
        min_attempts(4)
        warning_min_attempts(2)
      end
    end
  end

  defmodule CustomIntervalEndpoint do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EndpointHealthTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("health_endpoints")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end

    endpoint do
      auto_disable do
        failure_window_seconds(3_600)
        failure_share(0.5)
        min_attempts(4)
        warning_min_attempts(2)
        warning_interval_seconds(120)
      end
    end
  end

  defmodule PlainEndpoint do
    @moduledoc false
    # no auto_disable policy: the sweep never considers it
    use Ash.Resource,
      domain: AshHooks.EndpointHealthTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("health_plain_endpoints")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end
  end

  defmodule Attempt do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EndpointHealthTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundAttempt]

    sqlite do
      table("health_attempts")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

    resources do
      resource(AshHooks.EndpointHealthTest.Endpoint)
      resource(AshHooks.EndpointHealthTest.CustomIntervalEndpoint)
      resource(AshHooks.EndpointHealthTest.PlainEndpoint)
      resource(AshHooks.EndpointHealthTest.Attempt)
    end
  end

  use ExUnit.Case, async: false

  alias AshHooks.Test.Repo

  @endpoints "health_endpoints"
  @plain "health_plain_endpoints"
  @attempts "health_attempts"

  setup_all do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@endpoints} (
      id TEXT PRIMARY KEY, url TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL, previous_secret_ref TEXT, legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT, disable_warned_at TEXT
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@plain} (
      id TEXT PRIMARY KEY, url TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL, previous_secret_ref TEXT, legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@attempts} (
      id TEXT PRIMARY KEY, delivery_pk TEXT NOT NULL, endpoint_id TEXT NOT NULL,
      event_uuid TEXT NOT NULL, event_type TEXT NOT NULL, attempt INTEGER NOT NULL,
      outcome TEXT NOT NULL, reason TEXT, response_status INTEGER,
      response_snippet TEXT, response_headers TEXT, latency_ms INTEGER,
      signing_key_ref TEXT, test INTEGER NOT NULL DEFAULT 0,
      attempted_at TEXT NOT NULL
    )
    """)

    on_exit(fn ->
      Repo.query!("DROP TABLE IF EXISTS #{@attempts}")
      Repo.query!("DROP TABLE IF EXISTS #{@endpoints}")
      Repo.query!("DROP TABLE IF EXISTS #{@plain}")
    end)

    :ok
  end

  setup do
    Repo.query!("DELETE FROM #{@attempts}")
    Repo.query!("DELETE FROM #{@endpoints}")
    Repo.query!("DELETE FROM #{@plain}")

    test_pid = self()

    :telemetry.attach_many(
      "health-test",
      [
        [:ash_hooks, :endpoint, :disable_warning],
        [:ash_hooks, :endpoint, :disable]
      ],
      fn event, _m, metadata, _c -> send(test_pid, {event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("health-test") end)
    :ok
  end

  defp endpoint!(table \\ @endpoints) do
    id = Ash.UUID.generate()

    Repo.query!(
      "INSERT INTO #{table} (id, url, status, secret_ref) VALUES (?, 'https://hooks.example.test/hook', 'enabled', 'health-main')",
      [id]
    )

    # return the resource struct for whichever table
    module = if table == @endpoints, do: Endpoint, else: PlainEndpoint
    Ash.get!(module, id, authorize?: false)
  end

  defp seed_attempt!(endpoint_id, n, outcome, latency_ms, attempted_at \\ nil) do
    Repo.query!(
      """
      INSERT INTO #{@attempts}
        (id, delivery_pk, endpoint_id, event_uuid, event_type, attempt, outcome,
         response_status, latency_ms, attempted_at)
      VALUES (?, ?, ?, ?, 'order_paid', ?, ?, ?, ?, COALESCE(?, datetime('now')))
      """,
      [
        Ash.UUID.generate(),
        Jason.encode!(%{"id" => Ash.UUID.generate()}),
        endpoint_id,
        "msg_health_#{n}",
        1,
        Atom.to_string(outcome),
        if(outcome == :succeeded, do: 200, else: nil),
        latency_ms,
        attempted_at
      ]
    )
  end

  test "stats computes success rate and latency percentiles over a window" do
    endpoint = endpoint!()

    # 3 succeeded of 4 attempts; latencies 10,20,30,300 on the sends
    seed_attempt!(endpoint.id, 1, :succeeded, 10)
    seed_attempt!(endpoint.id, 2, :succeeded, 20)
    seed_attempt!(endpoint.id, 3, :dead_letter, 300)
    seed_attempt!(endpoint.id, 4, :succeeded, 30)

    assert {:ok, stats} =
             AshHooks.EndpointHealth.stats(Attempt,
               endpoint_id: endpoint.id,
               window_seconds: 3_600
             )

    assert stats.attempts == 4
    assert stats.succeeded == 3
    assert_in_delta stats.success_rate, 0.75, 1.0e-9
    # every seed is attempt 1 with a distinct delivery_pk: all three
    # successes are FIRST-attempt successes, and eventual == the same
    # three (no retries in this window)
    assert stats.first_attempt_successes == 3
    assert stats.eventual_successes == 3
    assert stats.deliveries == 4
    # nearest-rank percentiles over [10, 20, 30, 300]
    assert stats.latency_p50_ms == 20
    assert stats.latency_p90_ms == 300
    assert stats.latency_p99_ms == 300
  end

  test "window bounds include both SQLite timestamp formats to the microsecond" do
    endpoint = endpoint!()
    from = ~U[2026-01-02 03:04:05.000001Z]
    to = ~U[2026-01-02 03:04:05.000002Z]

    seed_attempt!(endpoint.id, 1, :succeeded, 1, "2026-01-02 03:04:05")
    seed_attempt!(endpoint.id, 2, :succeeded, 2, "2026-01-02 03:04:05.000001")
    seed_attempt!(endpoint.id, 3, :dead_letter, 3, "2026-01-02T03:04:05.000002Z")
    seed_attempt!(endpoint.id, 4, :dead_letter, 4, "2026-01-02T03:04:05.000003Z")

    assert {:ok, %{attempts: 2, succeeded: 1, failed: 1}} =
             AshHooks.EndpointHealth.stats(Attempt, endpoint_id: endpoint.id, from: from, to: to)
  end

  test "an empty window reports zeros, not errors" do
    endpoint = endpoint!()

    assert {:ok, stats} = AshHooks.EndpointHealth.stats(Attempt, endpoint_id: endpoint.id)

    assert stats.attempts == 0
    assert stats.success_rate == nil
    assert stats.latency_p50_ms == nil
  end

  test "stats counts retried deliveries once and can exclude test sends" do
    endpoint = endpoint!()
    now = ~U[2026-01-02 12:00:00Z]
    seed_attempt!(endpoint.id, 1, :failed_retryable, 50, "2026-01-02T11:00:00Z")
    seed_attempt!(endpoint.id, 2, :succeeded, 10, "2026-01-02T11:01:00Z")
    seed_attempt!(endpoint.id, 3, :dead_letter, nil, "2026-01-02T11:02:00Z")
    seed_attempt!(endpoint.id, 4, :succeeded, 90, "2026-01-02T12:00:01Z")

    Repo.query!(
      "UPDATE #{@attempts} SET delivery_pk = ?, attempt = CASE event_uuid WHEN 'msg_health_2' THEN 2 ELSE 1 END WHERE event_uuid IN ('msg_health_1', 'msg_health_2')",
      [Jason.encode!(%{"id" => Ash.UUID.generate()})]
    )

    Repo.query!("UPDATE #{@attempts} SET test = 1 WHERE event_uuid = 'msg_health_3'")
    opts = [endpoint_id: endpoint.id, now: now]

    # The attempt after :now is outside the window.
    assert {:ok, all} = AshHooks.EndpointHealth.stats(Attempt, opts)
    assert %{attempts: 3, succeeded: 1, failed: 2, deliveries: 2} = all
    assert %{first_attempt_successes: 0, eventual_successes: 1} = all
    assert %{latency_p50_ms: 10, latency_p90_ms: 50} = all

    assert {:ok, %{attempts: 2, failed: 1, deliveries: 1}} =
             AshHooks.EndpointHealth.stats(Attempt, opts ++ [test: false])

    assert {:ok, %{attempts: 1, failed: 1, latency_p50_ms: nil}} =
             AshHooks.EndpointHealth.stats(Attempt, opts ++ [test: true])

    assert {:error, %Spark.Options.ValidationError{key: :test}} =
             AshHooks.EndpointHealth.stats(Attempt, opts ++ [test: "no"])
  end

  test "stats_by_endpoint reports each requested endpoint over one window" do
    [busy, failing, idle, other] = for _ <- 1..4, do: endpoint!().id
    at = "2026-01-02T11:30:00Z"
    for n <- 1..3, do: seed_attempt!(busy, "b#{n}", :succeeded, n * 10, at)
    seed_attempt!(failing, "f1", :dead_letter, 5, at)
    seed_attempt!(failing, "f2", :succeeded, 7, at)
    seed_attempt!(other, "o1", :succeeded, 7, at)
    Repo.query!("UPDATE #{@attempts} SET test = 1 WHERE event_uuid = 'msg_health_f2'")

    opts = [now: ~U[2026-01-02 12:00:00Z], window_seconds: 3_600]

    assert {:ok, by_endpoint} =
             AshHooks.EndpointHealth.stats_by_endpoint(
               Attempt,
               [endpoint_ids: [busy, failing, idle, busy]] ++ opts
             )

    assert Enum.sort(Map.keys(by_endpoint)) == Enum.sort([busy, failing, idle])

    for {id, stats} <- by_endpoint do
      assert {:ok, ^stats} =
               AshHooks.EndpointHealth.stats(Attempt, [endpoint_id: id] ++ opts)
    end

    assert %{attempts: 3, succeeded: 3, latency_p50_ms: 20} = by_endpoint[busy]
    assert %{attempts: 2, failed: 1, success_rate: 0.5} = by_endpoint[failing]
    assert %{attempts: 0, success_rate: nil, latency_p99_ms: nil} = by_endpoint[idle]

    assert {:ok, %{^failing => %{attempts: 1, succeeded: 0}}} =
             AshHooks.EndpointHealth.stats_by_endpoint(
               Attempt,
               [endpoint_ids: [failing], test: false] ++ opts
             )

    assert {:ok, empty} = AshHooks.EndpointHealth.stats_by_endpoint(Attempt, endpoint_ids: [])
    assert empty == %{}

    for invalid <- [
          [],
          [endpoint_ids: busy],
          [endpoint_ids: [busy, nil]],
          [endpoint_ids: Enum.to_list(1..101)]
        ] do
      assert {:error, %Spark.Options.ValidationError{key: :endpoint_ids}} =
               AshHooks.EndpointHealth.stats_by_endpoint(Attempt, invalid)
    end
  end

  test "series counts attempts per bucket and adds up to stats" do
    endpoint = endpoint!().id
    other = endpoint!().id

    for {n, id, outcome, at} <- [
          {1, endpoint, :succeeded, "2026-01-02T10:29:59.999999Z"},
          {2, endpoint, :succeeded, "2026-01-02T10:30:00Z"},
          {3, endpoint, :dead_letter, "2026-01-02 10:59:59.999999"},
          {4, endpoint, :succeeded, "2026-01-02T11:00:00Z"},
          {5, other, :succeeded, "2026-01-02T11:10:00Z"},
          {6, endpoint, :failed_retryable, "2026-01-02T13:15:00Z"},
          {7, endpoint, :succeeded, "2026-01-02T13:15:00.000001Z"}
        ],
        do: seed_attempt!(id, n, outcome, 10, at)

    Repo.query!("UPDATE #{@attempts} SET test = 1 WHERE event_uuid = 'msg_health_4'")
    window = [from: ~U[2026-01-02 10:30:00Z], to: ~U[2026-01-02 13:15:00Z]]
    opts = [endpoint_id: endpoint] ++ window

    assert {:ok, series} = AshHooks.EndpointHealth.series(Attempt, opts)

    assert series == [
             %{starts_at: ~U[2026-01-02 10:00:00Z], attempts: 2, succeeded: 1, failed: 1},
             %{starts_at: ~U[2026-01-02 11:00:00Z], attempts: 1, succeeded: 1, failed: 0},
             %{starts_at: ~U[2026-01-02 12:00:00Z], attempts: 0, succeeded: 0, failed: 0},
             %{starts_at: ~U[2026-01-02 13:00:00Z], attempts: 1, succeeded: 0, failed: 1}
           ]

    assert {:ok, %{attempts: 4, failed: 2}} = AshHooks.EndpointHealth.stats(Attempt, opts)

    assert {:ok, [%{attempts: 2}, %{attempts: 0}, _, _]} =
             AshHooks.EndpointHealth.series(Attempt, opts ++ [test: false])

    # Without an endpoint, the series covers every admitted attempt.
    assert {:ok, [%{starts_at: ~U[2026-01-02 00:00:00Z], attempts: 5}]} =
             AshHooks.EndpointHealth.series(Attempt, window ++ [bucket_seconds: 86_400])

    # The default window is the last day, in 24 or 25 hourly buckets.
    assert {:ok, day} = AshHooks.EndpointHealth.series(Attempt)
    assert length(day) in 24..25

    for {size, message} <- [{0, "positive"}, {1, "744 buckets"}] do
      assert {:error, %Spark.Options.ValidationError{key: :bucket_seconds} = error} =
               AshHooks.EndpointHealth.series(Attempt, opts ++ [bucket_seconds: size])

      assert Exception.message(error) =~ message
    end

    assert {:error, :from_required} =
             AshHooks.EndpointHealth.series(Attempt, to: ~U[2026-01-02 13:15:00Z])
  end

  test "a disable always follows an EARLIER warning sweep — never the first observation" do
    failing = endpoint!()
    thin = endpoint!()
    healthy = endpoint!()

    # failing: 4/4 dead — meets share AND min_attempts on the FIRST sweep
    for n <- 1..4, do: seed_attempt!(failing.id, "f#{n}", :dead_letter, 100)

    # thin evidence: 2/2 dead — meets share and WARNING threshold only
    seed_attempt!(thin.id, "t1", :dead_letter, 100)
    seed_attempt!(thin.id, "t2", :dead_letter, 100)

    # healthy: all succeeded
    for n <- 1..5, do: seed_attempt!(healthy.id, "h#{n}", :succeeded, 40)

    # Sweep 1: NOBODY disables — the failing endpoint WARNED (durably),
    # the thin endpoint warned, the healthy one untouched
    assert {:ok, %{disabled: 0, warned: 2}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt)

    assert Ash.get!(Endpoint, failing.id, authorize?: false).status == :enabled
    assert Ash.get!(Endpoint, failing.id, authorize?: false).disable_warned_at != nil

    refute_received {[:ash_hooks, :endpoint, :disable], _}

    assert_receive {[:ash_hooks, :endpoint, :disable_warning],
                    %{endpoint_id: failing_id, failure_share: failing_share}}

    assert failing_id == failing.id
    assert_in_delta failing_share, 1.0, 1.0e-9

    assert_receive {[:ash_hooks, :endpoint, :disable_warning], %{endpoint_id: thin_id}}

    assert thin_id == thin.id

    # Sweep 2: the failure held — NOW the breaker opens, and the warned
    # stamp clears with it
    assert {:ok, %{disabled: 1, warned: 0}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt,
               now: DateTime.add(DateTime.utc_now(), 60, :second)
             )

    disabled = Ash.get!(Endpoint, failing.id, authorize?: false)
    assert disabled.status == :disabled
    assert disabled.disable_warned_at == nil
    assert Ash.get!(Endpoint, thin.id, authorize?: false).status == :enabled
    assert Ash.get!(Endpoint, healthy.id, authorize?: false).status == :enabled

    assert_receive {[:ash_hooks, :endpoint, :disable],
                    %{endpoint_id: id, reason: :sustained_failure}}

    assert id == failing.id
  end

  test "recovery below the warning band clears the warned stamp — a later degradation warns again" do
    flaky = endpoint!()

    for n <- 1..4, do: seed_attempt!(flaky.id, "r#{n}", :dead_letter, 100)

    # degrade: warned on the first sweep
    assert {:ok, %{disabled: 0, warned: 1}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt)

    assert Ash.get!(Endpoint, flaky.id, authorize?: false).disable_warned_at != nil

    # recover: the window empties — the stamp clears (a healthy endpoint
    # carries no standing warning)
    Repo.query!("DELETE FROM #{@attempts}")

    assert {:ok, %{disabled: 0, warned: 0}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt)

    assert Ash.get!(Endpoint, flaky.id, authorize?: false).disable_warned_at == nil

    # degrade again: a FRESH warning cycle — sweep warns, the next disables
    for n <- 1..4, do: seed_attempt!(flaky.id, "d#{n}", :dead_letter, 100)

    assert {:ok, %{disabled: 0, warned: 1}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt)

    assert Ash.get!(Endpoint, flaky.id, authorize?: false).status == :enabled

    assert {:ok, %{disabled: 1, warned: 0}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt,
               now: DateTime.add(DateTime.utc_now(), 60, :second)
             )

    assert Ash.get!(Endpoint, flaky.id, authorize?: false).status == :disabled
  end

  test "the auto_disable DSL rejects out-of-band shares" do
    source = """
    defmodule AshHooks.BadShareEndpoint do
      use Ash.Resource,
        domain: AshHooks.EndpointHealthTest.Domain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshHooks.Endpoint]

      endpoint do
        auto_disable do
          failure_share(1.5)
        end
      end
    end
    """

    assert_raise Spark.Error.DslError, ~r/must be a number in \(0, 1\]/, fn ->
      Code.compile_string(source)
    end
  after
    _ = :code.purge(AshHooks.BadShareEndpoint)
    _ = :code.delete(AshHooks.BadShareEndpoint)
  end

  test "the warning thresholds default from the disable thresholds" do
    # warning_share defaults to failure_share; warning_min_attempts to
    # half of min_attempts (at least 1) — asserted through the resolved
    # policy of the test's own Endpoint (share 0.5, min 4 → warn at 2)
    policy = AshHooks.Endpoint.auto_disable_policy(Endpoint)

    assert policy.warning_share == policy.failure_share
    assert policy.warning_min_attempts == 2
    assert policy.failure_window_seconds == 3_600

    # a defaults-only declaration resolves the documented defaults
    source = """
    defmodule AshHooks.DefaultPolicyEndpoint do
      use Ash.Resource,
        domain: AshHooks.EndpointHealthTest.Domain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshHooks.Endpoint]

      endpoint do
        auto_disable do
        end
      end
    end
    """

    modules = Code.compile_string(source)

    assert {AshHooks.DefaultPolicyEndpoint, _beam} =
             List.keyfind(modules, AshHooks.DefaultPolicyEndpoint, 0)

    default = AshHooks.Endpoint.auto_disable_policy(AshHooks.DefaultPolicyEndpoint)

    assert default.failure_window_seconds == 3_600
    assert default.failure_share == 0.95
    assert default.min_attempts == 10
    assert default.warning_share == 0.95
    assert default.warning_min_attempts == 5
  after
    _ = :code.purge(AshHooks.DefaultPolicyEndpoint)
    _ = :code.delete(AshHooks.DefaultPolicyEndpoint)
  end

  test "error arms: bad stats args, storage faults, and plain reads" do
    endpoint = endpoint!()

    # the no-opts call names the argument error (the \\ [] arm)
    assert {:error, %AshHooks.Errors.Unknown.UnknownError{error: error}} =
             AshHooks.EndpointHealth.stats(Attempt)

    assert error =~ ":endpoint_id"

    # All enabled endpoints are attempted and failed reads report incompleteness.
    other_endpoint = endpoint!()
    Repo.query!("DROP TABLE IF EXISTS #{@attempts}")

    parent = self()
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:ash_hooks, :endpoint_health, :read_failed],
        fn _, measurements, metadata, _ ->
          send(parent, {:history_read_failed, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %{disabled: 0, warned: 0, unread: 2}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: DateTime.utc_now())

    failed_ids =
      for _ <- 1..2 do
        assert_receive {:history_read_failed, %{count: 1}, metadata}
        assert metadata == %{endpoint_id: metadata.endpoint_id, reason: "unclassified"}
        metadata.endpoint_id
      end

    assert Enum.sort(failed_ids) == Enum.sort([endpoint.id, other_endpoint.id])
    refute_received {:history_read_failed, _, _}

    # and stats surfaces the read error
    assert {:error, %Ash.Error.Unknown{}} =
             AshHooks.EndpointHealth.stats(Attempt, endpoint_id: endpoint.id)

    assert {:error, %Ash.Error.Unknown{}} =
             AshHooks.EndpointHealth.stats_by_endpoint(Attempt,
               endpoint_ids: [endpoint.id, other_endpoint.id]
             )

    assert {:error, %Ash.Error.Unknown{}} = AshHooks.EndpointHealth.series(Attempt)

    # the endpoints read itself failing is an error
    recreate_attempts!()

    Repo.query!("DROP TABLE #{@endpoints}")

    assert {:error, %Ash.Error.Unknown{}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: DateTime.utc_now())

    recreate_endpoints!()
  end

  test "the sweep re-runs cleanly and skips policy-less resources" do
    # a plain endpoint with failing attempts is never considered
    plain = endpoint!(@plain)
    for n <- 1..6, do: seed_attempt!(plain.id, "p#{n}", :dead_letter, 10)

    assert {:ok, %{disabled: 0, warned: 0}} =
             AshHooks.EndpointHealth.sweep(PlainEndpoint, Attempt)

    assert Ash.get!(PlainEndpoint, plain.id, authorize?: false).status == :enabled

    # warn sweep, disable sweep, then nothing more — a disabled endpoint
    # is out of the sweep's consideration set
    failing = endpoint!()
    for n <- 1..4, do: seed_attempt!(failing.id, "s#{n}", :dead_letter, 10)

    assert {:ok, %{disabled: 0, warned: 1}} = AshHooks.EndpointHealth.sweep(Endpoint, Attempt)

    assert {:ok, %{disabled: 1, warned: 0}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt,
               now: DateTime.add(DateTime.utc_now(), 60, :second)
             )

    assert {:ok, %{disabled: 0, warned: 0}} = AshHooks.EndpointHealth.sweep(Endpoint, Attempt)
  end

  defp recreate_attempts! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@attempts} (
      id TEXT PRIMARY KEY, delivery_pk TEXT NOT NULL, endpoint_id TEXT NOT NULL,
      event_uuid TEXT NOT NULL, event_type TEXT NOT NULL, attempt INTEGER NOT NULL,
      outcome TEXT NOT NULL, reason TEXT, response_status INTEGER,
      response_snippet TEXT, response_headers TEXT, latency_ms INTEGER,
      signing_key_ref TEXT, test INTEGER NOT NULL DEFAULT 0,
      attempted_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@attempts}_unique_attempt_index ON #{@attempts} (delivery_pk, attempt)"
    )
  end

  defp recreate_endpoints! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@endpoints} (
      id TEXT PRIMARY KEY, url TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL, previous_secret_ref TEXT, legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT, disable_warned_at TEXT
    )
    """)
  end

  @tag release_fix: 3
  test "release health counts only committed disable writes" do
    endpoint = endpoint!()
    for n <- 1..4, do: seed_attempt!(endpoint.id, n, :dead_letter, 10)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    Repo.query!("UPDATE #{@endpoints} SET disable_warned_at = ? WHERE id = ?", [
      DateTime.to_iso8601(DateTime.add(now, -120, :second)),
      endpoint.id
    ])

    Repo.query!(
      "CREATE TRIGGER release_disable_abort BEFORE UPDATE OF status ON #{@endpoints} WHEN NEW.status = 'disabled' BEGIN SELECT RAISE(ABORT, 'disable rejected'); END"
    )

    on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS release_disable_abort") end)
    assert {:ok, %{disabled: 0}} = AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: now)
    refute_received {[:ash_hooks, :endpoint, :disable], _}
    assert Ash.get!(Endpoint, endpoint.id, authorize?: false).disable_warned_at != nil
  end

  @tag release_fix: 3
  test "release health counts only committed warning markers" do
    endpoint = endpoint!()
    for n <- 1..4, do: seed_attempt!(endpoint.id, n, :dead_letter, 10)

    Repo.query!(
      "CREATE TRIGGER release_warning_abort BEFORE UPDATE OF disable_warned_at ON #{@endpoints} BEGIN SELECT RAISE(ABORT, 'warning rejected'); END"
    )

    on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS release_warning_abort") end)
    assert {:ok, %{warned: 0}} = AshHooks.EndpointHealth.sweep(Endpoint, Attempt)
    refute_received {[:ash_hooks, :endpoint, :disable_warning], _}
  end

  @tag release_fix: 4
  test "release health rejects an upper bound without a lower bound" do
    endpoint = endpoint!()
    seed_attempt!(endpoint.id, 1, :succeeded, 10)

    assert {:error, :from_required} =
             AshHooks.EndpointHealth.stats(Attempt,
               endpoint_id: endpoint.id,
               to: DateTime.utc_now()
             )
  end

  @tag release_fix: 5
  test "release health enforces the warning interval on early and overlapping sweeps" do
    endpoint = endpoint!()
    for n <- 1..4, do: seed_attempt!(endpoint.id, n, :dead_letter, 10)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    assert {:ok, %{disabled: 0, warned: 1}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: now)

    assert {:ok, %{disabled: 0}} = AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: now)

    assert {:ok, %{disabled: 0}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: DateTime.add(now, 59, :second))

    assert Ash.get!(Endpoint, endpoint.id, authorize?: false).status == :enabled

    assert {:ok, %{disabled: 1}} =
             AshHooks.EndpointHealth.sweep(Endpoint, Attempt, now: DateTime.add(now, 60, :second))
  end

  test "a host warning interval is honored beyond the default boundary" do
    endpoint = endpoint!()
    for n <- 1..4, do: seed_attempt!(endpoint.id, n, :dead_letter, 10)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    assert {:ok, %{warned: 1, disabled: 0}} =
             AshHooks.EndpointHealth.sweep(CustomIntervalEndpoint, Attempt, now: now)

    for elapsed <- [60, 119] do
      assert {:ok, %{disabled: 0}} =
               AshHooks.EndpointHealth.sweep(CustomIntervalEndpoint, Attempt,
                 now: DateTime.add(now, elapsed, :second)
               )

      assert Ash.get!(Endpoint, endpoint.id, authorize?: false).status == :enabled
    end

    assert {:ok, %{disabled: 1}} =
             AshHooks.EndpointHealth.sweep(CustomIntervalEndpoint, Attempt,
               now: DateTime.add(now, 120, :second)
             )
  end
end
