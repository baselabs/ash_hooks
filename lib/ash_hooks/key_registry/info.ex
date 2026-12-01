defmodule AshHooks.KeyRegistry.Info do
  @moduledoc false
  use Spark.InfoGenerator, extension: AshHooks.KeyRegistry, sections: [:key_registry]
end
