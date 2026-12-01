# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.InboundSource, sections: [:inbound_source]
end
