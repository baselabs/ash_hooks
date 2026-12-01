# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Verifiers.VerifiedSource do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias AshHooks.{Custody, Inbound, Provider}
  alias AshHooks.Inbound.VerifiedRouting
  alias AshHooks.InboundSource.VerifiedEnrollment
  alias AshHooks.KeyRegistry.Storage
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  def verify(state) do
    for %Inbound{} = inbound <- Verifier.get_entities(state, [:webhooks]),
        message =
          member_refusal(inbound) || facts_refusal(state, inbound) ||
            source_refusal(state, inbound) do
      raise DslError,
        module: Verifier.get_persisted(state, :module),
        path: [:webhooks, :inbound, inbound.name],
        message: message
    end

    :ok
  end

  defp facts_refusal(state, %{event_context: :verified_facts}) do
    if Verifier.get_option(state, [:inbound_delivery], :record_verified_facts, :off) != :on,
      do: "event_context :verified_facts requires inbound_delivery record_verified_facts :on"
  end

  defp facts_refusal(_state, _inbound), do: nil

  defp member_refusal(%{delivery: :single}), do: nil

  defp member_refusal(%{delivery: {:members, limit}} = inbound) do
    cond do
      limit > 100 or inbound.admission_timeout_ms > 4_500 ->
        "member delivery permits at most 100 members and 4,500 ms of admission"

      not match?({:verified, _}, inbound.source_resolution) ->
        "member delivery requires verified source resolution"

      inbound.event_context != :verified_facts or inbound.event_id != nil ->
        "member delivery requires verified facts and owns the event identity"

      inbound.replay_protection in [:legacy, :retired] ->
        "member delivery requires signed timestamp or durable identity replay protection"

      true ->
        nil
    end
  end

  defp source_refusal(state, %{source_resolution: {:verified, _}} = inbound) do
    record_refusal(state, inbound.source_record) || declaration_refusal(state, inbound)
  end

  defp source_refusal(_state, %{verification_keys: {:custody, _}}),
    do: "route-authority custody requires verified source resolution"

  defp source_refusal(_state, inbound) do
    cond do
      inbound.custody_authority || inbound.source_alias ->
        "custody_authority and source_alias require verified source resolution"

      inbound.source_record && VerifiedEnrollment.enabled?(inbound.source_record) ->
        "verified_enrollment requires verified source resolution"

      true ->
        nil
    end
  end

  defp record_refusal(state, record) do
    cond do
      is_nil(record) or not VerifiedEnrollment.enabled?(record) ->
        "verified source resolution requires source_record verified_enrollment :on"

      not Storage.compatible?(state, record) or
          Storage.declaration(state) != Storage.declaration(record) ->
        "verified source and ledger require the same transactional repository"

      true ->
        nil
    end
  end

  defp declaration_refusal(state, inbound) do
    cond do
      not pinned_provider?(inbound) ->
        "verified source resolution requires a provider and its pinned source_alias"

      inbound.secret || inbound.previous_secret || inbound.paused ->
        "verified source resolution uses authority keys and an enrolled source pause"

      inbound.replay_protection == :retired ->
        "retired declarations cannot select a verified source"

      true ->
        provider_refusal(inbound) || key_refusal(state, inbound)
    end
  end

  defp provider_refusal(%{delivery: {:members, _}, provider: provider} = inbound) do
    unless member_provider?(provider) and protected_inputs?(inbound),
      do: "member delivery requires covered members, verified_members/3 and no handshake"
  end

  defp provider_refusal(inbound) do
    unless protected_inputs?(inbound),
      do:
        "verified source resolution requires declared source and topic coverage and authenticated MAC binding"
  end

  defp pinned_provider?(inbound) do
    with provider when is_atom(provider) and not is_nil(provider) <- inbound.provider,
         {:module, ^provider} <- Code.ensure_compiled(provider),
         true <- function_exported?(provider, :verify_signature, 3),
         {:ok, ^provider} <-
           Keyword.fetch(
             Storage.option(inbound.source_record, :providers, []),
             inbound.source_alias
           ) do
      true
    else
      _ -> false
    end
  end

  defp protected_inputs?(inbound) do
    coverage?(inbound) and
      inbound.body_format != :form and
      (not Provider.body_only_mac?(inbound.provider) or inbound.source_binding == :authenticated)
  end

  defp coverage?(%{delivery: :single, provider: provider}),
    do: VerifiedRouting.valid_coverage?(provider)

  defp coverage?(%{provider: provider}), do: not is_nil(VerifiedRouting.member_coverage(provider))

  defp member_provider?(provider) do
    function_exported?(provider, :verified_members, 3) and
      not function_exported?(provider, :handshake, 1)
  end

  defp key_refusal(_state, %{verification_keys: :local}),
    do: "verified source resolution requires route-authority custody or a remote profile"

  defp key_refusal(_state, %{verification_keys: {:remote, _}, custody_authority: authority})
       when not is_nil(authority),
       do: "remote verification refuses custody_authority"

  defp key_refusal(_state, %{verification_keys: {:remote, _}}), do: nil

  defp key_refusal(state, %{verification_keys: {:custody, _}} = inbound) do
    cond do
      not authority?(state, inbound.custody_authority) ->
        "verified custody requires a declared installation or prebound tenant custody_authority"

      inbound.source_binding != :authenticated ->
        "verified custody requires source_binding :authenticated"

      Provider.byte_secret_callback?(inbound.provider) ->
        "verified custody requires a provider that uses the supplied opaque handles"

      true ->
        nil
    end
  end

  defp authority?(state, {scope, custodian, _kind}) do
    scope_supported?(state, scope) and
      Code.ensure_compiled(custodian) == {:module, custodian} and
      function_exported?(custodian, :verify, 5)
  end

  defp authority?(_state, _authority), do: false

  defp scope_supported?(_state, :installation), do: true

  defp scope_supported?(state, :tenant) do
    Verifier.get_option(state, [:multitenancy], :strategy) == :attribute and
      Custody.tenant_type_supported?(state)
  end
end
