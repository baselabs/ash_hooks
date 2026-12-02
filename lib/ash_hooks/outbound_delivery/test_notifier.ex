# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundDelivery.TestNotifier do
  @moduledoc false

  use Ash.Notifier

  @impl true
  def notify(%{data: row, metadata: %{worker: worker}}) do
    unless Ash.DataLayer.in_transaction?(row.__struct__) do
      worker.enqueue_test_job(row, :committed)
    end

    :ok
  rescue
    _reason -> :ok
  catch
    _kind, _reason -> :ok
  end
end
