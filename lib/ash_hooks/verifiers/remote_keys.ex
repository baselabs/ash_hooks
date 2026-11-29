defmodule AshHooks.Verifiers.RemoteKeys do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias AshHooks.{Inbound, Provider, RemoteKeyProfile}
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.VerificationKeys.Source, as: RemoteSource
  alias Spark.Dsl.{Extension, Verifier}
  alias Spark.Error.DslError

  def verify(state) do
    for %Inbound{} = inbound <- Verifier.get_entities(state, [:webhooks]),
        message = refusal(state, inbound) do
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

      inbound.body_format != nil ->
        "remote JWS verification uses the provider's JWS payload decoder"

      not protected_replay?(inbound.replay_protection) ->
        "remote verification requires signed timestamp or durable identity replay protection"

      true ->
        provider_or_source_refusal(state, inbound, profile)
    end
  end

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
    if is_nil(profile.audience),
      do: "a verification-first remote_key_profile requires an authenticated audience"
  end

  defp enrollment_for_resolution(state, inbound, profile),
    do: enrollment_refusal(state, inbound.source_record, profile)

  defp enrollment_refusal(state, nil, profile) do
    cond do
      is_nil(profile.audience) ->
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

  defp duplicate_binding?(state, profile) do
    count =
      for %Inbound{verification_keys: {:remote, name}, source_record: nil} <-
            Verifier.get_entities(state, [:webhooks]),
          other = profile(state, name),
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
