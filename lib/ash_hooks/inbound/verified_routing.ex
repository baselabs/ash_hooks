# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.VerifiedRouting do
  @moduledoc false

  alias AshHooks.{Custody, Errors, Provider, RemoteKeyProfile}
  alias AshHooks.Custody.Key
  alias AshHooks.Inbound.{BindingEvidence, EnrollmentRef, RouteBinding, VerifiedSubject}
  alias AshHooks.Provider.Scheme

  def coverage(provider) do
    if function_exported?(provider, :verification_coverage, 0),
      do: provider.verification_coverage()
  end

  def valid_coverage?(provider) do
    case coverage(provider) do
      {:independent, kind} ->
        kind?(kind) and function_exported?(provider, :assert_source_binding, 2)

      {:facts, :topic, "TopicArn", "TopicArn"} ->
        field_projection?(provider)

      {origin, kind, subject, topic} when origin in [:body, :facts] ->
        kind?(kind) and projection_fields?(subject, topic) and covered_origin?(provider, origin)

      _ ->
        false
    end
  end

  def member_coverage(provider) do
    case coverage(provider) do
      {:members, kind} ->
        if kind?(kind) and covered_origin?(provider, :body), do: {kind, nil}

      {:members, kind, field} ->
        if kind?(kind) and RemoteKeyProfile.identifier?(field, 128) and
             covered_origin?(provider, :body),
           do: {kind, field}

      _ ->
        nil
    end
  end

  defp projection_fields?(subject, topic) do
    RemoteKeyProfile.identifier?(subject, 128) and
      (is_nil(topic) or (topic != subject and RemoteKeyProfile.identifier?(topic, 128)))
  end

  defp field_projection?(provider) do
    function_exported?(provider, :__ash_hooks_scheme__, 0) and
      Provider.generated_callback?(provider, {:verify_signature, 3}) and
      match?(%{signature: {:sns_v2, _}}, provider.__ash_hooks_scheme__())
  end

  defp covered_origin?(provider, origin) do
    if function_exported?(provider, :__ash_hooks_scheme__, 0) and
         Provider.generated_callback?(provider, {:verify_signature, 3}) do
      origin == :body and Scheme.covers_body?(provider.__ash_hooks_scheme__())
    else
      true
    end
  end

  def route?(%RouteBinding{} = route, name) do
    route.declaration == name and RemoteKeyProfile.identifier?(route.authority, 128) and
      topic?(route.topic) and scope?(route.scope)
  end

  def route?(_route, _name), do: false

  defp scope?(scope), do: is_map(scope) and not is_struct(scope)
  defp topic?(topic), do: is_nil(topic) or RemoteKeyProfile.identifier?(topic, 256)
  defp kind?(kind), do: is_atom(kind) and not is_nil(kind)

  def evidence(provider, body, facts, host_context, decode) do
    digest = :crypto.hash(:sha256, body)

    case coverage(provider) do
      {:independent, kind} ->
        independent(host_context, digest, kind)

      {:facts, kind, subject, topic} ->
        project(facts, kind, subject, topic, digest)

      {:body, kind, subject, topic} ->
        with {:ok, payload} <- decode.(),
             do: project(payload, kind, subject, topic, digest)
    end
  end

  defp independent(
         %BindingEvidence{body_sha256: digest, subject: %VerifiedSubject{kind: kind}} = proof,
         digest,
         kind
       ) do
    if subject?(proof.subject) and topic?(proof.topic) and
         is_struct(proof.destination, RouteBinding),
       do: {:ok, proof},
       else: {:error, :invalid_signature}
  end

  defp independent(_proof, _digest, _kind), do: {:error, :invalid_signature}

  defp project(fields, kind, subject_field, topic_field, digest) when is_map(fields) do
    subject = %VerifiedSubject{kind: kind, id: Map.get(fields, subject_field)}
    topic = if topic_field, do: Map.get(fields, topic_field)

    if subject?(subject) and (is_nil(topic_field) or RemoteKeyProfile.identifier?(topic, 256)),
      do: {:ok, %BindingEvidence{subject: subject, topic: topic, body_sha256: digest}},
      else: {:error, :malformed_payload}
  end

  defp project(_fields, _kind, _subject, _topic, _digest), do: {:error, :malformed_payload}

  defp subject?(%VerifiedSubject{id: id}), do: RemoteKeyProfile.identifier?(id, 256)

  def resolve(inbound, evidence, route) do
    resolve_subject(inbound, evidence.subject, %{route | topic: evidence.topic})
  end

  def resolve_subject(inbound, subject, route) do
    {:verified, {module, function, args}} = inbound.source_resolution

    case apply(module, function, [subject, route | args]) do
      {:ok, %EnrollmentRef{} = ref} -> validate_ref(ref, inbound, route)
      {:error, reason} when reason in [:not_found, :invalid] -> {:error, :unknown_source}
      _ -> {:error, :key_unavailable}
    end
  rescue
    _ -> {:error, :key_unavailable}
  catch
    _, _ -> {:error, :key_unavailable}
  end

  defp validate_ref(ref, inbound, route) do
    if ref.authority == route.authority and ref.provider_alias == inbound.source_alias and
         RemoteKeyProfile.identifier?(ref.id, 128) and valid_revision?(ref.revision) and
         scope?(ref.scope),
       do: {:ok, ref},
       else: {:error, :unknown_source}
  end

  defp valid_revision?(revision),
    do: is_integer(revision) and revision in 1..9_223_372_036_854_775_807//1

  def assert_binding(provider, evidence, enrolled, proof_destination) do
    with true <- proof_destination in [nil, enrolled],
         :ok <- provider_binding(provider, evidence, enrolled) do
      :ok
    else
      _ -> {:error, :invalid_signature}
    end
  rescue
    _ -> {:error, :invalid_signature}
  catch
    _, _ -> {:error, :invalid_signature}
  end

  defp provider_binding(provider, evidence, enrolled) do
    if function_exported?(provider, :assert_source_binding, 2),
      do: provider.assert_source_binding(evidence, enrolled),
      else: :ok
  end

  def keys(inbound, route, ledger) do
    {:custody, {module, function, args}} = inbound.verification_keys
    {scope, custodian, kind} = inbound.custody_authority

    with {:ok, namespace} <- namespace(scope, route, ledger),
         {:ok, keys} <- apply(module, function, [route | args]),
         true <- valid_keys?(keys, custodian, namespace, kind) do
      {:ok, keys}
    else
      _ -> unavailable()
    end
  rescue
    _ -> unavailable()
  catch
    _, _ -> unavailable()
  end

  defp namespace(:installation, route, _ledger), do: {:ok, "installation:" <> route.authority}
  defp namespace(:tenant, %{tenant: nil}, _ledger), do: :error

  defp namespace(:tenant, route, ledger) do
    Custody.canonical_tenant(route.tenant, ledger, Custody.tenant_options(ledger))
  end

  defp valid_keys?(keys, custodian, namespace, kind) do
    (match?([%Key{}], keys) or match?([%Key{}, %Key{}], keys)) and
      Enum.all?(keys, &valid_key?(&1, custodian, namespace, kind))
  end

  defp valid_key?(
         %Key{custodian: custodian, kind: kind, tenant: namespace, ref: ref},
         custodian,
         namespace,
         kind
       ) do
    RemoteKeyProfile.identifier?(ref, 256)
  end

  defp valid_key?(_key, _custodian, _namespace, _kind), do: false

  defp unavailable, do: {:error, Errors.from_reason(:key_unavailable, [])}
end
