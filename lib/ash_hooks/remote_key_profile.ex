defmodule AshHooks.RemoteKeyProfile do
  @moduledoc """
  A host-declared public-key authority, compiled by the AshHooks DSL.

  A profile binds an issuer and audience to one exact HTTPS endpoint, allowed
  signature algorithms, and bounded retrieval policy. Source records may
  enroll a separate audience and exact URL within the same HTTPS origin.
  Replace the cache namespace when changing static trust policy.
  """

  alias AshHooks.Egress
  alias AshHooks.VerificationKeys.Jwks

  @derive {Inspect, except: [:url, :tls_cacerts]}
  defstruct [
    :name,
    :authority,
    :trust_revision,
    :url,
    :issuer,
    :audience,
    :algorithms,
    :__spark_metadata__,
    format: :jwks,
    freshness_ms: 300_000,
    timeout_ms: 2_000,
    max_response_bytes: 65_536,
    max_body_bytes: 1_048_576,
    tls_cacerts: [],
    allow_loopback?: false
  ]

  @type t :: %__MODULE__{
          name: atom(),
          authority: String.t(),
          trust_revision: pos_integer(),
          format: :jwks,
          url: String.t(),
          issuer: String.t(),
          audience: String.t() | nil,
          algorithms: [AshHooks.Custody.PublicKey.kind()],
          freshness_ms: pos_integer(),
          timeout_ms: pos_integer(),
          max_response_bytes: pos_integer(),
          max_body_bytes: pos_integer(),
          tls_cacerts: [binary()],
          allow_loopback?: boolean(),
          __spark_metadata__: term()
        }

  @doc false
  def validate(profile) do
    cond do
      not valid_binding?(profile) ->
        {:error, "invalid remote trust identity or algorithms"}

      not valid_limits?(profile) ->
        {:error, "remote key limits exceed the package ceilings"}

      # allow_loopback? skips the egress resolve-and-pin defense. Like the
      # worker's validate_destination: false, it is the loopback test seam.
      profile.allow_loopback? and Mix.env() != :test ->
        {:error, "allow_loopback? is the loopback test seam; refusing it outside :test"}

      not match?({:ok, _}, destination(profile, profile.url)) ->
        {:error, "invalid JWKS HTTPS URL"}

      true ->
        {:ok, profile}
    end
  end

  defp valid_binding?(profile) do
    identifier?(profile.authority, 128) and identifier?(profile.issuer, 256) and
      (is_nil(profile.audience) or identifier?(profile.audience, 256)) and
      profile.trust_revision in 1..9_223_372_036_854_775_807 and
      Jwks.algorithms?(profile.algorithms)
  end

  defp valid_limits?(profile) do
    profile.freshness_ms in 1..300_000 and profile.timeout_ms in 1..2_000 and
      profile.max_response_bytes in 1..65_536 and profile.max_body_bytes in 1..1_048_576 and
      length(profile.tls_cacerts) <= 8 and Enum.all?(profile.tls_cacerts, &certificate_size?/1)
  end

  defp certificate_size?(bytes), do: byte_size(bytes) in 1..16_384

  @doc false
  def identifier?(value, max) when is_binary(value) and byte_size(value) > 0,
    do: byte_size(value) <= max and String.valid?(value)

  def identifier?(_value, _max), do: false

  @doc false
  def destination(%__MODULE__{} = profile, url) do
    with {:ok, target} <- origin(url),
         {:ok, ^target} <- origin(profile.url) do
      Egress.destination(url,
        destination_id: profile.authority,
        validate_destination: not loopback?(target, profile)
      )
    else
      _ -> {:error, :invalid_location}
    end
  end

  defp origin(url) when is_binary(url) and byte_size(url) in 1..2_048 do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, port: port, userinfo: nil, fragment: nil}}
      when is_binary(host) ->
        {:ok, {String.downcase(host, :ascii), port}}

      _ ->
        {:error, :invalid_location}
    end
  end

  defp origin(_url), do: {:error, :invalid_location}

  defp loopback?({host, _port}, profile),
    do: profile.allow_loopback? and host in ["localhost", "127.0.0.1", "::1"]

  @doc false
  def namespace(profile) do
    digest =
      profile
      |> Map.from_struct()
      |> Map.drop([:__spark_metadata__, :name])
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))

    {profile.authority, profile.trust_revision, digest}
  end
end
