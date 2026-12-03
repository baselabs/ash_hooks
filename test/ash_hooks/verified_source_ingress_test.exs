# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

Code.require_file("remote_key_support.exs", __DIR__)

defmodule AshHooks.Test.VerifiedRoutingHost do
  @moduledoc false

  alias AshHooks.Custody.Key
  alias AshHooks.Inbound.{BindingEvidence, EnrollmentRef, RouteBinding}
  alias AshHooks.{InboundSource, Phase, PrimaryKey}

  @kind {:sender_hmac, :sha256}

  def keys(%RouteBinding{} = route, custodian) do
    send(self(), :custody_lookup)
    outcome(:authority_keys, fn -> {:ok, authority_keys(route, custodian)} end)
  end

  defp authority_keys(%RouteBinding{declaration: :tenant_mac, tenant: tenant}, custodian) do
    [key(custodian, "tenant-current", to_string(tenant))]
  end

  defp authority_keys(%RouteBinding{authority: authority}, custodian) do
    namespace = "installation:" <> authority
    current = key(custodian, "current", namespace)

    if Process.get(:include_overlap),
      do: [current, key(custodian, "overlap", namespace)],
      else: [current]
  end

  defp key(custodian, ref, namespace),
    do: %Key{custodian: custodian, ref: ref, tenant: namespace, kind: @kind}

  def outcome(slot, operation) do
    case Process.get(slot) do
      nil -> operation.()
      :raise -> raise "host callback failed"
      :throw -> throw(:host_callback_failed)
      result -> result
    end
  end

  def resolve(subject, route, index) do
    report({:lookup, subject.id, route.topic})
    outcome(:source_lookup, fn -> lookup(subject, route, index) end)
  end

  defp lookup(subject, route, index) do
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

  def slow_plug_route(conn, route) do
    Process.sleep(4_600)
    plug_route(conn, route)
  end

  def accept_binding(%BindingEvidence{destination: %RouteBinding{}}, _destination) do
    outcome(:binding_assertion, fn -> :ok end)
  end

  def apply_mutation(_event, _time, %{outcome: :ok}, {owner, source, action})
      when owner == self() do
    send(owner, {:enrollment_mutated, mutate_enrollment(source, action)})
  end

  def apply_mutation(_event, _time, _metadata, _config), do: :ok

  defp mutate_enrollment(source, :pause),
    do: InboundSource.pause(source, tenant: source.tenant_id)

  defp mutate_enrollment(source, :renew_verified_enrollment) do
    tenant = source.tenant_id

    query =
      source.__struct__
      |> Phase.query()
      |> Ash.Query.for_read(:read_inbound_source, %{}, tenant: tenant)
      |> Ash.Query.do_filter(PrimaryKey.filter(source))

    Phase.bulk(query, tenant, fn scoped ->
      Ash.bulk_update(scoped, :renew_verified_enrollment, %{},
        authorize?: false,
        tenant: tenant,
        strategy: [:atomic],
        return_records?: true,
        return_errors?: true
      )
    end)
    |> case do
      %Ash.BulkResult{status: :success, records: [renewed]} -> {:ok, renewed}
      result -> {:error, result}
    end
  end

  def report(message), do: send(Process.get(:verification_observer, self()), message)

  def receipt_secret, do: {:ok, Process.get(:receipt_signing_material)}
  def receipt_identity(payload), do: Map.fetch(payload, "id")
  def receipt_response(_outcome), do: {200, [], ""}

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
  def handle_event(type, %{"receipt_test" => _} = payload) do
    send(self(), {:receipt_handled, type, payload})
    Process.get(:receipt_result, {:ok, nil})
  end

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
  def verify_signature(body, context, key) do
    with :ok <- super(body, context, key),
         {:ok, %{} = payload} <- context.json_decoder.(body) do
      {:ok, Map.take(payload, ["metadata"])}
    end
  end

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

defmodule AshHooks.Test.CoveredFactMac do
  @moduledoc false
  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}, encoding: :hex]

  alias AshHooks.Test.{VerifiedMac, VerifiedRoutingHost}

  @impl true
  def verification_coverage, do: {:facts, :portal, "portal", "type"}

  @impl true
  def verify_signature(body, context, key) do
    with :ok <- super(body, context, key),
         {:ok, %{} = payload} <- context.json_decoder.(body) do
      {:ok, Map.take(payload, ["portal", "type"])}
    end
  end

  @impl true
  defdelegate parse_event_type(payload), to: VerifiedRoutingHost, as: :parse

  @impl true
  defdelegate handle_event(type, payload), to: VerifiedMac
end

defmodule AshHooks.Test.NestedMemberJws do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :ed25519,
      signature: :jws_body,
      signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 0}
    ]

  alias AshHooks.Test.MemberDelivery

  @impl true
  def verification_coverage, do: {:members, :portal, "events"}

  @impl true
  def verified_members(%{"events" => events} = claims, facts, route) do
    with {:ok, members} <- MemberDelivery.verified_members(events, facts, route),
         do: project(claims["projection_case"], members)
  end

  defp project("raised", _members), do: raise("fixture projection failed")
  defp project("thrown", _members), do: throw(:fixture_projection_failed)
  defp project("incomplete", [_member | rest]), do: {:ok, rest}

  defp project("duplicate", [member, other | rest]),
    do: {:ok, [member, %{other | index: member.index} | rest]}

  defp project("wrong_kind", [member | rest]),
    do: {:ok, [%{member | subject: %{member.subject | kind: :subscription}} | rest]}

  defp project("oversized_facts", [member | rest]),
    do: {:ok, [%{member | facts: %{"large" => :binary.copy("x", 8_193)}} | rest]}

  defp project("topicless", [member | rest]), do: {:ok, [%{member | topic: nil} | rest]}
  defp project(nil, members), do: {:ok, members}

  @impl true
  defdelegate parse_event_type(payload, context), to: MemberDelivery
end

defmodule AshHooks.Test.VerifiedSourceResources do
  @moduledoc false

  alias AshHooks.Test.{
    CoveredFactMac,
    IndependentMac,
    MemberDelivery,
    NestedMemberJws,
    RemoteKeyDomain,
    RemoteKeyReceiver,
    RemoteKeyResources,
    TimestampFreeMembers,
    VerifiedJws,
    VerifiedMac,
    VerifiedRoutingHost
  }

  def compile(ledger, source, index, options) do
    compile_ledger(ledger, options, nil)
    compile_source(source, ledger, options)
    compile_index(index, options)
    RemoteKeyResources.drop(ledger)
    compile_ledger(ledger, options, webhooks(source, index, options))
  end

  def compile_ledger(ledger, options, webhooks) do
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
        unquote(tenancy(options))

        attributes do
          timestamps()
          attribute :topic, :string, allow_nil?: false, constraints: [max_length: 256]
          unquote(options[:ledger_attributes])
        end

        actions do
          defaults [:read]

          update :expire_test_lease do
            accept [:lease_expires_at]
          end

          update :age_test_receipt do
            accept []
            argument :time, :utc_datetime_usec, allow_nil?: false
            change set_attribute(:inserted_at, arg(:time))
          end
        end

        validations do
          validate(absent(:external_event_type),
            on: [:create],
            where: [attribute_equals(:external_event_type, "unsupported_event")]
          )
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

  def compile_source(source, ledger, options) do
    providers =
      Map.get(options, :providers,
        mac: VerifiedMac,
        independent: IndependentMac,
        jws: VerifiedJws,
        facts: CoveredFactMac,
        member: MemberDelivery,
        nested_member: NestedMemberJws,
        retained_member: TimestampFreeMembers
      )

    compile_module(
      source,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(options.layer),
          extensions: [AshHooks.InboundSource]

        unquote(storage(options, "source"))
        unquote(tenancy(options))

        inbound_source do
          ledger unquote(ledger)
          scope [{:topic, :string, [max_length: 256]}]
          providers unquote(providers)
          verified_enrollment :on
          unquote(options[:source_settings])
        end

        unquote(options[:source_attributes])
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
          attribute :tenant_id, :integer, allow_nil?: unquote(not tenant?(options))
        end

        identities do
          identity :unique_subject, [:authority, :subject, :topic]
        end

        actions do
          defaults([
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
          ])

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

        outbound :receipt_notice do
          payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
        end

        unquote(member_webhooks(source, index, keys, authority))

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

        inbound :receipt_single do
          provider VerifiedMac
          secret {VerifiedRoutingHost, :receipt_secret, []}
          event_id &VerifiedRoutingHost.receipt_identity/1
          payload_retention :none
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

        inbound :facts do
          provider CoveredFactMac
          source_record unquote(source)
          source_alias :facts
          source_resolution {:verified, unquote(Macro.escape(resolver))}
          verification_keys {:custody, unquote(Macro.escape(keys))}
          custody_authority unquote(Macro.escape(authority))
          source_binding :authenticated
          event_context :verified_facts
          replay_protection :durable_identity
        end

        inbound :receipt_durable do
          provider CoveredFactMac
          source_record unquote(source)
          source_alias :facts
          source_resolution {:verified, unquote(Macro.escape(resolver))}
          verification_keys {:custody, unquote(Macro.escape(keys))}
          custody_authority unquote(Macro.escape(authority))
          source_binding :authenticated
          event_context :verified_facts
          payload_retention :none
          replay_protection :durable_identity
        end

        unquote(
          if tenant?(options), do: tenant_webhook(source, resolver, keys, options.custodian)
        )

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

  defp member_webhooks(source, index, keys, authority) do
    resolver = {MemberDelivery, :resolve, [index]}

    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      inbound :member do
        provider MemberDelivery
        source_record unquote(source)
        source_alias :member
        source_resolution {:verified, unquote(Macro.escape(resolver))}
        verification_keys {:custody, unquote(Macro.escape(keys))}
        custody_authority unquote(Macro.escape(authority))
        source_binding :authenticated
        event_context :verified_facts
        delivery {:members, 3}
        admission_timeout_ms 4_500
        replay_protection {:signed_timestamp, 300, 10, 86_410}
      end

      inbound :receipt_members do
        provider MemberDelivery
        source_record unquote(source)
        source_alias :member
        source_resolution {:verified, unquote(Macro.escape(resolver))}
        verification_keys {:custody, unquote(Macro.escape(keys))}
        custody_authority unquote(Macro.escape(authority))
        source_binding :authenticated
        event_context :verified_facts
        delivery {:members, 3}
        payload_retention :none
        admission_timeout_ms 4_500
        replay_protection {:signed_timestamp, 300, 10, 86_410}
      end

      inbound :short_member do
        provider MemberDelivery
        source_record unquote(source)
        source_alias :member
        source_resolution {:verified, unquote(Macro.escape(resolver))}
        verification_keys {:custody, unquote(Macro.escape(keys))}
        custody_authority unquote(Macro.escape(authority))
        source_binding :authenticated
        event_context :verified_facts
        delivery {:members, 3}
        replay_protection {:signed_timestamp, 2, 10, 86_410}
      end

      inbound :nested_member do
        provider NestedMemberJws
        source_record unquote(source)
        source_alias :nested_member
        source_resolution {:verified, unquote(Macro.escape(resolver))}
        verification_keys {:remote, :publisher}
        event_context :verified_facts
        delivery {:members, 3}
        replay_protection {:signed_timestamp, 30, 10, 40}
      end

      inbound :retained_member do
        provider TimestampFreeMembers
        source_record unquote(source)
        source_alias :retained_member
        source_resolution {:verified, unquote(Macro.escape(resolver))}
        verification_keys {:custody, unquote(Macro.escape(keys))}
        custody_authority unquote(Macro.escape(authority))
        source_binding :authenticated
        event_context :verified_facts
        delivery {:members, 3}
        replay_protection :durable_identity
      end
    end
  end

  defp tenant_webhook(source, resolver, keys, custodian) do
    quote do
      inbound :tenant_mac do
        provider VerifiedMac
        source_record unquote(source)
        source_alias :mac
        source_resolution {:verified, unquote(Macro.escape(resolver))}
        verification_keys {:custody, unquote(Macro.escape(keys))}
        custody_authority {:tenant, unquote(custodian), {:sender_hmac, :sha256}}
        source_binding :authenticated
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
             repo(unquote(Macro.escape(options.repo)))
           end
       ]
     ]}
  end

  defp tenant?(options), do: Map.get(options, :tenant?, true)

  defp tenancy(options) do
    if tenant?(options), do: attribute_tenancy()
  end

  defp attribute_tenancy do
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

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  alias AshHooks.TestPostgres.Repo

  @impl true
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}

  @impl true
  def on_transaction_begin(reason) do
    if tenant = reason[:tenant] do
      query!("SET LOCAL ROLE #{tenant_role()}")

      query!("SELECT set_config('ash_hooks_test.verified_source_tenant', $1, true)", [
        to_string(tenant)
      ])
    end

    :ok
  end

  def select(resource, _operation) do
    case Process.get({__MODULE__, resource}) do
      :missing_relation -> Repo.query!("SELECT id FROM verified_source_unavailable_relation")
      repo -> repo || __MODULE__
    end
  end

  def start_for_test(owner) do
    role = tenant_role()

    {:ok, _} =
      owner.transaction(fn ->
        owner.query!("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
        owner.query!("GRANT #{role} TO #{runtime_login()}")
        owner.query!("GRANT USAGE ON SCHEMA public TO #{role}")
      end)

    on_exit(fn ->
      owner.query!("REVOKE USAGE ON SCHEMA public FROM #{role}")
      owner.query!("DROP ROLE #{role}")
    end)

    start_supervised!({__MODULE__, Keyword.put(Repo.config(), :name, __MODULE__)})
  end

  def grant_fixture_access!(owner, prefix, tenant?) do
    login = runtime_login()
    role = if tenant?, do: tenant_role(), else: login

    # UUIDs are generated by Ash. These tables have no database sequences.
    owner.query!("GRANT SELECT, INSERT ON #{prefix}_index TO #{login}")
    owner.query!("GRANT SELECT, INSERT, UPDATE, DELETE ON #{prefix}_ledger TO #{role}")
    owner.query!("GRANT SELECT, INSERT, UPDATE ON #{prefix}_source TO #{role}")

    if tenant? do
      for suffix <- ["ledger", "source"], do: protect_fixture!(owner, "#{prefix}_#{suffix}", role)
    end
  end

  defp protect_fixture!(owner, table, role) do
    owner.query!("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
    owner.query!("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")

    owner.query!("""
    CREATE POLICY verified_source_tenant ON #{table} TO #{role}
    USING (tenant_id = nullif(current_setting('ash_hooks_test.verified_source_tenant', true), '')::bigint)
    WITH CHECK (tenant_id = nullif(current_setting('ash_hooks_test.verified_source_tenant', true), '')::bigint)
    """)
  end

  defp tenant_role, do: runtime_login() <> "_verified_source"
  defp runtime_login, do: Keyword.fetch!(Repo.config(), :username)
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

    selected_repo =
      if postgres?, do: quote(do: Function.capture(@repo, :select, 2)), else: repo

    # Emit the same fixtures and cases for both real data layers.
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      use ExUnit.Case, async: false
      unquote(if postgres?, do: quote(do: @moduletag(:postgres)))

      alias AshHooks.Custody.Key

      alias AshHooks.Errors.Invalid.{
        InvalidSignature,
        MalformedPayload,
        StaleTimestamp,
        UnknownSource
      }

      alias AshHooks.Errors.Unknown.{KeyUnavailable, UnknownError}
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

        fixture_options = %{
          layer: @layer,
          repo: unquote(selected_repo),
          table: @table,
          custodian: @custodian,
          origin: receiver.origin,
          ledger_attributes: quote(do: uuid_v7_primary_key(:id))
        }

        VerifiedSourceResources.compile(ledger, source, index, fixture_options)

        on_exit(fn -> Enum.each([ledger, source, index], &RemoteKeyResources.drop/1) end)
        unquote(if postgres?, do: quote(do: @repo.start_for_test(@owner_repo)))
        create_tables(@table, true)
        @custodian.setup_store!()
        on_exit(&@custodian.drop_store!/0)

        material = :crypto.strong_rand_bytes(32)
        :ok = @custodian.store("current", material, "installation:custody", @kind)
        :ok = @custodian.store("tenant-current", material, "1", @kind)

        :ok =
          @custodian.store(
            "overlap",
            :crypto.hash(:sha256, material),
            "installation:custody",
            @kind
          )

        %{
          receiver: receiver,
          ledger: ledger,
          source: source,
          index: index,
          material: material,
          fixture_options: fixture_options
        }
      end

      setup ctx do
        Receiver.bind(ctx.receiver)
        reset_fixture_tables!()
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

      test "tenant custody requires a prebound tenant and uses its canonical namespace", ctx do
        enroll(ctx, :tenant_mac, 1, "portal", "orders", :mac)
        bytes = body("portal", "orders")
        unbound = route(:tenant_mac, nil, "orders")

        assert {:error, %KeyUnavailable{}} =
                 ingest(ctx, :tenant_mac, bytes, request(ctx, bytes, unbound))

        refute_received :custody_lookup
        refute_received {:lookup, _, _}

        assert {:error, :protected_admission_required} =
                 Ingress.ingest_delivery(ctx.ledger, %{name: :tenant_mac, tenant: 1})

        bound = %{unbound | tenant: 1}

        assert {:ok, :created, %{tenant_id: 1, status: :processed}} =
                 ingest(ctx, :tenant_mac, bytes, request(ctx, bytes, bound))

        assert_received :custody_lookup
      end

      test "authority custody contains faulty callbacks and uses opaque overlap handles", ctx do
        enroll(ctx, :mac, 1, "portal", "orders")
        raw = body("portal", "orders")
        opts = request(ctx, raw, route(:mac, 1, "orders"))

        wrong_scope = %Key{
          custodian: @custodian,
          ref: "current",
          tenant: "elsewhere",
          kind: @kind
        }

        for outcome <- [{:error, :unavailable}, {:ok, [wrong_scope]}, :raise, :throw] do
          assert {:error, %KeyUnavailable{}} =
                   with_host_outcome(:authority_keys, outcome, fn ->
                     ingest(ctx, :mac, raw, opts)
                   end)
        end

        refute_received {:lookup, _, _}
        assert receipts(ctx, 1) == []

        Process.put(:include_overlap, true)

        overlap =
          request(%{ctx | material: :crypto.hash(:sha256, ctx.material)}, raw, opts.route_binding)

        assert {:ok, :created, %{status: :processed}} = ingest(ctx, :mac, raw, overlap)
      end

      test "authenticated routing distinguishes missing indexes, missing rows and resolver faults",
           ctx do
        raw = body("portal", "orders")
        opts = request(ctx, raw, route(:mac, 1, "orders"))
        assert {:error, %UnknownSource{}} = ingest(ctx, :mac, raw, opts)
        assert_received {:lookup, "portal", "orders"}

        enroll(ctx, :mac, 1, "portal", "orders")
        @owner_repo.query!("DELETE FROM #{@table}_source")
        assert {:error, %UnknownSource{}} = ingest(ctx, :mac, raw, opts)
        assert_received {:lookup, "portal", "orders"}

        for outcome <- [{:error, :invalid}, {:error, :unavailable}, :raise, :throw] do
          expected = if outcome == {:error, :invalid}, do: UnknownSource, else: KeyUnavailable

          assert {:error, %{__struct__: ^expected}} =
                   with_host_outcome(:source_lookup, outcome, fn ->
                     ingest(ctx, :mac, raw, opts)
                   end)
        end

        assert receipts(ctx, 1) == []
      end

      test "binding refusals and oversized persisted facts stop receipt admission", ctx do
        enroll(ctx, :independent, 1, "portal", "orders")
        raw = Jason.encode!(%{"event_id" => "first"})
        bound = route(:independent, 1, "orders")
        opts = Map.put(request(ctx, raw, bound), :host_context, proof(raw, bound))

        for outcome <- [{:error, :mismatch}, :raise, :throw] do
          assert {:error, %InvalidSignature{}} =
                   with_host_outcome(:binding_assertion, outcome, fn ->
                     ingest(ctx, :independent, raw, opts)
                   end)

          assert_received {:lookup, "portal", "orders"}
        end

        oversized = Jason.encode!(%{"metadata" => String.duplicate("a", 8_160)})
        request = Map.put(request(ctx, oversized, bound), :host_context, proof(oversized, bound))

        assert {:error, %MalformedPayload{}} = ingest(ctx, :independent, oversized, request)
        refute_received {:lookup, _, _}
        assert receipts(ctx, 1) == []
      end

      test "covered facts select a source and malformed verified input never reaches lookup",
           ctx do
        enroll(ctx, :facts, 1, "portal", "orders")
        bound = route(:facts, 1, "orders")
        raw = body("portal", "orders")
        opts = request(ctx, raw, bound)

        # Missing declarations traverse the mixed ledger without treating
        # its outbound notification as an inbound route.
        assert {:error, %UnknownError{}} =
                 ingest(ctx, :receipt_notice, raw, Map.put(opts, :tenant, 1))

        assert {:error, %UnknownSource{}} =
                 ingest(ctx, :facts, raw, Map.delete(opts, :route_binding))

        assert {:error, %MalformedPayload{}} = ingest(ctx, :facts, nil, opts)

        assert {:error, %MalformedPayload{}} =
                 ingest(ctx, :mac, "[]", request(ctx, "[]", route(:mac, 1, "orders")))

        refute_received {:lookup, _, _}

        assert {:error, :protected_admission_required} =
                 Ingress.resolve_source(ctx.ledger, :facts, tenant: 1, scope: %{topic: "orders"})

        assert {:ok, :created, %{status: :processed, verified_facts: facts}} =
                 ingest(ctx, :facts, raw, opts)

        assert facts == %{"portal" => "portal", "type" => "orders"}
      end

      test "pause and re-enrollment serialize with the receipt after the source read", ctx do
        source = enroll(ctx, :mac, 1, "portal", "orders")
        bytes = body("portal", "orders")
        opts = request(ctx, bytes, route(:mac, 1, "orders"))

        assert {:ok, paused} = refuse_racing_ingest(ctx, source, :pause, bytes, opts)
        assert paused.paused
        assert paused.verified_revision == source.verified_revision + 1
        assert {:error, %KeyUnavailable{}} = ingest(ctx, :mac, bytes, opts)
        assert {:ok, unpaused} = InboundSource.unpause(paused, tenant: 1)
        refresh_index_revision(unpaused)

        assert {:ok, renewed} =
                 refuse_racing_ingest(ctx, unpaused, :renew_verified_enrollment, bytes, opts)

        assert renewed.verified_revision == unpaused.verified_revision + 1
        assert {:error, %KeyUnavailable{}} = ingest(ctx, :mac, bytes, opts)
        refresh_index_revision(renewed)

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

        assert {:ok, fence, claimed} = Ingress.claim_delivery(ctx.ledger, row.id, tenant: 1)

        redactor = fn _ -> flunk("redaction ran") end

        assert {:error, :protected_receipt} =
                 Ingress.redact_payload(ctx.ledger, row.id, fence, redactor, tenant: 1)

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

      unquote(member_cases())
      unquote(member_store_cases())
      unquote(member_projection_cases())
      unquote(member_plug_cases())
      unquote(receipt_only_cases())
      unquote(member_worker_cases())
      unquote(member_helpers())
      unquote(member_request_helpers())
      unquote(member_plug_helpers())
      unquote(if postgres?, do: postgres_storage_cases(), else: tenantless_case())

      defp with_host_outcome(slot, outcome, operation) do
        Process.put(slot, outcome)

        try do
          operation.()
        after
          Process.delete(slot)
        end
      end

      defp refuse_racing_ingest(ctx, source, mutation, bytes, opts) do
        id = {__MODULE__, mutation}

        :ok =
          :telemetry.attach(
            id,
            [:ash_hooks, :ingress, :verify],
            &VerifiedRoutingHost.apply_mutation/4,
            {self(), source, mutation}
          )

        try do
          assert {:error, %KeyUnavailable{}} = ingest(ctx, :mac, bytes, opts)
          assert_received {:enrollment_mutated, result}
          assert receipts(ctx, 1) == []
          result
        after
          :telemetry.detach(id)
        end
      end

      defp refresh_index_revision(source) do
        @owner_repo.query!("UPDATE #{@table}_index SET revision = #{source.verified_revision}")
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
          authority: if(name in [:jws, :nested_member], do: "publisher", else: "custody"),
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

      defp reset_fixture_tables! do
        Enum.each(@tables, &@owner_repo.query!("DELETE FROM #{@table}_#{&1}"))
      end

      defp create_tables(prefix, tenant?) do
        on_exit(fn ->
          Enum.each(@tables, &@owner_repo.query!("DROP TABLE IF EXISTS #{prefix}_#{&1}"))
        end)

        create_fixture_tables!(prefix, tenant?)

        unquote(
          if postgres?, do: quote(do: @repo.grant_fixture_access!(@owner_repo, prefix, tenant?))
        )
      end

      defp create_fixture_tables!(prefix, tenant?) do
        {id, json, timestamp} =
          if @layer == AshPostgres.DataLayer,
            do: {"UUID", "JSONB", "TIMESTAMP(6)"},
            else: {"TEXT", "TEXT", "TEXT"}

        tenant_column = if tenant?, do: "INTEGER NOT NULL", else: "INTEGER"

        @owner_repo.query!("""
        CREATE TABLE #{prefix}_ledger (
          id #{id} PRIMARY KEY NOT NULL,
          tenant_id #{tenant_column}, topic TEXT NOT NULL,
          provider TEXT NOT NULL, provider_alias TEXT, external_event_id TEXT NOT NULL,
          external_event_type TEXT, replay_identity TEXT, verified_facts #{json},
          payload #{json} NOT NULL, payload_digest TEXT NOT NULL,
          status TEXT NOT NULL, fencing_token INTEGER NOT NULL, lease_expires_at #{timestamp},
          error_class TEXT, attempts INTEGER NOT NULL,
          inserted_at #{timestamp} NOT NULL, updated_at #{timestamp} NOT NULL
        )
        """)

        @owner_repo.query!("""
        CREATE TABLE #{prefix}_source (
          id #{id} PRIMARY KEY NOT NULL,
          source TEXT NOT NULL, tenant_id #{tenant_column}, topic TEXT NOT NULL,
          provider TEXT NOT NULL, paused BOOLEAN NOT NULL,
          verified_enrollment_id TEXT, verified_authority TEXT, verified_subject_kind TEXT,
          verified_subject_id TEXT, verified_topic TEXT, verified_revision BIGINT NOT NULL
        )
        """)

        @owner_repo.query!("""
        CREATE TABLE #{prefix}_index (
          id #{id} PRIMARY KEY NOT NULL,
          authority TEXT NOT NULL, subject TEXT NOT NULL, topic TEXT NOT NULL, enrollment TEXT NOT NULL,
          revision BIGINT NOT NULL, provider_alias TEXT NOT NULL, tenant_id #{tenant_column}
        )
        """)

        tenant_index = if tenant?, do: "tenant_id, ", else: ""

        for {table, name, fields} <- [
              {"ledger", "unique_ingest", "#{tenant_index}provider, external_event_id, topic"},
              {"source", "unique_source", "#{tenant_index}source, topic"},
              {"source", "unique_verified_enrollment", "verified_enrollment_id"},
              {"index", "unique_subject", "authority, subject, topic"}
            ] do
          @owner_repo.query!(
            "CREATE UNIQUE INDEX #{prefix}_#{table}_#{name}_index ON #{prefix}_#{table} (#{fields})"
          )
        end
      end
    end
  end

  defp member_cases do
    # Run the same admission, contention and recovery cases on both SQL adapters.
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Ingress.BatchResult
      alias AshHooks.Provider.SignedTimestamp
      alias AshHooks.Test.MemberDelivery, as: Members

      describe "verified member admission" do
        setup do
          Process.register(self(), Members)
          :ok
        end

        test "a route-custody member provider exposes no shared signing secret" do
          assert {:error, :no_webhook_secret} =
                   AshHooks.Provider.webhook_signing_secret(Members, nil, nil)
        end

        test "checks independent v3 vectors for the exact method, URI, body and timestamp" do
          body =
            ~s([{"appId":71,"portalId":10,"subscriptionId":2,"eventId":9,"objectId":20,"occurredAt":1700000000000,"subscriptionType":"contact.propertyChange","attemptNumber":0}])

          timestamp = {Members.timestamp_header(), "1700000005000"}
          signature = {Members.signature_header(), "uFLLAwL8rfTwx9WBGF+adxBCiXLs+zD927s+6xEhQ6I="}

          context = %{
            method: "POST",
            request_uri: Members.uri(),
            header_list: [signature, timestamp]
          }

          material = "test-owned-app-vector"

          assert {:ok, %SignedTimestamp{unix_ms: 1_700_000_005_000}} =
                   Members.verify_signature(body, context, material)

          for invalid <- [
                "VAnRLipJOJoj/8x7sTmmrh5QESOdD6H8fzmOoFGx+fA=",
                "lRHcmFOogcelw2Ai7OqaKVP+EfibY8gf3EXPEi3Cuwc="
              ] do
            headers = [{Members.signature_header(), invalid}, timestamp]

            assert {:error, :invalid_signature} =
                     Members.verify_signature(body, %{context | header_list: headers}, material)
          end

          for {bytes, opts} <- [
                {body <> " ", context},
                {body, %{context | method: "GET"}},
                {body, %{context | request_uri: Members.uri() <> "&extra=1"}},
                {body,
                 %{context | header_list: [signature, {elem(timestamp, 0), "1700000005001"}]}},
                {body, %{context | header_list: [signature, signature, timestamp]}}
              ] do
            assert {:error, :invalid_signature} = Members.verify_signature(bytes, opts, material)
          end
        end

        test "deduplicates reordered, regrouped and re-signed members under generated receipt keys",
             ctx do
          first = member(10)
          other_tenant = member(20)
          same_event_id = Map.put(first, "propertyValue", "another value")
          enroll_batch(ctx)

          assert {:ok, %BatchResult{admitted: 3, duplicates: 0}} =
                   batch(ctx, [other_tenant, first, same_event_id])

          assert_received {:batch_lookup, "10"}
          assert_received {:batch_lookup, "20"}
          refute_received {:batch_lookup, _}
          refute_received {:batch_handled, _, _}

          first_rows = receipts(ctx, 1)
          second_rows = receipts(ctx, 2)
          assert length(first_rows) == 2

          assert [
                   %{
                     tenant_id: 2,
                     payload: %{"portalId" => 20},
                     verified_facts: %{"portal" => 20}
                   }
                 ] =
                   second_rows

          for row <- first_rows do
            assert row.tenant_id == 1
            assert row.topic == Members.topic()
            assert row.provider_alias == :member
            assert row.external_event_type == "property_change"
            assert row.payload["portalId"] == 10
            assert row.payload["eventId"] == 9
            assert row.verified_facts == %{"portal" => 10, "subscription" => 2}
            refute Map.has_key?(row.payload, "attemptNumber")
          end

          assert first_rows |> Enum.map(& &1.external_event_id) |> Enum.uniq() |> length() == 2

          retries =
            Enum.map([same_event_id, other_tenant, first], &Map.put(&1, "attemptNumber", 8))

          assert {:ok, %BatchResult{admitted: 0, duplicates: 3, reason: nil}} =
                   batch(ctx, retries)

          [left, right, last] = retries
          assert {:ok, %BatchResult{admitted: 0, duplicates: 1}} = batch(ctx, [last])
          assert {:ok, %BatchResult{admitted: 0, duplicates: 2}} = batch(ctx, [right, left])
          assert Enum.sort(receipts(ctx, 1)) == Enum.sort(first_rows)
          assert receipts(ctx, 2) == second_rows
        end

        test "refuses malformed and oversized signed envelopes before enrollment discovery",
             ctx do
          input = member(10)
          good = Jason.encode!(input)
          enroll_batch(ctx)

          for raw <- [
                "[]",
                "[",
                good,
                "[1]",
                Jason.encode!([input, Map.put(input, "appId", 72)]),
                Jason.encode!([input, Map.put(input, "portalId", 10.0)]),
                ~s([{"extra":1,"extra":2,) <> binary_part(good, 1, byte_size(good) - 1) <> "]",
                ~s([{"extra":9223372036854775808,) <>
                  binary_part(good, 1, byte_size(good) - 1) <> "]",
                "[{\"extra\":9007199254740993.0," <>
                  binary_part(good, 1, byte_size(good) - 1) <> "]",
                Jason.encode!(List.duplicate(input, 4)),
                :binary.copy(" ", 1_048_577)
              ] do
            assert {:error, %MalformedPayload{}} = batch_raw(ctx, raw, batch_request(ctx, raw))
          end

          raw = Jason.encode!([input])
          aged = batch_request(ctx, raw, System.system_time(:millisecond) - 600_000)
          assert {:error, %StaleTimestamp{}} = batch_raw(ctx, raw, aged)

          assert {:error, %InvalidSignature{}} =
                   batch_raw(ctx, raw <> " ", batch_request(ctx, raw))

          refute_received {:batch_lookup, _}
          assert receipts(ctx, 1) == []
          assert receipts(ctx, 2) == []
        end

        test "keeps single and member entry points separate", ctx do
          raw = Jason.encode!([member(10)])
          request = batch_request(ctx, raw)

          assert {:error, %UnknownSource{}} = Ingress.ingest(ctx.ledger, :member, raw, request)
          assert {:error, %UnknownSource{}} = Ingress.ingest_batch(ctx.ledger, :mac, raw, request)

          assert {:error, :protected_admission_required} =
                   Ingress.ingest_delivery(ctx.ledger, %{name: :member, tenant: 1})

          refute_received {:batch_lookup, _}
        end

        test "commits allowed members and keeps absent and out-of-tenant members refused", ctx do
          enroll_batch(ctx)
          allowed = member(10)
          absent = member(30)
          sibling = member(20)
          raw = Jason.encode!([allowed, absent, sibling])
          request = %{batch_request(ctx, raw) | route_binding: route(:member, 1, nil)}

          assert {:ok,
                  %BatchResult{admitted: 1, refused: 2, retryable: 0, reason: :unknown_source}} =
                   batch_raw(ctx, raw, request)

          assert {:ok, %BatchResult{duplicates: 1, refused: 2, reason: :unknown_source}} =
                   batch_raw(ctx, raw, request)

          assert [%{tenant_id: 1}] = receipts(ctx, 1)
          assert [] = receipts(ctx, 2)
        end

        test "keeps the same external ID in separate enrolled scopes of one tenant", ctx do
          creation_topic = "contact.creation"
          enroll_batch(ctx)
          enroll(ctx, :member, 1, "30", creation_topic)

          creation = Map.put(member(30), "subscriptionType", creation_topic)
          assert {:ok, %BatchResult{admitted: 2}} = batch(ctx, [creation, member(10)])

          expected = Enum.sort([creation_topic, Members.topic()])
          assert receipts(ctx, 1) |> Enum.map(& &1.topic) |> Enum.sort() == expected
          assert Enum.all?(receipts(ctx, 1), &(&1.payload["eventId"] == 9))
          assert {:ok, %BatchResult{duplicates: 2}} = batch(ctx, [member(10), creation])
        end

        test "a later source revision change rolls back only its group", ctx do
          enroll(ctx, :member, 1, "10", Members.topic())
          later = enroll(ctx, :member, 2, "20", Members.topic())
          attach_batch_checkpoint(:wait)

          delivery = Task.async(fn -> batch(ctx, [member(20), member(10)]) end)
          assert_receive {:batch_checkpoint, worker}, 4_000

          try do
            assert {:ok, _paused} = InboundSource.pause(later, tenant: 2)
          after
            send(worker, :continue_batch)
          end

          assert {:ok, %BatchResult{admitted: 1, retryable: 1, reason: :dependency_unavailable}} =
                   Task.await(delivery)

          assert [%{status: :received}] = receipts(ctx, 1)
          assert [] = receipts(ctx, 2)
        end

        test "recovers a committed group after process exit between tenant commits", ctx do
          enroll_batch(ctx)
          events = [member(20), member(10)]
          attach_batch_checkpoint(:kill)

          assert {:ok, %BatchResult{admitted: 1, retryable: 1, reason: :dependency_unavailable}} =
                   batch(ctx, events)

          assert_received :batch_checkpoint
          assert [%{tenant_id: 1, status: :received}] = receipts(ctx, 1)
          assert [] = receipts(ctx, 2)

          :telemetry.detach({self(), :kill})
          assert {:ok, %BatchResult{admitted: 1, duplicates: 1, reason: nil}} = batch(ctx, events)
          assert [%{tenant_id: 2, status: :received}] = receipts(ctx, 2)
        end

        test "reaps first-member facts with a fence and retains identity for late re-signing",
             ctx do
          event = member(10)
          enroll_batch(ctx)
          assert {:ok, %BatchResult{admitted: 1}} = batch(ctx, [event])
          assert_received {:batch_lookup, "10"}
          assert [%{id: id, status: :received} = receipt] = receipts(ctx, 1)

          assert {:ok, stale_token, claimed} = Ingress.claim_delivery(ctx.ledger, id, tenant: 1)
          assert {:ok, 0} = Ingress.reap(ctx.ledger, tenant: 1)

          Phase.run(ctx.ledger, 1, fn _ ->
            Ash.update!(
              claimed,
              %{lease_expires_at: DateTime.add(DateTime.utc_now(), -5, :second)},
              action: :expire_test_lease,
              tenant: 1
            )
          end)

          assert {:ok, 1} = Ingress.reap(ctx.ledger, tenant: 1)

          assert_received {:batch_handled, payload,
                           %{verified_facts: %{"portal" => 10}, delivery_id: ^id}}

          assert payload == receipt.payload
          refute_received {:batch_lookup, _}
          refute_received :custody_lookup

          assert {:error, :stale_token} =
                   Ingress.mark_processed(ctx.ledger, id, stale_token, tenant: 1)

          assert [%{status: :processed, fencing_token: token} = terminal] = receipts(ctx, 1)
          assert token > stale_token

          Phase.run(ctx.ledger, 1, fn _ ->
            Ash.update!(terminal, %{time: DateTime.add(DateTime.utc_now(), -86_390, :second)},
              action: :age_test_receipt,
              tenant: 1
            )
          end)

          assert {:ok, 0} =
                   Ingress.prune(ctx.ledger,
                     tenant: 1,
                     older_than: DateTime.add(DateTime.utc_now(), 86_400, :second)
                   )

          raw = Jason.encode!([Map.put(event, "attemptNumber", 9)])

          assert {:ok, %BatchResult{admitted: 0, duplicates: 1}} =
                   batch_raw(ctx, raw, batch_request(ctx, raw))

          assert [%{id: ^id, status: :processed}] = receipts(ctx, 1)
          refute_received {:batch_handled, _, _}
        end

        test "retains a timestamp-free member identity after compaction", ctx do
          enroll(ctx, :retained_member, 1, "10", Members.topic())
          raw = Jason.encode!([member(10)])
          binding = %{route_binding: route(:retained_member, nil, nil)}
          request = Map.put(binding, :headers, [{"x-test-member-mac", signature(ctx, raw)}])

          assert {:ok, %BatchResult{admitted: 1}} =
                   Ingress.ingest_batch(ctx.ledger, :retained_member, raw, request)

          assert [%{replay_identity: :retained}] = receipts(ctx, 1)
          assert {:ok, 1} = Ingress.reap(ctx.ledger, tenant: 1)

          assert {:ok, 1} =
                   Ingress.compact_replay_receipts(ctx.ledger,
                     tenant: 1,
                     older_than: DateTime.add(DateTime.utc_now(), 86_400, :second)
                   )

          assert {:ok, %BatchResult{duplicates: 1}} =
                   Ingress.ingest_batch(ctx.ledger, :retained_member, raw, request)

          assert [%{replay_identity: :compacted, status: :processed}] = receipts(ctx, 1)
          assert {:ok, 0} = Ingress.reap(ctx.ledger, tenant: 1)
        end
      end
    end
  end

  defp member_store_cases do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Ingress.BatchResult
      alias AshHooks.Provider.Scheme
      alias AshHooks.Test.MemberDelivery, as: Members

      describe "member source and receipt store errors" do
        setup do
          Process.register(self(), Members)
          :ok
        end

        test "admits and deduplicates with a writable receipt ID", ctx do
          ctx = writable_member_fixture(ctx)
          enroll_batch(ctx)

          assert AshHooks.Info.writable_id?(ctx.ledger)
          assert Ash.Resource.Info.primary_key(ctx.ledger) == [:id]
          assert {:ok, %BatchResult{admitted: 1, duplicates: 0}} = batch(ctx, [member(10)])
          assert [%{id: id, status: :received}] = receipts(ctx, 1)

          retry = Map.put(member(10), "attemptNumber", 5)
          assert {:ok, %BatchResult{admitted: 0, duplicates: 1}} = batch(ctx, [retry])
          assert [%{id: ^id, status: :received}] = receipts(ctx, 1)
        end

        test "rolls back rejected member writes with generated and writable receipt IDs", ctx do
          writable = writable_member_fixture(ctx)
          enroll_batch(ctx)
          accepted = member(10)
          rejected = Map.put(accepted, "propertyName", "unsupported_event")

          assert {:ok, first_digest} =
                   Scheme.payload_identity(Map.delete(accepted, "attemptNumber"))

          assert {:ok, last_digest} =
                   Scheme.payload_identity(Map.delete(rejected, "attemptNumber"))

          assert first_digest < last_digest

          for fixture <- [ctx, writable] do
            assert {:ok, %BatchResult{admitted: 0, retryable: 2, reason: :dependency_unavailable}} =
                     batch(fixture, [accepted, rejected])

            assert receipts(fixture, 1) == []
          end
        end

        test "stores verified members when an event parser raises and classifies on claim", ctx do
          enroll_batch(ctx)
          failure = Map.put(member(20), "propertyName", "classification_failure")

          assert {:ok, %BatchResult{admitted: 2, retryable: 0, reason: nil}} =
                   batch(ctx, [failure, member(10)])

          assert [%{status: :received}] = receipts(ctx, 1)

          assert [
                   %{
                     id: id,
                     payload: %{"propertyName" => "classification_failure"},
                     external_event_type: nil,
                     status: :received
                   }
                 ] = receipts(ctx, 2)

          assert {:ok, 1} = Ingress.reap(ctx.ledger, tenant: 2)

          assert [
                   %{
                     id: ^id,
                     status: :failed_retryable,
                     error_class: "handler_crashed",
                     attempts: 1
                   }
                 ] = receipts(ctx, 2)

          refute_received {:batch_handled, _, _}
        end

        test "refuses to start member work inside a host transaction", ctx do
          enroll_batch(ctx)

          assert {:error, %KeyUnavailable{}} =
                   Phase.run(ctx.ledger, 1, fn _query -> batch(ctx, [member(10)]) end)

          refute_received {:batch_lookup, _}
          assert receipts(ctx, 1) == []
        end

        test "preserves a dependency failure followed by a missing enrollment", ctx do
          enroll_batch(ctx)
          row = enroll(ctx, :member, 3, "30", Members.topic())
          assert {:ok, _} = InboundSource.pause(row, tenant: 3)

          assert {:ok,
                  %BatchResult{
                    admitted: 1,
                    refused: 1,
                    retryable: 1,
                    reason: :dependency_unavailable
                  }} =
                   batch(ctx, [member(10), member(30), member(40)])
        end

        test "refuses an index entry whose guarded source has disappeared", ctx do
          enroll_batch(ctx)
          @owner_repo.query!("DELETE FROM #{@table}_source")

          assert {:ok, %BatchResult{refused: 1, reason: :unknown_source}} =
                   batch(ctx, [member(10)])

          assert receipts(ctx, 1) == []
        end

        test "keeps a non-unique result from the enrollment index retryable", ctx do
          enroll_batch(ctx)
          enroll(ctx, :member, 2, "10", "contact.creation")

          assert {:ok, %BatchResult{retryable: 1, reason: :dependency_unavailable}} =
                   batch(ctx, [member(10)])

          assert receipts(ctx, 1) == []
        end

        test "keeps a receipt identity read failure retryable", ctx do
          enroll_batch(ctx)
          @owner_repo.query!("ALTER TABLE #{@table}_ledger RENAME TO #{@table}_ledger_offline")

          try do
            assert {:ok, %BatchResult{retryable: 1, reason: :dependency_unavailable}} =
                     batch(ctx, [member(10)])
          after
            @owner_repo.query!("ALTER TABLE #{@table}_ledger_offline RENAME TO #{@table}_ledger")
          end

          assert receipts(ctx, 1) == []
        end
      end
    end
  end

  defp member_projection_cases do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Ingress.BatchResult
      alias AshHooks.Test.MemberDelivery, as: Members

      describe "signed member projection boundary" do
        setup do
          Process.register(self(), Members)
          :ok
        end

        test "retains a binding refusal when a later subject is missing", ctx do
          enroll(ctx, :member, 1, "10", "contact.merge")
          refused = Map.put(member(10), "subscriptionType", "contact.merge")

          assert {:ok, %BatchResult{refused: 2, reason: :malformed_payload}} =
                   batch(ctx, [refused, member(40)])

          assert receipts(ctx, 1) == []
        end

        test "rejects incomplete or invalid projections from a verified nested envelope", ctx do
          enroll(ctx, :nested_member, 1, "10", Members.topic())
          {jwk, signing} = Receiver.key("current")
          delivery = Task.async(fn -> nested_member(ctx, signing, nil, [member(10)]) end)
          reply_to_key_request(jwk)
          assert {:ok, %BatchResult{admitted: 1}} = Task.await(delivery)
          assert_received {:batch_lookup, "10"}

          for scenario <- ~w(raised thrown incomplete duplicate wrong_kind oversized_facts) do
            assert {:error, %MalformedPayload{}} =
                     nested_member(ctx, signing, scenario, [member(10), member(20)])
          end

          refute_received {:batch_lookup, _}

          assert {:ok, %BatchResult{refused: 1, reason: :unknown_source}} =
                   nested_member(ctx, signing, "topicless", [member(10)])

          assert [%{status: :received}] = receipts(ctx, 1)
        end
      end

      defp nested_member(ctx, signing, scenario, members) do
        signed =
          token(
            signing,
            Map.merge(claims(), %{"events" => members, "projection_case" => scenario})
          )

        Ingress.ingest_batch(ctx.ledger, :nested_member, signed, %{
          route_binding: route(:nested_member, nil, nil)
        })
      end
    end
  end

  defp member_worker_cases do
    quote do
      alias AshHooks.Inbound.MemberDelivery, as: MemberWorker

      describe "verified member worker" do
        test "a failed receipt lookup in the worker leaves admission retryable", ctx do
          caller = self()

          request =
            Task.async(fn ->
              deadline = System.monotonic_time(:millisecond) + 5_000

              MemberWorker.run([ctx.ledger], deadline, fn _progress ->
                send(caller, {:receipt_worker, self()})

                receive do
                  :read_receipt ->
                    Phase.run(ctx.ledger, 1, fn ->
                      Ash.get!(ctx.ledger, Ash.UUID.generate(), tenant: 1, authorize?: false)
                    end)
                end
              end)
            end)

          assert_receive {:receipt_worker, worker}
          monitor = Process.monitor(worker)
          send(worker, :read_receipt)
          assert {:error, %KeyUnavailable{}} = Task.await(request)
          assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
        end

        test "a member worker stops when its caller exits", ctx do
          test_pid = self()
          deadline = System.monotonic_time(:millisecond) + 5_000

          caller =
            spawn(fn ->
              MemberWorker.run([ctx.ledger], deadline, fn _progress ->
                send(test_pid, {:member_worker, self()})
                Process.sleep(:infinity)
              end)
            end)

          assert_receive {:member_worker, worker}
          worker_ref = Process.monitor(worker)

          # The guard sends the kill from a different process. Confirm our monitor first.
          assert {:monitored_by, monitors} = Process.info(worker, :monitored_by)
          assert test_pid in monitors

          Process.exit(caller, :kill)
          assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}
        end
      end
    end
  end

  defp member_plug_cases do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Test.MemberDelivery, as: Members

      describe "verified member Plug admission" do
        setup do
          Process.register(self(), Members)
          :ok
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "returns a bounded Plug 503 on a real store timeout and 200 after durable retry",
             ctx do
          enroll_batch(ctx)
          raw = Jason.encode!([member(20), member(10)])
          attach_batch_checkpoint(:wait)
          started = System.monotonic_time(:millisecond)
          http = Task.async(fn -> post_batch(ctx, raw) end)
          assert_receive {:batch_checkpoint, worker}, 4_000

          owner = self()
          holder = Task.async(fn -> hold_batch_store(ctx, owner) end)
          assert_receive :batch_store_locked, 4_000
          send(worker, :continue_batch)

          try do
            conn = Task.await(http, 5_000)
            assert System.monotonic_time(:millisecond) - started < 5_000
            assert conn.status == 503

            assert Plug.Conn.get_resp_header(conn, "webhook-error-code") == [
                     "dependency_unavailable"
                   ]

            assert Plug.Conn.get_resp_header(conn, "retry-after") == ["60"]
            assert Plug.Conn.get_resp_header(conn, "request-id") == ["req_batch"]
          after
            send(holder.pid, :release_batch_store)
            Task.await(holder)
            :telemetry.detach({self(), :wait})
          end

          assert [%{status: :received}] = receipts(ctx, 1)
          assert [] = receipts(ctx, 2)

          response = post_batch(ctx, raw)
          assert response.status == 200
          assert response.resp_body == "accepted"
          assert Plug.Conn.get_resp_header(response, "request-id") == ["req_batch"]
          assert [%{status: :received}] = receipts(ctx, 2)

          assert {:ok, %{results: %{1 => {:ok, 1}, 2 => {:ok, 1}}, total: 2}} =
                   AshHooks.reap_all(ctx.ledger, tenants: [1, 2])
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "Plug preserves permanent partial refusal and declines malformed envelopes", ctx do
          enroll_batch(ctx)
          response = post_batch(ctx, Jason.encode!([member(10), member(30)]))
          assert response.status == 404
          assert Plug.Conn.get_resp_header(response, "webhook-error-code") == ["unknown_source"]
          assert [%{status: :received}] = receipts(ctx, 1)

          assert post_batch(ctx, Jason.encode!(List.duplicate(member(10), 4))).status == 400
          assert post_batch(ctx, :binary.copy(" ", 1_048_577)).status == 413
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "Plug reports a timestamp that expires between committed source groups", ctx do
          enroll(ctx, :short_member, 1, "10", Members.topic(), :member)
          enroll(ctx, :short_member, 2, "20", Members.topic(), :member)
          raw = Jason.encode!([member(20), member(10)])
          attach_batch_checkpoint(:wait)
          timestamp = System.system_time(:millisecond)

          http =
            Task.async(fn -> post_batch(ctx, raw, source: :short_member, time: timestamp) end)

          assert_receive {:batch_checkpoint, worker}, 4_000
          Process.sleep(max(0, timestamp + 2_100 - System.system_time(:millisecond)))
          send(worker, :continue_batch)

          response = Task.await(http)
          assert response.status == 400
          assert Plug.Conn.get_resp_header(response, "webhook-error-code") == ["stale_timestamp"]
          assert [%{status: :received}] = receipts(ctx, 1)
          assert receipts(ctx, 2) == []
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "Plug refuses a member method outside the route allowlist", ctx do
          response = post_batch(ctx, Jason.encode!([member(10)]), method: "GET")
          assert response.status == 405
          assert Plug.Conn.get_resp_header(response, "allow") == ["POST"]
          refute_received {:batch_lookup, _}
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "Plug returns a dependency refusal when admission time expires before body read",
             ctx do
          response = post_batch(ctx, Jason.encode!([member(10)]), resolver: :slow_plug_route)
          assert response.status == 503

          assert Plug.Conn.get_resp_header(response, "webhook-error-code") == [
                   "dependency_unavailable"
                 ]

          assert Plug.Conn.get_resp_header(response, "retry-after") == ["60"]
          refute_received {:batch_lookup, _}
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "Plug applies the remote profile body bound on a nested member route", ctx do
          enroll(ctx, :nested_member, 1, "10", Members.topic())
          {jwk, signing} = Receiver.key("current")
          signed = token(signing, Map.put(claims(), "events", [member(10)]))
          opts = [source: :nested_member, headers: []]
          http = Task.async(fn -> post_batch(ctx, signed, opts) end)
          reply_to_key_request(jwk)

          assert Task.await(http).status == 200
          assert post_batch(ctx, :binary.copy(" ", 1_048_577), opts).status == 413
          assert [%{status: :received}] = receipts(ctx, 1)
        end
      end
    end
  end

  defp receipt_only_cases do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      describe "receipt-only ingress" do
        setup do
          Process.register(self(), AshHooks.Test.MemberDelivery)
          :ok
        end

        test "refuses single handling inside a transaction that can roll back the receipt", ctx do
          Process.put(:receipt_signing_material, ctx.material)
          raw = Jason.encode!(%{"id" => "same", "type" => "orders", "receipt_test" => "body"})

          options = %{
            headers: [{"x-signature", signature(ctx, raw)}],
            tenant: 1,
            scope: %{topic: "orders"}
          }

          assert {:error, :caller_rollback} =
                   Phase.run(ctx.ledger, 1, fn ->
                     result = ingest(ctx, :receipt_single, raw, options)
                     send(self(), {:ingress_result, result})
                     Phase.rollback(ctx.ledger, :caller_rollback)
                   end)

          assert_received {:ingress_result, {:error, %KeyUnavailable{}}}
          refute_received {:receipt_handled, _, _}
          assert receipts(ctx, 1) == []
        end

        test "single retries use the signed request; different bytes and reaping cannot drive it",
             ctx do
          Process.put(:receipt_signing_material, ctx.material)
          payload = %{"id" => "same", "type" => "orders", "receipt_test" => "event body"}
          raw = Jason.encode!(payload)

          request = fn bytes ->
            ingest(ctx, :receipt_single, bytes, %{
              headers: [{"x-signature", signature(ctx, bytes)}],
              tenant: 1,
              scope: %{topic: "orders"}
            })
          end

          Process.put(:receipt_result, {:error, :retry, payload["receipt_test"]})

          assert {:ok, :created, %{status: :failed_retryable, payload: %{}} = row} =
                   request.(raw)

          assert row.payload == %{}
          assert row.error_class == "handler_retry"
          assert row.payload_digest == Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
          assert_received {:receipt_handled, :orders, ^payload}
          assert [^row] = receipts(ctx, 1)

          assert {:ok, 0} = Ingress.reap(ctx.ledger, tenant: 1)

          changed = Jason.encode!(%{payload | "receipt_test" => "different content"})
          assert {:ok, :duplicate, ^row} = request.(changed)
          refute_received {:receipt_handled, _, _}

          Process.delete(:receipt_result)
          assert {:ok, :duplicate, %{status: :processed, attempts: 2}} = request.(raw)
          assert_received {:receipt_handled, :orders, ^payload}

          Process.put(:receipt_result, {:error, :permanent, payload})

          assert {:ok, :created, %{status: :failed_permanent, error_class: "handler_permanent"}} =
                   request.(Jason.encode!(%{payload | "id" => "another"}))
        end

        test "a processed single stays terminal on identical redelivery", ctx do
          Process.put(:receipt_signing_material, ctx.material)
          payload = %{"id" => "same", "type" => "orders", "receipt_test" => "event body"}
          raw = Jason.encode!(payload)

          options = %{
            headers: [{"x-signature", signature(ctx, raw)}],
            tenant: 1,
            scope: %{topic: "orders"}
          }

          assert {:ok, :created, %{id: id, status: :processed, attempts: 1}} =
                   ingest(ctx, :receipt_single, raw, options)

          assert_received {:receipt_handled, :orders, ^payload}

          assert {:ok, :duplicate, %{id: ^id, status: :processed, attempts: 1}} =
                   ingest(ctx, :receipt_single, raw, options)

          refute_received {:receipt_handled, _, _}
        end

        test "receipt-only redaction fences and omits payload retained before cutover", ctx do
          Process.put(:receipt_signing_material, ctx.material)
          Process.put(:receipt_result, {:error, :retry, :transient})
          raw = Jason.encode!(%{"id" => "same", "type" => "orders", "receipt_test" => "body"})

          assert {:ok, :created, row} =
                   ingest(ctx, :receipt_single, raw, %{
                     headers: [{"x-signature", signature(ctx, raw)}],
                     tenant: 1,
                     scope: %{topic: "orders"}
                   })

          @owner_repo.query!("""
          UPDATE #{@table}_ledger
          SET payload = '{"confirmation_reference":"retained"}',
              verified_facts = '{"topic":"orders"}'
          """)

          assert {:ok, token, claimed} = Ingress.claim_delivery(ctx.ledger, row.id, tenant: 1)
          redactor = fn _ -> flunk("receipt-only redaction must skip the callback") end

          assert {:ok, %{id: id, payload: payload, verified_facts: nil}} =
                   Ingress.redact_payload(ctx.ledger, row.id, token, redactor, tenant: 1)

          assert id == row.id
          assert payload == %{}
          assert [%{payload: %{"confirmation_reference" => "retained"}}] = receipts(ctx, 1)
          expire_receipt_only_lease(ctx, claimed)

          assert {:error, :stale_token} =
                   Ingress.redact_payload(ctx.ledger, row.id, token, redactor, tenant: 1)
        end

        test "durable receipt-only singles retain identity through redelivery", ctx do
          enroll(ctx, :receipt_durable, 1, "portal", "orders", :facts)
          binding = route(:receipt_durable, 1, "orders")
          payload = %{"portal" => "portal", "type" => "orders", "receipt_test" => "event body"}
          raw = Jason.encode!(payload)
          Process.put(:receipt_result, {:error, :retry, :transient})

          assert {:ok, :created, %{status: :failed_retryable} = row} =
                   ingest(ctx, :receipt_durable, raw, request(ctx, raw, binding))

          assert row.payload == %{}
          assert is_nil(row.verified_facts)
          assert row.replay_identity == :retained
          assert_received {:receipt_handled, :orders, ^payload}

          Process.delete(:receipt_result)

          assert {:ok, :duplicate, %{status: :processed}} =
                   ingest(ctx, :receipt_durable, raw, request(ctx, raw, binding))

          assert_received {:receipt_handled, :orders, ^payload}
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "acknowledges members after handling and re-signs a retry without retaining facts",
             ctx do
          enroll(ctx, :receipt_members, 1, "10", Members.topic(), :member)
          first = member(10)
          second = %{first | "eventId" => 10, "propertyName" => "receipt_test"}
          raw = Jason.encode!([first, second])
          options = [source: :receipt_members]

          http = Task.async(fn -> post_batch(ctx, raw, options) end)
          assert_receive {:receipt_member, worker, payload, context}, 4_000
          assert payload == Map.delete(second, "attemptNumber")
          assert context.verified_facts == %{"portal" => 10, "subscription" => 2}
          assert [_, _] = stored = receipts(ctx, 1)
          assert Enum.all?(stored, &(&1.payload == %{} and is_nil(&1.verified_facts)))
          send(worker, {:receipt_result, {:error, :retry, payload}})

          assert Task.await(http).status == 503
          statuses = Enum.map(receipts(ctx, 1), & &1.status)
          assert Enum.sort(statuses) == [:failed_retryable, :processed]
          assert_receive {:batch_handled, handled, _context}
          assert handled == Map.delete(first, "attemptNumber")

          retry = Enum.map([second, first], &Map.put(&1, "attemptNumber", 2))
          http = Task.async(fn -> post_batch(ctx, Jason.encode!(retry), options) end)
          assert_receive {:receipt_member, worker, ^payload, _context}, 4_000
          send(worker, {:receipt_result, {:ok, nil}})
          assert Task.await(http).status == 200
          assert Enum.all?(receipts(ctx, 1), &(&1.status == :processed))
          refute_received {:batch_handled, _, _}
        end

        @tag skip: @layer != AshPostgres.DataLayer
        test "handles a committed receipt-only group before a later group times out", ctx do
          enroll(ctx, :receipt_members, 1, "10", Members.topic(), :member)
          enroll(ctx, :receipt_members, 2, "20", Members.topic(), :member)

          owner = self()

          holder =
            Task.async(fn ->
              @owner_repo.transaction(fn ->
                @owner_repo.query!(
                  "SELECT id FROM #{@table}_source WHERE tenant_id = 2 FOR UPDATE"
                )

                send(owner, :second_enrollment_locked)

                receive do
                  :release_second_enrollment -> :ok
                end
              end)
            end)

          try do
            assert_receive :second_enrollment_locked, 4_000
            raw = Jason.encode!([member(20), member(10)])

            request = %{
              batch_request(ctx, raw)
              | route_binding: route(:receipt_members, nil, nil)
            }

            assert {:ok, %BatchResult{admitted: 1, retryable: 1}} =
                     Ingress.ingest_batch(ctx.ledger, :receipt_members, raw, request)

            assert_received {:batch_handled, %{"portalId" => 10}, _}
            assert [%{status: :processed, attempts: 1}] = receipts(ctx, 1)
            assert [] = receipts(ctx, 2)
          after
            send(holder.pid, :release_second_enrollment)
            assert {:ok, :ok} = Task.await(holder)
          end
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "a member interrupted after claim needs a fresh request after the lease expires",
             ctx do
          enroll(ctx, :receipt_members, 1, "10", Members.topic(), :member)
          member = %{member(10) | "propertyName" => "receipt_test"}
          options = [source: :receipt_members]

          http = Task.async(fn -> post_batch(ctx, Jason.encode!([member]), options) end)
          assert_receive {:receipt_member, worker, payload, _context}, 4_000
          worker_ref = Process.monitor(worker)
          assert Task.await(http, 5_000).status == 503
          assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}

          assert [%{status: :claimed, attempts: 1} = row] = receipts(ctx, 1)
          redactor = fn _ -> flunk("receipt-only redaction must skip the callback") end

          assert {:ok, ^row} =
                   Ingress.redact_payload(ctx.ledger, row.id, row.fencing_token, redactor,
                     tenant: 1
                   )

          assert post_batch(ctx, Jason.encode!([member]), options).status == 503
          refute_received {:receipt_member, _, _, _}
          expire_receipt_only_lease(ctx, row)
          assert {:ok, 0} = Ingress.reap(ctx.ledger, tenant: 1)

          retry = [%{member | "attemptNumber" => 1}]
          http = Task.async(fn -> post_batch(ctx, Jason.encode!(retry), options) end)
          assert_receive {:receipt_member, worker, ^payload, _}, 4_000
          send(worker, {:receipt_result, {:ok, nil}})
          assert Task.await(http).status == 200

          assert [%{status: :processed, attempts: 2}] = receipts(ctx, 1)
        end

        test "alias adoption skips a receipt-only delivery stranded before claim", ctx do
          enroll(ctx, :receipt_members, 1, "10", Members.topic(), :member)
          raw = Jason.encode!([member(10)])
          request = %{batch_request(ctx, raw) | route_binding: route(:receipt_members, nil, nil)}
          attach_batch_checkpoint(:kill)

          assert {:ok, %BatchResult{admitted: 1, retryable: 1}} =
                   Ingress.ingest_batch(ctx.ledger, :receipt_members, raw, request)

          @owner_repo.query!("UPDATE #{@table}_ledger SET provider_alias = NULL")
          assert [%{status: :received, provider_alias: nil} = row] = receipts(ctx, 1)

          assert {:ok, %{driven: 0, remaining: 0}} =
                   InboundSource.adopt_provider_alias(ctx.source, :receipt_members, :member,
                     tenant: 1
                   )

          assert [^row] = receipts(ctx, 1)
          refute_received {:batch_handled, _, _}

          :telemetry.detach({self(), :kill})

          assert {:ok, %BatchResult{duplicates: 1, reason: nil}} =
                   Ingress.ingest_batch(ctx.ledger, :receipt_members, raw, request)

          assert [%{status: :processed, provider_alias: :member}] = receipts(ctx, 1)
        end

        @tag skip: System.get_env("ASH_HOOKS_NO_OPTIONAL") == "1"
        test "a single receipt cannot be acknowledged by a custom response while retryable",
             ctx do
          Process.put(:receipt_signing_material, ctx.material)
          Process.put(:receipt_result, {:error, :retry, :transient})

          raw = Jason.encode!(%{"id" => "same", "type" => "orders", "receipt_test" => "value"})
          binding = %{source: :receipt_single, tenant: 1, scope: %{topic: "orders"}}

          options = [
            resource: ctx.ledger,
            resolve: {VerifiedRoutingHost, :plug_route, [binding]}
          ]

          post = fn options ->
            Plug.Test.conn("POST", "/webhook", raw)
            |> Plug.Conn.put_req_header("x-signature", signature(ctx, raw))
            |> AshHooks.Plug.call(AshHooks.Plug.init(options))
          end

          assert post.(options).status == 500
          custom = Keyword.put(options, :respond, {VerifiedRoutingHost, :receipt_response, []})
          assert post.(custom).status == 503

          Process.delete(:receipt_result)
          assert post.(custom).status == 200
        end

        defp expire_receipt_only_lease(ctx, row) do
          Phase.run(ctx.ledger, 1, fn _ ->
            Ash.update!(row, %{lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)},
              action: :expire_test_lease,
              tenant: 1,
              authorize?: false
            )
          end)
        end
      end
    end
  end

  defp member_helpers do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Test.MemberDelivery, as: Members

      defp writable_member_fixture(ctx) do
        ledger = Module.concat(__MODULE__, WritableLedger)
        source = Module.concat(__MODULE__, WritableSource)
        index = Module.concat(__MODULE__, WritableIndex)
        on_exit(fn -> Enum.each([ledger, source, index], &RemoteKeyResources.drop/1) end)

        options = Map.delete(ctx.fixture_options, :ledger_attributes)
        VerifiedSourceResources.compile(ledger, source, index, options)
        %{ctx | ledger: ledger, source: source, index: index}
      end

      defp attach_batch_checkpoint(mode) do
        id = {self(), mode}

        :ok =
          :telemetry.attach(id, [:ash_hooks, :ingress, :batch_group], &Members.checkpoint/4, id)

        on_exit(fn -> :telemetry.detach(id) end)
      end

      defp hold_batch_store(ctx, owner) do
        Phase.run(ctx.ledger, 2, fn _query ->
          if @layer == AshPostgres.DataLayer do
            @repo.query!("LOCK TABLE #{@table}_ledger IN ACCESS EXCLUSIVE MODE")
          end

          send(owner, :batch_store_locked)

          receive do
            :release_batch_store -> :ok
          end
        end)
      end
    end
  end

  defp member_request_helpers do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Test.MemberDelivery, as: Members

      defp enroll_batch(ctx) do
        enroll(ctx, :member, 1, "10", Members.topic())
        enroll(ctx, :member, 2, "20", Members.topic())
      end

      defp member(portal) do
        %{
          "portalId" => portal,
          "appId" => 71,
          "subscriptionId" => 2,
          "eventId" => 9,
          "occurredAt" => 1_700_000_000_000,
          "objectId" => 20,
          "subscriptionType" => Members.topic(),
          "attemptNumber" => 0,
          "propertyName" => "email",
          "propertyValue" => nil
        }
      end

      defp batch(ctx, members) do
        raw = Jason.encode!(members)
        batch_raw(ctx, raw, batch_request(ctx, raw))
      end

      defp batch_raw(ctx, raw, request),
        do: Ingress.ingest_batch(ctx.ledger, :member, raw, request)

      defp batch_request(ctx, raw, time \\ System.system_time(:millisecond)) do
        %{
          route_binding: route(:member, nil, nil),
          method: "POST",
          request_uri: Members.uri(),
          headers: Members.headers(ctx.material, raw, time)
        }
      end
    end
  end

  defp member_plug_helpers do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      alias AshHooks.Test.MemberDelivery, as: Members

      defp post_batch(ctx, raw, opts \\ []) do
        source = opts[:source] || :member
        request = batch_request(ctx, raw, opts[:time] || System.system_time(:millisecond))
        binding = %{source: source, route_binding: route(source, nil, nil)}

        options =
          AshHooks.Plug.init(
            resource: ctx.ledger,
            request_uri: "https://hooks.example.test",
            resolve: {VerifiedRoutingHost, opts[:resolver] || :plug_route, [binding]}
          )

        conn =
          Plug.Test.conn(opts[:method] || "POST", Members.uri(), raw)
          |> Plug.Conn.put_resp_header("request-id", "req_batch")

        conn =
          Enum.reduce(Keyword.get(opts, :headers, request.headers), conn, fn {name, value},
                                                                             conn ->
            Plug.Conn.put_req_header(conn, name, value)
          end)

        AshHooks.Plug.call(conn, options)
      end
    end
  end

  defp tenantless_case do
    quote do
      test "a tenantless ledger accepts a tenantless enrollment and refuses a tenant route",
           ctx do
        ledger = Module.concat(__MODULE__, TenantlessLedger)
        source = Module.concat(__MODULE__, TenantlessSource)
        index = Module.concat(__MODULE__, TenantlessIndex)
        prefix = @table <> "_tenantless"
        create_tables(prefix, false)

        on_exit(fn -> Enum.each([ledger, source, index], &RemoteKeyResources.drop/1) end)

        VerifiedSourceResources.compile(ledger, source, index, %{
          layer: @layer,
          repo: @repo,
          table: prefix,
          custodian: @custodian,
          origin: ctx.receiver.origin,
          tenant?: false
        })

        ctx = %{ctx | ledger: ledger, source: source, index: index}
        enroll(ctx, :mac, nil, "portal", "orders")
        raw = body("portal", "orders")
        route = route(:mac, nil, "orders")

        assert {:error, %UnknownSource{}} =
                 ingest(ctx, :mac, raw, request(ctx, raw, %{route | tenant: 1}))

        assert receipts(ctx, nil) == []

        assert {:ok, :created, %{status: :processed}} =
                 ingest(ctx, :mac, raw, request(ctx, raw, route))
      end
    end
  end

  defp postgres_storage_cases do
    quote do
      alias AshHooks.Errors.Unknown.ReplayStoreUnavailable
      alias AshHooks.InboundSource.VerifiedEnrollment
      alias AshHooks.Info
      alias AshHooks.TestPostgres.{Repo, RuntimeRole}

      test "the fixture reset clears enrollments and receipts for every tenant", ctx do
        for tenant <- [1, 2] do
          subject = "portal-#{tenant}"
          raw = body(subject, "orders")
          route = route(:mac, tenant, "orders")
          enroll(ctx, :mac, tenant, subject, "orders")

          assert {:ok, :created, %{status: :processed}} =
                   ingest(ctx, :mac, raw, request(ctx, raw, route))

          assert [%{status: :processed}] = receipts(ctx, tenant)
        end

        assert [_, false, false, false] =
                 Phase.run(ctx.ledger, 1, fn _ -> RuntimeRole.identity(@repo) end)

        reset_fixture_tables!()

        assert receipts(ctx, 1) == []
        assert receipts(ctx, 2) == []
        assert %{verified_revision: 1} = enroll(ctx, :mac, 1, "portal-1", "orders")
      end

      test "the enrollment boundary rejects split repositories and contains real database exceptions",
           ctx do
        row = enroll(ctx, :mac, 1, "portal", "orders")
        route = route(:mac, 1, "orders")
        evidence = proof(body("portal", "orders"), route)
        assert {:ok, ref} = VerifiedRoutingHost.resolve(evidence.subject, route, ctx.index)
        inbound = Info.inbound(ctx.ledger, :mac)
        assert {:ok, %{id: id}} = VerifiedEnrollment.read(ctx.ledger, inbound, ref, evidence, nil)
        assert id == row.id

        for repo <- [Repo, :missing_relation] do
          with_host_outcome({@repo, ctx.source}, repo, fn ->
            assert_enrollment_unavailable(ctx, inbound, ref, evidence, row)
          end)
        end

        assert receipts(ctx, 1) == []
      end

      test "a real receipt store failure preserves the retryable replay-store error", ctx do
        enroll(ctx, :mac, 1, "portal", "orders")
        raw = body("portal", "orders")
        opts = request(ctx, raw, route(:mac, 1, "orders"))
        @owner_repo.query!("ALTER TABLE #{@table}_ledger RENAME TO #{@table}_ledger_offline")

        try do
          assert {:error, %ReplayStoreUnavailable{}} = ingest(ctx, :mac, raw, opts)
        after
          @owner_repo.query!("ALTER TABLE #{@table}_ledger_offline RENAME TO #{@table}_ledger")
        end

        assert receipts(ctx, 1) == []
        assert {:ok, :created, %{status: :processed}} = ingest(ctx, :mac, raw, opts)
      end

      defp assert_enrollment_unavailable(ctx, inbound, ref, evidence, row) do
        assert {:error, %KeyUnavailable{}} =
                 VerifiedEnrollment.read(ctx.ledger, inbound, ref, evidence, nil)

        refuse = &refuse_receipt_transaction/0

        assert {:error, %KeyUnavailable{}} =
                 VerifiedEnrollment.persist(ctx.ledger, row, 1, nil, refuse)
      end

      defp refuse_receipt_transaction,
        do: flunk("receipt transaction entered without a shared repository")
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
    owner_repo: AshHooks.TestPostgres.AdminRepo,
    custodian: AshHooks.TestPostgres.Custodian,
    table: "pg_verified_source"
end

defmodule AshHooks.VerifiedSourceDslTest do
  use ExUnit.Case, async: false

  alias AshHooks.Info

  alias AshHooks.Test.{
    Custodian,
    Dsl,
    MemberDelivery,
    RegistryOtherRepo,
    RegistryRepo,
    RemoteKeyResources,
    VerifiedMac,
    VerifiedRoutingHost,
    VerifiedSourceResources
  }

  alias Spark.Error.DslError

  defmodule LegacyCoverage do
    use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]
    @impl true
    def verification_coverage, do: :body_only_mac

    @impl true
    defdelegate verified_members(payload, facts, route), to: MemberDelivery
  end

  defmodule MethodCoverage do
    use AshHooks.Provider,
      verify: [
        algorithm: :hmac_sha256,
        signature: {:header, "x-signature"},
        signed_input: [:method]
      ]

    @impl true
    def verification_coverage, do: {:body, :portal, "portal", "type"}
  end

  defmodule GeneratedJws do
    use AshHooks.Provider,
      verify: [
        algorithm: :ed25519,
        signature: :jws_body,
        signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 0}
      ]

    @impl true
    def verification_coverage, do: {:body, :portal, "portal", "type"}
  end

  @base %{layer: AshSqlite.DataLayer, repo: RegistryRepo, table: "verified_refusal"}
  @custody {:custody, {VerifiedRoutingHost, :keys, [Custodian]}}
  @installation {:installation, Custodian, {:sender_hmac, :sha256}}
  @tenant {:tenant, Custodian, {:sender_hmac, :sha256}}
  @remote {:remote, :publisher}
  @signed {:signed_timestamp, 30, 10, 40}

  test "verified declarations require exclusive key modes, an allowed pinned alias and the same repository" do
    {ledger, source} = compile_pair()

    cases = [
      {[resolution: :route], "route-authority custody requires verified source resolution"},
      {[source_alias: :unknown], "requires a provider and its pinned source_alias"},
      {[keys: :local], "requires route-authority custody or a remote profile"},
      {[authority: nil], "requires a declared installation or prebound tenant custody_authority"}
    ]

    for {options, message} <- cases do
      assert_refusal(ledger, @base, declaration(source, options), message)
    end

    for options <- [%{@base | repo: RegistryOtherRepo}, Map.put(@base, :tenant?, false)] do
      assert_refusal(
        ledger,
        options,
        declaration(source, []),
        "require the same transactional repository"
      )
    end
  end

  test "legacy and generated method-only coverage cannot route by an unsigned body" do
    for provider <- [LegacyCoverage, MethodCoverage] do
      {ledger, source} = compile_pair(%{@base | table: "coverage"}, providers: [mac: provider])

      assert_refusal(
        ledger,
        @base,
        declaration(source, provider: provider),
        "requires declared source and topic coverage"
      )
    end
  end

  test "generated JWS coverage is accepted with its remote profile and refuses custody options" do
    {ledger, source} = compile_pair(@base, providers: [mac: GeneratedJws])
    route = [provider: GeneratedJws, keys: @remote, replay: @signed]

    assert_refusal(
      ledger,
      @base,
      declaration(source, route),
      "remote verification refuses custody_authority"
    )

    config = declaration(source, Keyword.put(route, :authority, nil))

    assert Dsl.errors(fn -> VerifiedSourceResources.compile_ledger(ledger, @base, config) end) ==
             []

    assert %{verification_keys: @remote} = Info.inbound(ledger, :verified)
  end

  test "member delivery rejects a provider with non-member coverage" do
    {ledger, source} = compile_pair(@base, providers: [mac: LegacyCoverage])
    options = [provider: LegacyCoverage, delivery: {:members, 3}, event_context: :verified_facts]

    assert_refusal(
      ledger,
      @base,
      declaration(source, options),
      "member delivery requires covered members"
    )
  end

  test "signed member retention covers the declared retry horizon and clock allowance" do
    {ledger, source} = compile_pair(@base, providers: [mac: MemberDelivery])

    options = [
      provider: MemberDelivery,
      delivery: {:members, 3},
      event_context: :verified_facts,
      replay: {:signed_timestamp, 300, 10, 86_409}
    ]

    assert_refusal(
      ledger,
      @base,
      declaration(source, options),
      "member receipt retention must cover the provider retry horizon plus the clock allowance"
    )
  end

  test "tenant custody requires an attribute-tenant ledger at compile time" do
    options = Map.put(@base, :tenant?, false)
    {ledger, source} = compile_pair(options)

    assert_refusal(
      ledger,
      options,
      declaration(source, authority: @tenant),
      "requires a declared installation or prebound tenant custody_authority"
    )
  end

  test "a verified enrollment cannot also manage per-source remote keys" do
    {ledger, source} = base_modules()
    VerifiedSourceResources.compile_ledger(ledger, @base, nil)
    options = Map.put(@base, :source_settings, quote(do: remote_verification(:on)))

    errors = Dsl.errors(fn -> VerifiedSourceResources.compile_source(source, ledger, options) end)
    assert_dsl_error(errors, source, "verified_enrollment and remote_verification are exclusive")
  end

  test "a host cannot make the enrolled pause field directly writable" do
    {ledger, source} = base_modules()
    VerifiedSourceResources.compile_ledger(ledger, @base, nil)

    attributes =
      quote do
        attributes do
          attribute :paused, :boolean, writable?: true, allow_nil?: false, default: false
        end
      end

    assert_raise DslError, ~r/verified enrollment attributes are writable only/, fn ->
      VerifiedSourceResources.compile_source(
        source,
        ledger,
        Map.put(@base, :source_attributes, attributes)
      )
    end
  end

  defp compile_pair(options \\ @base, source_options \\ []) do
    {ledger, source} = base_modules()
    VerifiedSourceResources.compile_ledger(ledger, options, nil)

    VerifiedSourceResources.compile_source(
      source,
      ledger,
      Map.merge(options, Map.new(source_options))
    )

    RemoteKeyResources.drop(ledger)
    {ledger, source}
  end

  defp base_modules do
    suffix = Integer.to_string(System.unique_integer([:positive]))
    ledger = Module.concat(__MODULE__, "Ledger" <> suffix)
    source = Module.concat(__MODULE__, "Source" <> suffix)
    on_exit(fn -> Enum.each([ledger, source], &RemoteKeyResources.drop/1) end)
    {ledger, source}
  end

  defp assert_refusal(ledger, options, declaration, expected) do
    errors =
      Dsl.errors(fn -> VerifiedSourceResources.compile_ledger(ledger, options, declaration) end)

    assert_dsl_error(errors, ledger, expected)
    RemoteKeyResources.drop(ledger)
  end

  defp assert_dsl_error(errors, module, expected) do
    assert [{^module, errors}] = errors
    assert Enum.any?(errors, fn %DslError{message: message} -> message =~ expected end)
  end

  defp declaration(source, opts) do
    provider = Keyword.get(opts, :provider, VerifiedMac)

    resolution =
      Keyword.get(opts, :resolution, {:verified, {VerifiedRoutingHost, :resolve, [__MODULE__]}})

    keys = Keyword.get(opts, :keys, @custody)
    authority = Keyword.get(opts, :authority, @installation)

    quote do
      webhooks do
        remote_key_profile :publisher do
          url "https://example.org/keys"
          issuer "publisher"
          audience "deployment"
          authority "publisher"
          trust_revision 1
          algorithms [:ed25519]
        end

        inbound :verified do
          provider unquote(provider)
          source_record unquote(source)
          source_alias unquote(Keyword.get(opts, :source_alias, :mac))
          source_resolution unquote(Macro.escape(resolution))
          verification_keys unquote(Macro.escape(keys))
          source_binding :authenticated
          delivery unquote(Macro.escape(Keyword.get(opts, :delivery, :single)))
          event_context unquote(Keyword.get(opts, :event_context, :legacy))
          replay_protection unquote(Macro.escape(Keyword.get(opts, :replay, :durable_identity)))

          unquote(
            if authority, do: quote(do: custody_authority(unquote(Macro.escape(authority))))
          )
        end
      end
    end
  end
end
