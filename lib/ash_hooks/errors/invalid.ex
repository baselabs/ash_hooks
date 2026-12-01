# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Errors.Invalid do
  @moduledoc "The invalid error class: the webhook input or its verification failed."

  use Splode.ErrorClass, class: :invalid
end
