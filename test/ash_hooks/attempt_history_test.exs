# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.AttemptHistoryTest do
  @moduledoc """
  The attempt-history extension: every delivery attempt records a durable
  row (time, outcome, classified reason, HTTP status, latency, the signing
  key REFERENCE) beside the delivery ledger, written through the runtime's
  own fenced result paths. Response bodies stay off unless an endpoint opts
  in per row; an opted-in endpoint bounds the captured bytes and keeps only
  allowlisted response headers. The list queries filter by endpoint,
  status/outcome, event type, and time range with keyset pagination.
  """

  defmodule Repo do
    @moduledoc false
    use AshSqlite.Repo, otp_app: :ash_hooks
    @impl true
    def write_transactions?, do: true
    @impl true
    def min_sqlite_version, do: %Version{major: 3, minor: 54, patch: 1}
  end

  defmodule Endpoint do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("attempt_history_endpoints")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end

    endpoint do
      response_capture_attributes(:on)
    end
  end

  defmodule PlainEndpoint do
    @moduledoc false
    # no response_capture_attributes declaration: the capture columns are
    # NOT injected (the opt-out shape existing installs keep)
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.Endpoint]

    sqlite do
      table("attempt_history_endpoints")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    actions do
      defaults([:read, :create, :update])
      default_accept(:*)
    end
  end

  defmodule Delivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("attempt_history_deliveries")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    attributes do
      timestamps()
    end

    actions do
      defaults([:read])

      read :offset_history do
        pagination offset?: true, required?: false
      end

      read :small_history do
        pagination keyset?: true, required?: false, max_page_size: 1
      end
    end
  end

  defmodule CompositeDelivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("attempt_history_deliveries")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    attributes do
      attribute :endpoint_id, :uuid, primary_key?: true, allow_nil?: false
      attribute :event_uuid, :string, primary_key?: true, allow_nil?: false
      timestamps()
    end

    actions do
      defaults([:read])
    end
  end

  defmodule NoTimestampsDelivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("attempt_history_no_ts")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule HiddenBodyDelivery do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshHooks.OutboundDelivery]

    sqlite do
      table("attempt_history_deliveries")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    attributes do
      timestamps()
    end

    actions do
      defaults([:read])
    end

    policies do
      policy always() do
        authorize_if(always())
      end
    end

    field_policies do
      private_fields :include

      field_policy :payload do
        authorize_if(actor_attribute_equals(:role, :support))
      end

      field_policy :* do
        authorize_if(always())
      end
    end
  end

  defmodule Attempt do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.AttemptHistoryTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks.OutboundAttempt]

    sqlite do
      table("attempt_history_attempts")
      repo(AshHooks.AttemptHistoryTest.Repo)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

    resources do
      resource(AshHooks.AttemptHistoryTest.Endpoint)
      resource(AshHooks.AttemptHistoryTest.PlainEndpoint)
      resource(AshHooks.AttemptHistoryTest.Delivery)
      resource(AshHooks.AttemptHistoryTest.CompositeDelivery)
      resource(AshHooks.AttemptHistoryTest.NoTimestampsDelivery)
      resource(AshHooks.AttemptHistoryTest.HiddenBodyDelivery)
      resource(AshHooks.AttemptHistoryTest.Attempt)
    end
  end

  use ExUnit.Case, async: false

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshHooks.Delivery, as: DeliveryRuntime
  alias AshHooks.Http.Bounded
  alias AshHooks.PrimaryKey
  alias AshHooks.ResponseCapture
  alias AshHooks.Test.{HttpReceiver, RealReceiver}

  @endpoints "attempt_history_endpoints"
  @deliveries "attempt_history_deliveries"
  @attempts "attempt_history_attempts"
  @payload Jason.encode!(%{"order" => 1})
  @secret "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  setup_all do
    Application.put_env(:ash_hooks, Repo, database: ":memory:", pool_size: 1)
    start_supervised!(Repo)
    on_exit(fn -> Application.delete_env(:ash_hooks, Repo) end)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@endpoints} (
      id TEXT PRIMARY KEY, url TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL, previous_secret_ref TEXT, legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT,
      response_capture INTEGER NOT NULL DEFAULT 0,
      response_capture_max_bytes INTEGER NOT NULL DEFAULT 2048,
      response_capture_retention_seconds INTEGER NOT NULL DEFAULT 2592000,
      response_header_allowlist TEXT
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
      inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@deliveries}_unique_delivery_index ON #{@deliveries} (endpoint_id, event_uuid)"
    )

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

    on_exit(fn ->
      # The supervised in-memory repo owns these tables and removes them on shutdown.
      :ok
    end)

    :ok
  end

  setup do
    Repo.query!("DELETE FROM #{@attempts}")
    Repo.query!("DELETE FROM #{@deliveries}")
    Repo.query!("DELETE FROM #{@endpoints}")

    test_pid = self()

    :telemetry.attach_many(
      "attempt-history-test",
      [[:ash_hooks, :attempt, :record_failed]],
      fn event, _measurements, metadata, _config ->
        send(test_pid, {event, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("attempt-history-test") end)
    :ok
  end

  defp endpoint!(opts \\ []) do
    Ash.create!(
      Endpoint,
      Keyword.merge([url: "https://hooks.example.test/accept", secret_ref: "hist-main"], opts),
      authorize?: false
    )
  end

  # a REAL loopback HTTP receiver serving `count` 200 exchanges; the
  # endpoint row is seeded directly (loopback literals cannot pass the
  # registration cast — the destination-policy allow arm's whole point)
  defp receiver_endpoint!(count \\ 4, opts \\ []) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, {:active, false}, {:ip, {127, 0, 0, 1}}])
    {:ok, port} = :inet.port(listen)
    status = Keyword.get(opts, :status, 200)
    body = Keyword.get(opts, :body, "{\"ok\": true}")

    spawn(fn ->
      serve_exchanges(listen, count, status, body, Keyword.get(opts, :request_id, "req-1"))
      :gen_tcp.close(listen)
    end)

    id = Ash.UUID.generate()
    opts = Keyword.merge([response_capture: false], opts)

    Repo.query!(
      """
      INSERT INTO #{@endpoints}
        (id, url, status, secret_ref, response_capture, response_capture_max_bytes,
         response_capture_retention_seconds, response_header_allowlist)
      VALUES (?, ?, 'enabled', 'hist-main', ?, ?, ?, ?)
      """,
      [
        id,
        "http://127.0.0.1:#{port}/hook",
        if(opts[:response_capture], do: 1, else: 0),
        opts[:response_capture_max_bytes] || 2048,
        opts[:response_capture_retention_seconds] || 2_592_000,
        Jason.encode!(opts[:response_header_allowlist] || [])
      ]
    )

    Ash.get!(Endpoint, id, authorize?: false)
  end

  defp serve_exchanges(_listen, 0, _status, _body, _request_id), do: :ok

  defp serve_exchanges(listen, n, status, body, request_id) do
    case :gen_tcp.accept(listen, 10_000) do
      {:ok, socket} ->
        _ = :gen_tcp.recv(socket, 0, 5_000)

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 #{status} #{reason_phrase(status)}\r\ncontent-type: application/json\r\n" <>
              "x-request-id: #{request_id}\r\nx-secret-header: hush\r\n" <>
              "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
          )

        :gen_tcp.close(socket)
        serve_exchanges(listen, n - 1, status, body, request_id)

      _listener_closed_or_timeout ->
        :ok
    end
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(410), do: "Gone"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(_other), do: "Status"

  defp pending_row!(endpoint, event_uuid, opts \\ []) do
    AshHooks.TestPayload.seed_legacy_delivery!(
      Delivery,
      %{
        event_uuid: event_uuid,
        event_type: opts[:event_type] || "order_paid",
        payload: opts[:payload] || @payload,
        endpoint_id: endpoint.id
      },
      action: :dispatch,
      authorize?: false
    )
  end

  defp config(overrides) do
    Keyword.merge(
      [
        deliveries: Delivery,
        endpoints: Endpoint,
        attempts: Attempt,
        secret_resolver: fn "hist-main" -> {:ok, @secret} end
      ],
      overrides
    )
  end

  # Model a consumer transport that decodes a typed header to a number.
  defp typed_header({"x-count", count}), do: {"x-count", String.to_integer(count)}
  defp typed_header(pair), do: pair

  defp run_with_typed_header_transport(endpoint, row) do
    transport = fn method, url, headers, body, opts ->
      with {:ok, response} <- Bounded.request(method, url, headers, body, opts) do
        {:ok, %{response | headers: Enum.map(response.headers, &typed_header/1)}}
      end
    end

    DeliveryRuntime.run(
      %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
      config(
        http: transport,
        destination_policy: fn _url, _ctx -> :allow end,
        http_opts: [validate_destination: false]
      )
    )
  end

  # the success arms drive REAL loopback HTTP through the destination
  # policy allow + the adapter's loopback test seam (validate_destination:
  # false is the documented loopback listener seam, :test-only at compile)
  defp run!(endpoint, row, http_opts \\ []) do
    DeliveryRuntime.run(
      %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
      config(
        destination_policy: fn _url, _ctx -> :allow end,
        http_opts: Keyword.put(http_opts, :validate_destination, false)
      )
    )
  end

  defp run_with!(endpoint, row, overrides) do
    DeliveryRuntime.run(
      %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
      config(
        [
          destination_policy: fn _url, _ctx -> :allow end,
          http_opts: [validate_destination: false]
        ] ++ overrides
      )
    )
  end

  defp attempts_for(row) do
    Ash.read!(Attempt, authorize?: false)
    |> Enum.filter(&(&1.delivery_pk == %{"id" => row.id}))
    |> Enum.sort_by(& &1.attempt)
  end

  test "a successful send records one attempt row with status, latency, and the signing key ref" do
    endpoint = receiver_endpoint!()
    row = pending_row!(endpoint, "msg_hist_success")

    assert :ok = run!(endpoint, row)

    [attempt] = attempts_for(row)
    assert attempt.attempt == 1
    assert attempt.outcome == :succeeded
    assert attempt.reason == nil
    assert attempt.response_status == 200
    assert is_integer(attempt.latency_ms) and attempt.latency_ms >= 0
    assert attempt.signing_key_ref == "hist-main"
    assert attempt.event_uuid == row.event_uuid
    assert attempt.event_type == "order_paid"
    assert attempt.endpoint_id == endpoint.id
    assert %DateTime{} = attempt.attempted_at
    # no body bytes by default: the fixed summary grammar
    assert attempt.response_snippet == "200 json token=application/json"
    assert attempt.response_headers == nil
  end

  test "a retryable failure records its classified reason" do
    endpoint = endpoint!()
    row = pending_row!(endpoint, "msg_hist_retry")

    assert {:snooze, _} =
             DeliveryRuntime.run(
               %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
               config(
                 ssrf_check: fn _url -> true end,
                 secret_resolver: fn _ -> {:error, :boom} end
               )
             )

    [attempt] = attempts_for(row)
    assert attempt.outcome == :failed_retryable
    assert attempt.reason == "secret_resolution"
    # a PRE-SEND failure made no request: no latency, no key used
    assert attempt.latency_ms == nil
    assert attempt.signing_key_ref == nil
  end

  test "a FAILED REQUEST records its latency and the key that signed it" do
    # a real request attempt against a dead loopback port: the connection
    # is refused mid-flight — the attempt row must carry how long the
    # request ran and which signing key signed it
    {:ok, listen} = :gen_tcp.listen(0, [:binary, {:active, false}, {:ip, {127, 0, 0, 1}}])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    id = Ash.UUID.generate()

    Repo.query!(
      "INSERT INTO #{@endpoints} (id, url, status, secret_ref) VALUES (?, ?, 'enabled', 'hist-main')",
      [id, "http://127.0.0.1:#{port}/hook"]
    )

    endpoint = Ash.get!(Endpoint, id, authorize?: false)
    row = pending_row!(endpoint, "msg_hist_failed_request")

    assert {:snooze, _} = run!(endpoint, row)

    [attempt] = attempts_for(row)
    assert attempt.outcome == :failed_retryable
    assert attempt.reason == "econnrefused"
    # the request WAS made: its duration and signing key are recorded
    assert is_integer(attempt.latency_ms) and attempt.latency_ms >= 0
    assert attempt.signing_key_ref == "hist-main"
    assert attempt.response_status == nil
    assert attempt.response_snippet == nil
  end

  test "a dead-letter records its reason and response" do
    endpoint = endpoint!()
    row = pending_row!(endpoint, "msg_hist_dead")

    assert :ok =
             DeliveryRuntime.run(
               %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
               config(ssrf_check: fn _url -> false end)
             )

    [attempt] = attempts_for(row)
    assert attempt.outcome == :dead_letter
    assert attempt.reason == "unsafe_destination"
  end

  test "attempt rows are idempotent per (delivery, attempt number)" do
    endpoint = receiver_endpoint!()
    row = pending_row!(endpoint, "msg_hist_idempotent")

    assert :ok = run!(endpoint, row)
    # a re-drive of the now-terminal row does not append history
    assert :ok = run!(endpoint, row)

    assert length(attempts_for(row)) == 1
  end

  describe "per-endpoint response capture" do
    test "an opted-in endpoint captures the redacted body and only allowlisted headers" do
      endpoint =
        receiver_endpoint!(4,
          response_capture: true,
          response_header_allowlist: ["content-type", "x-request-id"]
        )

      row = pending_row!(endpoint, "msg_hist_capture")

      assert :ok = run!(endpoint, row)

      [attempt] = attempts_for(row)

      assert String.starts_with?(attempt.response_snippet, "[captured] ")
      assert attempt.response_snippet =~ "{\"ok\": true}"
      # only the allowlisted names survive (x-secret-header does not)
      assert attempt.response_headers == %{
               "content-type" => "application/json",
               "x-request-id" => "req-1"
             }
    end

    for {label, raw, stored} <- [
          {"invalid UTF-8", <<"req-", 0xFF, "-1">>, "[binary]"},
          {"control bytes", <<"req-", 0, 1, "-1">>, "req--1"}
        ] do
      @raw raw
      @stored stored
      test "a captured header value with #{label} is stored cleaned and the send settles" do
        endpoint =
          receiver_endpoint!(4,
            response_capture: true,
            response_header_allowlist: ["x-request-id"],
            request_id: @raw
          )

        row = pending_row!(endpoint, "msg_hist_header_bytes")

        assert :ok = run!(endpoint, row)
        assert %{status: :succeeded} = Ash.get!(Delivery, row.id, authorize?: false)
        assert [%{response_headers: %{"x-request-id" => @stored}}] = attempts_for(row)
      end
    end

    test "capture stays off when the endpoint row did not opt in" do
      endpoint = receiver_endpoint!()
      row = pending_row!(endpoint, "msg_hist_capture_off")

      assert :ok = run!(endpoint, row)

      [attempt] = attempts_for(row)
      assert attempt.response_snippet == "200 json token=application/json"
      assert attempt.response_headers == nil
    end
  end

  test "the capture columns are absent without response_capture_attributes :on" do
    refute ResourceInfo.attribute(PlainEndpoint, :response_capture)
    assert ResourceInfo.attribute(Endpoint, :response_capture)
  end

  test "a failed history write rolls the result back and recovery records it" do
    endpoint = receiver_endpoint!()
    row = pending_row!(endpoint, "msg_hist_write_fail")

    Repo.query!("DROP TABLE IF EXISTS #{@attempts}")

    try do
      assert {:error, {:reconcile_failed, _reason}} = run!(endpoint, row)
    after
      # the attempts table returns for the recovery send and later tests
      recreate_attempts!()
    end

    assert_receive {[:ash_hooks, :attempt, :record_failed], %{event_uuid: "msg_hist_write_fail"}},
                   1_000

    assert %{status: :sending} = Ash.get!(Delivery, row.id, authorize?: false)
    assert attempts_for(row) == []

    # recovery after the lease expires sends again and settles both rows
    later = DateTime.add(DateTime.utc_now(), 3_600, :second)
    assert :ok = run_with!(endpoint, row, now: fn -> later end)

    assert %{status: :succeeded} = Ash.get!(Delivery, row.id, authorize?: false)
    assert [%{outcome: :succeeded}] = attempts_for(row)
  end

  test "another connection that sees the committed success also sees its attempt" do
    endpoint = receiver_endpoint!()
    row = pending_row!(endpoint, "msg_hist_cross_process")
    test_pid = self()
    handler = "attempt-barrier-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ash_hooks, :delivery, :result],
      fn _event, _measurements, _metadata, _config ->
        send(test_pid, {:result_emitted, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    worker = Task.async(fn -> run!(endpoint, row) end)
    assert_receive {:result_emitted, worker_pid}, 5_000

    try do
      assert %{status: :succeeded} = Ash.get!(Delivery, row.id, authorize?: false)

      assert {:ok, %{records: [%{outcome: :succeeded}]}} =
               AshHooks.OutboundAttempt.list(Attempt, event_uuid: row.event_uuid)
    after
      send(worker_pid, :release)
    end

    assert :ok = Task.await(worker, 10_000)
  end

  describe "an attempt row is readable once its delivery result is" do
    setup do
      test_pid = self()
      handler = "attempt-visible-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:ash_hooks, :delivery, :result],
        fn _event, _measurements, metadata, _config ->
          {:ok, %{records: records}} =
            AshHooks.OutboundAttempt.list(Attempt, event_uuid: metadata.event_uuid)

          send(test_pid, {:attempts_at_result, metadata.status, Enum.map(records, & &1.outcome)})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "after a success" do
      endpoint = receiver_endpoint!()
      row = pending_row!(endpoint, "msg_hist_visible_ok")

      assert :ok = run!(endpoint, row)
      assert_receive {:attempts_at_result, :succeeded, [:succeeded]}, 1_000
    end

    test "after a retryable failure" do
      endpoint = receiver_endpoint!(2, status: 500)
      row = pending_row!(endpoint, "msg_hist_visible_retry")

      assert {:snooze, _delay} = run!(endpoint, row)
      assert_receive {:attempts_at_result, :failed_retryable, [:failed_retryable]}, 1_000
    end

    test "after a dead letter" do
      endpoint = receiver_endpoint!(2, status: 500)
      row = pending_row!(endpoint, "msg_hist_visible_dead")

      assert :ok = run_with!(endpoint, row, max_attempts: 1)
      assert_receive {:attempts_at_result, :dead_letter, [:dead_letter]}, 1_000
    end
  end

  describe "list queries with keyset pagination" do
    test "deliveries filter by endpoint, status, event type, and time range" do
      endpoint = receiver_endpoint!()
      other = endpoint!()

      a = pending_row!(endpoint, "msg_q_a", event_type: "order_paid")
      b = pending_row!(endpoint, "msg_q_b", event_type: "order_canceled")
      _c = pending_row!(other, "msg_q_c", event_type: "order_paid")

      assert :ok = run!(endpoint, a)
      # b stays pending

      {:ok, %{records: rows}} =
        AshHooks.Delivery.list(Delivery, endpoint_id: endpoint.id)

      assert length(rows) == 2

      {:ok, %{records: rows}} =
        AshHooks.Delivery.list(Delivery, endpoint_id: endpoint.id, status: [:pending])

      assert [%{id: b_id}] = rows
      assert b_id == b.id

      {:ok, %{records: rows}} =
        AshHooks.Delivery.list(Delivery, event_type: "order_canceled")

      assert [%{id: ^b_id}] = rows

      {:ok, %{records: rows}} =
        AshHooks.Delivery.list(Delivery,
          from: DateTime.add(DateTime.utc_now(), 60, :second)
        )

      assert rows == []

      {:ok, %{records: rows}} =
        AshHooks.Delivery.list(Delivery,
          to: DateTime.add(DateTime.utc_now(), -60, :second)
        )

      assert rows == []
    end

    test "deliveries filter by webhook-id and response status" do
      endpoint = endpoint!()

      for {event_uuid, status} <- [
            {"msg_code_200", 200},
            {"msg_code_410", 410},
            {"msg_code_500", 500},
            {"msg_code_599", 599},
            {"msg_code_none", nil}
          ] do
        row = pending_row!(endpoint, event_uuid)

        Repo.query!("UPDATE #{@deliveries} SET response_status = ? WHERE id = ?", [status, row.id])
      end

      listed = fn opts ->
        assert {:ok, %{records: rows}} = DeliveryRuntime.list(Delivery, opts)
        rows |> Enum.map(& &1.event_uuid) |> Enum.sort()
      end

      assert listed.(event_uuid: "msg_code_410") == ["msg_code_410"]
      assert listed.(event_uuid: "msg_code") == []
      assert listed.(response_status: 410) == ["msg_code_410"]
      assert listed.(response_status: 500..599) == ["msg_code_500", "msg_code_599"]
      assert listed.(response_status: 599..500//-1) == ["msg_code_500", "msg_code_599"]
      assert listed.(response_status: 410..500, event_uuid: "msg_code_500") == ["msg_code_500"]
      assert length(listed.(response_status: nil)) == 5

      assert {:error, %Spark.Options.ValidationError{key: :response_status}} =
               DeliveryRuntime.list(Delivery, response_status: "5xx")
    end

    test "keyset pagination walks deliveries newest-first" do
      endpoint = endpoint!()

      rows =
        for i <- 1..5 do
          row = pending_row!(endpoint, "msg_page_#{i}")
          # distinct inserted_at values: nudge the clock-stamped column
          Repo.query!(
            "UPDATE #{@deliveries} SET inserted_at = ? WHERE id = ?",
            [
              DateTime.utc_now() |> DateTime.add(i, :second) |> DateTime.to_iso8601(),
              row.id
            ]
          )

          row
        end

      {:ok, %{records: page, next_cursor: cursor}} =
        AshHooks.Delivery.list(Delivery, endpoint_id: endpoint.id, limit: 2)

      assert [%{id: id5}, %{id: id4}] = page
      assert id5 == Enum.at(rows, 4).id
      assert id4 == Enum.at(rows, 3).id
      assert is_binary(cursor)

      {:ok, %{records: page2, next_cursor: cursor2}} =
        AshHooks.Delivery.list(Delivery,
          endpoint_id: endpoint.id,
          limit: 2,
          after: cursor
        )

      assert [%{id: id3}, %{id: id2}] = page2
      assert id3 == Enum.at(rows, 2).id
      assert id2 == Enum.at(rows, 1).id

      {:ok, %{records: page3, next_cursor: nil}} =
        AshHooks.Delivery.list(Delivery,
          endpoint_id: endpoint.id,
          limit: 2,
          after: cursor2
        )

      assert [%{id: id1}] = page3
      assert id1 == Enum.at(rows, 0).id
    end

    test "the selected action caps the requested page size" do
      endpoint = endpoint!()
      pending_row!(endpoint, "msg_cap_1")
      pending_row!(endpoint, "msg_cap_2")

      opts = [action: :small_history, limit: 501]

      assert {:ok, %{records: [first], next_cursor: cursor}} =
               AshHooks.Delivery.list(Delivery, opts)

      assert {:ok, %{records: [second]}} =
               AshHooks.Delivery.list(Delivery, opts ++ [after: cursor])

      refute first.id == second.id
    end

    test "keysets include all parts of a composite primary key" do
      endpoint = endpoint!()
      pending_row!(endpoint, "msg_a")
      pending_row!(endpoint, "msg_b")

      Repo.query!("UPDATE #{@deliveries} SET inserted_at = ?", ["2026-01-01T00:00:00.000000Z"])

      assert {:ok, %{records: [%{event_uuid: "msg_b"}], next_cursor: cursor}} =
               AshHooks.Delivery.list(CompositeDelivery, limit: 1)

      assert {:ok, %{records: [%{event_uuid: "msg_a"}]}} =
               AshHooks.Delivery.list(CompositeDelivery, limit: 1, after: cursor)
    end

    test "attempts filter by endpoint, outcome, and event type with pagination" do
      endpoint = receiver_endpoint!()
      row = pending_row!(endpoint, "msg_attempt_q")

      assert :ok = run!(endpoint, row)

      {:ok, %{records: [attempt]}} =
        AshHooks.OutboundAttempt.list(Attempt, endpoint_id: endpoint.id)

      assert attempt.outcome == :succeeded

      {:ok, %{records: []}} =
        AshHooks.OutboundAttempt.list(Attempt,
          endpoint_id: endpoint.id,
          outcome: [:dead_letter]
        )

      {:ok, %{records: [by_type]}} =
        AshHooks.OutboundAttempt.list(Attempt, event_type: "order_paid")

      assert by_type.id == attempt.id

      {:ok, %{records: []}} =
        AshHooks.OutboundAttempt.list(Attempt,
          from: DateTime.add(DateTime.utc_now(), 60, :second)
        )
    end

    test "a resource without inserted_at fails with the named error" do
      assert {:error, %AshHooks.Errors.Unknown.UnknownError{error: error}} =
               AshHooks.Delivery.list(NoTimestampsDelivery, endpoint_id: Ash.UUID.generate())

      assert error =~ "has no :inserted_at"
    end

    test "a capture-off response path keeps the summary snippet on the attempt" do
      # a 5xx reply: retryable, response-derived summary, capture off — the
      # attempt row carries the summary tuple's snippet
      endpoint = receiver_endpoint!(2, status: 500)
      row = pending_row!(endpoint, "msg_hist_summary")

      assert {:snooze, _delay} = run!(endpoint, row)

      [attempt] = attempts_for(row)
      assert attempt.outcome == :failed_retryable
      assert attempt.reason == "http_500"
      assert attempt.response_snippet == "500 json token=application/json"
      assert attempt.latency_ms != nil
    end

    test "a multibyte body is byte-capped on a UTF-8 boundary" do
      endpoint =
        receiver_endpoint!(2,
          response_capture: true,
          response_capture_max_bytes: 14,
          body: "{\"note\": \"caf\u00e9 \u2713\"}"
        )

      row = pending_row!(endpoint, "msg_hist_utf8_cap")

      assert :ok = run!(endpoint, row)

      [attempt] = attempts_for(row)
      # 14 bytes would split the two-byte "é"; the cap backs off to 13
      assert attempt.response_snippet == "[captured] " <> ~s({"note": "caf)
    end

    @tag :real_receiver
    test "attempt capture redacts a credential marker that crosses the byte cap" do
      session = RealReceiver.open!(body: "Context: Bearer fixture-value")
      on_exit(fn -> RealReceiver.close!(session) end)

      endpoint =
        endpoint!(
          url: RealReceiver.url(session),
          response_capture: true,
          response_capture_max_bytes: 13
        )

      row = pending_row!(endpoint, "msg_hist_redaction_before_cap")

      assert :ok = run!(endpoint, row)
      assert [%{response_snippet: "[captured] Context: [red"}] = attempts_for(row)
    end

    @tag :real_receiver
    test "attempt capture preserves text when the adapter cuts a multibyte response" do
      body = String.duplicate("€", 50)
      session = RealReceiver.open!(body: body)
      on_exit(fn -> RealReceiver.close!(session) end)

      endpoint =
        endpoint!(
          url: RealReceiver.url(session),
          response_capture: true,
          response_capture_max_bytes: 14
        )

      row = pending_row!(endpoint, "msg_hist_adapter_cut")

      # The adapter's 64-byte cap cuts through the 22nd character.
      assert :ok = run!(endpoint, row, max_body_bytes: 64)
      assert [%{response_status: 200, response_snippet: "[captured] €€€€"}] = attempts_for(row)
    end

    test "a read error on the history query surfaces as an error" do
      endpoint = endpoint!()
      _row = pending_row!(endpoint, "msg_hist_read_error")

      Repo.query!("DROP TABLE IF EXISTS #{@attempts}")

      assert {:error, %Ash.Error.Unknown{}} =
               AshHooks.OutboundAttempt.list(Attempt, endpoint_id: endpoint.id)

      recreate_attempts!()
    end

    test "list defaults: the no-opts call returns everything, and time bounds compose" do
      endpoint = receiver_endpoint!()
      row = pending_row!(endpoint, "msg_hist_list_defaults")
      assert :ok = run!(endpoint, row)

      assert {:ok, %{records: [_]}} = AshHooks.OutboundAttempt.list(Attempt)

      now = DateTime.utc_now()

      assert {:ok, %{records: [_]}} =
               AshHooks.OutboundAttempt.list(Attempt,
                 from: DateTime.add(now, -60, :second),
                 to: DateTime.add(now, 60, :second)
               )

      assert {:ok, %{records: [_]}} =
               AshHooks.Delivery.list(Delivery,
                 endpoint_id: endpoint.id,
                 from: DateTime.add(now, -60, :second),
                 to: DateTime.add(now, 60, :second)
               )

      # a to-bound alone composes too (the {nil, one} arm)
      assert {:ok, %{records: [_]}} =
               AshHooks.OutboundAttempt.list(Attempt, to: DateTime.add(now, 60, :second))
    end

    test "non-binary cursors are option errors and 3.x cursors are invalid" do
      cursor =
        %{"time" => DateTime.to_iso8601(DateTime.utc_now()), "id" => Ash.UUID.generate()}
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)

      assert {:error, %Spark.Options.ValidationError{key: :after}} =
               AshHooks.Delivery.list(Delivery, after: 42)

      assert {:error, :invalid_cursor} = AshHooks.Delivery.list(Delivery, after: cursor)
    end

    test "an atomic event type expression is an invalid attribute" do
      require Ash.Expr
      row = pending_row!(endpoint!(), "msg_atomic_type")

      changeset =
        row
        |> Ash.Changeset.new()
        |> Ash.Changeset.atomic_update(:event_type, Ash.Expr.expr(event_type))

      assert [%Ash.Error.Changes.InvalidAttribute{field: :event_type}] = changeset.errors
    end

    test "history actions require keyset pagination" do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.InvalidArgument{}]}} =
               AshHooks.Delivery.list(Delivery, action: :offset_history)
    end

    test "a malformed destination policy shape retries under destination_policy_failed" do
      endpoint = endpoint!()
      row = pending_row!(endpoint, "msg_hist_bad_policy")

      assert {:snooze, _} =
               DeliveryRuntime.run(
                 %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
                 config(destination_policy: "not-a-policy")
               )

      assert Ash.get!(Delivery, row.id, authorize?: false).last_error ==
               "destination_policy_failed"
    end

    test "a policy that exits or throws is contained" do
      endpoint = endpoint!()

      for kind <- [:exit, :throw] do
        row = pending_row!(endpoint, "msg_hist_policy_#{kind}")

        assert {:snooze, _} =
                 DeliveryRuntime.run(
                   %{"endpoint_id" => endpoint.id, "event_uuid" => row.event_uuid},
                   config(
                     destination_policy: fn _url, _ctx ->
                       case kind do
                         :exit -> exit(:policy_exit)
                         :throw -> throw(:policy_throw)
                       end
                     end
                   )
                 )

        assert Ash.get!(Delivery, row.id, authorize?: false).last_error ==
                 "destination_policy_failed"
      end
    end

    test "a malformed custom transport header is discarded after a real send" do
      url = HttpReceiver.url(headers: [{"x-want", "yes"}, {"x-count", "123"}])

      endpoint =
        endpoint!(
          url: url,
          response_capture: true,
          response_header_allowlist: ["x-want", "x-count"]
        )

      row = pending_row!(endpoint, "msg_hist_malformed_header")
      assert :ok = run_with_typed_header_transport(endpoint, row)
      assert_received {:http_received, %{method: "POST", body: @payload}}

      [attempt] = attempts_for(row)
      assert attempt.response_headers == %{"x-want" => "yes"}
      assert attempt.outcome == :succeeded
    end

    test "a 410 records the disable's terminal attempt with its stored summary" do
      url = HttpReceiver.url(status: 410, headers: [{"content-type", "application/json"}])
      endpoint = endpoint!(url: url)
      row = pending_row!(endpoint, "msg_hist_410")

      assert :ok = run!(endpoint, row)
      assert_received {:http_received, %{method: "POST", body: @payload}}

      final = Ash.get!(Delivery, row.id, authorize?: false)
      assert final.status == :dead_letter
      assert final.last_error == "gone_410"

      [attempt] = attempts_for(row)
      assert attempt.outcome == :dead_letter
      assert attempt.reason == "gone_410"
      assert attempt.response_status == 410

      # the 410 disables the endpoint durably
      assert Ash.get!(Endpoint, endpoint.id, authorize?: false).status == :disabled
    end

    test "prune deletes the attempts WITH their delivery rows" do
      endpoint = receiver_endpoint!(1)
      row = pending_row!(endpoint, "msg_hist_prune")
      assert :ok = run!(endpoint, row)

      # a terminal row + its history, both older than the cutoff
      Repo.query!(
        "UPDATE #{@deliveries} SET status = 'succeeded', inserted_at = '2020-01-01T00:00:00Z' WHERE id = ?",
        [row.id]
      )

      assert {:ok, 1} =
               AshHooks.Delivery.prune(Delivery,
                 older_than: DateTime.utc_now(),
                 attempts: Attempt
               )

      assert Ash.read!(Delivery, authorize?: false) == []
      assert Ash.read!(Attempt, authorize?: false) == []
    end

    test "invalid limit options and malformed cursors return errors" do
      assert {:error, %Spark.Options.ValidationError{key: :limit}} =
               AshHooks.Delivery.list(Delivery, limit: 0)

      assert {:error, %Spark.Options.ValidationError{key: :limit}} =
               AshHooks.OutboundAttempt.list(Attempt, limit: "3")

      assert {:error, :invalid_cursor} =
               AshHooks.Delivery.list(Delivery, after: "not-a-cursor")

      assert {:error, :invalid_cursor} =
               AshHooks.OutboundAttempt.list(Attempt, after: Base.url_encode64("junk"))
    end

    test "a well-formed cursor carrying the wrong value types is a named error" do
      time = DateTime.to_iso8601(DateTime.utc_now())

      for payload <- [
            [5, Ash.UUID.generate()],
            [%{"at" => time}, Ash.UUID.generate()],
            [time, %{"a" => 1}],
            [time, "not-a-uuid"]
          ] do
        cursor = payload |> Jason.encode!() |> Base.encode64()

        assert {:error, :invalid_cursor} = AshHooks.Delivery.list(Delivery, after: cursor)
        assert {:error, :invalid_cursor} = AshHooks.OutboundAttempt.list(Attempt, after: cursor)
      end
    end
  end

  describe "fetch_payload/3" do
    test "returns the exact stored bytes for an id, a key map, and an attempt's delivery_pk" do
      body = <<"{ \"order\" : 1 }\n", 0, 255>>
      endpoint = receiver_endpoint!()
      row = pending_row!(endpoint, "msg_body", payload: body)
      assert :ok = run!(endpoint, row)
      [attempt] = attempts_for(row)

      for key <- [row.id, %{id: row.id}, attempt.delivery_pk] do
        assert DeliveryRuntime.fetch_payload(Delivery, key) == {:ok, body}
      end

      assert DeliveryRuntime.fetch_payload(Delivery, Ash.UUID.generate()) == {:error, :not_found}
      assert DeliveryRuntime.fetch_payload(Delivery, "junk") == {:error, :invalid_primary_key}

      assert DeliveryRuntime.fetch_payload(Delivery, %{event_uuid: "msg_body"}) ==
               {:error, :primary_key_mismatch}

      assert {:error, %Spark.Options.ValidationError{key: :action}} =
               DeliveryRuntime.fetch_payload(Delivery, row.id, action: "read")
    end

    test "a composite key needs its key map" do
      row = pending_row!(endpoint!(), "msg_composite_body")
      [composite] = Ash.read!(CompositeDelivery, authorize?: false)

      assert DeliveryRuntime.fetch_payload(CompositeDelivery, PrimaryKey.map(composite)) ==
               {:ok, @payload}

      assert DeliveryRuntime.fetch_payload(CompositeDelivery, row.id) ==
               {:error, :primary_key_mismatch}
    end

    test "a field policy that hides the body refuses the read" do
      row = pending_row!(endpoint!(), "msg_hidden_body")

      assert DeliveryRuntime.fetch_payload(HiddenBodyDelivery, row.id, actor: %{role: :support}) ==
               {:ok, @payload}

      assert {:error, %Ash.Error.Forbidden{}} =
               DeliveryRuntime.fetch_payload(HiddenBodyDelivery, row.id, actor: %{role: :viewer})
    end
  end

  describe "captured text retention" do
    @captured_at ~U[2026-01-02 03:04:05.000006Z]

    defp expire(seconds) do
      ResponseCapture.expire(Delivery,
        endpoints: Endpoint,
        attempts: Attempt,
        now: DateTime.add(@captured_at, seconds, :second)
      )
    end

    defp capturing_endpoint!(opts \\ []) do
      receiver_endpoint!(
        4,
        Keyword.merge(
          [
            response_capture: true,
            response_capture_retention_seconds: 3_600,
            response_header_allowlist: ["x-request-id"]
          ],
          opts
        )
      )
    end

    defp sent!(endpoint, event_uuid) do
      row = pending_row!(endpoint, event_uuid)
      assert :ok = run!(endpoint, row)
      at = DateTime.to_iso8601(@captured_at)
      Repo.query!("UPDATE #{@attempts} SET attempted_at = ?", [at])
      Repo.query!("UPDATE #{@deliveries} SET inserted_at = ?", [at])
      row
    end

    defp store_disable!(row, status, history) do
      Repo.query!(
        "UPDATE #{@deliveries} SET status = ?, attempts = 1, response_status = 410, response_snippet = '410 json', endpoint_snapshot = ?, inserted_at = ? WHERE id = ?",
        [
          status,
          Jason.encode!(%{
            "endpoint_pk" => %{"id" => Ash.UUID.generate()},
            "url" => "https://hooks.example.test/old",
            "attempt_history" => history
          }),
          DateTime.to_iso8601(@captured_at),
          row.id
        ]
      )
    end

    @history %{
      "response_snippet" => "[captured] gone",
      "response_headers" => %{"x-request-id" => "req-1"},
      "latency_ms" => 12,
      "signing_key_ref" => "hist-main"
    }

    test "the attempt loses its text at the end of the endpoint's period and keeps the rest" do
      row = sent!(capturing_endpoint!(), "msg_expire")
      [before] = attempts_for(row)
      assert before.response_snippet == "[captured] {\"ok\": true}"

      assert expire(3_599) == {:ok, %{attempts: 0, deliveries: 0}}
      assert attempts_for(row) == [before]

      assert expire(3_600) == {:ok, %{attempts: 1, deliveries: 0}}
      [expired] = attempts_for(row)
      assert {expired.response_snippet, expired.response_headers} == {nil, nil}

      kept = [
        :id,
        :delivery_pk,
        :outcome,
        :reason,
        :response_status,
        :latency_ms,
        :signing_key_ref,
        :attempted_at
      ]

      assert Map.take(expired, kept) == Map.take(before, kept)
      assert expire(3_600) == {:ok, %{attempts: 0, deliveries: 0}}
    end

    test "each endpoint's period applies, and a deleted endpoint uses 30 days" do
      short = sent!(capturing_endpoint!(), "msg_short")
      long = sent!(capturing_endpoint!(response_capture_retention_seconds: 5_184_000), "msg_long")
      gone_endpoint = capturing_endpoint!()
      gone = sent!(gone_endpoint, "msg_gone")
      Repo.query!("DELETE FROM #{@endpoints} WHERE id = ?", [gone_endpoint.id])

      text? = fn row -> hd(attempts_for(row)).response_snippet != nil end

      assert expire(2_591_999) == {:ok, %{attempts: 1, deliveries: 0}}
      assert Enum.map([short, long, gone], text?) == [false, true, true]
      assert expire(2_592_000) == {:ok, %{attempts: 1, deliveries: 0}}
      assert Enum.map([short, long, gone], text?) == [false, true, false]
      assert expire(5_184_000) == {:ok, %{attempts: 1, deliveries: 0}}
    end

    test "a summary without receiver text stays" do
      row = sent!(receiver_endpoint!(), "msg_summary")
      Repo.query!("UPDATE #{@deliveries} SET response_snippet = '200 json'")

      assert expire(315_360_000) == {:ok, %{attempts: 0, deliveries: 0}}
      assert [%{response_snippet: "200 json token=application/json"}] = attempts_for(row)
      assert Ash.get!(Delivery, row.id, authorize?: false).response_snippet == "200 json"
    end

    test "captured text on a delivery row expires with the period" do
      row = sent!(capturing_endpoint!(), "msg_delivery_text")
      Repo.query!("UPDATE #{@deliveries} SET response_snippet = '[captured] receiver text'")

      assert expire(3_599) == {:ok, %{attempts: 0, deliveries: 0}}
      assert expire(3_600) == {:ok, %{attempts: 1, deliveries: 1}}

      assert %{response_snippet: nil, response_status: 200, status: :succeeded} =
               Ash.get!(Delivery, row.id, authorize?: false)
    end

    test "every expired row is cleared when there are more than one page" do
      endpoint = capturing_endpoint!()
      at = DateTime.to_iso8601(@captured_at)

      for n <- 1..251 do
        Repo.query!(
          "INSERT INTO #{@attempts} (id, delivery_pk, endpoint_id, event_uuid, event_type, attempt, outcome, response_snippet, attempted_at) VALUES (?, ?, ?, ?, 'order_paid', 1, 'succeeded', '[captured] x', ?)",
          [
            Ash.UUID.generate(),
            Jason.encode!(%{"id" => Ash.UUID.generate()}),
            endpoint.id,
            "msg_page_#{n}",
            at
          ]
        )
      end

      assert expire(3_600) == {:ok, %{attempts: 251, deliveries: 0}}
    end

    test "a 410 leaves its captured text on the attempt only" do
      url =
        HttpReceiver.url(
          status: 410,
          headers: [{"content-type", "application/json"}, {"x-request-id", "req-1"}],
          body: "{\"state\": \"gone for good\"}"
        )

      endpoint =
        endpoint!(
          url: url,
          response_capture: true,
          response_header_allowlist: ["x-request-id"]
        )

      row = pending_row!(endpoint, "msg_410_text")
      assert :ok = run!(endpoint, row)

      assert [attempt] = attempts_for(row)
      assert attempt.response_snippet == "[captured] {\"state\": \"gone for good\"}"
      assert attempt.response_headers == %{"x-request-id" => "req-1"}

      final = Ash.get!(Delivery, row.id, authorize?: false)
      assert final.status == :dead_letter
      assert final.endpoint_snapshot["url"] == endpoint.url
      history = final.endpoint_snapshot["attempt_history"]
      assert history["signing_key_ref"] == "hist-main"
      refute Map.has_key?(history, "response_snippet")
      refute Map.has_key?(history, "response_headers")
      refute inspect(final) =~ "gone for good"
    end

    test "a finished 410 stored by an earlier version loses its copy on the first call" do
      row = pending_row!(endpoint!(), "msg_410_stored")
      store_disable!(row, "dead_letter", @history)

      assert expire(1) == {:ok, %{attempts: 0, deliveries: 1}}

      final = Ash.get!(Delivery, row.id, authorize?: false)
      assert final.endpoint_snapshot["url"] == "https://hooks.example.test/old"

      assert final.endpoint_snapshot["attempt_history"] ==
               %{"latency_ms" => 12, "signing_key_ref" => "hist-main"}

      assert {final.status, final.response_snippet} == {:dead_letter, "410 json"}
      assert expire(1) == {:ok, %{attempts: 0, deliveries: 0}}
    end

    test "an unfinished 410 keeps its text until the period ends" do
      endpoint = capturing_endpoint!()
      row = pending_row!(endpoint, "msg_410_pending")
      store_disable!(row, "disable_pending", @history)

      assert expire(3_599) == {:ok, %{attempts: 0, deliveries: 0}}
      assert expire(3_600) == {:ok, %{attempts: 0, deliveries: 1}}

      pending = Ash.get!(Delivery, row.id, authorize?: false)
      assert pending.status == :disable_pending
      refute inspect(pending.endpoint_snapshot) =~ "gone"

      assert :ok = run!(endpoint, row)
      assert [%{response_snippet: "410 json", response_headers: nil}] = attempts_for(row)
    end

    test "a recovered 410 records when its response arrived" do
      endpoint = capturing_endpoint!()
      row = pending_row!(endpoint, "msg_410_recovered")
      at = DateTime.to_iso8601(@captured_at)
      store_disable!(row, "disable_pending", Map.put(@history, "attempted_at", at))

      assert :ok = run!(endpoint, row)
      assert [%{attempted_at: @captured_at} = attempt] = attempts_for(row)
      assert attempt.response_snippet == "[captured] gone"
      assert expire(3_600) == {:ok, %{attempts: 1, deliveries: 0}}
    end

    test "a failed write or read returns the error and the next call finishes" do
      row = sent!(capturing_endpoint!(), "msg_expire_error")
      Repo.query!("UPDATE #{@deliveries} SET response_snippet = '[captured] receiver text'")

      for table <- [@attempts, @deliveries] do
        Repo.query!(
          "CREATE TRIGGER expiry_abort BEFORE UPDATE ON #{table} BEGIN SELECT RAISE(ABORT, 'kept'); END"
        )

        assert {:error, error} = expire(3_600)
        assert is_exception(error)
        Repo.query!("DROP TRIGGER expiry_abort")
      end

      # The attempt was cleared by the call that stopped at the delivery.
      assert expire(3_600) == {:ok, %{attempts: 0, deliveries: 1}}
      assert [%{response_snippet: nil}] = attempts_for(row)

      Repo.query!("ALTER TABLE #{@endpoints} RENAME TO hidden_endpoints")
      assert {:error, %Ash.Error.Unknown{}} = expire(3_600)
      Repo.query!("ALTER TABLE hidden_endpoints RENAME TO #{@endpoints}")

      assert {:error, %Spark.Options.ValidationError{key: :attempts}} =
               ResponseCapture.expire(Delivery, endpoints: Endpoint)

      assert {:error, %AshHooks.Errors.Unknown.UnknownError{}} =
               ResponseCapture.expire(NoTimestampsDelivery,
                 endpoints: Endpoint,
                 attempts: Attempt
               )
    end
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

  @tag release_fix: 6
  test "release prune rolls back deliveries when deleting history fails" do
    endpoint = endpoint!()
    row = pending_row!(endpoint, "release-prune-history")

    Repo.query!(
      "UPDATE #{@deliveries} SET status = 'dead_letter', inserted_at = '2020-01-01T00:00:00Z' WHERE id = ?",
      [row.id]
    )

    Repo.query!(
      "INSERT INTO #{@attempts} (id, delivery_pk, endpoint_id, event_uuid, event_type, attempt, outcome, attempted_at) VALUES (?, ?, ?, ?, 'order_paid', 1, 'dead_letter', datetime('now'))",
      [Ash.UUID.generate(), Jason.encode!(%{"id" => row.id}), endpoint.id, row.event_uuid]
    )

    Repo.query!(
      "CREATE TRIGGER release_history_abort BEFORE DELETE ON #{@attempts} BEGIN SELECT RAISE(ABORT, 'history retained'); END"
    )

    on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS release_history_abort") end)

    assert {:error, _} =
             DeliveryRuntime.prune(Delivery, attempts: Attempt, older_than: DateTime.utc_now())

    assert Ash.get!(Delivery, row.id, authorize?: false).id == row.id
    assert length(attempts_for(row)) == 1
  end

  @tag release_fix: 7
  @tag :real_receiver
  test "release HTTP 410 history retains real duration and signing reference" do
    session = RealReceiver.open!(status: 410, delay: 1, body: "gone")
    on_exit(fn -> RealReceiver.close!(session) end)

    endpoint =
      Ash.create!(
        Endpoint,
        %{url: RealReceiver.url(session), secret_ref: "hist-main"},
        authorize?: false
      )

    row = pending_row!(endpoint, "release-real-410")
    assert :ok = run!(endpoint, row)
    assert Ash.get!(Delivery, row.id, authorize?: false).response_status == 410
    [attempt] = attempts_for(row)
    assert is_integer(attempt.latency_ms) and attempt.latency_ms >= 1_000
    assert attempt.signing_key_ref == "hist-main"
  end

  @tag release_fix: 7
  test "release finalization of a disable stored before attempt history keeps the stored summary" do
    # a :disable_pending row written before 3.1.0: its snapshot carries no
    # attempt history, and its endpoint has since been deleted
    endpoint = endpoint!()
    row = pending_row!(endpoint, "release-legacy-disable")

    Repo.query!(
      "UPDATE #{@deliveries} SET status = 'disable_pending', attempts = 1, response_status = 410, response_snippet = ?, endpoint_snapshot = ? WHERE id = ?",
      [
        "410 json token=application/json",
        Jason.encode!(%{"endpoint_pk" => %{"id" => Ash.UUID.generate()}}),
        row.id
      ]
    )

    assert :ok = run!(endpoint, row)

    final = Ash.get!(Delivery, row.id, authorize?: false)
    assert final.status == :dead_letter
    assert final.last_error == "gone_410_endpoint_gone"

    [attempt] = attempts_for(row)
    assert attempt.reason == "gone_410_endpoint_gone"
    assert attempt.response_status == 410
    assert attempt.response_snippet == "410 json token=application/json"
    assert {attempt.latency_ms, attempt.signing_key_ref} == {nil, nil}
  end

  @tag release_fix: 6
  test "release prune with history finishes on the empty batch after a full one" do
    endpoint = receiver_endpoint!(1)
    row = pending_row!(endpoint, "release-prune-full-batch")
    assert :ok = run!(endpoint, row)

    Repo.query!(
      "UPDATE #{@deliveries} SET inserted_at = '2020-01-01T00:00:00Z' WHERE id = ?",
      [row.id]
    )

    assert {:ok, 1} =
             DeliveryRuntime.prune(Delivery,
               attempts: Attempt,
               older_than: DateTime.utc_now(),
               batch_size: 1
             )

    assert Ash.read!(Delivery, authorize?: false) == []
    assert attempts_for(row) == []
  end
end
