# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.RemoteKeys do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias AshHooks.{ConfirmationPolicy, Inbound, Provider, RemoteKeyProfile}
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.VerificationKeys.Source, as: RemoteSource
  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  def verify(state) do
    for %Inbound{} = inbound <- Verifier.get_entities(state, [:webhooks]),
        message = refusal(state, inbound) || control_refusal(state, inbound) do
      raise DslError,
        module: Verifier.get_persisted(state, :module),
        path: [:webhooks, :inbound, inbound.name],
        message: message
    end

    :ok
  end

  defp refusal(_state, %{verification_keys: :local, source_record: nil}), do: nil

  defp refusal(_state, %{verification_keys: :local, source_record: source}) do
    if RemoteSource.enabled?(source), do: "remote_verification requires verification_keys :remote"
  end

  defp refusal(_state, %{verification_keys: {:custody, _}}), do: nil

  defp refusal(state, %{verification_keys: {:remote, name}} = inbound) do
    profile = profile(state, name)

    cond do
      is_nil(profile) ->
        "verification_keys must reference a declared remote_key_profile"

      inbound.secret || inbound.previous_secret ->
        "remote verification cannot use secret or previous_secret"

      profile.format == :jwks and inbound.body_format != nil ->
        "remote JWS verification uses the provider's JWS payload decoder"

      not protected_replay?(inbound.replay_protection) ->
        "remote verification requires signed timestamp or durable identity replay protection"

      profile.format == :x509 ->
        x509_refusal(state, inbound, profile)

      true ->
        provider_or_source_refusal(state, inbound, profile)
    end
  end

  defp x509_refusal(state, inbound, profile) do
    cond do
      not match?({:signed_timestamp, _, _, _}, inbound.replay_protection) ->
        "X.509 verification requires signed timestamp replay protection"

      inbound.delivery != :single or inbound.body_format != nil or inbound.event_id != nil ->
        "X.509 verification owns single delivery decoding and signed receipt identity"

      true ->
        x509_binding_refusal(state, inbound, profile)
    end
  end

  defp x509_binding_refusal(state, inbound, profile) do
    cond do
      inbound.source_resolution == :route and inbound.source_record != nil ->
        "X.509 source records require verified source resolution"

      inbound.source_resolution == :route and scoped?(state) ->
        "tenant and scope routes require verified source resolution"

      duplicate_topics?(state, inbound, profile) ->
        "X.509 declaration-only routes require distinct enrolled topics"

      not x509_provider?(inbound.provider) ->
        "X.509 verification requires a generated SNS v2 verifier and decoder"

      true ->
        nil
    end
  end

  defp scoped?(state) do
    Verifier.get_option(state, [:multitenancy], :strategy) != nil or
      Verifier.get_option(state, [:inbound_delivery], :scope_identity, []) != []
  end

  defp duplicate_topics?(_state, _inbound, %{enrollment: module}) when not is_nil(module),
    do: false

  defp duplicate_topics?(state, inbound, profile) do
    Enum.any?(Verifier.get_entities(state, [:webhooks]), fn
      %Inbound{
        name: name,
        verification_keys: {:remote, profile_name},
        source_resolution: resolution
      }
      when name != inbound.name and (resolution == :route or inbound.source_resolution == :route) ->
        case profile(state, profile_name) do
          %{format: :x509, enrollment: nil, topics: topics} ->
            Enum.any?(topics, &(&1 in profile.topics))

          _ ->
            false
        end

      _ ->
        false
    end)
  end

  defp x509_provider?(provider) do
    with {:module, ^provider} <- Code.ensure_compiled(provider),
         false <- Provider.byte_secret_callback?(provider),
         true <- function_exported?(provider, :__ash_hooks_scheme__, 0),
         true <- Provider.generated_callback?(provider, {:verify_signature, 3}),
         true <- Provider.generated_callback?(provider, {:decode_payload, 1}),
         false <- function_exported?(provider, :decode_payload, 2) do
      match?(%{signature: {:sns_v2, _}}, provider.__ash_hooks_scheme__())
    else
      _ -> false
    end
  end

  defp control_refusal(_state, %{verified_control: :manual}), do: nil

  defp control_refusal(state, %{verification_keys: {:remote, name}} = inbound) do
    with %{format: :x509} <- profile(state, name),
         {:confirm_subscription, policy_name} <- inbound.verified_control,
         %ConfirmationPolicy{} = policy <-
           Enum.find(
             Verifier.get_entities(state, [:webhooks]),
             &(is_struct(&1, ConfirmationPolicy) and &1.name == policy_name)
           ) do
      ConfirmationPolicy.refusal(state, policy)
    else
      _ -> "verified_control must reference a declared policy on an X.509 route"
    end
  end

  defp control_refusal(_state, _inbound),
    do: "verified_control requires an X.509 remote key profile"

  defp profile(state, name) do
    state
    |> Verifier.get_entities([:webhooks])
    |> Enum.find(&(is_struct(&1, RemoteKeyProfile) and &1.name == name))
  end

  defp protected_replay?(:durable_identity), do: true
  defp protected_replay?({:signed_timestamp, _, _, _}), do: true
  defp protected_replay?(_), do: false

  defp provider_or_source_refusal(state, inbound, profile) do
    case enrollment_for_resolution(state, inbound, profile) do
      nil -> provider_refusal(inbound, profile)
      message -> message
    end
  end

  defp enrollment_for_resolution(_state, %{source_resolution: {:verified, _}}, profile) do
    if is_nil(profile.enrollment) and is_nil(profile.audience),
      do: "a verification-first remote_key_profile requires an authenticated audience"
  end

  defp enrollment_for_resolution(state, inbound, profile),
    do: enrollment_refusal(state, inbound.source_record, profile)

  defp enrollment_refusal(state, nil, profile) do
    cond do
      is_nil(profile.enrollment) and is_nil(profile.audience) ->
        "a declaration-only remote_key_profile requires an authenticated audience"

      Verifier.get_option(state, [:multitenancy], :strategy) != nil or
          Verifier.get_option(state, [:inbound_delivery], :scope_identity, []) != [] ->
        "tenant and scope routes require a keyless source_record with an enrolled audience"

      duplicate_binding?(state, profile) ->
        "declaration-only remote profiles require a distinct issuer and audience per enrollment"

      true ->
        nil
    end
  end

  defp enrollment_refusal(state, source, _profile) do
    cond do
      not RemoteSource.enabled?(source) ->
        "remote verification requires source_record remote_verification :on"

      not Storage.compatible?(state, source) or
          Storage.declaration(state) != Storage.declaration(source) ->
        "remote source and ledger require the same transactional repository"

      true ->
        nil
    end
  end

  defp duplicate_binding?(_state, %{enrollment: module}) when not is_nil(module), do: false

  defp duplicate_binding?(state, profile) do
    count =
      for %Inbound{verification_keys: {:remote, name}, source_record: nil} <-
            Verifier.get_entities(state, [:webhooks]),
          %{format: :jwks, enrollment: nil} = other <- [profile(state, name)],
          other.issuer == profile.issuer,
          other.audience == profile.audience,
          reduce: 0 do
        count -> count + 1
      end

    count > 1
  end

  defp provider_refusal(inbound, profile) do
    case providers(inbound) do
      [] ->
        "remote provider must be in the source allowlist"

      providers ->
        Enum.find_value(providers, &check_provider(&1, profile))
    end
  end

  defp providers(%{source_record: nil, provider: provider}), do: [provider]

  defp providers(%{source_record: source, provider: pinned}) do
    Code.ensure_compiled!(source)

    source
    |> Extension.get_opt([:inbound_source], :providers, [])
    |> Keyword.values()
    |> Enum.filter(&(is_nil(pinned) or &1 == pinned))
  end

  defp check_provider(provider, profile) do
    with {:module, ^provider} <- Code.ensure_compiled(provider),
         false <- Provider.byte_secret_callback?(provider),
         true <- function_exported?(provider, :verify_signature, 3),
         true <- function_exported?(provider, :verification_key_selector, 2),
         true <- Provider.remote_key_algorithm(provider) in profile.algorithms do
      nil
    else
      _ ->
        "remote provider must select a key ID, pin an allowed JWS algorithm and use only the supplied public key"
    end
  end
end
