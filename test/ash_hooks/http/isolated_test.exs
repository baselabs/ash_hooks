# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Http.IsolatedTest do
  use ExUnit.Case, async: true

  alias AshHooks.Http.Isolated

  test "returns the work's value and leaves a trapping caller's mailbox empty" do
    Process.flag(:trap_exit, true)

    assert {:ok, :value} = Isolated.run(fn -> :value end, 1_000)

    refute_receive _any, 100
  end

  test "raises, exits and throws in the caller as the work did" do
    assert_raise ArgumentError, "bad", fn ->
      Isolated.run(fn -> raise ArgumentError, "bad" end, 1_000)
    end

    assert catch_exit(Isolated.run(fn -> exit(:gone) end, 1_000)) == :gone
    assert catch_throw(Isolated.run(fn -> throw(:thrown) end, 1_000)) == :thrown
  end

  test "a timeout kills the worker, and nothing it sends later reaches the caller" do
    test = self()

    work = fn ->
      send(test, {:worker, self()})
      Process.sleep(200)
      :late
    end

    assert :timeout = Isolated.run(work, 50)
    assert_received {:worker, worker}
    refute Process.alive?(worker)

    refute_receive _any, 400
  end
end
