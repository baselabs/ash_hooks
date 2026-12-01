# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundOutbox.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundOutbox, sections: [:outbox]
end
