# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyLifecycle.Transaction do
  @moduledoc false

  alias Ash.Error.Forbidden
  alias Ash.Resource.Info
  alias AshHooks.Errors.Invalid.RolledUnderneath
  alias AshHooks.Errors.Unknown.{CommitUnknown, UnknownError}
  alias AshHooks.KeyLifecycle.{Hooks, ReferenceGuard}
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.{Phase, PrimaryKey, Tenancy}

  def options(resource, opts) do
    with {:ok, opts} <- Phase.validate_read_options(opts),
         :ok <- ReferenceGuard.check_options(resource, opts),
         {:ok, tenant} <- Phase.read_tenant(resource, opts),
         {:ok, tenant} <- Tenancy.resolve(resources(resource), tenant) do
      {:ok, Keyword.put(opts, :tenant, tenant)}
    end
  end

  def access(resource, opts, context \\ %{}) do
    context =
      (opts[:context] || %{})
      |> Ash.Helpers.deep_merge_maps(Phase.context(resource))
      |> Map.merge(context)

    opts
    |> Phase.read_options(opts[:tenant])
    |> Keyword.delete(:action)
    |> Keyword.put(:context, context)
  end

  def expected_ref(owner, fields, opts),
    do: Keyword.get(opts, :expected_ref, Map.fetch!(owner, fields.ref))

  def check_generation(current, expected, fields) do
    if current && Map.fetch!(current, fields.ref) == expected,
      do: :ok,
      else: {:error, RolledUnderneath.exception([])}
  end

  def read_owner(%resource{} = owner, tenant, lock?) do
    query =
      if Storage.custodian(resource),
        do: Storage.owner_query(resource, tenant),
        else: Storage.system_query(resource)

    query = Ash.Query.do_filter(query, PrimaryKey.filter(owner))

    query = if lock?, do: lock(query), else: query

    # Internal consistency read. The owner write runs under caller policy.
    Phase.run(query, tenant, &Ash.read_one(&1, authorize?: false, tenant: tenant),
      retry_begin?: true
    )
  end

  def atomic_write(query, action, params, opts, context \\ %{}) do
    resource = query.resource

    access =
      access(resource, opts, context) ++
        [strategy: [:atomic], return_records?: true, return_errors?: true]

    access =
      if Storage.custodian(resource),
        do: access ++ [read_action: :read_custody_owner, authorize_query?: false],
        else: access

    if Info.authorizers(resource) != [] and opts[:authorize?] != false do
      authorized_atomic_write(query, action, params, access)
    else
      Ash.bulk_update(query, action, params, access)
    end
  end

  # Ash's SQL error expression uses PostgreSQL's ash_raise_error function.
  # Keep policy filtering in Ash and establish the candidate under the owner
  # lock so a policy denial cannot be mistaken for an empty generation fence.
  defp authorized_atomic_write(query, action, params, access) do
    case locked_target(query, access) do
      {:ok, nil} ->
        %Ash.BulkResult{status: :success, records: []}

      {:ok, _record} ->
        case Ash.bulk_update(query, action, params, access) do
          %Ash.BulkResult{status: :success, records: []} ->
            %Ash.BulkResult{
              status: :error,
              errors: [Forbidden.exception([])]
            }

          result ->
            result
        end

      {:error, error} ->
        %Ash.BulkResult{status: :error, errors: [error]}
    end
  end

  defp locked_target(query, access) do
    query = Ash.Query.set_context(query, Storage.system_context(query.resource))
    opts = [authorize?: false, tenant: access[:tenant]]

    opts =
      if action = access[:read_action],
        do: Keyword.put(opts, :action, action),
        else: opts

    query |> lock() |> Ash.read_one(opts)
  end

  defp lock(query) do
    if Ash.DataLayer.data_layer(query.resource) == AshPostgres.DataLayer,
      do: Ash.Query.lock(query, :for_update),
      else: query
  end

  def authorize_noop(%resource{} = record, action, params, opts) do
    changeset = Ash.Changeset.for_update(record, action, params, access(resource, opts))
    private = changeset.context[:private]

    if private[:authorize?] do
      case Ash.can(changeset, private[:actor], return_forbidden_error?: true, maybe_is: false) do
        {:ok, true} -> :ok
        {:ok, false, error} -> {:error, Ash.Error.to_error_class(error)}
        {:error, error} -> {:error, error}
      end
    else
      :ok
    end
  end

  def run(owner, operation, opts, issued_ref, body) do
    {resource, record} = owner_resource(owner)

    with :ok <- own_hook_transaction(resource),
         :ok <- check_storage(resource) do
      transact(resource, record, operation, opts, issued_ref, body)
    end
  end

  defp owner_resource(%resource{} = record), do: {resource, record}
  defp owner_resource(resource), do: {resource, nil}

  defp own_hook_transaction(resource) do
    if Hooks.configured?(resource), do: Phase.outside_transaction(resource), else: :ok
  end

  defp resources(resource) do
    if Storage.custodian(resource), do: [resource, Storage.registry(resource)], else: [resource]
  end

  defp check_storage(resource) do
    if Storage.custodian(resource),
      do: Storage.check(Storage.registry(resource), resource),
      else: :ok
  end

  # A write action denied inside the shared transaction rolls back with the bare
  # policy error. Return it as the Forbidden class, like every other denial.
  defp policy_class({:error, %Forbidden.Policy{} = error}),
    do: {:error, Ash.Error.to_error_class(error)}

  defp policy_class(result), do: result

  defp transact(resource, record, operation, opts, issued_ref, body) do
    completed = make_ref()

    try do
      Phase.run(
        resources(resource),
        opts[:tenant],
        fn ->
          with :ok <- Hooks.before(resource, record, operation, opts),
               {:ok, updated, retired} <- body.(),
               :ok <- Hooks.after_write(resource, record, operation, updated, retired, opts) do
            Process.put(completed, true)
            {:ok, updated}
          end
        end,
        retry_begin?: true
      )
      |> policy_class()
    rescue
      error ->
        if Process.get(completed) do
          {:error, CommitUnknown.exception(operation: operation, issued_ref: issued_ref)}
        else
          {:error, Ash.Error.to_error_class(error)}
        end
    catch
      :throw, {DBConnection, _connection, _reason} = rollback ->
        throw(rollback)

      kind, _reason when kind in [:exit, :throw] ->
        if Process.get(completed) do
          {:error, CommitUnknown.exception(operation: operation, issued_ref: issued_ref)}
        else
          error = UnknownError.exception(error: "key lifecycle aborted")
          {:error, Ash.Error.to_error_class(error)}
        end
    after
      Process.delete(completed)
    end
  end
end
