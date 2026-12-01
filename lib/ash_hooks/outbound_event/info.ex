# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundEvent.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundEvent, sections: [:outbound_event]
end
