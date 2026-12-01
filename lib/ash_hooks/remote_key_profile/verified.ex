defmodule AshHooks.RemoteKeyProfile.Verified do
  @moduledoc """
  Evidence returned by `AshHooks.RemoteKeyProfile.verify/4`.

  `source` is the signed SNS topic ARN or the enrolled JWS issuer and audience.
  `identity` matches the identity Ingress derives for the same message.
  `payload` contains the verified JWS claims or the full SNS envelope. Only
  the fields covered by the SNS signature can be trusted. For example, SNS
  does not sign `UnsubscribeURL`.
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
