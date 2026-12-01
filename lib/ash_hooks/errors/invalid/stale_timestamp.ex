# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Invalid.StaleTimestamp do
  @moduledoc """
  The timestamp carried by a windowed provider's signature falls outside the
  allowed replay window, or a JWS expiration or not-before claim rejects
  the current time.
  """

  use Splode.Error, fields: [:provider], class: :invalid

  def message(%{provider: provider}) when not is_nil(provider) do
    "webhook timestamp is outside the replay window for provider #{inspect(provider)}"
  end

  def message(_error), do: "webhook timestamp is outside the replay window"
end
