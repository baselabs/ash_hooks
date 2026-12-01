# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Unknown.ReplayStoreUnavailable do
  @moduledoc "The durable replay receipt could not be reserved or read. This failure is retryable."

  use Splode.Error, fields: [], class: :unknown

  @doc "Returns a diagnostic message for this exception."
  def message(_error), do: "webhook replay storage is unavailable"
end
