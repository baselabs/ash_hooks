# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.RemoteKeyProfile.Enrollment do
  @moduledoc """
  Supplies an installation's remote key enrollment from local runtime configuration.

  Use `enrollment` on a named `remote_key_profile`. Return `topics` for an
  X.509 profile, or `url`, `issuer`, and optionally `audience` for a JWKS profile.
  A JWKS profile needs an audience when verification does not use a source
  record's enrolled audience. The DSL still declares the authority and trust policy.

  The callback can run on each verification, cache warm, or enrollment operation.
  Keep it local and bounded. Invalid results, raises, exits, and throws make the
  keys unavailable without using the returned values for network access.
  """

  @type values ::
          [topics: [String.t()]]
          | [url: String.t(), issuer: String.t(), audience: String.t() | nil]

  @doc "Returns the enrollment values for the declared profile name."
  @callback enrollment(profile :: atom()) :: values()
end
