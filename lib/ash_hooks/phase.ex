# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Phase do
  @moduledoc false

  alias Ash.Error.Unknown.UnknownError
  alias Ash.Scope.ToOpts
  alias AshHooks.Contention
  alias Spark.Options.ValidationError

  @read_options [:action, :actor, :authorize?, :context, :scope, :tracer]
  @read_options_schema Spark.Options.new!(
                         action: [type: :atom],
                         authorize?: [type: :boolean],
                         context: [type: :map],
                         scope: [type: {:or, [nil, {:protocol, ToOpts}]}],
                         tracer: [type: {:wrap_list, {:behaviour, Ash.Tracer}}],
                         limit: [type: :pos_integer, default: 50],
                         after: [type: {:or, [nil, :string]}]
                       )
  @read_option_keys Keyword.keys(@read_options_schema.schema)

  def validate_read_options(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, validated} <-
             Spark.Options.validate(Keyword.take(opts, @read_option_keys), @read_options_schema) do
        {:ok, Keyword.merge(opts, validated)}
      end
    else
      {:error, ValidationError.exception(message: "expected read options as a keyword list")}
    end
  end

  def read_tenant(resource, opts) do
    tenant = Keyword.get_lazy(opts, :tenant, fn -> scope_tenant(opts[:scope]) end)

    AshHooks.Tenancy.resolve([resource], tenant)
  end

  defp scope_tenant(nil), do: nil

  defp scope_tenant(scope) do
    case ToOpts.get_tenant(scope) do
      {:ok, tenant} -> tenant
      :error -> nil
    end
  end

  def read(input, tenant, opts, page \\ false) do
    read_opts = opts |> read_options(tenant) |> Keyword.put(:page, page)
    run(input, tenant, &Ash.read(&1, read_opts))
  end

  # Data-layer aggregates over the rows a read action and its policies admit.
  def aggregate(query, aggregates, tenant, opts) do
    case Ash.Helpers.get_action(query.resource, opts, :read) do
      {:ok, action} ->
        read_opts = opts |> read_options(tenant) |> Keyword.put(:action, action.name)
        run(query, tenant, &Ash.aggregate(&1, aggregates, read_opts))

      {:error, error} ->
        {:error, Ash.Error.to_error_class(error)}
    end
  rescue
    error -> {:error, Ash.Error.to_error_class(error)}
  end

  def read_options(opts, tenant) do
    opts
    |> Keyword.take(@read_options)
    |> Keyword.put(:tenant, tenant)
    |> add_scope_tracer()
  end

  defp add_scope_tracer(opts) do
    with scope when not is_nil(scope) <- opts[:scope],
         {:ok, tracer} when not is_nil(tracer) <- ToOpts.get_tracer(scope) do
      Keyword.update(opts, :tracer, tracer, &(List.wrap(&1) ++ List.wrap(tracer)))
    else
      _ -> opts
    end
  end

  def run(resources, tenant, operation)
      when is_function(operation, 0) or is_function(operation, 1),
      do: run(resources, tenant, operation, [])

  def run(input, tenant, operation, opts) when is_function(operation, 1) do
    query = Ash.Query.new(input)
    run(query.resource, tenant, fn -> operation.(query(query)) end, opts)
  end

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
  defp transact([resource | _] = resources, tenant, operation, opts) do
    joined? = Enum.any?(resources, &Ash.DataLayer.in_transaction?/1)
    {retry_begin?, opts} = Keyword.pop(opts, :retry_begin?, false)

    with {:ok, key} <- tenant_key(resources, tenant) do
      transaction = fn body -> Ash.transact(resources, body, [tenant: key] ++ opts) end
      body = fn -> result(operation.(), joined?) end

      result =
        if retry_begin? and not joined? and
             Ash.DataLayer.data_layer(resource) == AshSqlite.DataLayer do
          Contention.retry_transaction_begin(transaction, body)
        else
          transaction.(body)
        end

      transacted(result, joined?)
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

  def rollback(resource, reason) do
    Ash.DataLayer.rollback(resource, UnknownError.exception(field: __MODULE__, value: reason))
  end

  defp original_error(%UnknownError{field: __MODULE__, value: error}), do: error
  defp original_error(error), do: error

  def bulk(input, tenant, operation, opts \\ []) do
    case run(input, tenant, operation, opts) do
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
