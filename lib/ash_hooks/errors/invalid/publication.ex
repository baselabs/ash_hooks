# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Invalid.Publication do
  @moduledoc "A declared publication could not be accepted by the outbox."

  use Splode.Error, fields: [:reason], class: :invalid

  def message(error), do: "webhook publication refused: #{error.reason}"
end
