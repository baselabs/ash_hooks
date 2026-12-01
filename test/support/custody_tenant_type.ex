# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.CustodyTenantType do
  @moduledoc false
  use Ash.Type.NewType, subtype_of: :integer
end
