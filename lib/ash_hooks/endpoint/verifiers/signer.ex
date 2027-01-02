# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Endpoint.Verifiers.Signer do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  def verify(state) do
    signer = Extension.get_opt(state, [:endpoint], :signer)
    v2a_signer = Extension.get_opt(state, [:endpoint], :v2a_signer)
    v2a_id = Extension.get_opt(state, [:endpoint], :v2a_endpoint_id_attribute)
    attributes = Extension.get_opt(state, [:endpoint], :signer_attributes, [])

    with :ok <- verify_native_signing(state, signer || v2a_signer),
         :ok <- verify_callback(state, :signer, signer, AshHooks.Signer),
         :ok <- verify_callback(state, :v2a_signer, v2a_signer, AshHooks.V2aSigner),
         :ok <- verify_attributes(state, attributes) do
      if v2a_signer || v2a_id, do: verify_v2a_id(state, v2a_id), else: :ok
    end
  end

  defp verify_native_signing(state, nil) do
    if Extension.get_opt(state, [:endpoint], :native_signing, :required) == :optional,
      do: error(state, "native_signing :optional requires signer or v2a_signer"),
      else: :ok
  end

  defp verify_native_signing(_state, _signer), do: :ok

  defp verify_callback(_state, _option, nil, _behaviour), do: :ok

  defp verify_callback(state, option, module, behaviour) do
    if signer?(module, behaviour),
      do: :ok,
      else: error(state, "#{option} must implement #{inspect(behaviour)}", option)
  end

  defp verify_attributes(state, attributes) do
    Enum.reduce_while(attributes, :ok, fn name, :ok ->
      case verify_attribute(state, name) do
        :ok -> {:cont, :ok}
        failure -> {:halt, failure}
      end
    end)
  end

  defp signer?(module, behaviour) do
    Code.ensure_loaded?(module) and function_exported?(module, :sign, 2) and
      behaviour in (module.module_info(:attributes)
                    |> Keyword.get_values(:behaviour)
                    |> List.flatten())
  end

  defp verify_v2a_id(state, name) do
    attributes = Verifier.get_entities(state, [:attributes])
    primary_key = for attribute <- attributes, attribute.primary_key?, do: attribute.name
    name = name || sole_key(primary_key)
    attribute = Enum.find(attributes, &(&1.name == name))

    cond do
      is_nil(attribute) ->
        id_error(state, "must name a resource attribute or default to a sole primary key")

      not endpoint_id_type?(attribute) ->
        id_error(state, "must be a non-nullable UUID, UUIDv7 or string")

      primary_key != [name] and not unique_endpoint_id?(state, name) ->
        id_error(state, "needs an unfiltered identity unique across tenants")

      updatable?(state, name) ->
        id_error(state, "must not be accepted by any update action")

      true ->
        :ok
    end
  end

  defp endpoint_id_type?(attribute),
    do:
      not attribute.allow_nil? and
        attribute.type in [Ash.Type.UUID, Ash.Type.UUIDv7, Ash.Type.String]

  defp updatable?(state, name) do
    state
    |> Verifier.get_entities([:actions])
    |> Enum.any?(&(&1.type == :update and name in &1.accept))
  end

  defp sole_key([name]), do: name
  defp sole_key(_other), do: nil

  defp unique_endpoint_id?(state, name) do
    tenant? = not is_nil(Extension.get_opt(state, [:multitenancy], :strategy))

    Enum.any?(Verifier.get_entities(state, [:identities]), fn identity ->
      identity.keys == [name] and is_nil(identity.where) and
        (not tenant? or identity.all_tenants?)
    end)
  end

  defp id_error(state, rule),
    do: error(state, "v2a_endpoint_id_attribute " <> rule, :v2a_endpoint_id_attribute)

  defp verify_attribute(state, name) do
    attribute = Enum.find(Verifier.get_entities(state, [:attributes]), &(&1.name == name))

    cond do
      is_nil(attribute) ->
        error(state, "signer_attributes must name resource attributes")

      attribute.sensitive? ->
        error(state, "signer_attributes must not be sensitive; store references only")

      not comparable?(attribute) ->
        error(
          state,
          "signer_attributes require a JSON-readable stored type with Ash.Type equality"
        )

      true ->
        :ok
    end
  end

  defp comparable?(attribute) do
    storage = Ash.Type.storage_type(attribute.type, attribute.constraints)

    with true <- json_storage?(storage),
         {:ok, stored} <- Ash.Type.dump_to_embedded(attribute.type, nil, attribute.constraints),
         {:ok, cast} <- Ash.Type.cast_input(attribute.type, stored, attribute.constraints),
         {:ok, value} <- Ash.Type.apply_constraints(attribute.type, cast, attribute.constraints) do
      Ash.Type.equal?(attribute.type, nil, value, attribute.constraints)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp json_storage?({:array, type}), do: json_storage?(type)

  defp json_storage?(type),
    do:
      type in [
        :string,
        :text,
        :integer,
        :float,
        :boolean,
        :map,
        :uuid,
        :binary_id,
        :date,
        :time,
        :time_usec,
        :naive_datetime,
        :naive_datetime_usec,
        :utc_datetime,
        :utc_datetime_usec,
        :decimal
      ]

  defp error(state, message, option \\ :signer) do
    {:error,
     DslError.exception(
       module: Verifier.get_persisted(state, :module),
       path: [:endpoint, option],
       message: message
     )}
  end
end
