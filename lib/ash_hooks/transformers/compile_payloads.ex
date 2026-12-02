# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Transformers.CompilePayloads do
  @moduledoc false

  use Spark.Dsl.Transformer

  alias AshHooks.{Outbound, Payload}
  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  @impl true
  def transform(state) do
    owner = Transformer.get_persisted(state, :module)

    contracts =
      state
      |> Transformer.get_entities([:webhooks])
      |> Enum.filter(&is_struct(&1, Outbound))
      |> Map.new(fn declaration ->
        {declaration.name, compile_versions(declaration, owner)}
      end)

    {:ok, Transformer.persist(state, :ash_hooks_payloads, contracts)}
  end

  defp compile_versions(declaration, owner) do
    Map.new(declaration.payload_versions, fn version ->
      {version.version, compile_version(declaration.name, version, owner)}
    end)
  end

  defp compile_version(name, version, owner) do
    Payload.compile(Atom.to_string(name), version)
  rescue
    error in ArgumentError ->
      raise DslError,
        module: owner,
        path: [:webhooks, :outbound, name, :payload_version, version.version],
        message: Exception.message(error)
  end
end
