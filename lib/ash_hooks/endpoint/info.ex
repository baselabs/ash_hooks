defmodule AshHooks.Endpoint.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.Endpoint, sections: [:endpoint]
end
