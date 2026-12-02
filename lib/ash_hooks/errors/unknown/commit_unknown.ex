# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Unknown.CommitUnknown do
  @moduledoc "The key lifecycle transaction may have committed."

  use Splode.Error, fields: [:operation, :issued_ref], class: :unknown

  @impl true
  def message(_error), do: "the webhook key lifecycle commit outcome is unknown"
end
