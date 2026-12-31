# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

Code.require_file("outbox_acceptance.exs", __DIR__)
Code.require_file("payload_custody_resources.exs", __DIR__)

defmodule AshHooks.PayloadCustodyTest do
  use ExUnit.Case, async: true

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshHooks.PayloadCustody.Storage

  test "unconfigured ledgers retain their exact-bytes columns" do
    for resource <- [
          AshHooks.OutboxFixtures.SQLite.Outbox,
          AshHooks.OutboxFixtures.SQLite.EventLog,
          AshHooks.OutboxFixtures.SQLite.Delivery
        ] do
      assert %{type: Ash.Type.Binary} = ResourceInfo.attribute(resource, :payload)
      refute ResourceInfo.attribute(resource, :payload_ref)
    end
  end

  test "scope comes from bounded string routing metadata" do
    config = {__MODULE__, scope: "account"}

    assert Storage.scope(config, %{"account" => "tenant-scope"}) == {:ok, "tenant-scope"}

    for metadata <- [
          %{},
          %{"account" => 1},
          %{"account" => ""},
          %{"account" => <<255>>},
          %{"account" => String.duplicate("a", 256)}
        ] do
      assert Storage.scope(config, metadata) == {:error, :invalid_payload_scope}
    end

    assert Storage.scope({__MODULE__, []}, %{"account" => "tenant-scope"}) == {:ok, nil}
  end
end

for {module, sqlite?, host?} <- [
      {AshHooks.PayloadCustodySQLiteTest, true, false},
      {AshHooks.PayloadCustodyPostgresTest, false, false},
      {AshHooks.PayloadCustodyHostSQLiteTest, true, true},
      {AshHooks.PayloadCustodyHostPostgresTest, false, true}
    ] do
  defmodule module do
    use ExUnit.Case, async: false

    alias Ash.Error.Unknown.UnknownError
    alias Ash.Resource.Info, as: ResourceInfo
    alias AshHooks.{Delivery, Dispatcher, OutboundBinding, OutboundEvent, OutboundOutbox}
    alias AshHooks.Errors.Invalid.Publication
    alias AshHooks.OutboxAcceptance, as: Cases
    alias AshHooks.PayloadCustody.{Storage, Verifier}
    alias AshHooks.PayloadCustodyFixtures, as: Fixtures
    alias AshHooks.PayloadCustodyFixtures.{Signer, Store}
    alias AshHooks.Phase
    alias AshHooks.PrimaryKey
    alias AshHooks.Signing
    alias AshHooks.Test.HttpReceiver
    alias AshHooks.TestPayload
    alias Spark.Dsl.Transformer

    @sqlite? sqlite?
    @host? host?
    @tenant "tenant-a"
    @scope "scope-1"
    @metadata %{"binding" => @scope}
    unless @sqlite?, do: @moduletag(:postgres)

    setup_all do
      Fixtures.define(__MODULE__, @sqlite?, @host?)
      fixture = Cases.setup(__MODULE__, sqlite?: @sqlite?, oban?: false, attempts?: true)
      Store.setup(fixture)
      {:ok, fixture}
    end

    setup f do
      Cases.clean(f)
      Store.clean(f)
      key = Signing.generate_secret()
      Application.put_env(:ash_hooks, Signer, key)
      on_exit(fn -> Application.delete_env(:ash_hooks, Signer) end)
      [key: key]
    end

    test "persists one reference per ledger row and signs verified bytes", f do
      url = HttpReceiver.url()
      endpoint = Cases.endpoint(f, url: url, pinned_payload_version: 1, secret_ref: native_ref())
      second = Cases.endpoint(f, url: url, secret_ref: native_ref())
      event = event()
      assert {:ok, :accepted} = Cases.publish(f, event)
      assert [%{payload_ref: outbox_ref} = publication] = Cases.rows(f, :outbox)
      assert_store(publication, :outbox)
      assert {:ok, [%{payload_ref: ^outbox_ref}]} = OutboundOutbox.list(f.outbox, tenant: @tenant)

      assert {:ok, :duplicate} = Cases.publish(f, event)
      refute_receive {:fetch, ^outbox_ref, _}
      assert [_stored] = Store.rows(f)

      assert {:error, :publication_conflict} =
               Cases.publish(f, %{event | data: %TestPayload{body: "different"}})

      assert :done = Cases.fanout(f, event.id)
      assert_context(:fetch, publication, :outbox)
      assert [logged] = Cases.rows(f, :event_log)
      assert_store(logged, :event_log)
      assert {:ok, %{records: [listed_event]}} = OutboundEvent.list(f.event_log, tenant: @tenant)
      assert listed_event.payload_ref == logged.payload_ref

      deliveries = Map.new(Cases.rows(f, :delivery), &{&1.endpoint_id, &1})
      pinned = Map.fetch!(deliveries, endpoint.id)
      current = Map.fetch!(deliveries, second.id)
      assert pinned.payload_version == 1
      assert current.payload_version == 2
      assert_store(pinned, :delivery)
      assert_store(current, :delivery)
      refs = Enum.map([publication, logged, pinned, current], & &1.payload_ref)
      assert length(Enum.uniq(refs)) == 4
      refute pinned.payload_sha256 == current.payload_sha256

      assert {:ok, %{records: rows}} = Delivery.list(f.delivery, tenant: @tenant)

      assert Enum.sort(Enum.map(rows, & &1.payload_ref)) ==
               Enum.sort([pinned.payload_ref, current.payload_ref])

      assert_transmitted(f, pinned, "v2:body", AshHooks.Http.Bounded)

      assert_transmitted(
        f,
        current,
        "body",
        if(@host?, do: AshHooks.Http.Bounded, else: AshHooks.Http.Httpc)
      )
    end

    test "an event-log upsert disposes of the losing reference", f do
      event = event()
      assert {:ok, []} = AshHooks.dispatch(f.emitter, :changed, event, tenant: @tenant)
      assert [logged] = Cases.rows(f, :event_log)
      assert_store(logged, :event_log)
      assert {:ok, []} = AshHooks.dispatch(f.emitter, :changed, event, tenant: @tenant)

      id = PrimaryKey.map(logged)

      assert_receive {:store, unused,
                      %{tenant: @tenant, scope: @scope, kind: :event_log, id: key}}

      refute key == id

      assert_receive {:delete, [^unused],
                      %{tenant: @tenant, scope: @scope, kind: :event_log, id: [^key]}}

      assert [%{ref: ref}] = Store.rows(f)
      assert ref == logged.payload_ref
    end

    test "an event-log upsert rolls back when deleting its losing reference fails", f do
      event = event()
      assert {:ok, []} = AshHooks.dispatch(f.emitter, :changed, event, tenant: @tenant)
      assert [logged] = Cases.rows(f, :event_log)
      assert_store(logged, :event_log)
      assert [%{ref: original_ref} = original] = Store.rows(f)
      fields = [:event_uuid, :fact_id, :event_type, :dispatch_source, :version, :replay_context]

      attrs =
        logged
        |> Map.take(fields)
        |> Map.merge(%{payload: original.bytes, payload_scope: @scope})

      Store.fault_next_write(:refuse_delete)

      assert {:error, %Ash.Error.Unknown{errors: errors}} =
               Ash.create(f.event_log, attrs, action: :record, authorize?: false, tenant: @tenant)

      assert Enum.any?(errors, &match?(%UnknownError{value: :payload_custody_unavailable}, &1))

      assert_receive {:store, unused, %{kind: :event_log, id: key}}
      refute unused == original_ref
      assert_receive {:delete, [^unused], %{kind: :event_log, id: [^key]}}
      assert [^logged] = Cases.rows(f, :event_log)
      assert [^original] = Store.rows(f)
    end

    test "the outbox publish action rejects a missing scope before storing bytes", f do
      id = Ash.UUID.generate()

      input = %{
        event_uuid: id,
        fact_id: id,
        event_type: "changed",
        payload: TestPayload.wire(:changed, "body", 2),
        version: 2,
        metadata: %{},
        acceptance_token: Ash.UUID.generate(),
        dispatch_source: OutboundBinding.source(f.emitter, :changed, f.endpoint),
        dispatch_route: OutboundBinding.unbound_route()
      }

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Ash.create(f.outbox, input, action: :publish, authorize?: false, tenant: @tenant)

      assert Enum.any?(errors, &match?(%Publication{reason: :invalid_payload_scope}, &1))
      refute_received {:store, _, _}
      assert Cases.rows(f, :outbox) == []
      assert Store.rows(f) == []
    end

    test "publication rolls back bytes written before the store returns an error or bad ref", f do
      for fault <- [:unavailable, :invalid_ref] do
        Store.fault_next_write(fault)

        assert {:error, %Ash.Error.Invalid{errors: errors}} = Cases.publish(f, event())
        assert Enum.any?(errors, &match?(%Publication{reason: :payload_custody_unavailable}, &1))
        assert_received {:store, _, %{kind: :outbox}}
        assert Cases.rows(f, :outbox) == []
        assert Store.rows(f) == []
      end
    end

    test "missing scope refuses publication and rollback removes the stored payload", f do
      assert {:error, :invalid_payload_scope} = Cases.publish(f, Cases.event())
      assert Cases.rows(f, :outbox) == []
      assert Store.rows(f) == []

      assert {:error, :rollback_fixture} =
               Cases.transaction(f, fn ->
                 row =
                   Ash.create!(f.emitter, %{value: "body"}, authorize?: false, tenant: @tenant)

                 assert [%{event_uuid: id, payload_scope: @scope} = publication] =
                          Cases.rows(f, :outbox)

                 assert id == row.id
                 assert_store(publication, :outbox)
                 f.repo.rollback(:rollback_fixture)
               end)

      assert Cases.rows(f, :outbox) == []
      assert Store.rows(f) == []
    end

    test "batch publication stores each entry in the caller transaction", f do
      event = event()
      next = %{event | type: "changed_v2"}
      entries = [{{f.emitter, :changed}, event}, {{f.emitter, :changed_v2}, next}]

      assert {:error, :rollback_batch} =
               Cases.transaction(f, fn ->
                 assert {:ok, [:accepted, :accepted]} =
                          AshHooks.publish(f.outbox, entries, tenant: @tenant)

                 assert [first, second] = Cases.rows(f, :outbox)
                 assert_store(first, :outbox)
                 assert_store(second, :outbox)
                 refute first.payload_ref == second.payload_ref
                 f.repo.rollback(:rollback_batch)
               end)

      assert Cases.rows(f, :outbox) == []
      assert Store.rows(f) == []
    end

    test "a refused or corrupt fetch records its bounded outcome and sends no request", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())

      for {fault, class, status} <- [
            {"unavailable", "payload_custody_unavailable", :failed_retryable},
            {"raise", "payload_custody_unavailable", :failed_retryable},
            {"throw", "payload_custody_unavailable", :failed_retryable},
            {"exit", "payload_custody_unavailable", :failed_retryable},
            {"missing", "payload_custody_missing", :dead_letter},
            {"mismatch", "payload_custody_mismatch", :dead_letter},
            {"size", "payload_custody_mismatch", :dead_letter}
          ] do
        row = admit(f, endpoint)
        damage(f, row, fault)
        result = run(f, row, AshHooks.Http.Bounded)

        if status == :failed_retryable,
          do: assert({:snooze, _} = result),
          else: assert(result == :ok)

        refute_receive {:http_received, _}
        assert_context(:fetch, row, :delivery)

        assert %{status: ^status, last_error: ^class} =
                 Enum.find(Cases.rows(f, :delivery), &(&1.id == row.id))
      end
    end

    test "fetch_payload reads verified bytes from the host's store", f do
      row = admit(f, Cases.endpoint(f, secret_ref: native_ref()))
      opts = [tenant: @tenant, authorize?: false]

      assert {:ok, body} = Delivery.fetch_payload(f.delivery, row.id, opts)
      assert TestPayload.body(body) == "body"
      assert_context(:fetch, row, :delivery)
      ref = row.payload_ref

      assert Delivery.fetch_payload(f.delivery, row.id, Keyword.put(opts, :tenant, "tenant-b")) ==
               {:error, :not_found}

      refute_received {:fetch, ^ref, _}

      for {fault, reason} <- [
            {"unavailable", :payload_custody_unavailable},
            {"mismatch", :payload_custody_mismatch},
            {"missing", :payload_custody_missing}
          ] do
        damage(f, row, fault)
        assert Delivery.fetch_payload(f.delivery, row.id, opts) == {:error, reason}
      end
    end

    test "runtime fetches run outside a ledger transaction", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      row = admit(f, endpoint)
      assert_received {:fetch, _, %{kind: :outbox}}

      assert {:ok, [%{status: :reconciled}]} = reconcile(f)
      assert {:ok, _body} = Delivery.fetch_payload(f.delivery, row.id, tenant: @tenant)
      assert :ok = run(f, row, AshHooks.Http.Bounded)

      for _fetch <- 1..3, do: assert_context(:fetch, row, :delivery)
      refute_received :fetch_in_transaction
    end

    test "recovery dead-letters a delivery whose stored bytes are lost", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      event = [:ash_hooks, :delivery, :dead_letter]
      handler = {__MODULE__, self()}
      :telemetry.attach(handler, event, &__MODULE__.forward/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)

      for {fault, reason} <- [
            {"missing", :payload_custody_missing},
            {"mismatch", :payload_custody_mismatch},
            {"size", :payload_custody_mismatch}
          ] do
        row = admit(f, endpoint)
        damage(f, row, fault)
        error = Atom.to_string(reason)

        assert {:ok, [%{status: :enqueue_failed, error: ^reason}]} = reconcile(f)
        refute_received {:admitted_to_queue, _, _}

        assert %{status: :dead_letter, last_error: ^error, enqueue_token: nil} = delivery(f, row)
        event_uuid = row.event_uuid

        assert_received {:dead_letter,
                         %{event_uuid: ^event_uuid, reason: ^error, response_status: nil}}

        assert {:ok, []} = reconcile(f)
      end
    end

    test "dispatch dead-letters a delivery whose bytes are lost before its enqueue", f do
      Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      Store.on_next_fetch(&Store.fault(f, &1, "mismatch"))

      assert {:ok, [%{status: :enqueue_failed, error: :payload_custody_mismatch}]} =
               AshHooks.dispatch(f.emitter, :changed, event(),
                 tenant: @tenant,
                 enqueue: fn _row, _message -> flunk("lost bytes must not be admitted") end
               )

      assert [%{status: :dead_letter, last_error: "payload_custody_mismatch"}] =
               Cases.rows(f, :delivery)
    end

    test "recovery keeps the result of a worker that finishes during its fetch", f do
      row = admit(f, Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref()))
      damage(f, row, "missing")

      Store.on_next_fetch(fn _ref ->
        finished = [status: "succeeded", enqueue_token: nil, enqueue_lease_expires_at: nil]
        Cases.set(f, row.event_uuid, finished, f.delivery)
      end)

      assert {:ok, [%{status: :enqueue_failed, error: :payload_custody_missing}]} = reconcile(f)
      assert %{status: :succeeded, last_error: nil} = delivery(f, row)
    end

    test "recovery keeps a delivery whose store is unavailable", f do
      row = admit(f, Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref()))
      damage(f, row, "unavailable")

      assert {:ok, [%{status: :enqueue_failed, error: :payload_custody_unavailable}]} =
               reconcile(f)

      assert %{status: :pending, last_error: "payload_custody_unavailable"} = delivery(f, row)
      Store.fault(f, row.payload_ref, nil)
      id = row.id
      assert {:ok, [%{status: :reconciled}]} = reconcile(f)
      assert_received {:admitted_to_queue, ^id, body}
      assert TestPayload.body(body) == "body"
    end

    test "recovery admits a pending endpoint disable after its bytes are lost", f do
      row = admit(f, Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref()))
      damage(f, row, "missing")
      Cases.set(f, row.event_uuid, [status: "disable_pending"], f.delivery)

      id = row.id
      assert {:ok, [%{status: :reconciled}]} = reconcile(f)
      assert_received {:admitted_to_queue, ^id, ""}
      assert %{status: :disable_pending} = delivery(f, row)
    end

    test "resend dead-letters again when the stored bytes are lost", f do
      row = admit(f, Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref()))
      damage(f, row, "missing")
      assert :ok = run(f, row, AshHooks.Http.Bounded)

      assert {:ok,
              %{
                status: :resent,
                enqueue: {:error, :payload_custody_missing},
                delivery: %{status: :dead_letter, last_error: "payload_custody_missing"}
              }} =
               Delivery.resend(delivery(f, row),
                 endpoints: f.endpoint,
                 requested_by: "operator",
                 tenant: @tenant,
                 enqueue: fn _row, _message -> flunk("lost bytes must not be admitted") end
               )

      assert %{status: :dead_letter} = delivery(f, row)
    end

    test "resend and missing-row replay preserve scope and the signed body", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      row = admit(f, endpoint)
      assert_transmitted(f, row, "body", AshHooks.Http.Bounded)
      [terminal] = Cases.rows(f, :delivery)

      assert {:ok, %{status: :resent, delivery: resent}} =
               Delivery.resend(terminal,
                 endpoints: f.endpoint,
                 requested_by: "operator",
                 tenant: @tenant,
                 enqueue: fn _, message ->
                   assert TestPayload.body(message.payload) == "body"
                   :ok
                 end
               )

      assert_context(:fetch, resent, :delivery)
      assert resent.payload_ref == terminal.payload_ref
      assert_transmitted(f, resent, "body", AshHooks.Http.Bounded)

      assert {:ok, 1} = Delivery.prune(f.delivery, prune_options())
      assert_deleted(resent, :delivery)
      [logged] = Cases.rows(f, :event_log)

      assert {:ok, %{created: 1, errors: []}} =
               OutboundEvent.replay(f.event_log, endpoint,
                 declaration: {f.emitter, :changed},
                 deliveries: f.delivery,
                 endpoints: f.endpoint,
                 event_uuid: row.event_uuid,
                 requested_by: "operator",
                 tenant: @tenant
               )

      assert_context(:fetch, logged, :event_log)
      assert [replayed] = Cases.rows(f, :delivery)
      assert replayed.event_uuid == row.event_uuid
      refute replayed.payload_ref == row.payload_ref
      assert_transmitted(f, replayed, "body", AshHooks.Http.Bounded)
    end

    test "the generated prune actions delete stored bytes and roll back a failed delete", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      row = admit(f, endpoint)
      Cases.set(f, row.event_uuid, completed_at: DateTime.add(DateTime.utc_now(), -7200))
      [publication] = Cases.rows(f, :outbox)
      [logged] = Cases.rows(f, :event_log)

      for {saved, kind, prune} <- [
            {row, :delivery, &destroy/1},
            {logged, :event_log, &bulk_destroy/1},
            {publication, :outbox, &bulk_destroy/1}
          ] do
        ref = saved.payload_ref
        Store.fault(f, ref, "delete")
        assert {:error, error} = prune.(saved)
        assert Exception.message(error) =~ "payload_custody_unavailable"
        assert_deleted(saved, kind)
        assert [%{payload_ref: ^ref}] = Cases.rows(f, kind)
        assert Enum.any?(Store.rows(f), &(&1.ref == ref))

        Store.fault(f, ref, nil)
        assert :ok = prune.(saved)
        assert_deleted(saved, kind)
        refute_received {:delete, _, _}
        assert Cases.rows(f, kind) == []
        refute Enum.any?(Store.rows(f), &(&1.ref == ref))
      end
    end

    test "a prune refuses a row read without its custody fields", f do
      row = admit(f, Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref()))

      query = f.delivery |> Ash.Query.do_filter(id: row.id) |> Ash.Query.select([:id])

      assert {:ok, %{} = partial} =
               Phase.run(query, @tenant, &Ash.read_one(&1, tenant: @tenant, authorize?: false))

      assert {:error, error} = destroy(partial)
      assert Exception.message(error) =~ "payload_custody_fields_not_selected"
      assert %{status: :pending} = delivery(f, row)
      assert Enum.any?(Store.rows(f), &(&1.ref == row.payload_ref))
    end

    test "retention rolls back a failed delete and removes refs for all three ledger kinds", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      row = admit(f, endpoint)
      assert_transmitted(f, row, "body", AshHooks.Http.Bounded)
      [publication] = Cases.rows(f, :outbox)
      [logged] = Cases.rows(f, :event_log)
      Cases.set(f, publication.event_uuid, completed_at: DateTime.add(DateTime.utc_now(), -7200))

      for {ledger, saved, kind} <- [
            {:delivery, row, :delivery},
            {:event_log, logged, :event_log},
            {:outbox, publication, :outbox}
          ] do
        Store.fault(f, saved.payload_ref, "delete")
        assert {:error, :payload_custody_unavailable} = prune(f, ledger)
        assert_deleted(saved, kind)
        assert [%{payload_ref: ref}] = Cases.rows(f, ledger)
        assert ref == saved.payload_ref
        assert Enum.any?(Store.rows(f), &(&1.ref == ref))

        Store.fault(f, ref, nil)
        assert {:ok, 1} = prune(f, ledger)
        assert_deleted(saved, kind)
        assert Cases.rows(f, ledger) == []
        refute Enum.any?(Store.rows(f), &(&1.ref == ref))
      end
    end

    test "delivery retention rolls back when the attempt ledger refuses pruning", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      row = admit(f, endpoint)
      assert :ok = run(f, row, AshHooks.Http.Bounded, attempts: f.attempt)
      assert_receive {:http_received, _request}, 2_000
      assert [%{status: :succeeded, payload_ref: ref} = delivery] = Cases.rows(f, :delivery)
      assert [%{delivery_pk: key} = attempt] = Cases.rows(f, :attempt)
      assert key == PrimaryKey.encode(row)
      stored = Enum.sort_by(Store.rows(f), & &1.ref)

      assert {:error, error} =
               Delivery.prune(f.delivery, Keyword.put(prune_options(), :attempts, f.attempt))

      assert Exception.message(error) =~ "attempt history is retained"
      assert [^delivery] = Cases.rows(f, :delivery)
      assert [^attempt] = Cases.rows(f, :attempt)
      assert Enum.sort_by(Store.rows(f), & &1.ref) == stored
      refute_received {:delete, [^ref], _}
    end

    test "test sends resolve the scoped bytes through the usual attempt", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())

      assert {:ok, %{status: :succeeded, delivery: %{test: true} = row}} =
               Delivery.test_send(endpoint,
                 declaration: {f.emitter, :changed},
                 metadata: @metadata,
                 tenant: @tenant,
                 secret_resolver: fn _ -> {:ok, f.key} end,
                 destination_policy: fn _, _ -> :allow end,
                 http_opts: [validate_destination: false]
               )

      assert_store(row, :delivery)
      assert_context(:fetch, row, :delivery)
      assert_receive {:http_received, request}, 2_000
      assert_signature(request, row, f.key)
    end

    test "a custody ledger can omit the scope declaration" do
      resource = Module.concat(__MODULE__, UnscopedEventLog)
      assert {Store, []} = Storage.config(resource, :event_log)
      assert %{allow_nil?: true} = ResourceInfo.attribute(resource, :payload_scope)
      action = ResourceInfo.action(resource, :record)
      refute Enum.any?(action.arguments, &(&1.name == :payload_scope))
    end

    test "a flow verifier refuses a custody outbox paired with a body delivery ledger", f do
      declaration = AshHooks.Info.outbound(f.emitter, :changed)
      mixed = %{declaration | deliveries: AshHooks.OutboxFixtures.UntrackedDelivery}

      assert_raise Spark.Error.DslError, ~r/outbound ledgers must agree on payload_custody/, fn ->
        Verifier.verify_flow!(f.outbox, [:outbox, :declarations], mixed, f.outbox)
      end

      invalid =
        Transformer.set_option(
          f.delivery.spark_dsl_config(),
          [:outbound_delivery],
          :payload_custody,
          {__MODULE__, []}
        )

      assert_raise Spark.Error.DslError, ~r/host implementing store\/2/, fn ->
        Verifier.verify(invalid)
      end
    end

    def forward(_event, _measurements, metadata, owner), do: send(owner, {:dead_letter, metadata})

    defp reconcile(f) do
      owner = self()

      Dispatcher.reconcile_pending(f.emitter, :changed,
        tenant: @tenant,
        older_than: DateTime.add(DateTime.utc_now(), 30),
        enqueue_key: "custody-test",
        enqueue: fn row, message ->
          send(owner, {:admitted_to_queue, row.id, message.payload})
          :ok
        end
      )
    end

    defp delivery(f, row), do: Enum.find(Cases.rows(f, :delivery), &(&1.id == row.id))

    defp destroy(row), do: Ash.destroy(row, action: :prune, tenant: @tenant, authorize?: false)

    defp bulk_destroy(%resource{id: id}) do
      result =
        resource
        |> Ash.Query.do_filter(id: id)
        |> Ash.bulk_destroy(:prune, %{},
          tenant: @tenant,
          authorize?: false,
          return_errors?: true
        )

      case result do
        %Ash.BulkResult{status: :success} -> :ok
        %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      end
    end

    defp event, do: Cases.event(Ash.UUID.generate(), @metadata)

    defp admit(f, endpoint) do
      event = event()
      assert {:ok, :accepted} = Cases.publish(f, event)
      assert :done = Cases.fanout(f, event.id)

      Enum.find(Cases.rows(f, :delivery), fn row ->
        row.event_uuid == event.id and row.endpoint_id == endpoint.id
      end)
    end

    defp native_ref, do: if(@host?, do: nil, else: "native-ref")

    defp run(f, row, adapter, opts \\ []) do
      config = [
        deliveries: f.delivery,
        endpoints: f.endpoint,
        secret_resolver: fn _ -> {:ok, f.key} end,
        destination_policy: fn _, _ -> :allow end,
        http: adapter,
        http_opts: [validate_destination: false]
      ]

      Delivery.run(
        %{"endpoint_id" => row.endpoint_id, "event_uuid" => row.event_uuid, "tenant" => @tenant},
        Keyword.merge(config, opts)
      )
    end

    defp assert_transmitted(f, row, body, adapter) do
      assert :ok = run(f, row, adapter)
      assert_context(:fetch, row, :delivery)
      ref = row.payload_ref
      refute_receive {:fetch, ^ref, _}
      assert_receive {:http_received, request}, 2_000
      assert TestPayload.body(request.body) == body
      assert row.payload_size == byte_size(request.body)
      assert row.payload_sha256 == Storage.digest(request.body)
      assert_signature(request, row, f.key)
    end

    defp assert_signature(request, row, key) do
      headers =
        if @host?,
          do: Map.put(request.headers, "webhook-signature", request.headers["x-host-signature"]),
          else: request.headers

      assert {:ok, %{id: id}} = Signing.verify(request.body, headers, key)
      assert id == row.event_uuid
    end

    defp assert_store(row, kind) do
      refute Map.has_key?(row, :payload)
      assert row.payload_scope == @scope
      assert byte_size(row.payload_sha256) == 64
      assert row.payload_size > 0
      assert_context(:store, row, kind)
    end

    defp assert_context(callback, row, kind) do
      ref = row.payload_ref
      id = PrimaryKey.map(row)
      assert_receive {^callback, ^ref, %{tenant: @tenant, scope: @scope, kind: ^kind, id: ^id}}
    end

    defp assert_deleted(row, kind) do
      ref = row.payload_ref
      id = PrimaryKey.map(row)
      assert_receive {:delete, [^ref], %{tenant: @tenant, scope: @scope, kind: ^kind, id: [^id]}}
    end

    defp damage(f, row, "missing") do
      f.owner.delete!(Enum.find(Store.rows(f), &(&1.ref == row.payload_ref)))
    end

    defp damage(f, row, fault), do: Store.fault(f, row.payload_ref, fault)

    defp prune_options, do: [tenant: @tenant, older_than: DateTime.add(DateTime.utc_now(), 1)]

    defp prune(f, :delivery), do: Delivery.prune(f.delivery, prune_options())
    defp prune(f, :event_log), do: OutboundEvent.prune(f.event_log, prune_options())
    defp prune(f, :outbox), do: OutboundOutbox.prune(f.outbox, tenant: @tenant)
  end
end
