# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.SignedTimestampTest.HeaderProvider do
  @moduledoc false
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-signature"},
      signed_input: [:timestamp, ".", :body],
      timestamp: {:header, "x-sent-at"},
      timestamp_unit: :milliseconds,
      signed_timestamp: {:timestamp, 120, 20, 3}
    ]
end

defmodule AshHooks.SignedTimestampTest.CustomProvider do
  @moduledoc false
  use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

  alias AshHooks.Provider.SignedTimestamp

  @impl true
  def signed_timestamp_coverage, do: {:body, :unix_epoch, 120, 20, 0}

  @impl true
  def verify_signature(body, ctx, key) do
    with :ok <- super(body, ctx, key) do
      case ctx.json_decoder.(body) do
        {:ok, %{"sent_at" => time}} ->
          {:ok, %SignedTimestamp{unix_ms: time, facts: %{"covered" => true}}}

        _ ->
          :ok
      end
    end
  end
end

defmodule AshHooks.SignedTimestampTest.Cases do
  @moduledoc false

  defmacro __using__(opts) do
    layer = Keyword.fetch!(opts, :layer)
    repo = Keyword.fetch!(opts, :repo)
    table = Keyword.fetch!(opts, :table)
    domain = Module.concat(__CALLER__.module, Domain)

    {data_layer, types, tags} =
      if layer == :sqlite do
        {AshSqlite.DataLayer, {"TEXT", "TEXT", "TEXT"}, nil}
      else
        {AshPostgres.DataLayer, {"UUID", "JSONB", "TIMESTAMP(6)"},
         quote(do: @moduletag(:postgres))}
      end

    storage =
      {layer, [],
       [
         [
           do:
             quote do
               repo(unquote(repo))
               table(unquote(table))
             end
         ]
       ]}

    quote do
      use ExUnit.Case, async: false
      unquote(tags)

      alias AshHooks.Errors.Invalid.{InvalidSignature, StaleTimestamp}
      alias AshHooks.Ingress
      alias AshHooks.Provider.{Scheme, SignedTimestamp}
      alias AshHooks.SignedTimestampTest.{CustomProvider, HeaderProvider}
      alias AshHooks.Test.SignedBodyProvider
      alias unquote(repo), as: Repo

      @table unquote(table)
      @policy {:signed_timestamp, 30, 15, 48}

      defmodule Domain do
        use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

        resources do
          allow_unregistered? true
        end
      end

      defmodule Ledger do
        use Ash.Resource,
          domain: unquote(domain),
          data_layer: unquote(data_layer),
          extensions: [AshHooks, AshHooks.InboundDelivery]

        unquote(storage)

        attributes do
          create_timestamp :inserted_at, writable?: true
          update_timestamp :updated_at
        end

        actions do
          defaults([:read, update: [:inserted_at]])
        end

        inbound_delivery do
          record_verified_facts :on
          json_decoder {unquote(__MODULE__), :decode, []}
        end

        webhooks do
          inbound :body do
            provider SignedBodyProvider
            secret {unquote(__MODULE__), :key, []}
            replay_protection {:signed_timestamp, 30, 15, 48}
          end

          inbound :header do
            provider HeaderProvider
            secret {unquote(__MODULE__), :key, []}
            replay_protection {:signed_timestamp, 30, 15, 48}
          end

          inbound :legacy do
            provider HeaderProvider
            secret {unquote(__MODULE__), :key, []}
            replay_window_seconds 1
          end

          inbound :short do
            provider CustomProvider
            secret {unquote(__MODULE__), :key, []}
            replay_protection {:signed_timestamp, 3, 0, 3}
            paused {unquote(__MODULE__), :paused?, []}
          end
        end
      end

      setup_all do
        {id, json, timestamp} = unquote(Macro.escape(types))

        Repo.query!("""
        CREATE TABLE #{@table} (
          id #{id} PRIMARY KEY NOT NULL,
          provider TEXT NOT NULL, external_event_id TEXT NOT NULL, external_event_type TEXT,
          payload #{json} NOT NULL, payload_digest TEXT NOT NULL, verified_facts #{json},
          status TEXT NOT NULL, fencing_token INTEGER NOT NULL, lease_expires_at #{timestamp},
          error_class TEXT, attempts INTEGER NOT NULL,
          inserted_at #{timestamp} NOT NULL, updated_at #{timestamp} NOT NULL
        )
        """)

        Repo.query!("""
        CREATE UNIQUE INDEX #{@table}_unique_ingest_index ON #{@table} (provider, external_event_id)
        """)

        on_exit(fn -> Repo.query!("DROP TABLE #{@table}") end)
        :ok
      end

      setup do
        Repo.query!("DELETE FROM #{@table}")
        :ok
      end

      unquote(entry_point_cases())
      unquote(retention_cases())
      unquote(compatibility_cases())
      unquote(helpers())

      if Code.ensure_loaded?(Plug.Test), do: unquote(plug_cases())
    end
  end

  defp entry_point_cases do
    quote do
      test "reap drives a signed receipt stranded before claim after expiry and pause" do
        owner = self()
        handler = {__MODULE__, make_ref()}

        :ok =
          :telemetry.attach(
            handler,
            [:ash_hooks, :ingress, :dedup],
            fn _, _, %{source: :short, outcome: :created}, sink ->
              send(sink, {:signed_receipt_committed, self()})

              receive do
                :resume -> :ok
              end
            end,
            owner
          )

        on_exit(fn -> :telemetry.detach(handler) end)

        sent_at = now_ms()
        bytes = body(sent_at)
        headers = signed_body(bytes)
        ingress = Task.async(fn -> ingest(:short, bytes, headers) end)
        assert_receive {:signed_receipt_committed, pid}, 2_000
        assert pid == ingress.pid
        assert [%{id: id, status: :received, attempts: 0} = row] = Ash.read!(Ledger)
        assert {:ok, 0} = Ingress.reap(Ledger)
        assert %{status: :received, attempts: 0} = Ash.get!(Ledger, id)
        assert Task.shutdown(ingress, :brutal_kill) == nil
        :telemetry.detach(handler)

        Ash.update!(row, %{inserted_at: DateTime.add(DateTime.utc_now(), -60)}, action: :update)
        Process.sleep(max(0, sent_at + 3_001 - now_ms()))
        assert {:error, %StaleTimestamp{}} = ingest(:short, bytes, headers)
        Process.put({unquote(__MODULE__), :paused}, true)
        assert {:error, :source_paused} = ingest(:short, bytes, headers)

        assert {:ok, 1} = Ingress.reap(Ledger)
        assert [%{id: ^id, status: :processed, attempts: 1}] = Ash.read!(Ledger)
      end

      test "authenticate before returning stale through direct ingress" do
        expired = body(now_ms() - 31_000)
        forged = body(now_ms() - 32_000)
        headers = signed_body(expired)

        for {bytes, error} <- [{forged, InvalidSignature}, {expired, StaleTimestamp}] do
          assert {:error, %{__struct__: ^error}} = ingest(:body, bytes, headers)
        end

        assert Ash.read!(Ledger) == []
        refute_received {:signed_body_handled, _}
      end

      test "future skew is inclusive and an oldest valid retry keeps its receipt" do
        now = now_ms()
        assert SignedTimestamp.fresh?(now + 15_000, now, @policy)
        refute SignedTimestamp.fresh?(now + 15_001, now, @policy)
        assert SignedTimestamp.fresh?(now - 30_000, now, @policy)
        refute SignedTimestamp.fresh?(now - 30_001, now, @policy)

        future = body(now + 10_000)
        assert {:ok, :created, _} = ingest(:body, future, signed_body(future))
        assert_received {:signed_body_handled, _}

        oldest = body(now_ms() - 27_000)
        headers = signed_body(oldest)
        assert {:ok, :created, row} = ingest(:body, oldest, headers)
        assert_received {:signed_body_handled, _}
        assert {:ok, 0} = Ingress.prune(Ledger, older_than: future_cutoff())
        assert {:ok, :duplicate, duplicate} = ingest(:body, oldest, headers)
        assert duplicate.id == row.id
        refute_received {:signed_body_handled, _}

        too_far = body(now_ms() + 20_000)
        assert {:error, %StaleTimestamp{}} = ingest(:body, too_far, signed_body(too_far))
      end

      test "a custom verifier must project a bounded Unix millisecond integer" do
        for bytes <- ["{}", body("not an integer"), body(-1), body(253_402_300_800_000)] do
          assert {:error, %InvalidSignature{}} = ingest(:short, bytes, signed_body(bytes))
        end

        assert {:error, :protected_admission_required} =
                 Ingress.ingest_delivery(Ledger, %{name: "short"})

        assert {:error, :protected_admission_required} =
                 Ingress.plan_legacy_identity_adoption(Ledger, :short)

        assert Ash.read!(Ledger) == []
      end
    end
  end

  defp retention_cases do
    quote do
      test "direct prune preserves a signed receipt until its retention interval passes" do
        bytes = body(now_ms())

        assert {:ok, :created, %{status: :processed} = row} =
                 ingest(:body, bytes, signed_body(bytes))

        assert {:error, _} = Ash.destroy(row, action: :prune)
        assert Ash.get!(Ledger, row.id).status == :processed

        old =
          Ash.update!(row, %{inserted_at: DateTime.add(DateTime.utc_now(), -60)}, action: :update)

        assert :ok = Ash.destroy(old, action: :prune)
        assert Ash.read!(Ledger) == []
      end

      test "prune retains the exact cutoff and caps future cutoffs only for signed routes" do
        bytes = body(now_ms())
        assert {:ok, :created, row} = ingest(:body, bytes, signed_body(bytes))
        assert {:ok, :created, _} = ingest(:legacy, "{}", signed_header("{}", now_ms()))
        assert {:ok, 1} = Ingress.prune(Ledger, older_than: future_cutoff())
        assert [%{id: id}] = Ash.read!(Ledger)
        assert id == row.id

        # Set an old first-insertion time on the real ledger so the caller's
        # exact cutoff, including its microseconds, is the tighter constraint.
        inserted = DateTime.add(DateTime.utc_now(), -60)
        row = Ash.update!(row, %{inserted_at: inserted}, action: :update)

        assert {:ok, 0} = Ingress.prune(Ledger, older_than: row.inserted_at)

        assert {:ok, 1} =
                 Ingress.prune(Ledger, older_than: DateTime.add(row.inserted_at, 1, :microsecond))
      end

      test "a signed replay remains expired after its terminal receipt can be purged" do
        bytes = body(now_ms())
        headers = signed_body(bytes)

        assert {:ok, :created, %{verified_facts: %{"covered" => true}} = row} =
                 ingest(:short, bytes, headers)

        handler = {__MODULE__, make_ref()}

        :ok =
          :telemetry.attach(handler, [:ash_hooks, :ingress, :verify], &__MODULE__.gate/4, self())

        on_exit(fn -> :telemetry.detach(handler) end)

        replay = Task.async(fn -> ingest(:short, bytes, headers) end)
        assert_receive {:before_persist, pid}, 2_000
        assert pid == replay.pid

        retain_until = DateTime.to_unix(row.inserted_at, :millisecond) + 3_000
        Process.sleep(max(0, retain_until - now_ms()) + 2)

        assert {:ok, 1} = Ingress.prune(Ledger, older_than: future_cutoff())
        send(replay.pid, :persist)
        assert {:error, %StaleTimestamp{}} = Task.await(replay)
        assert {:error, %StaleTimestamp{}} = ingest(:short, bytes, headers)
        assert Ash.read!(Ledger) == []
      end

      def gate(_event, _measurements, %{source: :short, outcome: :ok}, parent) do
        send(parent, {:before_persist, self()})

        receive do
          :persist -> :ok
        after
          10_000 -> raise "timed out waiting to resume receipt admission"
        end
      end

      def gate(_event, _measurements, _metadata, _parent), do: :ok
    end
  end

  defp compatibility_cases do
    quote do
      test "protected headers keep their millisecond precision and legacy windows stay in force" do
        time = now_ms() + 10_000
        headers = signed_header("{}", time)
        assert {:ok, :created, _} = ingest(:header, "{}", headers)
        assert {:error, %StaleTimestamp{}} = ingest(:legacy, "{}", headers)
        assert_received {:decoded, "{}"}
        refute_received {:decoded, "{}"}

        ctx = %{headers: Map.new(headers), signed_timestamp?: true}

        assert {:ok, %SignedTimestamp{unix_ms: ^time}} =
                 HeaderProvider.verify_signature("{}", ctx, unquote(__MODULE__).key_bytes())
      end

      test "a covered structured header projects seconds and rejects malformed time" do
        opts = [
          algorithm: :hmac_sha256,
          signature: {:structured_header, "x-sig", signature_key: "sig"},
          signed_input: [:timestamp, ".", :body],
          timestamp: {:signature_field, "t"},
          signed_timestamp: {:timestamp, 120, 20, 3}
        ]

        for {time, result} <- [
              {"1700000000", {:ok, %SignedTimestamp{unix_ms: 1_700_000_000_000}}},
              {"+1700000000", {:error, :invalid_signature}},
              {"1700000000000000", {:error, :invalid_signature}}
            ] do
          ctx = %{
            signed_timestamp?: true,
            headers: %{"x-sig" => "t=#{time},sig=#{signature(time <> ".{}")}"}
          }

          assert Scheme.verify("{}", ctx, unquote(__MODULE__).key_bytes(), opts) ==
                   result
        end
      end

      test "body timestamp extraction uses the ledger decoder only after authentication" do
        bytes = body(now_ms())
        forged = body(now_ms() - 31_000)
        assert {:error, %InvalidSignature{}} = ingest(:body, forged, signed_body(bytes))
        refute_received {:decoded, _}

        assert {:error, %InvalidSignature{}} = ingest(:body, "{}", signed_body("{}"))
        assert_received {:decoded, "{}"}
        refute_received {:decoded, _}

        assert {:ok, :created, _} = ingest(:body, bytes, signed_body(bytes))
        assert_received {:decoded, ^bytes}
        assert_received {:decoded, ^bytes}
        refute_received {:decoded, _}
      end
    end
  end

  defp plug_cases do
    quote do
      test "the Plug authenticates before returning stale" do
        expired = body(now_ms() - 31_000)
        forged = body(now_ms() - 32_000)
        headers = signed_body(expired)

        for {bytes, error} <- [{forged, InvalidSignature}, {expired, StaleTimestamp}] do
          assert plug(:body, bytes, headers).status == 400
          assert_received {:response, {:error, %{__struct__: ^error}}}
        end

        assert Ash.read!(Ledger) == []
        refute_received {:signed_body_handled, _}
      end

      test "the Plug admits future skew once and answers a valid retry as a duplicate" do
        future = body(now_ms() + 10_000)
        headers = signed_body(future)
        assert plug(:body, future, headers).status == 200
        assert_received {:response, {:ok, :created, row}}
        assert_received {:signed_body_handled, _}

        assert plug(:body, future, headers).status == 200
        assert_received {:response, {:ok, :duplicate, duplicate}}
        assert duplicate.id == row.id
        refute_received {:signed_body_handled, _}
      end

      def respond(outcome) do
        send(self(), {:response, outcome})
        :default
      end

      defp plug(name, bytes, headers) do
        options =
          AshHooks.Plug.init(resource: Ledger, source: name, respond: {__MODULE__, :respond, []})

        headers
        |> Enum.reduce(Plug.Test.conn("POST", "/hooks", bytes), fn {name, value}, conn ->
          Plug.Conn.put_req_header(conn, name, value)
        end)
        |> AshHooks.Plug.call(options)
      end
    end
  end

  defp helpers do
    quote do
      defp ingest(name, bytes, headers),
        do: Ingress.ingest(Ledger, name, bytes, %{headers: headers, now_ms: 0})

      defp body(time), do: Jason.encode!(%{"sent_at" => time})
      defp now_ms, do: System.system_time(:millisecond)
      defp future_cutoff, do: DateTime.add(DateTime.utc_now(), 3_600)

      defp signed_body(bytes), do: [{"x-signature", signature(bytes)}]

      defp signed_header(bytes, time) do
        text = Integer.to_string(time)
        [{"x-signature", signature(text <> "." <> bytes)}, {"x-sent-at", text}]
      end

      defp signature(input),
        do:
          :hmac
          |> :crypto.mac(:sha256, unquote(__MODULE__).key_bytes(), input)
          |> Base.encode16(case: :lower)
    end
  end

  def key, do: {:ok, key_bytes()}
  def key_bytes, do: :crypto.hash(:sha256, "signed-timestamp-case")
  def paused?, do: Process.get({__MODULE__, :paused}, false)

  def decode(bytes) do
    send(self(), {:decoded, bytes})
    Jason.decode(bytes)
  end
end

defmodule AshHooks.SignedTimestampTest do
  use AshHooks.SignedTimestampTest.Cases,
    layer: :sqlite,
    repo: AshHooks.Test.Repo,
    table: "signed_timestamp_test"
end

defmodule AshHooks.SignedTimestampPostgresTest do
  use AshHooks.SignedTimestampTest.Cases,
    layer: :postgres,
    repo: AshHooks.TestPostgres.Repo,
    table: "signed_timestamp_pg_test"
end
