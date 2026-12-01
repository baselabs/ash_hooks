# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.BindingEvidence do
  @moduledoc """
  Authentication evidence for source and topic binding. With independent
  coverage, the host supplies this as transient `:host_context` only after
  independently authenticating the exact body and destination. The
  destination must be the complete canonical enrolled route. The provider
  explicitly accepts the evidence with `assert_source_binding/2`.

  With covered projections, ingress constructs the evidence after signature
  verification and the destination is nil.
  """

  alias AshHooks.Inbound.{RouteBinding, VerifiedSubject}

  @enforce_keys [:subject, :body_sha256]
  defstruct [:subject, :body_sha256, :topic, :destination]

  @type t :: %__MODULE__{
          subject: VerifiedSubject.t(),
          body_sha256: <<_::256>>,
          topic: String.t() | nil,
          destination: RouteBinding.t() | nil
        }
end
