# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyLifecycle.Recovery do
  @moduledoc false

  alias Ash.Type.UUIDv7
  alias AshHooks.{Custody, Errors, Tenancy}
  alias AshHooks.KeyLifecycle.ReferenceGuard
  alias AshHooks.KeyRegistry.{Storage, Transitions}
  alias Spark.Dsl.Extension

  def plan(owner, fields, opts) do
    case Map.fetch!(owner, fields.ref) do
      nil -> {:error, :no_current_secret}
      ref -> replace_unusable(owner, fields, ref, opts)
    end
  end

  defp replace_unusable(owner, fields, ref, opts) do
    case usable?(owner, ref, Map.get(owner, fields.kind), opts) do
      {:ok, true} -> {:error, :incumbent_usable}
      {:ok, false} -> previous_changes(owner, fields, ref, opts)
      {:error, _} = error -> error
    end
  end

  defp previous_changes(owner, fields, ref, opts) do
    previous = Map.fetch!(owner, fields.previous_ref)
    deadline = Map.fetch!(owner, fields.retired_at)

    if previous && deadline && DateTime.compare(deadline, Transitions.now(opts)) != :gt do
      case usable?(owner, previous, Map.get(owner, fields.previous_kind), opts) do
        {:ok, true} ->
          {:ok, %{}, [ref]}

        {:ok, false} ->
          cleared =
            Map.new(
              [
                fields.previous_ref,
                fields.previous_kind,
                fields.previous_created_at,
                fields.previous_first_used_at
              ],
              &{&1, nil}
            )

          {:ok, cleared, Enum.uniq([ref, previous])}

        {:error, _} = error ->
          error
      end
    else
      {:ok, %{}, [ref]}
    end
  end

  defp usable?(owner, ref, kind, opts) do
    if ReferenceGuard.valid_ref?(owner.__struct__, ref),
      do: usable_ref?(owner, ref, kind, opts),
      else: {:ok, false}
  end

  defp usable_ref?(owner, ref, nil, opts), do: {:ok, resolves?(owner, ref, opts)}

  defp usable_ref?(owner, "ahk_" <> uuid = ref, kind, opts) do
    case UUIDv7.cast_input(uuid, []) do
      {:ok, _} -> managed_usable?(owner, ref, kind, opts)
      _ -> {:ok, false}
    end
  end

  defp usable_ref?(_owner, _ref, _kind, _opts), do: {:ok, false}

  defp resolves?(owner, ref, opts) do
    case Extension.get_opt(owner.__struct__, [:endpoint], :secret_resolver) do
      nil ->
        false

      {module, function} ->
        args = if opts[:tenant_aware_secrets], do: [ref, opts[:tenant]], else: [ref]

        case apply(module, function, args) do
          {:ok, bytes} when is_binary(bytes) and byte_size(bytes) > 0 -> true
          _ -> false
        end
    end
  end

  defp managed_usable?(%resource{} = owner, ref, kind, opts) do
    with {:ok, row} <- Transitions.owner_registry_row(owner, ref, opts),
         %{state: :attached} <- row,
         {:ok, canonical} <-
           Custody.canonical_tenant(
             Tenancy.from_row(owner),
             resource,
             Custody.tenant_options(resource)
           ) do
      case Custody.call(Storage.custodian(resource), :fingerprint, [ref, canonical, kind]) do
        {:ok, <<_::128>>} -> {:ok, true}
        {:error, :no_fingerprint} -> {:ok, true}
        {:error, :unknown_ref} -> {:ok, false}
        error -> Errors.from_custody_result(error)
      end
    else
      {:error, _} = error -> error
      _ -> {:ok, false}
    end
  end
end
