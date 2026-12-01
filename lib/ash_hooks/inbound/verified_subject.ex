# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.VerifiedSubject do
  @moduledoc """
  A subject projected from authenticated input. Its kind is declared by the
  provider and its UTF-8 identifier is at most 256 bytes.
  """

  @enforce_keys [:kind, :id]
  defstruct [:kind, :id]

  @type t :: %__MODULE__{kind: atom(), id: String.t()}
end
