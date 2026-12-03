# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.OutboundPayloads do
  @moduledoc false

  use Spark.Dsl.Verifier

  alias AshHooks.{Outbound, Payload}
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @example_timestamp ~U[2000-01-01 00:00:00.000000Z]

  @impl true
  def verify(state) do
    owner = Verifier.get_persisted(state, :module)
    contracts = Verifier.get_persisted(state, :ash_hooks_payloads)

    for %Outbound{} = declaration <- Verifier.get_entities(state, [:webhooks]) do
      verify_declaration!(declaration, Map.fetch!(contracts, declaration.name), owner)
    end

    :ok
  end

  defp verify_declaration!(declaration, versions, owner) do
    path = [:webhooks, :outbound, declaration.name]
    verify_type!(Atom.to_string(declaration.name), owner, path)

    unless Map.has_key?(versions, declaration.version) do
      raise DslError,
        module: owner,
        path: path,
        message: "default payload version must be declared"
    end

    for {version, contract} <- versions do
      verify_example!(contract, owner, path ++ [:payload_version, version])
    end

    keys = Map.keys(versions)
    required = for from <- keys, to <- keys, from != to, do: {from, to}
    declared = Enum.map(declaration.transforms, &{&1.from, &1.to})

    unless Enum.sort(required) == Enum.sort(declared) do
      raise DslError,
        module: owner,
        path: path,
        message: "declare exactly one transform for every ordered pair of payload versions"
    end
  end

  defp verify_example!(contract, owner, path) do
    case Payload.example(contract) do
      {:ok, data} ->
        case Payload.encode(contract, data, @example_timestamp) do
          {:ok, _bytes} ->
            :ok

          {:error, :invalid_payload_data} ->
            raise DslError,
              module: owner,
              path: path,
              message: "catalog example's encoded envelope exceeds the payload size limit"
        end

      {:error, :invalid_payload_data} ->
        raise DslError,
          module: owner,
          path: path,
          message: "catalog example must satisfy the payload contract unchanged"
    end
  end

  defp verify_type!("*", _owner, _path), do: :ok

  defp verify_type!(type, owner, path) do
    unless byte_size(type) <= 255 and Regex.match?(~r/\A[a-z0-9_]+(?:\.[a-z0-9_]+)*\z/, type) do
      raise DslError, module: owner, path: path, message: "invalid outbound event type"
    end
  end
end
