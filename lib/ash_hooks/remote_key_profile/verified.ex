# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.RemoteKeyProfile.Verified do
  @moduledoc """
  The authenticated source, message identity, and verified payload returned
  by `AshHooks.RemoteKeyProfile.verify/4`.

  `source` is the signed SNS topic ARN or the enrolled JWS issuer and audience.
  `identity` matches the identity Ingress derives for the same message.
  `payload` contains the verified JWS claims, or only the SNS envelope fields
  the signature covers (for example `Type`, `MessageId`, `TopicArn`,
  `Message`, `Timestamp`, and `Subject`, `SubscribeURL` or `Token` when
  signed). Unsigned SNS fields such as `MessageAttributes` and
  `UnsubscribeURL` are never included.
  """

  @derive {Inspect, except: [:payload]}
  @enforce_keys [:profile, :format, :source, :identity, :signed_at_ms, :payload]
  defstruct @enforce_keys

  @type json_object :: %{String.t() => json_value()}
  @type json_value :: json_object() | [json_value()] | String.t() | number() | boolean() | nil

  @type t :: %__MODULE__{
          profile: atom(),
          format: :x509 | :jwks,
          source: String.t() | {String.t(), String.t()},
          identity: String.t(),
          signed_at_ms: non_neg_integer() | nil,
          payload: json_object()
        }
end
