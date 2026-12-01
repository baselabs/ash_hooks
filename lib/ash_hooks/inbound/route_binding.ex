# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.RouteBinding do
  @moduledoc """
  Trusted host routing for one inbound declaration and authority. Tenant,
  scope and topic restrict where the delivery can go. A host may omit a
  constraint on a route that discovers it from authenticated evidence.

  Supply this struct through direct ingress context or the Plug's trusted
  resolver. Never populate it from unsigned request parameters.
  """

  @enforce_keys [:declaration, :authority]
  defstruct [:declaration, :authority, :tenant, :topic, scope: %{}]

  @type t :: %__MODULE__{
          declaration: atom(),
          authority: String.t(),
          tenant: term(),
          scope: %{optional(atom()) => term()},
          topic: String.t() | nil
        }
end
