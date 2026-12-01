defmodule AshHooks.InboundDelivery.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.InboundDelivery, sections: [:inbound_delivery]
end
