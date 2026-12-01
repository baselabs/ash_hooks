# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboundAttempt.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundAttempt, sections: [:outbound_attempt]
end
