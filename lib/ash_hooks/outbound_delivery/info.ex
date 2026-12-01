defmodule AshHooks.OutboundDelivery.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundDelivery, sections: [:outbound_delivery]
end
