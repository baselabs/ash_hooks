# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Http.Isolated do
  @moduledoc false

  # Runs blocking egress work (an :httpc exchange, a DNS lookup) in a
  # process of its own so the caller's mailbox only ever sees the result.
  #
  # The worker is monitored, never linked: a caller that traps exits gets
  # no {:EXIT, worker, :normal}, and a raise, exit or throw inside the work
  # is caught there and raised again in the caller, as if the work had run
  # in place (no crash report carries its arguments). The worker replies
  # through a one-shot alias. On timeout the alias is deactivated, the
  # worker is killed and its :DOWN awaited, and a reply that arrived before
  # that is still taken; nothing the worker or anything it addressed sends
  # afterwards can reach the caller. A guardian started by the worker kills
  # it when the caller dies first, so a worker blocked in a call with no
  # timeout of its own never outlives the process that was waiting for it.
  # The wait is clamped to the longest timeout `receive` accepts.

  @max_wait 4_294_967_295

  @spec run((-> result), non_neg_integer()) :: {:ok, result} | :timeout when result: term()
  def run(work, wait) do
    caller = self()
    reply = Process.alias([:reply])

    {worker, monitor} =
      spawn_monitor(fn ->
        worker = self()
        spawn(fn -> guard(caller, worker) end)
        send(reply, {reply, outcome(work)})
      end)

    await(reply, monitor, min(wait, @max_wait), fn ->
      Process.unalias(reply)
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
      end

      await(reply, monitor, 0, fn -> :timeout end)
    end)
  end

  defp guard(caller, worker) do
    caller_monitor = Process.monitor(caller)
    worker_monitor = Process.monitor(worker)

    receive do
      {:DOWN, ^caller_monitor, :process, ^caller, _reason} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_monitor, :process, ^worker, _reason} -> :ok
    end
  end

  defp outcome(work) do
    {:returned, work.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  defp await(reply, monitor, wait, on_timeout) do
    receive do
      {^reply, outcome} ->
        Process.demonitor(monitor, [:flush])
        settle(outcome)
    after
      wait -> on_timeout.()
    end
  end

  defp settle({:returned, value}), do: {:ok, value}
  defp settle({:raised, kind, reason, stacktrace}), do: :erlang.raise(kind, reason, stacktrace)
end
