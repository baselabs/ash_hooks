# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.VerifiedMember do
  @moduledoc """
  A provider's projection of one object in a verified envelope.

  `index` is its zero-based position in the array covered by
  `verification_coverage/0`. `subject` and optional `topic` describe the
  signed destination. `stable_fields` lists the signed object keys that
  make up the stable event, including null values and excluding protocol
  retry metadata. Ingress reads those keys from the referenced object.
  `facts` contains only bounded facts about this member.
  """

  alias AshHooks.Inbound.VerifiedSubject

  @enforce_keys [:index, :subject, :stable_fields]
  defstruct [:index, :subject, :topic, :stable_fields, facts: %{}]

  @type t :: %__MODULE__{
          index: 0..99,
          subject: VerifiedSubject.t(),
          topic: String.t() | nil,
          stable_fields: [String.t()],
          facts: map()
        }
end
