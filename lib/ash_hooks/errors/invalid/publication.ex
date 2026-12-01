# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Invalid.Publication do
  @moduledoc """
  A declared publication could not be accepted by the outbox.

  `AshHooks.Changes.Publish` returns this exception inside an Ash invalid
  error. Match the struct and inspect `:reason` for the outbox refusal atom.
  """

  use Splode.Error, fields: [:reason], class: :invalid

  @doc "Returns a diagnostic message for this exception."
  def message(error), do: "webhook publication refused: #{error.reason}"
end
