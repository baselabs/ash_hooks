# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Invalid.UnknownSource do
  @moduledoc "An inbound source could not be resolved. Telemetry reason: `:unknown_source`."

  use Splode.Error, fields: [], class: :invalid

  @doc "Returns a diagnostic message for this exception."
  def message(_error), do: "unknown webhook source"
end
