# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSourceTest do
  use ExUnit.Case, async: false
  alias AshHooks.Errors.Unknown.{ReplayStoreUnavailable, UnknownError}
  alias AshHooks.InboundSource
  alias AshHooks.Test.InboundSourceCases, as: Cases
  alias AshHooks.Test.KeyIssuingCases
  alias AshHooks.Test.KeyLifecycleHookCases
  alias AshHooks.Test.KeyRegistryCases
  alias AshHooks.Test.RegistryOtherRepo

  setup_all do
    Cases.setup_all(__MODULE__, AshSqlite.DataLayer, AshHooks.Test.RegistryRepo, "inbound_source")
  end

  setup ctx do
    Cases.clean(ctx)
  end

  test "local source admission fences reissue with a separate SQLite ledger", ctx do
    start_supervised!(
      {RegistryOtherRepo, database: ":memory:", journal_mode: :memory, pool_size: 1}
    )

    ctx
    |> Cases.separate_ledger(AshSqlite.DataLayer, RegistryOtherRepo)
    |> Cases.signed_timestamp_reissue_race()
  end

  test "local source admission fences reissue with an ETS ledger", ctx do
    ctx
    |> Cases.separate_ledger(Ash.DataLayer.Ets, nil)
    |> Cases.signed_timestamp_reissue_race()
  end

  test "local receipt admission retries a busy source transaction on SQLite", ctx do
    {:ok, _, disclosure} = Cases.create_signed_time(ctx)
    body = signed_body()
    owner = self()
    instance = KeyRegistryCases.start_contending_repo(ctx.repo)

    gate_admission(fn ->
      send(owner, {:verified, self()})

      receive do
        :admit -> :ok
      end
    end)

    request =
      Task.async(fn ->
        ctx.repo.put_dynamic_repo(instance)
        Cases.ingest(ctx, disclosure, source: :signed_time, body: body)
      end)

    assert_receive {:verified, ingress}, 5_000
    assert ingress == request.pid

    ctx.repo.transaction(
      fn ->
        send(ingress, :admit)
        assert_receive {:sqlite_begin_busy, ^ingress}, 5_000
      end,
      mode: :immediate
    )

    assert {:ok, :created, %{status: :processed}} = Task.await(request, 5_000)
  end

  test "a lifecycle write preserves the storage error when SQLite remains busy", ctx do
    {:ok, original, _} = Cases.create(ctx)

    {:ok, rolled, _} =
      InboundSource.roll_secret(original, tenant: 17, generate: original.secret_kind)

    instance = KeyRegistryCases.start_contending_repo(ctx.repo)

    assert {:ok, {:error, %Ash.Error.Unknown{}}} =
             ctx.repo.transaction(
               fn ->
                 task =
                   Task.async(fn ->
                     ctx.repo.put_dynamic_repo(instance)
                     InboundSource.expire_previous_secret(rolled, tenant: 17)
                   end)

                 pid = task.pid
                 assert_receive {:sqlite_begin_busy, ^pid}, 5_000
                 assert_receive {:sqlite_begin_busy, ^pid}, 5_000
                 Task.await(task, 10_000)
               end,
               mode: :immediate
             )

    assert {:ok, %{previous_secret_ref: nil}} =
             InboundSource.expire_previous_secret(rolled, tenant: 17)
  end

  test "local receipt admission contains a lost source commit reply", ctx do
    {:ok, _, disclosure} = Cases.create_signed_time(ctx)
    body = signed_body()

    handler =
      gate_admission(fn ->
        KeyLifecycleHookCases.after_next_commit(fn ->
          raise DBConnection.ConnectionError, message: "lost commit reply"
        end)
      end)

    assert {:error, %ReplayStoreUnavailable{}} =
             Cases.ingest(ctx, disclosure, source: :signed_time, body: body)

    :telemetry.detach(handler)

    assert {:ok, :duplicate, %{status: :processed}} =
             Cases.ingest(ctx, disclosure, source: :signed_time, body: body)
  end

  test "a host validation can reject the verified source guard before receipt admission", ctx do
    start_supervised!(
      {RegistryOtherRepo, database: ":memory:", journal_mode: :memory, pool_size: 1}
    )

    validations =
      quote do
        validations do
          validate negate(action_is(:guard_local_keys)), on: [:update]
        end
      end

    ctx =
      ctx
      |> Map.put(:endpoint_changes, validations)
      |> Cases.separate_ledger(AshSqlite.DataLayer, RegistryOtherRepo)

    {:ok, _, disclosure} = Cases.create_signed_time(ctx)
    gate_admission(fn -> send(self(), :source_verified) end)

    assert {:error, %ReplayStoreUnavailable{}} =
             Cases.ingest(ctx, disclosure, source: :signed_time, body: signed_body())

    assert_received :source_verified
    assert Ash.read!(ctx.source_ledger, tenant: 17, authorize?: false) == []
    refute_received {:signed_body_handled, _}
  end

  test "a source verification timeout refuses admission", ctx do
    {:ok, source, disclosure} = Cases.create_signed_time(ctx)
    caller = self()

    assert {:error, %UnknownError{}} =
             Cases.ingest(ctx, disclosure,
               source: :signed_time,
               body: signed_body(),
               host_context: {:verify_after, caller, source.secret_ref, 0}
             )

    assert_received {:source_read, ^caller}
    assert Ash.read!(ctx.source_ledger, tenant: 17, authorize?: false) == []
    refute_received {:signed_body_handled, _}
  end

  defp signed_body, do: Jason.encode!(%{"sent_at" => System.system_time(:millisecond)})

  defp gate_admission(callback) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ash_hooks, :ingress, :verify],
        fn
          _, _, %{source: :signed_time, outcome: :ok}, operation -> operation.()
          _, _, _, _ -> :ok
        end,
        callback
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  for name <- Cases.cases() do
    @tag source_case: name
    test "inbound source #{name}", ctx do
      apply(Cases, unquote(name), [ctx])
    end
  end

  for name <- KeyIssuingCases.source_cases() do
    test "source issuing #{name}", ctx do
      Cases.issuing_case(ctx, unquote(name))
    end
  end
end
