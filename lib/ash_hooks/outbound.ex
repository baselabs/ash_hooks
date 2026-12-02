# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Outbound do
  @moduledoc """
  Configuration for one outbound declaration in the `AshHooks` DSL.

  Use `AshHooks.Info.outbound/2` to inspect the resolved declaration.
  """

  defstruct [
    :__identifier__,
    :name,
    :signing_mode,
    :subscriptions,
    :deliveries,
    :description,
    :payload_schema,
    :example,
    :version,
    :payload_versions,
    :events,
    :wildcard,
    wire_id: :fact,
    entities: [],
    __spark_metadata__: nil
  ]

  @doc false
  def default_wildcard(%__MODULE__{wire_id: :fact, wildcard: nil} = declaration),
    do: {:ok, %{declaration | wildcard: :include}}

  def default_wildcard(declaration), do: {:ok, declaration}

  @type t :: %__MODULE__{
          name: atom(),
          signing_mode: :legacy | :dual | :standard,
          subscriptions: module() | nil,
          deliveries: module() | nil,
          description: String.t() | nil,
          payload_schema: term() | nil,
          example: String.t() | nil,
          version: pos_integer(),
          payload_versions: %{optional(pos_integer()) => {module(), atom()}} | nil,
          events: module() | nil,
          wire_id: :fact | :derived,
          wildcard: :include | :exclude,
          entities: list(),
          __spark_metadata__: term()
        }
end
