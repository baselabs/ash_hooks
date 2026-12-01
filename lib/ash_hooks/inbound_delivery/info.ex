# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundDelivery.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.InboundDelivery, sections: [:inbound_delivery]
end
