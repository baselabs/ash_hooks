# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.EnrollmentRef do
  @moduledoc """
  The host resolver's immutable enrollment reference. The tenant and scope
  name its canonical ledger destination. Ingress validates each field and
  checks the revision against the tenant's authoritative source.
  """

  @enforce_keys [:id, :revision, :authority, :provider_alias]
  defstruct [:id, :revision, :authority, :provider_alias, :tenant, scope: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          revision: pos_integer(),
          authority: String.t(),
          provider_alias: atom(),
          tenant: term(),
          scope: %{optional(atom()) => term()}
        }
end
