# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.SignedBodyProvider do
  @moduledoc false
  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-signature"},
      signed_timestamp: {{:body_field, "sent_at"}, 120, 20, 3}
    ]

  alias AshHooks.Provider.Event

  @impl true
  def handle_event(type, payload) do
    send(self(), {:signed_body_handled, payload})
    Event.build(type, payload)
  end
end
