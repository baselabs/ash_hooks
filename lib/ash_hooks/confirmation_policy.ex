# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.ConfirmationPolicy do
  @moduledoc """
  Host enrollment for a signed subscription confirmation effect.

  The pending Ash action runs in the tenant's receipt transaction and takes
  `:topic_arn`, `:reference` and a sensitive `:token` argument. It locks and
  authorizes the pending subscription and stores the token in protected
  storage under the given reference. Return `{:ok, true}` to commit the receipt and
  reference together, or `{:ok, false}` for an ineligible subscription.

  The reconciliation Ash action takes `:topic_arn` and `:reference` and returns
  a `Reconciliation` struct. It runs outside the receipt transaction under the
  trusted worker actor. Before allowing a send, it establishes that another
  attempt is safe, including after an interrupted request.
  """

  alias Ash.Resource.Info
  alias AshHooks.{Egress, Phase}
  alias AshHooks.KeyRegistry.Storage
  alias Spark.Dsl.Verifier

  defmodule Reconciliation do
    @moduledoc """
    Provider state for a queued confirmation.

    Use `:confirmed` or `:expired` for a terminal result, `:unknown` when
    state is uncertain, and `:send` with a token only when it is safe to send.
    """
    @derive {Inspect, except: [:token]}
    @enforce_keys [:status]
    defstruct [:status, :token]

    @type t :: %__MODULE__{
            status: :confirmed | :expired | :unknown | :send,
            token: String.t() | nil
          }
  end

  defstruct [
    :name,
    :url,
    :resource,
    :pending,
    :reconcile,
    :destination,
    :fixture_port,
    :__spark_metadata__,
    timeout_ms: 2_000,
    tls_cacerts: [],
    allow_loopback?: false
  ]

  @typedoc "A compiled confirmation policy."
  @type t :: %__MODULE__{
          name: atom(),
          url: String.t(),
          resource: module(),
          pending: atom(),
          reconcile: atom(),
          destination: Egress.Destination.t(),
          fixture_port: :inet.port_number() | nil,
          timeout_ms: 1..2_000,
          tls_cacerts: [binary()],
          allow_loopback?: boolean(),
          __spark_metadata__: term()
        }

  @expected_query_keys ~w(Action Token TopicArn)

  @doc false
  def validate(policy) do
    with {:ok, uri} <- URI.new(policy.url),
         %URI{scheme: "https", host: host, path: "/", query: nil, fragment: nil, userinfo: nil} <-
           uri,
         true <- is_binary(host) and uri.port == 443 and policy.url == "https://" <> host <> "/",
         true <- host == String.downcase(host, :ascii),
         true <- policy.timeout_ms in 1..2_000,
         true <- length(policy.tls_cacerts) <= 8,
         true <- Enum.all?(policy.tls_cacerts, &(byte_size(&1) in 1..16_384)),
         true <- policy.allow_loopback? == policy.fixture_port in 1..65_535,
         true <- not policy.allow_loopback? or Mix.env() == :test,
         {:ok, destination} <-
           Egress.destination(policy.url,
             destination_id: {:confirmation, policy.name},
             fixture_port: policy.fixture_port,
             validate_destination: not policy.allow_loopback?
           ) do
      {:ok, %{policy | destination: destination}}
    else
      _ ->
        {:error,
         "confirmation policy requires an exact HTTPS root URL and bounded egress options"}
    end
  end

  @doc false
  def refusal(state, policy) do
    resource = policy.resource
    lease = Verifier.get_option(state, [:inbound_delivery], :lease_seconds, 30)

    with {:module, ^resource} <- Code.ensure_compiled(resource),
         true <- Storage.compatible?(state, resource),
         true <- Storage.declaration(state) == Storage.declaration(resource),
         %{type: :action, returns: Ash.Type.Boolean, arguments: pending} <-
           Info.action(resource, policy.pending),
         %{
           type: :action,
           returns: Ash.Type.Struct,
           constraints: constraints,
           arguments: reconcile
         } <-
           Info.action(resource, policy.reconcile),
         true <- constraints[:instance_of] == Reconciliation,
         true <- arguments?(pending, [:reference, :token, :topic_arn]),
         true <- arguments?(reconcile, [:reference, :topic_arn]),
         true <- Enum.any?(pending, &(&1.name == :token and &1.sensitive?)),
         true <- lease * 1_000 > policy.timeout_ms do
      nil
    else
      _ ->
        "confirmation requires typed pending and reconciliation actions in the ledger repository, a sensitive token argument and a lease longer than the request timeout"
    end
  end

  defp arguments?(arguments, required) do
    Enum.sort(Enum.map(arguments, & &1.name)) == required and
      Enum.all?(arguments, &(&1.type == Ash.Type.String and not &1.allow_nil?))
  end

  @doc false
  def admit(policy, ledger, tenant, operation) do
    with :ok <- Storage.check(ledger, policy.resource) do
      Phase.run([ledger, policy.resource], tenant, operation, timeout: policy.timeout_ms)
    end
  end

  @doc false
  def validate_control(policy, fields) do
    token = fields["Token"]
    topic = fields["TopicArn"]
    prefix = policy.url <> "?"

    with url when is_binary(url) <- fields["SubscribeURL"],
         true <- String.starts_with?(url, prefix),
         query = binary_part(url, byte_size(prefix), byte_size(url) - byte_size(prefix)),
         true <- token?(token),
         {:ok, params} <- query_params(query),
         true <-
           params == %{"Action" => "ConfirmSubscription", "TopicArn" => topic, "Token" => token} do
      :ok
    else
      _ -> {:error, :unknown_source}
    end
  end

  defp query_params(query) do
    case :binary.split(query, "&", [:global]) do
      [_, _, _] = parts -> Enum.reduce_while(parts, {:ok, %{}}, &query_param/2)
      _ -> :invalid
    end
  end

  defp query_param(item, {:ok, params}) do
    with [key, value] when key in @expected_query_keys <- :binary.split(item, "="),
         false <- Map.has_key?(params, key),
         true <- valid_query_value?(value) do
      {:cont, {:ok, Map.put(params, key, URI.decode(value))}}
    else
      _ -> {:halt, :invalid}
    end
  end

  # Accept RFC 3986 unreserved bytes, ARN separators and valid percent escapes.
  # Raw '+' and ambiguous or double encodings cannot select a different value.
  defp valid_query_value?(value),
    do: Regex.match?(~r/\A(?:[A-Za-z0-9._~:-]|%[A-Fa-f0-9]{2})+\z/, value)

  defp token?(token) when is_binary(token) and byte_size(token) in 1..2_048,
    do: Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, token)

  defp token?(_token), do: false

  @doc false
  def stage(policy, topic, reference, token, tenant, actor) do
    input = %{topic_arn: topic, reference: reference, token: token}

    case run_action(policy, policy.pending, input, tenant, actor) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :unknown_source}
      _ -> {:error, :key_unavailable}
    end
  end

  @doc false
  def run(policy, topic, reference, tenant, actor, renew) do
    input = %{topic_arn: topic, reference: reference}

    case run_action(policy, policy.reconcile, input, tenant, actor) do
      {:ok, %Reconciliation{status: :confirmed}} ->
        :processed

      {:ok, %Reconciliation{status: :expired}} ->
        {:failed, "confirmation_expired", true}

      {:ok, %Reconciliation{status: :send, token: token}} ->
        with true <- token?(token),
             :ok <- renew.(),
             :ok <- send_confirmation(policy, topic, token) do
          :processed
        else
          _ -> {:failed, "confirmation_unavailable", false}
        end

      _ ->
        {:failed, "confirmation_unavailable", false}
    end
  end

  defp run_action(policy, name, arguments, tenant, actor) do
    policy.resource
    |> Ash.ActionInput.for_action(name, arguments, tenant: tenant, actor: actor)
    |> Ash.ActionInput.set_context(Phase.context(policy.resource))
    |> Ash.run_action(authorize?: true)
  catch
    _, _ -> {:error, :key_unavailable}
  end

  defp send_confirmation(policy, topic, token) do
    query =
      URI.encode_query(
        [{"Action", "ConfirmSubscription"}, {"TopicArn", topic}, {"Token", token}],
        :rfc3986
      )

    url = policy.url <> "?" <> query

    opts = [
      timeout: policy.timeout_ms,
      max_header_bytes: 16_384,
      max_body_bytes: 8_192,
      cacerts: if(policy.tls_cacerts != [], do: policy.tls_cacerts)
    ]

    case Egress.request(policy.destination, :get, url, [], nil, opts) do
      {:ok, %{status: 200, completion: :complete}} -> :ok
      _ -> {:error, :key_unavailable}
    end
  end
end
