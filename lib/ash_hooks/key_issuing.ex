# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyIssuing do
  @moduledoc false

  alias AshHooks.Errors.Unknown.CommitUnknown
  alias AshHooks.KeyLifecycle.Transaction
  alias AshHooks.KeyRegistry.{Storage, Transitions}
  alias AshHooks.Phase
  require Ash.Query
  require Ash.Expr

  # Specs name the owner's ref and kind attributes. Issuance and storage finish
  # before the owner write starts; only attach and retirement share its phase.
  def run(owner, operation, specs, opts, write) do
    resource = if is_struct(owner), do: owner.__struct__, else: owner

    with :ok <- Phase.outside_transaction(resource),
         :ok <- Storage.check(Storage.registry(resource), resource) do
      issue_and_store(owner, resource, operation, specs, opts, [], write)
    end
  end

  defp issue_and_store(owner, resource, operation, [], opts, issued, write) do
    issued = Enum.reverse(issued)
    issued_ref = if first = List.first(issued), do: first.ref

    Transaction.run(owner, operation, opts, issued_ref, fn ->
      with {:ok, result, retired, replaced} <- write.(issued),
           {:ok, persisted} <- persisted_owner(resource, result, issued, opts[:tenant]),
           :ok <- attach(resource, issued, opts),
           {:ok, retired} <- retire_replaced(persisted, replaced, retired, operation, opts) do
        {:ok, persisted, retired}
      end
    end)
  end

  defp issue_and_store(owner, resource, operation, [spec | rest], opts, issued, write) do
    with {:ok, row} <- Transitions.issue(resource, spec.kind, opts) do
      entry = %{ref: row.ref, kind: spec.kind, field: spec.field, kind_field: spec.kind_field}

      result =
        with :ok <- store(Storage.custodian(resource), row, spec.material),
             do: issue_and_store(owner, resource, operation, rest, opts, [entry | issued], write)

      finish(result, resource, row.ref, opts)
    end
  end

  defp store(custodian, row, material) do
    case AshHooks.Custody.call(custodian, :store, [
           row.ref,
           material,
           row.custody_tenant,
           row.kind
         ]) do
      :ok ->
        :ok

      {:error, reason} = error when reason in [:invalid_material, :ref_destroyed, :unavailable] ->
        AshHooks.Errors.from_custody_result(error)

      _ ->
        AshHooks.Errors.from_custody_result(:invalid_store_result)
    end
  end

  defp retire_replaced(_owner, [], retired, _operation, _opts), do: {:ok, Enum.reverse(retired)}

  defp retire_replaced(owner, [ref | rest], retired, operation, opts) do
    if Transitions.holds_ref?(owner, ref) do
      retire_replaced(owner, rest, retired, operation, opts)
    else
      with {:ok, refs} <- retire_reference(owner, ref, operation, opts),
           do: retire_replaced(owner, rest, refs ++ retired, operation, opts)
    end
  end

  defp retire_reference(owner, ref, :recover_secret, opts),
    do: Transitions.retire_replaced(owner, ref, opts)

  defp retire_reference(owner, ref, :reissue_secret, opts) do
    with :ok <- Transitions.retire(owner.__struct__, ref, Transitions.now(opts), opts),
         do: {:ok, [ref]}
  end

  defp persisted_owner(_owner, result, [], _tenant), do: {:ok, result}

  defp persisted_owner(owner, _result, [first | _] = issued, tenant) do
    query =
      owner
      |> Storage.owner_query(tenant)
      |> Ash.Query.filter(^Ash.Expr.ref(first.field) == ^first.ref)

    with {:ok, rows} <- Ash.read(query, authorize?: false, tenant: tenant),
         do: validate_owner(rows, issued)
  end

  defp validate_owner([row], issued) do
    if Enum.all?(issued, fn key ->
         Map.get(row, key.field) == key.ref and Map.get(row, key.kind_field) == key.kind
       end),
       do: {:ok, row},
       else: {:error, :owner_mismatch}
  end

  defp validate_owner(_rows, _issued), do: {:error, :owner_mismatch}

  defp attach(owner, issued, opts) do
    Enum.reduce_while(issued, :ok, fn key, :ok ->
      case Transitions.attach(owner, key.ref, opts) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp finish({:error, %CommitUnknown{}} = result, _owner, _ref, _opts), do: result

  defp finish({:error, _} = result, owner, ref, opts) do
    Transitions.cleanup(owner, ref, opts)
    result
  end

  defp finish(result, _owner, _ref, _opts), do: result

  def attributes(issued) do
    Map.new(issued, &{&1.field, &1.ref})
    |> Map.merge(Map.new(issued, &{&1.kind_field, &1.kind}))
  end
end
