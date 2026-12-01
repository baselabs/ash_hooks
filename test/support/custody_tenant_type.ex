# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.CustodyTenantType do
  @moduledoc false
  use Ash.Type.NewType, subtype_of: :integer
end
