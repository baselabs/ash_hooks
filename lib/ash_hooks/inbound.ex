# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound do
  @moduledoc """
  Configuration for one inbound webhook declaration.

  Values are built by the `AshHooks` DSL and exposed through
  `AshHooks.Info.inbound/2`; applications do not construct this struct
  directly.
  """

  defstruct [
    :__identifier__,
    :name,
    :provider,
    :source_record,
    :source_alias,
    :custody_authority,
    :body_format,
    :secret,
    :previous_secret,
    :paused,
    :event_id,
    :source_binding,
    :replay_window_seconds,
    verification_keys: :local,
    verified_control: :manual,
    source_resolution: :route,
    event_context: :legacy,
    delivery: :single,
    payload_retention: :ledger,
    admission_timeout_ms: 4_500,
    replay_protection: :legacy,
    entities: [],
    __spark_metadata__: nil
  ]

  @typedoc "A compiled inbound webhook declaration."
  @type t :: %__MODULE__{
          name: atom(),
          provider: module() | nil,
          source_record: module() | nil,
          source_alias: atom() | nil,
          source_resolution: :route | {:verified, mfa()},
          event_context: :legacy | :verified_facts,
          verified_control: :manual | {:confirm_subscription, atom()},
          delivery: :single | {:members, 1..100},
          payload_retention: :ledger | :none,
          admission_timeout_ms: 1..4_500,
          custody_authority: {:installation | :tenant, module(), AshHooks.Custody.kind()} | nil,
          body_format: :json | :form | nil,
          secret: term(),
          previous_secret: term(),
          paused: term(),
          event_id: (map() | list() -> term()) | nil,
          replay_protection:
            :legacy | :durable_identity | :retired | AshHooks.Provider.SignedTimestamp.policy(),
          source_binding: :authenticated | nil,
          replay_window_seconds: non_neg_integer() | nil,
          verification_keys: :local | {:remote, atom()} | {:custody, mfa()},
          entities: list(),
          __spark_metadata__: term()
        }
end
