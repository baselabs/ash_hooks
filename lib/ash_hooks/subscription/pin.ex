# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Subscription.Pin do
  @moduledoc "A typed map that pins one outbound event type to a payload version."

  alias AshHooks.Type.EventType

  use Ash.Type.NewType,
    subtype_of: :map,
    constraints: [
      fields: [
        event_type: [type: EventType, allow_nil?: false],
        version: [type: :integer, allow_nil?: false, constraints: [min: 1]]
      ]
    ]

  @impl Ash.Type
  def apply_constraints_array(values, constraints) do
    with {:ok, pins} <- super(values, constraints) do
      if Enum.uniq_by(pins, & &1.event_type) == pins do
        {:ok, pins}
      else
        {:error, "payload pins must have distinct event types"}
      end
    end
  end
end
