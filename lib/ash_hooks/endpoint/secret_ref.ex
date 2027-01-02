# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Endpoint.SecretRef do
  @moduledoc """
  A reference to a consumer-held secret, never the secret itself.

  Input casting rejects empty references and values beginning with `whsec_`,
  `whsk_`, or `whpk_`, the Standard Webhooks key encodings. The same check
  applies to package actions and consumer actions that accept this type.
  Endpoint and inbound source actions also reject the configured vendor
  prefixes, including on host-declared string reference fields.

  Other nonempty binaries are references. The type cannot recognize arbitrary
  unprefixed secret material; applications must store only identifiers that
  their secret resolver can look up.
  """

  use Ash.Type

  alias Ash.Error.Changes.InvalidAttribute
  alias AshHooks.KeyFormat

  @doc false
  def material_error,
    do:
      "must be a secret REFERENCE, not secret material: store the consumer-side key that resolves the secret, never the secret itself"

  @impl true
  def storage_type(_), do: :text

  @impl true
  def cast_input(nil, _constraints), do: {:ok, nil}

  def cast_input(value, _constraints) when is_binary(value) do
    cond do
      # allow_nil? blocks only nil; the empty string must be refused by the
      # type itself or a required endpoint persists an unusable reference.
      value == "" ->
        {:error,
         "must be a non-empty secret REFERENCE; an empty reference cannot resolve a secret"}

      String.starts_with?(value, standard_prefixes()) ->
        {:error, InvalidAttribute.exception(message: material_error())}

      true ->
        {:ok, value}
    end
  end

  def cast_input(_value, _constraints),
    do: {:error, "must be a non-empty binary secret reference"}

  defp standard_prefixes do
    {:ok, prefixes} = KeyFormat.reference_prefixes(nil)
    prefixes
  end

  @impl true
  def cast_stored(nil, _constraints), do: {:ok, nil}

  def cast_stored(value, _constraints) when is_binary(value), do: {:ok, value}
  def cast_stored(_value, _constraints), do: {:error, "invalid stored secret reference"}

  @impl true
  def dump_to_native(nil, _constraints), do: {:ok, nil}

  def dump_to_native(value, _constraints) when is_binary(value), do: {:ok, value}
  def dump_to_native(_value, _constraints), do: {:error, "invalid secret reference"}
end
