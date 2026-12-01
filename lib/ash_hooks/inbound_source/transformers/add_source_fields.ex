# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource.Transformers.AddSourceFields do
  @moduledoc false
  use Spark.Dsl.Transformer
  alias Ash.Resource.Builder
  alias AshHooks.InboundSource.VerifiedEnrollment
  alias AshHooks.VerificationKeys.Source, as: RemoteSource
  alias AshHooks.Verifiers.InjectedAttributes
  alias Spark.Dsl.{Extension, Transformer}
  alias Spark.Error.DslError

  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.CachePrimaryKey), do: true
  def before?(Ash.Resource.Transformers.AttributesByName), do: true
  def before?(_), do: false

  def transform(state) do
    source = Extension.get_opt(state, [:inbound_source], :source_attribute, :source)
    scope = Extension.get_opt(state, [:inbound_source], :scope, [])
    roles = [source | Enum.map(scope, &elem(&1, 0))]

    with :ok <- check_roles(state, roles),
         {:ok, state} <- primary_key(state),
         {:ok, state} <- inject(state, attributes_spec(state)),
         :ok <- check_immutability(state) do
      InjectedAttributes.verify_attributes!(state, :inbound_source, attributes_spec(state))
      add_identities(state, roles)
    end
  end

  def attributes_spec(state) do
    source = Extension.get_opt(state, [:inbound_source], :source_attribute, :source)
    scope = Extension.get_opt(state, [:inbound_source], :scope, [])
    aliases = Keyword.keys(Extension.get_opt(state, [:inbound_source], :providers, []))

    immutable = immutable_options(state)

    [
      {source, :atom, [allow_nil?: false] ++ immutable}
      | Enum.map(scope, fn {name, type, constraints} ->
          {name, type, [allow_nil?: false, constraints: constraints] ++ immutable}
        end)
    ] ++ fixed_specs(state, aliases)
  end

  defp check_immutability(state) do
    immutable =
      if VerifiedEnrollment.enabled?(state) do
        for {name, _type, opts} <- attributes_spec(state), opts[:writable?] == false, do: name
      else
        []
      end

    if Enum.any?(
         Transformer.get_entities(state, [:attributes]),
         &(&1.name in immutable and &1.writable?)
       ) do
      error(
        state,
        "verified enrollment attributes are writable only through their declared actions"
      )
    else
      :ok
    end
  end

  defp check_roles(state, roles) do
    reserved = Enum.map(fixed_specs(state, []), &elem(&1, 0))

    if length(Enum.uniq(roles)) == length(roles) and
         Enum.all?(roles, &(&1 not in [:id | reserved])),
       do: :ok,
       else:
         error(
           state,
           "source_attribute and scope names must be distinct and cannot collide with injected fields"
         )
  end

  defp primary_key(state) do
    if Enum.any?(Transformer.get_entities(state, [:attributes]), & &1.primary_key?),
      do: {:ok, state},
      else:
        Builder.add_new_attribute(state, :id, :uuid,
          primary_key?: true,
          allow_nil?: false,
          writable?: true,
          default: &Ash.UUID.generate/0
        )
  end

  defp inject(state, specs) do
    Enum.reduce_while(specs, {:ok, state}, fn {name, type, opts}, {:ok, state} ->
      {:cont, Builder.add_new_attribute(state, name, type, Keyword.put(opts, :public?, true))}
    end)
  end

  defp add_identities(state, roles) do
    with {:ok, state} <- Builder.add_identity(state, :unique_source, roles) do
      cond do
        VerifiedEnrollment.enabled?(state) ->
          Builder.add_identity(state, :unique_verified_enrollment, [:verified_enrollment_id],
            all_tenants?: true
          )

        RemoteSource.enabled?(state) ->
          Builder.add_identity(state, :unique_remote_audience, [:remote_key_audience],
            all_tenants?: true
          )

        true ->
          {:ok, state}
      end
    end
  end

  defp fixed_specs(state, aliases) do
    immutable = immutable_options(state)

    provider =
      {:provider, :atom, [allow_nil?: false, constraints: [one_of: aliases]] ++ immutable}

    paused = {:paused, :boolean, [allow_nil?: false, default: false] ++ immutable}

    cond do
      VerifiedEnrollment.enabled?(state) -> [provider, paused | VerifiedEnrollment.fields()]
      RemoteSource.enabled?(state) -> [provider, paused | RemoteSource.fields()]
      true -> [provider | local_specs(paused)]
    end
  end

  defp immutable_options(state) do
    if VerifiedEnrollment.enabled?(state), do: [writable?: false], else: []
  end

  defp local_specs(paused) do
    [
      {:secret_ref, AshHooks.Endpoint.SecretRef, []},
      {:previous_secret_ref, AshHooks.Endpoint.SecretRef, []},
      {:secret_kind, :term, []},
      {:previous_secret_kind, :term, []},
      {:public_key, :term, []},
      {:public_key_kind, :term, []},
      paused
    ] ++
      Enum.map(
        ~w(secret_created_at secret_first_used_at previous_secret_created_at previous_secret_first_used_at previous_secret_retired_at)a,
        &{&1, :utc_datetime_usec, []}
      )
  end

  defp error(state, message),
    do:
      {:error,
       DslError.exception(
         module: Transformer.get_persisted(state, :module),
         path: [:inbound_source],
         message: message
       )}
end
