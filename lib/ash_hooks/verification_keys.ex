# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.VerificationKeys do
  @moduledoc false

  alias AshHooks.{Inbound, Info, Phase, PrimaryKey, Provider, RemoteKeyProfile}
  alias AshHooks.Provider.{Scheme, Signature}
  alias AshHooks.RemoteKeyProfile.Verified
  alias AshHooks.VerificationKeys.{Cache, FieldSignature, Jwks, Jws, StrictJson}

  def remote?(%{verification_keys: {:remote, _}}), do: true
  def remote?(_inbound), do: false

  def profile(ledger, %{verification_keys: {:remote, name}}),
    do: Info.remote_key_profile(ledger, name)

  def verification_time(%{format: :x509} = profile),
    do: RemoteKeyProfile.validation_time(profile)

  def verification_time(_profile), do: System.system_time(:millisecond)

  def field_profile(ledger, %{verification_keys: {:remote, _}} = inbound) do
    case profile(ledger, inbound) do
      %{format: :x509} = profile -> profile
      _ -> nil
    end
  end

  def field_profile(_ledger, _inbound), do: nil

  def deadline(profile, started) do
    System.convert_time_unit(started, :native, :millisecond) + profile.timeout_ms
  end

  def check_body(%{max_body_bytes: limit}, body)
      when is_binary(body) and byte_size(body) <= limit,
      do: :ok

  def check_body(_profile, _body), do: {:error, :malformed_payload}

  def decoder(decoder, strict \\ &StrictJson.decode/1) do
    fn bytes ->
      with {:ok, value} <- strict.(bytes),
           {:ok, ^value} <- decoder.(bytes) do
        {:ok, value}
      else
        _ -> {:error, :malformed_payload}
      end
    end
  end

  def prepare(%{format: :jwks} = profile, source, body, context) do
    kind = Provider.remote_key_algorithm(source.provider)
    url = source.remote_url || profile.url
    audience = source.remote_audience || profile.audience

    with {:ok, {candidate, _, _} = selection} <-
           prepare_jws(profile, body, context.json_decoder, kind, {url, audience}),
         :ok <- confirm_selector(source.provider, body, context, {:kid, candidate.kid}) do
      {:ok, selection}
    end
  end

  def prepare(%{format: :x509} = profile, source, body, context) do
    %{signature: {:sns_v2, format}} = source.provider.__ash_hooks_scheme__()

    with {:ok, candidate} <-
           prepare_field(profile, body, context.json_decoder, format, context[:bound_topic]),
         :ok <-
           confirm_selector(source.provider, body, context, {:certificate_url, candidate.url}) do
      {:ok, candidate}
    end
  end

  def verify(profile, body, decoder, deadline) do
    with :ok <- remaining(deadline),
         :ok <- check_body(profile, body),
         {:ok, candidate} <- prepare_profile(profile, body, decoder),
         {:ok, key} <- key(profile, nil, candidate, deadline),
         verdict = verify_candidate(candidate, body, key),
         :ok <- remaining(deadline),
         :ok <- verdict,
         {:ok, identity, _control} <- authenticated(candidate, profile, deadline) do
      {:ok, verified(profile, candidate, identity)}
    end
  end

  defp prepare_profile(%{format: :x509} = profile, body, decoder),
    do: prepare_field(profile, body, decoder, :line_or_json, nil)

  defp prepare_profile(%{format: :jwks} = profile, body, decoder),
    do: prepare_jws(profile, body, decoder, profile.algorithms, {profile.url, profile.audience})

  defp prepare_jws(profile, body, decoder, kinds, {url, audience}) do
    with :ok <- require_audience(audience),
         {:ok, candidate} <- Jws.candidate(body, decoder, kinds),
         :ok <- enforce_binding(candidate, profile, audience) do
      {:ok, {candidate, url, audience}}
    end
  end

  defp prepare_field(profile, body, decoder, format, topic) do
    with {:ok, candidate} <- FieldSignature.candidate(body, decoder, format),
         {:ok, region} <- enrolled_region(candidate, profile, topic),
         true <- FieldSignature.locator?(candidate.url, region) do
      {:ok, candidate}
    else
      false -> {:error, :invalid_signature}
      error -> error
    end
  end

  defp verify_candidate(%FieldSignature{} = candidate, _body, key),
    do: FieldSignature.verify(candidate, key)

  defp verify_candidate({%Jws{kind: kind}, _url, _audience}, body, key) do
    # Preflight already checked that the host decoder agrees with the strict parse.
    with {:ok, _} <-
           Signature.jws(body, key, alg: Jwks.algorithm(kind), json_decoder: &StrictJson.decode/1),
         do: :ok
  end

  defp verified(profile, %FieldSignature{} = candidate, identity) do
    %Verified{
      profile: profile.name,
      format: :x509,
      source: candidate.facts["TopicArn"],
      identity: identity,
      signed_at_ms: candidate.unix_ms,
      payload: candidate.fields
    }
  end

  defp verified(profile, {candidate, _url, audience}, identity) do
    %Verified{
      profile: profile.name,
      format: :jwks,
      source: {profile.issuer, audience},
      identity: identity,
      signed_at_ms: nil,
      payload: candidate.claims
    }
  end

  defp require_audience(nil), do: {:error, :key_unavailable}
  defp require_audience(_audience), do: :ok

  defp enrolled_region(candidate, profile, topic) do
    claimed = candidate.facts["TopicArn"]

    if topic in [nil, claimed] and claimed in profile.topics,
      do: FieldSignature.topic_region(claimed),
      else: {:error, :unknown_source}
  end

  def check_exclusive(ledger, inbound, profile, %FieldSignature{facts: %{"TopicArn" => topic}}) do
    exclusive_enrollment(ledger, inbound, profile, &(topic in &1.topics))
  end

  def check_exclusive(ledger, %{source_record: nil} = inbound, profile, {_, _, audience}) do
    exclusive_enrollment(ledger, inbound, profile, fn other ->
      other.issuer == profile.issuer and other.audience == audience
    end)
  end

  def check_exclusive(_ledger, _inbound, _profile, _candidate), do: :ok

  def confirm_topic(ledger, inbound, topic) do
    with {:ok, profile} <- RemoteKeyProfile.resolve(field_profile(ledger, inbound)),
         true <- topic in profile.topics do
      exclusive_enrollment(ledger, inbound, profile, &(topic in &1.topics))
    else
      false -> {:error, :unknown_source}
      error -> error
    end
  end

  defp exclusive_enrollment(ledger, inbound, profile, overlaps?) do
    peers =
      for %Inbound{verification_keys: {:remote, name}} = other <- Info.webhooks(ledger),
          other.name != inbound.name,
          other.source_resolution == :route or inbound.source_resolution == :route,
          profile.format == :x509 or is_nil(other.source_record),
          %{format: format} = peer <- [Info.remote_key_profile(ledger, name)],
          format == profile.format,
          uniq: true do
        peer
      end

    Enum.reduce_while(peers, :ok, fn peer, :ok ->
      case peer_overlap(peer, profile, overlaps?) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # A peer that cannot be resolved cannot prove exclusivity: refuse.
  defp peer_overlap(peer, profile, overlaps?) do
    resolved =
      if peer.name == profile.name, do: {:ok, profile}, else: RemoteKeyProfile.resolve(peer)

    case resolved do
      {:ok, other} -> if overlaps?.(other), do: {:error, :unknown_source}, else: :ok
      {:error, _} = error -> error
    end
  end

  def key(profile, _record, %FieldSignature{url: url}, deadline),
    do: Cache.lookup(profile, url, nil, {:certificate, profile.fixture_time_ms}, deadline)

  def key(profile, record, {%Jws{kid: kid, kind: kind}, url, _audience}, deadline) do
    case Cache.lookup(profile, url, enrollment(record), {kid, kind}, deadline) do
      {:error, :algorithm_mismatch} -> {:error, :invalid_signature}
      result -> result
    end
  end

  def authenticated(%FieldSignature{} = candidate, profile, deadline) do
    with :ok <- remaining(deadline),
         {:ok, _} <- enrolled_region(candidate, profile, nil) do
      identity = FieldSignature.identity(candidate)
      control = if FieldSignature.control_id?(identity), do: candidate
      {:ok, identity, control}
    end
  end

  def authenticated({candidate, _url, audience}, profile, deadline) do
    with :ok <- enforce_binding(candidate, profile, audience),
         {:ok, identity} <- Scheme.payload_identity(candidate.claims),
         :ok <- remaining(deadline) do
      {:ok, "jws-payload-sha256:v1:" <> identity, nil}
    end
  end

  defp enforce_binding(candidate, profile, audience) do
    if Jws.bound?(candidate, profile.issuer, audience),
      do: :ok,
      else: {:error, :invalid_signature}
  end

  defp confirm_selector(provider, body, context, selector) do
    case provider.verification_key_selector(body, context) do
      {:ok, ^selector} -> :ok
      {:error, :malformed_payload} = error -> error
      _ -> {:error, :invalid_signature}
    end
  rescue
    _ -> {:error, :invalid_signature}
  catch
    _, _ -> {:error, :invalid_signature}
  end

  def enrollment(nil), do: nil
  def enrollment(%resource{} = row), do: {resource, PrimaryKey.map(row), row.remote_key_revision}

  def outside_transaction(ledger, source) do
    resources = if source, do: [ledger, source], else: [ledger]

    if Enum.all?(resources, &(Phase.outside_transaction(&1) == :ok)),
      do: :ok,
      else: {:error, :key_unavailable}
  end

  def remaining(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :key_unavailable}
  end
end
