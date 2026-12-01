# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.SignedTimestamp do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias AshHooks.{Inbound, Provider}
  alias AshHooks.Provider.SignedTimestamp
  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  def verify(state) do
    for %Inbound{replay_protection: {:signed_timestamp, _, _, _}} = inbound <-
          Verifier.get_entities(state, [:webhooks]),
        message = refusal(state, inbound) do
      raise DslError,
        module: Verifier.get_persisted(state, :module),
        path: [:webhooks, :inbound, inbound.name],
        message: message
    end

    :ok
  end

  defp refusal(state, inbound) do
    cond do
      not SignedTimestamp.valid_policy?(inbound.replay_protection) ->
        "signed timestamp age, future skew or retention exceeds the package bounds"

      inbound.replay_window_seconds != nil ->
        "signed timestamp replay protection cannot use replay_window_seconds"

      not insertion_time?(state) ->
        "signed timestamp replay protection requires inserted_at with non-null UTC microseconds"

      true ->
        check_providers(providers(inbound), inbound)
    end
  end

  defp insertion_time?(state) do
    Enum.any?(Verifier.get_entities(state, [:attributes]), fn attribute ->
      match?(%{name: :inserted_at, type: Ash.Type.UtcDatetimeUsec, allow_nil?: false}, attribute)
    end)
  end

  defp check_providers([], _inbound),
    do: "signed timestamp provider must be in the source allowlist"

  defp check_providers(providers, inbound),
    do: Enum.find_value(providers, &provider_refusal(&1, inbound))

  defp providers(%{source_record: nil, provider: provider}), do: [provider]

  defp providers(%{source_record: source, provider: pinned}) do
    Code.ensure_compiled!(source)

    source
    |> Extension.get_opt([:inbound_source], :providers, [])
    |> Keyword.values()
    |> Enum.filter(&(is_nil(pinned) or &1 == pinned))
  end

  defp provider_refusal(provider, inbound) do
    with {:module, ^provider} <- Code.ensure_compiled(provider),
         true <- function_exported?(provider, :verify_signature, 3),
         coverage = Provider.signed_timestamp_coverage(provider),
         true <- SignedTimestamp.valid_protocol?(coverage) do
      below_protocol_limits(provider, inbound, coverage)
    else
      _ -> "#{inspect(provider)} must declare covered signed timestamp origin and protocol limits"
    end
  end

  defp below_protocol_limits(provider, inbound, coverage) do
    {:signed_timestamp, age, skew, retention} = inbound.replay_protection
    {_, :unix_epoch, max_age, max_skew, allowance} = coverage

    cond do
      inbound.verification_keys == :local and function_exported?(provider, :handshake, 1) ->
        "signed timestamp replay protection cannot use a provider that implements handshake/1"

      age > max_age or skew > max_skew ->
        "signed timestamp age or future skew exceeds #{inspect(provider)}'s protocol limits"

      retention < age + skew + allowance ->
        "signed timestamp retention must cover age plus future skew plus the clock allowance (#{allowance}s)"

      true ->
        retry_horizon_refusal(provider, inbound, allowance, retention)
    end
  end

  defp retry_horizon_refusal(provider, %{delivery: {:members, _}}, allowance, retention) do
    if function_exported?(provider, :member_retry_horizon, 0) do
      case provider.member_retry_horizon() do
        seconds when is_integer(seconds) and seconds >= 0 and seconds + allowance <= retention ->
          nil

        _ ->
          "member receipt retention must cover the provider retry horizon plus the clock allowance"
      end
    end
  end

  defp retry_horizon_refusal(_provider, _inbound, _allowance, _retention), do: nil
end
