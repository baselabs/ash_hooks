# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.EventLogTest do
  @moduledoc """
  The event log: one row per DISPATCHED event — id, type, version, time,
  exact payload bytes — recorded whether or not any endpoint was enabled,
  with its own retention. Queried by type and time range with keyset
  pagination. Replayed — one event or a filtered set — to a CHOSEN
  endpoint (including one that was off when the event happened or was
  added later), keeping the event id and recording who asked.
  """

  defmodule Endpoint do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("event_log_endpoints")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end

    endpoint do
      version_pinning(:on)
    end
  end

  defmodule Subscription do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Subscription]

    sqlite do
      table("event_log_subscriptions")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    subscription do
      endpoint_resource(AshHooks.EventLogTest.Endpoint)
      pausable(:on)
      filter_attributes([:store])
    end
  end

  defmodule Delivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("event_log_deliveries")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      timestamps()
    end

    actions do
      defaults([:read])
    end

    outbound_delivery do
      resend_tracking(:on)
    end
  end

  defmodule ExpandedSubscription do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Subscription]

    sqlite do
      table("event_log_subscriptions")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    subscription do
      endpoint_resource(AshHooks.EventLogTest.Endpoint)
      pausable(:on)
      filter_attributes([:store, :tier])
    end
  end

  defmodule EventLog do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundEvent]

    sqlite do
      table("event_log_events")
      repo(AshHooks.Test.Repo)
    end

    outbound_event do
      replay_context :on
    end

    attributes do
      timestamps()
    end

    actions do
      defaults([:read])
    end
  end

  defmodule Emitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("event_log_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.EventLogTest.Subscription)
        deliveries(AshHooks.EventLogTest.Delivery)
        events(AshHooks.EventLogTest.EventLog)
        version(3)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
        payload_version 3, data: AshHooks.TestPayload, example: %{body: "sample"}
        transform from: 1, to: 3, via: {AshHooks.TestPayload, :transform}
        transform from: 3, to: 1, via: {AshHooks.EventLogTest, :variant}
      end

      outbound :order_canceled do
        subscriptions AshHooks.EventLogTest.Subscription
        deliveries AshHooks.EventLogTest.Delivery
        events AshHooks.EventLogTest.EventLog
        version 3
        payload_version 3, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule ExpandedEmitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: Ash.DataLayer.Simple,
      extensions: [AshHooks]

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.EventLogTest.ExpandedSubscription)
        deliveries(AshHooks.EventLogTest.Delivery)
        events(AshHooks.EventLogTest.EventLog)
        version(3)
        payload_version 3, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

    resources do
      resource(AshHooks.EventLogTest.Endpoint)
      resource(AshHooks.EventLogTest.Subscription)
      resource(AshHooks.EventLogTest.ExpandedSubscription)
      resource(AshHooks.EventLogTest.Delivery)
      resource(AshHooks.EventLogTest.EventLog)
      resource(AshHooks.EventLogTest.Emitter)
      resource(AshHooks.EventLogTest.ExpandedEmitter)
      resource(AshHooks.EventLogTest.TenantLog)
      resource(AshHooks.EventLogTest.MismatchedEmitter)
      resource(AshHooks.EventLogTest.PlainDelivery)
      resource(AshHooks.EventLogTest.PlainEmitter)
    end
  end

  use ExUnit.Case, async: false

  alias AshHooks.Test.{HttpReceiver, Repo}

  @endpoints "event_log_endpoints"
  @subscriptions "event_log_subscriptions"
  @deliveries "event_log_deliveries"
  @events "event_log_events"
  @emitters "event_log_emitters"
  @plain_deliveries "event_log_plain_deliveries"
  @payload Jason.encode!(%{"order" => 1})
  @wire AshHooks.TestPayload.wire(:order_paid, @payload, 3)

  setup_all do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@endpoints} (
      id TEXT PRIMARY KEY, url TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL, previous_secret_ref TEXT, legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT, pinned_payload_version INTEGER
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@subscriptions} (
      id TEXT PRIMARY KEY, event_types TEXT NOT NULL, endpoint_id TEXT NOT NULL, signing_mode TEXT,
      paused INTEGER NOT NULL DEFAULT 0, event_filters TEXT
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@deliveries} (
      id TEXT PRIMARY KEY, event_uuid TEXT NOT NULL,
      fact_id TEXT, payload_version INTEGER, event_type TEXT NOT NULL,
      payload BLOB NOT NULL, endpoint_id TEXT NOT NULL, subscription_id TEXT,
      signing_mode TEXT, status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0, response_status INTEGER,
      response_snippet TEXT, last_error TEXT, next_attempt_at TEXT,
      dispatch_source TEXT NOT NULL DEFAULT 'v1:direct:unbound',
      dispatch_route TEXT NOT NULL DEFAULT 'v1:route:unbound',
      attempt_token TEXT, send_lease_expires_at TEXT,
      enqueue_token TEXT, enqueue_lease_expires_at TEXT,
      endpoint_snapshot TEXT,
      resend_baseline INTEGER NOT NULL DEFAULT 0,
      resend_count INTEGER NOT NULL DEFAULT 0,
      last_resend_by TEXT, last_resend_at TEXT,
      inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@deliveries}_unique_delivery_index ON #{@deliveries} (endpoint_id, event_uuid)"
    )

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@events} (
      id TEXT PRIMARY KEY, event_uuid TEXT NOT NULL, event_type TEXT NOT NULL,
      fact_id TEXT, dispatch_source TEXT NOT NULL,
      version INTEGER, payload BLOB NOT NULL, replay_context TEXT,
      inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@events}_unique_event_index ON #{@events} (event_uuid)"
    )

    Repo.query!("CREATE TABLE IF NOT EXISTS #{@emitters} (id TEXT PRIMARY KEY)")

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@plain_deliveries} (
      id TEXT PRIMARY KEY, event_uuid TEXT NOT NULL,
      fact_id TEXT, payload_version INTEGER, event_type TEXT NOT NULL,
      payload BLOB NOT NULL, endpoint_id TEXT NOT NULL, subscription_id TEXT,
      signing_mode TEXT, status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0, response_status INTEGER,
      response_snippet TEXT, last_error TEXT, next_attempt_at TEXT,
      dispatch_source TEXT NOT NULL DEFAULT 'v1:direct:unbound',
      dispatch_route TEXT NOT NULL DEFAULT 'v1:route:unbound',
      attempt_token TEXT, send_lease_expires_at TEXT,
      enqueue_token TEXT, enqueue_lease_expires_at TEXT,
      endpoint_snapshot TEXT,
      inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@plain_deliveries}_unique_delivery_index ON #{@plain_deliveries} (endpoint_id, event_uuid)"
    )

    on_exit(fn ->
      Repo.query!("DROP TABLE IF EXISTS #{@events}")
      Repo.query!("DROP TABLE IF EXISTS #{@deliveries}")
      Repo.query!("DROP TABLE IF EXISTS #{@plain_deliveries}")
      Repo.query!("DROP TABLE IF EXISTS #{@subscriptions}")
      Repo.query!("DROP TABLE IF EXISTS #{@endpoints}")
      Repo.query!("DROP TABLE IF EXISTS #{@emitters}")
    end)

    :ok
  end

  setup do
    Repo.query!("DELETE FROM #{@events}")
    Repo.query!("DELETE FROM #{@deliveries}")
    Repo.query!("DELETE FROM #{@plain_deliveries}")
    Repo.query!("DELETE FROM #{@subscriptions}")
    Repo.query!("DELETE FROM #{@endpoints}")
    Repo.query!("DELETE FROM #{@emitters}")
    :ok
  end

  defp endpoint!(status \\ :enabled) do
    Ash.create!(
      Endpoint,
      %{url: "https://hooks.example.test/hook", secret_ref: "el-main", status: status},
      authorize?: false
    )
  end

  defp subscribe!(endpoint, attrs \\ %{}) do
    Ash.create!(
      Subscription,
      Map.merge(%{endpoint_id: endpoint.id, event_types: ["order_paid"]}, attrs),
      authorize?: false
    )
  end

  defp dispatch!(id, metadata \\ %{}) do
    {:ok, event} =
      AshHooks.TestPayload.event(type: "order_paid", body: @payload, id: id, metadata: metadata)

    AshHooks.dispatch(Emitter, :order_paid, event)
  end

  def variant(data, _context), do: {:ok, %{data | body: ~s({"store":"s1","version":1})}}

  defp replay(endpoint, opts) do
    AshHooks.OutboundEvent.replay(
      EventLog,
      endpoint,
      Keyword.merge(
        [
          event_type: "order_paid",
          deliveries: Delivery,
          declaration: {Emitter, :order_paid},
          endpoints: Endpoint,
          requested_by: "ops"
        ],
        opts
      )
    )
  end

  test "each dispatched event records ONCE, whatever the fanout" do
    a = endpoint!()
    b = endpoint!()

    for ep <- [a, b],
        do:
          Ash.create!(Subscription, %{endpoint_id: ep.id, event_types: ["order_paid"]},
            authorize?: false
          )

    assert {:ok, results} = dispatch!("msg_el_multi")
    assert length(results) == 2

    [logged] = Ash.read!(EventLog, authorize?: false)
    assert logged.event_uuid == "msg_el_multi"
    assert logged.event_type == "order_paid"
    assert logged.version == 3
    assert logged.payload == @wire
    assert logged.inserted_at != nil
  end

  test "an event with NO matching endpoint still records" do
    endpoint!(:disabled)

    assert {:ok, []} = dispatch!("msg_el_none")

    [logged] = Ash.read!(EventLog, authorize?: false)
    assert logged.event_uuid == "msg_el_none"
  end

  test "a re-dispatch of the same event id records once (idempotent)" do
    endpoint!()
    dispatch!("msg_el_twice")
    dispatch!("msg_el_twice")

    assert length(Ash.read!(EventLog, authorize?: false)) == 1
  end

  test "a failed event-log write never stops the fanout (telemetry carries it)" do
    test_pid = self()

    :telemetry.attach_many(
      "event-log-test",
      [[:ash_hooks, :event, :record_failed]],
      fn event, _m, metadata, _c -> send(test_pid, {event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("event-log-test") end)

    endpoint!()

    Repo.query!("DROP TABLE #{@events}")

    assert {:ok, []} = dispatch!("msg_el_write_fail")

    assert_receive {[:ash_hooks, :event, :record_failed], %{event_uuid: "msg_el_write_fail"}}

    recreate_events!()
  end

  test "the log queries by type and time range with keyset pagination" do
    endpoint!()

    for i <- 1..3, do: dispatch!("msg_el_q#{i}")

    {:ok, %{records: page, next_cursor: cursor}} =
      AshHooks.OutboundEvent.list(EventLog, event_type: "order_paid", limit: 2)

    assert length(page) == 2
    assert is_binary(cursor)

    {:ok, %{records: rest, next_cursor: nil}} =
      AshHooks.OutboundEvent.list(EventLog, event_type: "order_paid", limit: 2, after: cursor)

    assert length(rest) == 1

    assert {:ok, %{records: []}} =
             AshHooks.OutboundEvent.list(EventLog,
               event_type: "order_paid",
               from: DateTime.add(DateTime.utc_now(), 60, :second)
             )

    # a to-bound alone and a both-bounds window compose too
    {:ok, %{records: to_bound}} =
      AshHooks.OutboundEvent.list(EventLog,
        event_type: "order_paid",
        to: DateTime.add(DateTime.utc_now(), 60, :second)
      )

    assert to_bound != []

    {:ok, %{records: both_bounds}} =
      AshHooks.OutboundEvent.list(EventLog,
        event_type: "order_paid",
        from: DateTime.add(DateTime.utc_now(), -60, :second),
        to: DateTime.add(DateTime.utc_now(), 60, :second)
      )

    assert both_bounds != []

    # and an empty sweep of prune is a clean zero (a cutoff nothing meets)
    assert {:ok, 0} =
             AshHooks.OutboundEvent.prune(EventLog,
               older_than: DateTime.add(DateTime.utc_now(), -86_400, :second)
             )
  end

  test "the log prunes by its own retention" do
    endpoint!()
    dispatch!("msg_el_prune")

    Repo.query!("UPDATE #{@events} SET inserted_at = '2020-01-01T00:00:00Z'")

    assert {:ok, 1} =
             AshHooks.OutboundEvent.prune(EventLog,
               older_than: DateTime.add(DateTime.utc_now(), -1, :second)
             )

    assert Ash.read!(EventLog, authorize?: false) == []
  end

  describe "replay" do
    test "filters and pause govern missing deliveries and their dry-run count" do
      assert {:ok, []} = dispatch!("filter-s1", %{"store" => "s1", "private" => "omit"})
      assert {:ok, []} = dispatch!("filter-s2", %{"store" => "s2", "private" => "omit"})

      endpoint = endpoint!()
      subscription = subscribe!(endpoint, %{event_filters: %{"store" => "s1"}})
      paused = endpoint!()
      subscribe!(paused, %{event_filters: %{"store" => "s1"}, paused: true})
      wrong_type = endpoint!()
      subscribe!(wrong_type, %{event_types: ["another_event"]})

      for {uuid, store} <- [{"filter-s1", "s1"}, {"filter-s2", "s2"}] do
        assert {:ok, %{records: [logged]}} =
                 AshHooks.OutboundEvent.list(EventLog, event_uuid: uuid)

        assert Jason.decode!(logged.replay_context.metadata_json) == %{"store" => store}
        refute logged.replay_context.complete
      end

      for ineligible <- [paused, wrong_type, endpoint!()] do
        assert {:ok, %{count: 0}} = replay(ineligible, dry_run: true)
        assert {:ok, %{created: 0, re_sent: 0, skipped: 2, errors: []}} = replay(ineligible, [])
      end

      assert {:ok, %{count: 1}} = replay(endpoint, dry_run: true)
      assert Ash.read!(Delivery, authorize?: false) == []
      assert {:ok, %{created: 1, re_sent: 0, skipped: 1, errors: []}} = replay(endpoint, [])
      assert [row] = Ash.read!(Delivery, authorize?: false)

      assert {row.event_uuid, row.endpoint_id, row.subscription_id} ==
               {"filter-s1", endpoint.id, subscription.id}
    end

    test "replay skips an event ID logged for a different declaration type" do
      uuid = "other-declaration"

      Ash.create!(
        EventLog,
        %{
          event_uuid: uuid,
          event_type: "order_canceled",
          dispatch_source: AshHooks.OutboundBinding.source(Emitter, :order_canceled, Endpoint),
          version: 3,
          payload: AshHooks.TestPayload.wire(:order_canceled, @payload, 3)
        },
        action: :record,
        authorize?: false
      )

      endpoint = endpoint!()
      subscribe!(endpoint, %{event_types: ["*"]})

      assert {:ok, %{created: 0, re_sent: 0, skipped: 1, errors: []}} =
               replay(endpoint, event_uuid: uuid)

      assert Ash.read!(Delivery, authorize?: false) == []
    end

    test "filtered replay refuses malformed and non-object metadata JSON in retained rows" do
      endpoint = endpoint!()
      subscribe!(endpoint, %{event_filters: %{"store" => "s1"}})

      for {uuid, encoded} <- [{"malformed-context", "{"}, {"non-object-context", "[]"}] do
        logged =
          Ash.create!(
            EventLog,
            %{
              event_uuid: uuid,
              event_type: "order_paid",
              dispatch_source: AshHooks.OutboundBinding.source(Emitter, :order_paid, Endpoint),
              version: 3,
              payload: @wire,
              replay_context: %{metadata_json: encoded, captured_keys: ["store"], complete: true}
            },
            action: :record,
            authorize?: false
          )

        assert logged.replay_context.metadata_json == encoded

        assert {:ok,
                %{created: 0, re_sent: 0, skipped: 0, errors: [:replay_metadata_unavailable]}} =
                 replay(endpoint, event_uuid: uuid)
      end

      assert Ash.read!(Delivery, authorize?: false) == []
    end

    test "pre-capture and over-limit rows refuse filters but still support unfiltered replay" do
      old =
        Ash.create!(
          EventLog,
          %{
            event_uuid: "pre-capture",
            event_type: "order_paid",
            dispatch_source: AshHooks.OutboundBinding.source(Emitter, :order_paid, Endpoint),
            version: 3,
            payload: @wire
          },
          action: :record,
          authorize?: false
        )

      assert is_nil(old.replay_context)
      oversized = %{"store" => String.duplicate("x", 1_048_576)}

      assert {:error, :invalid_publication_metadata} = dispatch!("over-limit", oversized)

      context =
        AshHooks.OutboundEvent.capture_context(Subscription, %{metadata: oversized, version: 3})

      assert context == %{complete: false, event_version: 3}

      Ash.create!(
        EventLog,
        %{
          event_uuid: "over-limit",
          event_type: "order_paid",
          dispatch_source: AshHooks.OutboundBinding.source(Emitter, :order_paid, Endpoint),
          version: 3,
          payload: @wire,
          replay_context: context
        },
        action: :record,
        authorize?: false
      )

      filtered = endpoint!()
      subscribe!(filtered, %{event_filters: %{"store" => "s1"}})
      unfiltered = endpoint!()
      subscribe!(unfiltered)

      assert {:ok, %{count: 0}} = replay(filtered, dry_run: true)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: errors}} = replay(filtered, [])
      assert errors == [:replay_metadata_unavailable, :replay_metadata_unavailable]
      assert Ash.read!(Delivery, authorize?: false) == []

      assert {:ok, %{count: 2}} = replay(unfiltered, dry_run: true)
      assert {:ok, %{created: 2, re_sent: 0, skipped: 0, errors: []}} = replay(unfiltered, [])

      assert Enum.all?(Ash.read!(Delivery, authorize?: false), fn row ->
               row.endpoint_id == unfiltered.id and row.payload == @wire
             end)
    end

    test "replay refuses a different emitter with the same event name" do
      uuid = "expanded-filters"
      assert {:ok, []} = dispatch!(uuid, %{"store" => "s1", "tier" => "gold"})

      assert {:ok, %{records: [logged]}} = AshHooks.OutboundEvent.list(EventLog, event_uuid: uuid)
      assert Jason.decode!(logged.replay_context.metadata_json) == %{"store" => "s1"}
      refute logged.replay_context.complete

      endpoint = endpoint!()

      Ash.create!(
        ExpandedSubscription,
        %{
          endpoint_id: endpoint.id,
          event_types: ["order_paid"],
          event_filters: %{"tier" => "gold"}
        },
        authorize?: false
      )

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [:declaration_mismatch]}} =
               replay(endpoint, event_uuid: uuid, declaration: {ExpandedEmitter, :order_paid})

      assert logged.replay_context.captured_keys == ["store"]
      assert Ash.read!(Delivery, authorize?: false) == []
    end

    test "replay transforms typed data with complete or partial filter capture" do
      {server, port} = HttpReceiver.start()
      on_exit(fn -> :inets.stop(:httpd, server) end)

      fanout = endpoint!()
      Ash.update!(fanout, %{pinned_payload_version: 1}, authorize?: false)
      subscribe!(fanout, %{event_filters: %{"store" => "s1"}})
      assert {:ok, [%{status: :deferred}]} = dispatch!("variant-complete", %{"store" => "s1"})

      assert {:ok, [%{status: :deferred}]} =
               dispatch!("variant-incomplete", %{"store" => "s1", "private" => "omit"})

      endpoint = endpoint!()

      Ash.update!(
        endpoint,
        %{pinned_payload_version: 1, url: "http://localhost:#{port}/200"},
        authorize?: false
      )

      subscribe!(endpoint, %{event_filters: %{"store" => "s1"}})

      opts = [enqueue: {__MODULE__, :capture_replay}]
      assert {:ok, %{count: 2}} = replay(endpoint, Keyword.put(opts, :dry_run, true))
      refute_received {:release_replay, _, _}

      assert {:ok, %{created: 2, re_sent: 0, skipped: 0, errors: []}} =
               replay(endpoint, opts)

      assert_received {:release_replay, replayed, event}
      assert replayed.endpoint_id == endpoint.id
      assert replayed.event_uuid == "variant-complete"
      assert event.payload == replayed.payload

      assert event.payload ==
               AshHooks.TestPayload.wire(:order_paid, ~s({"store":"s1","version":1}), 1)

      [original] =
        Enum.filter(Ash.read!(Delivery, authorize?: false), fn row ->
          row.endpoint_id == fanout.id and row.event_uuid == replayed.event_uuid
        end)

      assert original.payload == replayed.payload

      assert Enum.any?(Ash.read!(Delivery, authorize?: false), fn row ->
               row.endpoint_id == endpoint.id and row.event_uuid == "variant-incomplete"
             end)

      secret = AshHooks.Signing.generate_secret()

      assert :ok =
               AshHooks.Delivery.run(%{"delivery_pk" => AshHooks.PrimaryKey.encode(replayed)},
                 deliveries: Delivery,
                 endpoints: Endpoint,
                 secret_resolver: fn "el-main" -> {:ok, secret} end,
                 destination_policy: fn _, _ -> :allow end,
                 http_opts: [validate_destination: false]
               )

      expected = original.payload
      assert_receive {:http_received, %{body: ^expected}}
    end

    test "a pin to the logged version uses the logged bytes when capture is incomplete" do
      uuid = "pin-to-logged"
      assert {:ok, []} = dispatch!(uuid, %{"store" => "s1", "private" => "x"})

      assert {:ok, %{records: [logged]}} = AshHooks.OutboundEvent.list(EventLog, event_uuid: uuid)
      assert logged.version == 3
      refute logged.replay_context.complete

      endpoint = endpoint!()
      Ash.update!(endpoint, %{pinned_payload_version: 3}, authorize?: false)
      subscribe!(endpoint, %{event_filters: %{"store" => "s1"}})

      assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
               replay(endpoint, event_uuid: uuid)

      assert [%{event_uuid: ^uuid, payload: payload}] = Ash.read!(Delivery, authorize?: false)
      assert payload == logged.payload
    end

    test "a pre-capture row reuses logged bytes when the pin equals the logged version" do
      Ash.create!(
        EventLog,
        %{
          event_uuid: "pre-capture-pin",
          event_type: "order_paid",
          dispatch_source: AshHooks.OutboundBinding.source(Emitter, :order_paid, Endpoint),
          version: 3,
          payload: @wire
        },
        action: :record,
        authorize?: false
      )

      endpoint = endpoint!()
      Ash.update!(endpoint, %{pinned_payload_version: 3}, authorize?: false)
      subscribe!(endpoint)

      assert {:ok, %{count: 1}} = replay(endpoint, dry_run: true)

      assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
               replay(endpoint, [])

      assert [%{payload: @wire, payload_version: 3}] = Ash.read!(Delivery, authorize?: false)
    end

    test "a delivery read storage error is reported without attempting a replay insert" do
      ep = endpoint!()
      dispatch!("msg_el_delivery_read_failure")
      handler = make_ref()
      parent = self()

      prefix =
        Repo.config()[:telemetry_prefix] ||
          Enum.map(Module.split(Repo), &String.to_atom(Macro.underscore(&1)))

      :ok =
        :telemetry.attach(
          handler,
          prefix ++ [:query],
          fn _, _, metadata, _ -> send(parent, {handler, metadata.query}) end,
          nil
        )

      try do
        Repo.query!("ALTER TABLE #{@deliveries} RENAME TO event_log_unavailable_deliveries")

        assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [error]}} =
                 AshHooks.OutboundEvent.replay(EventLog, ep,
                   event_uuid: "msg_el_delivery_read_failure",
                   deliveries: Delivery,
                   declaration: {Emitter, :order_paid},
                   endpoints: Endpoint,
                   requested_by: "ops"
                 )

        assert is_exception(error)
        assert Exception.message(error) =~ "event_log_deliveries"
        queries = replay_queries(handler, [])
        assert Enum.any?(queries, &String.contains?(&1, "SELECT"))
        refute Enum.any?(queries, &String.contains?(&1, "INSERT"))
      after
        Repo.query!("ALTER TABLE event_log_unavailable_deliveries RENAME TO #{@deliveries}")
        :telemetry.detach(handler)
      end

      assert Ash.read!(Delivery, authorize?: false) == []
    end

    test "a replay subscription read failure is returned and the event remains replayable" do
      endpoint = endpoint!()
      assert {:ok, []} = dispatch!("replay_subscription_read_failure")
      subscribe!(endpoint)
      opts = [event_uuid: "replay_subscription_read_failure"]

      Repo.query!("ALTER TABLE #{@subscriptions} RENAME TO event_log_unavailable_subscriptions")

      try do
        assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [error]}} =
                 replay(endpoint, opts)

        assert Exception.message(error) =~ @subscriptions
        assert Ash.read!(Delivery, authorize?: false) == []
      after
        Repo.query!("ALTER TABLE event_log_unavailable_subscriptions RENAME TO #{@subscriptions}")
      end

      assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} = replay(endpoint, opts)
    end

    test "replaying one event to an endpoint that had no row creates it, id kept, who recorded" do
      original = endpoint!(:disabled)
      later = endpoint!()

      Ash.create!(Subscription, %{endpoint_id: original.id, event_types: ["order_paid"]},
        authorize?: false
      )

      dispatch!("msg_el_replay_new")

      subscribe!(later)

      assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, later,
                 event_uuid: "msg_el_replay_new",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops-replay"
               )

      [row] = Ash.read!(Delivery, authorize?: false)
      assert row.endpoint_id == later.id
      assert row.event_uuid == "msg_el_replay_new"
      assert row.payload == @wire
      assert row.last_resend_by == "ops-replay"
    end

    test "replaying over an existing TERMINAL row re-arms it, who recorded on the row" do
      ep = endpoint!()

      Ash.create!(Subscription, %{endpoint_id: ep.id, event_types: ["order_paid"]},
        authorize?: false
      )

      dispatch!("msg_el_replay_term")

      Repo.query!(
        "UPDATE #{@deliveries} SET status = 'dead_letter', attempts = 2 WHERE endpoint_id = ?",
        [
          ep.id
        ]
      )

      assert {:ok, %{created: 0, re_sent: 1, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_uuid: "msg_el_replay_term",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops-replay",
                 enqueue: fn _row, _event -> :ok end
               )

      [existing] = Ash.read!(Delivery, authorize?: false)
      row = Ash.get!(Delivery, existing.id, authorize?: false)

      assert row.status == :pending
      assert row.event_uuid == "msg_el_replay_term"
      assert row.last_resend_by == "ops-replay"
    end

    test "replay reports a failed enqueue instead of counting it" do
      replay_to = fn endpoint, uuid, enqueue ->
        AshHooks.OutboundEvent.replay(EventLog, endpoint,
          event_uuid: uuid,
          deliveries: Delivery,
          declaration: {Emitter, :order_paid},
          endpoints: Endpoint,
          requested_by: "ops",
          enqueue: enqueue
        )
      end

      row_for = fn endpoint ->
        Delivery
        |> Ash.read!(authorize?: false)
        |> Enum.find(&(&1.endpoint_id == endpoint.id))
      end

      # a created row whose enqueue returns an error is marked like dispatch marks it
      dispatch!("msg_el_enqueue_error")
      rejected = endpoint!()
      subscribe!(rejected)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [{:enqueue_failed, _}]}} =
               replay_to.(rejected, "msg_el_enqueue_error", fn _row, _event ->
                 {:error, :queue_rejected}
               end)

      assert row_for.(rejected).status == :enqueue_failed

      # a raising enqueuer is contained to its row; the replay still returns
      dispatch!("msg_el_enqueue_raise")
      raising = endpoint!()
      subscribe!(raising)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [{:enqueue_failed, _}]}} =
               replay_to.(raising, "msg_el_enqueue_raise", fn _row, _event ->
                 raise "queue down"
               end)

      assert row_for.(raising).status == :enqueue_failed

      # an invalid enqueue result is a failure, not a created row
      dispatch!("msg_el_enqueue_invalid")
      invalid = endpoint!()
      subscribe!(invalid)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [{:enqueue_failed, _}]}} =
               replay_to.(invalid, "msg_el_enqueue_invalid", fn _row, _event -> :queued end)

      assert row_for.(invalid).status == :enqueue_failed

      # a re-armed terminal row whose enqueue fails stays re-armed and is reported
      terminal = endpoint!()
      subscribe!(terminal)
      dispatch!("msg_el_resend_enqueue_error")

      Repo.query!("UPDATE #{@deliveries} SET status = 'dead_letter' WHERE endpoint_id = ?", [
        terminal.id
      ])

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [{:enqueue_failed, _}]}} =
               replay_to.(terminal, "msg_el_resend_enqueue_error", fn _row, _event ->
                 {:error, :queue_rejected}
               end)

      assert row_for.(terminal).status == :pending
    end

    test "replaying a filter of events to one endpoint" do
      ep = endpoint!()

      for i <- 1..2, do: dispatch!("msg_el_bulk#{i}")

      dispatch!("other_type_msg")
      subscribe!(ep)

      assert {:ok, %{created: 3, re_sent: 0, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_type: "order_paid",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops-bulk"
               )

      rows = Ash.read!(Delivery, authorize?: false)
      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.endpoint_id == ep.id))
    end

    test "replay keeps per-row failures apart from live skips in one batch" do
      ep = endpoint!()
      dispatch!("msg_el_batch_missing")

      Ash.create!(
        Subscription,
        %{endpoint_id: ep.id, event_types: ["order_paid"], signing_mode: :standard},
        authorize?: false
      )

      dispatch!("msg_el_batch_terminal")
      dispatch!("msg_el_batch_live")

      Repo.query!("UPDATE #{@deliveries} SET status = 'dead_letter' WHERE event_uuid = ?", [
        "msg_el_batch_terminal"
      ])

      Ash.create!(
        Subscription,
        %{endpoint_id: ep.id, event_types: ["order_paid"], signing_mode: :legacy},
        authorize?: false
      )

      ep = Ash.update!(ep, %{status: :disabled}, authorize?: false)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 2, errors: errors}} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_type: "order_paid",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert errors == [:endpoint_not_live]

      ep = Ash.update!(ep, %{status: :enabled}, authorize?: false)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [:conflicting_subscriptions]}} =
               replay(ep, event_uuid: "msg_el_batch_missing")

      rows = Ash.read!(Delivery, authorize?: false)
      assert length(rows) == 2
      assert Enum.find(rows, &(&1.event_uuid == "msg_el_batch_terminal")).status == :dead_letter
      assert Enum.find(rows, &(&1.event_uuid == "msg_el_batch_live")).status == :pending
    end

    test "replay's remaining arms: skips live rows, enqueue shapes, bounds, errors" do
      ep = endpoint!()

      # a live (pending) row is left to its schedule — skipped, not re-armed
      Ash.create!(Subscription, %{endpoint_id: ep.id, event_types: ["order_paid"]},
        authorize?: false
      )

      dispatch!("msg_el_live_row")

      assert {:ok, %{created: 0, re_sent: 0, skipped: 1, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_uuid: "msg_el_live_row",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      # the {m, f} enqueue seam and a failing row create are contained
      dispatch!("msg_el_enqueue")
      fresh = endpoint!()
      subscribe!(fresh)

      assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, fresh,
                 event_uuid: "msg_el_enqueue",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops",
                 enqueue: {__MODULE__, :replay_enqueue}
               )

      assert_received :replay_enqueued

      # a storage fault on the delivery read is an error, not a live skip
      Repo.query!("DROP TABLE #{@deliveries}")

      dispatch!("msg_el_fault")

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [read_error]}} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_uuid: "msg_el_fault",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert is_exception(read_error)
      recreate_deliveries!()

      Repo.query!("""
      CREATE TRIGGER replay_create_abort
      BEFORE INSERT ON #{@deliveries}
      BEGIN
        SELECT RAISE(ABORT, 'forced replay insert rejection');
      END
      """)

      try do
        assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [create_error]}} =
                 AshHooks.OutboundEvent.replay(EventLog, ep,
                   event_uuid: "msg_el_fault",
                   deliveries: Delivery,
                   declaration: {Emitter, :order_paid},
                   endpoints: Endpoint,
                   requested_by: "ops"
                 )

        assert is_exception(create_error)
      after
        Repo.query!("DROP TRIGGER replay_create_abort")
      end

      # a fn enqueue seam applies
      dispatch!("msg_el_fn_enqueue")
      fn_endpoint = endpoint!()
      subscribe!(fn_endpoint)

      assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, fn_endpoint,
                 event_uuid: "msg_el_fn_enqueue",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops",
                 enqueue: fn _logged, _event -> :ok end
               )

      # a failed terminal re-arm is reported apart from live skips
      terminal_ep = endpoint!()

      Ash.create!(Subscription, %{endpoint_id: terminal_ep.id, event_types: ["order_paid"]},
        authorize?: false
      )

      dispatch!("msg_el_rearm_fail")

      Repo.query!("UPDATE #{@deliveries} SET status = 'dead_letter' WHERE endpoint_id = ?", [
        terminal_ep.id
      ])

      Repo.query!("""
      CREATE TRIGGER replay_rearm_abort
      BEFORE UPDATE ON #{@deliveries}
      WHEN NEW.status = 'pending' AND OLD.status = 'dead_letter'
      BEGIN
        SELECT RAISE(ABORT, 'forced replay re-arm rejection');
      END
      """)

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [resend_error]}} =
               AshHooks.OutboundEvent.replay(EventLog, terminal_ep,
                 event_uuid: "msg_el_rearm_fail",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert is_exception(resend_error)
      Repo.query!("DROP TRIGGER IF EXISTS replay_rearm_abort")

      # a single-uuid read failure surfaces
      Repo.query!("DROP TABLE #{@events}")

      assert {:error, %Ash.Error.Unknown{}} =
               AshHooks.OutboundEvent.replay(EventLog, terminal_ep,
                 event_uuid: "msg_el_read_fail",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      recreate_events!()

      # filter arms: to-bound alone, both bounds, and the named errors
      dispatch!("msg_el_bounds")
      bounded_endpoint = endpoint!()
      subscribe!(bounded_endpoint)

      assert {:ok, %{created: created, re_sent: 0, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, bounded_endpoint,
                 event_type: "order_paid",
                 from: DateTime.add(DateTime.utc_now(), -60, :second),
                 to: DateTime.add(DateTime.utc_now(), 60, :second),
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert created >= 1

      assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: []}} =
               AshHooks.OutboundEvent.replay(EventLog, endpoint!(),
                 event_type: "no.events.of.this.type",
                 limit: 1,
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert {:error, :event_filter_required} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert {:error, :invalid_limit} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_type: "order_paid",
                 limit: 5_000,
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )

      assert {:error, %AshHooks.Errors.Unknown.UnknownError{}} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_type: "order_paid",
                 requested_by: "ops"
               )
    end

    test "prune's remaining arms: exhaustion, batch cap, and the read error" do
      endpoint!()

      for i <- 1..3, do: dispatch!("msg_el_prune#{i}")

      Repo.query!("UPDATE #{@events} SET inserted_at = '2020-01-01T00:00:00Z'")

      # batching walks to exhaustion
      assert {:ok, 3} =
               AshHooks.OutboundEvent.prune(EventLog,
                 older_than: DateTime.utc_now(),
                 batch_size: 2
               )

      assert {:error, :invalid_batch_size} =
               AshHooks.OutboundEvent.prune(EventLog,
                 older_than: DateTime.utc_now(),
                 batch_size: 0
               )

      Repo.query!("DROP TABLE #{@events}")

      assert {:error, %Ash.Error.Unknown{}} =
               AshHooks.OutboundEvent.prune(EventLog, older_than: DateTime.utc_now())

      assert {:error, %Ash.Error.Unknown{}} = AshHooks.OutboundEvent.list(EventLog)
      recreate_events!()
    end

    def replay_enqueue(_logged, _event) do
      send(self(), :replay_enqueued)
      :ok
    end

    test "replay requires requested_by and names missing events" do
      ep = endpoint!()

      assert {:error, :requested_by_required} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_uuid: "x",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint
               )

      assert {:error, :event_not_found} =
               AshHooks.OutboundEvent.replay(EventLog, ep,
                 event_uuid: "msg_el_absent",
                 deliveries: Delivery,
                 declaration: {Emitter, :order_paid},
                 endpoints: Endpoint,
                 requested_by: "ops"
               )
    end
  end

  defp recreate_deliveries! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@deliveries} (
      id TEXT PRIMARY KEY, event_uuid TEXT NOT NULL,
      fact_id TEXT, payload_version INTEGER, event_type TEXT NOT NULL,
      payload BLOB NOT NULL, endpoint_id TEXT NOT NULL, subscription_id TEXT,
      signing_mode TEXT, status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0, response_status INTEGER,
      response_snippet TEXT, last_error TEXT, next_attempt_at TEXT,
      dispatch_source TEXT NOT NULL DEFAULT 'v1:direct:unbound',
      dispatch_route TEXT NOT NULL DEFAULT 'v1:route:unbound',
      attempt_token TEXT, send_lease_expires_at TEXT,
      enqueue_token TEXT, enqueue_lease_expires_at TEXT,
      endpoint_snapshot TEXT,
      resend_baseline INTEGER NOT NULL DEFAULT 0,
      resend_count INTEGER NOT NULL DEFAULT 0,
      last_resend_by TEXT, last_resend_at TEXT,
      inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@deliveries}_unique_delivery_index ON #{@deliveries} (endpoint_id, event_uuid)"
    )
  end

  defp recreate_events! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@events} (
      id TEXT PRIMARY KEY, event_uuid TEXT NOT NULL, event_type TEXT NOT NULL,
      fact_id TEXT, dispatch_source TEXT NOT NULL,
      version INTEGER, payload BLOB NOT NULL, replay_context TEXT,
      inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@events}_unique_event_index ON #{@events} (event_uuid)"
    )
  end

  @tag release_fix: 2
  test "release missing-row replay binds its declaration and stores its requester" do
    endpoint = endpoint!()
    {:ok, []} = dispatch!("release-missing-replay")
    subscribe!(endpoint)

    assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
             AshHooks.OutboundEvent.replay(EventLog, endpoint,
               event_uuid: "release-missing-replay",
               deliveries: Delivery,
               endpoints: Endpoint,
               declaration: {Emitter, :order_paid},
               requested_by: "operator",
               enqueue: {__MODULE__, :capture_replay}
             )

    assert_receive {:release_replay, %Delivery{} = row, %AshHooks.Outbound.Message{} = event}
    assert row.dispatch_source == AshHooks.OutboundBinding.source(Emitter, :order_paid, Endpoint)
    assert row.dispatch_route == AshHooks.OutboundBinding.named_route(__MODULE__, :capture_replay)
    assert row.last_resend_by == "operator"
    assert row.last_resend_at != nil
    assert {event.id, event.type, event.payload} == {row.event_uuid, row.event_type, row.payload}
  end

  def capture_replay(row, event) do
    send(self(), {:release_replay, row, event})
    :ok
  end

  defmodule TenantLog do
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundEvent]

    sqlite do
      table "event_log_tenant_events"
      repo(AshHooks.Test.Repo)
    end

    attributes do
      attribute :org_id, :string, allow_nil?: false
      timestamps()
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    actions do
      defaults [:read]
    end
  end

  defmodule MismatchedEmitter do
    use Ash.Resource, domain: AshHooks.EventLogTest.Domain, extensions: [AshHooks]

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.EventLogTest.Subscription)
        deliveries(AshHooks.EventLogTest.Delivery)
        events(AshHooks.EventLogTest.TenantLog)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  @tag release_fix: 9
  test "release dispatch validates the optional event log before reads or writes" do
    {:ok, event} = AshHooks.TestPayload.event(type: :order_paid, body: @payload)
    assert {:error, :tenancy_mismatch} = AshHooks.dispatch(MismatchedEmitter, :order_paid, event)
  end

  @tag release_fix: 9
  test "release delivery execution validates optional history" do
    config = [
      deliveries: Delivery,
      endpoints: Endpoint,
      attempts: TenantLog,
      secret_resolver: fn _ -> {:error, :missing} end
    ]

    assert {:error, :tenancy_mismatch} =
             AshHooks.Delivery.run(
               %{"endpoint_id" => Ash.UUID.generate(), "event_uuid" => "missing"},
               config
             )
  end

  @tag release_fix: 9
  test "release pruning validates optional history" do
    assert {:error, :tenancy_mismatch} =
             AshHooks.Delivery.prune(Delivery,
               attempts: TenantLog,
               older_than: DateTime.utc_now()
             )
  end

  @tag release_fix: 9
  test "release test sends validate optional history before creating a delivery" do
    endpoint = endpoint!()

    assert {:error, :tenancy_mismatch} =
             AshHooks.Delivery.test_send(endpoint,
               declaration:
                 AshHooks.TestPayload.probe(
                   endpoint,
                   Delivery,
                   :order_paid
                 ),
               occurred_at: AshHooks.TestPayload.occurred_at(),
               attempts: TenantLog,
               secret_resolver: fn _ -> {:error, :missing} end
             )

    assert Ash.read!(Delivery, authorize?: false) == []
  end

  @tag release_fix: 9
  test "release replay validates its configured delivery and endpoint resources" do
    endpoint = endpoint!()
    {:ok, []} = dispatch!("release-replay-tenancy-set")

    assert {:error, :tenancy_mismatch} =
             AshHooks.OutboundEvent.replay(EventLog, endpoint,
               deliveries: TenantLog,
               endpoints: Endpoint,
               event_uuid: "release-replay-tenancy-set",
               requested_by: "operator"
             )
  end

  @tag release_fix: 13
  test "release event-log dry run counts its batch without creating deliveries" do
    endpoint = endpoint!()
    for id <- ["dry-run-one", "dry-run-two"], do: dispatch!(id)
    subscribe!(endpoint)

    assert {:ok, %{count: 1}} =
             AshHooks.OutboundEvent.replay(EventLog, endpoint,
               event_type: "order_paid",
               deliveries: Delivery,
               endpoints: Endpoint,
               declaration: {Emitter, :order_paid},
               requested_by: "operator",
               dry_run: true,
               limit: 1
             )

    assert Ash.read!(Delivery, authorize?: false) == []
  end

  defp replay_queries(handler, queries) do
    receive do
      {^handler, query} -> replay_queries(handler, [query | queries])
    after
      0 -> queries
    end
  end

  @tag release_fix: 14
  test "release event-log replay spaces its configured batches by a second" do
    endpoint = endpoint!()
    for id <- ["rate-one", "rate-two"], do: dispatch!(id)
    subscribe!(endpoint)

    callback = fn _, _ ->
      send(self(), {:replay_tick, System.monotonic_time(:millisecond)})
      :ok
    end

    assert {:ok, %{created: 2, re_sent: 0, skipped: 0, errors: []}} =
             AshHooks.OutboundEvent.replay(EventLog, endpoint,
               event_type: "order_paid",
               deliveries: Delivery,
               endpoints: Endpoint,
               declaration: {Emitter, :order_paid},
               requested_by: "operator",
               per_second: 1,
               enqueue: callback
             )

    assert_received {:replay_tick, first}
    assert_received {:replay_tick, second}
    assert second - first >= 1_000
  end

  # a delivery ledger without resend_tracking, bound by its own declaration
  # over the same event log
  defmodule PlainDelivery do
    use Ash.Resource,
      domain: AshHooks.EventLogTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table "event_log_plain_deliveries"
      repo(AshHooks.Test.Repo)
    end

    attributes do
      timestamps()
    end

    actions do
      defaults [:read]
    end
  end

  defmodule PlainEmitter do
    use Ash.Resource, domain: AshHooks.EventLogTest.Domain, extensions: [AshHooks]

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.EventLogTest.Subscription)
        deliveries(AshHooks.EventLogTest.PlainDelivery)
        events(AshHooks.EventLogTest.EventLog)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  @tag release_fix: 2
  test "release replay into a ledger without resend tracking creates the bound row" do
    endpoint = endpoint!()

    {:ok, event} =
      AshHooks.TestPayload.event(id: "release-plain-replay", type: :order_paid, body: @payload)

    assert {:ok, []} = AshHooks.dispatch(PlainEmitter, :order_paid, event)
    subscribe!(endpoint)

    assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
             AshHooks.OutboundEvent.replay(EventLog, endpoint,
               event_uuid: "release-plain-replay",
               deliveries: PlainDelivery,
               endpoints: Endpoint,
               declaration: {PlainEmitter, :order_paid},
               requested_by: "operator"
             )

    assert [row] = Ash.read!(PlainDelivery, authorize?: false)
    assert row.event_uuid == "release-plain-replay"

    assert row.dispatch_source ==
             AshHooks.OutboundBinding.source(PlainEmitter, :order_paid, Endpoint)

    refute Map.has_key?(row, :last_resend_by)
  end

  @tag release_fix: 2
  test "release replay requires its declaration before any write" do
    endpoint = endpoint!()
    {:ok, []} = dispatch!("release-replay-no-declaration")

    assert {:error, :declaration_required} =
             AshHooks.OutboundEvent.replay(EventLog, endpoint,
               event_uuid: "release-replay-no-declaration",
               deliveries: Delivery,
               endpoints: Endpoint,
               requested_by: "operator"
             )

    assert Ash.read!(Delivery, authorize?: false) == []
  end

  @tag release_fix: 14
  test "release replay rejects a rate that is not a positive integer" do
    endpoint = endpoint!()
    {:ok, []} = dispatch!("release-replay-bad-rate")

    for rate <- [0, -1, 1.5, "50"] do
      assert {:error, %Spark.Options.ValidationError{key: :per_second}} =
               AshHooks.OutboundEvent.replay(EventLog, endpoint,
                 event_uuid: "release-replay-bad-rate",
                 deliveries: Delivery,
                 endpoints: Endpoint,
                 declaration: {Emitter, :order_paid},
                 requested_by: "operator",
                 per_second: rate
               )
    end

    assert Ash.read!(Delivery, authorize?: false) == []
  end
end
