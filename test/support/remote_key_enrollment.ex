# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.RemoteKeyEnrollment do
  @moduledoc false
  @behaviour AshHooks.RemoteKeyProfile.Enrollment

  def put(profile, values), do: Process.put({__MODULE__, profile}, values)

  @impl true
  def enrollment(profile) do
    case Process.get({__MODULE__, profile}) do
      callback when is_function(callback, 0) -> callback.()
      values -> values
    end
  end
end
