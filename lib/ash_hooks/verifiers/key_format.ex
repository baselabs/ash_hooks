# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.KeyFormat do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias AshHooks.KeyFormat
  alias AshHooks.KeyRegistry.Storage
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(state) do
    format = Storage.option(state, :key_format)
    if format, do: Code.ensure_compiled(format)

    case KeyFormat.prefixes(format) do
      {:ok, _} ->
        :ok

      :error ->
        {:error,
         DslError.exception(
           module: Verifier.get_persisted(state, :module),
           path: [Storage.section(state), :key_format],
           message:
             "requires an AshHooks.KeyFormat with disjoint vendor prefixes of at least " <>
               "four bytes, each containing a character outside the standard Base64 alphabet"
         )}
    end
  end
end
