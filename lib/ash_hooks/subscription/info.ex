# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Subscription.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.Subscription, sections: [:subscription]
end
