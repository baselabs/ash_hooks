defmodule AshHooks.Test.RemoteJwsProvider do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :ed25519,
      signature: :jws_body,
      signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 0}
    ]

  @impl true
  def handshake(_request), do: {:respond, 200, [], "legacy challenge"}

  @impl true
  def handle_event(type, payload) do
    if payload["retry"] == true and not Process.get(:remote_handler_ready, false),
      do: {:error, :retry, :requested_retry},
      else: super(type, payload)
  end
end

defmodule AshHooks.Test.RemoteKeyDomain do
  @moduledoc false
  use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end

defmodule AshHooks.Test.RemoteKeyResources do
  @moduledoc false

  alias AshHooks.Test.{RemoteJwsProvider, RemoteKeyDomain, RemoteKeyReceiver}

  def compile_ledger(ledger, repo, layer, table, source, origin, declarations \\ :default) do
    extensions =
      if origin, do: [AshHooks, AshHooks.InboundDelivery], else: [AshHooks.InboundDelivery]

    compile(
      ledger,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(layer),
          extensions: unquote(extensions)

        unquote(storage(layer, table, repo))
        unquote(tenancy(source))

        attributes do
          timestamps()
        end

        inbound_delivery do
          retain_replay_identities :on
          record_provider_alias :on
        end

        actions do
          defaults [:read]

          update :expire_test_lease do
            accept [:lease_expires_at]
          end
        end

        unquote(webhooks(source, origin, declarations))
      end
    )
  end

  def compile_source(source, ledger, repo, layer, table, options \\ nil) do
    compile(
      source,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(layer),
          extensions: [AshHooks.InboundSource]

        unquote(storage(layer, table, repo))
        unquote(tenancy(source))

        inbound_source do
          ledger unquote(ledger)
          providers publisher: RemoteJwsProvider
          remote_verification :on
          unquote(options)
        end

        actions do
          defaults [:read, create: [:source, :provider]]
        end
      end
    )
  end

  def drop(module) do
    :code.purge(module)
    :code.delete(module)
  end

  defp compile(module, body) do
    {:module, ^module, _, _} = Module.create(module, body, Macro.Env.location(__ENV__))
    module
  end

  defp storage(layer, table, repo) do
    section = if layer == AshSqlite.DataLayer, do: :sqlite, else: :postgres

    {section, [],
     [
       [
         do:
           quote do
             table unquote(table)
             repo(unquote(repo))
           end
       ]
     ]}
  end

  defp tenancy(nil), do: nil

  defp tenancy(_source) do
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

  defp webhooks(_source, nil, _declarations), do: nil

  defp webhooks(source, origin, declarations) do
    declarations = if declarations == :default, do: declaration(source), else: declarations

    quote do
      webhooks do
        remote_key_profile :publisher do
          url unquote(origin <> "/keys")
          issuer "publisher"
          audience "deployment"
          authority "publisher"
          trust_revision 1
          algorithms [:ed25519]
          allow_loopback? true
          tls_cacerts unquote([RemoteKeyReceiver.ca()])
        end

        unquote(declarations)
      end
    end
  end

  defp declaration(nil) do
    quote do
      inbound :publisher do
        provider RemoteJwsProvider
        verification_keys {:remote, :publisher}
        replay_protection {:signed_timestamp, 30, 10, 40}
      end
    end
  end

  defp declaration(source) do
    quote do
      inbound :publisher do
        source_record unquote(source)
        verification_keys {:remote, :publisher}
        replay_protection :durable_identity
        source_binding :authenticated
      end
    end
  end
end

defmodule AshHooks.RemoteKeyIngressTest.Cases do
  @moduledoc false

  defmacro __using__(opts) do
    repo = Keyword.fetch!(opts, :repo)
    layer = Keyword.fetch!(opts, :layer)
    table = Keyword.fetch!(opts, :table)
    postgres? = layer == :postgres

    {data_layer, types, tags} =
      if postgres? do
        {AshPostgres.DataLayer, {"UUID", "JSONB", "TIMESTAMP(6)"},
         quote(do: @moduletag(:postgres))}
      else
        {AshSqlite.DataLayer, {"TEXT", "TEXT", "TEXT"}, nil}
      end

    quote do
      use ExUnit.Case, async: false
      unquote(tags)

      alias Ash.Resource.Info
      alias AshHooks.{InboundSource, Ingress}

      alias AshHooks.Errors.Invalid.{
        InvalidSignature,
        MalformedPayload,
        StaleTimestamp,
        UnknownSource
      }

      alias AshHooks.Errors.Unknown.KeyUnavailable
      alias AshHooks.Test.RemoteKeyReceiver, as: Receiver
      alias AshHooks.Test.RemoteKeyResources, as: Resources
      alias AshHooks.VerificationKeys.Cache
      alias unquote(repo), as: Repo

      @table unquote(table)
      @layer unquote(data_layer)
      @types unquote(Macro.escape(types))

      setup_all do
        receiver = Receiver.start()
        ledger = Module.concat(__MODULE__, Ledger)
        source = Module.concat(__MODULE__, Source)
        static = Module.concat(__MODULE__, StaticLedger)

        Resources.compile_ledger(ledger, Repo, @layer, @table <> "_ledger", source, nil)
        Resources.compile_source(source, ledger, Repo, @layer, @table <> "_source")
        Resources.drop(ledger)

        Resources.compile_ledger(
          ledger,
          Repo,
          @layer,
          @table <> "_ledger",
          source,
          receiver.origin
        )

        Resources.compile_ledger(static, Repo, @layer, @table <> "_static", nil, receiver.origin)
        create_tables()

        on_exit(fn ->
          for name <- ~w(ledger source static), do: Repo.query!("DROP TABLE #{@table}_#{name}")
          Enum.each([ledger, source, static], &Resources.drop/1)
        end)

        %{receiver: receiver, ledger: ledger, source: source, static: static}
      end

      setup ctx do
        Receiver.bind(ctx.receiver)
        for name <- ~w(ledger source static), do: Repo.query!("DELETE FROM #{@table}_#{name}")
        start_supervised!({Cache, []})
        :ok
      end

      unquote(static_cases())
      unquote(enrollment_cases())
      unquote(race_cases())
      unquote(recovery_cases())
      unquote(helpers())
      unquote(tables())

      if Code.ensure_loaded?(Plug.Test), do: unquote(plug_cases())
    end
  end

  defp static_cases do
    quote do
      test "verify exact enrolled public keys and signed time without following locator headers",
           ctx do
        {jwk, signing} = Receiver.key("current")
        {_other, wrong_signing} = Receiver.key("not-current")
        payload = claims("deployment")

        for altered <- [
              %{payload | "iss" => "different"},
              %{payload | "aud" => "different"},
              %{payload | "aud" => ["deployment", "different"]}
            ] do
          assert {:error, %InvalidSignature{}} = ingest(ctx.static, token(signing, altered))
        end

        assert {:error, %MalformedPayload{}} =
                 ingest(ctx.static, String.duplicate("x", 1_048_577))

        refute_receive {:jwks_request, _, _}, 20
        assert Ash.read!(ctx.static) == []

        header = %{
          "jku" => ctx.receiver.origin <> "/wrong",
          "x5u" => ctx.receiver.origin <> "/wrong-cert",
          "jwk" => %{"kty" => "oct", "k" => "invalid"},
          "x5c" => ["ignored"]
        }

        task = Task.async(fn -> ingest(ctx.static, token(signing, payload, header)) end)
        assert_receive {:jwks_request, peer, "GET /keys HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
        assert {:ok, :created, %{status: :processed}} = Task.await(task)

        aged = %{payload | "sent_at" => System.system_time(:millisecond) - 31_000}
        assert {:error, %InvalidSignature{}} = ingest(ctx.static, token(wrong_signing, aged))
        assert {:error, %StaleTimestamp{}} = ingest(ctx.static, token(signing, aged))
        assert {:ok, :duplicate, _} = ingest(ctx.static, token(signing, payload))
        refute_receive {:jwks_request, _, _}, 30
      end

      test "invalid compact syntax and exhausted verification budgets do no egress", ctx do
        {_jwk, signing} = Receiver.key("current")
        payload = claims(["deployment"])
        valid = token(signing, payload)

        for header <- [
              %{"kid" => ""},
              %{"kid" => String.duplicate("a", 129)},
              %{"alg" => "RS256"},
              %{"alg" => nil},
              %{"crit" => ["b64"], "b64" => false},
              %{"b64" => false}
            ] do
          assert {:error, %InvalidSignature{}} =
                   ingest(ctx.static, token(signing, payload, header))
        end

        for invalid <- ["unsegmented", valid <> ".extra", valid <> "="] do
          assert {:error, %InvalidSignature{}} = ingest(ctx.static, invalid)
        end

        started = System.monotonic_time() - System.convert_time_unit(2_100, :millisecond, :native)

        assert {_, {:error, %KeyUnavailable{}}} =
                 Ingress.ingest_with_source(ctx.static, :publisher, valid, %{}, started)

        refute_receive {:jwks_request, _, _}, 20
      end
    end
  end

  defp enrollment_cases do
    quote do
      test "enrollment is exact, bounded, keyless and versioned", ctx do
        source = new_source(ctx, 1)
        opts = [tenant: 1]
        origin = ctx.receiver.origin
        assert {:error, %KeyUnavailable{}} = ingest(ctx.ledger, "unsigned", %{tenant: 1})

        assert {:error, :invalid_remote_enrollment} =
                 InboundSource.enroll_remote_keys(
                   source,
                   "https://other.example.com/keys",
                   "first",
                   opts
                 )

        assert {:error, :invalid_remote_enrollment} =
                 InboundSource.enroll_remote_keys(source, origin <> "/keys", "", opts)

        assert {:ok, row} =
                 InboundSource.enroll_remote_keys(source, origin <> "/keys", "first", opts)

        assert row.remote_key_revision == 1

        assert {:error, :stale_remote_enrollment} =
                 InboundSource.enroll_remote_keys(source, origin <> "/rotated", "first", opts)

        assert {:error, :invalid_remote_enrollment} =
                 InboundSource.enroll_remote_keys(row, origin <> "/keys", "other", opts)

        assert {:ok, rotated} =
                 InboundSource.enroll_remote_keys(row, origin <> "/rotated", "first", opts)

        assert rotated.remote_key_revision == 2
        refute Info.attribute(ctx.source, :secret_ref)
        refute Info.attribute(ctx.source, :public_key)
        refute Info.action(ctx.source, :roll_secret)
        refute Info.action(ctx.source, :read_custody_owner)

        assert {:error, :remote_enrollment_required} =
                 InboundSource.register_public_key(row, "", opts)

        assert {:error, :custody_required} = InboundSource.roll_secret(row, opts)

        other = new_source(ctx, 2)

        assert {:error, _} =
                 InboundSource.enroll_remote_keys(other, origin <> "/keys", "first", tenant: 2)

        refute_receive {:jwks_request, _, _}, 20
      end

      test "a forged first presentation and caller snapshots cannot cross tenant enrollment",
           ctx do
        first = enrolled_source(ctx, 1, "/first", "first")
        enrolled_source(ctx, 2, "/second", "second")
        {jwk, signing} = Receiver.key("current")
        bytes = token(signing, claims("first"))

        assert {:ok, snapshot} = Ingress.resolve_source(ctx.ledger, :publisher, tenant: 1)
        assert snapshot.record.id == first.id
        opts = %{tenant: 2, resolved_source: snapshot, jwks_url: ctx.receiver.origin <> "/wrong"}
        assert {:error, %InvalidSignature{}} = ingest(ctx.ledger, bytes, opts)
        assert {:error, %UnknownSource{}} = ingest(ctx.ledger, bytes, %{tenant: 3})
        assert Ash.read!(ctx.ledger, tenant: 2) == []
        refute_receive {:jwks_request, _, _}, 20

        task = Task.async(fn -> ingest(ctx.ledger, bytes, %{tenant: 1}) end)
        assert_receive {:jwks_request, peer, "GET /first HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))

        assert {:ok, :created, %{status: :processed, provider_alias: :publisher} = receipt} =
                 Task.await(task)

        assert {:ok, :duplicate, duplicate} =
                 ingest(ctx.ledger, token(signing, claims_from(bytes), %{"jku" => "ignored"}), %{
                   tenant: 1
                 })

        assert duplicate.id == receipt.id
        assert duplicate.external_event_id =~ "jws-payload-sha256:v1:"
        refute_receive {:jwks_request, _, _}, 20
      end
    end
  end

  defp race_cases do
    quote do
      test "lookup runs outside tenant transactions and pause wins before admission", ctx do
        source = enrolled_source(ctx, 1, "/first", "first")
        {jwk, signing} = Receiver.key("current")
        bytes = token(signing, claims("first"))

        assert {:ok, {:error, %KeyUnavailable{}}} =
                 Repo.transaction(fn -> ingest(ctx.ledger, bytes, %{tenant: 1}) end)

        refute_receive {:jwks_request, _, _}, 20
        task = Task.async(fn -> ingest(ctx.ledger, bytes, %{tenant: 1}) end)
        assert_receive {:jwks_request, peer, "GET /first HTTP/1.1" <> _}, 1_000

        assert {:ok, paused} = InboundSource.pause(source, tenant: 1)
        assert paused.paused
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
        assert {:error, %KeyUnavailable{}} = Task.await(task)
        assert Ash.read!(ctx.ledger, tenant: 1) == []
        assert {:error, :source_paused} = ingest(ctx.ledger, bytes, %{tenant: 1})

        assert {:ok, _} = InboundSource.unpause(paused, tenant: 1)
        assert {:ok, :created, %{status: :processed}} = ingest(ctx.ledger, bytes, %{tenant: 1})
        refute_receive {:jwks_request, _, _}, 20
      end
    end
  end

  defp recovery_cases do
    quote do
      test "redrive uses the first receipt and never fetches or consults local custody", ctx do
        source = enrolled_source(ctx, 1, "/first", "first")
        {jwk, signing} = Receiver.key("current")
        bytes = token(signing, Map.put(claims("first"), "retry", true))

        task = Task.async(fn -> ingest(ctx.ledger, bytes, %{tenant: 1}) end)
        assert_receive {:jwks_request, peer, _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
        assert {:ok, :created, %{status: :failed_retryable} = receipt} = Task.await(task)

        assert {:ok, _, claimed} = Ingress.claim_delivery(ctx.ledger, receipt.id, tenant: 1)

        Ash.update!(claimed, %{lease_expires_at: DateTime.add(DateTime.utc_now(), -5, :second)},
          action: :expire_test_lease,
          tenant: 1
        )

        assert {:ok, _} = InboundSource.pause(source, tenant: 1)
        assert :ok = Cache.invalidate("publisher", 1)
        stop_supervised!(Cache)
        Process.put(:remote_handler_ready, true)

        assert {:ok, 1} = Ingress.reap(ctx.ledger, tenant: 1)
        assert [%{id: id, status: :processed, attempts: 3}] = Ash.read!(ctx.ledger, tenant: 1)
        assert id == receipt.id
        refute_receive {:jwks_request, _, _}, 30
      end
    end
  end

  defp plug_cases do
    quote do
      alias AshHooks.BodyReader
      alias AshHooks.Plug, as: WebhookPlug
      alias Plug.Conn
      alias Plug.Test, as: PlugTest

      test "remote Plug bypasses handshakes and preserves protocol refusal codes", ctx do
        {_jwk, signing} = Receiver.key("key")
        options = WebhookPlug.init(resource: ctx.static, source: :publisher, retry_after: 3)

        denied = PlugTest.conn("GET", "/webhook?challenge=legacy") |> WebhookPlug.call(options)
        assert denied.status == 405

        for {body, code} <- [
              {"not-a-token", "invalid_signature"},
              {token(signing, claims("other")), "invalid_signature"}
            ] do
          result = PlugTest.conn("POST", "/webhook", body) |> WebhookPlug.call(options)
          assert result.status == 400
          assert Conn.get_resp_header(result, "webhook-error-code") == [code]
        end

        result =
          PlugTest.conn("POST", "/webhook")
          |> BodyReader.put_raw_body(String.duplicate("x", 1_048_577))
          |> WebhookPlug.call(options)

        assert result.status == 413

        stop_supervised!(Cache)

        unavailable =
          PlugTest.conn("POST", "/webhook", token(signing, claims("deployment")))
          |> Conn.put_resp_header("request-id", "host-request")
          |> WebhookPlug.call(options)

        assert unavailable.status == 503

        assert Conn.get_resp_header(unavailable, "webhook-error-code") == [
                 "dependency_unavailable"
               ]

        assert Conn.get_resp_header(unavailable, "retry-after") == ["3"]
        assert Conn.get_resp_header(unavailable, "request-id") == ["host-request"]
        refute_receive {:jwks_request, _, _}, 20
      end
    end
  end

  defp helpers do
    quote do
      defp new_source(ctx, tenant) do
        Ash.create!(ctx.source, %{source: :publisher, provider: :publisher}, tenant: tenant)
      end

      defp enrolled_source(ctx, tenant, path, audience) do
        {:ok, updated} =
          InboundSource.enroll_remote_keys(
            new_source(ctx, tenant),
            ctx.receiver.origin <> path,
            audience,
            tenant: tenant
          )

        updated
      end

      defp ingest(resource, body, ctx \\ %{}), do: Ingress.ingest(resource, :publisher, body, ctx)

      defp claims(audience) do
        %{"iss" => "publisher", "aud" => audience, "sent_at" => System.system_time(:millisecond)}
      end

      defp claims_from(body) do
        [_, claims, _] = String.split(body, ".")
        claims |> Base.url_decode64!(padding: false) |> Jason.decode!()
      end

      defp token(private, claims, extensions \\ %{}) do
        header = Map.merge(%{"alg" => "EdDSA", "kid" => "current"}, extensions)

        input =
          Enum.map_join([header, claims], ".", &(&1 |> Jason.encode!() |> Receiver.encode()))

        signature = :crypto.sign(:eddsa, :none, input, [private, :ed25519])
        input <> "." <> Receiver.encode(signature)
      end
    end
  end

  defp tables do
    quote do
      defp create_tables do
        {id, _json, _timestamp} = @types
        create_ledger("ledger", ", tenant_id INTEGER NOT NULL", ", tenant_id")
        create_ledger("static", "", "")

        Repo.query!("""
        CREATE TABLE #{@table}_source (
          id #{id} PRIMARY KEY NOT NULL, source TEXT NOT NULL, provider TEXT NOT NULL,
          paused BOOLEAN NOT NULL, tenant_id INTEGER NOT NULL, remote_key_revision BIGINT NOT NULL,
          remote_key_url TEXT, remote_key_audience TEXT, remote_key_trust_revision BIGINT
        )
        """)

        Repo.query!("""
        CREATE UNIQUE INDEX #{@table}_source_unique_source_index
        ON #{@table}_source (tenant_id, source)
        """)

        Repo.query!("""
        CREATE UNIQUE INDEX #{@table}_source_unique_remote_audience_index
        ON #{@table}_source (remote_key_audience)
        """)
      end

      defp create_ledger(name, tenant_column, tenant_index) do
        {id, json, timestamp} = @types

        Repo.query!("""
        CREATE TABLE #{@table}_#{name} (
          id #{id} PRIMARY KEY NOT NULL,
          provider TEXT NOT NULL, provider_alias TEXT, external_event_id TEXT NOT NULL,
          external_event_type TEXT, replay_identity TEXT,
          payload #{json} NOT NULL, payload_digest TEXT NOT NULL,
          status TEXT NOT NULL, fencing_token INTEGER NOT NULL, lease_expires_at #{timestamp},
          error_class TEXT, attempts INTEGER NOT NULL,
          inserted_at #{timestamp} NOT NULL, updated_at #{timestamp} NOT NULL
          #{tenant_column}
        )
        """)

        Repo.query!("""
        CREATE UNIQUE INDEX #{@table}_#{name}_unique_ingest_index
        ON #{@table}_#{name} (provider, external_event_id#{tenant_index})
        """)
      end
    end
  end
end

defmodule AshHooks.RemoteKeyIngressTest do
  use AshHooks.RemoteKeyIngressTest.Cases,
    layer: :sqlite,
    repo: AshHooks.Test.Repo,
    table: "remote_key_ingress"
end

defmodule AshHooks.RemoteKeyIngressPostgresTest do
  use AshHooks.RemoteKeyIngressTest.Cases,
    layer: :postgres,
    repo: AshHooks.TestPostgres.Repo,
    table: "pg_remote_key_ingress"
end

defmodule AshHooks.RemoteKeyDslTest do
  use ExUnit.Case, async: false

  alias AshHooks.Test.{Dsl, RemoteJwsProvider}
  alias AshHooks.Test.RemoteKeyResources, as: Resources
  alias AshHooks.Test.Repo
  alias Spark.Error.DslError

  test "remote declarations require a real profile, protected replay and exclusive keys" do
    for {settings, expected} <- [
          {quote(do: verification_keys({:remote, :missing})), "declared remote_key_profile"},
          {quote(do: verification_keys({:remote, :publisher})),
           "requires signed timestamp or durable identity"},
          {quote do
             verification_keys {:remote, :publisher}
             secret {__MODULE__, :local_key, []}
           end, "cannot use secret or previous_secret"},
          {quote do
             verification_keys {:remote, :publisher}
             body_format :form
           end, "uses the provider's JWS payload decoder"}
        ] do
      declaration =
        quote do
          inbound :publisher do
            provider RemoteJwsProvider
            unquote(settings)
          end
        end

      assert_refusal(declaration, expected)
    end
  end

  test "one declaration-only issuer and audience cannot serve multiple enrollments" do
    declarations =
      Enum.map([:first, :second], fn name ->
        quote do
          inbound unquote(name) do
            provider RemoteJwsProvider
            verification_keys {:remote, :publisher}
            replay_protection {:signed_timestamp, 30, 10, 40}
          end
        end
      end)

    assert_refusal({:__block__, [], declarations}, "distinct issuer and audience per enrollment")
  end

  test "keyless source resources refuse custody lifecycle options at the Spark floor" do
    source = Module.concat(__MODULE__, Source)
    ledger = Module.concat(__MODULE__, Ledger)
    on_exit(fn -> Enum.each([ledger, source], &Resources.drop/1) end)
    Resources.compile_ledger(ledger, Repo, AshSqlite.DataLayer, "dsl_ledger", source, nil)

    errors =
      Dsl.errors(fn ->
        Resources.compile_source(
          source,
          ledger,
          Repo,
          AshSqlite.DataLayer,
          "dsl_source",
          quote(do: default_overlap_seconds(0))
        )
      end)

    assert [{^source, errors}] = errors

    assert Enum.any?(
             errors,
             &(Exception.message(&1) =~ "refuses local key and custody lifecycle")
           )
  end

  defp assert_refusal(declaration, expected) do
    module = Module.concat(__MODULE__, "Ledger#{System.unique_integer([:positive])}")
    on_exit(fn -> Resources.drop(module) end)

    errors =
      Dsl.errors(fn ->
        Resources.compile_ledger(
          module,
          Repo,
          AshSqlite.DataLayer,
          "dsl_ledger",
          nil,
          "https://example.org",
          declaration
        )
      end)

    assert [{^module, errors}] = errors
    assert Enum.any?(errors, fn %DslError{message: message} -> message =~ expected end)
  end
end
