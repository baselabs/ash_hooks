defmodule AshHooks.VerificationKeys do
  @moduledoc false

  alias AshHooks.{Info, Phase, PrimaryKey, Provider}
  alias AshHooks.Provider.Scheme
  alias AshHooks.VerificationKeys.{Cache, FieldSignature, Jws, StrictJson}

  def remote?(%{verification_keys: {:remote, _}}), do: true
  def remote?(_inbound), do: false

  def profile(ledger, %{verification_keys: {:remote, name}}),
    do: Info.remote_key_profile(ledger, name)

  def verification_time(%{format: :x509} = profile),
    do: AshHooks.RemoteKeyProfile.validation_time(profile)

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

  def check_body(%{max_body_bytes: limit}, body) do
    if byte_size(body) <= limit, do: :ok, else: {:error, :malformed_payload}
  end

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

    with {:ok, candidate} <- Jws.candidate(body, context.json_decoder, kind),
         :ok <- enforce_binding(candidate, profile, audience),
         :ok <- confirm_selector(source.provider, body, context, {:kid, candidate.kid}) do
      {:ok, {candidate, kind, url, audience}}
    end
  end

  def prepare(%{format: :x509} = profile, source, body, context) do
    %{signature: {:sns_v2, format}} = source.provider.__ash_hooks_scheme__()

    with {:ok, candidate} <- FieldSignature.candidate(body, context.json_decoder, format),
         {:ok, region} <- enrolled_region(candidate, profile, context[:bound_topic]),
         true <- FieldSignature.locator?(candidate.url, region),
         :ok <-
           confirm_selector(source.provider, body, context, {:certificate_url, candidate.url}) do
      {:ok, candidate}
    else
      false -> {:error, :invalid_signature}
      error -> error
    end
  end

  defp enrolled_region(candidate, profile, topic) do
    claimed = candidate.facts["TopicArn"]

    if topic in [nil, claimed] and claimed in profile.topics,
      do: FieldSignature.topic_region(claimed),
      else: {:error, :unknown_source}
  end

  def key(profile, _source, %FieldSignature{url: url}, deadline),
    do: Cache.lookup(profile, url, nil, {:certificate, profile.fixture_time_ms}, deadline)

  def key(profile, source, {candidate, kind, url, _audience}, deadline) do
    case Cache.lookup(profile, url, enrollment(source.record), {candidate.kid, kind}, deadline) do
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

  def authenticated({candidate, _kind, _url, audience}, profile, deadline) do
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
