# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.IngressTest do
  @moduledoc """
  The fenced ingress machine on a REAL sqlite unique index (probe
  2026-08-21: this is the substrate that actually enforces identity
  uniqueness and conditional-update atomicity). Covers the sync pipeline,
  the fail-closed floors, and the ACCEPT tripwires: crash windows re-drive
  (never a no-op), the stale owner cannot mark, and concurrent identical
  deliveries process exactly once.
  """

  defmodule RaisingProvider do
    use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]
    @impl true
    def handle_event(_, %{"kind" => "raise"}), do: raise("handler failure")
    def handle_event(_, %{"kind" => "exit"}), do: exit(:handler_failure)
    def handle_event(_, %{"kind" => "throw"}), do: throw(:handler_failure)
  end

  defmodule ParseCrashProvider do
    use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]
    @impl true
    def parse_event_type(%{"kind" => "raise"}), do: raise("parse failure")
    def parse_event_type(%{"kind" => "exit"}), do: exit(:parse_failure)
    def parse_event_type(%{"kind" => "throw"}), do: throw(:parse_failure)
    @impl true
    def handle_event(type, payload),
      do: {:ok, %AshHooks.Provider.Event{type: type, payload: payload}}
  end

  defmodule ResultProvider do
    alias AshHooks.Test.Repo

    use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

    @impl true
    def parse_event_type(%{"parse" => result}) do
      case result do
        "unknown" -> {:error, :unknown_event_type}
        "malformed" -> {:error, :malformed_payload}
        "bare" -> :ok
        "error" -> {:error, :unexpected}
        "type" -> {:ok, "unexpected"}
        "retry" -> {:error, :retry, :unexpected}
        "nil" -> nil
      end
    end

    def parse_event_type(_), do: {:ok, :webhook}

    @impl true
    def handle_event(type, %{"result" => "struct"} = payload),
      do: {:ok, %AshHooks.Provider.Event{type: type, payload: payload}}

    def handle_event(_, %{"result" => "permanent"}), do: {:error, :permanent, :rejected}
    def handle_event(_, %{"result" => "retry"}), do: {:error, :retry, :try_again}
    def handle_event(_, %{"result" => "raise"}), do: raise("handler failed")
    def handle_event(_, %{"result" => "exit"}), do: exit(:handler_failed)
    def handle_event(_, %{"result" => "throw"}), do: throw(:handler_failed)
    def handle_event(_, %{"result" => "bare"}), do: :ok
    def handle_event(_, %{"result" => "error"}), do: {:error, :rejected}
    def handle_event(type, %{"result" => "map"}), do: {:ok, %{type: type}}
    def handle_event(_, %{"result" => "ok_nil"}), do: {:ok, nil}
    def handle_event(_, %{"result" => "tuple"}), do: {:unexpected, :result}
    def handle_event(_, %{"result" => "nil"}), do: nil

    def handle_event(_, %{"result" => "stale"}) do
      Repo.query!(
        "UPDATE ingress_test_ledgers SET fencing_token = fencing_token + 1 WHERE provider = 'results'"
      )

      :ok
    end
  end

  # A per-connection provider gets the current key from the request context.
  defmodule PerConnectionProvider do
    @moduledoc false
    @behaviour AshHooks.Provider
    alias AshHooks.Provider

    @impl Provider
    def webhook_secret_scope, do: :per_connection

    @impl Provider
    def webhook_signing_secret(%{secret: secret}) when is_binary(secret) and secret != "",
      do: {:ok, secret}

    def webhook_signing_secret(_other), do: {:error, :no_webhook_secret}

    @impl Provider
    def verify_signature(raw_body, ctx, secret),
      do: Provider.default_verify_signature(raw_body, ctx.signature, secret, :hmac_sha256)

    @impl Provider
    defdelegate parse_event_type(payload), to: AshHooks.CountingProvider

    @impl Provider
    defdelegate handle_event(type, payload), to: AshHooks.CountingProvider
  end

  defmodule Ledger do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.IngressTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks, AshHooks.InboundDelivery]

    sqlite do
      table("ingress_test_ledgers")
      repo(AshHooks.Test.Repo)
    end

    inbound_delivery do
      scope_identity([:account_id])
    end

    attributes do
      attribute(:account_id, :string, allow_nil?: false, constraints: [max_length: 16])
    end

    actions do
      defaults([:read])
    end

    webhooks do
      inbound :results do
        provider(AshHooks.IngressTest.ResultProvider)
        secret {AshHooks.IngressTest, :secret, []}
      end

      inbound :raising do
        provider(AshHooks.IngressTest.RaisingProvider)
        secret {AshHooks.IngressTest, :secret, []}
      end

      inbound :parse_crash do
        provider(AshHooks.IngressTest.ParseCrashProvider)
        secret {AshHooks.IngressTest, :secret, []}
      end

      inbound :counter do
        provider(AshHooks.CountingProvider)
        secret {AshHooks.IngressTest, :secret, []}
        event_id(&__MODULE__.event_id/1)
      end

      inbound :hashback do
        provider(AshHooks.CountingProvider)
        secret {AshHooks.IngressTest, :secret, []}
      end

      inbound :secretless do
        provider(AshHooks.CountingProvider)
        secret {AshHooks.IngressTest, :no_secret, []}
      end

      # provider module is NOT resolvable at compile time — the verifier
      # skips it; the runtime backstop must still reject the window
      inbound :neverloaded do
        provider(AshHooks.Provider.Neverloaded)
        secret {AshHooks.IngressTest, :secret, []}
        replay_window_seconds(300)
      end

      inbound :appenv do
        provider(AshHooks.CountingProvider)
        secret {:app_env, [:ingress_app_env_test, :webhook_secret]}
      end

      inbound :badfun do
        provider(AshHooks.CountingProvider)
        secret fn -> {:error, :gone} end
      end

      inbound :perconn do
        provider(AshHooks.IngressTest.PerConnectionProvider)
        previous_secret {AshHooks.IngressTest, :secret, []}
      end
    end

    def event_id(%{"id" => id}) when is_binary(id), do: {:ok, id}
    def event_id(_payload), do: :error
  end

  # The host's own code on every update of its ledger: an atomic change whose
  # after_batch callback sees each updated row. Ash re-raises what it raises,
  # exits, or throws, so the reaper's per-row containment is what keeps one
  # failing row from stopping the sweep.
  defmodule HostHook do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context), do: changeset

    @impl true
    def atomic(changeset, _opts, _context), do: {:ok, changeset}

    @impl true
    def after_batch(changesets_and_records, _opts, _context) do
      Enum.map(changesets_and_records, fn {_changeset, record} -> run(record) end)
    end

    defp run(%{account_id: "raise"}), do: raise("host hook failure")
    defp run(%{account_id: "exit"}), do: exit(:host_hook_failure)
    defp run(%{account_id: "throw"}), do: throw(:host_hook_failure)
    defp run(record), do: {:ok, record}
  end

  defmodule HookedLedger do
    @moduledoc false
    use Ash.Resource,
      domain: AshHooks.IngressTest.Domain,
      data_layer: AshSqlite.DataLayer,
      extensions: [AshHooks, AshHooks.InboundDelivery]

    sqlite do
      table("ingress_test_hooked_ledgers")
      repo(AshHooks.Test.Repo)
    end

    inbound_delivery do
      scope_identity([:account_id])
    end

    attributes do
      attribute(:account_id, :string, allow_nil?: false, constraints: [max_length: 16])
    end

    actions do
      defaults([:read])
    end

    changes do
      change(AshHooks.IngressTest.HostHook, on: [:update])
    end

    webhooks do
      inbound :counter do
        provider(AshHooks.CountingProvider)
        secret {AshHooks.IngressTest, :secret, []}
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

    resources do
      resource(AshHooks.IngressTest.Ledger)
      resource(AshHooks.IngressTest.HookedLedger)
    end
  end

  use ExUnit.Case, async: false

  alias AshHooks.CountingProvider
  alias AshHooks.Errors.Invalid
  alias AshHooks.Errors.Invalid.NoWebhookSecret
  alias AshHooks.Ingress
  alias AshHooks.Test.Repo

  @table "ingress_test_ledgers"
  @hooked_table "ingress_test_hooked_ledgers"
  @secret "test-secret"
  @connection_key "current-connection-key"

  setup_all do
    for table <- [@table, @hooked_table], do: create_ledger_table(table)

    on_exit(fn ->
      for table <- [@table, @hooked_table], do: Repo.query!("DROP TABLE IF EXISTS #{table}")
    end)

    :ok
  end

  defp create_ledger_table(table) do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{table} (
      id TEXT PRIMARY KEY,
      provider TEXT NOT NULL,
      external_event_id TEXT NOT NULL,
      external_event_type TEXT,
      payload TEXT NOT NULL,
      payload_digest TEXT NOT NULL,
      status TEXT NOT NULL,
      fencing_token INTEGER NOT NULL DEFAULT 0,
      lease_expires_at TEXT,
      error_class TEXT,
      attempts INTEGER NOT NULL DEFAULT 0,
      account_id TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{table}_unique_ingest_index ON #{table} (provider, external_event_id, account_id)"
    )
  end

  setup do
    for table <- [@table, @hooked_table], do: Repo.query!("DELETE FROM #{table}")
    CountingProvider.put_sink(self())
    CountingProvider.put_outcome(:ok)
    on_exit(&CountingProvider.cleanup/0)
    :ok
  end

  def secret, do: {:ok, @secret}
  def no_secret, do: {:error, :no_webhook_secret}

  defp sign(body, key \\ @secret),
    do: :crypto.mac(:hmac, :sha256, key, body) |> Base.encode16(case: :lower)

  # flip to a DIFFERENT char — replacing with a constant can no-op when the
  # original already equals it (first-char tamper trap).
  defp flip_first_char(<<first, rest::binary>>) do
    replacement = if first == ?f, do: ?0, else: ?f
    <<replacement, rest::binary>>
  end

  defp ctx(body, overrides \\ []) do
    Map.merge(
      %{
        signature: sign(body),
        headers: %{},
        scope: %{"account_id" => "acct-1"}
      },
      Map.new(overrides)
    )
  end

  defp body(id \\ "evt_1") do
    Jason.encode!(%{"id" => id, "type" => "counted", "n" => 1})
  end

  defp rows(provider \\ :counter) do
    require Ash.Query

    Ash.Query.filter(Ledger, provider == ^provider)
    |> Ash.read!(authorize?: false)
  end

  defp expire_lease(external_event_id) do
    past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)

    Repo.query!(
      "UPDATE #{@table} SET lease_expires_at = ? WHERE external_event_id = ?",
      [DateTime.to_iso8601(past), external_event_id]
    )
  end

  defp stranded_received_row(id \\ "evt_strand") do
    # The post-ingest, pre-claim crash state: a persisted :received row no
    # process is driving.
    raw = body(id)

    {:ok, row} =
      Ash.create(
        Ledger,
        %{
          id: Ash.UUID.generate(),
          provider: :counter,
          external_event_id: id,
          external_event_type: "counted",
          payload: Jason.decode!(raw),
          payload_digest: :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower),
          account_id: "acct-1"
        },
        action: :ingest,
        authorize?: false
      )

    row
  end

  describe "handler result contract" do
    setup do
      owner = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:ash_hooks, :ingress, :failure],
        fn _, measurements, metadata, _ ->
          send(owner, {:ingress_failure, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    for {result, status, error_class} <- [
          {"struct", :processed, nil},
          {"permanent", :failed_permanent, "rejected"},
          {"retry", :failed_retryable, "try_again"},
          {"raise", :failed_retryable, "handler_crashed"},
          {"exit", :failed_retryable, "handler_crashed"},
          {"throw", :failed_retryable, "handler_crashed"},
          {"bare", :failed_retryable, "invalid_handler_result"},
          {"error", :failed_retryable, "invalid_handler_result"},
          {"map", :processed, nil},
          {"ok_nil", :processed, nil},
          {"tuple", :failed_retryable, "invalid_handler_result"},
          {"nil", :failed_retryable, "invalid_handler_result"}
        ] do
      test "records #{result} under the claim fence" do
        raw = Jason.encode!(%{"result" => unquote(result)})

        assert {:ok, :created, row} =
                 Ingress.ingest(
                   Ledger,
                   :results,
                   raw,
                   ctx(raw, headers: %{"x-signature" => sign(raw)})
                 )

        assert row.status == unquote(status)
        assert row.error_class == unquote(error_class)
        assert row.fencing_token == 1
        assert row.attempts == 1
        assert [stored] = rows(:results)
        assert stored == row

        if unquote(error_class) do
          assert_receive {:ingress_failure, %{count: 1},
                          %{
                            source: :results,
                            error_class: unquote(error_class),
                            permanent?: unquote(status == :failed_permanent)
                          }}
        else
          refute_received {:ingress_failure, _, _}
        end
      end
    end

    for {result, status, error_class} <- [
          {"unknown", :failed_permanent, "unknown_event_type"},
          {"malformed", :failed_permanent, "malformed_payload"},
          {"bare", :failed_retryable, "invalid_handler_result"},
          {"error", :failed_retryable, "invalid_handler_result"},
          {"type", :failed_retryable, "invalid_handler_result"},
          {"retry", :failed_retryable, "invalid_handler_result"},
          {"nil", :failed_retryable, "invalid_handler_result"}
        ] do
      test "records the parser's #{result} result" do
        raw = Jason.encode!(%{"parse" => unquote(result), "result" => "struct"})

        assert {:ok, :created, row} =
                 Ingress.ingest(
                   Ledger,
                   :results,
                   raw,
                   ctx(raw, headers: %{"x-signature" => sign(raw)})
                 )

        assert row.status == unquote(status)
        assert row.error_class == unquote(error_class)
        assert row.fencing_token == 1
        assert [stored] = rows(:results)
        assert stored == row

        assert_receive {:ingress_failure, %{count: 1},
                        %{
                          error_class: unquote(error_class),
                          permanent?: unquote(status == :failed_permanent)
                        }}
      end
    end

    test "a stale handler reloads without recording or emitting a failure" do
      raw = Jason.encode!(%{"result" => "stale"})

      assert {:ok, :created, row} =
               Ingress.ingest(
                 Ledger,
                 :results,
                 raw,
                 ctx(raw, headers: %{"x-signature" => sign(raw)})
               )

      assert row.status == :claimed
      assert row.fencing_token == 2
      assert row.error_class == nil
      refute_received {:ingress_failure, _, _}
    end
  end

  describe "sync pipeline" do
    test "a verified delivery is persisted, claimed, handled, and marked processed" do
      raw = body()

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :processed
      assert delivery.external_event_id == "evt_1"
      assert delivery.external_event_type == "counted"
      assert delivery.payload == %{"id" => "evt_1", "type" => "counted", "n" => 1}
      assert delivery.payload_digest == :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
      assert delivery.fencing_token == 1
      assert delivery.attempts == 1
      assert is_nil(delivery.error_class)

      assert_receive {:handled, :counted, _}
      refute_received {:handled, _, _}

      assert [%{status: :processed}] = rows()
    end

    test "a redelivery of a processed event is a no-op duplicate" do
      raw = body()

      assert {:ok, :created, _} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert {:ok, :duplicate, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :processed
      assert_receive {:handled, :counted, _}
      refute_received {:handled, _, _}

      assert [%{attempts: 1}] = rows()
    end

    test "an invalid signature fails closed with no ledger write" do
      raw = body()

      assert {:error, %Invalid.InvalidSignature{}} =
               Ingress.ingest(
                 Ledger,
                 :counter,
                 raw,
                 ctx(raw, signature: flip_first_char(sign(raw)))
               )

      assert rows() == []
      refute_received {:handled, _, _}
    end

    test "a missing secret fails closed with no ledger write and no verification" do
      raw = body()

      assert {:error, %Invalid.NoWebhookSecret{}} =
               Ingress.ingest(Ledger, :secretless, raw, ctx(raw))

      assert rows(:secretless) == []
      refute_received {:handled, _, _}
    end

    test "a missing signature header fails closed as a tuple, never a crash" do
      raw = body("evt_nosig")

      assert {:error, %Invalid.InvalidSignature{}} =
               Ingress.ingest(Ledger, :counter, raw, ctx(raw, %{signature: nil}))

      assert rows() == []
      refute_received {:handled, _, _}
    end

    test "a missing raw body never runs" do
      assert {:error, %Invalid.MalformedPayload{}} =
               Ingress.ingest(Ledger, :counter, nil, ctx("whatever"))

      assert rows() == []
      refute_received {:handled, _, _}
    end

    test "a non-JSON body is recorded as permanently malformed, never handled" do
      raw = "not json at all"

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :failed_permanent
      assert delivery.error_class == "malformed_payload"
      assert delivery.payload == %{}
      refute_received {:handled, _, _}
    end

    test "an unknown event type is recorded as permanently unknown, never handled" do
      raw = Jason.encode!(%{"id" => "evt_unknown", "type" => "never_a_real_atom_x7q"})

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :failed_permanent
      assert delivery.error_class == "unknown_event_type"
      refute_received {:handled, _, _}
    end

    test "a retryable handler failure is recorded and re-driven by redelivery" do
      CountingProvider.put_outcome({:error, :retry, "boom"})
      raw = body("evt_retry")

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert delivery.status == :failed_retryable
      assert delivery.error_class =~ "boom"

      assert_receive {:handled, :counted, _}
      CountingProvider.put_outcome(:ok)

      assert {:ok, :duplicate, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert delivery.status == :processed

      assert_receive {:handled, :counted, _}
      refute_received {:handled, _, _}
      assert [%{attempts: 2, status: :processed}] = rows()
    end

    # Delta-review regression: a handler may fail with an arbitrary binary
    # (provider-controlled bytes). Invalid UTF-8 passed straight through
    # the error-class bound; the :string write then rejected it, the
    # failure was never recorded, and the delivery stayed re-drivable.
    # It collapses to the [binary] placeholder now — the redaction floor's
    # own convention.
    test "an invalid-UTF-8 handler failure still records (collapses to [binary])" do
      CountingProvider.put_outcome({:error, :retry, <<0xFF, 0xFE, 0xFF>>})
      raw = body("evt_invalid_utf8")

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert delivery.status == :failed_retryable
      assert delivery.error_class == "[binary]"
    end

    test "a permanent handler failure is terminal for redelivery" do
      CountingProvider.put_outcome({:error, :permanent, "poison"})
      raw = body("evt_poison")

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert delivery.status == :failed_permanent
      assert delivery.error_class =~ "poison"

      assert_receive {:handled, :counted, _}
      CountingProvider.put_outcome(:ok)

      assert {:ok, :duplicate, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert delivery.status == :failed_permanent
      refute_received {:handled, _, _}
    end

    test "a provider without ids uses the deterministic content-hash identity" do
      raw = Jason.encode!(%{"type" => "counted", "blob" => :rand.uniform(999)})

      digest = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :hashback, raw, ctx(raw))
      assert delivery.external_event_id == digest

      assert {:ok, :duplicate, _} = Ingress.ingest(Ledger, :hashback, raw, ctx(raw))
      assert [%{external_event_id: ^digest}] = rows(:hashback)
    end
  end

  describe "cross-vendor review fixes" do
    test "scope data cannot overwrite ledger identity fields (unknown keys rejected)" do
      raw = body("evt_hijack")

      assert {:error, %Invalid.MalformedPayload{}} =
               Ingress.ingest(
                 Ledger,
                 :counter,
                 raw,
                 ctx(raw, %{scope: %{"provider" => :evil, "account_id" => "acct-1"}})
               )

      assert rows() == []
    end

    test "a byte-differing redelivery under the same identity drives the PERSISTED payload" do
      first_raw = Jason.encode!(%{"id" => "evt_diff", "type" => "counted", "n" => 1})

      assert {:ok, :created, _} = Ingress.ingest(Ledger, :counter, first_raw, ctx(first_raw))
      assert_receive {:handled, :counted, _}

      Repo.query!(
        "UPDATE " <>
          @table <>
          " SET status = 'received', fencing_token = 0, attempts = 0 WHERE external_event_id = 'evt_diff'"
      )

      second_raw = Jason.encode!(%{"id" => "evt_diff", "type" => "counted", "n" => 999})

      assert {:ok, :duplicate, delivery} =
               Ingress.ingest(Ledger, :counter, second_raw, ctx(second_raw))

      assert delivery.status == :processed
      assert delivery.payload["n"] == 1

      # the HANDLER saw the persisted payload, not the new bytes
      assert_receive {:handled, :counted, %{"n" => 1}}
      refute_received {:handled, _, _}
    end

    test "handler error classes are bounded: structures never dump their contents" do
      AshHooks.CountingProvider.put_outcome({:error, :retry, {:secret_ctx, "do-not-store"}})
      raw = body("evt_errclass")

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert delivery.error_class == "unclassified"

      AshHooks.CountingProvider.put_outcome({:error, :permanent, :poisoned})
      raw2 = body("evt_errclass_atom")

      assert {:ok, :created, delivery2} = Ingress.ingest(Ledger, :counter, raw2, ctx(raw2))
      assert delivery2.error_class == "poisoned"
    end

    test "a replay window on a timestamp-less provider is rejected at RUNTIME (verifier blind spot)" do
      defmodule Elixir.AshHooks.Provider.Neverloaded do
        use AshHooks.Provider,
          verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]
      end

      raw = body("evt_window")

      assert {:error, %AshHooks.Errors.Unknown.UnknownError{}} =
               Ingress.ingest(Ledger, :neverloaded, raw, ctx(raw))

      assert rows() == []
      refute_received {:handled, _, _}
    end

    test "an over-long extractor id falls back to its digest, not a permanent ingest error" do
      long_id = String.duplicate("x", 300)
      raw = Jason.encode!(%{"id" => long_id, "type" => "counted"})

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      expected = :crypto.hash(:sha256, long_id) |> Base.encode16(case: :lower)
      assert delivery.external_event_id == expected
    end
  end

  describe "crash windows (ACCEPT: kill between steps re-drives, never a no-op)" do
    test "a stranded :received row (crash after ingest, before claim) is re-driven" do
      stranded = stranded_received_row()

      refute_received {:handled, _, _}
      raw = body("evt_strand")

      assert {:ok, :duplicate, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :processed
      assert delivery.id == stranded.id
      assert_receive {:handled, :counted, _}
      refute_received {:handled, _, _}
      assert [%{status: :processed, attempts: 1}] = rows()
    end

    test "a stranded :claimed row with an unexpired lease is not double-driven" do
      stranded = stranded_received_row("evt_lease")
      {:ok, _token, _} = Ingress.claim_delivery(Ledger, stranded.id)

      raw = body("evt_lease")

      assert {:ok, :duplicate, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :claimed
      refute_received {:handled, _, _}
    end

    test "a stranded :claimed row whose lease EXPIRED is re-driven exactly once" do
      stranded = stranded_received_row("evt_expired")
      {:ok, _token, _} = Ingress.claim_delivery(Ledger, stranded.id)
      expire_lease("evt_expired")

      raw = body("evt_expired")

      assert {:ok, :duplicate, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :processed
      assert_receive {:handled, :counted, _}
      refute_received {:handled, _, _}
      assert [%{status: :processed, fencing_token: 2, attempts: 2}] = rows()
    end
  end

  describe "stale owner (ACCEPT: an expired-lease owner cannot mark)" do
    test "the prior token cannot mark, fail, or renew after a newer claim" do
      row = stranded_received_row("evt_fence")
      {:ok, token1, _} = Ingress.claim_delivery(Ledger, row.id)
      expire_lease("evt_fence")
      {:ok, token2, _} = Ingress.claim_delivery(Ledger, row.id)
      assert token2 > token1

      assert {:error, :stale_token} = Ingress.mark_processed(Ledger, row.id, token1)
      assert {:error, :stale_token} = Ingress.mark_failed(Ledger, row.id, token1, "late", false)
      assert {:error, :stale_token} = Ingress.renew(Ledger, row.id, token1)

      assert :ok = Ingress.mark_processed(Ledger, row.id, token2)
    end

    @tag :own_expiry
    test "the CURRENT token cannot mark once its own lease has expired" do
      row = stranded_received_row("evt_own_expiry")
      {:ok, token, _} = Ingress.claim_delivery(Ledger, row.id)
      expire_lease("evt_own_expiry")

      assert {:error, :stale_token} = Ingress.mark_processed(Ledger, row.id, token)
    end
  end

  describe "concurrent identical deliveries (ACCEPT: exactly one processes)" do
    @tag :concurrent_identical
    test "a true process race on the same delivery runs the handler once" do
      raw = body("evt_race")
      context = ctx(raw)
      parent = self()

      n = 4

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
                Ingress.ingest(Ledger, :counter, raw, context)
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

      created = Enum.count(results, &match?({:ok, :created, _}, &1))

      # Exactly one creator; every other racer is a clean duplicate or a
      # transient storage error (sqlite WAL can surface busy-lock errors to
      # losers under write contention — at-least-once semantics tolerate it;
      # the effect-once invariant below is what must hold unconditionally).
      assert created == 1

      assert Enum.all?(
               results,
               &(match?({:ok, :created, _}, &1) or match?({:ok, :duplicate, _}, &1) or
                   match?({:error, _}, &1))
             )

      assert_receive {:handled, :counted, _}

      # transient window, not settled state: wait for stragglers, then the
      # total must still be exactly one handler run
      Enum.each(1..(n - 1), fn _ ->
        receive do
          {:result, _} -> :ok
        after
          0 -> :ok
        end
      end)

      refute_received {:handled, _, _}

      assert [%{status: :processed, fencing_token: 1, attempts: 1}] = rows()
    end
  end

  describe "reaper" do
    test "reap scans a backlog in bounded pages of primary keys" do
      for index <- 1..105 do
        event_id = "evt_backlog_#{index}"
        row = stranded_received_row(event_id)
        assert {:ok, _, _} = Ingress.claim_delivery(Ledger, row.id)
        expire_lease(event_id)
      end

      handler = {__MODULE__, make_ref()}
      owner = self()

      :ok =
        :telemetry.attach(
          handler,
          Repo.config()[:telemetry_prefix] ++ [:query],
          fn
            _, _, %{query: "SELECT " <> sql, result: {:ok, %{num_rows: count}}}, {sink, table} ->
              if String.contains?(sql, table) and sql =~ ~r/\bWHERE\b.*lease_expires_at/s do
                [projection, _] = String.split(sql, " FROM ", parts: 2)
                send(sink, {:candidate_scan, projection, count})
              end

            _, _, _, _ ->
              :ok
          end,
          {owner, @table}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, 105} = Ingress.reap(Ledger)
      assert Enum.frequencies_by(rows(), & &1.status) == %{processed: 105}

      # Ash fetches one lookahead key to decide whether there is a next page.
      assert_received {:candidate_scan, first, 101}
      assert_received {:candidate_scan, second, 5}
      refute first =~ "payload"
      refute second =~ "payload"
      refute_received {:candidate_scan, _, _}
    end

    test "expired leases are re-driven; unexpired and terminal rows are left alone" do
      expired = stranded_received_row("evt_reap_1")
      {:ok, _, _} = Ingress.claim_delivery(Ledger, expired.id)
      expire_lease("evt_reap_1")

      held = stranded_received_row("evt_reap_2")
      {:ok, _, _} = Ingress.claim_delivery(Ledger, held.id)

      assert {:ok, 1} = Ingress.reap(Ledger)

      assert_receive {:handled, :counted, _}
      refute_received {:handled, _, _}

      statuses = rows() |> Map.new(&{&1.external_event_id, &1.status})
      assert statuses["evt_reap_1"] == :processed
      assert statuses["evt_reap_2"] == :claimed
    end

    test "a poison row (unresolvable inbound) does not starve the rows behind it" do
      valid = stranded_received_row("evt_reap_ok")
      {:ok, _, _} = Ingress.claim_delivery(Ledger, valid.id)
      expire_lease("evt_reap_ok")

      # A removed declaration can leave stored rows the sweep cannot drive.
      # This row also has a legacy key that cannot be encoded as a UUID cursor.
      Repo.query!(
        "INSERT INTO " <>
          @table <>
          " (id, provider, external_event_id, payload, payload_digest, status, fencing_token, lease_expires_at, attempts, account_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [
          "poison-row-1",
          Atom.to_string(:ghost_provider),
          "evt_poison",
          "{}",
          "deadbeef",
          "claimed",
          1,
          "2000-01-01T00:00:00Z",
          1,
          "acct-1"
        ]
      )

      assert {:ok, 1} = Ingress.reap(Ledger)

      assert_receive {:handled, :counted, _}
      statuses = rows() |> Map.new(&{&1.external_event_id, &1.status})
      assert statuses["evt_reap_ok"] == :processed

      # the poison row survives the sweep untouched (rows()/1 filters
      # :counter, so read it directly)
      poison_state =
        Repo.query!(
          "SELECT status, fencing_token, attempts FROM " <> @table <> " WHERE id = 'poison-row-1'"
        )
        |> then(& &1.rows)

      assert poison_state == [["claimed", 1, 1]]
    end

    for kind <- ["raise", "exit", "throw"] do
      test "a host ledger hook #{kind} on one row never stops the sweep" do
        for {id, account_id} <- [{"evt_host_hook", unquote(kind)}, {"evt_host_ok", "acct-1"}] do
          raw = body(id)

          Repo.query!(
            "INSERT INTO " <>
              @hooked_table <>
              " (id, provider, external_event_id, external_event_type, payload, payload_digest, status, fencing_token, lease_expires_at, attempts, account_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [
              Ash.UUID.generate(),
              "counter",
              id,
              "counted",
              raw,
              :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower),
              "claimed",
              1,
              "2000-01-01T00:00:00Z",
              1,
              account_id
            ]
          )
        end

        assert {:ok, 1} = Ingress.reap(HookedLedger)
        assert_receive {:handled, :counted, %{"id" => "evt_host_ok"}}
        refute_received {:handled, _, _}

        statuses =
          HookedLedger
          |> Ash.read!(authorize?: false)
          |> Map.new(&{&1.external_event_id, &1.status})

        assert statuses == %{"evt_host_hook" => :claimed, "evt_host_ok" => :processed}
      end
    end
  end

  # ────────────── coverage: secret sources, shapes, fault arms ──────────────

  defp with_trigger(name, when_clause) do
    Repo.query!(
      "CREATE TRIGGER #{name} BEFORE UPDATE ON #{@table} #{when_clause} BEGIN SELECT RAISE(ABORT, 'blocked'); END"
    )

    on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS #{name}") end)
  end

  describe "secret resolution sources" do
    test "an {:app_env, path} secret resolves from Application env" do
      on_exit(fn -> Application.delete_env(:ingress_app_env_test, :webhook_secret) end)
      Application.put_env(:ingress_app_env_test, :webhook_secret, @secret)

      raw = body("evt_appenv")
      assert {:ok, :created, _} = Ingress.ingest(Ledger, :appenv, raw, ctx(raw))
    end

    test "a missing/empty app_env value fails closed as NoWebhookSecret" do
      raw = body("evt_appenv_missing")

      assert {:error, %NoWebhookSecret{}} =
               Ingress.ingest(Ledger, :appenv, raw, ctx(raw, signature: "nope"))
    end

    test "a 0-arity fun secret returning a non-ok shape fails closed" do
      raw = body("evt_badfun")
      assert {:error, %NoWebhookSecret{}} = Ingress.ingest(Ledger, :badfun, raw, ctx(raw))
    end

    test "a per-connection provider takes the secret from the request context" do
      ok_raw = body("evt_perconn")

      assert {:ok, :created, _} =
               Ingress.ingest(
                 Ledger,
                 :perconn,
                 ok_raw,
                 ctx(ok_raw,
                   connection: %{secret: @connection_key},
                   signature: sign(ok_raw, @connection_key)
                 )
               )

      bad_raw = body("evt_perconn2")

      assert {:error, %NoWebhookSecret{}} =
               Ingress.ingest(Ledger, :perconn, bad_raw, ctx(bad_raw, connection: %{}))
    end

    test "a per-connection provider can fall back to the declared previous secret" do
      raw = body("evt_perconn_previous")

      assert {:ok, :created, _} =
               Ingress.ingest(
                 Ledger,
                 :perconn,
                 raw,
                 ctx(raw, connection: %{secret: @connection_key})
               )
    end
  end

  describe "scope + payload shapes" do
    test "atom-keyed scope values feed the declared identity slots" do
      raw = body("evt_atomscope")

      assert {:ok, :created, delivery} =
               Ingress.ingest(Ledger, :counter, raw, ctx(raw, scope: %{account_id: "acct-atom"}))

      assert delivery.account_id == "acct-atom"
    end

    test "an ingest whose create fails a constraint surfaces the error (non-contention)" do
      raw = body("evt_toolong")

      # 16 is the Ledger's account_id cap — the create fails OUTSIDE the
      # transient-contention class (a plain Invalid error, never retried)
      assert {:error, _error} =
               Ingress.ingest(
                 Ledger,
                 :counter,
                 raw,
                 ctx(raw,
                   scope: %{
                     "account_id" => "account-id-longer-than-sixteen"
                   }
                 )
               )

      assert rows() == []
    end

    test "a valid-JSON SCALAR body persists and dead-letters as malformed" do
      raw = "42"

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :failed_permanent
      assert delivery.error_class == "malformed_payload"
    end

    test "a decoded payload the provider refuses is stored, claimed, and dead-lettered as malformed" do
      raw = Jason.encode!(%{"id" => "evt_untyped"})

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert delivery.status == :failed_permanent
      assert delivery.error_class == "malformed_payload"
      assert delivery.payload == %{"id" => "evt_untyped"}
      assert delivery.attempts == 1
      refute_received {:handled, _, _}
    end
  end

  describe "claim + mark fault arms" do
    test "a claim bulk error surfaces (never a silent :lease_held)" do
      with_trigger("ing_abort_all_updates", "")
      raw = body("evt_claimfail")

      assert {:error, _error} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      # the row persisted :received — the ledger of record survived
      assert [%{status: :received}] = rows()
    end

    test "a mark bulk error surfaces the write failure" do
      # the claim bumps the fencing token (allowed); the marks do not (aborted)
      with_trigger("ing_abort_marks", "WHEN NEW.fencing_token = OLD.fencing_token")
      raw = body("evt_markfail")

      assert {:error, _error} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      assert [%{status: :claimed}] = rows()
    end

    test "a row deleted after its successful mark returns not_found instead of crashing" do
      Repo.query!("""
      CREATE TRIGGER ing_delete_after_processed
      AFTER UPDATE ON #{@table}
      WHEN NEW.status = 'processed'
      BEGIN
        DELETE FROM #{@table} WHERE id = NEW.id;
      END
      """)

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS ing_delete_after_processed") end)

      raw = body("evt_deleted_after_mark")
      assert {:error, :not_found} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert rows() == []
    end

    test "claim accepts a complete record key and rejects an unencodable map key" do
      row = stranded_received_row("evt_record_key")
      assert {:ok, 1, claimed} = Ingress.claim_delivery(Ledger, row)
      assert claimed.id == row.id

      assert {:error, :invalid_primary_key} =
               Ingress.claim_delivery(Ledger, %{1 => Ash.UUID.generate()})
    end

    test "a stale token at mark time returns the reloaded row, not an error" do
      raw = body("evt_staletok")

      CountingProvider.put_outcome(fn ->
        Repo.query!(
          "UPDATE " <>
            @table <>
            " SET fencing_token = fencing_token + 1 WHERE external_event_id = 'evt_staletok'"
        )

        :ok
      end)

      assert {:ok, :created, delivery} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))

      # never marked processed — the reaper owns the re-drive
      assert delivery.status == :claimed
    end

    test "a plain {:error, term} from the handler records a retryable failure" do
      CountingProvider.put_outcome({:error, :boom})
      raw = body("evt_plainerr")

      assert {:ok, :created, row} = Ingress.ingest(Ledger, :counter, raw, ctx(raw))
      assert row.status == :failed_retryable
      assert row.error_class == "invalid_handler_result"
      assert [%{status: :failed_retryable}] = rows()
    end

    test "a crashing re-drive records a retryable failure" do
      row = stranded_received_row("evt_crash")
      {:ok, _, _} = Ingress.claim_delivery(Ledger, row.id)
      expire_lease("evt_crash")

      CountingProvider.put_outcome(fn -> raise "handler exploded" end)

      assert {:ok, 1} = Ingress.reap(Ledger)
      assert [%{status: :failed_retryable, error_class: "handler_crashed"}] = rows()
    end
  end

  describe "redact_payload fault shapes" do
    setup do
      row = stranded_received_row("evt_redact")
      {:ok, _, claimed} = Ingress.claim_delivery(Ledger, row.id)
      %{row: claimed}
    end

    test "a nil redactor result leaves the payload unchanged", %{row: row} do
      assert :ok = Ingress.redact_payload(Ledger, row.id, row.fencing_token, fn _ -> nil end)
      assert hd(rows()).payload == row.payload
    end

    test "an EXITING redactor fails safe (:redactor_crash, payload kept)", %{row: row} do
      assert {:error, :redactor_crash} =
               Ingress.redact_payload(Ledger, row.id, row.fencing_token, fn _ -> exit(:boom) end)

      assert hd(rows()).payload == row.payload
    end

    test "a THROWING redactor fails safe", %{row: row} do
      assert {:error, :redactor_crash} =
               Ingress.redact_payload(Ledger, row.id, row.fencing_token, fn _ -> throw(:x) end)
    end

    test "an {m, f} redactor tuple applies through apply/3", %{row: row} do
      assert :ok =
               Ingress.redact_payload(
                 Ledger,
                 row.id,
                 row.fencing_token,
                 {__MODULE__.SquashingRedactor, :call}
               )

      assert hd(rows()).payload == %{"squashed" => true}
    end

    test "a read error under redact surfaces", %{row: row} do
      on_exit(fn ->
        # the ledger table is recreated by the next test file's setup; for
        # THIS module's remaining tests restore it immediately after
        :ok
      end)

      Repo.query!("DROP TABLE #{@table}")

      assert {:error, _reason} =
               Ingress.redact_payload(Ledger, row.id, row.fencing_token, fn _ -> nil end)

      recreate_ledger!()
    end
  end

  defp recreate_ledger! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS #{@table} (
      id TEXT PRIMARY KEY,
      provider TEXT NOT NULL,
      external_event_id TEXT NOT NULL,
      external_event_type TEXT,
      payload TEXT NOT NULL,
      payload_digest TEXT NOT NULL,
      status TEXT NOT NULL,
      fencing_token INTEGER NOT NULL DEFAULT 0,
      lease_expires_at TEXT,
      error_class TEXT,
      attempts INTEGER NOT NULL DEFAULT 0,
      account_id TEXT NOT NULL
    )
    """)

    Repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{@table}_unique_ingest_index ON #{@table} (provider, external_event_id, account_id)"
    )
  end

  defmodule SquashingRedactor do
    @moduledoc false
    def call(_payload), do: %{"squashed" => true}
  end

  for kind <- ["raise", "exit", "throw"] do
    @tag release_fix: 8
    test "release synchronous ingestion records handler #{kind} as retryable" do
      raw = Jason.encode!(%{"kind" => unquote(kind)})
      context = %{headers: %{"x-signature" => sign(raw)}, scope: %{account_id: "acct-1"}}
      assert {:ok, :created, row} = AshHooks.Ingress.ingest(Ledger, :raising, raw, context)
      assert row.status == :failed_retryable
      assert row.error_class == "handler_crashed"
    end
  end

  for kind <- ["raise", "exit", "throw"] do
    @tag release_fix: 8
    test "synchronous ingestion stores the verified receipt after a parser #{kind}" do
      raw = Jason.encode!(%{"kind" => unquote(kind)})
      context = %{headers: %{"x-signature" => sign(raw)}, scope: %{account_id: "acct-1"}}
      assert {:ok, :created, row} = Ingress.ingest(Ledger, :parse_crash, raw, context)

      assert %{
               payload: %{"kind" => unquote(kind)},
               external_event_type: nil,
               status: :failed_retryable,
               error_class: "handler_crashed",
               fencing_token: 1,
               attempts: 1
             } = row

      assert [%{id: id, status: :failed_retryable}] = rows(:parse_crash)
      assert id == row.id
    end

    @tag release_fix: 8
    test "reaping finalizes a parser #{kind} under the fence and keeps sweeping" do
      owner = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:ash_hooks, :ingress, :failure],
        fn _, measurements, metadata, _ ->
          send(owner, {:ingress_failure, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      valid = stranded_received_row("evt_reap_after_parse_crash")
      {:ok, _, _} = Ingress.claim_delivery(Ledger, valid.id)
      expire_lease("evt_reap_after_parse_crash")

      Repo.query!(
        "INSERT INTO " <>
          @table <>
          " (id, provider, external_event_id, payload, payload_digest, status, fencing_token, lease_expires_at, attempts, account_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [
          Ash.UUID.generate(),
          "parse_crash",
          "evt_parse_crash",
          Jason.encode!(%{"kind" => unquote(kind)}),
          "deadbeef",
          "claimed",
          1,
          "2000-01-01T00:00:00Z",
          1,
          "acct-1"
        ]
      )

      assert {:ok, 2} = Ingress.reap(Ledger)
      assert_receive {:handled, :counted, _}
      assert [%{status: :processed}] = rows()

      assert [
               %{
                 status: :failed_retryable,
                 error_class: "handler_crashed",
                 fencing_token: 2,
                 attempts: 2
               }
             ] = rows(:parse_crash)

      assert_receive {:ingress_failure, %{count: 1},
                      %{source: :parse_crash, error_class: "handler_crashed", permanent?: false}}
    end
  end
end
