defmodule AshHooks.OutboundAttempt.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundAttempt, sections: [:outbound_attempt]
end
