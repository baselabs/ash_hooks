# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.VerificationKeys.FieldSignature do
  @moduledoc false

  alias AshHooks.Provider.{Signature, SignedTimestamp}
  alias AshHooks.VerificationKeys.StrictJson

  @notify ~w(Message MessageId Timestamp TopicArn Type)
  @control ~w(Message MessageId SubscribeURL Timestamp Token TopicArn Type)
  @types ~w(Notification SubscriptionConfirmation UnsubscribeConfirmation)
  @facts ~w(MessageId TopicArn Type)
  @control_prefix "x509-control-sha256:v1:"
  @topic ~r/\Aarn:aws:sns:([a-z]{2}(?:-[a-z]+)+-[0-9]+):[0-9]{12}:[A-Za-z0-9_-]+(?:\.fifo)?\z/
  @locator_path ~r/\ASimpleNotificationService-[0-9a-f]+\.pem\z/

  @derive {Inspect, only: [:facts, :unix_ms]}
  defstruct [:fields, :facts, :unix_ms, :url, :signature]

  def candidate(body, decoder, format) do
    with {:ok, payload} <- decode(body, decoder),
         {:ok, signature} <- signature(payload),
         {:ok, fields, unix_ms} <- signed_payload(payload, format),
         url when is_binary(url) <- payload["SigningCertURL"] do
      {:ok,
       %__MODULE__{
         fields: fields,
         facts: Map.take(payload, @facts),
         unix_ms: unix_ms,
         url: url,
         signature: signature
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_signature}
    end
  end

  defp decode(body, decoder) when byte_size(body) <= 1_048_576 do
    with {:ok, payload} when is_map(payload) <- StrictJson.decode(body),
         {:ok, ^payload} <- decoder.(body) do
      {:ok, payload}
    else
      _ -> {:error, :malformed_payload}
    end
  end

  defp decode(_body, _decoder), do: {:error, :malformed_payload}

  defp signature(%{"SignatureVersion" => "2", "Signature" => encoded})
       when is_binary(encoded) and byte_size(encoded) in 344..684 do
    with {:ok, bytes} when byte_size(bytes) in 256..512 <- Base.decode64(encoded),
         ^encoded <- Base.encode64(bytes) do
      {:ok, encoded}
    else
      _ -> {:error, :invalid_signature}
    end
  end

  defp signature(_payload), do: {:error, :invalid_signature}

  defp signed_payload(%{"Type" => type} = payload, format) when type in @types do
    fields = signed_fields(payload)

    with true <- Enum.all?(fields -- ["Message"], &metadata?(payload, &1)),
         true <- message?(type, payload["Message"], format),
         true <- type == "Notification" or not Map.has_key?(payload, "Subject"),
         {:ok, sent, 0} <- DateTime.from_iso8601(payload["Timestamp"]),
         unix_ms = DateTime.to_unix(sent, :millisecond),
         true <- SignedTimestamp.valid_time?(unix_ms) do
      {:ok, Map.take(payload, fields), unix_ms}
    else
      _ -> {:error, :malformed_payload}
    end
  end

  defp signed_payload(_payload, _format), do: {:error, :malformed_payload}

  def signed_fields(%{"Type" => "Notification", "Subject" => _}),
    do: List.insert_at(@notify, 2, "Subject")

  def signed_fields(%{"Type" => "Notification"}), do: @notify
  def signed_fields(_payload), do: @control

  defp metadata?(%{"Subject" => ""}, "Subject"), do: true
  defp metadata?(payload, field), do: line?(payload[field], 2_048)

  defp line?(value, bound)
       when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= bound,
       do: :binary.match(value, ["\r", "\n", <<0>>]) == :nomatch

  defp line?(_value, _bound), do: false

  defp message?("Notification", message, :line), do: line?(message, 65_536)

  defp message?("Notification", message, :json) when is_binary(message),
    do: match?({:ok, _}, StrictJson.decode(message))

  defp message?("Notification", message, :line_or_json),
    do: message?("Notification", message, :line) or message?("Notification", message, :json)

  # The two controls have fixed field positions. A multiline Message cannot
  # move a delimiter because each of the following signed values is one line.
  defp message?(type, message, _format) when type != "Notification",
    do: is_binary(message) and byte_size(message) in 1..65_536

  defp message?(_type, _message, _format), do: false

  def verify(body, ctx, key, format) do
    with {:ok, candidate} <- candidate(body, decoder(ctx), format),
         :ok <- verify(candidate, key) do
      {:ok, %SignedTimestamp{facts: candidate.facts, unix_ms: candidate.unix_ms}}
    end
  end

  def verify(%__MODULE__{} = candidate, key),
    do: Signature.rsa(canonical(candidate.fields), candidate.signature, key)

  defp canonical(fields) do
    fields
    |> signed_fields()
    |> Enum.map(fn name -> [name, "\n", Map.fetch!(fields, name), "\n"] end)
    |> IO.iodata_to_binary()
  end

  def selector(body, ctx, format) do
    with {:ok, candidate} <- candidate(body, decoder(ctx), format),
         do: {:ok, {:certificate_url, candidate.url}}
  end

  def payload(body, decoder, format) do
    with {:ok, %__MODULE__{fields: fields}} <- candidate(body, decoder, format),
         do: {:ok, Map.take(fields, @notify ++ ["Subject"])}
  end

  defp decoder(ctx), do: Map.get(ctx, :json_decoder, &Jason.decode/1)

  def topic_region(topic) when is_binary(topic) and byte_size(topic) <= 256 do
    case Regex.run(@topic, topic, capture: :all_but_first) do
      [region] ->
        if String.starts_with?(region, [
             "cn-",
             "us-gov-",
             "us-iso-",
             "us-isob-",
             "eu-isoe-",
             "us-isof-",
             "eusc-"
           ]),
           do: :error,
           else: {:ok, region}

      nil ->
        :error
    end
  end

  def topic_region(_topic), do: :error

  def origin(region), do: "https://sns." <> region <> ".amazonaws.com"

  def locator?(url, region) when byte_size(url) in 1..2_048 do
    prefix = origin(region) <> "/"

    String.starts_with?(url, prefix) and
      Regex.match?(
        @locator_path,
        binary_part(url, byte_size(prefix), byte_size(url) - byte_size(prefix))
      )
  end

  def locator?(_url, _region), do: false

  def identity(%{facts: facts}) do
    prefix =
      if facts["Type"] == "Notification",
        do: "x509-notification-sha256:v1:",
        else: @control_prefix

    hash = :crypto.hash(:sha256, Enum.map(@facts, &[facts[&1], "\n"]))
    prefix <> Base.encode16(hash, case: :lower)
  end

  def control_prefix, do: @control_prefix

  def control_id?(@control_prefix <> _), do: true
  def control_id?(_id), do: false
end
