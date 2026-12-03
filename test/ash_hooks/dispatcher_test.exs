# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.DispatcherTest do
  @moduledoc """
  The outbound fanout dispatcher over REAL sqlite tables: the durable
  per-endpoint delivery rows (unique on endpoint+event — the SAME pair as
  the Oban job uniqueness keys), per-endpoint enqueue isolation (the
  ACCEPT), the claim-then-enqueue repair CAS, conflict validation before
  any write, and the deferred default.

  The enqueue seam is an injected test double throughout — this suite is
  Oban-free by construction and runs identically on the NO_OPTIONAL leg.
  """

  defmodule Endpoint do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("dispatcher_test_endpoints")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end
  end

  defmodule Subscription do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Subscription]

    sqlite do
      table("dispatcher_test_subscriptions")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    subscription do
      endpoint_resource(AshHooks.DispatcherTest.Endpoint)
    end
  end

  defmodule PausableSubscription do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Subscription]

    sqlite do
      table("dispatcher_test_subscriptions")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end

    subscription do
      endpoint_resource(AshHooks.DispatcherTest.Endpoint)
      pausable(:on)
    end
  end

  defmodule Delivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("dispatcher_test_deliveries")
      repo(AshHooks.Test.Repo)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule Emitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.DispatcherTest.Subscription)
        deliveries(AshHooks.DispatcherTest.Delivery)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule SharedLedgerEmitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.DispatcherTest.Subscription)
        deliveries(AshHooks.DispatcherTest.Delivery)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule PagedSubscription do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Subscription]

    sqlite do
      table("dispatcher_test_subscriptions")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      attribute(:paused, :boolean, public?: true, allow_nil?: false, default: true)
    end

    actions do
      defaults([:create])
      default_accept(:*)

      read :read do
        primary?(true)

        pagination do
          required?(true)
          offset?(true)
          default_limit(200)
        end

        prepare fn query, _context ->
          if Process.get(:small_subscription_pages) do
            Ash.Query.page(query, limit: 2)
          else
            query
          end
        end
      end
    end

    subscription do
      endpoint_resource(AshHooks.DispatcherTest.Endpoint)
      pausable(:off)
    end
  end

  defmodule PagedEmitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.DispatcherTest.PagedSubscription)
        deliveries(AshHooks.DispatcherTest.Delivery)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule PausableEmitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.DispatcherTest.PausableSubscription)
        deliveries(AshHooks.DispatcherTest.Delivery)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

    resources do
      resource(AshHooks.DispatcherTest.Endpoint)
      resource(AshHooks.DispatcherTest.Subscription)
      resource(AshHooks.DispatcherTest.PausableSubscription)
      resource(AshHooks.DispatcherTest.PausableEmitter)
      resource(AshHooks.DispatcherTest.Delivery)
      resource(AshHooks.DispatcherTest.Emitter)
      resource(AshHooks.DispatcherTest.SharedLedgerEmitter)
      resource(AshHooks.DispatcherTest.PagedSubscription)
      resource(AshHooks.DispatcherTest.PagedEmitter)
      resource(AshHooks.DispatcherTest.BareEmitter)
      resource(AshHooks.DispatcherTest.NonResourceDeliveriesEmitter)
      resource(AshHooks.DispatcherTest.ThrowingDeliveryEmitter)
      resource(AshHooks.DispatcherTest.ThrowingDelivery)
    end
  end

  use ExUnit.Case, async: false

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshHooks.Dispatcher
  alias AshHooks.Test.RealReceiver
  alias AshHooks.Test.Repo

  @endpoints "dispatcher_test_endpoints"
  @subscriptions "dispatcher_test_subscriptions"
  @deliveries "dispatcher_test_deliveries"
  @payload Jason.encode!(%{"order" => 1, "total" => 42})
  @wire AshHooks.TestPayload.wire(:order_paid, @payload)

  setup_all do
    create_tables!()

    on_exit(fn ->
      Repo.query!("DROP TABLE IF EXISTS #{@deliveries}")
      Repo.query!("DROP TABLE IF EXISTS #{@subscriptions}")
      Repo.query!("DROP TABLE IF EXISTS #{@endpoints}")
    end)

    :ok
  end

  # the drop-injection tests restore the schema before the next test's sweep
  defp create_tables! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@endpoints} (
      id TEXT PRIMARY KEY,
      url TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL,
      previous_secret_ref TEXT,
      legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@subscriptions} (
      id TEXT PRIMARY KEY,
      event_types TEXT NOT NULL,
      endpoint_id TEXT NOT NULL,
      signing_mode TEXT,
      paused BOOLEAN NOT NULL DEFAULT FALSE
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@deliveries} (
      id TEXT PRIMARY KEY,
      event_uuid TEXT NOT NULL, fact_id TEXT, payload_version INTEGER,
      event_type TEXT NOT NULL,
      payload BLOB NOT NULL,
      endpoint_id TEXT NOT NULL,
      subscription_id TEXT,
      signing_mode TEXT,
      status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0,
      response_status INTEGER,
      response_snippet TEXT,
      last_error TEXT,
      next_attempt_at TEXT,
      dispatch_source TEXT NOT NULL DEFAULT 'v1:direct:unbound',
      dispatch_route TEXT NOT NULL DEFAULT 'v1:route:unbound',
      attempt_token TEXT, send_lease_expires_at TEXT,
      enqueue_token TEXT, enqueue_lease_expires_at TEXT,
      endpoint_snapshot TEXT
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@deliveries}_unique_delivery_index ON #{@deliveries} (endpoint_id, event_uuid)"
    )
  end

  setup do
    Repo.query!("DELETE FROM #{@deliveries}")
    Repo.query!("DELETE FROM #{@subscriptions}")
    Repo.query!("DELETE FROM #{@endpoints}")
    :ok
  end

  defp endpoint!(url \\ "https://example.test/hook") do
    Ash.create!(Endpoint, %{url: url, secret_ref: "ref-1"}, authorize?: false)
  end

  defp subscription!(endpoint_id, opts \\ []) do
    Ash.create!(Subscription, Keyword.put(opts, :endpoint_id, endpoint_id), authorize?: false)
  end

  defp event!(id \\ nil) do
    attrs = [type: :order_paid, body: @payload]
    attrs = if id, do: Keyword.put(attrs, :id, id), else: attrs
    AshHooks.TestPayload.event(attrs) |> elem(1)
  end

  defp delivery_rows do
    Ash.read!(Delivery, authorize?: false)
  end

  defp enqueue_ok(_delivery, _event), do: :ok

  defp enqueue_error(_delivery, _event), do: {:error, :queue_down}

  defp enqueue_raises(_delivery, _event), do: raise("boom")

  describe "subscription pause" do
    test "pausable injects a nonnullable boolean defaulting to false" do
      attribute = ResourceInfo.attribute(PausableSubscription, :paused)
      assert attribute.type == Ash.Type.Boolean
      assert attribute.allow_nil? == false
      assert attribute.default == false
      assert attribute.public?
      assert attribute.writable?

      subscription =
        Ash.create!(
          PausableSubscription,
          %{endpoint_id: endpoint!().id, event_types: ["order_paid"]},
          authorize?: false
        )

      assert subscription.paused == false
      assert {:error, _} = Ash.update(subscription, %{paused: nil}, authorize?: false)

      assert MapSet.new(ResourceInfo.actions(PausableSubscription), & &1.name) ==
               MapSet.put(MapSet.new(ResourceInfo.actions(Subscription), & &1.name), :update)
    end

    test "a paused subscription creates no delivery and the same event delivers after resuming" do
      subscription =
        Ash.create!(
          PausableSubscription,
          %{endpoint_id: endpoint!().id, event_types: ["order_paid"], paused: true},
          authorize?: false
        )

      event = event!()
      assert {:ok, []} = Dispatcher.dispatch(PausableEmitter, :order_paid, event)
      assert Ash.read!(Delivery, authorize?: false) == []

      Ash.update!(subscription, %{paused: false}, authorize?: false)

      assert {:ok, [%{status: :deferred}]} =
               Dispatcher.dispatch(PausableEmitter, :order_paid, event)

      assert [%{event_uuid: id, subscription_id: subscription_id}] =
               Ash.read!(Delivery, authorize?: false)

      assert id == event.id
      assert subscription_id == subscription.id
    end

    test "default-off subscriptions have no paused attribute and dispatch normally" do
      refute ResourceInfo.attribute(Subscription, :paused)
      endpoint = endpoint!()

      subscription =
        Ash.create!(
          Subscription,
          %{endpoint_id: endpoint.id, event_types: ["order_paid"]},
          authorize?: false
        )

      assert {:ok, [%{status: :deferred}]} = Dispatcher.dispatch(Emitter, :order_paid, event!())
      assert [%{subscription_id: id}] = Ash.read!(Delivery, authorize?: false)
      assert id == subscription.id
    end

    test "an explicit off leaves a host-owned paused field inert" do
      subscription =
        Ash.create!(PagedSubscription, %{endpoint_id: endpoint!().id}, authorize?: false)

      assert subscription.paused

      assert {:ok, [%{status: :deferred}]} =
               Dispatcher.dispatch(PagedEmitter, :order_paid, event!())

      assert [%{subscription_id: id}] = delivery_rows()
      assert id == subscription.id
    end

    @tag :real_receiver
    test "a delivery created before pausing still reaches the real receiver" do
      session = RealReceiver.open!()
      on_exit(fn -> RealReceiver.close!(session) end)

      endpoint =
        Ash.create!(Endpoint, %{url: RealReceiver.url(session), secret_ref: "pause-test-key"},
          authorize?: false
        )

      subscription =
        Ash.create!(
          PausableSubscription,
          %{endpoint_id: endpoint.id, event_types: ["order_paid"]},
          authorize?: false
        )

      event = event!()

      assert {:ok, [%{status: :deferred}]} =
               Dispatcher.dispatch(PausableEmitter, :order_paid, event)

      [row] = Ash.read!(Delivery, authorize?: false)

      Ash.update!(subscription, %{paused: true}, authorize?: false)
      assert {:ok, []} = Dispatcher.dispatch(PausableEmitter, :order_paid, event)
      assert [%{id: id, status: :pending, attempts: 0}] = Ash.read!(Delivery, authorize?: false)
      assert id == row.id

      secret = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

      assert :ok =
               AshHooks.Delivery.run(
                 %{"endpoint_id" => row.endpoint_id, "event_uuid" => row.event_uuid},
                 deliveries: Delivery,
                 endpoints: Endpoint,
                 secret_resolver: fn "pause-test-key" -> {:ok, secret} end,
                 destination_policy: fn _url, _context -> :allow end,
                 http_opts: [validate_destination: false]
               )

      assert %{status: :succeeded, attempts: 1} = Ash.get!(Delivery, row.id, authorize?: false)
      assert Ash.get!(PausableSubscription, subscription.id, authorize?: false).paused
      [request] = RealReceiver.requests!(session)
      headers = Map.new(request["headers"], &{String.downcase(&1["name"]), &1["value"]})
      assert headers["webhook-id"] == event.id

      assert {:ok, _} =
               AshHooks.Signing.verify(
                 AshHooks.TestPayload.wire(event.type, event.data.body),
                 headers,
                 secret
               )
    end
  end

  describe "fanout (the ACCEPT): per-endpoint enqueue isolation" do
    test "one endpoint's enqueue FAILURE does not stop the others" do
      good = endpoint!("https://good.test/hook")
      bad = endpoint!("https://bad.test/hook")
      subscription!(good.id, event_types: ["order_paid"])
      subscription!(bad.id, event_types: ["order_paid"])

      {:ok, results} =
        Dispatcher.dispatch(
          Emitter,
          :order_paid,
          event!(),
          enqueue: fn delivery, event ->
            if delivery.endpoint_id == bad.id, do: enqueue_error(delivery, event), else: :ok
          end
        )

      by_endpoint = Map.new(results, &{&1.endpoint_id, &1})

      assert by_endpoint[good.id].status == :created
      assert by_endpoint[bad.id].status == :enqueue_failed

      rows = delivery_rows()
      assert length(rows) == 2

      good_row = Enum.find(rows, &(&1.endpoint_id == good.id))
      bad_row = Enum.find(rows, &(&1.endpoint_id == bad.id))

      assert good_row.status == :pending
      assert bad_row.status == :enqueue_failed
      assert bad_row.last_error == "unclassified"
    end

    test "one endpoint's enqueue RAISE does not stop the others" do
      good = endpoint!("https://good.test/hook")
      bad = endpoint!("https://bad.test/hook")
      subscription!(good.id)
      subscription!(bad.id)

      assert {:ok, results} =
               Dispatcher.dispatch(
                 Emitter,
                 :order_paid,
                 event!(),
                 enqueue: fn delivery, event ->
                   if delivery.endpoint_id == bad.id,
                     do: enqueue_raises(delivery, event),
                     else: :ok
                 end
               )

      by_endpoint = Map.new(results, &{&1.endpoint_id, &1})
      assert by_endpoint[good.id].status == :created
      assert by_endpoint[bad.id].status == :enqueue_failed
      assert Enum.find(delivery_rows(), &(&1.endpoint_id == bad.id)).last_error == "unclassified"
    end

    # Delta-review regression: classify_token can return a full 255-char
    # token, and "throw: " <> 255 = 262 bytes violated last_error's
    # max_length: 255 in EVERY counting mode — the enqueue-failure ledger
    # write itself failed and the row reported :mark_failed.
    test "a thrown 255-char token still records :enqueue_failed (prefix overflow)" do
      ep = endpoint!()
      subscription!(ep.id)

      assert {:ok, results} =
               Dispatcher.dispatch(
                 Emitter,
                 :order_paid,
                 event!(),
                 enqueue: fn _delivery, _event -> throw(String.duplicate("a", 255)) end
               )

      assert [%{status: :enqueue_failed}] = results
      row = Enum.find(delivery_rows(), &(&1.endpoint_id == ep.id))
      assert row.status == :enqueue_failed
      assert byte_size(row.last_error) <= 255
      assert row.last_error =~ "throw: "
    end
  end

  describe "durable rows" do
    test "persists the exact payload bytes, type, and both identity keys" do
      ep = endpoint!()
      subscription!(ep.id)

      {:ok, _} = Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      [row] = delivery_rows()
      assert row.payload == @wire
      assert row.event_type == "order_paid"
      assert row.endpoint_id == ep.id
      assert String.starts_with?(row.event_uuid, "msg_")
      assert row.status == :pending
      assert row.attempts == 0
    end

    test "double-dispatch of one event → ONE row, :duplicate (append-only count)" do
      ep = endpoint!()
      subscription!(ep.id)
      event = event!()

      {:ok, first} = Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_ok/2)
      {:ok, second} = Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_ok/2)

      assert hd(first).status == :created
      assert hd(second).status == :duplicate
      assert length(delivery_rows()) == 1
    end

    test "a shared ledger row cannot be adopted by another outbound declaration" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])
      event = event!()

      assert {:ok, [%{status: :deferred}]} =
               Dispatcher.dispatch(Emitter, :order_paid, event)

      assert {:ok, [%{status: :endpoint_error, error: :dispatch_source_conflict}]} =
               Dispatcher.dispatch(SharedLedgerEmitter, :order_paid, event)

      assert length(delivery_rows()) == 1
    end

    test "a duplicate row cannot be repaired through a different named route" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])
      event = event!()

      assert {:ok, [%{status: :created}]} =
               Dispatcher.dispatch(Emitter, :order_paid, event,
                 enqueue: {AshHooks.DispatcherTest.Enqueuer, :ok}
               )

      assert {:ok, [%{status: :endpoint_error, error: :dispatch_route_conflict}]} =
               Dispatcher.dispatch(Emitter, :order_paid, event,
                 enqueue: {AshHooks.DispatcherTest.Enqueuer, :other}
               )

      assert length(delivery_rows()) == 1
    end

    test "distinct events to one endpoint → distinct rows" do
      ep = endpoint!()
      subscription!(ep.id)

      {:ok, _} = Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)
      {:ok, _} = Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert length(delivery_rows()) == 2
    end
  end

  describe "subscription matching" do
    test "required pagination visits every subscription page" do
      Process.put(:small_subscription_pages, true)

      for _ <- 1..5 do
        endpoint = endpoint!()
        subscription!(endpoint.id)
      end

      event = event!()
      assert {:ok, results} = Dispatcher.dispatch(PagedEmitter, :order_paid, event)
      assert length(results) == 5
      assert Enum.all?(results, &(&1.status == :deferred))
      assert length(delivery_rows()) == 5
    end

    test "fanout resolves each endpoint once and keeps the winner across subscription pages" do
      Process.put(:small_subscription_pages, true)
      endpoint = endpoint!()
      other = endpoint!()

      subscriptions = for _ <- 1..3, do: subscription!(endpoint.id)
      subscription!(other.id)

      winner = Enum.min_by(subscriptions, & &1.id)
      endpoint_id = endpoint.id
      winner_id = winner.id
      unpaged = event!()
      paged = event!()

      assert {:ok, original} = Dispatcher.dispatch(Emitter, :order_paid, unpaged)

      assert %{subscription_id: ^winner_id} =
               Enum.find(original, &(&1.endpoint_id == endpoint_id))

      handler = make_ref()
      owner = self()
      prefix = Repo.config()[:telemetry_prefix] || [:ash_hooks, :test, :repo]

      :ok =
        :telemetry.attach(
          handler,
          prefix ++ [:query],
          fn _, _, %{query: sql}, _ ->
            if self() == owner and String.contains?(sql, ~s(FROM "#{@endpoints}")) do
              send(owner, handler)
            end
          end,
          nil
        )

      try do
        assert {:ok, results} = Dispatcher.dispatch(PagedEmitter, :order_paid, paged)
        assert length(results) == 2

        assert %{subscription_id: ^winner_id} =
                 Enum.find(results, &(&1.endpoint_id == endpoint_id))

        assert_received ^handler
        assert_received ^handler
        refute_received ^handler
      after
        :telemetry.detach(handler)
      end
    end

    test "fanout visits all subscriptions when the host default exceeds the scan page size" do
      endpoint_ids =
        for _ <- 1..120 do
          endpoint = endpoint!()
          subscription!(endpoint.id)
          endpoint.id
        end

      assert {:ok, results} = Dispatcher.dispatch(PagedEmitter, :order_paid, event!())
      assert Enum.sort(Enum.map(results, & &1.endpoint_id)) == Enum.sort(endpoint_ids)
      assert length(delivery_rows()) == length(endpoint_ids)
    end

    test "\"*\" default receives every event type" do
      ep = endpoint!()
      subscription!(ep.id)
      ep_id = ep.id

      assert {:ok, [%{status: :created, endpoint_id: ^ep_id}]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)
    end

    test "a non-matching filter receives nothing (no row, no enqueue)" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["other_type"])

      assert {:ok, []} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert delivery_rows() == []
    end

    test "a DISABLED endpoint is skipped entirely — no row, siblings proceed" do
      off = endpoint!()
      on = endpoint!()
      Ash.update!(off, %{status: :disabled}, authorize?: false)
      subscription!(off.id)
      subscription!(on.id)

      assert {:ok, results} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert length(results) == 1
      assert delivery_rows() |> length() == 1
      assert hd(delivery_rows()).endpoint_id == on.id
    end

    test "a subscription whose endpoint row is GONE is isolated, not fatal" do
      ghost = endpoint!()
      live = endpoint!()
      subscription!(ghost.id)
      subscription!(live.id)
      Repo.query!("DELETE FROM #{@endpoints} WHERE id = ?", [ghost.id])

      assert {:ok, results} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert length(results) == 1
      assert hd(results).endpoint_id == live.id
      assert length(delivery_rows()) == 1
    end
  end

  describe "deferred default (no enqueuer configured)" do
    test "rows persist :pending with :deferred results" do
      ep = endpoint!()
      subscription!(ep.id)
      ep_id = ep.id

      assert {:ok, [%{status: :deferred, endpoint_id: ^ep_id}]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!())

      [row] = delivery_rows()
      assert row.status == :pending
    end
  end

  describe "enqueue-failed repair (claim-then-enqueue CAS)" do
    test "re-dispatch after :enqueue_failed retries the enqueue" do
      ep = endpoint!()
      subscription!(ep.id)
      event = event!()

      {:ok, _} =
        Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_error/2)

      assert hd(delivery_rows()).status == :enqueue_failed

      {:ok, [result]} =
        Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_ok/2)

      assert result.status == :created
      row = hd(delivery_rows())
      assert row.status == :pending
      assert row.last_error == nil
    end

    @tag :concurrent_repair
    test "a true process race on the repair enqueues EXACTLY once (the CAS)" do
      ep = endpoint!()
      subscription!(ep.id)
      event = event!()

      {:ok, _} =
        Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_error/2)

      assert hd(delivery_rows()).status == :enqueue_failed

      parent = self()
      n = 4
      counter = :counters.new(1, [:write_concurrency])

      pids =
        for i <- 1..n do
          spawn(fn ->
            send(parent, {:ready, i})

            receive do
              :go -> :ok
            after
              10_000 -> exit(:no_go)
            end

            result =
              try do
                Dispatcher.dispatch(Emitter, :order_paid, event,
                  enqueue: fn _delivery, _event ->
                    :counters.add(counter, 1, 1)
                    :ok
                  end
                )
              rescue
                e -> {:crashed, Exception.format(:error, e)}
              end

            send(parent, {:result, result})
          end)
        end

      Enum.each(1..n, fn _ -> receive(do: ({:ready, _} -> :ok)) end)
      Enum.each(pids, &send(&1, :go))

      results =
        Enum.map(1..n, fn _ ->
          receive do
            {:result, result} -> result
          after
            15_000 -> {:timeout, :no_result}
          end
        end)

      # The effect-once invariant: the enqueuer ran exactly once regardless
      # of how many dispatchers raced the repair. (CAS losers — and any
      # transient sqlite busy-lock errors under write contention — surface
      # as :duplicate/:endpoint_error; the enqueue count is what must hold.)
      assert :counters.get(counter, 1) == 1

      assert Enum.all?(results, &match?({:ok, _}, &1))

      assert hd(delivery_rows()).status == :pending
    end

    test "a :pending row is NOT re-enqueued by re-dispatch (:duplicate)" do
      ep = endpoint!()
      subscription!(ep.id)
      event = event!()

      Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_ok/2)

      {:ok, [result]} =
        Dispatcher.dispatch(Emitter, :order_paid, event, enqueue: &enqueue_raises/2)

      assert result.status == :duplicate
      assert hd(delivery_rows()).status == :pending
    end
  end

  describe "conflict validation (before any row write)" do
    test "divergent signing modes refuse only the affected endpoint" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"], signing_mode: :standard)
      subscription!(ep.id, event_types: ["*"], signing_mode: :dual)

      other = endpoint!()
      subscription!(other.id)
      endpoint_id = ep.id
      other_id = other.id

      assert {:ok, results} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert %{status: :endpoint_error, error: :conflicting_subscriptions} =
               Enum.find(results, &(&1.endpoint_id == endpoint_id))

      assert [%{endpoint_id: ^other_id}] = delivery_rows()
    end

    test "two subscriptions agreeing on the mode are fine" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"], signing_mode: :dual)
      subscription!(ep.id, event_types: ["*"], signing_mode: :dual)

      assert {:ok, [_one]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert length(delivery_rows()) == 1
    end
  end

  describe "cross-vendor review regressions" do
    test "an enqueuer EXIT is an enqueue failure, isolated (siblings proceed)" do
      good = endpoint!("https://good.test/hook")
      bad = endpoint!("https://bad.test/hook")
      subscription!(good.id)
      subscription!(bad.id)

      {:ok, results} =
        Dispatcher.dispatch(
          Emitter,
          :order_paid,
          event!(),
          enqueue: fn delivery, _event ->
            if delivery.endpoint_id == bad.id, do: exit(:queue_timeout), else: :ok
          end
        )

      by_endpoint = Map.new(results, &{&1.endpoint_id, &1.status})
      assert by_endpoint[good.id] == :created
      assert by_endpoint[bad.id] == :enqueue_failed

      bad_row = Enum.find(delivery_rows(), &(&1.endpoint_id == bad.id))
      assert bad_row.status == :enqueue_failed
      assert bad_row.last_error == "exit: unclassified"

      # the enqueue_failed telemetry event fires with the classified,
      # contents-free reason (the #11 floor)
      parent = self()

      :telemetry.attach_many(
        "dispatcher-tel-#{System.unique_integer()}",
        [
          [:ash_hooks, :dispatch, :enqueue_failed]
        ],
        fn _event, _m, md, _ -> send(parent, {:enqueue_failed, md}) end,
        nil
      )

      second_event = event!()

      {:ok, _} =
        Dispatcher.dispatch(
          Emitter,
          :order_paid,
          second_event,
          enqueue: fn delivery, _event ->
            if delivery.endpoint_id == bad.id,
              # a RAISING message carrying secret-shaped material: the
              # classified-only floor must reduce it (cross-vendor fix)
              do: raise("queue client died, secret was whsec_LEAKYMATERIAL00"),
              else: :ok
          end
        )

      # the re-dispatch repairs the :enqueue_failed row (claim-then-
      # enqueue CAS) and the second failure fires the event
      assert_received {:enqueue_failed, md}
      assert md.endpoint_id == bad.id
      assert md.reason == "unclassified"
      refute md.reason =~ "LEAKY"
      assert md.event_uuid == second_event.id

      # match BOTH endpoint and event — one event fans out to a row per
      # endpoint and the good endpoint's :pending row shares the uuid
      leaky_row =
        Enum.find(
          delivery_rows(),
          &(&1.event_uuid == second_event.id and &1.endpoint_id == bad.id)
        )

      assert leaky_row.status == :enqueue_failed
      assert leaky_row.last_error == "unclassified"
      refute leaky_row.last_error =~ "LEAKY"
    end

    test "an enqueuer THROW is an enqueue failure, isolated" do
      good = endpoint!("https://good.test/hook")
      bad = endpoint!("https://bad.test/hook")
      subscription!(good.id)
      subscription!(bad.id)

      {:ok, results} =
        Dispatcher.dispatch(
          Emitter,
          :order_paid,
          event!(),
          enqueue: fn delivery, _event ->
            if delivery.endpoint_id == bad.id, do: throw(:oops), else: :ok
          end
        )

      by_endpoint = Map.new(results, &{&1.endpoint_id, &1.status})
      assert by_endpoint[good.id] == :created
      assert by_endpoint[bad.id] == :enqueue_failed
    end

    test "a forged %Event{} struct fails validation before any row" do
      ep = endpoint!()
      subscription!(ep.id)

      forged = %AshHooks.Event{
        id: "evil.id",
        type: "order_paid",
        data: %AshHooks.TestPayload{body: "{}"},
        occurred_at: AshHooks.TestPayload.occurred_at(),
        metadata: %{}
      }

      assert {:error, _} =
               Dispatcher.dispatch(Emitter, :order_paid, forged, enqueue: &enqueue_ok/2)

      assert delivery_rows() == []
    end

    test "a forged %Event{} rejects every header-unsafe id before any row" do
      ep = endpoint!()
      subscription!(ep.id)

      for id <- ["evil id", "evil\nid", <<"evil", 0xFF, "id">>] do
        forged = %AshHooks.Event{
          id: id,
          type: "order_paid",
          data: %AshHooks.TestPayload{body: "{}"},
          occurred_at: AshHooks.TestPayload.occurred_at(),
          metadata: %{}
        }

        assert {:error, _} =
                 Dispatcher.dispatch(Emitter, :order_paid, forged, enqueue: &enqueue_ok/2)

        assert delivery_rows() == []
      end
    end

    test "an event whose type diverges from the declaration errors before any row" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["*"])

      {:ok, other_event} = AshHooks.TestPayload.event(type: :something_else, body: "{}")

      assert {:error, _} =
               Dispatcher.dispatch(Emitter, :order_paid, other_event, enqueue: &enqueue_ok/2)

      assert delivery_rows() == []
    end

    test "an endpoint READ ERROR surfaces as :endpoint_error, not a silent skip" do
      live = endpoint!()
      subscription!(live.id)
      subscription!(endpoint!().id)

      # stage a non-NotFound read error: the endpoint table itself vanishes
      # (analogous to a pool timeout / transient storage error on any layer)
      Repo.query!("DROP TABLE #{@endpoints}")

      assert {:ok, results} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert length(results) == 2
      assert Enum.all?(results, &(&1.status == :endpoint_error))
      assert delivery_rows() == []

      Repo.query!("""
      CREATE TABLE #{@endpoints} (
        id TEXT PRIMARY KEY,
        url TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'enabled',
        secret_ref TEXT NOT NULL,
        previous_secret_ref TEXT,
        legacy_secret_ref TEXT,
        legacy_previous_secret_ref TEXT
      )
      """)
    end
  end

  describe "global fail-fast" do
    test "an unknown outbound name errors before anything runs" do
      ep = endpoint!()
      subscription!(ep.id)

      assert {:error, _reason} =
               Dispatcher.dispatch(Emitter, :nope, event!(), enqueue: &enqueue_ok/2)

      assert delivery_rows() == []
    end

    test "an invalid event errors before anything runs" do
      ep = endpoint!()
      subscription!(ep.id)

      assert {:error, _reason} =
               Dispatcher.dispatch(Emitter, :order_paid, :not_an_event, enqueue: &enqueue_ok/2)

      assert delivery_rows() == []
    end
  end

  # ────────────────── coverage: fault arms + enqueue seam shapes ──────────────────

  defmodule Enqueuer do
    @moduledoc false
    def ok(_delivery, _event), do: :ok
    def other(_delivery, _event), do: :ok
  end

  defmodule BareEmitter do
    @moduledoc false
    # outbound with NO resource modules — resolve_module must fail closed
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  describe "DSL module resolution fail-closed" do
    test "an outbound declaration without module opts errors before any write" do
      assert {:error, error} = Dispatcher.dispatch(BareEmitter, :order_paid, event!())
      assert Exception.message(error) =~ "missing its :subscriptions"
      assert delivery_rows() == []
    end
  end

  describe "storage fault arms" do
    test "a subscription-set read error is a global error before any row" do
      on_exit(fn -> create_tables!() end)
      Repo.query!("DROP TABLE #{@subscriptions}")

      assert {:error, _error} = Dispatcher.dispatch(Emitter, :order_paid, event!())
    end

    test "an upsert error is an isolated :endpoint_error" do
      on_exit(fn -> create_tables!() end)
      Repo.query!("DROP TABLE #{@deliveries}")

      good = endpoint!()
      subscription!(good.id, event_types: ["order_paid"])

      assert {:ok, [entry]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_ok/2)

      assert entry.status == :endpoint_error
      assert entry.endpoint_id == good.id
    end
  end

  describe "repair CAS fault arms" do
    test "a claim bulk error is :endpoint_error, never a mislabeled :duplicate" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])
      ev = event!()

      {:ok, _} = Dispatcher.dispatch(Emitter, :order_paid, ev, enqueue: &enqueue_error/2)

      assert [%{status: :enqueue_failed}] = delivery_rows()

      Repo.query!(
        "CREATE TRIGGER dispatch_abort_updates BEFORE UPDATE ON #{@deliveries} WHEN NEW.status != OLD.status BEGIN SELECT RAISE(ABORT, 'blocked'); END"
      )

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS dispatch_abort_updates") end)

      assert {:ok, [entry]} =
               Dispatcher.dispatch(Emitter, :order_paid, ev, enqueue: &enqueue_ok/2)

      assert entry.status == :endpoint_error
      assert entry.endpoint_id == ep.id
      assert [%{status: :enqueue_failed}] = delivery_rows()
    end

    test "a won claim whose row vanishes before reload is :endpoint_error" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])
      ev = event!()

      {:ok, _} = Dispatcher.dispatch(Emitter, :order_paid, ev, enqueue: &enqueue_error/2)

      # the requeue CAS commits (enqueue_failed -> pending) and the row is
      # deleted in the same statement's AFTER phase — reload finds nothing
      Repo.query!(
        "CREATE TRIGGER dispatch_del_after_requeue AFTER UPDATE ON #{@deliveries} WHEN NEW.status = 'pending' AND OLD.status = 'enqueue_failed' BEGIN DELETE FROM #{@deliveries} WHERE id = NEW.id; END"
      )

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS dispatch_del_after_requeue") end)

      assert {:ok, [entry]} =
               Dispatcher.dispatch(Emitter, :order_paid, ev, enqueue: &enqueue_ok/2)

      assert entry.status == :endpoint_error
      assert entry.endpoint_id == ep.id
      assert delivery_rows() == []
    end

    test "a claim lost to a dispatcher that flipped the row first is :duplicate, never enqueued" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])
      ev = event!()

      {:ok, _} = Dispatcher.dispatch(Emitter, :order_paid, ev, enqueue: &enqueue_error/2)

      assert [%{status: :enqueue_failed}] = delivery_rows()

      # After the existence read, emulate the rival's state change at the
      # CAS boundary. The inner update changes status without clearing the
      # diagnostic, so it does not match the trigger again. IGNORE preserves
      # that change and makes the outer claim return no row.
      Repo.query!("""
      CREATE TRIGGER dispatch_requeue_before_claim
      BEFORE UPDATE OF status ON #{@deliveries}
      WHEN OLD.status = 'enqueue_failed' AND NEW.status = 'pending'
        AND OLD.last_error IS NOT NULL AND NEW.last_error IS NULL
      BEGIN
        UPDATE #{@deliveries} SET status = 'pending' WHERE id = OLD.id;
        SELECT RAISE(IGNORE);
      END
      """)

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS dispatch_requeue_before_claim") end)

      parent = self()

      assert {:ok, [entry]} =
               Dispatcher.dispatch(Emitter, :order_paid, ev,
                 enqueue: fn delivery, _event ->
                   send(parent, {:enqueued, delivery.id})
                   :ok
                 end
               )

      assert entry.status == :duplicate
      assert entry.endpoint_id == ep.id
      assert entry.error == nil
      refute_received {:enqueued, _}
      assert [%{status: :pending}] = delivery_rows()
    end
  end

  describe "mark + enqueue failure composition" do
    test "an enqueue failure whose mark ALSO fails records :mark_failed" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      # status-CHANGE discrimination: the no-touch upsert's ON CONFLICT DO
      # UPDATE (status unchanged) passes; the mark's status flip aborts
      Repo.query!(
        "CREATE TRIGGER dispatch_abort_marks BEFORE UPDATE ON #{@deliveries} WHEN NEW.status != OLD.status BEGIN SELECT RAISE(ABORT, 'blocked'); END"
      )

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS dispatch_abort_marks") end)

      assert {:ok, [entry]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: &enqueue_error/2)

      assert entry.status == :mark_failed
      assert elem(entry.error, 0) == :enqueue
      # the row keeps its pre-mark state (the trigger blocked the write)
      assert [%{status: :pending}] = delivery_rows()
    end

    test "a row flipped off :pending mid-enqueue marks :stale_row (:mark_failed)" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:ok, [entry]} =
               Dispatcher.dispatch(
                 Emitter,
                 :order_paid,
                 event!(),
                 enqueue: fn delivery, _event ->
                   Repo.query!(
                     "UPDATE #{@deliveries} SET status = 'sending' WHERE id = ?",
                     [delivery.id]
                   )

                   {:error, :queue_down}
                 end
               )

      assert entry.status == :mark_failed
      assert entry.error == {:enqueue, "unclassified", :mark, :stale_row}
      assert [%{status: :sending}] = delivery_rows()
    end
  end

  describe "enqueue seam shapes" do
    test "an {m, f} enqueuer applies through apply/3" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:ok, [%{status: :created}]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: {Enqueuer, :ok})
    end

    test "an invalid enqueuer is rejected before a delivery row is written" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:error, :invalid_enqueuer} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: :bogus)

      assert [] = delivery_rows()
    end

    test "an enqueuer returning a non-result shape is an invalid enqueue result" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:ok, [entry]} =
               Dispatcher.dispatch(Emitter, :order_paid, event!(), enqueue: fn _, _ -> :wat end)

      assert entry.status == :enqueue_failed
      assert entry.error == :invalid_enqueue_result
    end

    test "a non-atom exit reason classifies contents-free; a binary throw keeps its token" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:ok, [exit_entry]} =
               Dispatcher.dispatch(
                 Emitter,
                 :order_paid,
                 event!(),
                 enqueue: fn _, _ -> exit({:busy, :x}) end
               )

      assert exit_entry.status == :enqueue_failed
      assert exit_entry.error == "exit: unclassified"

      assert {:ok, [throw_entry]} =
               Dispatcher.dispatch(
                 Emitter,
                 :order_paid,
                 event!(),
                 enqueue: fn _, _ -> throw("boom") end
               )

      assert throw_entry.error == "throw: unclassified"
    end
  end

  defmodule NonResourceDeliveriesEmitter do
    @moduledoc false
    # resolve_module accepts any atom — a non-resource deliveries module
    # makes the per-endpoint machine raise, and the fanout must contain it
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.DispatcherTest.Subscription)
        deliveries(AshHooks.DispatcherTest.NotAResource)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  # a resource-level change that THROWS on the create path — the fault
  # escapes Ash.create inside dispatch_one but OUTSIDE the enqueuer's own
  # catch (the fanout-isolation belt for storage-side throws). atomic/3
  # keeps the extension's gated updates atomic-analyzable (no DSL warnings)
  defmodule ThrowingCreateChange do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(_changeset, _opts, _ctx), do: throw(:from_change)

    @impl true
    def atomic(changeset, _opts, _ctx), do: {:ok, changeset}
  end

  defmodule ThrowingDelivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("dispatcher_test_deliveries")
      repo(AshHooks.Test.Repo)
    end

    changes do
      change({ThrowingCreateChange, []})
    end

    actions do
      defaults([:read])
    end
  end

  defmodule ThrowingDeliveryEmitter do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.DispatcherTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks]

    sqlite do
      table("dispatcher_test_emitters")
      repo(AshHooks.Test.Repo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
      default_accept(:*)
    end

    webhooks do
      outbound :order_paid do
        subscriptions(AshHooks.DispatcherTest.Subscription)
        deliveries(AshHooks.DispatcherTest.ThrowingDelivery)
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  defmodule NotAResource do
    @moduledoc false
    # a plain module — not an Ash resource
    def anything, do: :ok
  end

  describe "fanout crash isolation" do
    test "a deliveries resource whose change THROWS is contained as :endpoint_error" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:ok, [entry]} =
               Dispatcher.dispatch(
                 ThrowingDeliveryEmitter,
                 :order_paid,
                 event!(),
                 enqueue: &enqueue_ok/2
               )

      assert entry.status == :endpoint_error
      assert entry.error == "throw: unclassified"
    end

    test "a deliveries module that is not a resource is contained as :endpoint_error" do
      ep = endpoint!()
      subscription!(ep.id, event_types: ["order_paid"])

      assert {:ok, [entry]} =
               Dispatcher.dispatch(
                 NonResourceDeliveriesEmitter,
                 :order_paid,
                 event!(),
                 enqueue: &enqueue_ok/2
               )

      assert entry.status == :endpoint_error
      assert is_binary(entry.error)
      assert delivery_rows() == []
    end
  end
end
