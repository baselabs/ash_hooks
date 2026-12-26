# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Egress.Destination do
  @moduledoc """
  The enrolled authority and path constraints that egress checks before each send.

  Build it with `AshHooks.Egress.destination/2`. The scheme, lowercase host,
  explicit port, and escaped path prefix bind every send. `certificate_pin`
  optionally constrains the normally verified TLS leaf. `id` is the
  supplied opaque telemetry identifier. `private_ranges` lists the CIDR ranges
  that replace public address validation, or is `nil`. Use `allow_http: true` in
  production only with `private_ranges`. Only controlled tests should enroll
  with `validate_destination: false`.

  Each request checks its effective URL against these fields before network
  I/O. The fields can be stored and reconstructed without an open connection.
  A reconstructed destination is trusted enrollment data. Each send refuses
  `private_ranges` outside private space, but accepts any range within it, so
  take the ranges from operator configuration and never from a tenant or user.
  """

  @enforce_keys [:scheme, :host, :port, :path_prefix]
  defstruct [
    :scheme,
    :host,
    :port,
    :path_prefix,
    :certificate_pin,
    :id,
    :fixture_port,
    :private_ranges,
    allow_http: false,
    validate_destination: true
  ]

  @type t :: %__MODULE__{
          scheme: String.t(),
          host: String.t(),
          port: pos_integer(),
          path_prefix: String.t(),
          certificate_pin: term(),
          id: term(),
          fixture_port: pos_integer() | nil,
          private_ranges: [String.t()] | nil,
          allow_http: boolean(),
          validate_destination: boolean()
        }
end
