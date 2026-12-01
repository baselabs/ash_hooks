# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Phase do
  @moduledoc false

  alias Ash.Error.Unknown.UnknownError
  alias Ash.Resource.Info

  @read_options [:action, :actor, :authorize?, :context, :scope, :tracer]

  def read_tenant(resource, opts) do
    tenant = Keyword.get_lazy(opts, :tenant, fn -> scope_tenant(opts[:scope]) end)

    AshHooks.Tenancy.resolve([resource], tenant)
  end

  defp scope_tenant(nil), do: nil

  defp scope_tenant(scope) do
    case Ash.Scope.ToOpts.get_tenant(scope) do
      {:ok, tenant} -> tenant
      :error -> nil
    end
  end

  def read(input, tenant, opts) do
    query = Ash.Query.new(input)
    authorize? = Keyword.get(opts, :authorize?, true)

    with :ok <- validate_authorize(authorize?),
         :ok <- validate_read_action(query.resource, Keyword.fetch(opts, :action)) do
      read_opts =
        opts
        |> Keyword.take(@read_options)
        |> Keyword.merge(tenant: tenant, page: false)
        |> add_scope_tracer()

      # Ash.read prepares the selected action with its actor and tenant inside the phase.
      run(query, tenant, &Ash.read(&1, read_opts))
    end
  end

  defp add_scope_tracer(opts) do
    with scope when not is_nil(scope) <- opts[:scope],
         {:ok, tracer} when not is_nil(tracer) <- Ash.Scope.ToOpts.get_tracer(scope) do
      Keyword.update(opts, :tracer, tracer, &(List.wrap(&1) ++ List.wrap(tracer)))
    else
      _ -> opts
    end
  end

  defp validate_authorize(value) when is_boolean(value), do: :ok
  defp validate_authorize(_value), do: {:error, :invalid_authorize?}

  defp validate_read_action(_resource, :error), do: :ok

  defp validate_read_action(resource, {:ok, name}) do
    case Info.action(resource, name) do
      %{type: :read} -> :ok
      _ -> {:error, :invalid_action}
    end
  end

  def run(input, tenant, operation) when is_function(operation, 1) do
    query = Ash.Query.new(input)
    run(query.resource, tenant, fn -> operation.(query(query)) end)
  end

  def run(resources, tenant, operation) when is_function(operation, 0),
    do: run(resources, tenant, operation, [])

  def run(resources, tenant, operation, opts) do
    resources = Enum.filter(List.wrap(resources), &Ash.DataLayer.can?(:transact, &1))

    if resources == [] do
      operation.()
    else
      transact(resources, tenant, operation, opts)
    end
  end

  # The reason of an Ash.transact names no resource, so the repository's
  # transaction-begin callback cannot convert the tenant itself. Every
  # resource in the phase converts the caller's tenant; they must agree.
  defp transact(resources, tenant, operation, opts) do
    joined? = Enum.any?(resources, &Ash.DataLayer.in_transaction?/1)

    with {:ok, key} <- tenant_key(resources, tenant) do
      resources
      |> Ash.transact(fn -> result(operation.(), joined?) end, [tenant: key] ++ opts)
      |> transacted(joined?)
    end
  end

  defp transacted({:ok, result}, joined?), do: unwrap(result, joined?)
  defp transacted({:error, error}, _joined?), do: {:error, original_error(error)}

  defp tenant_key(resources, tenant) do
    case resources |> Enum.map(&Ash.ToTenant.to_tenant(tenant, &1)) |> Enum.uniq() do
      [key] -> {:ok, key}
      _keys -> {:error, :tenancy_mismatch}
    end
  end

  # Joined reads and refusals must return errors without aborting the host.
  # Write actions retain their own rollback_on_error? and rollback throws.
  defp result(result, true), do: {:ok, result}

  # Ash normalizes rollback reasons to Ash errors. Preserve the package's
  # existing result vocabulary for phases that own their transaction.
  defp result({:error, error}, false),
    do: {:error, UnknownError.exception(field: __MODULE__, value: error)}

  defp result(result, _joined?), do: result

  defp unwrap({:ok, result}, true), do: result
  defp unwrap(result, false), do: result

  defp original_error(%UnknownError{field: __MODULE__, value: error}), do: error
  defp original_error(error), do: error

  def bulk(input, tenant, operation) do
    case run(input, tenant, operation) do
      {:error, error} -> %Ash.BulkResult{status: :error, errors: [error]}
      result -> result
    end
  end

  def query(input) do
    query = Ash.Query.new(input)
    Ash.Query.set_context(query, context(query.resource))
  end

  def context(resource) do
    if Ash.DataLayer.data_layer(resource) in [AshPostgres.DataLayer, AshSqlite.DataLayer] and
         Ash.DataLayer.can?(:transact, resource) do
      %{data_layer: %{repo: repo(resource)}}
    else
      %{}
    end
  end

  # Ash supplies the data-layer module from the host resource declaration.
  # sobelow_skip ["DOS.ModuleConcat"]
  def repo(resource) do
    info = Module.concat(Ash.DataLayer.data_layer(resource), :Info)
    info.repo(resource, :mutate)
  end

  def outside_transaction(resource) do
    layer = Ash.DataLayer.data_layer(resource)

    in_transaction? =
      if layer in [AshPostgres.DataLayer, AshSqlite.DataLayer],
        do: Ash.DataLayer.in_transaction?(layer, resource),
        else: Ash.DataLayer.in_transaction?(resource)

    if in_transaction?, do: {:error, :inside_transaction}, else: :ok
  end
end
