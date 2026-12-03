# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Contention do
  @moduledoc false

  @deadline_ms 2_000
  @spacing_ms 100
  @jitter_ms 50

  @spec run((-> result)) :: result when result: var
  def run(operation) do
    attempt(operation, System.monotonic_time(:millisecond) + @deadline_ms)
  end

  # Once the body starts, its hooks and the commit must never be replayed.
  def retry_transaction_begin(transaction, body) do
    started = make_ref()

    operation = fn ->
      Process.put(started, true)
      body.()
    end

    try do
      case run(fn -> transaction_result(transaction, operation, started) end) do
        {:sqlite_transaction_error, error, stacktrace, _started?} -> reraise error, stacktrace
        {:returned, result} -> result
      end
    after
      Process.delete(started)
    end
  end

  defp transaction_result(transaction, body, started) do
    {:returned, transaction.(body)}
  rescue
    error in Exqlite.Error ->
      {:sqlite_transaction_error, error, __STACKTRACE__, Process.get(started)}
  end

  defp attempt(operation, deadline) do
    result = operation.()
    delay = @spacing_ms + :rand.uniform(@jitter_ms + 1) - 1

    if retryable?(result) and System.monotonic_time(:millisecond) + delay < deadline do
      Process.sleep(delay)

      if System.monotonic_time(:millisecond) < deadline do
        attempt(operation, deadline)
      else
        result
      end
    else
      result
    end
  end

  @spec retryable?(term()) :: boolean()
  def retryable?(
        {:sqlite_transaction_error, %{statement: "BEGIN IMMEDIATE TRANSACTION"} = error,
         _stacktrace, nil}
      ),
      do: contention?(error)

  def retryable?({:error, error}), do: contention?(error)

  def retryable?(%Ash.BulkResult{status: :error, errors: [_ | _] = errors}),
    do: Enum.all?(errors, &contention?/1)

  def retryable?(_result), do: false

  defp contention?(%Ash.Error.Unknown{errors: [_ | _] = errors}),
    do: Enum.all?(errors, &contention?/1)

  defp contention?(%Ash.Error.Unknown.UnknownError{error: inner}) do
    text = if is_binary(inner), do: inner, else: inspect(inner)
    String.contains?(text, "Exqlite.Error") and sqlite_lock_error?(text)
  end

  # Exqlite returns this error directly when opening or committing a phase.
  defp contention?(%{__struct__: Exqlite.Error, message: message}) do
    sqlite_lock_error?(message)
  end

  defp contention?(_error), do: false

  defp sqlite_lock_error?(message) do
    down = String.downcase(message)
    String.contains?(down, "database busy") or String.contains?(down, "database is locked")
  end
end
