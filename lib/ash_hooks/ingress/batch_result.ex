# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Ingress.BatchResult do
  @moduledoc """
  Counts from an authenticated member envelope, without identities or receipt rows.

  Admitted and duplicate counts reflect confirmed durable outcomes. Retryable
  members may include an interrupted transaction whose commit could not be
  confirmed by the caller. On receipt-only routes, retryable counts can also
  include admitted or duplicate members that still require handling. Retrying
  reuses the same member identity.
  """

  defstruct admitted: 0, duplicates: 0, refused: 0, retryable: 0, reason: nil

  @type reason ::
          :dependency_unavailable | :malformed_payload | :unknown_source | :stale_timestamp
  @type t :: %__MODULE__{
          admitted: 0..100,
          duplicates: 0..100,
          refused: 0..100,
          retryable: 0..100,
          reason: reason() | nil
        }
  @type outcome :: {:ok, t()} | {:error, Exception.t()}

  @doc false
  def add(result, :admitted, count), do: %{result | admitted: result.admitted + count}

  def add(result, :duplicates, count), do: %{result | duplicates: result.duplicates + count}

  def add(result, :dependency_unavailable, count) when count > 0 do
    %{result | retryable: result.retryable + count, reason: :dependency_unavailable}
  end

  def add(result, _outcome, 0), do: result

  def add(result, refusal, count) do
    %{result | refused: result.refused + count, reason: reason(result.reason, refusal)}
  end

  defp reason(:dependency_unavailable, _refusal), do: :dependency_unavailable
  defp reason(:malformed_payload, _refusal), do: :malformed_payload
  defp reason(old, :unknown_source) when not is_nil(old), do: old
  defp reason(_old, refusal), do: refusal
end
