# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.X509IngressTest.Sender do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :rsa_pkcs1_sha256,
      signature: {:sns_v2, :line},
      signed_timestamp: {{:body_field, "Timestamp"}, 86_400, 60, 5}
    ]

  @impl true
  def handshake(_request), do: {:respond, 418, [], ""}

  def paused?, do: Process.get(:x509_test_paused, false)
end

defmodule AshHooks.X509IngressTest.Host do
  @moduledoc false

  alias AshHooks.ConfirmationPolicy.Reconciliation
  alias AshHooks.Inbound.{EnrollmentRef, VerifiedSubject}
  alias AshHooks.Phase

  def stage(resource, input, context) do
    args = input.arguments
    nonce = :crypto.strong_rand_bytes(12)
    key = Process.get(:x509_test_vault_key)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, args.token, args.reference, true)

    attributes = %{
      reference: args.reference,
      topic_arn: args.topic_arn,
      protected_token: Base.encode64(nonce <> tag <> ciphertext)
    }

    with {:ok, _} <-
           Ash.create(resource, attributes,
             action: :store,
             tenant: context.tenant,
             context: Phase.context(resource),
             authorize?: true
           ) do
      {:ok, context.actor != :declined}
    end
  end

  def resolve(%VerifiedSubject{kind: :topic, id: topic}, %{topic: topic} = route) do
    {:ok,
     %EnrollmentRef{
       authority: route.authority,
       id: "enrolled-topic",
       revision: 1,
       provider_alias: :topic,
       tenant: 1,
       scope: %{}
     }}
  end

  def reconcile(resource, input, context) do
    %{topic_arn: topic, reference: reference} = input.arguments

    case Ash.get(resource, reference,
           tenant: context.tenant,
           context: Phase.context(resource),
           authorize?: true
         ) do
      {:ok, %{topic_arn: ^topic, confirmed: true}} ->
        {:ok, %Reconciliation{status: :confirmed}}

      {:ok, %{topic_arn: ^topic}} when context.actor == :uncertain ->
        {:ok, %Reconciliation{status: :unknown}}

      {:ok, %{topic_arn: ^topic}} when context.actor == :expired ->
        {:ok, %Reconciliation{status: :expired}}

      {:ok, %{topic_arn: ^topic, protected_token: protected_token}} ->
        <<nonce::binary-size(12), tag::binary-size(16), ciphertext::binary>> =
          Base.decode64!(protected_token)

        token =
          :crypto.crypto_one_time_aead(
            :aes_256_gcm,
            Process.get(:x509_test_vault_key),
            nonce,
            ciphertext,
            reference,
            tag,
            false
          )

        {:ok, %Reconciliation{status: :send, token: token}}

      _ ->
        {:ok, %Reconciliation{status: :unknown}}
    end
  end
end

defmodule AshHooks.X509IngressTest.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end

if Code.ensure_loaded?(Plug.Test) do
  defmodule AshHooks.X509IngressTest.Cases do
    @moduledoc false

    import ExUnit.Assertions
    import ExUnit.Callbacks
    import ExUnit.CaptureLog

    alias AshHooks.{Info, Ingress, Phase, RemoteKeyProfile}

    alias AshHooks.Errors.Invalid.{InvalidSignature, StaleTimestamp, UnknownSource}
    alias AshHooks.Errors.Unknown.{KeyUnavailable, ReplayStoreUnavailable}
    alias AshHooks.Inbound.RouteBinding
    alias AshHooks.RemoteKeyProfile.Verified
    alias AshHooks.Test.{HttpReceiver, RegistryRepo, RemoteKeyEnrollment}
    alias AshHooks.VerificationKeys.{Cache, FieldSignature}
    alias AshHooks.X509IngressTest.{Domain, Host, Sender}

    alias __MODULE__, as: Cases

    @fixtures "test/fixtures/sns_v2"
    @tls "test/fixtures/tls"
    @instant DateTime.to_unix(~U[2026-11-30 01:48:00Z], :millisecond)
    @files ~w(01-SubscriptionConfirmation 02-Notification 03-Notification
      04-SubscriptionConfirmation 05-Notification 06-UnsubscribeConfirmation)
    @host "sns.us-east-2.amazonaws.com"
    @west "sns.us-west-2.amazonaws.com"

    defmacro __using__(lane) do
      tests =
        for {function, name, tags} <- scenarios() do
          quote do
            @tag unquote(Macro.escape(tags))
            @tag scenario: unquote(function)
            test unquote(name), context do
              Cases.unquote(function)(context)
            end
          end
        end

      quote do
        use ExUnit.Case, async: false
        @moduletag unquote(if lane == :postgres, do: :postgres, else: [])

        setup_all do
          Cases.start_repo(unquote(lane))
        end

        setup context do
          Cases.setup_case(context, __MODULE__, unquote(lane))
        end

        unquote_splicing(tests)
      end
    end

    defp scenarios do
      [
        {:captured_deliveries,
         "all six captured bodies run through direct and Plug ingress with one live leaf", []},
        {:verify_only, "verify-only returns SNS evidence and leaves controls to the caller",
         [auto: true]},
        {:verify_only_refusals, "verify-only rejects malformed or out-of-profile SNS bodies", []},
        {:verify_only_runtime, "verify-only uses current SNS enrollment and its whole deadline",
         [runtime: :peers]},
        {:verify_only_historical, "verify-only accepts SNS messages older than seven days",
         [at: @instant + 8 * 86_400_000]},
        {:verify_only_json, "verify-only accepts a signed multiline JSON message",
         [rollover: true]},
        {:runtime_enrollment,
         "runtime SNS enrollment gates key retrieval, cached keys and confirmation recovery",
         [runtime: :peers, auto: true]},
        {:raw_locator_refusals,
         "version, signature, exact topic and raw locator refusals perform zero DNS or HTTP", []},
        {:signed_freshness,
         "freshness runs after the cryptographic verdict and rejects signed staleness",
         [at: @instant + 86_400_000]},
        {:cached_certificate_expiry,
         "a fresh cache entry cannot verify after the signing leaf expires", []},
        {:certificate_rollover,
         "rollover by construction validates a new leaf's key at a different admitted URL",
         [rollover: true]},
        {:signing_provenance, "wrong signing SAN fails even when TLS, CA, and key are valid",
         [rollover: true]},
        {:bounded_key_fetches,
         "enrolled forged locators coalesce, respect the authority cap and get a bounded negative memo",
         [hold: true]},
        {:receipt_only_confirmation, "receipt-only routes still reconcile signed confirmations",
         [auto: true, receipt_only: true]},
        {:manual_receipt_only_confirmation, "receipt-only routes keep manual control metadata",
         [receipt_only: true]},
        {:durable_confirmation,
         "confirmation ACK follows the receipt and protected token transaction", [auto: true]},
        {:confirmation_query_refusals,
         "a correctly signed control with an alternate authority or query cannot enqueue",
         [auto: true, rollover: true]},
        {:lost_confirmation_response,
         "a lost response reconciles provider state before a retry can send",
         [auto: true, lose_response: true]},
        {:tenant_confirmation,
         "tenant binding and the pending action guard the same receipt transaction",
         [auto: true, tenant_fixture: true, runtime: true]},
        {:confirmation_store_failure,
         "a failed reference write rolls back confirmation admission",
         [auto: true, keyword_policy: true]},
        {:unsafe_confirmation_recovery,
         "recovery needs an intact reference, a usable key, and a closed transaction",
         [auto: true]}
      ]
    end

    def start_repo(:sqlite) do
      config = Application.fetch_env!(:ash_hooks, AshHooks.Test.Repo)
      {:ok, pid} = RegistryRepo.start_link(config)
      Process.unlink(pid)
      on_exit(fn -> Supervisor.stop(pid) end)
    end

    def start_repo(:postgres), do: :ok

    defp database(:sqlite) do
      %{
        repo: RegistryRepo,
        layer: AshSqlite.DataLayer,
        table: "x509_inbound",
        parameter: "?",
        types: {"TEXT", "TEXT", "TEXT"}
      }
    end

    defp database(:postgres) do
      %{
        repo: AshHooks.TestPostgres.Repo,
        layer: AshPostgres.DataLayer,
        table: "pg_x509_inbound",
        parameter: "$1",
        types: {"UUID", "JSONB", "TIMESTAMP(6)"}
      }
    end

    def setup_case(context, test_module, lane) do
      db = database(lane)
      Process.put(:x509_test_vault_key, :crypto.strong_rand_bytes(32))
      start_supervised!({Cache, []})
      original = fixture_json("01-SubscriptionConfirmation")
      cert_path = URI.new!(original["SigningCertURL"]).path
      root = Keyword.fetch!(HttpReceiver.tls_opts(), :cacerts)
      names = Enum.map([@host, @west], &String.to_charlist/1)
      address = {127, 0, 0, 1}
      :ok = :inet_db.add_host(address, names)

      on_exit(fn -> :inet_db.del_host(address) end)

      {server, port} =
        HttpReceiver.start(
          socket_type:
            {:ssl,
             [
               certfile: String.to_charlist(Path.join(@tls, "server-sns-san.pem")),
               keyfile: String.to_charlist(Path.join(@tls, "server.key"))
             ]},
          response: receiver_response(context, cert_path, db)
        )

      on_exit(fn -> :inets.stop(:httpd, server) end)

      scenario = context.scenario |> Atom.to_string() |> Macro.camelize()
      namespace = Module.concat(test_module, scenario)
      ledger = Module.concat(namespace, Ledger)
      storage = Module.concat(namespace, Subscription)
      west_topic = String.replace(original["TopicArn"], "us-east-2", "us-west-2")
      tenant? = Map.get(context, :tenant_fixture, false)
      source = if tenant?, do: Module.concat(namespace, Enrollment)

      on_exit(fn ->
        Enum.each(Enum.reject([ledger, storage, source], &is_nil/1), &unload/1)

        db.repo.query!("DROP TABLE IF EXISTS #{db.table}_receipts")
        db.repo.query!("DROP TABLE IF EXISTS #{db.table}_subscriptions")
        if tenant?, do: db.repo.query!("DROP TABLE IF EXISTS #{db.table}_sources")
      end)

      if tenant?, do: compile_tenant_source(db, ledger, source)
      compile_storage(db, storage, tenant?)

      enrollment = %{
        ledger: ledger,
        storage: storage,
        port: port,
        tls_cacerts: root,
        topics: [original["TopicArn"], west_topic],
        source: source
      }

      compile_ledger(db, enrollment, context)

      create_tables(db, tenant?)

      %{
        db: db,
        ledger: ledger,
        source: source,
        original: original,
        cert_path: cert_path,
        west_topic: west_topic
      }
    end

    def captured_deliveries(ctx) do
      assert {:error, :key_unavailable} =
               ctx.ledger |> Info.remote_key_profile(:publisher) |> Cache.warm()

      for file <- @files do
        expected = fixture_json(file)["Type"]

        assert {:ok, :created, %{status: :processed, payload: %{"Type" => ^expected} = payload}} =
                 Ingress.ingest(ctx.ledger, :events, fixture(file <> ".body"), %{})

        assert conn(ctx, file).status == 200
        refute Map.has_key?(payload, "UnsubscribeURL")
        refute Map.has_key?(payload, "SubscribeURL")
        refute Map.has_key?(payload, "Token")
      end

      path = ctx.cert_path

      assert_receive {:http_received, %{method: "GET", path: ^path, headers: %{"host" => @host}}}

      refute_receive {:http_received, _}, 50
    end

    def verify_only(ctx) do
      bytes = fixture("03-Notification.body")
      envelope = Jason.decode!(bytes)
      payload = Map.take(envelope, FieldSignature.signed_fields(envelope))
      topic = payload["TopicArn"]
      {:ok, signed_at, 0} = DateTime.from_iso8601(payload["Timestamp"])
      signed_at_ms = DateTime.to_unix(signed_at, :millisecond)

      assert {:ok,
              %Verified{
                profile: :publisher,
                format: :x509,
                source: ^topic,
                identity: identity,
                signed_at_ms: ^signed_at_ms,
                payload: ^payload
              } = verified} = RemoteKeyProfile.verify(ctx.ledger, :publisher, bytes)

      refute inspect(verified) =~ "payload:"
      refute inspect(verified) =~ payload["Message"]

      unsigned =
        Map.merge(envelope, %{
          "MessageAttributes" => %{"forged" => true},
          "UnsubscribeURL" => "https://forged.example"
        })

      assert {:ok, %Verified{payload: ^payload}} =
               RemoteKeyProfile.verify(ctx.ledger, :publisher, Jason.encode!(unsigned))

      assert {:ok, %Verified{payload: %{"Type" => "SubscriptionConfirmation"} = control}} =
               RemoteKeyProfile.verify(
                 ctx.ledger,
                 :publisher,
                 fixture("01-SubscriptionConfirmation.body")
               )

      assert control == Map.take(ctx.original, FieldSignature.signed_fields(ctx.original))
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path
      refute_receive {:http_received, _}, 30
      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows

      assert [[0]] ==
               ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_subscriptions").rows

      assert {:ok, :created, %{external_event_id: ^identity}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{})
    end

    def verify_only_refusals(ctx) do
      bytes = fixture("03-Notification.body")
      payload = Jason.decode!(bytes)
      verify = &RemoteKeyProfile.verify(ctx.ledger, :publisher, &1)

      assert {:ok, {:error, :key_unavailable}} = ctx.db.repo.transaction(fn -> verify.(bytes) end)

      assert_raise ArgumentError, ~r/unknown remote key profile :missing/, fn ->
        RemoteKeyProfile.verify(ctx.ledger, :missing, bytes)
      end

      assert {:error, :key_unavailable} =
               RemoteKeyProfile.verify(ctx.ledger, :publisher, bytes, nil)

      for bad <- [nil, "{", :binary.copy("x", 1_048_577)] do
        assert {:error, :malformed_payload} = verify.(bad)
      end

      assert {:error, :malformed_payload} =
               RemoteKeyProfile.verify(ctx.ledger, :publisher, bytes,
                 json_decoder: fn _ -> {:ok, %{}} end
               )

      for {field, value, reason} <- [
            {"TopicArn", payload["TopicArn"] <> "-outside", :unknown_source},
            {"SigningCertURL", payload["SigningCertURL"] <> "?extra=1", :invalid_signature},
            {"Message", "not JSON\nSubject\nforged", :malformed_payload}
          ] do
        assert {:error, ^reason} = verify.(Jason.encode!(Map.put(payload, field, value)))
      end

      refute_receive {:http_received, _}, 30

      assert {:error, :invalid_signature} =
               verify.(Jason.encode!(%{payload | "Message" => "tampered"}))

      assert_receive {:http_received, %{method: "GET"}}
    end

    def verify_only_runtime(ctx) do
      bytes = fixture("03-Notification.body")
      verify = fn -> RemoteKeyProfile.verify(ctx.ledger, :publisher, bytes) end
      profile = Info.remote_key_profile(ctx.ledger, :publisher)
      topic = ctx.original["TopicArn"]

      RemoteKeyEnrollment.put(:publisher, fn -> raise "unavailable enrollment" end)
      assert {:error, :key_unavailable} = verify.()

      RemoteKeyEnrollment.put(:publisher, fn ->
        Process.sleep(profile.timeout_ms + 10)
        [topics: [topic]]
      end)

      assert {:error, :key_unavailable} = verify.()
      refute_receive {:http_received, _}, 30

      RemoteKeyEnrollment.put(:publisher, topics: [topic])
      RemoteKeyEnrollment.put(:secondary, topics: [topic])
      assert {:ok, %Verified{source: ^topic}} = verify.()
      assert_receive {:http_received, %{method: "GET"}}
    end

    def verify_only_historical(ctx) do
      bytes = fixture("03-Notification.body")
      profile = Info.remote_key_profile(ctx.ledger, :publisher)

      assert {:ok, %Verified{signed_at_ms: sent}} =
               RemoteKeyProfile.verify(ctx.ledger, :publisher, bytes)

      assert profile.fixture_time_ms - sent > 7 * 86_400_000
      assert {:error, %StaleTimestamp{}} = Ingress.ingest(ctx.ledger, :events, bytes, %{})
    end

    def verify_only_json(ctx) do
      message = "{\n  \"hello\": \"world\"\n}"

      payload =
        "03-Notification"
        |> fixture_json()
        |> Map.delete("Subject")
        |> Map.put("Message", message)
        |> signed(private_key("server.key"))

      assert {:ok, %Verified{payload: %{"Message" => ^message}}} =
               RemoteKeyProfile.verify(ctx.ledger, :publisher, Jason.encode!(payload),
                 json_decoder: &Jason.decode/1
               )
    end

    def runtime_enrollment(ctx) do
      topic = ctx.original["TopicArn"]
      body = fixture("03-Notification.body")
      RemoteKeyEnrollment.put(:secondary, topics: [ctx.west_topic])
      trace_dns()

      for invalid <- [
            fn -> raise "private runtime configuration" end,
            fn -> throw("private runtime configuration") end,
            fn -> exit("private runtime configuration") end,
            %{topics: [topic]},
            [topics: [topic], authority: "other"],
            [topics: []],
            [topics: for(index <- 1..65, do: "#{topic}-#{index}")],
            [topics: [String.replace(topic, "arn:aws:", "arn:aws-cn:")]],
            [topics: [topic, topic]],
            [topics: topic]
          ] do
        RemoteKeyEnrollment.put(:publisher, invalid)
        assert {:error, %KeyUnavailable{}} = Ingress.ingest(ctx.ledger, :events, body, %{})
      end

      RemoteKeyEnrollment.put(:publisher, topics: ["#{topic}-other"])
      assert {:error, %UnknownSource{}} = Ingress.ingest(ctx.ledger, :events, body, %{})

      # a peer whose enrollment cannot be read cannot prove the topic is exclusive
      RemoteKeyEnrollment.put(:publisher, topics: [topic])
      RemoteKeyEnrollment.put(:secondary, fn -> raise "private runtime configuration" end)
      assert {:error, %KeyUnavailable{}} = Ingress.ingest(ctx.ledger, :events, body, %{})

      RemoteKeyEnrollment.put(:secondary, topics: [topic])

      for route <- [:events, :secondary] do
        assert {:error, %UnknownSource{}} = Ingress.ingest(ctx.ledger, route, body, %{})
      end

      refute_receive {:http_received, _}, 30
      refute_received {:trace, _, :call, {:inet, :getaddr, _}}

      RemoteKeyEnrollment.put(:secondary, topics: [ctx.west_topic])

      RemoteKeyEnrollment.put(:publisher, fn ->
        send(self(), :resolve_publisher)
        [topics: [topic]]
      end)

      assert {:ok, :created, %{status: :processed}} =
               Ingress.ingest(ctx.ledger, :events, body, %{})

      assert_received :resolve_publisher
      refute_received :resolve_publisher
      path = ctx.cert_path
      assert_receive {:http_received, %{path: ^path}}
      assert conn(ctx, "01-SubscriptionConfirmation").status == 200

      RemoteKeyEnrollment.put(:publisher, topics: ["#{topic}-other"])
      assert {:error, %UnknownSource{}} = Ingress.ingest(ctx.ledger, :events, body, %{})
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      refute_receive {:http_received, _}, 30

      # an unreadable enrollment during recovery retries without confirming
      RemoteKeyEnrollment.put(:publisher, fn -> raise "private runtime configuration" end)
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      refute_receive {:http_received, _}, 30

      RemoteKeyEnrollment.put(:publisher, topics: [topic])
      assert {:ok, :duplicate, _} = Ingress.ingest(ctx.ledger, :events, body, %{})
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      assert_receive {:http_received, request}
      assert_confirmation_target(request, ctx.original)
      refute_receive {:http_received, _}, 30
    end

    def raw_locator_refusals(ctx) do
      details = fixture_json("03-Notification")
      url = details["SigningCertURL"]
      trace_dns()

      for mutated <- [
            String.replace(url, @host, String.upcase(@host)),
            String.replace(url, @host, @host <> "."),
            String.replace(url, @host, @host <> ":443"),
            String.replace(url, @host, @host <> ":8443"),
            url <> "?foo=bar",
            url <> "#anchor",
            url <> String.duplicate("x", 2_048),
            String.replace(url, @host, "user@" <> @host),
            String.replace(url, "Simple", "%53imple"),
            String.replace(url, "Simple", "%2553imple"),
            String.replace(url, "Simple", "sub/../Simple"),
            String.replace(url, @host, @west)
          ] do
        bad = Map.put(details, "SigningCertURL", mutated)
        assert {:error, %InvalidSignature{}} = ingest(ctx, bad)
        assert conn(ctx, Jason.encode!(bad), :events).status == 400
      end

      for {field, value} <- [
            {"SignatureVersion", "1"},
            {"SignatureVersion", "3"},
            {"Signature", "%%%"},
            {"Signature", String.duplicate("%", 344)}
          ] do
        assert {:error, %InvalidSignature{}} = ingest(ctx, Map.put(details, field, value))
      end

      assert {:error, %UnknownSource{}} =
               ingest(ctx, Map.update!(details, "TopicArn", &(&1 <> "-outside")))

      refute_receive {:trace, _, :call, {:inet, :getaddr, _}}, 50
      refute_receive {:http_received, _}, 50

      assert {:ok, :created, _} = ingest(ctx, details)

      assert_receive {:trace, _, :call,
                      {:inet, :getaddr, [~c"sns.us-east-2.amazonaws.com", :inet, _]}}

      assert_receive {:http_received, %{method: "GET"}}
    end

    def signed_freshness(ctx) do
      bytes = fixture("03-Notification.body")
      assert {:error, %StaleTimestamp{}} = Ingress.ingest(ctx.ledger, :events, bytes, %{})

      details = Jason.decode!(bytes)
      assert {:error, %InvalidSignature{}} = ingest(ctx, Map.put(details, "Message", "forged"))
      assert conn(ctx, "03-Notification").status == 400
      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows
    end

    def cached_certificate_expiry(ctx) do
      profile = Info.remote_key_profile(ctx.ledger, :publisher)
      bytes = fixture("03-Notification.body")
      url = Jason.decode!(bytes)["SigningCertURL"]
      path = ctx.cert_path

      verify = fn time ->
        deadline = System.monotonic_time(:millisecond) + profile.timeout_ms

        with {:ok, key} <- Cache.lookup(profile, url, nil, {:certificate, time}, deadline),
             do: Sender.verify_signature(bytes, %{}, key)
      end

      assert {:ok, _} = verify.(@instant)
      assert_receive {:http_received, %{method: "GET", path: ^path}}
      assert {:ok, _} = verify.(@instant)
      refute_receive {:http_received, _}, 50

      # Keep the cache resource and monotonic freshness intact. Advance only
      # the selection clock, including for the reply from the refresh flight.
      expired_at = DateTime.to_unix(~U[2027-03-02 00:00:00Z], :millisecond)
      assert {:error, :key_unavailable} = verify.(expired_at)
      assert_receive {:http_received, %{method: "GET", path: ^path}}
    end

    def certificate_rollover(ctx) do
      {new_leaf, new_signer} = rollover_leaf()
      old_signer = private_key("server.key")
      first = fixture_json("03-Notification")
      next_url = "https://" <> @west <> "/SimpleNotificationService-02.pem"

      first = signed(first, old_signer)

      second =
        first
        |> Map.put("TopicArn", ctx.west_topic)
        |> Map.put("SigningCertURL", next_url)
        |> signed(new_signer)

      # Responses are served by the same TLS listener, with the CA enrolled
      # up front and the second leaf first learned at its new resource.
      put_second_leaf(new_leaf)

      foreign =
        second
        |> Map.update!("TopicArn", &(&1 <> "-outside"))
        |> signed(new_signer)

      assert {:error, %UnknownSource{}} = ingest(ctx, foreign)
      refute_receive {:http_received, _}, 20

      assert {:ok, :created, first_row} = ingest(ctx, first)
      assert {:ok, :created, second_row} = ingest(ctx, second)
      refute first_row.id == second_row.id
      assert {:ok, :duplicate, _} = ingest(ctx, first)
      assert {:ok, :duplicate, _} = ingest(ctx, second)

      path = ctx.cert_path
      assert_receive {:http_received, %{path: ^path, headers: %{"host" => @host}}}

      assert_receive {:http_received,
                      %{path: "/SimpleNotificationService-02.pem", headers: %{"host" => @west}}}

      refute_receive {:http_received, _}, 50
    end

    def signing_provenance(ctx) do
      details = fixture_json("03-Notification")
      path = "/SimpleNotificationService-02.pem"
      put_second_leaf(File.read!(Path.join(@tls, "server-sns-regional-san.pem")))
      url = "https://" <> @host <> path

      signed = signed(Map.put(details, "SigningCertURL", url), private_key("server.key"))

      assert {:error, %KeyUnavailable{}} = ingest(ctx, signed)
      assert_receive {:http_received, %{path: ^path}}
      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows
    end

    def bounded_key_fetches(ctx) do
      details = fixture_json("03-Notification")

      forged = fn id ->
        Map.put(
          details,
          "SigningCertURL",
          "https://" <> @host <> "/SimpleNotificationService-" <> id <> ".pem"
        )
      end

      first = Task.async(fn -> ingest(ctx, forged.("aa")) end)
      assert_receive {:http_received, %{path: "/SimpleNotificationService-aa.pem"}}, 1_000
      assert_receive {:key_receiver_waiting, receiver}
      second = Task.async(fn -> ingest(ctx, forged.("aa")) end)

      assert eventually(fn ->
               Enum.any?(:sys.get_state(Cache).flights, fn {_, flight} ->
                 length(flight.waiters) == 2
               end)
             end)

      assert {:error, %KeyUnavailable{}} = ingest(ctx, forged.("bb"))
      send(receiver, :release_key_request)
      assert {:error, %KeyUnavailable{}} = Task.await(first)
      assert {:error, %KeyUnavailable{}} = Task.await(second)
      assert {:error, %KeyUnavailable{}} = ingest(ctx, forged.("aa"))
      refute_receive {:http_received, _}, 50

      # The negative entry did not consume the remaining authority burst.
      third = Task.async(fn -> ingest(ctx, forged.("bb")) end)
      assert_receive {:http_received, %{path: "/SimpleNotificationService-bb.pem"}}, 1_000
      assert_receive {:key_receiver_waiting, receiver}
      send(receiver, :release_key_request)
      assert {:error, %KeyUnavailable{}} = Task.await(third)
      assert {:error, %KeyUnavailable{}} = ingest(ctx, forged.("cc"))
      refute_receive {:http_received, _}, 50
    end

    def receipt_only_confirmation(ctx) do
      assert conn(ctx, "01-SubscriptionConfirmation").status == 200
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path

      assert [receipt] = Ash.read!(ctx.ledger, authorize?: false)

      assert %{"confirmation_reference" => _, "Type" => "SubscriptionConfirmation"} =
               receipt.payload

      refute Map.has_key?(receipt.payload, "Message")
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      assert_receive {:http_received, request}
      assert_confirmation_target(request, ctx.original)
      assert [%{status: :processed}] = Ash.read!(ctx.ledger, authorize?: false)
    end

    def manual_receipt_only_confirmation(ctx) do
      bytes = fixture("01-SubscriptionConfirmation.body")
      facts = Map.take(ctx.original, ~w(MessageId TopicArn Type))

      assert {:ok, :created, %{id: id, status: :processed, payload: ^facts} = receipt} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{})

      assert receipt.external_event_type == "SubscriptionConfirmation"

      assert [%{id: ^id, status: :processed, payload: ^facts}] =
               Ash.read!(ctx.ledger, authorize?: false)

      assert provider_state(ctx.db) == []
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path
      refute_receive {:http_received, _}, 50
    end

    def durable_confirmation(ctx) do
      bytes = fixture("01-SubscriptionConfirmation.body")
      # An undeclared fixed route is host misconfiguration. The tenant case
      # exercises an unknown enrollment on a declared route.
      assert conn(ctx, bytes, :missing).status == 503

      Process.put(:x509_test_paused, true)
      assert conn(ctx, bytes, :events).status == 503
      Process.delete(:x509_test_paused)
      refute_receive {:http_received, _}, 50

      forged = Map.put(ctx.original, "Token", "forged")
      assert {:error, %InvalidSignature{}} = ingest(ctx, forged)
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path

      assert {:error, %UnknownSource{}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{actor: :declined})

      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows

      assert [[0]] ==
               ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_subscriptions").rows

      refute_receive {:http_received, _}, 50
      assert conn(ctx, "01-SubscriptionConfirmation").status == 200

      assert [[_]] =
               ctx.db.repo.query!("SELECT reference FROM #{ctx.db.table}_subscriptions").rows

      assert [[_]] =
               ctx.db.repo.query!(
                 "SELECT id FROM #{ctx.db.table}_receipts WHERE status = 'received'"
               ).rows

      refute_receive {:http_received, _}, 50

      events = [
        [:ash_hooks, :egress, :start],
        [:ash_hooks, :egress, :stop],
        [:ash_hooks, :ingress, :verify],
        [:ash_hooks, :ingress, :dedup]
      ]

      attach(events)

      log =
        capture_log(fn ->
          assert {:ok, 1} = Ingress.reap(ctx.ledger)
          assert_receive {:http_received, %{path: confirmation_path} = request}
          assert_confirmation_target(request, ctx.original)
          assert String.starts_with?(confirmation_path, "/?")
          assert conn(ctx, "01-SubscriptionConfirmation").status == 200
        end)

      assert safe_diagnostics?(log, ctx.original)

      for event <- events do
        assert_receive {:diagnostic, ^event, metadata}
        assert safe_diagnostics?(inspect(metadata), ctx.original)
      end

      assert {:ok, 0} = Ingress.reap(ctx.ledger)
      refute_receive {:http_received, _}, 50

      assert conn(ctx, "06-UnsubscribeConfirmation").status == 200
      assert {:ok, 0} = Ingress.reap(ctx.ledger)
      refute_receive {:http_received, _}, 50
    end

    def confirmation_query_refusals(ctx) do
      signer = private_key("server.key")
      original = ctx.original
      url = original["SubscribeURL"]

      for changed <- [
            String.replace(url, @host, @west),
            String.replace(url, @host, @host <> ":443"),
            String.replace(url, "/?", "/./?"),
            url <> "&Unknown=extra",
            url <> "&Action=ConfirmSubscription",
            String.replace(url, "Action=", "%41ction="),
            String.replace(url, "ConfirmSubscription", "Unsubscribe"),
            String.replace(url, "Token=", "Token=x")
          ] do
        bytes = original |> Map.put("SubscribeURL", changed) |> signed(signer)
        assert {:error, %UnknownSource{}} = ingest(ctx, bytes)
      end

      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path
      refute_receive {:http_received, _}, 50
      assert {:ok, 0} = Ingress.reap(ctx.ledger)
      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows
    end

    def lost_confirmation_response(ctx) do
      assert conn(ctx, "04-SubscriptionConfirmation").status == 200
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path

      assert {:ok, 1} = Ingress.reap(ctx.ledger, actor: :uncertain)
      refute_receive {:http_received, _}, 50

      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      assert_receive {:http_received, request}
      assert_confirmation_target(request, fixture_json("04-SubscriptionConfirmation"))
      assert_receive {:effect_applied, receiver}
      send(receiver, :release_confirmation_response)

      assert [[_]] =
               ctx.db.repo.query!(
                 "SELECT id FROM #{ctx.db.table}_receipts WHERE status = 'failed_retryable'"
               ).rows

      assert [[true]] == provider_state(ctx.db)

      assert {:ok, 1} = Ingress.reap(ctx.ledger)

      assert [[_]] =
               ctx.db.repo.query!(
                 "SELECT id FROM #{ctx.db.table}_receipts WHERE status = 'processed'"
               ).rows

      refute_receive {:http_received, _}, 50

      assert conn(ctx, "01-SubscriptionConfirmation").status == 200
      assert {:ok, 1} = Ingress.reap(ctx.ledger, actor: :expired)

      assert [[_]] =
               ctx.db.repo.query!(
                 "SELECT id FROM #{ctx.db.table}_receipts WHERE status = 'failed_permanent'"
               ).rows

      refute_receive {:http_received, _}, 50
    end

    def tenant_confirmation(ctx) do
      RemoteKeyEnrollment.put(:publisher, topics: [ctx.original["TopicArn"], ctx.west_topic])

      binding = %RouteBinding{
        declaration: :events,
        authority: "certificate-test",
        scope: %{},
        topic: ctx.original["TopicArn"],
        tenant: 2
      }

      bytes = fixture("01-SubscriptionConfirmation.body")
      wrong_topic = %{binding | topic: ctx.west_topic}

      assert {:error, %UnknownSource{}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{route_binding: wrong_topic})

      refute_receive {:http_received, _}, 30

      assert {:error, %UnknownSource{}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{route_binding: binding})

      correct = %{binding | tenant: 1}

      assert {:error, %UnknownSource{}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{route_binding: correct})

      refused = conn(ctx, bytes, correct)
      assert refused.status == 404
      assert Plug.Conn.get_resp_header(refused, "webhook-error-code") == ["unknown_source"]
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path
      refute_receive {:http_received, _}, 50

      enroll_topic(ctx.source, binding.topic)

      assert {:error, %UnknownSource{}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{
                 route_binding: correct,
                 actor: :declined
               })

      assert [[0]] ==
               ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_subscriptions").rows

      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows

      assert {:ok, :created, %{status: :received}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{route_binding: correct})

      assert [[1]] ==
               ctx.db.repo.query!("SELECT tenant_id FROM #{ctx.db.table}_subscriptions").rows

      assert [[1]] == ctx.db.repo.query!("SELECT tenant_id FROM #{ctx.db.table}_receipts").rows
      assert {:ok, 0} = Ingress.reap(ctx.ledger, tenant: 2)
      refute_receive {:http_received, _}, 50

      assert {:ok, 1} = Ingress.reap(ctx.ledger, tenant: 1)
      assert_receive {:http_received, request}
      assert_confirmation_target(request, ctx.original)
    end

    def confirmation_store_failure(ctx) do
      assert %AshHooks.ConfirmationPolicy{} =
               Info.confirmation_policy(ctx.ledger, :keyword_policy)

      refute Enum.any?(Info.webhooks(ctx.ledger), &is_struct(&1, AshHooks.ConfirmationPolicy))

      ctx.db.repo.query!("DROP TABLE #{ctx.db.table}_subscriptions")

      bytes = fixture("01-SubscriptionConfirmation.body")

      assert {:error, %ReplayStoreUnavailable{}} =
               Ingress.ingest(ctx.ledger, :events, bytes, %{})

      assert [[0]] == ctx.db.repo.query!("SELECT count(*) FROM #{ctx.db.table}_receipts").rows
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path
      refute_receive {:http_received, _}, 50
    end

    def unsafe_confirmation_recovery(ctx) do
      bytes = fixture("01-SubscriptionConfirmation.body")
      assert {:ok, :created, %{id: id}} = Ingress.ingest(ctx.ledger, :events, bytes, %{})
      assert_receive {:http_received, %{path: path}}
      assert path == ctx.cert_path

      assert {:ok, 1} = Phase.run(ctx.ledger, nil, fn -> Ingress.reap(ctx.ledger) end)
      assert_confirmation_retryable(ctx)

      fixture_key = Process.put(:x509_test_vault_key, :crypto.strong_rand_bytes(32))
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      assert_confirmation_retryable(ctx)

      Process.delete(:x509_test_vault_key)
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      assert_confirmation_retryable(ctx)
      Process.put(:x509_test_vault_key, fixture_key)

      assert {:ok, fence, _} = Ingress.claim_delivery(ctx.ledger, id)

      assert :ok =
               Ingress.redact_payload(
                 ctx.ledger,
                 id,
                 fence,
                 &Map.delete(&1, "confirmation_reference")
               )

      assert :ok = Ingress.mark_failed(ctx.ledger, id, fence, "redacted", false)
      assert {:ok, 1} = Ingress.reap(ctx.ledger)
      assert_confirmation_retryable(ctx)
      refute_receive {:http_received, _}, 50
    end

    defp assert_confirmation_retryable(ctx) do
      assert [["failed_retryable", "confirmation_unavailable"]] ==
               ctx.db.repo.query!("SELECT status, error_class FROM #{ctx.db.table}_receipts").rows
    end

    defp unload(resource) do
      for module <- [Module.concat(Inspect, resource), resource] do
        :code.purge(module)
        :code.delete(module)
        :code.purge(module)
      end
    end

    defp compile_tenant_source(db, ledger, source) do
      Module.create(
        ledger,
        quote do
          use Ash.Resource,
            data_layer: unquote(db.layer),
            domain: unquote(Domain),
            validate_domain_inclusion?: false,
            extensions: [AshHooks.InboundDelivery]

          unquote(backend(db, db.table <> "_receipts"))
          unquote(tenancy(true))
        end,
        Macro.Env.location(__ENV__)
      )

      Module.create(
        source,
        quote do
          use Ash.Resource,
            data_layer: unquote(db.layer),
            domain: unquote(Domain),
            validate_domain_inclusion?: false,
            extensions: [AshHooks.InboundSource]

          unquote(backend(db, db.table <> "_sources"))
          unquote(tenancy(true))

          inbound_source do
            ledger unquote(ledger)
            verified_enrollment :on
            providers topic: unquote(Sender)
          end
        end,
        Macro.Env.location(__ENV__)
      )

      unload(ledger)
    end

    defp enroll_topic(source, topic) do
      Phase.run(source, 1, fn _source_query ->
        Ash.create!(
          source,
          %{
            source: :events,
            provider: :topic,
            verified_authority: "certificate-test",
            verified_subject_kind: :topic,
            verified_subject_id: topic,
            verified_topic: topic,
            verified_enrollment_id: "enrolled-topic"
          },
          tenant: 1,
          action: :enroll_verified_source
        )
      end)
    end

    defp tenancy(false), do: nil

    defp tenancy(true) do
      quote do
        attributes do
          attribute :tenant_id, :integer, allow_nil?: false
        end

        multitenancy do
          strategy :attribute
          attribute :tenant_id
        end
      end
    end

    defp provider_state(db) do
      sql = "SELECT CASE WHEN confirmed THEN 1 ELSE 0 END FROM #{db.table}_subscriptions"
      db.repo.query!(sql).rows |> Enum.map(fn [result] -> [result == 1] end)
    end

    defp trace_dns do
      pid = Process.whereis(Cache)
      :erlang.trace_pattern({:inet, :getaddr, 3}, true, [:local])
      :erlang.trace(pid, true, [:call, :set_on_spawn])

      on_exit(fn ->
        :erlang.trace_pattern({:inet, :getaddr, 3}, false, [:local])
      end)
    end

    defp attach(events) do
      id = make_ref()
      :ok = :telemetry.attach_many(id, events, &__MODULE__.capture_event/4, self())
      on_exit(fn -> :telemetry.detach(id) end)
    end

    def capture_event(event, measurements, metadata, owner),
      do: send(owner, {:diagnostic, event, {measurements, metadata}})

    defp safe_diagnostics?(text, fields) do
      not String.contains?(text, [
        "Action=ConfirmSubscription",
        fields["Token"],
        fields["SubscribeURL"],
        "test response material"
      ])
    end

    defp assert_confirmation_target(request, fields) do
      query = request.path |> String.trim_leading("/?") |> URI.decode_query()
      assert request.method == "GET" and request.headers["host"] == @host

      valid =
        query == %{
          "Action" => "ConfirmSubscription",
          "TopicArn" => fields["TopicArn"],
          "Token" => fields["Token"]
        }

      assert valid
    end

    defp receiver_response(context, cert_path, db) do
      owner = self()
      rollover = context[:rollover]
      hold = context[:hold]
      lose = context[:lose_response]

      fn
        "/?" <> query ->
          topic = URI.decode_query(query)["TopicArn"]

          db.repo.query!(
            "UPDATE #{db.table}_subscriptions SET confirmed = TRUE WHERE topic_arn = " <>
              db.parameter,
            [topic]
          )

          if lose do
            send(owner, {:effect_applied, self()})

            receive do
              :release_confirmation_response -> :ok
            after
              3_000 -> :ok
            end
          end

          [body: "test response material"]

        ^cert_path ->
          cert =
            if rollover,
              do: File.read!(Path.join(@tls, "server-sns-san.pem")),
              else: fixture("SigningCertURL-01.pem")

          [body: cert]

        "/SimpleNotificationService-02.pem" ->
          [body: :persistent_term.get({__MODULE__, :second_leaf})]

        _path when hold ->
          send(owner, {:key_receiver_waiting, self()})

          receive do
            :release_key_request -> [status: 404]
          after
            1_500 -> [status: 408]
          end

        _path ->
          [status: 404]
      end
    end

    defp put_second_leaf(cert) do
      key = {__MODULE__, :second_leaf}
      :persistent_term.put(key, cert)
      on_exit(fn -> :persistent_term.erase(key) end)
    end

    defp rollover_leaf do
      template = File.read!(Path.join(@tls, "server-sns-san.pem"))
      [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(template)
      {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)
      signer = :public_key.generate_key({:rsa, 2048, 65_537})
      public = {:RSAPublicKey, elem(signer, 2), elem(signer, 3)}
      info = put_elem(elem(tbs, 7), 2, public)
      tbs = tbs |> put_elem(2, :erlang.unique_integer([:positive])) |> put_elem(7, info)
      cert = :public_key.pkix_sign(tbs, private_key("local-ca.key"))
      {:public_key.pem_encode([{:Certificate, cert, :not_encrypted}]), signer}
    end

    defp private_key(name) do
      [pem] = name |> then(&Path.join(@tls, &1)) |> File.read!() |> :public_key.pem_decode()
      :public_key.pem_entry_decode(pem)
    end

    defp signed(body, signer) do
      names =
        if body["Type"] == "Notification",
          do: ~w(Message MessageId Timestamp TopicArn Type),
          else: ~w(Message MessageId SubscribeURL Timestamp Token TopicArn Type)

      canonical = Enum.map_join(names, fn field -> field <> "\n" <> body[field] <> "\n" end)

      Map.put(
        body,
        "Signature",
        canonical |> :public_key.sign(:sha256, signer) |> Base.encode64()
      )
    end

    defp eventually(condition, remaining \\ 50)
    defp eventually(condition, 0), do: condition.()

    defp eventually(condition, remaining) do
      condition.() or (Process.sleep(5) == :ok and eventually(condition, remaining - 1))
    end

    defp ingest(ctx, body), do: Ingress.ingest(ctx.ledger, :events, Jason.encode!(body), %{})

    defp conn(ctx, file) do
      headers = fixture(file <> ".headers.json") |> Jason.decode!()
      conn(ctx, fixture(file <> ".body"), :events, Enum.to_list(headers))
    end

    defp conn(ctx, bytes, source, headers \\ []) do
      opts = AshHooks.Plug.init([resource: ctx.ledger] ++ route_options(source))
      conn = %{Plug.Test.conn(:post, "/", bytes) | req_headers: headers}
      AshHooks.Plug.call(conn, opts)
    end

    defp route_options(%RouteBinding{} = route),
      do: [resolve: {__MODULE__, :resolve_route, [route]}]

    defp route_options(source), do: [source: source]

    def resolve_route(_conn, route), do: {:ok, %{source: route.declaration, route_binding: route}}

    defp fixture(name), do: File.read!(Path.join(@fixtures, name))
    defp fixture_json(name), do: fixture(name <> ".body") |> Jason.decode!()

    defp compile_storage(db, storage, tenant?) do
      Module.create(
        storage,
        quote do
          use Ash.Resource,
            data_layer: unquote(db.layer),
            domain: unquote(Domain),
            validate_domain_inclusion?: false

          unquote(backend(db, db.table <> "_subscriptions"))
          unquote(tenancy(tenant?))

          attributes do
            uuid_primary_key :reference
            attribute :topic_arn, :string, allow_nil?: false, constraints: [max_length: 256]
            attribute :protected_token, :string, allow_nil?: false, sensitive?: true
            attribute :confirmed, :boolean, allow_nil?: false, default: false
          end

          actions do
            defaults [:read]

            create :store do
              accept [:topic_arn, :protected_token]
              argument :reference, :uuid, allow_nil?: false
              change set_attribute(:reference, arg(:reference))
            end

            action :pending_subscription, :boolean do
              argument :topic_arn, :string, allow_nil?: false, constraints: [max_length: 256]
              argument :reference, :string, allow_nil?: false, constraints: [max_length: 36]

              argument :token, :string,
                allow_nil?: false,
                sensitive?: true,
                constraints: [max_length: 2048]

              run fn input, ctx -> unquote(Host).stage(__MODULE__, input, ctx) end
            end

            action :reconcile_subscription, :struct do
              constraints instance_of: AshHooks.ConfirmationPolicy.Reconciliation
              argument :topic_arn, :string, allow_nil?: false, constraints: [max_length: 256]
              argument :reference, :string, allow_nil?: false, constraints: [max_length: 36]
              run fn input, ctx -> unquote(Host).reconcile(__MODULE__, input, ctx) end
            end
          end
        end,
        Macro.Env.location(__ENV__)
      )
    end

    defp enrollment_option(%{runtime: runtime}, _enrollment) when not is_nil(runtime),
      do: quote(do: enrollment(unquote(RemoteKeyEnrollment)))

    defp enrollment_option(_context, enrollment),
      do: quote(do: topics(unquote(enrollment.topics)))

    defp profile_authorities(%{runtime: :peers}),
      do: [publisher: "certificate-test", secondary: "certificate-test-secondary"]

    defp profile_authorities(_context), do: [publisher: "certificate-test"]

    defp secondary_inbound(%{runtime: :peers}) do
      quote do
        inbound :secondary do
          provider unquote(Sender)
          verification_keys {:remote, :secondary}
          replay_protection {:signed_timestamp, 600, 60, 665}
        end
      end
    end

    defp secondary_inbound(_context), do: nil

    defp payload_retention(%{receipt_only: true}), do: :none
    defp payload_retention(_context), do: :ledger

    defp compile_ledger(db, enrollment, context) do
      %{ledger: ledger, source: source, tls_cacerts: local_ca} = enrollment
      anchors = if context[:rollover], do: local_ca, else: [fixture("AmazonRootCA1.pem")]
      intermediates = if context[:rollover], do: [], else: [fixture("Amazon-RSA-2048-M04.pem")]
      at = Map.get(context, :at, @instant)
      policy = if context[:keyword_policy], do: :keyword_policy, else: :subscriptions
      control = if context[:auto], do: {:confirm_subscription, policy}, else: :manual
      keyword_policy = if context[:keyword_policy], do: keyword_policy(enrollment)

      options = enrollment_option(context, enrollment)

      key_profiles =
        for {name, authority} <- profile_authorities(context) do
          quote do
            remote_key_profile unquote(name) do
              format :x509
              partition :aws
              authority unquote(authority)
              trust_revision 1
              unquote(options)
              algorithms [:rsa_pkcs1_sha256]
              intermediates unquote(intermediates)
              anchors unquote(anchors)
              fixture_time_ms unquote(at)
              fixture_port unquote(enrollment.port)
              allow_loopback? true
              tls_cacerts unquote(local_ca)
            end
          end
        end

      secondary = secondary_inbound(context)

      source_opts =
        if source do
          quote do
            source_record unquote(source)
            source_alias :topic
            source_resolution {:verified, {unquote(Host), :resolve, []}}
          end
        else
          quote do
            paused {unquote(Sender), :paused?, []}
          end
        end

      Module.create(
        ledger,
        quote do
          use Ash.Resource,
            data_layer: unquote(db.layer),
            domain: unquote(Domain),
            validate_domain_inclusion?: false,
            extensions: [AshHooks, AshHooks.InboundDelivery]

          unquote(backend(db, db.table <> "_receipts"))
          unquote(tenancy(source != nil))

          inbound_delivery do
            record_provider_alias unquote(if source, do: :on, else: :off)
          end

          attributes do
            uuid_primary_key :id
            timestamps()
          end

          actions do
            defaults [:read]
          end

          webhooks do
            unquote_splicing(key_profiles)

            confirmation_policy :subscriptions do
              url unquote("https://" <> @host <> "/")
              resource unquote(enrollment.storage)
              pending :pending_subscription
              reconcile :reconcile_subscription
              timeout_ms 750
              fixture_port unquote(enrollment.port)
              allow_loopback? true
              tls_cacerts unquote(local_ca)
            end

            unquote(keyword_policy)
            unquote(secondary)

            inbound :events do
              provider unquote(Sender)
              verification_keys {:remote, :publisher}
              replay_protection {:signed_timestamp, 600, 60, 665}
              verified_control unquote(control)
              payload_retention unquote(payload_retention(context))
              unquote(source_opts)
            end
          end
        end,
        Macro.Env.location(__ENV__)
      )
    end

    defp keyword_policy(enrollment) do
      quote do
        confirmation_policy :keyword_policy,
          url: unquote("https://" <> @host <> "/"),
          resource: unquote(enrollment.storage),
          pending: :pending_subscription,
          reconcile: :reconcile_subscription,
          timeout_ms: 750,
          fixture_port: unquote(enrollment.port),
          allow_loopback?: true,
          tls_cacerts: unquote(enrollment.tls_cacerts)
      end
    end

    defp backend(%{layer: AshPostgres.DataLayer, repo: repo}, table) do
      quote do
        postgres do
          repo(unquote(repo))
          table unquote(table)
        end
      end
    end

    defp backend(%{layer: AshSqlite.DataLayer, repo: repo}, table) do
      quote do
        sqlite do
          repo(unquote(repo))
          table unquote(table)
        end
      end
    end

    defp create_tables(db, tenant?) do
      {uuid, json, timestamp} = db.types

      tenant_column = if tenant?, do: ", tenant_id INTEGER NOT NULL", else: ""
      tenant_index = if tenant?, do: ", tenant_id", else: ""
      provider_alias = if tenant?, do: ", provider_alias TEXT", else: ""

      db.repo.query!("""
      CREATE TABLE #{db.table}_receipts (
        id #{uuid} PRIMARY KEY NOT NULL,
        provider TEXT NOT NULL, external_event_id TEXT NOT NULL,
        external_event_type TEXT, payload #{json} NOT NULL, payload_digest TEXT NOT NULL,
        status TEXT NOT NULL, fencing_token INTEGER NOT NULL, lease_expires_at #{timestamp},
        error_class TEXT, attempts INTEGER NOT NULL,
        inserted_at #{timestamp} NOT NULL, updated_at #{timestamp} NOT NULL
        #{tenant_column} #{provider_alias}
      )
      """)

      db.repo.query!("""
      CREATE UNIQUE INDEX #{db.table}_unique_ingest_index
        ON #{db.table}_receipts (provider, external_event_id#{tenant_index})
      """)

      db.repo.query!("""
      CREATE TABLE #{db.table}_subscriptions (
        reference #{uuid} PRIMARY KEY NOT NULL, topic_arn TEXT NOT NULL,
        protected_token TEXT NOT NULL, confirmed BOOLEAN NOT NULL DEFAULT FALSE
        #{tenant_column}
      )
      """)

      if tenant? do
        db.repo.query!("""
        CREATE TABLE #{db.table}_sources (
          id #{uuid} PRIMARY KEY NOT NULL, tenant_id INTEGER NOT NULL,
          source TEXT NOT NULL, provider TEXT NOT NULL, paused BOOLEAN NOT NULL,
          verified_authority TEXT NOT NULL, verified_enrollment_id TEXT NOT NULL UNIQUE,
          verified_subject_kind TEXT NOT NULL, verified_subject_id TEXT NOT NULL,
          verified_topic TEXT, verified_revision BIGINT NOT NULL,
          UNIQUE (tenant_id, source)
        )
        """)
      end
    end
  end

  defmodule AshHooks.X509IngressTest do
    use AshHooks.X509IngressTest.Cases, :sqlite
  end

  defmodule AshHooks.X509IngressPostgresTest do
    use AshHooks.X509IngressTest.Cases, :postgres
  end
end
