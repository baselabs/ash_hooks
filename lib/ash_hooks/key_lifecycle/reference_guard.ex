# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyLifecycle.ReferenceGuard do
  @moduledoc false
  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Resource.Builder
  alias AshHooks.Endpoint.SecretRef
  alias AshHooks.KeyFormat
  alias AshHooks.KeyRegistry.Storage

  @attributes [:secret_ref, :previous_secret_ref, :legacy_secret_ref, :legacy_previous_secret_ref]
  @arguments [:new_secret_ref, :old_ref]
  @options [:new_secret_ref, :expected_ref]

  def inject(state), do: Builder.add_change(state, __MODULE__, on: [:create, :update])

  def check_create(resource, attrs) do
    prefixes = prefixes(resource)

    if Enum.any?(@attributes, &rejected_input?(attrs, &1, prefixes)),
      do: {:error, :invalid_secret_reference},
      else: :ok
  end

  def check_options(resource, opts) do
    prefixes = prefixes(resource)

    if Enum.any?(@options, &rejected?(opts[&1], prefixes)),
      do: {:error, :invalid_secret_reference},
      else: :ok
  end

  defp rejected_input?(input, field, prefixes) do
    rejected?(input[field], prefixes) or rejected?(input[Atom.to_string(field)], prefixes)
  end

  defp prefixes(resource), do: KeyFormat.reference_prefixes(Storage.option(resource, :key_format))

  def valid_ref?(resource, ref) do
    is_binary(ref) and not rejected?(ref, prefixes(resource)) and
      match?({:ok, _}, SecretRef.cast_input(ref, []))
  end

  @impl true
  def change(changeset, _opts, _context) do
    prefixes = prefixes(changeset.resource)

    changeset
    |> check_attributes(prefixes)
    |> check_arguments(prefixes)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp check_attributes(changeset, prefixes) do
    Enum.reduce(@attributes, changeset, fn field, changeset ->
      if rejected_attribute?(changeset, field, prefixes) do
        changeset
        |> Ash.Changeset.clear_change(field)
        |> refuse(field)
      else
        changeset
      end
    end)
  end

  defp rejected_attribute?(changeset, field, prefixes) do
    rejected?(changeset.attributes[field], prefixes) or
      rejected?(changeset.atomics[field], prefixes) or
      rejected_input?(changeset.params, field, prefixes)
  end

  defp check_arguments(changeset, prefixes) do
    Enum.reduce(@arguments, changeset, fn field, changeset ->
      if rejected?(Ash.Changeset.get_argument(changeset, field), prefixes) do
        changeset
        |> Ash.Changeset.delete_argument(field)
        |> refuse(field)
      else
        changeset
      end
    end)
  end

  defp refuse(changeset, field) do
    changeset = %{
      changeset
      | params: Map.drop(changeset.params, [field, Atom.to_string(field)]),
        casted_attributes: Map.delete(changeset.casted_attributes, field),
        casted_arguments: Map.delete(changeset.casted_arguments, field),
        errors: Enum.reject(changeset.errors, &match?(%{field: ^field}, &1))
    }

    Ash.Changeset.add_error(
      changeset,
      InvalidAttribute.exception(field: field, message: SecretRef.material_error())
    )
  end

  defp rejected?(value, {:ok, prefixes}) when is_binary(value),
    do: String.starts_with?(value, prefixes)

  defp rejected?(value, :error), do: is_binary(value)
  defp rejected?(_value, _prefixes), do: false
end
