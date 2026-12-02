# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Invalid.RolledUnderneath do
  @moduledoc "The owner's current reference changed before the key lifecycle write."

  use Splode.Error, fields: [], class: :invalid

  @impl true
  def message(_error), do: "the current webhook key reference changed"
end
