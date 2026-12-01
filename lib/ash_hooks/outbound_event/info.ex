defmodule AshHooks.OutboundEvent.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundEvent, sections: [:outbound_event]
end
