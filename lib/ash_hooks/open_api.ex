# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OpenApi do
  @moduledoc """
  Exports compiled outbound contracts as OpenAPI 3.1 webhooks.

  Merge the catalog into a host's generated document through its
  `modify_spec/1` callback. Each webhook references a closed component
  named for its event type and version.
  """

  alias AshHooks.{Info, Outbound, Payload}
  alias Jason.OrderedObject

  @headers [
    {"webhook-id", %{"type" => "string"}},
    {"webhook-timestamp", %{"type" => "integer"}},
    {"webhook-signature", %{"type" => "string"}}
  ]

  @doc "Returns webhook entries and their schemas for an OTP app or a list of Ash domains."
  @spec webhooks(atom() | [module()]) :: {:ok, map()} | {:error, term()}
  def webhooks(otp_app) when is_atom(otp_app) do
    webhooks(Application.get_env(otp_app, :ash_domains, []))
  end

  def webhooks(domains) when is_list(domains) do
    domains
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, &add_resource/2)
    |> case do
      {:ok, components} ->
        entries = Map.new(components, fn {name, _schema} -> {name, operation(name)} end)
        {:ok, %{"webhooks" => entries, "components" => %{"schemas" => components}}}

      {:error, _conflict} = error ->
        error
    end
  end

  defp add_resource(resource, {:ok, schemas}) do
    declared =
      for %Outbound{name: name} <- Info.webhooks(resource),
          {_version, contract} <- Payload.contracts(resource, name) do
        {component_name(contract), Payload.schema(contract)}
      end

    case merge_members(schemas, declared, :conflicting_component) do
      {:ok, _schemas} = result -> {:cont, result}
      {:error, _conflict} = error -> {:halt, error}
    end
  end

  @doc "Adds the outbound catalog to an OpenAPI document and refuses conflicting names."
  @spec merge(map(), atom() | [module()]) :: {:ok, map()} | {:error, term()}
  def merge(spec, source) do
    components = Map.get(spec, "components", %{})

    with {:ok, catalog} <- webhooks(source),
         {:ok, schemas} <-
           merge_members(
             Map.get(components, "schemas", %{}),
             catalog["components"]["schemas"],
             :conflicting_component
           ),
         {:ok, entries} <-
           merge_members(
             Map.get(spec, "webhooks", %{}),
             catalog["webhooks"],
             :conflicting_webhook
           ) do
      {:ok,
       spec
       |> Map.put("webhooks", entries)
       |> Map.put("components", Map.put(components, "schemas", schemas))}
    end
  end

  @doc "Adds the catalog to a document or raises on a conflict."
  @spec merge!(map(), atom() | [module()]) :: map()
  def merge!(spec, source) do
    case merge(spec, source) do
      {:ok, merged} ->
        merged

      {:error, reason} ->
        raise ArgumentError, "cannot merge webhook contracts: #{inspect(reason)}"
    end
  end

  @doc "Returns the RFC 8785 canonical JSON bytes of one full payload component."
  @spec json_schema(module(), atom(), pos_integer()) :: {:ok, binary()} | {:error, atom()}
  def json_schema(emitter, name, version) do
    with {:ok, contract} <- Payload.fetch(Payload.contracts(emitter, name), version) do
      {:ok, contract |> Payload.schema() |> canonical_json()}
    end
  end

  defp merge_members(existing, entries, conflict) do
    Enum.reduce_while(entries, {:ok, existing}, fn {name, content}, {:ok, acc} ->
      case Map.fetch(acc, name) do
        :error -> {:cont, {:ok, Map.put(acc, name, content)}}
        {:ok, ^content} -> {:cont, {:ok, acc}}
        {:ok, _different} -> {:halt, {:error, {conflict, name}}}
      end
    end)
  end

  defp component_name(contract), do: "#{contract.type}.v#{contract.version}"

  defp operation(name) do
    parameters =
      Enum.map(@headers, fn {name, schema} ->
        %{"in" => "header", "name" => name, "required" => true, "schema" => schema}
      end)

    %{
      "post" => %{
        "parameters" => parameters,
        "requestBody" => %{
          "required" => true,
          "content" => %{
            "application/json" => %{
              "schema" => %{"$ref" => "#/components/schemas/" <> name}
            }
          }
        },
        "responses" => %{"200" => %{"description" => "Delivery accepted"}}
      }
    }
  end

  # Schema values contain only safe integers, strings, booleans and
  # containers. Jason serializes those scalars in the JCS form with
  # ASCII control escapes normalized below.
  defp canonical_json(value), do: value |> order_json() |> Jason.encode!() |> lowercase_escapes()

  defp order_json(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {key, _value} ->
      :unicode.characters_to_binary(key, :utf8, {:utf16, :big})
    end)
    |> Enum.map(fn {key, value} -> {key, order_json(value)} end)
    |> OrderedObject.new()
  end

  defp order_json(list) when is_list(list), do: Enum.map(list, &order_json/1)
  defp order_json(value), do: value

  defp lowercase_escapes(bytes), do: lower_escapes(bytes, [])

  defp lower_escapes(<<92, ?u, hex::binary-size(4), rest::binary>>, acc),
    do: lower_escapes(rest, [[92, ?u, String.downcase(hex, :ascii)] | acc])

  defp lower_escapes(<<92, escaped, rest::binary>>, acc),
    do: lower_escapes(rest, [[92, escaped] | acc])

  defp lower_escapes(<<byte, rest::binary>>, acc), do: lower_escapes(rest, [byte | acc])
  defp lower_escapes("", acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
end
