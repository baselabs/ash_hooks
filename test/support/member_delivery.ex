# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.MemberDelivery do
  @moduledoc false
  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-hubspot-signature-v3"}]

  alias AshHooks.Inbound.{EnrollmentRef, VerifiedMember, VerifiedSubject}
  alias AshHooks.Provider.{Signature, SignedTimestamp}

  @signature "x-hubspot-signature-v3"
  @sent_at "x-hubspot-request-timestamp"
  @uri "https://hooks.example.test/member%2Bbatch?next=%2Fevents"
  @topic "contact.propertyChange"
  @app_id 71

  def uri, do: @uri
  def topic, do: @topic
  def signature_header, do: @signature

  @impl true
  def timestamp_header, do: @sent_at

  @impl true
  def signature_source, do: :request

  @impl true
  def verification_coverage, do: {:members, :portal}

  @impl true
  def signed_timestamp_coverage, do: {:protected_header, :unix_epoch, 300, 10, 10}

  @impl true
  def member_retry_horizon, do: 86_400

  # https://developers.hubspot.com/docs/apps/developer-platform/build-apps/authentication/request-validation#validate-the-v3-request-signature
  @impl true
  def verify_signature(body, context, key) do
    with [signature] <- header(context.header_list, @signature),
         [timestamp] <- header(context.header_list, @sent_at),
         {sent, ""} <- Integer.parse(timestamp),
         true <- Integer.to_string(sent) == timestamp,
         %{method: method, request_uri: @uri} <- context,
         :ok <-
           Signature.hmac(method <> decoded_uri(@uri) <> body <> timestamp, signature, key,
             encoding: :base64
           ) do
      {:ok, %SignedTimestamp{unix_ms: sent}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_signature}
    end
  end

  defp header(headers, name), do: for({^name, value} <- headers, do: value)

  # Decode the documented characters once, including escapes in the query value.
  defp decoded_uri(uri) do
    Regex.replace(~r/%(?:3a|2f|3f|40|21|24|27|28|29|2a|2c|3b)/i, uri, &URI.decode/1)
  end

  @impl true
  def verified_members(payload, _facts, %{authority: authority})
      when authority in ["custody", "publisher"] do
    payload
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn
      {event, index}, {:ok, members} ->
        case project(event, index) do
          {:ok, member} -> {:cont, {:ok, [member | members]}}
          {:error, _} = error -> {:halt, error}
        end
    end)
  end

  defguardp is_positive(value) when is_integer(value) and value > 0
  defguardp is_count(value) when is_integer(value) and value >= 0

  defp project(
         %{
           "appId" => @app_id,
           "portalId" => portal,
           "subscriptionId" => subscription,
           "eventId" => event,
           "objectId" => object,
           "occurredAt" => occurred,
           "subscriptionType" => topic,
           "attemptNumber" => attempt
         } = input,
         index
       )
       when is_positive(portal) and is_positive(subscription) and is_integer(event) and
              is_integer(object) and is_integer(occurred) and is_count(attempt) and
              topic in [@topic, "contact.creation", "contact.merge"] do
    {:ok,
     %VerifiedMember{
       index: index,
       subject: %VerifiedSubject{kind: :portal, id: Integer.to_string(portal)},
       topic: topic,
       stable_fields: Map.keys(input) -- ["attemptNumber"],
       facts: %{"portal" => portal, "subscription" => subscription}
     }}
  end

  defp project(_input, _index), do: {:error, :malformed_payload}

  @impl true
  def assert_source_binding(%{topic: "contact.merge"}, _route), do: {:error, :mismatch}
  def assert_source_binding(_evidence, _route), do: :ok

  @impl true
  def parse_event_type(%{"propertyName" => "classification_failure"}, _context),
    do: raise("fixture classification failed")

  def parse_event_type(%{"propertyName" => "unsupported_event"}, _context),
    do: {:ok, :unsupported_event}

  def parse_event_type(%{"subscriptionType" => @topic, "portalId" => portal}, %{
        verified_facts: %{"portal" => portal}
      }),
      do: {:ok, :property_change}

  def parse_event_type(%{"subscriptionType" => "contact.creation", "portalId" => portal}, %{
        verified_facts: %{"portal" => portal}
      }),
      do: {:ok, :creation}

  @impl true
  def handle_event(:property_change, %{"propertyName" => "receipt_test"} = member, context) do
    observe({:receipt_member, self(), member, context})

    receive do
      {:receipt_result, result} -> result
    end
  end

  def handle_event(type, member, context) when type in [:property_change, :creation] do
    observe({:batch_handled, member, context})
    {:ok, nil}
  end

  @impl true
  def response_batch({:ok, %{reason: nil}}),
    do: {200, [{"request-id", "replace-attempt"}], "accepted"}

  def response_batch({:ok, _failure}), do: {200, [], "would acknowledge a partial batch"}
  def response_batch({:error, _failure}), do: :default

  def resolve(subject, route, index) do
    observe({:batch_lookup, subject.id})

    query =
      index
      |> Ash.Query.for_read(:lookup, %{}, authorize?: true)
      |> Ash.Query.do_filter(authority: route.authority, subject: subject.id)

    case Ash.read_one(query, authorize?: true) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, row} ->
        {:ok,
         %EnrollmentRef{
           id: row.enrollment,
           revision: row.revision,
           authority: row.authority,
           provider_alias: row.provider_alias,
           tenant: row.tenant_id,
           scope: %{topic: row.topic}
         }}

      {:error, _error} ->
        {:error, :unavailable}
    end
  end

  def checkpoint(_event, _measurements, _metadata, {owner, :kill}) do
    send(owner, :batch_checkpoint)
    Process.exit(self(), :kill)
  end

  def checkpoint(_event, _measurements, _metadata, {owner, :wait}) do
    unless Process.get(:member_checkpoint_reached) do
      Process.put(:member_checkpoint_reached, true)
      send(owner, {:batch_checkpoint, self()})

      receive do
        :continue_batch -> :ok
      end
    end
  end

  def observe(message) do
    if owner = Process.whereis(__MODULE__), do: send(owner, message)
  end

  def headers(material, body, timestamp) do
    timestamp = Integer.to_string(timestamp)
    # This fixture computes the signature from the protocol input directly.
    input = ["POST", "https://hooks.example.test/member%2Bbatch?next=/events", body, timestamp]
    signature = :crypto.mac(:hmac, :sha256, material, input) |> Base.encode64()
    [{@signature, signature}, {@sent_at, timestamp}]
  end
end

defmodule AshHooks.Test.TimestampFreeMembers do
  @moduledoc false

  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-test-member-mac"}]

  alias AshHooks.Test.MemberDelivery

  @impl true
  defdelegate verification_coverage(), to: MemberDelivery

  @impl true
  defdelegate verified_members(payload, facts, route), to: MemberDelivery

  @impl true
  defdelegate parse_event_type(payload, context), to: MemberDelivery

  @impl true
  defdelegate handle_event(type, payload, context), to: MemberDelivery
end
