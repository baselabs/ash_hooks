# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.V2aSigner do
  @moduledoc """
  Host-owned Ed25519 signing for endpoint-bound Standard Webhooks deliveries.

  Declare the module with `endpoint.v2a_signer`. Sign the supplied 32-byte
  digest with pure Ed25519 and return one to four signatures in the desired
  order. Each signature carries a nonempty UTF-8 key reference of at most 255
  bytes. An external signer can keep its private key in a KMS or HSM. A host
  that holds a seed can use `AshHooks.Signing.sign_digest/2`.

  The callback runs outside the package database phases and shares the delivery
  attempt deadline. Return `:skip` to omit v2a for this delivery, or
  `{:error, :retry | :terminal}` to prevent the send and classify the attempt.
  """

  @type context :: %{
          delivery: struct(),
          endpoint: struct(),
          attempt: pos_integer(),
          event_id: String.t(),
          tenant: term(),
          custody_tenant: String.t() | nil,
          endpoint_id: String.t()
        }

  @type entry :: %{signature: <<_::512>>, key_ref: String.t()}

  @callback sign(digest :: <<_::256>>, context()) ::
              {:ok, [entry()]} | :skip | {:error, :retry | :terminal}
end
