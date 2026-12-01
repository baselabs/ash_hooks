# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Unknown do
  @moduledoc "The unknown error class: unrecognized failures inside ash_hooks."

  use Splode.ErrorClass, class: :unknown
end
