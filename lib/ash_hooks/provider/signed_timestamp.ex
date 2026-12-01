# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Provider.SignedTimestamp do
  @moduledoc """
  A timestamp projected by a successful verifier from the bytes it authenticated.

  `unix_ms` is an integer count of milliseconds since 1970-01-01T00:00:00Z.
  `facts` follows the same bounded JSON contract as `verify_signature/3`.
  Ingress uses the timestamp for admission and persists only opted-in facts.
  """

  @enforce_keys [:unix_ms]
  defstruct [:unix_ms, :facts]

  @type t :: %__MODULE__{unix_ms: 0..253_402_300_799_999, facts: map() | nil}
  @type coverage ::
          {:body | :protected_header, :unix_epoch, pos_integer(), non_neg_integer(),
           non_neg_integer()}
  @type policy :: {:signed_timestamp, pos_integer(), non_neg_integer(), pos_integer()}

  @max_age 7 * 24 * 60 * 60
  @max_skew 5 * 60
  @max_retention 30 * 24 * 60 * 60
  @max_unix_ms 253_402_300_799_999

  defguardp window?(age, skew)
            when is_integer(age) and age in 1..@max_age and
                   is_integer(skew) and skew in 0..@max_skew

  @doc false
  def valid_protocol?({origin, :unix_epoch, age, skew, allowance})
      when origin in [:body, :protected_header] and window?(age, skew) and
             is_integer(allowance) and allowance in 0..@max_skew,
      do: true

  def valid_protocol?(_), do: false

  @doc false
  def valid_policy?({:signed_timestamp, age, skew, retention})
      when window?(age, skew) and is_integer(retention) and retention in 1..@max_retention,
      do: true

  def valid_policy?(_), do: false

  @doc false
  def valid_time?(time), do: is_integer(time) and time in 0..@max_unix_ms

  @doc false
  def fresh?(unix_ms, now_ms, {:signed_timestamp, age, skew, _retention}) do
    unix_ms >= now_ms - age * 1_000 and unix_ms <= now_ms + skew * 1_000
  end
end
