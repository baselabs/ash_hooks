# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Subscription.Pin do
  @moduledoc "An embedded payload version pin for one outbound event type."

  use Ash.Resource, data_layer: :embedded

  alias AshHooks.Type.EventType

  attributes do
    attribute :event_type, EventType, allow_nil?: false, primary_key?: true, public?: true
    attribute :version, :integer, allow_nil?: false, public?: true, constraints: [min: 1]
  end
end
