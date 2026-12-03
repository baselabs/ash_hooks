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
    alias AshHooks.PrimaryKey
    alias AshHooks.Signing
    alias AshHooks.Test.{CustodyTenantType, Dsl, HttpReceiver}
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

      assert key == id
      refute unused == logged.payload_ref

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

    @tag skip: not @sqlite?
    test "a slow custody fetch leaves the SQLite writer lock available", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      row = admit(f, endpoint)
      ref = row.payload_ref

      reader =
        Task.async(fn ->
          Store.pause_next_fetch()
          Storage.fetch(row, :delivery, @tenant)
        end)

      assert_receive {:fetch, ^ref, _}
      owner = self()

      writer =
        Task.async(fn ->
          f.repo.transaction(fn -> send(owner, :custody_writer_acquired) end, mode: :immediate)
        end)

      try do
        assert_receive :custody_writer_acquired, 2_000
      after
        send(reader.pid, :resume_fetch)
        assert {:ok, bytes} = Task.await(reader)
        assert byte_size(bytes) == row.payload_size
        assert {:ok, :custody_writer_acquired} = Task.await(writer)
      end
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

    test "queue admission settles missing and corrupt custody and retries unavailability", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      owner = self()

      opts = [
        tenant: @tenant,
        older_than: DateTime.add(DateTime.utc_now(), 30),
        enqueue_key: "custody-test",
        enqueue: fn row, message ->
          send(owner, {:admitted_to_queue, row.id, message.payload})
          :ok
        end
      ]

      for {fault, reason} <- [
            {"missing", :payload_custody_missing},
            {"mismatch", :payload_custody_mismatch},
            {"size", :payload_custody_mismatch},
            {"unavailable", :payload_custody_unavailable}
          ] do
        row = admit(f, endpoint)
        damage(f, row, fault)

        assert {:ok, [%{status: :enqueue_failed, error: ^reason}]} =
                 Dispatcher.reconcile_pending(f.emitter, :changed, opts)

        assert_context(:fetch, row, :delivery)
        refute_received {:admitted_to_queue, _, _}

        settled = Enum.find(Cases.rows(f, :delivery), &(&1.id == row.id))
        assert is_nil(settled.enqueue_token)
        assert is_nil(settled.enqueue_lease_expires_at)
        assert settled.last_error == Atom.to_string(reason)

        if fault == "unavailable" do
          assert settled.status == :pending
          Store.fault(f, row.payload_ref, nil)

          assert {:ok, [%{status: :reconciled}]} =
                   Dispatcher.reconcile_pending(f.emitter, :changed, opts)

          assert_received {:admitted_to_queue, id, bytes}
          assert id == row.id
          assert TestPayload.body(bytes) == "body"
        else
          assert settled.status == :dead_letter
          assert {:ok, []} = Dispatcher.reconcile_pending(f.emitter, :changed, opts)
        end
      end
    end

    test "outbox custody refusals stop fanout before event or delivery creation", f do
      Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())

      for {fault, reason} <- custody_faults() do
        event = event()
        assert {:ok, :accepted} = Cases.publish(f, event)
        publication = Cases.publication(f, event.id)
        damage(f, publication, fault)

        outcome = if fault == "unavailable", do: {:pending, reason}, else: :failed
        assert Cases.fanout(f, event.id) == outcome
        assert_context(:fetch, publication, :outbox)
        assert Cases.publication(f, event.id).last_error == Atom.to_string(reason)
        assert Cases.rows(f, :event_log) == []
        assert Cases.rows(f, :delivery) == []
        refute_received {:store, _, %{kind: :delivery}}
        refute_received {:store, _, %{kind: :event_log}}
      end
    end

    test "event-log custody refusals stop replay before creating a delivery", f do
      original = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      admit(f, original)
      target = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      [logged] = Cases.rows(f, :event_log)
      deliv_before = Cases.rows(f, :delivery)

      for {fault, reason} <- Enum.reverse(custody_faults()) do
        damage(f, logged, fault)

        assert {:ok, %{created: 0, errors: [^reason]}} =
                 OutboundEvent.replay(f.event_log, target,
                   declaration: {f.emitter, :changed},
                   deliveries: f.delivery,
                   endpoints: f.endpoint,
                   event_uuid: logged.event_uuid,
                   requested_by: "operator",
                   tenant: @tenant
                 )

        assert_context(:fetch, logged, :event_log)
        assert Cases.rows(f, :delivery) == deliv_before
      end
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

    test "direct prune actions delete custody bytes and roll back a failed delete", f do
      endpoint = Cases.endpoint(f, url: HttpReceiver.url(), secret_ref: native_ref())
      delivery = admit(f, endpoint)
      Cases.set(f, delivery.event_uuid, completed_at: DateTime.add(DateTime.utc_now(), -7200))
      [publication] = Cases.rows(f, :outbox)
      [logged] = Cases.rows(f, :event_log)

      for {row, kind} <- [{delivery, :delivery}, {logged, :event_log}, {publication, :outbox}] do
        ref = row.payload_ref
        Store.fault(f, ref, "delete")

        assert {:error, _} = Ash.destroy(row, action: :prune, tenant: @tenant, authorize?: false)
        assert_deleted(row, kind)
        assert [%{payload_ref: ^ref}] = Cases.rows(f, kind)
        assert Enum.any?(Store.rows(f), &(&1.ref == ref))

        Store.fault(f, ref, nil)
        assert :ok = Ash.destroy(row, action: :prune, tenant: @tenant, authorize?: false)
        assert_deleted(row, kind)
        assert Cases.rows(f, kind) == []
        refute Enum.any?(Store.rows(f), &(&1.ref == ref))
      end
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

    test "prune rolls back a prior scope's successful custody delete on a later refusal", f do
      for scope <- [@scope, "scope-2"] do
        event = Cases.event(Ash.UUID.generate(), %{"binding" => scope})
        assert {:ok, :accepted} = Cases.publish(f, event)
        assert :done = Cases.fanout(f, event.id)
      end

      ledger = Enum.sort_by(Cases.rows(f, :event_log), & &1.payload_ref)
      stored = Enum.sort_by(Store.rows(f), & &1.ref)
      Store.refuse_second_delete()

      assert {:error, :payload_custody_unavailable} = prune(f, :event_log)
      assert_received {:delete, [_], %{scope: first_scope}}
      assert_received {:delete, [_], %{scope: second_scope}}
      assert Enum.sort([first_scope, second_scope]) == [@scope, "scope-2"]
      assert Enum.sort_by(Cases.rows(f, :event_log), & &1.payload_ref) == ledger
      assert Enum.sort_by(Store.rows(f), & &1.ref) == stored

      assert {:ok, 2} = prune(f, :event_log)
      assert Cases.rows(f, :event_log) == []
      refute Enum.any?(Store.rows(f), &(&1.kind == "event_log"))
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

    test "a flow verifier refuses different custody options across ledgers", f do
      declaration = AshHooks.Info.outbound(f.emitter, :changed)
      unscoped = Module.concat(__MODULE__, UnscopedEventLog)

      assert_raise Spark.Error.DslError, ~r/outbound ledgers must agree on payload_custody/, fn ->
        Verifier.verify_flow!(
          f.outbox,
          [:outbox, :declarations],
          %{declaration | events: unscoped},
          f.outbox
        )
      end
    end

    test "custody ledger compilation refuses unbounded storage declarations", f do
      for fault <- [:nontransactional, :custom_tenant, :server_key, :writable_field] do
        module = Module.concat(__MODULE__, "InvalidCustody#{fault}")

        on_exit(fn ->
          :code.purge(module)
          :code.delete(module)
        end)

        assert [{^module, errors}] =
                 Dsl.errors(fn -> compile_invalid_ledger(module, f, fault) end)

        assert Enum.any?(errors, fn error ->
                 error.path == [:outbound_event, :payload_custody] and
                   error.message =~ "requires a transactional ledger"
               end),
               inspect(fault)
      end
    end

    test "custody binds exact bytes to both tenants, scopes, and composite event keys", f do
      events =
        for scope <- [@scope, "scope-2"] do
          {scope, Cases.event(Ash.UUID.generate(), %{"binding" => scope})}
        end

      for tenant <- [@tenant, "tenant-b"], {scope, event} <- events do
        assert {:ok, :accepted} = Cases.publish(f, event, tenant: tenant)
        assert :done = AshHooks.fanout(f.outbox, event.id, tenant: tenant)

        logged = Enum.find(Cases.rows(f, :event_log, tenant), &(&1.event_uuid == event.id))
        key = %{org_id: tenant, event_uuid: event.id}
        assert PrimaryKey.map(logged) == key
        ref = logged.payload_ref

        assert_receive {:store, ^ref,
                        %{tenant: ^tenant, scope: ^scope, kind: :event_log, id: ^key}}

        assert {:ok, bytes} = Storage.fetch(logged, :event_log, tenant)
        assert TestPayload.body(bytes) == "body"

        other_tenant = if tenant == @tenant, do: "tenant-b", else: @tenant

        {other_scope, other_event} =
          Enum.find(events, fn {candidate, _} -> candidate != scope end)

        for {row, wrong_tenant} <- [
              {logged, other_tenant},
              {%{logged | org_id: other_tenant}, tenant},
              {%{logged | event_uuid: other_event.id}, tenant},
              {%{logged | payload_scope: other_scope}, tenant}
            ] do
          assert {:error, :payload_custody_missing} = Storage.fetch(row, :event_log, wrong_tenant)
        end
      end

      assert Enum.count(Store.rows(f), &(&1.kind == "event_log")) == 4
    end

    defp compile_invalid_ledger(module, f, fault) do
      layer =
        if fault == :nontransactional,
          do: Ash.DataLayer.Ets,
          else: Ash.DataLayer.data_layer(f.event_log)

      dsl = if @sqlite?, do: :sqlite, else: :postgres

      storage =
        if fault != :nontransactional do
          body =
            quote do
              repo(unquote(f.repo))
              table "invalid_payload_custody"
            end

          {dsl, [], [[do: body]]}
        end

      tenancy =
        if fault == :custom_tenant do
          quote do
            multitenancy do
              strategy :attribute
              attribute :org_id
            end
          end
        end

      payload_ref_opts =
        Storage.attributes({Store, []}, :payload)
        |> Enum.find_value(fn
          {:payload_ref, :string, opts} -> Keyword.put(opts, :writable?, true)
          _ -> nil
        end)

      definition =
        quote do
          use Ash.Resource,
            domain: unquote(ResourceInfo.domain(f.event_log)),
            data_layer: unquote(layer),
            extensions: [AshHooks.OutboundEvent]

          unquote(storage)
          unquote(tenancy)

          attributes do
            timestamps()

            unquote(
              if fault == :custom_tenant,
                do: quote(do: attribute(:org_id, CustodyTenantType))
            )

            unquote(if fault == :server_key, do: quote(do: integer_primary_key(:id)))

            unquote(
              if fault == :writable_field,
                do: quote(do: attribute(:payload_ref, :string, unquote(payload_ref_opts)))
            )
          end

          actions do
            defaults [:read]
          end

          outbound_event do
            payload_custody {unquote(Store), []}
          end
        end

      Module.create(module, definition, Macro.Env.location(__ENV__))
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

    defp custody_faults do
      [
        {"missing", :payload_custody_missing},
        {"mismatch", :payload_custody_mismatch},
        {"unavailable", :payload_custody_unavailable}
      ]
    end

    defp prune_options, do: [tenant: @tenant, older_than: DateTime.add(DateTime.utc_now(), 1)]

    defp prune(f, :delivery), do: Delivery.prune(f.delivery, prune_options())
    defp prune(f, :event_log), do: OutboundEvent.prune(f.event_log, prune_options())
    defp prune(f, :outbox), do: OutboundOutbox.prune(f.outbox, tenant: @tenant)
  end
end
