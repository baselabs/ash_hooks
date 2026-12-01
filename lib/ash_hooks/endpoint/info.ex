# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Endpoint.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.Endpoint, sections: [:endpoint]
end
