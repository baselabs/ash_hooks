# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Tenancy do
  @moduledoc """
  Validates an operation's resource modules against a tenant.

  `resolve/2` takes the resource modules an entry point touches and the tenant:

  * If none declares multitenancy, the tenant passes through unchanged.
  * If all declare attribute multitenancy on the same attribute with
    `global?: false`, a tenant is required and must resolve to the same
    partition for each resource. Missing tenants return `{:error, :tenant_required}`.
  * Mixed declarations, different tenant attributes, context multitenancy,
    `global?: true`, and inconsistent tenant conversion each return `{:error, :tenancy_mismatch}`.

  Entry points supply every resource they read or write, including optional
  event-log and attempt-history resources. They reject missing or mismatched
  tenancy before data access. Event-log replay forwards its tenant to resend
  when rearming an existing terminal delivery.
  """

  alias Ash.Resource.Info

  @typedoc "Errors returned when the supplied resource set or tenant is invalid."
  @type error :: :tenant_required | :tenancy_mismatch

  @doc """
  Validates the resources an operation touches against the caller's tenant.

  `modules` is the caller-supplied resource set. Only these modules are
  checked. `tenant` is the caller-supplied tenant, or `nil` when absent.
  """
  @spec resolve([module()], term()) :: {:ok, term()} | {:error, error()}
  def resolve(modules, tenant) do
    modules = Enum.uniq(modules)
    declarations = Enum.map(modules, &declaration/1)

    cond do
      Enum.all?(declarations, &is_nil/1) ->
        {:ok, tenant}

      Enum.any?(declarations, &is_nil/1) ->
        {:error, :tenancy_mismatch}

      consistent_attribute_set?(declarations) ->
        check_tenant(modules, tenant)

      true ->
        {:error, :tenancy_mismatch}
    end
  end

  @doc """
  Recovers the tenant from a stored row using its resource's
  `tenant_from_attribute` callback. Resources without attribute multitenancy
  return `nil`. Use this value for tenant options and custody canonicalization.
  """
  @spec from_row(struct()) :: term()
  def from_row(%resource{} = row) do
    if Info.multitenancy_strategy(resource) == :attribute do
      attribute = Info.multitenancy_attribute(resource)
      {module, function, arguments} = Info.multitenancy_tenant_from_attribute(resource)
      apply(module, function, [Map.fetch!(row, attribute) | arguments])
    end
  end

  defp check_tenant(_modules, nil), do: {:error, :tenant_required}
  defp check_tenant([_module], tenant), do: {:ok, tenant}

  defp check_tenant(modules, tenant) do
    case modules |> Enum.map(&partition(&1, tenant)) |> Enum.uniq() do
      [{:ok, {_key, _filter_value, stored_value}}] when not is_nil(stored_value) -> {:ok, tenant}
      _partitions -> {:error, :tenancy_mismatch}
    end
  end

  defp partition(resource, tenant) do
    key = Ash.ToTenant.to_tenant(tenant, resource)
    attribute = Info.attribute(resource, Info.multitenancy_attribute(resource))
    {module, function, args} = Info.multitenancy_parse_attribute(resource)
    parsed = apply(module, function, [key | args])

    # Phases bind the converted key. Compare the read and write values in
    # their native storage representation, after applying write constraints
    # only to the value Ash persists.
    type = attribute.type
    constraints = attribute.constraints

    with {:ok, casted} <- Ash.Type.cast_input(type, parsed, constraints),
         {:ok, filter_value} <- Ash.Type.dump_to_native(type, casted, constraints),
         {:ok, constrained} <- Ash.Type.apply_constraints(type, casted, constraints),
         {:ok, stored_value} <- Ash.Type.dump_to_native(type, constrained, constraints) do
      {:ok, {key, filter_value, stored_value}}
    end
  end

  defp consistent_attribute_set?(declarations) do
    attributes = declarations |> Enum.map(& &1.attribute) |> Enum.uniq()

    Enum.all?(declarations, &(&1.strategy == :attribute and not &1.global?)) and
      length(attributes) == 1 and hd(attributes) != nil
  end

  # nil = undeclared (OBSERVED against ash 3.33.10: a resource without a
  # multitenancy block introspects as {nil, nil, nil}; a declared block
  # materializes the schema defaults, global? false when unset). A module
  # that is not a resource at all reads the same way: the pre-flight is a
  # contract check, not a validation; the broken module fails at its own
  # first Ash call, contained, exactly as before the tenancy floor.
  defp declaration(module) do
    if Spark.Dsl.is?(module, Ash.Resource) do
      case Info.multitenancy_strategy(module) do
        nil ->
          nil

        strategy ->
          %{
            strategy: strategy,
            attribute: Info.multitenancy_attribute(module),
            global?: Info.multitenancy_global?(module) == true
          }
      end
    else
      nil
    end
  end
end
