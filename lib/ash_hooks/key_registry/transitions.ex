# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyRegistry.Transitions do
  @moduledoc false
  alias Ash.Resource.Info
  alias AshHooks.{Custody, Phase, PrimaryKey, Tenancy}
  alias AshHooks.KeyRegistry.Info, as: RegistryInfo
  alias AshHooks.KeyRegistry.Storage
  require Ash.Query
  require Ash.Expr

  def issue(owner, kind, opts) do
    registry = Storage.registry(owner)

    with :ok <- Storage.check(registry, owner),
         :ok <- Phase.outside_transaction(owner),
         {:ok, tenant} <- Tenancy.resolve([registry], opts[:tenant]),
         {:ok, custody_tenant} <-
           Custody.canonical_tenant(tenant, owner, Custody.tenant_options(owner)) do
      now = now(opts)

      Storage.phase(registry, owner, tenant, fn ->
        registry
        |> Ash.Changeset.for_create(
          :issue_key,
          %{
            ref: "ahk_" <> Ash.UUIDv7.generate(),
            kind: kind,
            owner_resource: owner,
            custody_tenant: custody_tenant,
            issued_at: now,
            inserted_at: now,
            updated_at: now
          },
          tenant: tenant
        )
        |> Ash.Changeset.set_context(Storage.system_context(registry))
        |> Ash.create(authorize?: false)
      end)
    end
  end

  def attach(owner, ref, opts) do
    registry = Storage.registry(owner)

    with :ok <- Storage.check(registry, owner),
         {:ok, tenant} <- Tenancy.resolve([registry], opts[:tenant]) do
      Storage.phase(registry, owner, tenant, fn ->
        attach_in_phase(registry, owner, ref, tenant, opts)
      end)
    end
  end

  defp attach_in_phase(registry, owner, ref, tenant, opts) do
    query = registry |> Storage.system_query() |> Ash.Query.filter(ref == ^ref)

    with {:ok, row} <- owner_by_ref(owner, ref, tenant),
         {:ok, canonical} <-
           Custody.canonical_tenant(Tenancy.from_row(row), owner, Custody.tenant_options(owner)),
         {:ok, issued} <- Ash.read_one(query, authorize?: false, tenant: tenant),
         :ok <- matching_tenant(issued, canonical),
         cutoff = DateTime.add(now(opts), -RegistryInfo.key_registry_issue_timeout!(registry)),
         {:ok, rows} <-
           cas(
             Ash.Query.filter(query, state == :issued and issued_at >= ^cutoff),
             %{
               state: :attached,
               owner_resource: row.__struct__,
               owner_key: PrimaryKey.encode(row)
             },
             tenant
           ) do
      case rows do
        [attached] -> {:ok, attached}
        [] -> {:error, :key_issue_expired}
      end
    end
  end

  defp matching_tenant(nil, _canonical), do: {:error, :key_issue_expired}
  defp matching_tenant(%{custody_tenant: canonical}, canonical), do: :ok
  defp matching_tenant(_issued, _canonical), do: {:error, :tenancy_mismatch}

  def retire(owner, ref, destroy_after, opts) do
    registry = Storage.registry(owner)

    with :ok <- Storage.check(registry, owner),
         query =
           registry
           |> Storage.system_query()
           |> Ash.Query.filter(ref == ^ref and state == :attached),
         {:ok, rows} <-
           cas(query, %{state: :retired, destroy_after: destroy_after}, opts[:tenant]) do
      case rows do
        [_] -> :ok
        [] -> {:error, :key_not_attached}
      end
    end
  end

  def owner_registry_row(%resource{} = owner, ref, opts) do
    owner_key = PrimaryKey.encode(owner)

    query =
      resource
      |> Storage.registry()
      |> Storage.system_query()
      |> Ash.Query.filter(ref == ^ref and owner_resource == ^resource)

    case Ash.read_one(query, authorize?: false, tenant: opts[:tenant]) do
      {:ok, %{state: :issued}} = result -> result
      {:ok, %{owner_key: ^owner_key}} = result -> result
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  def retire_replaced(_owner, "", _opts), do: {:ok, []}

  def retire_replaced(%resource{} = owner, ref, opts) do
    with {:ok, row} <- owner_registry_row(owner, ref, opts) do
      retire_replaced_row(row, resource, opts)
    end
  end

  defp retire_replaced_row(%{state: state} = row, resource, opts)
       when state in [:issued, :attached] do
    registry = Storage.registry(resource)
    row_ref = row.ref

    query =
      registry
      |> Storage.system_query()
      |> Ash.Query.filter(ref == ^row_ref and state == ^state)

    case cas(query, %{state: :retired, destroy_after: now(opts)}, opts[:tenant]) do
      {:ok, rows} -> {:ok, Enum.map(rows, & &1.ref)}
      error -> error
    end
  end

  defp retire_replaced_row(_row, _resource, _opts), do: {:ok, []}

  def cleanup(owner, ref, opts) do
    registry = Storage.registry(owner)

    with :ok <- Storage.check(registry, owner),
         :ok <- Phase.outside_transaction(owner),
         {:ok, _} <-
           Storage.phase(registry, owner, opts[:tenant], fn ->
             retire_issued(registry, ref, opts)
           end),
         do: :ok
  end

  defp retire_issued(registry, ref, opts) do
    query =
      registry
      |> Storage.system_query()
      |> Ash.Query.filter(ref == ^ref and state == :issued)

    cas(query, %{state: :retired, destroy_after: now(opts)}, opts[:tenant])
  end

  def cas(query, values, tenant) do
    values = Map.put_new(values, :updated_at, DateTime.utc_now())

    case Ash.bulk_update(query, :transition_key, values,
           authorize?: false,
           tenant: tenant,
           return_records?: true,
           return_errors?: true,
           strategy: [:atomic],
           context: Storage.system_context(query.resource)
         ) do
      %Ash.BulkResult{status: :success, records: rows} -> {:ok, rows}
      %Ash.BulkResult{errors: [error | _]} -> {:error, error}
    end
  end

  def now(opts), do: DateTime.truncate(Keyword.get(opts, :now, DateTime.utc_now()), :microsecond)

  def owner_by_ref(owner, ref, tenant) do
    filter =
      Enum.reduce(slots(owner), false, fn {field, kind}, filter ->
        Ash.Expr.expr(
          ^filter or (^Ash.Expr.ref(field) == ^ref and not is_nil(^Ash.Expr.ref(kind)))
        )
      end)

    case owner
         |> Storage.owner_query(tenant)
         |> Ash.Query.filter(^filter)
         |> Ash.read_one(authorize?: false, tenant: tenant) do
      {:ok, nil} -> {:error, :key_issue_expired}
      result -> result
    end
  end

  def slots(owner) do
    for {ref, kind} <- [
          {:secret_ref, :secret_kind},
          {:previous_secret_ref, :previous_secret_kind},
          {:legacy_secret_ref, :legacy_secret_kind},
          {:legacy_previous_secret_ref, :legacy_previous_secret_kind}
        ],
        Info.attribute(owner, kind),
        do: {ref, kind}
  end

  def holds_ref?(nil, _ref), do: false

  def holds_ref?(owner, ref),
    do:
      Enum.any?(slots(owner.__struct__), fn {field, kind} ->
        Map.get(owner, field) == ref and not is_nil(Map.get(owner, kind))
      end)
end
