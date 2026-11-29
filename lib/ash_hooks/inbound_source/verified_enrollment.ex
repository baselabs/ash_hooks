defmodule AshHooks.InboundSource.VerifiedEnrollment do
  @moduledoc false

  import Ash.Expr, only: [arg: 1, expr: 1]

  alias Ash.Resource.Builder
  alias Ash.Resource.Change.Builtins
  alias AshHooks.Errors.Invalid.{StaleTimestamp, UnknownSource}
  alias AshHooks.Errors.Unknown.{KeyUnavailable, ReplayStoreUnavailable}
  alias AshHooks.InboundSource.Transformers.AddSourceFields
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.{Phase, PrimaryKey}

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
    source = inbound.source_record
    source_attr = Storage.option(source, :source_attribute, :source)

    filter =
      Map.merge(ref.scope, %{
        source_attr => inbound.name,
        :provider => ref.provider_alias,
        :verified_enrollment_id => ref.id,
        :verified_authority => ref.authority,
        :verified_subject_kind => evidence.subject.kind,
        :verified_subject_id => evidence.subject.id,
        :verified_topic => evidence.topic
      })

    on_source_repo(ledger, source, ref.tenant, fn ->
      source
      |> query(ref.tenant, actor)
      |> Ash.Query.do_filter(filter)
      |> Ash.read_one(access(ref.tenant, actor))
    end)
    |> check_snapshot(ref.revision)
  end

  defp check_snapshot({:ok, nil}, _revision), do: {:error, UnknownSource.exception([])}

  defp check_snapshot({:ok, %{paused: false, verified_revision: revision} = row}, revision),
    do: {:ok, row}

  defp check_snapshot(_result, _revision), do: unavailable()

  def persist(ledger, %source{} = row, tenant, actor, operation) do
    on_source_repo(ledger, source, tenant, fn -> guarded(row, tenant, actor, operation) end)
    |> admission_result()
  end

  defp on_source_repo(ledger, source, tenant, operation) do
    if Storage.same_repo?(ledger, source),
      do: Phase.run([ledger, source], tenant, operation),
      else: unavailable()
  rescue
    _error in [Ash.Error.Unknown, DBConnection.ConnectionError, Exqlite.Error, Postgrex.Error] ->
      unavailable()
  end

  defp guarded(row, tenant, actor, operation) do
    with :ok <- guard(row, tenant, actor), do: operation.()
  end

  defp admission_result({:ok, _created?, _receipt} = result), do: result

  # The guard refuses with KeyUnavailable itself. Any other failure comes from
  # the receipt store, including a read that rolled back the transaction.
  defp admission_result({:error, %error{}} = result)
       when error in [KeyUnavailable, StaleTimestamp, ReplayStoreUnavailable] do
    result
  end

  defp admission_result({:error, _reason}), do: {:error, ReplayStoreUnavailable.exception([])}

  defp guard(%source{} = row, tenant, actor) do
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
          ]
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
