# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.VerificationKeys.Source do
  @moduledoc false

  import Ash.Expr, only: [arg: 1, expr: 1]

  alias Ash.Resource.Builder
  alias Ash.Resource.Change.Builtins
  alias AshHooks.Errors.Unknown.KeyUnavailable
  alias AshHooks.InboundSource.VerifiedEnrollment
  alias AshHooks.{Info, Phase, PrimaryKey, RemoteKeyProfile, Tenancy, VerificationKeys}
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.VerificationKeys.Cache

  def enabled?(source), do: Storage.option(source, :remote_verification) == :on

  def fields do
    [
      {:remote_key_url, :string,
       [writable?: false, sensitive?: true, constraints: [max_length: 2_048, trim?: false]]},
      {:remote_key_audience, :string,
       [writable?: false, constraints: [max_length: 256, trim?: false]]},
      {:remote_key_revision, :integer, [writable?: false, allow_nil?: false, default: 0]},
      {:remote_key_trust_revision, :integer, [writable?: false, constraints: [min: 1]]}
    ]
  end

  def add_actions(state) do
    with {:ok, state} <- Builder.add_action(state, :read, :read_inbound_source, pagination: false),
         {:ok, state} <- add_guard(state) do
      add_enrollment(state)
    end
  end

  defp add_guard(state) do
    {:ok, guard} =
      Builder.build_action_change(
        Builtins.atomic_update(:remote_key_revision, expr(remote_key_revision))
      )

    Builder.add_action(state, :update, :guard_remote_keys, accept: [], changes: [guard])
  end

  defp add_enrollment(state) do
    fields = [:remote_key_url, :remote_key_audience, :remote_key_trust_revision]

    args =
      for field <- fields do
        {^field, type, opts} = List.keyfind(fields(), field, 0)

        {:ok, argument} =
          Builder.build_action_argument(field, type,
            allow_nil?: false,
            sensitive?: Keyword.get(opts, :sensitive?, false),
            constraints: Keyword.get(opts, :constraints, [])
          )

        argument
      end

    changes =
      Enum.map(fields, fn field ->
        action_change(Builtins.set_attribute(field, arg(field)))
      end)

    increment =
      action_change(Builtins.atomic_update(:remote_key_revision, expr(remote_key_revision + 1)))

    Builder.add_action(state, :update, :enroll_remote_keys,
      accept: [],
      arguments: args,
      changes: [increment | changes]
    )
  end

  defp action_change(change) do
    {:ok, built} = Builder.build_action_change(change)
    built
  end

  def query(source, tenant) do
    if enabled?(source) or VerifiedEnrollment.enabled?(source) do
      source
      |> Phase.query()
      |> Ash.Query.for_read(:read_inbound_source, %{}, tenant: tenant)
    else
      Storage.owner_query(source, tenant)
    end
  end

  def enroll(%source{} = row, url, audience, opts) do
    with {:ok, profile} <- enrolled_profile(source, row),
         :ok <- validate_location(profile, row, url, audience),
         :ok <- Phase.outside_transaction(source),
         {:ok, tenant} <- Tenancy.resolve([source], opts[:tenant]),
         {:ok, updated} <- enroll_in_phase(row, profile, url, audience, tenant) do
      _ =
        Cache.forget(profile, row.remote_key_url || profile.url, VerificationKeys.enrollment(row))

      {:ok, updated}
    end
  end

  defp enrolled_profile(source, row) do
    ledger = Storage.option(source, :ledger)
    name = Map.fetch!(row, Storage.option(source, :source_attribute, :source))

    case Info.inbound(ledger, name) do
      %{source_record: ^source, verification_keys: {:remote, _}} = inbound ->
        ledger |> VerificationKeys.profile(inbound) |> RemoteKeyProfile.resolve()

      _ ->
        {:error, :remote_enrollment_required}
    end
  end

  defp validate_location(profile, row, url, audience) do
    with true <- RemoteKeyProfile.identifier?(audience, 256),
         true <- row.remote_key_audience in [nil, audience],
         {:ok, _destination} <- RemoteKeyProfile.destination(profile, url) do
      :ok
    else
      _ -> {:error, :invalid_remote_enrollment}
    end
  end

  defp enroll_in_phase(row, profile, url, audience, tenant) do
    input = %{
      remote_key_url: url,
      remote_key_audience: audience,
      remote_key_trust_revision: profile.trust_revision
    }

    row
    |> snapshot_query(tenant)
    |> Phase.bulk(
      tenant,
      &Ash.bulk_update(&1, :enroll_remote_keys, input, write_options(tenant))
    )
    |> case do
      %Ash.BulkResult{status: :success, records: [updated]} -> {:ok, updated}
      %Ash.BulkResult{status: :success, records: []} -> {:error, :stale_remote_enrollment}
      %Ash.BulkResult{errors: [error | _]} -> {:error, error}
    end
  end

  def persist(ledger, %source{} = row, tenant, actor, operation) do
    if Storage.same_repo?(ledger, source) do
      Phase.run([ledger, source], tenant, fn -> guarded(row, tenant, actor, operation) end)
    else
      unavailable()
    end
  end

  defp guarded(row, tenant, actor, operation) do
    with :ok <- guard(row, tenant, actor), do: operation.()
  end

  defp guard(row, tenant, actor) do
    options = Keyword.merge(write_options(tenant), authorize?: true, actor: actor)
    binding = Map.take(row, [:remote_key_url, :remote_key_audience, :remote_key_trust_revision])

    result =
      row
      |> snapshot_query(tenant)
      |> Ash.Query.do_filter(paused: false)
      |> Ash.Query.do_filter(binding)
      |> Ash.bulk_update(:guard_remote_keys, %{}, options)

    case result do
      %Ash.BulkResult{status: :success, records: [_]} -> :ok
      _ -> unavailable()
    end
  end

  defp snapshot_query(%source{} = row, tenant) do
    source_attr = Storage.option(source, :source_attribute, :source)
    scope = Storage.option(source, :scope, []) |> Enum.map(&elem(&1, 0))

    snapshot =
      row
      |> Map.take([source_attr, :provider, :remote_key_revision | scope])
      |> Map.merge(PrimaryKey.map(row))

    source
    |> query(tenant)
    |> Ash.Query.do_filter(snapshot)
  end

  defp write_options(tenant) do
    [
      authorize?: false,
      tenant: tenant,
      strategy: [:atomic],
      return_records?: true,
      return_errors?: true
    ]
  end

  defp unavailable, do: {:error, KeyUnavailable.exception([])}
end
