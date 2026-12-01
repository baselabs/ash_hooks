# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.X509FieldSignatureTest do
  use ExUnit.Case, async: true

  alias AshHooks.{Egress, RemoteKeyProfile}

  alias AshHooks.ConfirmationPolicy.Reconciliation
  alias AshHooks.Inbound.VerifiedRouting
  alias AshHooks.Provider.{Scheme, SignedTimestamp}
  alias AshHooks.VerificationKeys.{FieldSignature, X509}

  @fixtures "test/fixtures/sns_v2"
  @at DateTime.to_unix(~U[2026-11-30 01:48:00Z], :millisecond)
  @files ~w(01-SubscriptionConfirmation 02-Notification 03-Notification
    04-SubscriptionConfirmation 05-Notification 06-UnsubscribeConfirmation)

  defmodule HandwrittenTopicProjection do
    @moduledoc false
    def verification_coverage, do: {:facts, :topic, "TopicArn", "TopicArn"}
  end

  test "diagnostics print only the permitted confirmation and verification fields" do
    reconciliation = inspect(%Reconciliation{status: :send, token: "hidden control argument"})
    assert reconciliation =~ "status: :send"
    refute reconciliation =~ "token:"
    refute reconciliation =~ "hidden control argument"

    candidate =
      inspect(%FieldSignature{
        facts: %{"MessageId" => "visible-message"},
        unix_ms: @at,
        fields: %{"Token" => "hidden field", "SubscribeURL" => "hidden subscribe URL"},
        url: "https://example.org/hidden-location",
        signature: "hidden signature"
      })

    assert candidate =~ ~s(facts: %{"MessageId" => "visible-message"})
    assert candidate =~ "unix_ms: #{@at}"
    refute candidate =~ "hidden"
    refute candidate =~ ~r/fields:|url:|signature:/
  end

  test "SNS scheme metadata describes only the approved verification configuration" do
    assert Scheme.signature_source(scheme(:line)) == :body
    assert Scheme.remote_key_algorithm(scheme(:line)) == :rsa_pkcs1_sha256
    refute VerifiedRouting.valid_coverage?(HandwrittenTopicProjection)

    assert_raise ArgumentError, ~r/SNS v2 pins RSA PKCS#1 SHA-256/, fn ->
      :line |> scheme_options() |> Keyword.put(:encoding, :base64) |> Scheme.new!()
    end
  end

  test "malformed body fields are refused before signature verification" do
    {:ok, key, _expiry} = X509.validate(fixture("SigningCertURL-01.pem"), material(), @at)
    payload = Jason.decode!(fixture("02-Notification.body"))
    verifier = scheme(:json)

    assert {:error, :invalid_signature} =
             Scheme.verify(
               Jason.encode!(Map.delete(payload, "SigningCertURL")),
               %{},
               key,
               verifier
             )

    for {field, value} <- [{"MessageId", 0}, {"Message", %{"data" => "not a string"}}] do
      bytes = payload |> Map.put(field, value) |> Jason.encode!()
      assert {:error, :malformed_payload} = Scheme.verify(bytes, %{}, key, verifier)
    end

    oversized = fixture("02-Notification.body") <> :binary.copy(" ", 1_048_576)
    assert {:error, :malformed_payload} = Scheme.verify(oversized, %{}, key, verifier)
  end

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

  test "PKIX evaluates historical validity without excusing a damaged signature" do
    tbs =
      local_certificate()
      |> elem(1)
      |> put_elem(5, validity(~c"261001000000Z", ~c"261101000000Z"))

    leaf = :public_key.pkix_sign(tbs, fixture_ca_key())
    history = DateTime.to_unix(~U[2026-10-15 00:00:00Z], :millisecond)
    trust = local_trust()

    assert {:ok, key, _} = X509.validate(leaf, trust, history)
    assert key.kind == :rsa_pkcs1_sha256
    assert {:error, :invalid_certificate} = X509.validate(leaf, trust, @at)

    changed_signature = rem(:binary.last(leaf) + 1, 256)
    signed_prefix = binary_part(leaf, 0, byte_size(leaf) - 1)

    assert {:error, :invalid_certificate} =
             X509.validate(signed_prefix <> <<changed_signature>>, trust, history)
  end

  test "decoded certificates with missing extensions and malformed ASN.1 time fail closed" do
    certificate = local_certificate()
    tbs = elem(certificate, 1)

    no_extensions = tbs |> put_elem(1, :v1) |> put_elem(10, :asn1_NOVALUE)

    assert {:error, :invalid_certificate} =
             X509.validate(encode_certificate(certificate, no_extensions), local_trust(), @at)

    for bad_start <- [~c"261131000000Z", ~c"2611300000Z"] do
      altered = put_elem(tbs, 5, validity(bad_start, ~c"271130000000Z"))

      assert {:error, :invalid_certificate} =
               X509.validate(encode_certificate(certificate, altered), local_trust(), @at)
    end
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

    for topic <- ["arn:aws:sns:invalid", String.duplicate("x", 257)] do
      assert {:error, _} = RemoteKeyProfile.validate(%{profile | topics: [topic]})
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

  defp local_certificate do
    [{:Certificate, der, :not_encrypted}] =
      "test/fixtures/tls/server-sns-san.pem" |> File.read!() |> :public_key.pem_decode()

    :public_key.pkix_decode_cert(der, :otp)
  end

  defp fixture_ca_key do
    [pem] = "test/fixtures/tls/local-ca.key" |> File.read!() |> :public_key.pem_decode()
    :public_key.pem_entry_decode(pem)
  end

  defp validity(first, last), do: {:Validity, {:utcTime, first}, {:utcTime, last}}

  defp encode_certificate(certificate, tbs),
    do: :public_key.pkix_encode(:OTPCertificate, put_elem(certificate, 1, tbs), :otp)

  defp local_trust do
    {:ok, anchors} = X509.bundle([File.read!("test/fixtures/tls/local-ca.pem")])
    %{anchors: anchors, intermediates: []}
  end

  defp scheme(format), do: format |> scheme_options() |> Scheme.new!()

  defp scheme_options(format) do
    [
      algorithm: :rsa_pkcs1_sha256,
      signature: {:sns_v2, format},
      signed_timestamp: {{:body_field, "Timestamp"}, 86_400, 60, 5}
    ]
  end
end
