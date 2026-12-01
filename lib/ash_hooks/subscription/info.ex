defmodule AshHooks.Subscription.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.Subscription, sections: [:subscription]
end
