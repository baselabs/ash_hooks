# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.TestPerConnectionProvider do
  @moduledoc false

  @behaviour AshHooks.Provider

  def webhook_secret_scope, do: :per_connection
  def verify_signature(_raw_body, _ctx, _secret), do: :ok
  def parse_event_type(_payload), do: {:ok, :checked}

  def handle_event(event_type, payload),
    do: {:ok, %AshHooks.Provider.Event{type: event_type, payload: payload}}
end
