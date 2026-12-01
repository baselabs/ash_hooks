# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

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

defmodule AshHooks.Test.RemotePolicyJwsProvider do
  @moduledoc false
  @behaviour AshHooks.Provider

  alias AshHooks.Provider.Scheme
  alias AshHooks.Test.RemoteJwsProvider

  @impl true
  def verification_key_selector(body, context) do
    with {:ok, {:kid, kid}} = selected <-
           RemoteJwsProvider.verification_key_selector(body, context) do
      case context.host_context do
        policy when is_function(policy, 1) -> policy.(kid)
        _ -> selected
      end
    end
  end

  @impl true
  def decode_payload(body, decoder) do
    Scheme.decode_payload(body, RemoteJwsProvider.__ash_hooks_scheme__(), decoder)
  end

  @impl true
  defdelegate remote_key_algorithm(), to: RemoteJwsProvider
  @impl true
  defdelegate verify_signature(body, context, key), to: RemoteJwsProvider
  @impl true
  defdelegate parse_event_type(payload), to: RemoteJwsProvider
  @impl true
  defdelegate handle_event(type, payload), to: RemoteJwsProvider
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

  alias AshHooks.Test.{
    RemoteJwsProvider,
    RemoteKeyDomain,
    RemoteKeyEnrollment,
    RemoteKeyReceiver,
    RemotePolicyJwsProvider
  }

  # Remote sources and ledgers share one transaction, so the SQLite fixtures use
  # a repository with write transactions enabled, on the suite's database.
  def start_sqlite_repo do
    repo = AshHooks.Test.RegistryRepo

    if Process.whereis(repo) do
      fn -> :ok end
    else
      previous = Application.get_env(:ash_hooks, repo)
      config = Application.fetch_env!(:ash_hooks, AshHooks.Test.Repo)
      Application.put_env(:ash_hooks, repo, config)
      {:ok, pid} = repo.start_link()
      Process.unlink(pid)
      fn -> stop_repo(pid, repo, previous) end
    end
  end

  defp stop_repo(pid, repo, previous) do
    Supervisor.stop(pid)
    restore_env(repo, previous)
  end

  defp restore_env(repo, nil), do: Application.delete_env(:ash_hooks, repo)
  defp restore_env(repo, previous), do: Application.put_env(:ash_hooks, repo, previous)

  def compile_pair(ledger, source, repo, layer, table, origin) do
    compile_ledger(ledger, repo, layer, table <> "_ledger", source, nil)
    compile_source(source, ledger, repo, layer, table <> "_source")
    drop(ledger)
    compile_ledger(ledger, repo, layer, table <> "_ledger", source, origin)
  end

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

  def compile_source(source, ledger, repo, layer, table, opts \\ []) do
    providers =
      Keyword.get(opts, :providers, publisher: RemoteJwsProvider, policy: RemotePolicyJwsProvider)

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
          providers unquote(providers)
          remote_verification unquote(Keyword.get(opts, :remote_verification, :on))
          unquote(opts[:settings])
        end

        actions do
          defaults [:read, create: [:source, :provider]]
        end
      end
    )
  end

  def compile_registry(registry, repo) do
    compile(
      registry,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: AshSqlite.DataLayer,
          extensions: [AshHooks.KeyRegistry]

        unquote(storage(AshSqlite.DataLayer, "dsl_registry", repo))
        unquote(tenancy(registry))
      end
    )
  end

  def postgres_repo(resource, _operation) do
    repo = AshHooks.TestPostgres.Repo
    repo.put_dynamic_repo(Process.get({__MODULE__, resource}, repo))
    repo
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
             repo(unquote(Macro.escape(repo)))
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

    values =
      if origin == :runtime do
        quote(do: enrollment(unquote(RemoteKeyEnrollment)))
      else
        quote do
          url unquote(origin <> "/keys")
          issuer "publisher"
          audience "deployment"
        end
      end

    quote do
      webhooks do
        remote_key_profile :publisher do
          unquote(values)
          authority "publisher"
          trust_revision 1
          algorithms [:ed25519, :ecdsa_p256_sha256]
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

      inbound :pinned do
        provider RemoteJwsProvider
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
      alias AshHooks.{InboundSource, Ingress, RemoteKeyProfile}

      alias AshHooks.Errors.Invalid.{
        InvalidSignature,
        MalformedPayload,
        StaleTimestamp,
        UnknownSource
      }

      alias AshHooks.Errors.Unknown.KeyUnavailable
      alias AshHooks.RemoteKeyProfile.Verified
      alias AshHooks.Test.RemoteKeyEnrollment
      alias AshHooks.Test.RemoteKeyReceiver, as: Receiver
      alias AshHooks.Test.RemoteKeyResources, as: Resources
      alias AshHooks.VerificationKeys.Cache
      alias unquote(repo), as: Repo

      @table unquote(table)
      @layer unquote(data_layer)
      @types unquote(Macro.escape(types))

      setup_all do
        unquote(unless postgres?, do: quote(do: on_exit(Resources.start_sqlite_repo())))
        receiver = Receiver.start()
        ledger = Module.concat(__MODULE__, Ledger)
        source = Module.concat(__MODULE__, Source)
        static = Module.concat(__MODULE__, StaticLedger)

        Resources.compile_pair(ledger, source, Repo, @layer, @table, receiver.origin)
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
      unquote(verify_only_cases())
      unquote(enrollment_cases())
      unquote(runtime_cases())
      unquote(race_cases())
      unquote(recovery_cases())
      unquote(if postgres?, do: postgres_cases())
      unquote(helpers())
      unquote(tables())

      if Code.ensure_loaded?(Plug.Test), do: unquote(plug_cases())
    end
  end

  defp verify_only_cases do
    quote do
      test "verify-only binds JWS claims to the JWKS profile before fetching", ctx do
        {jwk, signing} = Receiver.key("current")
        payload = %{claims("deployment") | "aud" => ["deployment"]}

        verify = fn claims ->
          RemoteKeyProfile.verify(ctx.static, :publisher, token(signing, claims))
        end

        for {claim, value} <- [{"iss", "other"}, {"aud", "other"}] do
          assert {:error, :invalid_signature} = verify.(Map.put(payload, claim, value))
        end

        refute_receive {:jwks_request, _, _}, 20
        task = Task.async(fn -> verify.(payload) end)
        assert_receive {:jwks_request, peer, "GET /keys HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))

        assert {:ok,
                %Verified{
                  profile: :publisher,
                  format: :jwks,
                  source: {"publisher", "deployment"},
                  identity: "jws-payload-sha256:v1:" <> _,
                  signed_at_ms: nil,
                  payload: ^payload
                }} = Task.await(task)

        assert {:error, :stale_timestamp} = verify.(Map.put(payload, "exp", 1))
        {_other, wrong_signing} = Receiver.key("other")

        assert {:error, :invalid_signature} =
                 RemoteKeyProfile.verify(ctx.static, :publisher, token(wrong_signing, payload))

        assert Ash.read!(ctx.static) == []
        refute_receive {:jwks_request, _, _}, 20
      end

      test "verify-only requires a profile audience for JWKS", ctx do
        ledger = Module.concat(__MODULE__, VerifyOnlyLedger)
        on_exit(fn -> Resources.drop(ledger) end)

        Resources.compile_ledger(ledger, Repo, @layer, @table <> "_static", nil, :runtime, nil)

        RemoteKeyEnrollment.put(:publisher,
          url: ctx.receiver.origin <> "/keys",
          issuer: "publisher"
        )

        {_jwk, signing} = Receiver.key("current")

        assert {:error, :key_unavailable} =
                 RemoteKeyProfile.verify(ledger, :publisher, token(signing, claims("deployment")))

        refute_receive {:jwks_request, _, _}, 20
      end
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

        singleton = %{payload | "aud" => ["deployment"]}
        task = Task.async(fn -> ingest(ctx.static, token(signing, singleton, header)) end)
        assert_receive {:jwks_request, peer, "GET /keys HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
        assert {:ok, :created, %{status: :processed}} = Task.await(task)

        aged = %{payload | "sent_at" => System.system_time(:millisecond) - 31_000}
        assert {:error, %InvalidSignature{}} = ingest(ctx.static, token(wrong_signing, aged))
        assert {:error, %StaleTimestamp{}} = ingest(ctx.static, token(signing, aged))
        assert {:ok, :duplicate, _} = ingest(ctx.static, token(signing, singleton))
        refute_receive {:jwks_request, _, _}, 30
      end

      test "a known kid enrolled for another algorithm is an invalid signature", ctx do
        {<<4, x::binary-size(32), y::binary-size(32)>>, _} =
          :crypto.generate_key(:ecdh, :secp256r1)

        jwk = %{
          "kid" => "current",
          "kty" => "EC",
          "crv" => "P-256",
          "x" => Receiver.encode(x),
          "y" => Receiver.encode(y)
        }

        {_ed25519, signing} = Receiver.key("current")
        bytes = token(signing, claims("deployment"))
        task = Task.async(fn -> ingest(ctx.static, bytes) end)
        assert_receive {:jwks_request, peer, "GET /keys HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))

        assert {:error, %InvalidSignature{}} = Task.await(task)
        assert {:error, %InvalidSignature{}} = ingest(ctx.static, bytes)
        assert Ash.read!(ctx.static) == []
        refute_received {:jwks_request, _, _}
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

  defp runtime_cases do
    quote do
      test "runtime JWKS enrollment gates warming and verifies the current issuer and audience",
           ctx do
        ledger = Module.concat(__MODULE__, RuntimeStaticLedger)
        on_exit(fn -> Resources.drop(ledger) end)

        declarations =
          quote do
            remote_key_profile :secondary do
              authority "secondary"
              trust_revision 1
              algorithms [:ed25519]
              enrollment unquote(RemoteKeyEnrollment)
              allow_loopback? true
            end

            inbound :publisher do
              provider AshHooks.Test.RemoteJwsProvider
              verification_keys {:remote, :publisher}
              replay_protection {:signed_timestamp, 30, 10, 40}
            end

            inbound :secondary do
              provider AshHooks.Test.RemoteJwsProvider
              verification_keys {:remote, :secondary}
              replay_protection {:signed_timestamp, 30, 10, 40}
            end
          end

        Resources.compile_ledger(
          ledger,
          Repo,
          @layer,
          @table <> "_static",
          nil,
          :runtime,
          declarations
        )

        profile = AshHooks.Info.remote_key_profile(ledger, :publisher)
        values = [url: ctx.receiver.origin <> "/runtime", issuer: "dynamic", audience: "runtime"]
        {jwk, signing} = Receiver.key("current")
        bytes = token(signing, %{claims("runtime") | "iss" => "dynamic"})

        RemoteKeyEnrollment.put(:publisher, Keyword.put(values, :url, "http://example.com/keys"))
        assert {:error, :key_unavailable} = Cache.warm(profile)
        assert {:error, %KeyUnavailable{}} = ingest(ledger, bytes)
        refute_receive {:jwks_request, _, _}, 20

        warm =
          Task.async(fn ->
            RemoteKeyEnrollment.put(:publisher, values)
            Cache.warm(profile)
          end)

        assert_receive {:jwks_request, peer, "GET /runtime HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
        assert :ok = Task.await(warm)

        assert [%{refresh_at: :infinity}] =
                 Cache |> :sys.get_state() |> Map.fetch!(:entries) |> Map.values()

        RemoteKeyEnrollment.put(:publisher, values)
        RemoteKeyEnrollment.put(:secondary, values)
        assert {:error, %UnknownSource{}} = ingest(ledger, bytes)

        RemoteKeyEnrollment.put(:secondary, Keyword.put(values, :audience, "secondary"))
        assert {:ok, :created, %{status: :processed}} = ingest(ledger, bytes)

        for key <- [:issuer, :audience] do
          RemoteKeyEnrollment.put(:publisher, Keyword.put(values, key, "different"))
          assert {:error, %InvalidSignature{}} = ingest(ledger, bytes)
        end

        # a declaration-only route needs an audience from the enrollment
        RemoteKeyEnrollment.put(:publisher, Keyword.delete(values, :audience))
        assert {:error, %KeyUnavailable{}} = ingest(ledger, bytes)

        refute_receive {:jwks_request, _, _}, 20
      end

      test "source JWKS enrollment uses the resolved origin and its own audience", ctx do
        ledger = Module.concat(__MODULE__, RuntimeLedger)
        source = Module.concat(__MODULE__, RuntimeSource)
        on_exit(fn -> Enum.each([ledger, source], &Resources.drop/1) end)
        Resources.compile_pair(ledger, source, Repo, @layer, @table, :runtime)

        origin = ctx.receiver.origin
        values = [url: origin <> "/runtime", issuer: "publisher"]
        RemoteKeyEnrollment.put(:publisher, values)
        row = new_source(%{ctx | source: source}, 1)

        assert {:ok, _} =
                 InboundSource.enroll_remote_keys(row, origin <> "/per-source", "first",
                   tenant: 1
                 )

        {jwk, signing} = Receiver.key("current")
        bytes = token(signing, claims("first"))

        task =
          Task.async(fn ->
            RemoteKeyEnrollment.put(:publisher, values)
            ingest(ledger, bytes, %{tenant: 1})
          end)

        assert_receive {:jwks_request, peer, "GET /per-source HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
        assert {:ok, :created, %{status: :processed}} = Task.await(task)

        RemoteKeyEnrollment.put(:publisher,
          url: "https://other.example.com/",
          issuer: "publisher"
        )

        assert {:error, %KeyUnavailable{}} = ingest(ledger, bytes, %{tenant: 1})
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

      test "remote enrollment refuses a source without a matching declaration", ctx do
        row = Ash.create!(ctx.source, %{source: :unbound, provider: :publisher}, tenant: 1)

        assert {:error, :remote_enrollment_required} =
                 InboundSource.enroll_remote_keys(row, ctx.receiver.origin <> "/keys", "unbound")

        assert %{remote_key_revision: 0, remote_key_url: nil} =
                 Ash.get!(ctx.source, row.id, tenant: 1)

        refute_received {:jwks_request, _, _}
      end

      test "a pinned declaration refuses another allowlisted provider", ctx do
        Ash.create!(ctx.source, %{source: :pinned, provider: :policy}, tenant: 1)
        Ash.create!(ctx.source, %{source: :pinned, provider: :publisher}, tenant: 2)

        assert {:error, %UnknownSource{}} =
                 Ingress.resolve_source(ctx.ledger, :pinned, tenant: 1)

        assert {:ok, %{provider: AshHooks.Test.RemoteJwsProvider}} =
                 Ingress.resolve_source(ctx.ledger, :pinned, tenant: 2)

        refute_received {:jwks_request, _, _}
      end

      test "a handwritten key selector fails closed before fetching keys", ctx do
        enrolled_source(ctx, 1, "/first", "first", :policy)
        {_jwk, signing} = Receiver.key("current")
        bytes = token(signing, claims("first"))

        for {policy, error} <- [
              {fn _ -> {:error, :malformed_payload} end, MalformedPayload},
              {fn kid -> {:ok, {:kid, kid <> "-different"}} end, InvalidSignature},
              {fn _ -> raise "selector failure" end, InvalidSignature},
              {fn _ -> throw(:selector_failure) end, InvalidSignature}
            ] do
          assert {:error, %{__struct__: ^error}} =
                   ingest(ctx.ledger, bytes, %{tenant: 1, host_context: policy})
        end

        assert Ash.read!(ctx.ledger, tenant: 1) == []
        refute_received {:jwks_request, _, _}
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

  defp postgres_cases do
    quote do
      alias AshHooks.VerificationKeys.Source, as: RemoteSource

      test "the enrollment fence refuses different Postgres connections", ctx do
        ledger = Module.concat(__MODULE__, SplitLedger)
        source = Module.concat(__MODULE__, SplitSource)
        selector = &Resources.postgres_repo/2
        on_exit(fn -> Enum.each([ledger, source], &Resources.drop/1) end)
        Resources.compile_pair(ledger, source, selector, @layer, @table, ctx.receiver.origin)

        row = enrolled_source(%{ctx | source: source}, 1, "/keys", "first")
        instance = start_supervised!({Repo, name: nil})
        Process.put({Resources, ledger}, instance)

        assert {:error, %KeyUnavailable{}} =
                 RemoteSource.persist(ledger, row, 1, nil, fn ->
                   flunk("admission ran across two repository connections")
                 end)

        Process.delete({Resources, ledger})

        assert {:ok, :admitted} =
                 RemoteSource.persist(ledger, row, 1, nil, fn ->
                   {:ok, :admitted}
                 end)
      end
    end
  end

  defp plug_cases do
    quote do
      alias AshHooks.BodyReader
      alias AshHooks.Plug, as: WebhookPlug
      alias Plug.Conn
      alias Plug.Test, as: PlugTest

      test "remote Plug acknowledges verified deliveries and reports a stale signed timestamp",
           ctx do
        {jwk, signing} = Receiver.key("current")
        options = WebhookPlug.init(resource: ctx.static, source: :publisher)
        payload = claims("deployment")
        task = Task.async(fn -> post(token(signing, payload), options) end)
        assert_receive {:jwks_request, peer, _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))

        accepted = Task.await(task)
        assert accepted.status == 200
        assert Conn.get_resp_header(accepted, "webhook-error-code") == []

        stale = %{payload | "sent_at" => System.system_time(:millisecond) - 60_000}
        refused = post(token(signing, stale), options)
        assert refused.status == 400
        assert Conn.get_resp_header(refused, "webhook-error-code") == ["stale_timestamp"]
        assert [%{status: :processed}] = Ash.read!(ctx.static)
        refute_received {:jwks_request, _, _}
      end

      test "remote Plug distinguishes a missing source from a malformed payload", ctx do
        enrolled_source(ctx, 1, "/first", "first", :policy)
        {_jwk, signing} = Receiver.key("current")
        bytes = token(signing, claims("first"))

        for {context, status, code} <- [
              {%{source: :publisher, tenant: 2}, 404, "unknown_source"},
              {%{
                 source: :publisher,
                 tenant: 1,
                 host_context: fn _ -> {:error, :malformed_payload} end
               }, 400, "malformed_payload"}
            ] do
          options =
            WebhookPlug.init(resource: ctx.ledger, resolve: {__MODULE__, :resolve, [context]})

          result = post(bytes, options)
          assert result.status == status
          assert Conn.get_resp_header(result, "webhook-error-code") == [code]
        end

        assert Ash.read!(ctx.ledger, tenant: 1) == []
        refute_received {:jwks_request, _, _}
      end

      test "remote Plug refuses to read a body after the resolver exhausts the budget", ctx do
        profile = AshHooks.Info.remote_key_profile(ctx.static, :publisher)

        options =
          WebhookPlug.init(
            resource: ctx.static,
            resolve: {__MODULE__, :resolve_late, [profile.timeout_ms + 100]},
            length: 1,
            retry_after: 3
          )

        result = post("over the body limit", options)

        assert result.status == 503
        assert Conn.get_resp_header(result, "retry-after") == ["3"]
        assert Ash.read!(ctx.static) == []
        refute_received {:jwks_request, _, _}
      end

      def resolve(_conn, context), do: {:ok, context}

      def resolve_late(_conn, delay) do
        Process.sleep(delay)
        {:ok, %{source: :publisher}}
      end

      defp post(body, options),
        do: PlugTest.conn("POST", "/webhook", body) |> WebhookPlug.call(options)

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
      defp new_source(ctx, tenant, provider \\ :publisher) do
        Ash.create!(ctx.source, %{source: :publisher, provider: provider}, tenant: tenant)
      end

      defp enrolled_source(ctx, tenant, path, audience, provider \\ :publisher) do
        {:ok, updated} =
          InboundSource.enroll_remote_keys(
            new_source(ctx, tenant, provider),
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
    repo: AshHooks.Test.RegistryRepo,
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

  alias AshHooks.{Inbound, Info, RemoteKeyProfile}

  alias AshHooks.Test.{
    Custodian,
    Dsl,
    RemoteJwsProvider,
    RemoteKeyEnrollment,
    RemotePolicyJwsProvider
  }

  alias AshHooks.Test.RegistryRepo, as: Repo
  alias AshHooks.Test.RemoteKeyResources, as: Resources
  alias AshHooks.Test.Repo, as: PlainRepo
  alias Spark.Error.DslError

  defmodule FieldProvider do
    @moduledoc false
    use AshHooks.Provider,
      verify: [
        algorithm: :rsa_pkcs1_sha256,
        signature: {:sns_v2, :line},
        signed_timestamp: {{:body_field, "Timestamp"}, 60, 10, 0}
      ]
  end

  defmodule UndeclaredEnrollment do
    @moduledoc false
    def enrollment(_name), do: [topics: []]
  end

  test "runtime enrollment refuses literal options in the same profile" do
    for {format, fields} <- [
          {:x509, [topics: []]},
          {:jwks, [url: "https://example.org/keys"]},
          {:jwks, [issuer: "issuer"]},
          {:jwks, [audience: "audience"]}
        ] do
      options =
        [
          authority: "runtime",
          trust_revision: 1,
          format: format,
          enrollment: RemoteKeyEnrollment,
          algorithms: [:rsa_pkcs1_sha256]
        ] ++ fields

      declaration = quote(do: remote_key_profile(:runtime, unquote(options)))
      assert_profile_refusal(declaration, ~r/enrollment cannot be combined with literal/)
    end
  end

  test "runtime enrollment requires a compiled behavior implementation" do
    for module <- [UndeclaredEnrollment, String, __MODULE__.MissingEnrollment] do
      declaration =
        quote do
          remote_key_profile :runtime do
            authority "runtime"
            trust_revision 1
            enrollment unquote(module)
            algorithms [:ed25519]
          end
        end

      assert_profile_refusal(
        declaration,
        ~r/enrollment must implement AshHooks.RemoteKeyProfile.Enrollment/
      )
    end
  end

  defp assert_profile_refusal(declaration, expected) do
    module = Module.concat(__MODULE__, "Ledger#{System.unique_integer([:positive])}")
    on_exit(fn -> Resources.drop(module) end)

    assert_raise DslError, expected, fn ->
      Resources.compile_ledger(
        module,
        Repo,
        AshSqlite.DataLayer,
        "dsl_ledger",
        nil,
        :runtime,
        declaration
      )
    end
  end

  test "X.509 topic enrollment is exclusive across certificate routes" do
    mixed =
      quote do
        inbound :jws do
          provider RemoteJwsProvider
          verification_keys {:remote, :publisher}
          replay_protection {:signed_timestamp, 30, 10, 40}
        end

        remote_key_profile :certificates do
          format :x509
          partition :aws
          authority "certificates"
          trust_revision 1
          topics ["arn:aws:sns:us-east-2:111122223333:events"]
          algorithms [:rsa_pkcs1_sha256]
        end

        unquote(certificate_route(:events))
      end

    ledger = Module.concat(__MODULE__, MixedRemoteLedger)
    on_exit(fn -> Resources.drop(ledger) end)

    Resources.compile_ledger(
      ledger,
      Repo,
      AshSqlite.DataLayer,
      "dsl_ledger",
      nil,
      "https://example.org",
      mixed
    )

    assert %Inbound{} = Info.inbound(ledger, :events)
    assert %Inbound{} = Info.inbound(ledger, :jws)

    duplicate =
      quote do
        unquote(mixed)
        unquote(certificate_route(:duplicate))
      end

    assert_refusal(duplicate, "X.509 declaration-only routes require distinct enrolled topics")
  end

  test "automatic confirmation is refused on a local-key declaration" do
    declaration =
      quote do
        inbound :local do
          provider RemoteJwsProvider
          verified_control {:confirm_subscription, :subscriptions}
        end
      end

    assert_refusal(declaration, "verified_control requires an X.509 remote key profile")
  end

  defp certificate_route(name) do
    quote do
      inbound unquote(name) do
        provider FieldProvider
        verification_keys {:remote, :certificates}
        replay_protection {:signed_timestamp, 30, 10, 40}
      end
    end
  end

  test "remote key profiles accept keyword declarations" do
    ledger = Module.concat(__MODULE__, KeywordLedger)
    on_exit(fn -> Resources.drop(ledger) end)

    extra_profile =
      quote do
        remote_key_profile :keyword,
          url: "https://example.org/keys",
          issuer: "issuer",
          audience: "deployment",
          authority: "keyword",
          trust_revision: 2,
          algorithms: [:ed25519]
      end

    Resources.compile_ledger(
      ledger,
      Repo,
      AshSqlite.DataLayer,
      "dsl_ledger",
      nil,
      "https://example.org",
      extra_profile
    )

    assert %RemoteKeyProfile{authority: "keyword", trust_revision: 2, algorithms: [:ed25519]} =
             Info.remote_key_profile(ledger, :keyword)
  end

  test "a remote key profile without options is refused" do
    ledger = Module.concat(__MODULE__, BareProfileLedger)
    on_exit(fn -> Resources.drop(ledger) end)

    assert_raise DslError, ~r/required/, fn ->
      Resources.compile_ledger(
        ledger,
        Repo,
        AshSqlite.DataLayer,
        "dsl_ledger",
        nil,
        "https://example.org",
        quote(do: remote_key_profile(:bare))
      )
    end
  end

  test "a confirmation policy without options is refused" do
    ledger = Module.concat(__MODULE__, BareConfirmationLedger)
    on_exit(fn -> Resources.drop(ledger) end)

    assert_raise DslError, ~r/required/, fn ->
      Resources.compile_ledger(
        ledger,
        Repo,
        AshSqlite.DataLayer,
        "dsl_ledger",
        nil,
        "https://example.org",
        quote(do: confirmation_policy(:bare))
      )
    end
  end

  test "remote sources refuse a repository without write transactions" do
    source = Module.concat(__MODULE__, PlainSource)
    ledger = Module.concat(__MODULE__, PlainLedger)
    on_exit(fn -> Enum.each([ledger, source], &Resources.drop/1) end)
    Resources.compile_ledger(ledger, PlainRepo, AshSqlite.DataLayer, "dsl_ledger", source, nil)
    Resources.compile_source(source, ledger, PlainRepo, AshSqlite.DataLayer, "dsl_source")
    Resources.drop(ledger)

    errors =
      Dsl.errors(fn ->
        Resources.compile_ledger(
          ledger,
          PlainRepo,
          AshSqlite.DataLayer,
          "dsl_ledger",
          source,
          "https://example.org"
        )
      end)

    assert_dsl_error(errors, ledger, "same transactional repository")
  end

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

  test "an attribute-multitenant ledger cannot use declaration-only remote keys" do
    declaration =
      quote do
        inbound :publisher do
          provider RemoteJwsProvider
          verification_keys {:remote, :publisher}
          replay_protection {:signed_timestamp, 30, 10, 40}
        end
      end

    assert_refusal(
      declaration,
      "tenant and scope routes require a keyless source_record",
      :tenant
    )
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
          settings: quote(do: default_overlap_seconds(0))
        )
      end)

    assert [{^source, errors}] = errors

    assert Enum.any?(
             errors,
             &(Exception.message(&1) =~ "refuses local key and custody lifecycle")
           )
  end

  test "local source keys require both a custodian and a registry" do
    source = Module.concat(__MODULE__, UnconfiguredSource)
    ledger = Module.concat(__MODULE__, UnconfiguredLedger)
    on_exit(fn -> Enum.each([ledger, source], &Resources.drop/1) end)
    Resources.compile_ledger(ledger, Repo, AshSqlite.DataLayer, "dsl_ledger", source, nil)

    errors =
      Dsl.errors(fn ->
        Resources.compile_source(source, ledger, Repo, AshSqlite.DataLayer, "dsl_source",
          remote_verification: :off
        )
      end)

    assert_dsl_error(errors, source, "local source keys require custodian and key_registry")
  end

  test "remote declarations reject source resources with local keys" do
    source = Module.concat(__MODULE__, LocalSource)
    ledger = Module.concat(__MODULE__, LocalLedger)
    registry = Module.concat(__MODULE__, LocalRegistry)
    on_exit(fn -> Enum.each([ledger, source, registry], &Resources.drop/1) end)
    Resources.compile_ledger(ledger, Repo, AshSqlite.DataLayer, "dsl_ledger", source, nil)
    Resources.compile_registry(registry, Repo)

    settings =
      quote do
        custodian Custodian
        key_registry unquote(registry)
      end

    Resources.compile_source(source, ledger, Repo, AshSqlite.DataLayer, "dsl_source",
      remote_verification: :off,
      settings: settings
    )

    assert_source_refusal(
      ledger,
      source,
      :default,
      "requires source_record remote_verification :on"
    )
  end

  test "remote declarations reject a pinned provider outside the source allowlist" do
    source = Module.concat(__MODULE__, AllowlistedSource)
    ledger = Module.concat(__MODULE__, AllowlistedLedger)
    on_exit(fn -> Enum.each([ledger, source], &Resources.drop/1) end)
    Resources.compile_ledger(ledger, Repo, AshSqlite.DataLayer, "dsl_ledger", source, nil)

    Resources.compile_source(source, ledger, Repo, AshSqlite.DataLayer, "dsl_source",
      providers: [publisher: RemoteJwsProvider]
    )

    declaration =
      quote do
        inbound :publisher do
          provider RemotePolicyJwsProvider
          source_record unquote(source)
          verification_keys {:remote, :publisher}
          replay_protection :durable_identity
          source_binding :authenticated
        end
      end

    assert_source_refusal(
      ledger,
      source,
      declaration,
      "remote provider must be in the source allowlist"
    )
  end

  defp assert_source_refusal(ledger, source, declaration, expected) do
    Resources.drop(ledger)
    assert_ledger_refusal(ledger, source, declaration, expected)
  end

  defp assert_refusal(declaration, expected, source \\ nil) do
    module = Module.concat(__MODULE__, "Ledger#{System.unique_integer([:positive])}")
    on_exit(fn -> Resources.drop(module) end)
    assert_ledger_refusal(module, source, declaration, expected)
  end

  defp assert_ledger_refusal(module, source, declaration, expected) do
    errors =
      Dsl.errors(fn ->
        Resources.compile_ledger(
          module,
          Repo,
          AshSqlite.DataLayer,
          "dsl_ledger",
          source,
          "https://example.org",
          declaration
        )
      end)

    assert_dsl_error(errors, module, expected)
  end

  defp assert_dsl_error(errors, module, expected) do
    assert [{^module, errors}] = errors
    assert Enum.any?(errors, fn %DslError{message: message} -> message =~ expected end)
  end
end
