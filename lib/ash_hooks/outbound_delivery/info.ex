# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundDelivery.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundDelivery, sections: [:outbound_delivery]
end
