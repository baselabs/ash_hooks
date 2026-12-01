defmodule AshHooks.InboundSource.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.InboundSource, sections: [:inbound_source]
end
