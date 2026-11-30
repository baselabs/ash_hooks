defmodule AshHooks.X509FieldSignatureTest do
  use ExUnit.Case, async: true

  alias AshHooks.{Egress, RemoteKeyProfile}
  alias AshHooks.Provider.Scheme
  alias AshHooks.Provider.SignedTimestamp
  alias AshHooks.VerificationKeys.{FieldSignature, X509}

  @fixtures "test/fixtures/sns_v2"
  @at DateTime.to_unix(~U[2026-11-30 01:48:00Z], :millisecond)
  @files ~w(01-SubscriptionConfirmation 02-Notification 03-Notification
    04-SubscriptionConfirmation 05-Notification 06-UnsubscribeConfirmation)

  test "genuine SNS v2 bodies verify against a chain with no leaf pin" do
    {:ok, key, _expiry} = X509.validate(fixture("SigningCertURL-01.pem"), material(), @at)

    for file <- @files do
      bytes = fixture(file <> ".body")
      message_format = if file == "02-Notification", do: :json, else: :line

      assert {:ok, %SignedTimestamp{facts: facts}} =
               Scheme.verify(bytes, %{json_decoder: &Jason.decode/1}, key, scheme(message_format))

      assert Map.keys(facts) |> Enum.sort() == ~w(MessageId TopicArn Type)
    end
  end

  test "each signed field matters, including the optional subject and control fields" do
    {:ok, key, _expiry} = X509.validate(fixture("SigningCertURL-01.pem"), material(), @at)

    for file <- @files do
      payload = Jason.decode!(fixture(file <> ".body"))

      for field <- FieldSignature.signed_fields(payload) do
        value =
          case field do
            "Timestamp" -> "2026-11-30T01:47:01.743Z"
            "Type" -> "unknown"
            other -> payload[other] <> "x"
          end

        bytes = payload |> Map.put(field, value) |> Jason.encode!()
        assert {:error, _} = Scheme.verify(bytes, %{}, key, scheme(:line))
      end
    end

    payload = Jason.decode!(fixture("03-Notification.body"))

    for changed <- [
          Map.put(payload, "Subject", ""),
          Map.put(payload, "Subject", "x\nTimestamp\ny"),
          Map.update!(payload, "Message", &(&1 <> "\nSubject\nx"))
        ] do
      assert {:error, _} = Scheme.verify(Jason.encode!(changed), %{}, key, scheme(:line))
    end

    assert {:error, :malformed_payload} =
             Scheme.verify(
               ~S({"Type":"Notification","\u0054ype":"Notification"}),
               %{},
               key,
               scheme(:line)
             )
  end

  test "PKIX refuses expiry, missing intermediates and untrusted chains" do
    leaf = fixture("SigningCertURL-01.pem")
    assert {:error, _} = X509.validate(leaf, material(), @at + 180 * 86_400_000)
    assert {:error, _} = X509.validate(leaf, %{material() | intermediates: []}, @at)

    local = File.read!("test/fixtures/tls/local-ca.pem")
    assert {:ok, [local_root]} = X509.bundle([local])
    assert {:error, _} = X509.validate(leaf, %{material() | anchors: [local_root]}, @at)
  end

  test "configured trust accepts CA material and refuses invalid or unsupported declarations" do
    leaf = fixture("SigningCertURL-01.pem")
    root = fixture("AmazonRootCA1.pem")
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(root)
    assert {:ok, [^der]} = X509.bundle([der])
    assert {:error, :invalid_certificate} = X509.bundle([leaf])
    assert {:error, :invalid_certificate} = X509.bundle([<<"not certificate material">>])
    assert {:error, :invalid_certificate} = X509.bundle(List.duplicate(root, 8))
    assert {:error, :invalid_certificate} = X509.validate(<<>>, material(), @at)

    profile = %RemoteKeyProfile{
      authority: "issuer",
      format: :x509,
      trust_revision: 1,
      partition: :aws,
      algorithms: [:rsa_pkcs1_sha256],
      topics: ["arn:aws:sns:us-east-2:111122223333:topic"],
      intermediates: [fixture("Amazon-RSA-2048-M04.pem")]
    }

    assert {:ok, compiled} = RemoteKeyProfile.validate(profile)
    assert {:ok, _, _} = X509.validate(leaf, compiled, @at)

    for region <- ["cn-north-1", "us-gov-west-1"] do
      topics = ["arn:aws:sns:#{region}:111122223333:topic"]
      assert {:error, _} = RemoteKeyProfile.validate(%{profile | topics: topics})
    end

    for partition <- [:aws_cn, :aws_us_gov] do
      assert {:error, _} = RemoteKeyProfile.validate(%{profile | partition: partition})
    end
  end

  test "fixture ports can only dial the local HTTP receiver" do
    url = "https://public-receiver.test/"

    assert {:error, _} = Egress.destination(url, fixture_port: 4096)

    assert {:ok, destination} =
             Egress.destination(url, fixture_port: 4096, validate_destination: false)

    assert {:error, %{reason: :unsafe_destination, sent: :none}} =
             Egress.request(destination, :get, url, [], nil)
  end

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  defp material do
    {:ok, intermediates} = X509.bundle([fixture("Amazon-RSA-2048-M04.pem")])
    {:ok, anchors} = X509.bundle([fixture("AmazonRootCA1.pem")])
    %{intermediates: intermediates, anchors: anchors}
  end

  defp scheme(format) do
    Scheme.new!(
      algorithm: :rsa_pkcs1_sha256,
      signature: {:sns_v2, format},
      signed_timestamp: {{:body_field, "Timestamp"}, 86_400, 60, 5}
    )
  end
end
