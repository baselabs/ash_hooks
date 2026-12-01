# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Type.EventType do
  @moduledoc "The outbound event type stored verbatim in webhook ledgers."

  use Ash.Type.NewType,
    subtype_of: :string,
    constraints: [
      min_length: 1,
      max_length: 255,
      length_count: :bytes,
      trim?: false,
      allow_empty?: true
    ]

  @expression_error {:error, "event type requires a literal value"}

  @impl Ash.Type
  def apply_constraints(value, constraints) when is_binary(value) do
    cond do
      not String.valid?(value) -> {:error, "event type must be valid UTF-8"}
      String.trim(value) != value -> {:error, "event type must not have surrounding whitespace"}
      true -> super(value, constraints)
    end
  end

  def apply_constraints(value, constraints), do: super(value, constraints)

  @impl Ash.Type
  def cast_atomic(value, constraints) do
    if Ash.Expr.expr?(value) do
      @expression_error
    else
      with {:ok, value} <- cast_input(value, constraints), do: {:atomic, value}
    end
  end

  @impl Ash.Type
  def apply_atomic_constraints(value, constraints) do
    if Ash.Expr.expr?(value), do: @expression_error, else: apply_constraints(value, constraints)
  end

  @doc false
  def valid?(value) do
    is_binary(value) and match?({:ok, ^value}, Ash.Type.cast_input(__MODULE__, value))
  end
end
