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

  alias AshHooks.Provider.{Event, Scheme}

  @impl true
  def signed_timestamp_coverage, do: Scheme.signed_timestamp_coverage(__ash_hooks_scheme__())

  @impl true
  def verify_signature(
        body,
        %{host_context: {:verify_after, owner, ref, timeout}} = context,
        %AshHooks.Custody.Key{ref: ref} = key
      ) do
    send(owner, {:source_read, self()})

    receive do
      :verify -> super(body, context, key)
    after
      timeout -> raise "timed out waiting to verify the source snapshot"
    end
  end

  def verify_signature(body, context, key), do: super(body, context, key)

  @impl true
  def handle_event(type, payload) do
    send(self(), {:signed_body_handled, payload})
    Event.build(type, payload)
  end
end
