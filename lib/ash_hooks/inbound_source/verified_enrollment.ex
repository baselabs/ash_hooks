# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource.VerifiedEnrollment do
  @moduledoc false

  import Ash.Expr, only: [arg: 1, expr: 1]

  alias Ash.Resource.Builder
  alias Ash.Resource.Change.Builtins
  alias AshHooks.{Contention, Phase, PrimaryKey}
  alias AshHooks.Errors.Invalid.{StaleTimestamp, UnknownSource}
  alias AshHooks.Errors.Unknown.{KeyUnavailable, ReplayStoreUnavailable}
  alias AshHooks.InboundSource.Transformers.AddSourceFields
  alias AshHooks.Ingress.BatchResult
  alias AshHooks.KeyRegistry.Storage

  def enabled?(source), do: Storage.option(source, :verified_enrollment) == :on

  def fields do
    [
      {:verified_authority, :string, text_options(128)},
      {:verified_enrollment_id, :string, text_options(128)},
      {:verified_subject_kind, :atom, [writable?: false, allow_nil?: false]},
      {:verified_subject_id, :string, text_options(256)},
      {:verified_topic, :string, text_options(256, true)},
      {:verified_revision, :integer, [allow_nil?: false, writable?: false, default: 1]}
    ]
  end

  defp text_options(max, optional? \\ false) do
    [
      writable?: false,
      allow_nil?: optional?,
      constraints: [min_length: 1, max_length: max, length_count: :bytes, trim?: false]
    ]
  end

  def add_actions(state) do
    with {:ok, state} <- Builder.add_action(state, :read, :read_inbound_source, pagination: false),
         {:ok, state} <- add_create(state),
         {:ok, state} <- add_update(state, :renew_verified_enrollment, [advance()]) do
      add_update(state, :guard_verified_enrollment, [
        change(Builtins.atomic_update(:verified_revision, expr(verified_revision)))
      ])
    end
  end

  def advance, do: change(Builtins.atomic_update(:verified_revision, expr(verified_revision + 1)))

  defp add_create(state) do
    fields =
      state
      |> AddSourceFields.attributes_spec()
      |> Enum.reject(&(elem(&1, 0) in [:paused, :verified_revision]))

    Builder.add_action(state, :create, :enroll_verified_source,
      accept: [],
      arguments: Enum.map(fields, &argument/1),
      changes:
        Enum.map(fields, fn {name, _, _} -> change(Builtins.set_attribute(name, arg(name))) end)
    )
  end

  defp argument({name, type, opts}) do
    {:ok, argument} =
      Builder.build_action_argument(name, type,
        allow_nil?: Keyword.fetch!(opts, :allow_nil?),
        constraints: Keyword.get(opts, :constraints, [])
      )

    argument
  end

  defp add_update(state, name, changes) do
    Builder.add_action(state, :update, name,
      accept: [],
      atomic_upgrade_with: :read_inbound_source,
      changes: changes
    )
  end

  defp change(ref) do
    {:ok, change} = Builder.build_action_change(ref)
    change
  end

  def read(ledger, inbound, ref, evidence, actor) do
    read_snapshot(
      ledger,
      inbound,
      ref,
      evidence.subject,
      %{verified_topic: evidence.topic},
      actor,
      []
    )
  end

  def read_member(ledger, inbound, ref, subject, actor, timeout) do
    read_snapshot(ledger, inbound, ref, subject, %{}, actor, timeout: timeout)
  end

  defp read_snapshot(ledger, inbound, ref, subject, extra_filter, actor, opts) do
    source = inbound.source_record
    source_attr = Storage.option(source, :source_attribute, :source)

    filter =
      Map.merge(ref.scope, %{
        source_attr => inbound.name,
        :provider => ref.provider_alias,
        :verified_enrollment_id => ref.id,
        :verified_authority => ref.authority,
        :verified_subject_kind => subject.kind,
        :verified_subject_id => subject.id
      })
      |> Map.merge(extra_filter)

    on_source_repo(ledger, source, ref.tenant, opts, fn ->
      source
      |> query(ref.tenant, actor)
      |> Ash.Query.do_filter(filter)
      |> Ash.read_one(access(ref.tenant, actor) ++ opts)
    end)
    |> check_snapshot(ref.revision)
  end

  defp check_snapshot({:ok, nil}, _revision), do: {:error, UnknownSource.exception([])}

  defp check_snapshot({:ok, %{paused: false, verified_revision: revision} = row}, revision),
    do: {:ok, row}

  defp check_snapshot(_result, _revision), do: unavailable()

  def persist(ledger, %source{} = row, tenant, actor, operation) do
    on_source_repo(ledger, source, tenant, [], fn ->
      guarded(row, tenant, actor, [], operation)
    end)
    |> admission_result()
  end

  def persist_members(ledger, %source{} = row, tenant, actor, timeout, operation) do
    opts = [timeout: timeout]

    on_source_repo(ledger, source, tenant, opts, fn ->
      guarded(row, tenant, actor, opts, operation)
    end)
    |> admission_result()
  end

  def persist_local(source, tenant, operation) do
    Contention.run(fn ->
      contain_storage_error(fn -> Phase.run(source, tenant, operation) end, &{:error, &1})
    end)
    |> admission_result()
  end

  defp on_source_repo(ledger, source, tenant, opts, operation) do
    contain_storage_error(
      fn ->
        if Storage.same_repo?(ledger, source),
          do: Phase.run([ledger, source], tenant, operation, opts),
          else: unavailable()
      end,
      fn _ -> unavailable() end
    )
  end

  defp contain_storage_error(operation, on_error) do
    operation.()
  rescue
    error in [Ash.Error.Unknown, DBConnection.ConnectionError, Exqlite.Error, Postgrex.Error] ->
      on_error.(error)
  end

  defp guarded(row, tenant, actor, opts, operation) do
    with :ok <- guard(row, tenant, actor, opts), do: operation.()
  end

  defp admission_result({:ok, created?, _receipt} = result) when is_boolean(created?), do: result
  defp admission_result({:ok, %BatchResult{}, _work} = result), do: result

  # The guard refuses with KeyUnavailable itself. Any other failure comes from
  # the receipt store, including a read that rolled back the transaction.
  defp admission_result({:error, %error{}} = result)
       when error in [KeyUnavailable, StaleTimestamp, UnknownSource, ReplayStoreUnavailable] do
    result
  end

  defp admission_result({:error, _reason}), do: {:error, ReplayStoreUnavailable.exception([])}

  defp guard(%source{} = row, tenant, actor, opts) do
    source_attr = Storage.option(source, :source_attribute, :source)
    scope = Enum.map(Storage.option(source, :scope, []), &elem(&1, 0))

    fields = [source_attr, :provider | scope] ++ Enum.map(fields(), &elem(&1, 0))
    snapshot = row |> Map.take(fields) |> Map.merge(PrimaryKey.map(row))

    result =
      source
      |> query(tenant, actor)
      |> Ash.Query.do_filter(snapshot)
      |> Ash.Query.do_filter(paused: false)
      |> Ash.bulk_update(
        :guard_verified_enrollment,
        %{},
        access(tenant, actor) ++
          [
            strategy: [:atomic],
            return_records?: true,
            return_errors?: true,
            rollback_on_error?: false
          ] ++ opts
      )

    case result do
      %Ash.BulkResult{status: :success, records: [_]} -> :ok
      _ -> unavailable()
    end
  end

  defp query(source, tenant, actor) do
    source
    |> Phase.query()
    |> Ash.Query.for_read(:read_inbound_source, %{}, access(tenant, actor))
  end

  defp access(tenant, actor), do: [authorize?: true, actor: actor, tenant: tenant]

  defp unavailable, do: {:error, KeyUnavailable.exception([])}
end
