defmodule AshHooks.OutboundOutbox.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.OutboundOutbox, sections: [:outbox]
end
