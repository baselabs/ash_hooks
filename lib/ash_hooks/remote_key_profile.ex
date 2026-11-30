defmodule AshHooks.RemoteKeyProfile do
  @moduledoc """
  A host-declared public-key authority, compiled by the AshHooks DSL.

  A JWKS profile binds an issuer and audience to an exact HTTPS endpoint.
  Source records may enroll a separate audience and exact URL within the
  same origin. An X.509 profile binds the covered topics to their regional
  certificate origins and signing certificate trust. Both formats constrain
  algorithms and retrieval work and version the cache namespace.
  """

  alias AshHooks.Egress
  alias AshHooks.VerificationKeys.{FieldSignature, Jwks, X509}

  @derive {Inspect, except: [:url, :tls_cacerts]}
  defstruct [
    :name,
    :authority,
    :trust_revision,
    :url,
    :issuer,
    :audience,
    :algorithms,
    :partition,
    :fixture_time_ms,
    :fixture_port,
    :__spark_metadata__,
    format: :jwks,
    freshness_ms: 300_000,
    timeout_ms: 2_000,
    max_response_bytes: 65_536,
    max_body_bytes: 1_048_576,
    tls_cacerts: [],
    allow_loopback?: false,
    topics: [],
    intermediates: [],
    anchors: []
  ]

  @type t :: %__MODULE__{
          name: atom(),
          authority: String.t(),
          trust_revision: pos_integer(),
          format: :jwks | :x509,
          url: String.t() | nil,
          issuer: String.t() | nil,
          partition: :aws | nil,
          topics: [String.t()],
          intermediates: [binary()],
          anchors: [binary()],
          fixture_time_ms: non_neg_integer() | nil,
          fixture_port: pos_integer() | nil,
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

      true ->
        with :ok <- test_options(profile), do: validate_format(profile)
    end
  end

  defp test_options(%{fixture_time_ms: nil, fixture_port: nil, allow_loopback?: false}), do: :ok
  defp test_options(profile), do: test_options(profile, Mix.env())

  defp test_options(_profile, :test), do: :ok

  defp test_options(%{fixture_time_ms: time}, _env) when not is_nil(time),
    do: {:error, "fixture_time_ms is the test clock; refusing it outside :test"}

  defp test_options(%{fixture_port: port}, _env) when not is_nil(port),
    do: {:error, "fixture_port is the test HTTPS port; refusing it outside :test"}

  defp test_options(%{allow_loopback?: true}, _env),
    do: {:error, "allow_loopback? is the loopback test seam; refusing it outside :test"}

  defp valid_binding?(profile) do
    identifier?(profile.authority, 128) and
      profile.trust_revision in 1..9_223_372_036_854_775_807 and
      Jwks.algorithms?(profile.algorithms)
  end

  defp valid_limits?(profile) do
    maximum = if profile.format == :x509, do: 3_600_000, else: 300_000

    profile.freshness_ms in 1..maximum and profile.timeout_ms in 1..2_000 and
      profile.max_response_bytes in 1..65_536 and profile.max_body_bytes in 1..1_048_576 and
      length(profile.tls_cacerts) <= 8 and Enum.all?(profile.tls_cacerts, &certificate_size?/1)
  end

  defp validate_format(%{format: :jwks} = profile) do
    cond do
      not identifier?(profile.issuer, 256) or
          (profile.audience != nil and not identifier?(profile.audience, 256)) ->
        {:error, "invalid remote trust identity or algorithms"}

      not match?({:ok, _}, destination(profile, profile.url)) ->
        {:error, "invalid JWKS HTTPS URL"}

      true ->
        {:ok, profile}
    end
  end

  defp validate_format(%{format: :x509} = profile) do
    with :aws <- profile.partition,
         true <- profile.algorithms == [:rsa_pkcs1_sha256],
         true <- Enum.all?([profile.url, profile.issuer, profile.audience], &is_nil/1),
         true <- profile.allow_loopback? == profile.fixture_port in 1..65_535,
         true <- length(profile.topics) in 1..64,
         true <- Enum.all?(profile.topics, &match?({:ok, _}, FieldSignature.topic_region(&1))),
         true <- length(Enum.uniq(profile.topics)) == length(profile.topics),
         {:ok, intermediates} <- X509.bundle(profile.intermediates),
         {:ok, anchors} <- X509.bundle(profile.anchors) do
      {:ok, %{profile | intermediates: intermediates, anchors: anchors}}
    else
      _ ->
        {:error,
         "X.509 requires the aws partition, enrolled SNS topics, RSA SHA-256 and valid CA bundles"}
    end
  end

  @doc false
  def validation_time(%{fixture_time_ms: time}), do: time || System.system_time(:millisecond)

  defp certificate_size?(bytes), do: byte_size(bytes) in 1..16_384

  @doc false
  def identifier?(value, max) when is_binary(value) and byte_size(value) > 0,
    do: byte_size(value) <= max and String.valid?(value)

  def identifier?(_value, _max), do: false

  @doc false
  def destination(%__MODULE__{format: :x509} = profile, url) do
    if Enum.any?(profile.topics, &locator_for_topic?(url, &1)) do
      Egress.destination(url,
        destination_id: profile.authority,
        fixture_port: profile.fixture_port,
        validate_destination: not profile.allow_loopback?
      )
    else
      {:error, :invalid_location}
    end
  end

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

  defp locator_for_topic?(url, topic) do
    {:ok, region} = FieldSignature.topic_region(topic)
    FieldSignature.locator?(url, region)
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
