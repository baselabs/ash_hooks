defmodule AshHooks.Test.VerifiedRoutingHost do
  @moduledoc false

  alias AshHooks.Custody.Key
  alias AshHooks.Inbound.{BindingEvidence, EnrollmentRef, RouteBinding}
  alias AshHooks.Phase
  @kind {:sender_hmac, :sha256}

  def keys(%RouteBinding{authority: authority}, custodian) do
    send(self(), :custody_lookup)

    {:ok,
     [
       %Key{
         custodian: custodian,
         ref: "current",
         tenant: "installation:" <> authority,
         kind: @kind
       }
     ]}
  end

  def resolve(subject, route, index) do
    report({:lookup, subject.id, route.topic})

    query =
      index
      |> Ash.Query.for_read(:lookup, %{})
      |> Ash.Query.do_filter(authority: route.authority, subject: subject.id, topic: route.topic)

    case Ash.read_one(query) do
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

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  def plug_route(_conn, route), do: {:ok, Map.put(route, :signature_header, "x-signature")}

  def accept_binding(%BindingEvidence{destination: %RouteBinding{}}, _destination), do: :ok

  def apply_mutation(_event, _time, %{outcome: :ok}, {owner, source}) when owner == self() do
    if action = Process.get(:enrollment_change) do
      Phase.run(source.__struct__, source.tenant_id, fn _ ->
        Ash.update!(source, %{}, action: action, tenant: source.tenant_id)
      end)
    end
  end

  def apply_mutation(_event, _time, _metadata, _config), do: :ok

  def report(message), do: send(Process.get(:verification_observer, self()), message)

  def parse(%{"type" => "orders"}), do: {:ok, :orders}
  def parse(%{"type" => "refunds"}), do: {:ok, :refunds}
end

defmodule AshHooks.Test.VerifiedMac do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-signature"},
      signed_input: :body,
      encoding: :hex
    ]

  alias AshHooks.Test.VerifiedRoutingHost

  @impl true
  def verification_coverage, do: {:body, :portal, "portal", "type"}

  @impl true
  defdelegate parse_event_type(payload), to: VerifiedRoutingHost, as: :parse

  @impl true
  def handle_event(type, _payload) do
    send(self(), {:handled, type})
    {:ok, nil}
  end
end

defmodule AshHooks.Test.IndependentMac do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :hmac_sha256,
      signature: {:header, "x-signature"},
      signed_input: :body,
      encoding: :hex
    ]

  alias AshHooks.Test.VerifiedRoutingHost

  @impl true
  def verification_coverage, do: {:independent, :portal}

  @impl true
  defdelegate assert_source_binding(evidence, destination),
    to: VerifiedRoutingHost,
    as: :accept_binding

  @impl true
  def parse_event_type(_payload, %{verified_facts: %{"ash_hooks_binding" => %{"topic" => topic}}}) do
    VerifiedRoutingHost.parse(%{"type" => topic})
  end

  @impl true
  def handle_event(type, _payload, context) do
    send(self(), {:handled, type, context.verified_facts})
    {:ok, nil}
  end
end

defmodule AshHooks.Test.VerifiedJws do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :ed25519,
      signature: :jws_body,
      signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 0}
    ]

  alias AshHooks.Provider.{Scheme, SignedTimestamp}
  alias AshHooks.Test.VerifiedRoutingHost

  @impl true
  def verification_coverage, do: {:body, :portal, "portal", "type"}

  @impl true
  def signed_timestamp_coverage, do: {:body, :unix_epoch, 120, 10, 0}

  @impl true
  def verify_signature(body, context, key) do
    with {:ok, %SignedTimestamp{} = projection} <- super(body, context, key),
         {:ok, claims} <-
           Scheme.decode_payload(body, __ash_hooks_scheme__(), context.json_decoder) do
      {:ok, %{projection | facts: Map.take(claims, ["value", "event_id", "type"])}}
    end
  end

  @impl true
  def parse_event_type(_payload, %{verified_facts: facts}) do
    VerifiedRoutingHost.report({:parsed_from, facts["value"]})
    VerifiedRoutingHost.parse(facts)
  end

  @impl true
  def event_identity(_payload, %{verified_facts: facts}) do
    VerifiedRoutingHost.report({:identity_from, facts["value"]})
    {:ok, facts["event_id"]}
  end

  @impl true
  def handle_event(type, _payload, %{verified_facts: facts}) do
    VerifiedRoutingHost.report({:handled, type, facts["value"]})

    if Process.get(:handler_ready),
      do: {:ok, nil},
      else: {:error, :retry, :awaiting_retry}
  end
end

defmodule AshHooks.Test.VerifiedSourceResources do
  @moduledoc false

  alias AshHooks.Test.{
    IndependentMac,
    RemoteKeyDomain,
    RemoteKeyReceiver,
    RemoteKeyResources,
    VerifiedJws,
    VerifiedMac,
    VerifiedRoutingHost
  }

  def compile(ledger, source, index, options) do
    compile_ledger(ledger, source, options, nil)
    compile_source(source, ledger, options)
    compile_index(index, options)
    RemoteKeyResources.drop(ledger)
    compile_ledger(ledger, source, options, webhooks(source, index, options))
  end

  defp compile_ledger(ledger, _source, options, webhooks) do
    extensions =
      if webhooks, do: [AshHooks, AshHooks.InboundDelivery], else: [AshHooks.InboundDelivery]

    compile_module(
      ledger,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(options.layer),
          extensions: unquote(extensions)

        unquote(storage(options, "ledger"))
        unquote(tenancy())

        attributes do
          timestamps()
          attribute :topic, :string, allow_nil?: false, constraints: [max_length: 256]
        end

        actions do
          defaults [:read]

          update :expire_test_lease do
            accept [:lease_expires_at]
          end
        end

        inbound_delivery do
          scope_identity [:topic]
          retain_replay_identities :on
          record_provider_alias :on
          record_verified_facts :on
        end

        unquote(webhooks)
      end
    )
  end

  defp compile_source(source, ledger, options) do
    compile_module(
      source,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(options.layer),
          extensions: [AshHooks.InboundSource]

        unquote(storage(options, "source"))
        unquote(tenancy())

        inbound_source do
          ledger unquote(ledger)
          scope [{:topic, :string, [max_length: 256]}]
          providers mac: VerifiedMac, independent: IndependentMac, jws: VerifiedJws
          verified_enrollment :on
        end
      end
    )
  end

  defp compile_index(index, options) do
    compile_module(
      index,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(options.layer)

        unquote(storage(options, "index"))

        attributes do
          uuid_primary_key :id
          attribute :authority, :string, allow_nil?: false, constraints: [max_length: 128]
          attribute :subject, :string, allow_nil?: false, constraints: [max_length: 256]
          attribute :topic, :string, allow_nil?: false, constraints: [max_length: 256]
          attribute :enrollment, :string, allow_nil?: false, constraints: [max_length: 128]
          attribute :revision, :integer, allow_nil?: false
          attribute :provider_alias, :atom, allow_nil?: false
          attribute :tenant_id, :integer, allow_nil?: false
        end

        identities do
          identity :unique_subject, [:authority, :subject, :topic]
        end

        actions do
          defaults [
            :destroy,
            create: [
              :authority,
              :subject,
              :topic,
              :enrollment,
              :revision,
              :provider_alias,
              :tenant_id
            ]
          ]

          read :lookup do
            primary? true
          end
        end
      end
    )
  end

  defp webhooks(source, index, options) do
    keys = {VerifiedRoutingHost, :keys, [options.custodian]}
    resolver = {VerifiedRoutingHost, :resolve, [index]}
    authority = {:installation, options.custodian, {:sender_hmac, :sha256}}

    quote do
      webhooks do
        remote_key_profile :publisher do
          url unquote(options.origin <> "/keys")
          issuer "publisher"
          audience "deployment"
          authority "publisher"
          trust_revision 1
          algorithms [:ed25519]
          allow_loopback? true
          tls_cacerts unquote([RemoteKeyReceiver.ca()])
        end

        inbound :mac do
          provider VerifiedMac
          source_record unquote(source)
          source_alias :mac
          source_resolution {:verified, unquote(Macro.escape(resolver))}
          verification_keys {:custody, unquote(Macro.escape(keys))}
          custody_authority unquote(Macro.escape(authority))
          source_binding :authenticated
          replay_protection :durable_identity
        end

        inbound :independent do
          provider IndependentMac
          source_record unquote(source)
          source_alias :independent
          source_resolution {:verified, unquote(Macro.escape(resolver))}
          verification_keys {:custody, unquote(Macro.escape(keys))}
          custody_authority unquote(Macro.escape(authority))
          source_binding :authenticated
          event_context :verified_facts
          replay_protection :durable_identity
        end

        inbound :jws do
          provider VerifiedJws
          source_record unquote(source)
          source_alias :jws
          source_resolution {:verified, unquote(Macro.escape(resolver))}
          verification_keys {:remote, :publisher}
          event_context :verified_facts
          replay_protection {:signed_timestamp, 30, 10, 40}
        end
      end
    end
  end

  defp storage(options, suffix) do
    section = if options.layer == AshSqlite.DataLayer, do: :sqlite, else: :postgres

    {section, [],
     [
       [
         do:
           quote do
             table unquote(options.table <> "_" <> suffix)
             repo(unquote(options.repo))
           end
       ]
     ]}
  end

  defp tenancy do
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

  defp compile_module(module, body) do
    {:module, ^module, _, _} = Module.create(module, body, Macro.Env.location(__ENV__))
  end
end

defmodule AshHooks.TestPostgres.VerifiedSourceRepo do
  @moduledoc false

  use AshPostgres.Repo, otp_app: :ash_hooks, warn_on_missing_ash_functions?: false

  alias AshHooks.TestPostgres.Repo

  @role "ash_hooks_verified_source"

  @impl true
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}

  @impl true
  def on_transaction_begin(reason) do
    if tenant = reason[:tenant] do
      query!("SET LOCAL ROLE #{@role}")

      query!("SELECT set_config('ash_hooks_test.verified_source_tenant', $1, true)", [
        to_string(tenant)
      ])
    end

    :ok
  end

  def start_for_test(table) do
    Repo.query!("CREATE ROLE #{@role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
    {:ok, pid} = start_link(Keyword.put(Repo.config(), :name, __MODULE__))
    Process.unlink(pid)

    for suffix <- ["ledger", "source"] do
      table_name = "#{table}_#{suffix}"
      Repo.query!("GRANT SELECT, INSERT, UPDATE, DELETE ON #{table_name} TO #{@role}")
      Repo.query!("ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY")
      Repo.query!("ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY")

      Repo.query!("""
      CREATE POLICY verified_source_tenant ON #{table_name}
      USING (tenant_id = nullif(current_setting('ash_hooks_test.verified_source_tenant', true), '')::bigint)
      WITH CHECK (tenant_id = nullif(current_setting('ash_hooks_test.verified_source_tenant', true), '')::bigint)
      """)
    end

    fn ->
      Supervisor.stop(pid)
      Repo.query!("DROP ROLE #{@role}")
    end
  end
end

defmodule AshHooks.VerifiedSourceIngressTest.Cases do
  @moduledoc false

  defmacro __using__(options) do
    repo = Keyword.fetch!(options, :repo)
    custodian = Keyword.fetch!(options, :custodian)
    layer = Keyword.fetch!(options, :layer)
    table = Keyword.fetch!(options, :table)
    owner_repo = Keyword.get(options, :owner_repo, repo)
    postgres? = Keyword.has_key?(options, :owner_repo)

    # Emit the same fixtures and cases for both real data layers.
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      use ExUnit.Case, async: false
      unquote(if postgres?, do: quote(do: @moduletag(:postgres)))

      alias AshHooks.Errors.Invalid.{InvalidSignature, StaleTimestamp, UnknownSource}
      alias AshHooks.Errors.Unknown.KeyUnavailable
      alias AshHooks.Inbound.{BindingEvidence, RouteBinding, VerifiedSubject}
      alias AshHooks.{InboundSource, Ingress, Phase}
      alias AshHooks.Test.RemoteKeyReceiver, as: Receiver
      alias AshHooks.Test.{RemoteKeyResources, VerifiedRoutingHost, VerifiedSourceResources}
      alias AshHooks.VerificationKeys.Cache

      @repo unquote(repo)
      @owner_repo unquote(owner_repo)
      @custodian unquote(custodian)
      @layer unquote(layer)
      @table unquote(table)
      @tables ~w(ledger source index)
      @kind {:sender_hmac, :sha256}

      setup_all do
        if @layer == AshSqlite.DataLayer, do: on_exit(RemoteKeyResources.start_sqlite_repo())
        receiver = Receiver.start()
        ledger = Module.concat(__MODULE__, Ledger)
        source = Module.concat(__MODULE__, Source)
        index = Module.concat(__MODULE__, Index)

        VerifiedSourceResources.compile(ledger, source, index, %{
          layer: @layer,
          repo: @repo,
          table: @table,
          custodian: @custodian,
          origin: receiver.origin
        })

        create_tables()

        unquote(if postgres?, do: quote(do: on_exit(@repo.start_for_test(@table))))

        @custodian.setup_store!()

        on_exit(fn ->
          @custodian.drop_store!()
          Enum.each(@tables, &@owner_repo.query!("DROP TABLE #{@table}_#{&1}"))
          Enum.each([ledger, source, index], &RemoteKeyResources.drop/1)
        end)

        material = :crypto.strong_rand_bytes(32)
        :ok = @custodian.store("current", material, "installation:custody", @kind)
        %{receiver: receiver, ledger: ledger, source: source, index: index, material: material}
      end

      setup ctx do
        Receiver.bind(ctx.receiver)
        Enum.each(@tables, &@owner_repo.query!("DELETE FROM #{@table}_#{&1}"))
        start_supervised!({Cache, []})
        :ok
      end

      test "a shared key cannot admit the first copy at the wrong source or topic", ctx do
        enroll(ctx, :mac, 2, "other-portal", "orders")
        enroll(ctx, :mac, 1, "portal", "orders")
        enroll(ctx, :mac, 2, "portal", "refunds")
        bytes = body("portal", "orders")

        assert {:error, %UnknownSource{}} =
                 ingest(ctx, :mac, bytes, request(ctx, bytes, route(:mac, 2, "orders")))

        assert_received {:lookup, "portal", "orders"}

        assert {:error, %UnknownSource{}} =
                 ingest(ctx, :mac, bytes, request(ctx, bytes, route(:mac, 2, "refunds")))

        refute_received {:lookup, _, _}
        assert receipts(ctx, 1) == []
        assert receipts(ctx, 2) == []

        assert {:ok, :created, %{status: :processed, tenant_id: 1}} =
                 ingest(ctx, :mac, bytes, request(ctx, bytes, route(:mac, nil, nil)))

        assert_received {:handled, :orders}

        other = body("portal", "refunds")

        assert {:ok, :created, %{status: :processed, tenant_id: 2}} =
                 ingest(ctx, :mac, other, request(ctx, other, route(:mac, 2, "refunds")))

        assert_received {:handled, :refunds}
        assert [%{tenant_id: 1}] = receipts(ctx, 1)
        assert [%{tenant_id: 2}] = receipts(ctx, 2)

        if @layer == AshPostgres.DataLayer do
          assert [] =
                   Phase.run(ctx.ledger, 2, fn _query ->
                     %{rows: rows} =
                       @repo.query!("SELECT id FROM #{@table}_ledger WHERE tenant_id = 1")

                     rows
                   end)
        end
      end

      test "failed signatures and stale authenticated requests perform no business lookup", ctx do
        bytes = body("portal", "orders")
        opts = %{request(ctx, bytes, route(:mac, 1, "orders")) | headers: [{"x-signature", "00"}]}

        assert {:error, %InvalidSignature{}} = ingest(ctx, :mac, bytes, opts)
        refute_received {:lookup, _, _}

        {jwk, signing} = Receiver.key("current")
        aged = Map.put(claims(), "sent_at", System.system_time(:millisecond) - 60_000)
        route = route(:jws, 1, "orders")

        task =
          observed_task(fn ->
            ingest(ctx, :jws, token(signing, aged), %{route_binding: route})
          end)

        reply_to_key_request(jwk)
        assert {:error, %StaleTimestamp{}} = Task.await(task)

        assert {:error, %StaleTimestamp{}} =
                 ingest(ctx, :jws, token(signing, aged), %{route_binding: route})

        refute_received {:lookup, _, _}
        refute_received {:jwks_request, _, _}
        assert receipts(ctx, 1) == []
      end

      test "wrong authority, alias, source scope and explicit tenant cannot write", ctx do
        enroll(ctx, :mac, 1, "portal", "orders")
        bytes = body("portal", "orders")
        correct = route(:mac, 1, "orders")
        opts = request(ctx, bytes, correct)

        for {patch, error} <- [
              {%{route_binding: %{correct | scope: %{topic: "refunds"}}}, UnknownSource},
              {%{tenant: 2}, UnknownSource}
            ] do
          assert {:error, %{__struct__: ^error}} =
                   ingest(ctx, :mac, bytes, Map.merge(opts, patch))
        end

        assert receipts(ctx, 1) == []
        assert receipts(ctx, 2) == []

        enroll(ctx, :mac, 1, "wrong-alias", "refunds", :independent)
        other = body("wrong-alias", "refunds")

        assert {:error, %UnknownSource{}} =
                 ingest(ctx, :mac, other, request(ctx, other, route(:mac, 1, "refunds")))

        assert receipts(ctx, 1) == []
      end

      test "pause and re-enrollment serialize with the receipt after the source read", ctx do
        source = enroll(ctx, :mac, 1, "portal", "orders")
        bytes = body("portal", "orders")
        opts = request(ctx, bytes, route(:mac, 1, "orders"))

        for mutation <- [:pause, :renew_verified_enrollment] do
          id = {__MODULE__, mutation}
          Process.put(:enrollment_change, mutation)

          :ok =
            :telemetry.attach(
              id,
              [:ash_hooks, :ingress, :verify],
              &VerifiedRoutingHost.apply_mutation/4,
              {self(), source}
            )

          try do
            assert {:error, %KeyUnavailable{}} = ingest(ctx, :mac, bytes, opts)
            assert receipts(ctx, 1) == []
          after
            :ok = :telemetry.detach(id)
            Process.delete(:enrollment_change)
          end

          if mutation == :pause, do: assert({:ok, _} = InboundSource.unpause(source, tenant: 1))
          refresh_index_revision(ctx, source)
        end

        assert {:ok, :created, %{status: :processed}} = ingest(ctx, :mac, bytes, opts)
      end

      @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
      test "Plug binds independently authenticated topics from the first copy through duplicates",
           ctx do
        enroll(ctx, :independent, 1, "portal", "orders")
        enroll(ctx, :independent, 1, "portal", "refunds")
        enroll(ctx, :independent, 2, "other-portal", "orders")
        raw = Jason.encode!(%{"event_id" => "shared"})

        order_route = route(:independent, 1, "orders")
        refund_route = route(:independent, 1, "refunds")
        order_proof = proof(raw, order_route)

        assert post(ctx, raw, plug_context(refund_route, order_proof), "refunds").status == 404
        assert receipts(ctx, 1) == []

        for {binding, type, unsigned} <- [
              {order_route, :orders, "refunds"},
              {refund_route, :refunds, "orders"}
            ] do
          proof = proof(raw, binding)
          topic = binding.topic

          assert post(ctx, raw, %{source: :independent, route_binding: binding}, unsigned).status ==
                   400

          assert post(ctx, raw, plug_context(binding, proof), unsigned).status == 200
          assert post(ctx, raw, plug_context(binding, proof), topic).status == 200
          assert_received {:handled, ^type, %{"ash_hooks_binding" => %{"topic" => ^topic}}}
          refute_received {:handled, _, _}
        end

        other = route(:independent, 2, "orders")

        assert post(ctx, raw, plug_context(other, proof(raw, other, "other-portal")), "refunds").status ==
                 200

        assert_received {:handled, :orders,
                         %{"ash_hooks_binding" => %{"subject" => "other-portal"}}}

        tenant_one = receipts(ctx, 1)
        assert Enum.sort(Enum.map(tenant_one, & &1.topic)) == ["orders", "refunds"]
        assert [%{external_event_id: id}] = receipts(ctx, 2)
        assert Enum.all?(tenant_one, &(&1.external_event_id == id))
      end

      test "JWKS verification-first fetches the authority URL and redrives the first receipt",
           ctx do
        source = enroll(ctx, :jws, 1, "portal", "orders")
        {jwk, signing} = Receiver.key("current")
        body = token(signing, claims())
        binding = route(:jws, 1, "orders")
        wrong_authority = %{binding | authority: "unadmitted"}
        opts = %{route_binding: binding}

        assert {:error, %UnknownSource{}} =
                 ingest(ctx, :jws, body, %{opts | route_binding: wrong_authority})

        refute_received {:jwks_request, _, _}
        refute_received {:lookup, _, _}

        task = observed_task(fn -> ingest(ctx, :jws, body, opts) end)
        reply_to_key_request(jwk)

        assert {:ok, :created, %{status: :failed_retryable, external_event_id: "same"} = row} =
                 Task.await(task)

        assert_received {:lookup, "portal", "orders"}
        assert_received {:identity_from, "first"}
        assert_received {:parsed_from, "first"}
        assert_received {:parsed_from, "first"}
        assert_received {:handled, :orders, "first"}

        changed = token(signing, Map.put(claims(), "value", "replacement"))

        assert {:ok, :duplicate, %{status: :failed_retryable, id: id}} =
                 ingest(ctx, :jws, changed, opts)

        assert id == row.id
        assert_received {:identity_from, "replacement"}
        assert_received {:parsed_from, "replacement"}
        assert_received {:parsed_from, "first"}
        assert_received {:handled, :orders, "first"}
        assert_received {:lookup, "portal", "orders"}
        refute_received {:jwks_request, _, _}

        assert {:ok, _, claimed} = Ingress.claim_delivery(ctx.ledger, row.id, tenant: 1)

        Phase.run(ctx.ledger, 1, fn _ ->
          Ash.update!(claimed, %{lease_expires_at: DateTime.add(DateTime.utc_now(), -5, :second)},
            action: :expire_test_lease,
            tenant: 1
          )
        end)

        assert {:ok, _} = InboundSource.pause(source, tenant: 1)
        stop_supervised!(Cache)
        Process.put(:handler_ready, true)

        assert {:ok, 1} = Ingress.reap(ctx.ledger, tenant: 1)
        assert [%{id: ^id, status: :processed}] = receipts(ctx, 1)
        assert_received {:parsed_from, "first"}
        assert_received {:handled, :orders, "first"}
        refute_received {:lookup, _, _}
        refute_received :custody_lookup
        refute_received {:jwks_request, _, _}
      end

      defp refresh_index_revision(ctx, source) do
        current =
          Phase.run(ctx.source, source.tenant_id, fn query ->
            Ash.get!(query.resource, source.id,
              tenant: source.tenant_id,
              action: :read_inbound_source
            )
          end)

        @owner_repo.query!("UPDATE #{@table}_index SET revision = #{current.verified_revision}")
      end

      defp enroll(ctx, name, tenant, subject, topic, provider_alias \\ nil) do
        provider_alias = provider_alias || name
        authority = route(name, tenant, topic).authority
        enrollment = "#{name}/#{tenant}/#{subject}/#{topic}"

        row =
          Phase.run(ctx.source, tenant, fn _ ->
            Ash.create!(
              ctx.source,
              %{
                source: name,
                provider: provider_alias,
                topic: topic,
                verified_authority: authority,
                verified_subject_kind: :portal,
                verified_subject_id: subject,
                verified_topic: topic,
                verified_enrollment_id: enrollment
              },
              action: :enroll_verified_source,
              tenant: tenant
            )
          end)

        Ash.create!(ctx.index, %{
          authority: authority,
          subject: subject,
          topic: topic,
          enrollment: enrollment,
          revision: row.verified_revision,
          provider_alias: provider_alias,
          tenant_id: tenant
        })

        row
      end

      defp ingest(ctx, name, bytes, opts), do: Ingress.ingest(ctx.ledger, name, bytes, opts)

      defp receipts(ctx, tenant) do
        Phase.run(ctx.ledger, tenant, &Ash.read!(&1, tenant: tenant))
      end

      defp route(name, tenant, topic) do
        %RouteBinding{
          declaration: name,
          authority: if(name == :jws, do: "publisher", else: "custody"),
          tenant: tenant,
          scope: if(topic, do: %{topic: topic}, else: %{}),
          topic: topic
        }
      end

      defp body(portal, topic), do: Jason.encode!(%{"portal" => portal, "type" => topic})

      defp claims do
        %{
          "iss" => "publisher",
          "aud" => "deployment",
          "portal" => "portal",
          "type" => "orders",
          "event_id" => "same",
          "value" => "first",
          "sent_at" => System.system_time(:millisecond)
        }
      end

      defp token(signing, claims) do
        input =
          Enum.map_join(
            [%{"alg" => "EdDSA", "kid" => "current"}, claims],
            ".",
            &(&1 |> Jason.encode!() |> Receiver.encode())
          )

        input <> "." <> Receiver.encode(:crypto.sign(:eddsa, :none, input, [signing, :ed25519]))
      end

      defp observed_task(operation) do
        owner = self()

        Task.async(fn ->
          Process.put(:verification_observer, owner)
          operation.()
        end)
      end

      defp reply_to_key_request(jwk) do
        assert_receive {:jwks_request, peer, "GET /keys HTTP/1.1" <> _}, 1_000
        Receiver.reply(peer, Receiver.encode_jwks([jwk]))
      end

      defp request(ctx, body, route) do
        %{route_binding: route, headers: [{"x-signature", signature(ctx, body)}]}
      end

      defp signature(ctx, body),
        do: :crypto.mac(:hmac, :sha256, ctx.material, body) |> Base.encode16(case: :lower)

      defp proof(body, route, subject \\ "portal") do
        %BindingEvidence{
          body_sha256: :crypto.hash(:sha256, body),
          subject: %VerifiedSubject{kind: :portal, id: subject},
          topic: route.topic,
          destination: route
        }
      end

      defp plug_context(route, proof),
        do: %{source: route.declaration, route_binding: route, host_context: proof}

      defp post(ctx, raw, route, unsigned_topic) do
        alias AshHooks.Plug, as: WebhookPlug
        alias Plug.Conn
        alias Plug.Test, as: PlugTest

        options =
          WebhookPlug.init(
            resource: ctx.ledger,
            resolve: {VerifiedRoutingHost, :plug_route, [route]}
          )

        PlugTest.conn("POST", "/webhook", raw)
        |> Conn.put_req_header("x-signature", signature(ctx, raw))
        |> Conn.put_req_header("x-topic", unsigned_topic)
        |> WebhookPlug.call(options)
      end

      defp create_tables do
        {id, json, timestamp} =
          if @layer == AshPostgres.DataLayer,
            do: {"UUID", "JSONB", "TIMESTAMP(6)"},
            else: {"TEXT", "TEXT", "TEXT"}

        @owner_repo.query!("""
        CREATE TABLE #{@table}_ledger (
          id #{id} PRIMARY KEY NOT NULL,
          tenant_id INTEGER NOT NULL, topic TEXT NOT NULL,
          provider TEXT NOT NULL, provider_alias TEXT, external_event_id TEXT NOT NULL,
          external_event_type TEXT, replay_identity TEXT, verified_facts #{json},
          payload #{json} NOT NULL, payload_digest TEXT NOT NULL,
          status TEXT NOT NULL, fencing_token INTEGER NOT NULL, lease_expires_at #{timestamp},
          error_class TEXT, attempts INTEGER NOT NULL,
          inserted_at #{timestamp} NOT NULL, updated_at #{timestamp} NOT NULL
        )
        """)

        @owner_repo.query!("""
        CREATE TABLE #{@table}_source (
          id #{id} PRIMARY KEY NOT NULL,
          source TEXT NOT NULL, tenant_id INTEGER NOT NULL, topic TEXT NOT NULL,
          provider TEXT NOT NULL, paused BOOLEAN NOT NULL,
          verified_enrollment_id TEXT, verified_authority TEXT, verified_subject_kind TEXT,
          verified_subject_id TEXT, verified_topic TEXT, verified_revision BIGINT NOT NULL
        )
        """)

        @owner_repo.query!("""
        CREATE TABLE #{@table}_index (
          id #{id} PRIMARY KEY NOT NULL,
          authority TEXT NOT NULL, subject TEXT NOT NULL, topic TEXT NOT NULL, enrollment TEXT NOT NULL,
          revision BIGINT NOT NULL, provider_alias TEXT NOT NULL, tenant_id INTEGER NOT NULL
        )
        """)

        for {table, name, fields} <- [
              {"ledger", "unique_ingest", "tenant_id, provider, external_event_id, topic"},
              {"source", "unique_source", "tenant_id, source, topic"},
              {"source", "unique_verified_enrollment", "verified_enrollment_id"},
              {"index", "unique_subject", "authority, subject, topic"}
            ] do
          @owner_repo.query!(
            "CREATE UNIQUE INDEX #{@table}_#{table}_#{name}_index ON #{@table}_#{table} (#{fields})"
          )
        end
      end
    end
  end
end

defmodule AshHooks.VerifiedSourceIngressTest do
  use AshHooks.VerifiedSourceIngressTest.Cases,
    layer: AshSqlite.DataLayer,
    repo: AshHooks.Test.RegistryRepo,
    custodian: AshHooks.Test.Custodian,
    table: "verified_source"
end

defmodule AshHooks.VerifiedSourceIngressPostgresTest do
  use AshHooks.VerifiedSourceIngressTest.Cases,
    layer: AshPostgres.DataLayer,
    repo: AshHooks.TestPostgres.VerifiedSourceRepo,
    owner_repo: AshHooks.TestPostgres.Repo,
    custodian: AshHooks.TestPostgres.Custodian,
    table: "pg_verified_source"
end
