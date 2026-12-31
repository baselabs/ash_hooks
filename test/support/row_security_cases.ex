# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.RowSecurityProvider do
  @moduledoc false
  use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]
  defstruct [:type, :payload]
  @impl true
  def handle_event(type, payload), do: {:ok, %__MODULE__{type: type, payload: payload}}
  @impl true
  def event_identity(payload),
    do: {:ok, Base.encode16(:crypto.hash(:sha256, Jason.encode!(payload)))}
end

defmodule AshHooks.Test.RowSecurityTenant do
  @moduledoc false
  # Converts only with a resource, as the protocol's spec requires; `split`
  # names one resource that converts the tenant to a different key.
  defstruct [:id, :split]

  defimpl Ash.ToTenant do
    def to_tenant(%{id: id, split: split}, resource) when is_atom(resource) and resource != nil,
      do: if(resource == split, do: id <> "_split", else: id)
  end
end

defmodule AshHooks.Test.RowSecurityTracer do
  @moduledoc false
  @behaviour Ash.Tracer
  @impl true
  def get_span_context, do: Process.get(__MODULE__)
  @impl true
  def set_span_context(context) do
    Process.put(__MODULE__, context)
    :ok
  end

  @impl true
  def start_span(type, name) do
    :telemetry.execute([:row_security, :span], %{}, %{
      pid: self(),
      context: get_span_context(),
      type: type,
      name: name
    })

    :ok
  end

  @impl true
  def stop_span, do: :ok
  @impl true
  def set_metadata(_type, _metadata), do: :ok
  @impl true
  def set_error(_error, _opts), do: :ok
end

if Code.ensure_loaded?(Oban) do
  defmodule AshHooks.Test.RowSecurityObanMigration do
    @moduledoc false
    use Ecto.Migration
    def change, do: Oban.Migrations.up(prefix: "row_security_oban")
  end
end

defmodule AshHooks.Test.RowSecurityCases do
  @moduledoc false
  import ExUnit.Assertions
  require Ash.Tracer
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  alias Ash.Error.{Forbidden, Framework, Invalid}
  alias Ash.Error.Invalid.{InvalidActionType, NoSuchAction}
  alias Ash.Resource.Info

  alias AshHooks.{
    Delivery,
    Dispatcher,
    Endpoint,
    EndpointHealth,
    Ingress,
    OutboundAttempt,
    OutboundEvent,
    Phase,
    PrimaryKey,
    ResponseCapture
  }

  alias AshHooks.Errors.Invalid.RolledUnderneath
  alias AshHooks.KeyRegistry.Transitions
  alias AshHooks.OutboundBinding
  alias AshHooks.Test.Documentation, as: Docs
  alias AshHooks.Test.RealReceiver
  alias AshHooks.Test.RowSecurityTracer
  alias Spark.Dsl.Transformer

  def setup_postgres(namespace, repo, read_repo, shape \\ :string) do
    # This fixture owns the tables and creates the two restricted logins.
    owner = AshHooks.TestPostgres.AdminRepo
    suffix = Integer.to_string(System.unique_integer([:positive]))
    role = "row_security_" <> suffix
    engine_role = "row_security_engine_" <> suffix

    names = %{
      "my_app_runtime" => role,
      "my_app_oban_engine" => engine_role,
      "webhook_jobs" => "row_security_oban",
      "my_app.tenant" => "ash_hooks_test.tenant"
    }

    # Execute the guide's SQL unchanged except for deployment identifiers.
    roles = oban_example("row-security-oban-roles", names)

    for statement <- Docs.sql_statements(roles.code) do
      owner.query!(statement, [], log: false)
      [created] = Regex.run(~r/row_security_(?:engine_)?\d+/, statement)
      on_exit(fn -> owner.query!("DROP ROLE #{created}", [], log: false) end)
    end

    Docs.eval("row-security-oban-engine-repo", namespace)
    engine_repo = Module.concat([namespace, MyApp, ObanEngineRepo])

    on_exit(fn ->
      :code.purge(engine_repo)
      :code.delete(engine_repo)
    end)

    for {login, modules} <- [{role, [repo, read_repo]}, {engine_role, [engine_repo]}] do
      password = Base.encode16(:crypto.strong_rand_bytes(32))
      owner.query!("ALTER ROLE #{login} PASSWORD '#{password}'", [], log: false)

      Enum.each(Enum.uniq(modules), &start_repo(&1, owner, login, password))
    end

    ctx = fixtures(namespace, AshPostgres.DataLayer, owner, repo, read_repo, shape)

    for resource <- ctx.resources do
      table = table(resource)
      owner.query!("GRANT SELECT, INSERT, UPDATE, DELETE ON #{table} TO #{role}", [], log: false)
      owner.query!("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY", [], log: false)
      owner.query!("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY", [], log: false)

      bound = "current_setting('ash_hooks_test.tenant', true)"

      bound =
        case shape do
          :integer -> "nullif(" <> bound <> ", '')::bigint"
          :custom -> "upper(#{bound})"
          _ -> bound
        end

      owner.query!("""
      CREATE POLICY tenant_isolation ON #{table}
      USING (tenant_id = #{bound})
      WITH CHECK (tenant_id = #{bound})
      """)
    end

    owner.query!("CREATE SCHEMA row_security_oban", [], log: false)
    on_exit(fn -> owner.query!("DROP SCHEMA row_security_oban CASCADE", [], log: false) end)

    :ok =
      Ecto.Migrator.up(owner, 1, AshHooks.Test.RowSecurityObanMigration,
        prefix: "row_security_oban",
        log: false
      )

    Docs.run!(oban_example("row-security-oban-policies", names), owner)

    Map.merge(ctx, %{role: role, engine_role: engine_role, engine_repo: engine_repo})
  end

  defp start_repo(module, owner, login, password) do
    config =
      owner.config()
      |> Keyword.merge(username: login, password: password, pool_size: 1, log: false)

    otp_app = Keyword.fetch!(module.config(), :otp_app)
    Application.put_env(otp_app, module, config)
    {:ok, pid} = module.start_link()
    Process.unlink(pid)

    on_exit(fn ->
      Supervisor.stop(pid)
      Application.delete_env(otp_app, module)
    end)
  end

  defp oban_example(name, names) do
    block = Docs.block(name)
    code = String.replace(block.code, Map.keys(names), &Map.fetch!(names, &1))
    %{block | code: code}
  end

  defp oban_children(ctx) do
    replacements = %{
      [:MyApp, :Repo] => ctx.repo,
      [:MyApp, :ObanEngineRepo] => ctx.engine_repo,
      [:MyApp, :Oban] => Module.concat(ctx.namespace, :Oban),
      [:MyApp, :ObanEngine] => Module.concat(ctx.namespace, :ObanEngine)
    }

    ast =
      "row-security-oban-instances"
      |> Docs.ast()
      |> Macro.prewalk(fn
        {:__aliases__, _, parts} = node -> Map.get(replacements, parts, node)
        "webhook_jobs" -> "row_security_oban"
        node -> node
      end)

    {children, []} = Code.eval_quoted(ast)
    children
  end

  defp start_oban(ctx, index) do
    {Oban, options} = Enum.fetch!(oban_children(ctx), index)
    start_supervised!({Oban, Keyword.put(options, :testing, :disabled)})
    Keyword.fetch!(options, :name)
  end

  def setup_sqlite(namespace, read_repo) do
    repo = Module.concat(namespace, :Repo)

    for module <- [repo, read_repo] do
      path = Path.join(System.tmp_dir!(), "row_security_#{Ash.UUID.generate()}.sqlite3")
      Application.put_env(:ash_hooks, module, database: path, pool_size: 1, log: false)
      {:ok, pid} = module.start_link()
      Process.unlink(pid)

      on_exit(fn ->
        Supervisor.stop(pid)
        Application.delete_env(:ash_hooks, module)
        remove_sqlite_files(path)
      end)
    end

    fixtures(namespace, AshSqlite.DataLayer, repo, repo, read_repo)
  end

  defp remove_sqlite_files(path) do
    for suffix <- ["", "-wal", "-shm"], do: File.rm(path <> suffix)
  end

  defp fixtures(namespace, layer, owner, repo, read_repo, shape \\ :string) do
    ctx = %{
      namespace: namespace,
      tenant_shape: shape,
      layer: layer,
      owner: owner,
      repo: repo,
      read_repo: read_repo,
      endpoint: Module.concat(namespace, :Endpoint),
      delivery: Module.concat(namespace, :Delivery),
      subscription: Module.concat(namespace, :Subscription),
      emitter: Module.concat(namespace, :Emitter),
      attempt: Module.concat(namespace, :Attempt),
      event_log: Module.concat(namespace, :EventLog),
      inbound: Module.concat(namespace, :Inbound),
      source_inbound: Module.concat(namespace, :SourceInbound),
      source: Module.concat(namespace, :Source),
      worker: Module.concat(namespace, :Worker),
      registry: Module.concat(namespace, :Registry),
      custody_owner: Module.concat(namespace, :CustodyOwner),
      custodian:
        if(layer == AshPostgres.DataLayer,
          do: AshHooks.TestPostgres.Custodian,
          else: AshHooks.Test.Custodian
        ),
      domain: Module.concat(namespace, :Domain)
    }

    Code.compile_quoted(
      quote do
        defmodule unquote(ctx.domain) do
          use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

          resources do
            allow_unregistered?(true)
          end
        end
      end
    )

    compile_resource(
      ctx,
      ctx.registry,
      [AshHooks.KeyRegistry],
      quote do
        policies do
          policy action_type(:read) do
            authorize_if(actor_attribute_equals(:id, "operator"))
          end
        end
      end
    )

    compile_resource(
      ctx,
      ctx.custody_owner,
      [AshHooks.Endpoint],
      quote do
        endpoint do
          custodian unquote(ctx.custodian)
          key_registry unquote(ctx.registry)
          key_lifecycle(:on)
          secret_resolver {AshHooks.Test.RowSecurityCases, :secret}
        end
      end
    )

    compile_resource(
      ctx,
      ctx.endpoint,
      [AshHooks.Endpoint],
      quote do
        endpoint do
          key_lifecycle(:on)
          version_pinning(:on)

          auto_disable do
            min_attempts(1)
            warning_min_attempts(1)
          end
        end
      end
    )

    compile_resource(
      ctx,
      ctx.delivery,
      [AshHooks.OutboundDelivery],
      quote do
        unquote(history_reader())

        outbound_delivery do
          resend_tracking(:on)
          test_tracking(:on)
        end
      end
    )

    compile_resource(
      ctx,
      ctx.subscription,
      [AshHooks.Subscription],
      quote do
        subscription do
          endpoint_resource unquote(ctx.endpoint)
          pausable(:on)
          filter_attributes([:store])
        end
      end
    )

    compile_resource(ctx, ctx.attempt, [AshHooks.OutboundAttempt], history_reader())

    compile_resource(
      ctx,
      ctx.event_log,
      [AshHooks.OutboundEvent],
      quote do
        unquote(history_reader(quote(do: ^Ash.Expr.ref(:event_type) == "selected_history")))

        outbound_event do
          replay_context :on
        end
      end
    )

    compile_resource(
      ctx,
      ctx.inbound,
      [AshHooks, AshHooks.InboundDelivery],
      quote do
        unquote(
          history_reader(quote(do: ^Ash.Expr.ref(:external_event_type) == "selected_history"))
        )

        inbound_delivery do
          ingress_tracking(:on)
        end

        webhooks do
          inbound :event do
            provider(AshHooks.Test.RowSecurityProvider)
            secret {AshHooks.Test.RowSecurityCases, :secret, []}
          end
        end
      end
    )

    source_ledger =
      compile_resource(
        ctx,
        ctx.source_inbound,
        [AshHooks, AshHooks.InboundDelivery],
        quote do
          inbound_delivery do
            record_provider_alias(:on)
          end

          webhooks do
            inbound :event do
              source_record unquote(ctx.source)
            end
          end
        end,
        false
      )

    source =
      compile_resource(
        ctx,
        ctx.source,
        [AshHooks.InboundSource],
        quote do
          inbound_source do
            ledger unquote(ctx.source_inbound)
            providers checked: AshHooks.Test.RowSecurityProvider
            custodian unquote(ctx.custodian)
            key_registry unquote(ctx.registry)
          end
        end,
        false
      )

    Code.compile_quoted(
      quote do
        unquote(source_ledger)
        unquote(source)
      end
    )

    if Code.ensure_loaded?(Oban) do
      Code.compile_quoted(
        quote do
          defmodule unquote(ctx.worker) do
            use AshHooks.Worker,
              deliveries: unquote(ctx.delivery),
              endpoints: unquote(ctx.endpoint),
              attempts: unquote(ctx.attempt),
              secret_resolver: {AshHooks.Test.RowSecurityCases, :secret},
              destination_policy: {AshHooks.Test.RowSecurityCases, :allow},
              oban: unquote(Module.concat(namespace, :Oban)),
              queue: :webhooks,
              http_opts: [validate_destination: false]
          end
        end
      )
    end

    Code.compile_quoted(
      quote do
        defmodule unquote(ctx.emitter) do
          use Ash.Resource,
            domain: unquote(ctx.domain),
            data_layer: Ash.DataLayer.Simple,
            extensions: [AshHooks]

          webhooks do
            outbound :event do
              subscriptions(unquote(ctx.subscription))
              deliveries(unquote(ctx.delivery))
              events(unquote(ctx.event_log))
              version(3)
              payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
              payload_version 2, data: AshHooks.TestPayload, example: %{body: "sample"}
              payload_version 3, data: AshHooks.TestPayload, example: %{body: "sample"}

              transform from: 1, to: 2, via: {AshHooks.TestPayload, :transform}
              transform from: 1, to: 3, via: {AshHooks.TestPayload, :transform}
              transform from: 2, to: 1, via: {AshHooks.TestPayload, :transform}
              transform from: 2, to: 3, via: {AshHooks.TestPayload, :transform}
              transform from: 3, to: 1, via: {AshHooks.TestPayload, :transform}
              transform from: 3, to: 2, via: {AshHooks.TestPayload, :transform}
            end

            outbound :selected_history do
              subscriptions unquote(ctx.subscription)
              deliveries unquote(ctx.delivery)
              events unquote(ctx.event_log)
              payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
            end
          end
        end
      end
    )

    resources = [
      ctx.endpoint,
      ctx.delivery,
      ctx.subscription,
      ctx.attempt,
      ctx.event_log,
      ctx.inbound,
      ctx.source_inbound,
      ctx.source,
      ctx.registry,
      ctx.custody_owner
    ]

    for resource <- resources do
      create_table(owner, resource, layer)
      if layer == AshSqlite.DataLayer, do: create_table(read_repo, resource, layer)
    end

    ctx.custodian.setup_store!()

    on_exit(fn -> drop_fixtures(ctx, resources) end)

    Map.put(ctx, :resources, resources)
  end

  defp drop_fixtures(ctx, resources) do
    ctx.custodian.drop_store!()

    for resource <- Enum.reverse(resources) do
      ctx.owner.query!("DROP TABLE #{table(resource)}")

      if ctx.layer == AshSqlite.DataLayer,
        do: ctx.read_repo.query!("DROP TABLE #{table(resource)}")
    end

    for module <- resources ++ [ctx.worker, ctx.emitter, ctx.domain] do
      :code.purge(module)
      :code.delete(module)
    end
  end

  defp history_reader(predicate \\ quote(do: ^Ash.Expr.ref(:test) == true)) do
    quote do
      attributes do
        attribute(:reader_id, :string)
      end

      actions do
        read :filtered_history do
          filter(expr(unquote(predicate)))

          pagination do
            keyset?(true)
            required?(false)
            paginate_by_default?(true)
            default_limit(1)
          end
        end

        read :blocked_history do
          pagination keyset?: true, required?: false
        end
      end

      policies do
        policy action_type(:read) do
          authorize_if(expr(^Ash.Expr.ref(:reader_id) == ^actor(:id)))
        end

        policy action(:blocked_history) do
          authorize_if(never())
        end
      end
    end
  end

  defp compile_resource(ctx, module, extensions, body, compile? \\ true) do
    storage = if ctx.layer == AshPostgres.DataLayer, do: :postgres, else: :sqlite
    name = "row_security_" <> Macro.underscore(List.last(Module.split(module)))
    repo = ctx.repo
    read_repo = ctx.read_repo

    storage =
      {storage, [],
       [
         [
           do:
             quote do
               table(unquote(name))
               repo(&unquote(__MODULE__).repo/2)
             end
         ]
       ]}

    timestamps =
      if AshHooks.KeyRegistry in extensions, do: quote(do: nil), else: quote(do: timestamps())

    authorizers =
      if module in [ctx.delivery, ctx.attempt, ctx.event_log, ctx.inbound, ctx.registry],
        do: [Ash.Policy.Authorizer],
        else: []

    defaults =
      if module == ctx.subscription,
        do: [:destroy, create: :*, update: :*],
        else: [:read, :destroy, create: :*, update: :*]

    paginated_read =
      if module == ctx.subscription do
        quote do
          actions do
            read :read do
              primary?(true)

              pagination do
                required?(true)
                offset?(true)
                default_limit(1)
              end
            end
          end
        end
      else
        quote do: nil
      end

    Application.put_env(:ash_hooks, module, {repo, read_repo})

    tenant_type = if ctx.tenant_shape == :integer, do: :integer, else: :string

    tenant_conversion =
      if ctx.tenant_shape == :custom do
        quote do
          parse_attribute({AshHooks.Test.RowSecurityCases, :parse_tenant, []})
          tenant_from_attribute({AshHooks.Test.RowSecurityCases, :recover_tenant, []})
        end
      else
        quote do: nil
      end

    definition =
      quote do
        defmodule unquote(module) do
          use Ash.Resource,
            domain: unquote(ctx.domain),
            data_layer: unquote(ctx.layer),
            extensions: unquote(extensions),
            authorizers: unquote(authorizers)

          unquote(storage)

          attributes do
            attribute :tenant_id, unquote(tenant_type), allow_nil?: false
            unquote(timestamps)
          end

          multitenancy do
            strategy :attribute
            attribute :tenant_id
            unquote(tenant_conversion)
          end

          actions do
            defaults(unquote(defaults))
          end

          unquote(paginated_read)
          unquote(body)
        end
      end

    on_exit(fn -> Application.delete_env(:ash_hooks, module) end)
    if compile?, do: Code.compile_quoted(definition), else: definition
  end

  def repo(resource, operation) do
    module =
      if is_atom(resource),
        do: resource,
        else: Transformer.get_persisted(resource, :module)

    {mutate, read} = Application.fetch_env!(:ash_hooks, module)

    if operation == :read and Application.get_env(:ash_hooks, :row_security_split, false),
      do: read,
      else: mutate
  end

  defp create_table(repo, resource, layer) do
    columns =
      Enum.map(Info.attributes(resource), fn attr ->
        "#{attr.name} #{sql_type(Ash.Type.storage_type(attr.type, attr.constraints), layer)}" <>
          if(attr.primary_key?, do: " PRIMARY KEY", else: "")
      end)

    repo.query!("CREATE TABLE #{table(resource)} (#{Enum.join(columns, ", ")})")

    for identity <- Info.identities(resource) do
      keys = [:tenant_id | identity.keys] |> Enum.uniq() |> Enum.join(", ")

      repo.query!(
        "CREATE UNIQUE INDEX #{table(resource)}_#{identity.name} ON #{table(resource)} (#{keys})"
      )
    end
  end

  defp sql_type({:array, type}, AshPostgres.DataLayer),
    do: sql_type(type, AshPostgres.DataLayer) <> "[]"

  defp sql_type({:array, _}, AshSqlite.DataLayer), do: "TEXT"
  defp sql_type(:uuid, AshPostgres.DataLayer), do: "UUID"
  defp sql_type(:binary, AshPostgres.DataLayer), do: "BYTEA"
  defp sql_type(:map, AshPostgres.DataLayer), do: "JSONB"
  defp sql_type(:boolean, AshPostgres.DataLayer), do: "BOOLEAN"

  defp sql_type(type, AshPostgres.DataLayer) when type in [:utc_datetime, :utc_datetime_usec],
    do: "TIMESTAMP(6)"

  defp sql_type(:boolean, AshSqlite.DataLayer), do: "INTEGER"
  defp sql_type(:integer, _), do: "BIGINT"
  defp sql_type(:binary, AshSqlite.DataLayer), do: "BLOB"
  defp sql_type(_, _), do: "TEXT"

  defp table(resource) do
    info = Module.concat(Ash.DataLayer.data_layer(resource), :Info)
    info.table(resource)
  end

  def clean(ctx) do
    if ctx.layer == AshPostgres.DataLayer do
      ctx.owner.query!("DELETE FROM row_security_oban.oban_jobs", [], log: false)
      ctx.owner.query!("DELETE FROM row_security_oban.oban_peers", [], log: false)
    end

    Application.put_env(:ash_hooks, :row_security_split, ctx[:configuration] == :split)
    on_exit(fn -> Application.delete_env(:ash_hooks, :row_security_split) end)
    for resource <- ctx.resources, do: ctx.owner.query!("DELETE FROM #{table(resource)}")
    :ok
  end

  def secret, do: {:ok, Base.encode64(:binary.copy(<<42>>, 32))}
  def secret(_ref), do: secret()
  def allow(_url, _context), do: :allow

  def parse_tenant(tenant), do: tenant |> to_string() |> String.upcase()
  def recover_tenant(attribute), do: String.downcase(attribute)

  defp seed(
         ctx,
         url \\ "https://hooks.example.test/hook",
         tenants \\ ["tenant_b", "tenant_a"],
         filters \\ %{}
       ) do
    for tenant <- tenants do
      {:ok, endpoint} =
        Ash.DataLayer.transaction(
          ctx.endpoint,
          fn ->
            endpoint =
              Ash.create!(ctx.endpoint, %{url: url, secret_ref: "key-" <> to_string(tenant)},
                authorize?: false,
                tenant: tenant
              )

            subscription = Map.merge(%{endpoint_id: endpoint.id, event_types: ["event"]}, filters)

            Ash.create!(ctx.subscription, subscription,
              authorize?: false,
              tenant: tenant
            )

            endpoint
          end,
          nil,
          %{type: :custom, tenant: tenant, metadata: %{}}
        )

      {tenant, endpoint}
    end
  end

  def filtered_replay(ctx) do
    tenant = "tenant_a"

    events = [
      {"replay-s1", %{"store" => "s1"}},
      {"replay-s2", %{"store" => "s2", "private" => "omit"}}
    ]

    for {id, metadata} <- events do
      {:ok, event} =
        AshHooks.TestPayload.event(id: id, type: :event, body: "base", metadata: metadata)

      # Recovered outbox events carry their persisted version on the struct.
      assert {:ok, []} =
               Dispatcher.dispatch(ctx.emitter, :event, %{event | version: 2}, tenant: tenant)
    end

    assert {:ok, %{records: [%{version: 2}, %{version: 2}]}} =
             OutboundEvent.list(ctx.event_log, tenant: tenant, authorize?: false)

    filters = %{event_filters: %{"store" => "s1"}}
    url = "https://hooks.example.test/hook"
    [{^tenant, endpoint}] = seed(ctx, url, [tenant], filters)
    [{^tenant, paused}] = seed(ctx, url, [tenant], Map.put(filters, :paused, true))
    [{other_tenant, other}] = seed(ctx, url, ["tenant_b"], filters)

    assert {:ok, _} =
             AshHooks.Phase.run(ctx.endpoint, tenant, fn ->
               Ash.update(endpoint, %{pinned_payload_version: 1},
                 tenant: tenant,
                 authorize?: false
               )
             end)

    opts = [
      deliveries: ctx.delivery,
      endpoints: ctx.endpoint,
      declaration: {ctx.emitter, :event},
      event_type: "event",
      requested_by: "operator",
      tenant: tenant
    ]

    assert {:ok, %{count: 0}} =
             OutboundEvent.replay(ctx.event_log, paused, Keyword.put(opts, :dry_run, true))

    assert {:ok, %{created: 0, re_sent: 0, skipped: 2, errors: []}} =
             OutboundEvent.replay(ctx.event_log, paused, opts)

    assert {:ok, %{created: 0, re_sent: 0, skipped: 2, errors: []}} =
             OutboundEvent.replay(ctx.event_log, other, opts)

    assert {:ok, %{count: 1}} =
             OutboundEvent.replay(ctx.event_log, endpoint, Keyword.put(opts, :dry_run, true))

    assert {:ok, %{records: []}} = Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

    assert {:ok, %{created: 1, re_sent: 0, skipped: 1, errors: []}} =
             OutboundEvent.replay(ctx.event_log, endpoint, opts)

    assert {:ok, %{records: [row]}} =
             Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

    assert row.event_uuid == "replay-s1"
    assert row.endpoint_id == endpoint.id
    assert row.payload == AshHooks.TestPayload.wire(:event, "base", 1)

    assert {:ok, %{records: []}} =
             Delivery.list(ctx.delivery, tenant: other_tenant, authorize?: false)

    assert {:ok, _} =
             AshHooks.Phase.run(ctx.event_log, tenant, fn ->
               Ash.create(
                 ctx.event_log,
                 %{
                   event_uuid: "legacy-replay",
                   event_type: "event",
                   payload: AshHooks.TestPayload.wire(:event, "base", 3),
                   version: 3,
                   dispatch_source: OutboundBinding.source(ctx.emitter, :event, ctx.endpoint)
                 },
                 action: :record,
                 tenant: tenant,
                 authorize?: false
               )
             end)

    opts = Keyword.put(opts, :event_uuid, "legacy-replay")

    assert {:ok, %{created: 0, re_sent: 0, skipped: 0, errors: [:replay_metadata_unavailable]}} =
             OutboundEvent.replay(ctx.event_log, endpoint, opts)

    [{^tenant, unfiltered}] = seed(ctx, url, [tenant])

    assert {:ok, %{created: 1, re_sent: 0, skipped: 0, errors: []}} =
             OutboundEvent.replay(ctx.event_log, unfiltered, opts)
  end

  def outbound_phases(ctx) do
    seeded = seed(ctx)

    for {tenant, _endpoint} <- seeded do
      {:ok, event} =
        AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

      assert {:ok, [%{status: :deferred}]} =
               Dispatcher.dispatch(ctx.emitter, :event, event, tenant: tenant)
    end

    for {tenant, endpoint} <- seeded do
      assert {:ok, %{records: [row]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert row.tenant_id == tenant
      assert row.endpoint_id == endpoint.id

      assert {:ok, %{records: [logged]}} =
               OutboundEvent.list(ctx.event_log, tenant: tenant, authorize?: false)

      assert logged.event_uuid == row.event_uuid

      config = [
        deliveries: ctx.delivery,
        endpoints: ctx.endpoint,
        attempts: ctx.attempt,
        destination_policy: fn _, _ -> :deny end
      ]

      assert :ok =
               Delivery.run(
                 %{"delivery_pk" => PrimaryKey.encode(row), "tenant" => tenant},
                 config
               )

      assert {:ok, %{records: [attempt]}} =
               OutboundAttempt.list(ctx.attempt, tenant: tenant, authorize?: false)

      assert attempt.tenant_id == tenant

      assert {:ok, %{attempts: 1}} =
               EndpointHealth.stats(ctx.attempt,
                 endpoint_id: endpoint.id,
                 tenant: tenant,
                 authorize?: false
               )

      assert {:ok, %{warned: 1, disabled: 0}} =
               EndpointHealth.sweep(ctx.endpoint, ctx.attempt, tenant: tenant)

      assert {:ok, rolled} =
               Endpoint.roll_secret(endpoint, new_secret_ref: "next-" <> tenant, tenant: tenant)

      assert {:error, :overlap_active} =
               Endpoint.roll_secret(rolled, new_secret_ref: "blocked-" <> tenant, tenant: tenant)

      assert {:ok, scheduled} =
               Endpoint.schedule_previous_retirement(
                 rolled,
                 DateTime.add(DateTime.utc_now(), 3600),
                 tenant: tenant
               )

      assert {:ok, retired} = Endpoint.expire_previous_secret(scheduled, tenant: tenant)
      assert retired.previous_secret_ref == nil
      assert {:ok, 0} = Endpoint.expire_previous_secrets(ctx.endpoint, tenant: tenant)

      assert {:ok, %{delivery: synthetic}} =
               Delivery.test_send(
                 endpoint,
                 Keyword.merge(config,
                   declaration: {ctx.emitter, :event},
                   tenant: tenant
                 )
               )

      assert synthetic.tenant_id == tenant

      assert {:ok, %{count: 2}} =
               Delivery.replay(ctx.delivery,
                 endpoints: ctx.endpoint,
                 requested_by: "operator",
                 status: [:dead_letter],
                 dry_run: true,
                 tenant: tenant
               )

      assert {:ok, %{status: :resent}} =
               Delivery.resend(synthetic,
                 requested_by: "operator",
                 endpoints: ctx.endpoint,
                 tenant: tenant
               )

      assert {:ok, _} =
               Dispatcher.reconcile_pending(ctx.emitter, :event,
                 tenant: tenant,
                 older_than: DateTime.add(DateTime.utc_now(), 60)
               )

      assert {:ok, %{count: 0}} =
               OutboundEvent.replay(ctx.event_log, endpoint,
                 deliveries: ctx.delivery,
                 endpoints: ctx.endpoint,
                 declaration: {ctx.emitter, :event},
                 event_type: "event",
                 requested_by: "operator",
                 dry_run: true,
                 tenant: tenant
               )

      assert {:ok, _} =
               OutboundEvent.replay(ctx.event_log, endpoint,
                 deliveries: ctx.delivery,
                 endpoints: ctx.endpoint,
                 declaration: {ctx.emitter, :event},
                 event_type: "event",
                 requested_by: "operator",
                 tenant: tenant
               )

      assert {:ok, %{records: pending}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert length(pending) == 2

      for pending_row <- pending do
        assert pending_row.tenant_id == tenant

        assert :ok =
                 Delivery.run(
                   %{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(pending_row)},
                   config
                 )
      end

      assert {:ok, %{disabled: 1, warned: 0}} =
               EndpointHealth.sweep(ctx.endpoint, ctx.attempt,
                 tenant: tenant,
                 now: DateTime.add(DateTime.utc_now(), 61)
               )

      assert {:ok, 2} =
               Delivery.prune(ctx.delivery,
                 older_than: DateTime.add(DateTime.utc_now(), 60),
                 attempts: ctx.attempt,
                 tenant: tenant
               )

      assert {:ok, %{records: []}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert {:ok, %{records: []}} =
               OutboundAttempt.list(ctx.attempt, tenant: tenant, authorize?: false)

      assert {:ok, 1} =
               OutboundEvent.prune(ctx.event_log,
                 older_than: DateTime.add(DateTime.utc_now(), 60),
                 tenant: tenant
               )

      assert {:ok, %{records: []}} =
               OutboundEvent.list(ctx.event_log, tenant: tenant, authorize?: false)
    end

    for {_tenant, endpoint} <- seeded do
      assert %{rows: [[1]]} =
               ctx.owner.query!(
                 "SELECT count(*) FROM #{table(ctx.endpoint)} WHERE id = '#{endpoint.id}'"
               )
    end
  end

  def policy_scoped_history(ctx) do
    {opts, newest, oldest} = seed_policy_history(ctx)
    list_opts = Keyword.take(opts, [:tenant, :actor])

    for {api, resource, fields} <- history_lists(ctx) do
      assert_reader_pages(&api.list(resource, &1), fields, list_opts, newest, oldest)
    end

    assert {:ok, %{attempts: 2, succeeded: 2, failed: 0, latency_p99_ms: 40}} =
             EndpointHealth.stats(ctx.attempt, opts)

    assert {:ok, %{attempts: 1, succeeded: 1, failed: 0, latency_p99_ms: 10}} =
             EndpointHealth.stats(ctx.attempt, Keyword.put(opts, :action, :filtered_history))

    assert {:ok, %{attempts: 1, latency_p99_ms: 40}} =
             EndpointHealth.stats(
               ctx.attempt,
               opts ++ [from: history_time(4), to: history_time(4)]
             )

    endpoint_id = opts[:endpoint_id]
    list_opts = Keyword.put(list_opts, :now, opts[:now])

    assert {:ok, %{^endpoint_id => %{attempts: 2, latency_p99_ms: 40}}} =
             EndpointHealth.stats_by_endpoint(
               ctx.attempt,
               [endpoint_ids: [endpoint_id]] ++ list_opts
             )

    assert {:ok, series} = EndpointHealth.series(ctx.attempt, list_opts)

    assert [%{starts_at: ~U[2026-10-01 12:00:00Z], attempts: 2, succeeded: 2, failed: 0}] =
             Enum.reject(series, &(&1.attempts == 0))

    assert {:ok, %{received: 2}} = Ingress.counts(ctx.inbound, opts)

    assert {:ok, %{received: 1}} =
             Ingress.counts(ctx.inbound, opts ++ [action: :filtered_history])
  end

  defp history_lists(ctx) do
    [
      {Delivery, ctx.delivery, :event_uuid},
      {Ingress, ctx.inbound, :external_event_id},
      {OutboundAttempt, ctx.attempt, :event_uuid},
      {OutboundEvent, ctx.event_log, :event_uuid}
    ]
  end

  defp assert_reader_pages(list, event_field, opts, newest, oldest) do
    assert {:ok, %{records: [first], next_cursor: first_cursor}} = list.(opts ++ [limit: 1])
    assert Map.fetch!(first, event_field) == newest
    assert first.tenant_id == opts[:tenant]

    assert is_binary(first_cursor)
    assert first.__metadata__.keyset == first_cursor

    assert {:ok, %{records: [last], next_cursor: last_cursor}} =
             list.(opts ++ [limit: 1, after: first_cursor])

    assert Map.fetch!(last, event_field) == oldest
    assert {:ok, %{records: [], next_cursor: nil}} = list.(opts ++ [limit: 1, after: last_cursor])

    first_id = first.id
    last_id = last.id

    assert {:ok, %{records: [%{id: ^first_id}, %{id: ^last_id}], next_cursor: nil}} =
             list.(opts ++ [limit: 3])

    assert {:ok, %{records: [%{id: ^last_id}], next_cursor: nil}} =
             list.(opts ++ [action: :filtered_history])
  end

  def payload_reads(ctx) do
    {opts, newest, _oldest} = seed_policy_history(ctx)
    opts = Keyword.take(opts, [:tenant, :actor])
    system = [authorize?: false]

    rows =
      for tenant <- ["tenant_a", "tenant_b"], into: %{} do
        {:ok, %{records: rows}} = Delivery.list(ctx.delivery, [tenant: tenant] ++ system)
        {tenant, rows}
      end

    own = Enum.find(rows["tenant_a"], &(&1.event_uuid == newest))
    hidden = Enum.find(rows["tenant_a"], &(&1.event_uuid == "hidden-newest"))
    [foreign] = rows["tenant_b"]
    body = own.payload

    assert Delivery.fetch_payload(ctx.delivery, own.id, opts) == {:ok, body}
    assert Delivery.fetch_payload(ctx.delivery, PrimaryKey.encode(own), opts) == {:ok, body}

    # Another tenant's delivery, a filtered row, and no row give one answer.
    for id <- [foreign.id, hidden.id, Ash.UUID.generate()] do
      assert Delivery.fetch_payload(ctx.delivery, id, opts) == {:error, :not_found}
    end

    assert Delivery.fetch_payload(ctx.delivery, foreign.id, [tenant: "tenant_a"] ++ system) ==
             {:error, :not_found}

    assert Delivery.fetch_payload(ctx.delivery, own.id, actor: opts[:actor]) ==
             {:error, :tenant_required}

    assert {:error, %Forbidden{}} =
             Delivery.fetch_payload(ctx.delivery, own.id, opts ++ [action: :blocked_history])
  end

  def capture_expiry(ctx) do
    {opts, _newest, _oldest} = seed_policy_history(ctx)
    tenant = opts[:tenant]
    captured_at = history_time(0)
    text = "[captured] receiver text"

    for resource <- [ctx.attempt, ctx.delivery] do
      ctx.owner.query!("UPDATE #{table(resource)} SET response_snippet = '#{text}'")
    end

    expire = fn seconds ->
      ResponseCapture.expire(ctx.delivery,
        endpoints: ctx.endpoint,
        attempts: ctx.attempt,
        tenant: tenant,
        now: DateTime.add(captured_at, seconds, :second)
      )
    end

    assert expire.(2_591_999) == {:ok, %{attempts: 0, deliveries: 0}}
    assert expire.(2_592_060) == {:ok, %{attempts: 5, deliveries: 5}}
    assert expire.(2_592_060) == {:ok, %{attempts: 0, deliveries: 0}}

    for {owner, snippet} <- [{"tenant_a", nil}, {"tenant_b", text}],
        {api, resource} <- [{Delivery, ctx.delivery}, {OutboundAttempt, ctx.attempt}] do
      assert {:ok, %{records: [_ | _] = rows}} =
               api.list(resource, tenant: owner, authorize?: false)

      assert Enum.all?(rows, &(&1.response_snippet == snippet))
    end

    assert {:error, :tenant_required} =
             ResponseCapture.expire(ctx.delivery, endpoints: ctx.endpoint, attempts: ctx.attempt)
  end

  def policy_history_options(ctx) do
    {opts, _, _} = seed_policy_history(ctx)
    list_opts = Keyword.take(opts, [:tenant, :actor])
    system_opts = Keyword.delete(opts, :actor)

    for {api, resource, _fields} <- history_lists(ctx) do
      assert_history_options(&api.list(resource, &1), list_opts)

      assert api.list(resource, list_opts) == api.list(resource, list_opts ++ [action: nil])
      assert {:error, %Forbidden{}} = api.list(resource, tenant: opts[:tenant])

      assert {:ok, %{records: [_, _]}} =
               api.list(resource, scope: Map.new(list_opts))

      assert {:ok, %{records: [_, _, _, _, _]}} =
               api.list(resource, list_opts ++ [authorize?: false])
    end

    assert_history_options(&EndpointHealth.stats(ctx.attempt, &1), opts)

    assert {:error, %Forbidden{}} = EndpointHealth.stats(ctx.attempt, system_opts)

    assert {:ok, %{attempts: 2}} =
             EndpointHealth.stats(ctx.attempt,
               endpoint_id: opts[:endpoint_id],
               now: opts[:now],
               scope: Map.new(list_opts)
             )

    assert {:ok, %{attempts: 5}} = EndpointHealth.stats(ctx.attempt, opts ++ [authorize?: false])

    assert {:error, %Forbidden{}} =
             Ingress.counts(ctx.inbound, opts ++ [action: :blocked_history])

    assert {:error, %Forbidden{}} = Ingress.counts(ctx.inbound, system_opts)

    assert {:ok, %{received: 5}} =
             Ingress.counts(ctx.inbound, opts ++ [action: :blocked_history, authorize?: false])

    assert {:error, :tenant_required} =
             Ingress.counts(ctx.inbound, scope: %{actor: opts[:actor]})

    assert {:error, :tenant_required} = Delivery.list(ctx.delivery, scope: %{actor: opts[:actor]})

    {context, parent} = capture_spans()
    scope = Map.put(Map.new(list_opts), :tracer, RowSecurityTracer)

    assert {:ok, %{received: 2}} =
             Ingress.counts(ctx.inbound, now: opts[:now], scope: scope, tracer: [], action: nil)

    aggregate_span = Ash.Domain.Info.span_name(ctx.domain, ctx.inbound, :aggregate)

    assert_received {:span,
                     %{pid: ^parent, context: ^context, type: :action, name: ^aggregate_span}}

    assert {:ok, %{records: [_, _]}} = Delivery.list(ctx.delivery, scope: scope, tracer: [])
    assert_received {:span, %{pid: ^parent, context: ^context, type: :action}}
  end

  defp assert_history_options(read, opts) do
    assert {:error, %Forbidden{}} = read.(opts ++ [action: :blocked_history])
    assert {:error, %Forbidden{}} = read.(Keyword.put(opts, :actor, nil))

    system_opts = Keyword.delete(opts, :actor)
    assert {:error, %Forbidden{}} = read.(system_opts ++ [authorize?: true])
    assert {:error, %Forbidden{}} = read.(system_opts ++ [action: :blocked_history])
    assert {:ok, _} = read.(system_opts ++ [action: :blocked_history, authorize?: false])
  end

  def policy_history_validation(ctx) do
    opts = [tenant: "tenant_a", actor: %{id: "reader"}]

    for {api, resource, _fields} <- history_lists(ctx) do
      temporarily_unavailable(ctx, resource, fn ->
        assert_invalid_history_options(&api.list(resource, &1), opts)
      end)
    end

    temporarily_unavailable(ctx, ctx.attempt, fn ->
      assert_invalid_history_options(
        &EndpointHealth.stats(ctx.attempt, &1),
        opts ++ [endpoint_id: Ash.UUID.generate()]
      )
    end)

    temporarily_unavailable(ctx, ctx.inbound, fn ->
      assert_invalid_history_options(&Ingress.counts(ctx.inbound, &1), opts)
    end)
  end

  defp assert_invalid_history_options(read, opts) do
    assert {:error, %Invalid{errors: [%NoSuchAction{}]}} =
             read.(opts ++ [action: :missing_history])

    assert {:error, %Framework{errors: [%InvalidActionType{}]}} =
             read.(opts ++ [action: :destroy])

    for {key, invalid} <- [
          action: "read",
          authorize?: "true",
          context: [],
          scope: 1,
          tracer: "trace"
        ] do
      assert {:error, %Spark.Options.ValidationError{key: ^key}} =
               read.(Keyword.put(opts, key, invalid))
    end
  end

  def policy_history_sweep(ctx) do
    tenant = "tenant_a"
    [{^tenant, endpoint}] = seed(ctx, "https://hooks.example.test/hook", [tenant])
    now = ~U[2026-10-01 12:01:00.000000Z]

    seed_history_row(ctx, endpoint, tenant, "hidden", "other", 1)

    assert {:ok, %{attempts: 0}} =
             EndpointHealth.stats(ctx.attempt,
               tenant: tenant,
               endpoint_id: endpoint.id,
               now: now,
               actor: %{id: "reader"}
             )

    assert {:ok, %{disabled: 0, warned: 1, unread: 0}} =
             EndpointHealth.sweep(ctx.endpoint, ctx.attempt,
               tenant: tenant,
               now: now,
               actor: %{id: "reader"},
               action: :blocked_history,
               authorize?: true
             )
  end

  defp seed_policy_history(ctx) do
    tenant = "tenant_a"
    [{^tenant, endpoint}] = seed(ctx, "https://hooks.example.test/hook", [tenant])
    newest = "visible-newest"
    oldest = "visible-oldest"

    rows = [
      {"tenant_b", newest, "reader", 6},
      {tenant, "hidden-newest", "other", 5},
      {tenant, newest, "reader", 4},
      {tenant, "hidden-between", "other", 3},
      {tenant, oldest, "reader", 1},
      {tenant, "hidden-oldest", "other", 0}
    ]

    for {row_tenant, event_uuid, reader_id, second} <- rows do
      seed_history_row(ctx, endpoint, row_tenant, event_uuid, reader_id, second)
      seed_event_history(ctx, row_tenant, event_uuid, reader_id, second)
    end

    opts = [
      tenant: tenant,
      endpoint_id: endpoint.id,
      now: ~U[2026-10-01 12:01:00.000000Z],
      actor: %{id: "reader"}
    ]

    {opts, newest, oldest}
  end

  defp seed_history_row(ctx, endpoint, tenant, event_uuid, reader_id, second) do
    time = history_time(second)
    test? = rem(second, 2) == 1
    delivery_input = Map.put(delivery_input(ctx, endpoint.id, event_uuid), :test, test?)

    delivery =
      insert_history_row(ctx.delivery, tenant, :dispatch, delivery_input, %{
        reader_id: reader_id,
        inserted_at: time
      })

    attempt = %{
      delivery_pk: PrimaryKey.encode(delivery),
      endpoint_id: endpoint.id,
      event_uuid: event_uuid,
      event_type: "event",
      attempt: 1,
      outcome: if(reader_id == "reader", do: :succeeded, else: :dead_letter),
      latency_ms: second * 10,
      attempted_at: time,
      test: test?
    }

    insert_history_row(ctx.attempt, tenant, :record, attempt, %{reader_id: reader_id})
  end

  defp seed_event_history(ctx, tenant, event_uuid, reader_id, second) do
    name = if rem(second, 2) == 1, do: :selected_history, else: :event
    event_type = Atom.to_string(name)
    attrs = %{reader_id: reader_id, inserted_at: history_time(second)}

    event = %{
      event_uuid: event_uuid,
      event_type: event_type,
      payload: AshHooks.TestPayload.wire(name, "{}"),
      version: 1,
      dispatch_source: OutboundBinding.source(ctx.emitter, name, ctx.endpoint)
    }

    insert_history_row(ctx.event_log, tenant, :record, event, attrs)

    receipt = %{
      provider: :event,
      external_event_id: event_uuid,
      external_event_type: event_type,
      payload: %{},
      payload_digest: "fixture-digest"
    }

    insert_history_row(ctx.inbound, tenant, :ingest, receipt, attrs)
  end

  defp history_time(second), do: DateTime.add(~U[2026-10-01 12:00:00.000000Z], second, :second)

  defp insert_history_row(resource, tenant, action, input, attrs) do
    Phase.run(resource, tenant, fn ->
      resource
      |> Ash.Changeset.for_create(action, input, tenant: tenant, authorize?: false)
      |> Ash.Changeset.force_change_attributes(attrs)
      |> Ash.create!(authorize?: false, tenant: tenant)
    end)
  end

  def subscription_pages(ctx) do
    seeded = seed(ctx)

    endpoints =
      for {tenant, endpoint} <- seeded do
        {:ok, second} =
          Ash.DataLayer.transaction(
            ctx.endpoint,
            fn ->
              second =
                Ash.create!(ctx.endpoint, %{url: endpoint.url, secret_ref: "second-" <> tenant},
                  tenant: tenant,
                  authorize?: false
                )

              Ash.create!(ctx.subscription, %{endpoint_id: second.id, event_types: ["event"]},
                tenant: tenant,
                authorize?: false
              )

              second
            end,
            nil,
            %{type: :custom, metadata: %{}, tenant: tenant}
          )

        {tenant, [endpoint.id, second.id]}
      end

    for {tenant, ids} <- endpoints do
      {:ok, event} =
        AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

      assert {:ok, results} = Dispatcher.dispatch(ctx.emitter, :event, event, tenant: tenant)
      assert Enum.sort(Enum.map(results, & &1.endpoint_id)) == Enum.sort(ids)
      assert Enum.all?(results, &(&1.status == :deferred))

      assert {:ok, %{records: rows}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.tenant_id == tenant and &1.endpoint_id in ids))
    end
  end

  def enqueue_repair(ctx) do
    for {tenant, endpoint} <- seed(ctx) do
      {:ok, event} =
        AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

      config = [
        deliveries: ctx.delivery,
        endpoints: ctx.endpoint,
        destination_policy: fn _, _ -> :deny end
      ]

      invalid_enqueue = fn row, _event ->
        result =
          Delivery.run(
            %{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(row)},
            Keyword.put(config, :retryable_statuses, :invalid)
          )

        assert {:error, %Spark.Options.ValidationError{}} = result
        result
      end

      assert {:ok, [%{status: :enqueue_failed, error: "unclassified"}]} =
               Dispatcher.dispatch(ctx.emitter, :event, event,
                 tenant: tenant,
                 enqueue: invalid_enqueue,
                 enqueue_key: "repair"
               )

      assert {:ok, %{records: [%{status: :enqueue_failed, tenant_id: ^tenant}]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      enqueue = fn row, _event ->
        Delivery.run(%{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(row)}, config)
      end

      assert {:ok, [%{status: :created}]} =
               Dispatcher.dispatch(ctx.emitter, :event, event,
                 tenant: tenant,
                 enqueue: enqueue,
                 enqueue_key: "repair"
               )

      assert {:ok, %{records: [%{status: :dead_letter, tenant_id: ^tenant}]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      {:ok, unbound} = create_driver_row(ctx, tenant, endpoint)
      route = "bound-" <> tenant
      assert {:ok, bound} = AshHooks.Worker.bind_route(unbound, route, tenant)
      assert bound.dispatch_route == route
      assert bound.tenant_id == tenant
      assert {:ok, reloaded} = AshHooks.Worker.bind_route(unbound, route, tenant)
      assert reloaded.id == bound.id
      assert reloaded.dispatch_route == route
      assert reloaded.tenant_id == tenant
    end
  end

  def tracking_off_counts(ctx) do
    tenant = "tenant_a"

    for {id, status} <- [{"accepted", :processed}, {"rejected", :failed_verification}] do
      env = %{
        tenant: tenant,
        name: :event,
        external_event_id: id,
        type_string: "event",
        payload: %{},
        digest: id,
        scope: %{}
      }

      assert {:ok, true, row} = Ingress.ingest_delivery(ctx.source_inbound, env)
      change_fixture(row, %{status: status}, tenant)
    end

    assert {:ok,
            %{
              received: 1,
              processed: 1,
              failed_verification: 0,
              duplicates: 0,
              handler_failures: 0
            }} = Ingress.counts(ctx.source_inbound, tenant: tenant)
  end

  def observation_reads(ctx) do
    assert {:ok,
            %{
              received: 0,
              processed: 0,
              duplicates: 0,
              failed_verification: 0,
              handler_failures: 0
            }} =
             Ingress.counts(ctx.source_inbound, tenant: "tenant_a")

    seeded = seed(ctx)
    tenant = "tenant_a"
    endpoint = seeded |> List.keyfind(tenant, 0) |> elem(1)
    warned_at = DateTime.add(DateTime.utc_now(), -120, :second) |> DateTime.truncate(:microsecond)

    assert {:ok, _} =
             AshHooks.Phase.run(ctx.endpoint, tenant, fn _query ->
               Ash.update(endpoint, %{warned_at: warned_at},
                 action: :mark_disable_warned,
                 authorize?: false,
                 tenant: tenant
               )
             end)

    listener = {__MODULE__, self()}
    test_pid = self()
    event = [:ash_hooks, :endpoint_health, :read_failed]

    :ok =
      :telemetry.attach(
        listener,
        event,
        fn name, measurements, metadata, _ -> send(test_pid, {name, measurements, metadata}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(listener) end)

    temporarily_unavailable(ctx, ctx.attempt, fn ->
      assert {:ok, %{disabled: 0, warned: 0, unread: 1}} =
               EndpointHealth.sweep(ctx.endpoint, ctx.attempt, tenant: tenant)

      assert_receive {^event, %{count: 1}, %{endpoint_id: id, reason: reason}}
      assert id == endpoint.id
      assert reason != nil
      refute_received {^event, _, _}

      assert {:ok, retained} =
               AshHooks.Phase.run(
                 ctx.endpoint,
                 tenant,
                 &Ash.read_one(Ash.Query.do_filter(&1, id: endpoint.id),
                   authorize?: false,
                   tenant: tenant
                 )
               )

      assert retained.status == :enabled
      assert retained.disable_warned_at == warned_at
    end)

    temporarily_unavailable(ctx, ctx.endpoint, fn ->
      assert {:error, _} = EndpointHealth.sweep(ctx.endpoint, ctx.attempt, tenant: tenant)
    end)

    temporarily_unavailable(ctx, ctx.inbound, fn ->
      assert {:error, _} = Ingress.counts(ctx.inbound, tenant: tenant, authorize?: false)
    end)
  end

  defp temporarily_unavailable(ctx, resource, fun) do
    original = table(resource)
    temporary = original <> "_unavailable"
    ctx.owner.query!("ALTER TABLE #{original} RENAME TO #{temporary}")

    try do
      fun.()
    after
      ctx.owner.query!("ALTER TABLE #{temporary} RENAME TO #{original}")
    end
  end

  defp assert_aggregate_counts(resource, tenant) do
    test_pid = self()
    listener = {__MODULE__, :aggregate, self()}
    repos = [AshHooks.Phase.repo(resource)]
    # The SQL boundary is observed on each real repository, including split reads.
    events =
      for repo <- repos,
          do: repo.config()[:telemetry_prefix] ++ [:query]

    :ok =
      :telemetry.attach_many(
        listener,
        Enum.uniq(events),
        fn _, _, metadata, _ ->
          if String.contains?(metadata.query, table(resource)),
            do: send(test_pid, {:window_sql, metadata.query})
        end,
        nil
      )

    try do
      result = Ingress.counts(resource, tenant: tenant, authorize?: false)
      queries = drain_window_sql([])
      assert queries != []
      assert Enum.any?(queries, &String.contains?(String.downcase(&1), "sum("))

      assert Enum.all?(queries, fn query ->
               query = String.downcase(query)
               String.contains?(query, "count(") or String.contains?(query, "sum(")
             end)

      result
    after
      :telemetry.detach(listener)
    end
  end

  defp drain_window_sql(acc) do
    receive do
      {:window_sql, query} -> drain_window_sql([query | acc])
    after
      0 -> acc
    end
  end

  def inbound_phases(ctx) do
    seeds =
      for tenant <- ["tenant_b", "tenant_a"] do
        env = %{
          tenant: tenant,
          name: :event,
          external_event_id: "event-" <> tenant,
          type_string: "event",
          payload: %{"type" => "event"},
          digest: "digest",
          scope: %{}
        }

        {:ok, true, row} = Ingress.ingest_delivery(ctx.inbound, env)
        {tenant, row, env}
      end

    for {tenant, row, env} <- seeds do
      assert {:ok, false, duplicate} = Ingress.ingest_delivery(ctx.inbound, env)
      assert duplicate.id == row.id
      assert {:ok, token, claimed} = Ingress.claim_delivery(ctx.inbound, row.id, tenant: tenant)
      assert claimed.tenant_id == tenant
      assert :ok = Ingress.renew(ctx.inbound, row.id, token, tenant: tenant)
      assert :ok = Ingress.mark_failed(ctx.inbound, row.id, token, "retry", false, tenant: tenant)
      assert {:ok, token, _} = Ingress.claim_delivery(ctx.inbound, row.id, tenant: tenant)
      assert :ok = Ingress.mark_processed(ctx.inbound, row.id, token, tenant: tenant)

      malformed =
        %{env | external_event_id: "malformed-" <> tenant, payload: %{}}
        |> Map.put(:decode_result, {:error, :malformed_payload})

      assert {:ok, true, bad} = Ingress.ingest_delivery(ctx.inbound, malformed)
      assert bad.status == :failed_permanent

      assert {:ok, %{records: rows}} =
               Ingress.list(ctx.inbound, tenant: tenant, authorize?: false)

      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort([row.id, bad.id])
      assert Enum.all?(rows, &(&1.tenant_id == tenant))
      assert {:ok, _} = Ingress.counts(ctx.inbound, tenant: tenant, authorize?: false)
      assert {:ok, 0} = Ingress.reap(ctx.inbound, tenant: tenant)
      assert {:ok, _} = Ingress.plan_legacy_identity_adoption(ctx.inbound, :event, tenant: tenant)

      assert {:ok, %{audit: audit}} =
               Ingress.adopt_legacy_identity(ctx.inbound, :event, tenant: tenant, quiesced?: true)

      assert Enum.sort(Enum.map(audit, & &1.before_key["id"])) == Enum.sort([row.id, bad.id])

      raw = Jason.encode!(%{type: "event", id: tenant})
      {:ok, key} = secret()
      signature = :crypto.mac(:hmac, :sha256, key, raw) |> Base.encode16(case: :lower)

      assert {:ok, :created, %{status: :processed} = processed} =
               Ingress.ingest(ctx.inbound, :event, raw, %{
                 tenant: tenant,
                 headers: %{"x-signature" => signature}
               })

      assert processed.tenant_id == tenant

      {:ok, true, recoverable} =
        Ingress.ingest_delivery(
          ctx.inbound,
          %{env | external_event_id: "recovery-" <> tenant}
        )

      {:ok, _, claimed} = Ingress.claim_delivery(ctx.inbound, recoverable.id, tenant: tenant)
      change_fixture(claimed, %{lease_expires_at: DateTime.add(DateTime.utc_now(), -60)}, tenant)
      assert {:ok, 1} = Ingress.reap(ctx.inbound, tenant: tenant)

      assert {:error, _} =
               Ingress.ingest(ctx.inbound, :event, "{}", %{tenant: tenant, signature: "bad"})

      assert {:ok,
              %{
                received: 4,
                processed: 3,
                duplicates: 1,
                failed_verification: 1,
                handler_failures: 1
              }} = assert_aggregate_counts(ctx.inbound, tenant)

      assert {:ok, %{records: all_rows}} =
               Ingress.list(ctx.inbound, tenant: tenant, authorize?: false)

      assert length(all_rows) == 5
      assert Enum.all?(all_rows, &(&1.tenant_id == tenant))

      assert {:ok, count} =
               Ingress.prune(ctx.inbound,
                 older_than: DateTime.add(DateTime.utc_now(), 60),
                 tenant: tenant
               )

      assert count == 4

      assert {:ok, %{records: [retained]}} =
               Ingress.list(ctx.inbound, tenant: tenant, authorize?: false)

      assert retained.tenant_id == tenant
      assert retained.status == :failed_verification

      assert retained.external_event_id ==
               "verify:" <> (:crypto.hash(:sha256, "{}") |> Base.encode16(case: :lower))
    end
  end

  def worker_phases(ctx) do
    start_oban(ctx, 0)

    receiver = RealReceiver.open!()
    on_exit(fn -> RealReceiver.close!(receiver) end)
    seeded = seed(ctx, RealReceiver.url(receiver))
    parent = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:row_security, :begin],
      fn _, _, metadata, _ -> send(parent, {:binding, self(), metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {tenant, _endpoint} <- seeded do
      {:ok, event} =
        AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

      assert {:ok, [%{status: :created}]} =
               Dispatcher.dispatch(ctx.emitter, :event, event,
                 tenant: tenant,
                 enqueue: {ctx.worker, :enqueue}
               )
    end

    for {tenant, endpoint} <- seeded do
      {:ok, %{records: [row]}} = Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      {:ok, args} =
        Ash.DataLayer.transaction(
          ctx.delivery,
          fn ->
            assert %{rows: [[args]]} =
                     ctx.repo.query!(
                       "SELECT args FROM row_security_oban.oban_jobs",
                       [],
                       log: false
                     )

            assert args["tenant"] == tenant
            assert args["delivery_pk"] == PrimaryKey.encode(row)
            assert args["endpoint_id"] == endpoint.id
            assert Enum.count(Map.keys(args), &String.contains?(&1, "tenant")) == 1
            args
          end,
          nil,
          %{type: :custom, tenant: tenant, metadata: %{}}
        )

      drain_bindings()

      result = ctx.worker.perform(struct(Oban.Job, args: args))

      assert result == :ok,
             inspect({result, Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)})

      bindings = drain_bindings()
      assert bindings != []
      assert Enum.any?(bindings, fn {pid, _} -> pid != parent end)

      assert Enum.all?(bindings, fn {_, binding} ->
               binding.tenant == tenant and binding.setting == args["tenant"]
             end)

      assert {:ok, %{records: [%{status: :succeeded, attempts: 1}]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert {:ok, %{records: [%{signing_key_ref: ref}]}} =
               OutboundAttempt.list(ctx.attempt, tenant: tenant, authorize?: false)

      assert ref == endpoint.secret_ref
    end

    retained =
      for {tenant, _endpoint} <- seeded do
        {:ok, %{records: [row]}} = Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)
        Map.fetch!(row, AshHooks.Info.payload_attribute(ctx.delivery))
      end

    received =
      for request <- RealReceiver.requests!(receiver),
          do: Base.decode64!(request["request_payload_base64"])

    assert Enum.sort(received) == Enum.sort(retained)
  end

  # These cases drive Oban itself; they exist only where the optional
  # dependency is compiled.
  if Code.ensure_loaded?(Oban) do
    alias Oban.Engines.Basic

    def oban_role_access(ctx) do
      for repo <- [ctx.repo, ctx.engine_repo] do
        assert %{rows: [[false, false]]} =
                 repo.query!(
                   "SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user"
                 )

        for table <- ["oban_jobs", "oban_peers"] do
          assert %{rows: [[true, true, true]]} =
                   repo.query!(
                     "SELECT relrowsecurity, relforcerowsecurity, relowner <> (SELECT oid FROM pg_roles WHERE rolname = current_user) FROM pg_class WHERE oid = $1::text::regclass",
                     ["row_security_oban." <> table],
                     log: false
                   )
        end
      end

      assert %{rows: [[true, true, false, false, false]]} =
               ctx.repo.query!("""
               SELECT has_table_privilege(current_user, 'row_security_oban.oban_jobs', 'SELECT'),
                      has_table_privilege(current_user, 'row_security_oban.oban_jobs', 'INSERT'),
                      has_table_privilege(current_user, 'row_security_oban.oban_jobs', 'UPDATE'),
                      has_table_privilege(current_user, 'row_security_oban.oban_jobs', 'DELETE'),
                      has_table_privilege(current_user, 'row_security_oban.oban_peers', 'SELECT')
               """)

      for resource <- ctx.resources do
        assert %{rows: [[false]]} =
                 ctx.engine_repo.query!(
                   "SELECT has_table_privilege(current_user, $1, 'SELECT')",
                   [table(resource)]
                 )
      end

      assert %{rows: [[nil]]} =
               ctx.engine_repo.query!(
                 "SELECT nullif(current_setting('ash_hooks_test.tenant', true), '')"
               )
    end

    def oban_runtime_isolation(ctx) do
      application = start_oban(ctx, 0)
      config = Oban.config(application)
      assert config.queues == []
      assert config.plugins == []
      assert config.stager == false
      assert {Oban.Peers.Isolated, [leader?: false]} = config.peer

      for {tenant, _endpoint} <- seed(ctx) do
        event = enqueue_event(ctx, tenant)

        assert {:ok, %{records: [delivery]}} =
                 Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

        # The second insert runs the real unique-job SELECT, without UPDATE privileges.
        assert :ok = ctx.worker.enqueue(delivery, event)
      end

      before = oban_rows(ctx)
      assert [[_, "tenant_a", "available", 0, nil], [_, "tenant_b", "available", 0, nil]] = before
      [[_a_id, _, _, _, _], [b_id, _, _, _, _]] = before

      assert %{rows: [[0]]} = ctx.repo.query!("SELECT count(*) FROM row_security_oban.oban_jobs")

      assert %{rows: [[0]]} =
               ctx.owner.query!("SELECT count(*) FROM row_security_oban.oban_peers")

      assert {:ok, args} =
               tenant_phase(ctx, "tenant_a", fn ->
                 assert %{rows: [[args]]} =
                          ctx.repo.query!("SELECT args FROM row_security_oban.oban_jobs")

                 assert args["tenant"] == "tenant_a"
                 args
               end)

      assert {:error, :enqueue_rollback} =
               tenant_phase(ctx, "tenant_a", fn ->
                 delivery = host_delivery(ctx, %{id: args["endpoint_id"]}, "tenant_a")
                 assert :ok = ctx.worker.enqueue(delivery, nil)
                 ctx.repo.rollback(:enqueue_rollback)
               end)

      assert oban_rows(ctx) == before

      assert {:ok, %{records: [_]}} =
               Delivery.list(ctx.delivery, tenant: "tenant_a", authorize?: false)

      error =
        assert_raise Postgrex.Error, fn ->
          tenant_phase(ctx, "tenant_a", fn ->
            Oban.insert(application, ctx.worker.new(Map.put(args, "tenant", "tenant_b")))
          end)
        end

      assert error.postgres.code == :insufficient_privilege

      error =
        assert_raise Postgrex.Error, fn ->
          Oban.drain_queue(application, queue: :webhooks)
        end

      # Oban retries a denied fetch inside the enclosing transaction. A retry
      # may report that PostgreSQL has already aborted that transaction.
      assert error.postgres.code in [:insufficient_privilege, :in_failed_sql_transaction]

      error =
        assert_raise Postgrex.Error, fn ->
          tenant_phase(ctx, "tenant_a", fn ->
            ctx.repo.query!(
              "UPDATE row_security_oban.oban_jobs SET state = 'executing', attempted_at = now() WHERE id = $1",
              [b_id]
            )
          end)
        end

      assert error.postgres.code == :insufficient_privilege
      assert oban_rows(ctx) == before
    end

    def oban_engine_delivery(ctx) do
      oban_role_access(ctx)
      receiver = RealReceiver.open!()
      on_exit(fn -> RealReceiver.close!(receiver) end)
      application = start_oban(ctx, 0)
      observe_oban_jobs(ctx)
      engine = start_oban(ctx, 1)
      assert_notifier_connected(application)
      assert_notifier_connected(engine)

      # Listen as the engine login, independently of either instance's name.
      listener =
        start_supervised!(
          {Postgrex.Notifications,
           ctx.engine_repo.config()
           |> Keyword.drop([:name, :pool, :pool_size])
           |> Keyword.put(:sync_connect, true)
           |> Keyword.put(:parameters, application_name: "ash_hooks_engine_listener")}
        )

      ref = Postgrex.Notifications.listen!(listener, "row_security_oban.oban_insert")
      engine_role = ctx.engine_role

      assert %{rows: [[^engine_role]]} =
               ctx.owner.query!(
                 "SELECT usename FROM pg_stat_activity WHERE application_name = 'ash_hooks_engine_listener'"
               )

      for {tenant, _endpoint} <- seed(ctx, RealReceiver.url(receiver)) do
        enqueue_event(ctx, tenant)

        assert_receive {:notification, ^listener, ^ref, "row_security_oban.oban_insert", payload},
                       5_000

        assert Jason.decode!(payload) == %{"queue" => "webhooks"}
      end

      for [id] <- ctx.owner.query!("SELECT id FROM row_security_oban.oban_jobs").rows do
        assert_receive {:row_security_job, ^id, :success}, 15_000
      end

      assert [
               [_, "tenant_a", "completed", 1, %NaiveDateTime{}],
               [_, "tenant_b", "completed", 1, %NaiveDateTime{}]
             ] = oban_rows(ctx)

      for tenant <- ["tenant_a", "tenant_b"] do
        assert {:ok, %{records: [%{status: :succeeded, attempts: 1}]}} =
                 Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)
      end

      assert length(RealReceiver.requests!(receiver)) == 2
      assert Oban.Peer.leader?(engine)
      name = inspect(engine)

      assert %{rows: [[^name]]} =
               ctx.owner.query!("SELECT name FROM row_security_oban.oban_peers")
    end

    def oban_tenant_shape(ctx, tenant) do
      receiver = RealReceiver.open!()
      on_exit(fn -> RealReceiver.close!(receiver) end)
      application = start_oban(ctx, 0)
      observe_oban_jobs(ctx)
      engine = start_oban(ctx, 1)
      assert_notifier_connected(application)
      assert_notifier_connected(engine)
      [{^tenant, _endpoint}] = seed(ctx, RealReceiver.url(receiver), [tenant])
      enqueue_event(ctx, tenant)
      [[id]] = ctx.owner.query!("SELECT id FROM row_security_oban.oban_jobs").rows
      assert_receive {:row_security_job, ^id, state}, 15_000
      assert state == :success
      text = to_string(tenant)
      assert [[^id, ^text, "completed", 1, %NaiveDateTime{}]] = oban_rows(ctx)

      assert {:ok, %{records: [row]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert row.status == :succeeded
      expected = if ctx.tenant_shape == :custom, do: parse_tenant(tenant), else: tenant
      expected = if is_atom(expected), do: to_string(expected), else: expected
      assert row.tenant_id == expected
      assert %{rows: [[0]]} = ctx.repo.query!("SELECT count(*) FROM #{table(ctx.delivery)}")
      assert length(RealReceiver.requests!(receiver)) == 1
    end

    defp assert_notifier_connected(instance, remaining \\ 100) do
      if Oban.Notifier.status(instance) in [:unknown, :isolated] and remaining > 0 do
        Process.sleep(50)
        assert_notifier_connected(instance, remaining - 1)
      else
        assert Oban.Notifier.status(instance) in [:solitary, :clustered]
      end
    end

    def oban_engine_retry(ctx) do
      receiver = RealReceiver.open!(status: 503, headers: %{"Retry-After" => "60"})
      on_exit(fn -> RealReceiver.close!(receiver) end)
      start_oban(ctx, 0)
      observe_oban_jobs(ctx)

      for {tenant, _endpoint} <- seed(ctx, RealReceiver.url(receiver)),
          do: enqueue_event(ctx, tenant)

      start_oban(ctx, 1)

      for [id] <- ctx.owner.query!("SELECT id FROM row_security_oban.oban_jobs").rows do
        assert_receive {:row_security_job, ^id, :snoozed}, 15_000
      end

      assert [
               [_, "tenant_a", "scheduled", 0, %NaiveDateTime{}],
               [_, "tenant_b", "scheduled", 0, %NaiveDateTime{}]
             ] = oban_rows(ctx)

      for tenant <- ["tenant_a", "tenant_b"] do
        assert {:ok,
                %{records: [%{status: :failed_retryable, attempts: 1, response_status: 503}]}} =
                 Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)
      end

      assert length(RealReceiver.requests!(receiver)) == 2
    end

    def oban_engine_maintenance(ctx) do
      start_oban(ctx, 0)

      for {tenant, _endpoint} <- seed(ctx), do: enqueue_event(ctx, tenant)

      {Oban, options} = Enum.fetch!(oban_children(ctx), 1)
      config = Oban.Config.new(options)

      ctx.owner.query!("""
      UPDATE row_security_oban.oban_jobs
      SET state = 'scheduled', scheduled_at = now() - interval '1 day'
      """)

      assert {:ok, staged} = Basic.stage_jobs(config, Oban.Job, limit: 10)
      assert length(staged) == 2

      ctx.owner.query!("""
      UPDATE row_security_oban.oban_jobs
      SET state = 'executing', attempted_at = now() - interval '1 day',
          attempt = CASE WHEN args->>'tenant' = 'tenant_b' THEN max_attempts ELSE 1 END
      """)

      assert {:ok, rescued} =
               Basic.rescue_jobs(config, Oban.Job, rescue_after: 60_000)

      assert Enum.sort(Enum.map(rescued, & &1.state)) == ["available", "discarded"]

      assert [
               [_, "tenant_a", "available", 1, %NaiveDateTime{}],
               [_, "tenant_b", "discarded", 20, %NaiveDateTime{}]
             ] = oban_rows(ctx)

      ctx.owner.query!("""
      UPDATE row_security_oban.oban_jobs
      SET state = 'completed' WHERE args->>'tenant' = 'tenant_a'
      """)

      ctx.owner.query!("""
      UPDATE row_security_oban.oban_jobs
      SET discarded_at = now() - interval '1 day' WHERE args->>'tenant' = 'tenant_b'
      """)

      assert {:ok, pruned} =
               Basic.prune_jobs(config, Oban.Job, max_age: 60, limit: 10)

      assert length(pruned) == 2
      assert oban_rows(ctx) == []
    end

    def oban_engine_errors(ctx) do
      receiver = RealReceiver.open!(status: 503)
      on_exit(fn -> RealReceiver.close!(receiver) end)
      start_oban(ctx, 0)
      observe_oban_jobs(ctx)

      for {tenant, _endpoint} <- seed(ctx, RealReceiver.url(receiver)),
          do: enqueue_event(ctx, tenant)

      # A real database rejection after the real 503 exercises the driver's
      # execution-error path. Ordinary HTTP retries snooze rather than error.
      ctx.owner.query!("""
      ALTER TABLE #{table(ctx.delivery)} ADD CONSTRAINT row_security_finalization
      CHECK (status <> 'failed_retryable')
      """)

      on_exit(fn ->
        ctx.owner.query!(
          "ALTER TABLE #{table(ctx.delivery)} DROP CONSTRAINT row_security_finalization"
        )
      end)

      # Seed the second trigger at its final allowed Oban attempt. The engine
      # must fetch it and discard it through its normal executor acknowledgment.
      ctx.owner.query!("""
      UPDATE row_security_oban.oban_jobs SET attempt = max_attempts - 1
      WHERE args->>'tenant' = 'tenant_b'
      """)

      start_oban(ctx, 1)

      [[a_id, _, _, _, _], [b_id, _, _, _, _]] = oban_rows(ctx)
      assert_receive {:row_security_job, ^a_id, :failure}, 15_000
      assert_receive {:row_security_job, ^b_id, :discard}, 15_000

      assert [
               [^a_id, "tenant_a", "retryable", 1, %NaiveDateTime{}],
               [^b_id, "tenant_b", "discarded", 20, %NaiveDateTime{}]
             ] = oban_rows(ctx)

      assert %{rows: [[1], [1]]} =
               ctx.owner.query!(
                 "SELECT cardinality(errors) FROM row_security_oban.oban_jobs ORDER BY args->>'tenant'"
               )

      assert length(RealReceiver.requests!(receiver)) == 2
    end

    defp tenant_phase(ctx, tenant, fun) do
      Ash.DataLayer.transaction(ctx.delivery, fun, nil, %{
        type: :custom,
        tenant: tenant,
        metadata: %{}
      })
    end

    defp enqueue_event(ctx, tenant) do
      {:ok, event} =
        AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

      assert {:ok, [%{status: :created}]} =
               Dispatcher.dispatch(ctx.emitter, :event, event,
                 tenant: tenant,
                 enqueue: {ctx.worker, :enqueue}
               )

      event
    end

    defp oban_rows(ctx) do
      ctx.owner.query!("""
      SELECT id, args->>'tenant', state, attempt, attempted_at
      FROM row_security_oban.oban_jobs ORDER BY args->>'tenant'
      """).rows
    end

    defp observe_oban_jobs(ctx) do
      parent = self()
      engine = Module.concat(ctx.namespace, :ObanEngine)
      handler = {__MODULE__, make_ref()}

      :telemetry.attach_many(
        handler,
        [[:oban, :job, :stop], [:oban, :job, :exception]],
        fn _, _, %{conf: %{name: ^engine}, job: job, state: state}, _ ->
          send(parent, {:row_security_job, job.id, state})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end
  end

  def driver_state_phases(ctx) do
    receiver = RealReceiver.open!(status: 410)
    on_exit(fn -> RealReceiver.close!(receiver) end)

    for {tenant, endpoint} <- seed(ctx, RealReceiver.url(receiver)) do
      {:ok, row} = create_driver_row(ctx, tenant, endpoint)

      config = [
        deliveries: ctx.delivery,
        endpoints: ctx.endpoint,
        attempts: ctx.attempt,
        secret_resolver: {__MODULE__, :secret},
        destination_policy: {__MODULE__, :allow},
        http_opts: [validate_destination: false]
      ]

      assert :ok =
               Delivery.run(
                 %{"delivery_pk" => PrimaryKey.encode(row), "tenant" => tenant},
                 config
               )

      assert {:ok, %{records: [%{status: :dead_letter, last_error: "gone_410"}]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert {:ok, %{records: [%{response_status: 410, tenant_id: ^tenant}]}} =
               OutboundAttempt.list(ctx.attempt, tenant: tenant, authorize?: false)

      assert {:ok, :ok} =
               Ash.transact(
                 ctx.endpoint,
                 fn ->
                   current =
                     Ash.get!(ctx.endpoint, endpoint.id,
                       tenant: tenant,
                       authorize?: false,
                       context: %{data_layer: %{repo: ctx.repo}}
                     )

                   refute Endpoint.enabled?(current)
                   assert current.secret_first_used_at != nil
                   :ok
                 end,
                 tenant: tenant
               )

      {:ok, exhausted} = create_driver_row(ctx, tenant, endpoint)
      exhausted = change_fixture(exhausted, %{attempts: 10}, tenant)

      assert :ok =
               Delivery.run(
                 %{"delivery_pk" => PrimaryKey.encode(exhausted), "tenant" => tenant},
                 config
               )

      assert {:ok, %{records: rows}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert Enum.any?(rows, &(&1.id == exhausted.id and &1.last_error == "attempt_ceiling"))
      assert Enum.all?(rows, &(&1.tenant_id == tenant))
    end

    assert length(RealReceiver.requests!(receiver)) == 2
  end

  defp drain_bindings(acc \\ []) do
    receive do
      {:binding, pid, metadata} -> drain_bindings([{pid, metadata} | acc])
    after
      0 -> acc
    end
  end

  def struct_tenant(ctx) do
    seeded = Map.new(seed(ctx))
    tenant = %AshHooks.Test.RowSecurityTenant{id: "tenant_a"}

    assert {:ok, [endpoint]} =
             AshHooks.Phase.run(ctx.endpoint, tenant, fn query ->
               Ash.read(query, authorize?: false, tenant: tenant)
             end)

    assert endpoint.id == seeded["tenant_a"].id
    split = %{tenant | split: ctx.subscription}

    # A phase that ran would return the operation's integer instead.
    assert {:error, :tenancy_mismatch} =
             AshHooks.Phase.run(
               [ctx.endpoint, ctx.subscription],
               split,
               &System.unique_integer/0
             )
  end

  def unbound_access(ctx) do
    seed(ctx)
    assert %{rows: [[2]]} = ctx.owner.query!("SELECT count(*) FROM #{table(ctx.endpoint)}")

    assert %{rows: [[false, false]]} =
             ctx.repo.query!(
               "SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user"
             )

    for resource <- ctx.resources do
      assert %{rows: [[true, true, true]]} =
               ctx.repo.query!(
                 "SELECT relrowsecurity, relforcerowsecurity, relowner <> (SELECT oid FROM pg_roles WHERE rolname = current_user) FROM pg_class WHERE oid = $1::text::regclass",
                 [table(resource)],
                 log: false
               )
    end

    assert %{rows: [[0]]} = ctx.repo.query!("SELECT count(*) FROM #{table(ctx.endpoint)}")
    assert %{rows: [[0]]} = ctx.read_repo.query!("SELECT count(*) FROM #{table(ctx.endpoint)}")

    assert %{rows: [[nil]]} =
             ctx.repo.query!("SELECT nullif(current_setting('ash_hooks_test.tenant', true), '')")
  end

  def tracer_context(ctx) do
    {context, parent} = trace_context()

    assert_raise RuntimeError, "traced failure", &traced_failure/0

    for {tenant, endpoint} <- seed(ctx) do
      {:ok, row} = create_driver_row(ctx, tenant, endpoint)

      assert :ok =
               Delivery.run(%{"delivery_pk" => PrimaryKey.encode(row), "tenant" => tenant},
                 deliveries: ctx.delivery,
                 endpoints: ctx.endpoint,
                 destination_policy: fn _, _ -> :deny end
               )

      assert_receive {:span, %{pid: child, context: ^context}} when child != parent

      assert {:error, :endpoint_not_live} =
               Delivery.test_send(struct(ctx.endpoint, id: Ash.UUID.generate()),
                 declaration: {ctx.emitter, :event},
                 occurred_at: AshHooks.TestPayload.occurred_at(),
                 tenant: tenant
               )
    end
  end

  @spec traced_failure() :: no_return()
  defp traced_failure do
    Ash.Tracer.span :custom, "row security tracer", Application.get_env(:ash, :tracer) do
      raise "traced failure"
    end
  end

  def tracer_deadline(ctx) do
    {context, parent} = trace_context()
    receiver = RealReceiver.open!(delay: 2)
    on_exit(fn -> RealReceiver.close!(receiver) end)

    for {tenant, endpoint} <- seed(ctx, RealReceiver.url(receiver)) do
      {:ok, row} = create_driver_row(ctx, tenant, endpoint)
      started = System.monotonic_time(:millisecond)

      assert :ok =
               Delivery.run(%{"delivery_pk" => PrimaryKey.encode(row), "tenant" => tenant},
                 deliveries: ctx.delivery,
                 endpoints: ctx.endpoint,
                 secret_resolver: {__MODULE__, :secret},
                 destination_policy: {__MODULE__, :allow},
                 http_opts: [validate_destination: false],
                 max_attempts: 1,
                 attempt_timeout: 500,
                 finalization_allowance: 2000
               )

      assert System.monotonic_time(:millisecond) - started < 2000
      spans = drain_spans()
      children = spans |> Enum.reject(&(&1.pid == parent)) |> Enum.map(& &1.pid) |> Enum.uniq()
      assert length(children) == 2
      assert Enum.all?(spans, &(&1.context == context))

      assert {:ok, %{records: rows}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert [%{id: id, status: :dead_letter, last_error: "attempt_timeout"}] = rows
      assert id == row.id
    end
  end

  defp drain_spans(acc \\ []) do
    receive do
      {:span, metadata} -> drain_spans([metadata | acc])
    after
      0 -> acc
    end
  end

  defp trace_context do
    previous = Application.get_env(:ash, :tracer)
    Application.put_env(:ash, :tracer, RowSecurityTracer)
    on_exit(fn -> Application.put_env(:ash, :tracer, previous) end)
    capture_spans()
  end

  defp capture_spans do
    context = make_ref()
    RowSecurityTracer.set_span_context(context)
    parent = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:row_security, :span],
      fn _, _, metadata, _ -> send(parent, {:span, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {context, parent}
  end

  defp create_driver_row(ctx, tenant, endpoint) do
    Ash.DataLayer.transaction(
      ctx.delivery,
      fn ->
        Ash.create!(
          ctx.delivery,
          delivery_input(ctx, endpoint.id, Ash.UUID.generate()),
          action: :dispatch,
          authorize?: false,
          tenant: tenant
        )
      end,
      nil,
      %{type: :custom, metadata: %{}, tenant: tenant}
    )
  end

  def source_phases(ctx) do
    alias AshHooks.InboundSource
    kind = {:standard_webhooks, :v1}
    now = DateTime.utc_now()

    for tenant <- ["tenant_b", "tenant_a"] do
      assert {:ok, source, _} =
               InboundSource.create_source(ctx.source, %{source: :event, provider: :checked},
                 tenant: tenant,
                 generate: kind
               )

      assert {:ok, resolved} = Ingress.resolve_source(ctx.source_inbound, :event, tenant: tenant)
      assert resolved.record.tenant_id == tenant
      assert hd(resolved.keys).tenant == tenant
      assert {:ok, rolled, _} = InboundSource.roll_secret(source, tenant: tenant, generate: kind)
      assert {:ok, reissued, disclosure} = InboundSource.reissue_secret(rolled, tenant: tenant)
      raw = Jason.encode!(%{"type" => "event", "id" => tenant})
      "whsec_" <> encoded = disclosure
      signature = :crypto.mac(:hmac, :sha256, Base.decode64!(encoded), raw)
      signature = Base.encode16(signature, case: :lower)

      assert {:ok, :created, %{status: :processed, tenant_id: ^tenant}} =
               Ingress.ingest(ctx.source_inbound, :event, raw, %{
                 tenant: tenant,
                 headers: %{"x-signature" => signature}
               })

      other_tenant = if tenant == "tenant_a", do: "tenant_b", else: "tenant_a"

      assert {:error, %RolledUnderneath{}} =
               InboundSource.recover_secret(reissued, tenant: other_tenant, kind: kind)

      assert :ok = ctx.custodian.destroy(reissued.secret_ref, tenant)

      assert {:ok, recovered, _} =
               InboundSource.recover_secret(reissued, tenant: tenant, kind: kind)

      assert recovered.tenant_id == tenant
      assert recovered.previous_secret_ref == reissued.previous_secret_ref
      assert recovered.previous_secret_retired_at == reissued.previous_secret_retired_at

      assert {:ok, scheduled} =
               InboundSource.schedule_previous_retirement(recovered, now,
                 tenant: tenant,
                 now: now
               )

      assert {:ok, 1} =
               InboundSource.expire_previous_secrets(ctx.source, tenant: tenant, now: now)

      assert {:ok, _} = InboundSource.expire_previous_secret(scheduled, tenant: tenant)
      assert {:ok, paused} = InboundSource.pause(source, tenant: tenant)
      assert paused.paused
      assert {:ok, active} = InboundSource.unpause(paused, tenant: tenant)
      refute active.paused
      {public, _} = :crypto.generate_key(:eddsa, :ed25519)

      assert {:ok, _} =
               InboundSource.register_public_key(active, public, tenant: tenant, kind: :ed25519)

      env = %{
        tenant: tenant,
        name: :event,
        external_event_id: "unadopted-" <> tenant,
        type_string: "event",
        payload: %{"type" => "event"},
        digest: "digest",
        scope: %{}
      }

      assert {:ok, true, old} = Ingress.ingest_delivery(ctx.source_inbound, env)

      assert {:error, :lease_held} =
               Ingress.claim_delivery(ctx.source_inbound, old.id, tenant: tenant)

      assert {:ok, 0} = Ingress.reap(ctx.source_inbound, tenant: tenant)

      assert {:ok, %{driven: 1, remaining: 0}} =
               InboundSource.adopt_provider_alias(ctx.source, :event, :checked,
                 tenant: tenant,
                 expected_provider: AshHooks.Test.RowSecurityProvider
               )

      assert {:ok, %{records: rows}} =
               Ingress.list(ctx.source_inbound, tenant: tenant, authorize?: false)

      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.tenant_id == tenant and &1.status == :processed))
    end
  end

  def issuing_phases(ctx) do
    for tenant <- ["tenant_b", "tenant_a"] do
      assert {:ok, owner, _} =
               Endpoint.create_with_key(
                 ctx.custody_owner,
                 %{url: "https://hooks.example.test/hook"},
                 tenant: tenant,
                 generate: {:standard_webhooks, :v1}
               )

      assert {:ok, rolled, _} =
               Endpoint.roll_secret(owner, tenant: tenant, generate: {:standard_webhooks, :v1a})

      assert {:ok, reissued, _} = Endpoint.reissue_secret(rolled, tenant: tenant)
      assert reissued.tenant_id == tenant

      assert {:ok, byte_owner} =
               Ash.DataLayer.transaction(
                 ctx.custody_owner,
                 fn ->
                   Ash.create!(
                     ctx.custody_owner,
                     %{url: "https://hooks.example.test/byte", secret_ref: "byte-" <> tenant},
                     tenant: tenant,
                     authorize?: false,
                     context: %{data_layer: %{repo: ctx.repo}}
                   )
                 end,
                 nil,
                 %{type: :custom, metadata: %{}, tenant: tenant}
               )

      assert {:ok, adopted} = Endpoint.adopt_keys(byte_owner, tenant: tenant)
      assert adopted.secret_kind == {:standard_webhooks, :v1}
      assert adopted.tenant_id == tenant
      assert {:ok, ^adopted} = Endpoint.adopt_keys(adopted, tenant: tenant)
    end
  end

  def registry_phases(ctx) do
    kind = {:standard_webhooks, :v1}

    seeded =
      for tenant <- ["tenant_b", "tenant_a"] do
        {:ok, issued} =
          Transitions.issue(ctx.custody_owner, kind, tenant: tenant)

        assert :ok = ctx.custodian.store(issued.ref, :binary.copy(<<42>>, 32), tenant, kind)

        {:ok, owner} =
          Ash.DataLayer.transaction(
            ctx.custody_owner,
            fn ->
              ctx.custody_owner
              |> Ash.Changeset.for_create(
                :create,
                %{url: "https://hooks.example.test/hook", secret_ref: issued.ref},
                tenant: tenant,
                authorize?: false
              )
              |> Ash.Changeset.force_change_attribute(:secret_kind, kind)
              |> Ash.create!(authorize?: false)
            end,
            nil,
            %{type: :custom, metadata: %{}, tenant: tenant}
          )

        {tenant, issued, owner}
      end

    for {tenant, issued, owner} <- seeded do
      assert {:ok, attached} =
               Transitions.attach(ctx.custody_owner, issued.ref, tenant: tenant)

      assert attached.tenant_id == tenant
      operator_scope = %{tenant: tenant, actor: %{id: "operator"}}

      assert {:ok, []} = AshHooks.KeyRegistry.pending(ctx.registry, scope: operator_scope)

      assert {:error, :not_destroy_failed} =
               AshHooks.KeyRegistry.rearm(ctx.registry, issued.ref, tenant: tenant)

      assert {:ok, %{retired: 0, destroyed: 0}} =
               AshHooks.KeyRegistry.sweep(ctx.registry, tenant: tenant)

      assert {:ok, _} = Endpoint.expire_previous_secrets(ctx.custody_owner, tenant: tenant)
      assert owner.secret_ref == issued.ref

      assert {:ok, 0} =
               AshHooks.KeyRegistry.prune(ctx.registry,
                 before: DateTime.utc_now(),
                 tenant: tenant
               )

      assert {:ok, rolled} =
               Endpoint.roll_secret(owner, new_secret_ref: "next-" <> tenant, tenant: tenant)

      assert rolled.previous_secret_ref == issued.ref
      assert rolled.previous_secret_kind == kind
      now = DateTime.utc_now()

      assert {:ok, scheduled} =
               Endpoint.schedule_previous_retirement(rolled, now, tenant: tenant, now: now)

      assert scheduled.previous_secret_ref == issued.ref

      assert {:ok, 1} =
               Endpoint.expire_previous_secrets(ctx.custody_owner, tenant: tenant, now: now)

      assert {:ok, %{retired: 0, destroyed: 1}} =
               AshHooks.KeyRegistry.sweep(ctx.registry, tenant: tenant)

      {:ok, replacement} =
        Transitions.issue(ctx.custody_owner, kind, tenant: tenant)

      assert :ok = ctx.custodian.store(replacement.ref, :binary.copy(<<42>>, 32), tenant, kind)
      change_fixture(rolled, %{secret_ref: replacement.ref, secret_kind: kind}, tenant)

      assert {:ok, %{ref: ref}} =
               Transitions.attach(ctx.custody_owner, replacement.ref, tenant: tenant)

      assert ref == replacement.ref

      assert {:ok, :ok} =
               Ash.DataLayer.transaction(
                 ctx.custody_owner,
                 fn ->
                   Ash.destroy(owner,
                     authorize?: false,
                     tenant: tenant,
                     context: %{data_layer: %{repo: ctx.repo}}
                   )
                 end,
                 nil,
                 %{type: :custom, metadata: %{}, tenant: tenant}
               )

      assert {:ok, %{retired: 1, destroyed: 1, destroy_failed: 0}} =
               AshHooks.KeyRegistry.sweep(ctx.registry, tenant: tenant)

      assert {:ok, 2} =
               AshHooks.KeyRegistry.prune(ctx.registry,
                 before: DateTime.add(DateTime.utc_now(), 60),
                 tenant: tenant
               )

      {:ok, failed} =
        Transitions.issue(ctx.custody_owner, kind, tenant: tenant)

      assert :ok =
               ctx.custodian.store(failed.ref, :binary.copy(<<42>>, 32), "other-" <> tenant, kind)

      assert {:ok, %{retired: 1, destroyed: 0, destroy_failed: 1}} =
               AshHooks.KeyRegistry.sweep(ctx.registry,
                 tenant: tenant,
                 now: DateTime.add(DateTime.utc_now(), 3600)
               )

      assert {:error, %Forbidden{}} =
               AshHooks.KeyRegistry.pending(ctx.registry, tenant: tenant, actor: %{id: "reader"})

      assert {:error, %Spark.Options.ValidationError{key: :authorize?}} =
               AshHooks.KeyRegistry.pending(ctx.registry, tenant: tenant, authorize?: :invalid)

      assert {:ok, [pending]} = AshHooks.KeyRegistry.pending(ctx.registry, scope: operator_scope)
      failed_ref = failed.ref

      assert {:ok, [%{ref: ^failed_ref}]} =
               AshHooks.KeyRegistry.pending(ctx.registry, tenant: tenant, authorize?: false)

      assert pending.ref == failed.ref
      assert pending.tenant_id == tenant
      assert {:ok, rearmed} = AshHooks.KeyRegistry.rearm(ctx.registry, failed.ref, tenant: tenant)
      assert rearmed.destroy_generation == pending.destroy_generation + 1
      assert rearmed.state == :retired
      assert {:ok, []} = AshHooks.KeyRegistry.pending(ctx.registry, scope: operator_scope)
    end
  end

  defp change_fixture(row, attrs, tenant) do
    changeset =
      row
      |> Ash.Changeset.for_update(:update, %{}, tenant: tenant, authorize?: false)
      |> Ash.Changeset.force_change_attributes(attrs)

    {:ok, changed} =
      Ash.DataLayer.transaction(
        row.__struct__,
        fn ->
          Ash.update!(changeset,
            authorize?: false,
            context: %{data_layer: %{repo: repo(row.__struct__, :mutate)}}
          )
        end,
        nil,
        %{type: :custom, metadata: %{}, tenant: tenant}
      )

    changed
  end

  def joined_phase_error(ctx, failure) do
    for {tenant, endpoint} <- seed(ctx) do
      assert {:ok, [first, second]} =
               Ash.DataLayer.transaction(
                 ctx.delivery,
                 fn ->
                   first = host_delivery(ctx, endpoint, tenant)
                   assert_pre_write_error(ctx, tenant, failure)
                   second = host_delivery(ctx, endpoint, tenant)
                   [first.id, second.id]
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )

      assert {:ok, %{records: rows}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort([first, second])
      assert Enum.all?(rows, &(&1.tenant_id == tenant))
    end
  end

  defp assert_pre_write_error(ctx, tenant, :refusal) do
    assert {:error, :not_destroy_failed} =
             AshHooks.KeyRegistry.rearm(ctx.registry, "missing", tenant: tenant)
  end

  defp assert_pre_write_error(ctx, tenant, :read_error) do
    assert {:error, _error} =
             AshHooks.Phase.run(ctx.delivery, tenant, fn query ->
               query
               |> Ash.Query.add_error("read refused")
               |> Ash.read(authorize?: false, tenant: tenant)
             end)
  end

  def joined_write_failure(ctx) do
    for {tenant, endpoint} <- seed(ctx) do
      failed_event = Ash.UUID.generate()
      host_event = Ash.UUID.generate()

      assert {:error, _error} =
               Ash.DataLayer.transaction(
                 ctx.delivery,
                 fn ->
                   host_delivery(ctx, endpoint, tenant, host_event)

                   failing_package_write(ctx, endpoint, tenant, failed_event)

                   :host_continued
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )

      assert_receive {:written_events, events}
      assert Enum.sort(events) == Enum.sort([host_event, failed_event])

      assert {:ok, %{records: []}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)
    end
  end

  def joined_prune_failure(ctx) do
    for {tenant, endpoint} <- seed(ctx) do
      row = host_delivery(ctx, endpoint, tenant)

      assert :ok =
               Delivery.run(%{"delivery_pk" => PrimaryKey.encode(row), "tenant" => tenant},
                 deliveries: ctx.delivery,
                 endpoints: ctx.endpoint,
                 attempts: ctx.attempt,
                 destination_policy: fn _, _ -> :deny end
               )
    end

    attempts = table(ctx.attempt)
    deliveries = table(ctx.delivery)

    if ctx.layer == AshPostgres.DataLayer do
      ctx.owner.query!(
        "CREATE FUNCTION row_security_history_abort() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NOT EXISTS (SELECT 1 FROM #{deliveries} WHERE tenant_id = OLD.tenant_id) THEN RAISE EXCEPTION 'history retained after delivery deletion'; END IF; RETURN OLD; END $$",
        [],
        log: false
      )

      ctx.owner.query!(
        "CREATE TRIGGER row_security_history_abort BEFORE DELETE ON #{attempts} FOR EACH ROW EXECUTE FUNCTION row_security_history_abort()",
        [],
        log: false
      )

      on_exit(fn ->
        ctx.owner.query!("DROP TRIGGER IF EXISTS row_security_history_abort ON #{attempts}", [],
          log: false
        )

        ctx.owner.query!("DROP FUNCTION IF EXISTS row_security_history_abort()", [], log: false)
      end)
    else
      ctx.owner.query!(
        "CREATE TRIGGER row_security_history_abort BEFORE DELETE ON #{attempts} WHEN NOT EXISTS (SELECT 1 FROM #{deliveries} WHERE tenant_id = OLD.tenant_id) BEGIN SELECT RAISE(ABORT, 'history retained after delivery deletion'); END",
        [],
        log: false
      )

      on_exit(fn ->
        ctx.owner.query!("DROP TRIGGER IF EXISTS row_security_history_abort", [], log: false)
      end)
    end

    for tenant <- ["tenant_a", "tenant_b"] do
      assert {:error, _} =
               Ash.DataLayer.transaction(
                 ctx.delivery,
                 fn ->
                   Delivery.prune(ctx.delivery,
                     attempts: ctx.attempt,
                     tenant: tenant,
                     older_than: DateTime.add(DateTime.utc_now(), 60)
                   )

                   :host_continued
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )

      assert {:ok, %{records: [_]}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert {:ok, %{records: [_]}} =
               OutboundAttempt.list(ctx.attempt, tenant: tenant, authorize?: false)
    end
  end

  defp failing_package_write(ctx, endpoint, tenant, event_uuid) do
    AshHooks.Phase.run(ctx.delivery, tenant, fn ->
      ctx.delivery
      |> Ash.Changeset.for_create(:dispatch, delivery_input(ctx, endpoint.id, event_uuid),
        authorize?: false,
        tenant: tenant
      )
      |> Ash.Changeset.after_action(fn _changeset, _row -> fail_after_write(ctx, tenant) end)
      |> Ash.create(authorize?: false, rollback_on_error?: true)
    end)
  end

  defp fail_after_write(ctx, tenant) do
    {:ok, %{records: rows}} = Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)
    send(self(), {:written_events, Enum.map(rows, & &1.event_uuid)})
    {:error, "failure after package write"}
  end

  defp host_delivery(ctx, endpoint, tenant, event_uuid \\ Ash.UUID.generate()) do
    Ash.create!(ctx.delivery, delivery_input(ctx, endpoint.id, event_uuid),
      action: :dispatch,
      authorize?: false,
      tenant: tenant
    )
  end

  defp delivery_input(ctx, endpoint_id, event_uuid) do
    %{
      event_uuid: event_uuid,
      event_type: "event",
      payload: AshHooks.TestPayload.wire(:event, "{}", 3),
      payload_version: 3,
      dispatch_source: OutboundBinding.source(ctx.emitter, :event, ctx.endpoint),
      endpoint_id: endpoint_id
    }
  end

  def transaction_lifetime(ctx) do
    seeded = seed(ctx)
    parent = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:row_security, :begin],
      fn _, _, metadata, _ -> send(parent, {:binding, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {tenant, endpoint} <- seeded do
      assert {:ok, :ok} =
               Ash.DataLayer.transaction(
                 ctx.endpoint,
                 fn ->
                   assert {:ok, %{records: []}} =
                            Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

                   assert {:ok, rolled} =
                            Endpoint.roll_secret(endpoint,
                              new_secret_ref: "next-" <> tenant,
                              tenant: tenant
                            )

                   assert rolled.tenant_id == tenant
                   :ok
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )

      assert_receive {:binding, %{tenant: ^tenant, setting: ^tenant}}
      refute_receive {:binding, _}, 20

      assert %{rows: [[nil]]} =
               ctx.repo.query!(
                 "SELECT nullif(current_setting('ash_hooks_test.tenant', true), '')"
               )

      assert {:error, :intentional_rollback} =
               Ash.DataLayer.transaction(
                 ctx.delivery,
                 fn ->
                   Ash.create!(
                     ctx.delivery,
                     delivery_input(ctx, endpoint.id, Ash.UUID.generate()),
                     action: :dispatch,
                     authorize?: false,
                     tenant: tenant
                   )

                   Ash.DataLayer.rollback(ctx.delivery, :intentional_rollback)
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )

      assert_receive {:binding, %{tenant: ^tenant, setting: ^tenant}}

      assert %{rows: [[nil]]} =
               ctx.repo.query!(
                 "SELECT nullif(current_setting('ash_hooks_test.tenant', true), '')"
               )

      assert {:ok, %{records: []}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

      assert_receive {:binding, %{tenant: ^tenant, setting: ^tenant}}
    end
  end

  def inline_refusal(ctx) do
    for {tenant, _endpoint} <- seed(ctx) do
      assert {:ok, :ok} =
               Ash.DataLayer.transaction(
                 ctx.delivery,
                 fn ->
                   assert_inline_refusal(ctx, tenant)
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )
    end
  end

  defp assert_inline_refusal(ctx, tenant) do
    {:ok, event} =
      AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

    enqueue = fn row, _event ->
      Delivery.run(%{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(row)},
        deliveries: ctx.delivery,
        endpoints: ctx.endpoint,
        attempt_timeout: 50,
        finalization_allowance: 50
      )
    end

    assert {:ok, [%{status: :enqueue_failed}]} =
             Dispatcher.dispatch(ctx.emitter, :event, event,
               tenant: tenant,
               enqueue: enqueue,
               enqueue_key: "inline"
             )

    query = Ash.Query.set_context(ctx.delivery, %{data_layer: %{repo: ctx.repo}})

    assert [%{status: :enqueue_failed, attempts: 0, last_error: "inside_transaction"}] =
             Ash.read!(query, authorize?: false, tenant: tenant)

    :ok
  end

  def joined_enqueue_rollback(ctx) do
    seeded = seed(ctx)

    for {tenant, _endpoint} <- seeded do
      assert {:error, _} =
               Ash.transact(
                 ctx.delivery,
                 fn ->
                   assert_inline_refusal(ctx, tenant)
                   Ash.DataLayer.rollback(ctx.delivery, :host_rollback)
                 end,
                 tenant: tenant
               )

      assert {:ok, %{records: []}} =
               Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)
    end
  end

  def inherited_refusal(ctx, operation) do
    seeded = seed(ctx)

    for {tenant, _endpoint} <- seeded do
      {:ok, event} =
        AshHooks.TestPayload.event(type: :event, body: Jason.encode!(%{tenant: tenant}))

      assert {:ok, [%{status: :deferred}]} =
               Dispatcher.dispatch(ctx.emitter, :event, event, tenant: tenant)
    end

    for {tenant, endpoint} <- seeded do
      assert {:ok, :ok} =
               Ash.transact(
                 ctx.delivery,
                 fn ->
                   assert_inherited_refusal(ctx, tenant, endpoint, operation)
                 end,
                 tenant: tenant
               )
    end
  end

  defp assert_inherited_refusal(ctx, tenant, endpoint, operation) do
    assert {:ok, %{records: [row]}} =
             Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

    parent = self()

    enqueue = fn candidate, _event ->
      result =
        Delivery.run(
          %{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(candidate)},
          deliveries: ctx.delivery,
          endpoints: ctx.endpoint,
          attempt_timeout: 50,
          finalization_allowance: 50
        )

      send(parent, {:inline_driver_result, candidate.id, result})
      result
    end

    refusal_operation(operation, ctx, tenant, endpoint, row, enqueue)

    assert {:ok, %{records: [pending]}} =
             Delivery.list(ctx.delivery, tenant: tenant, authorize?: false)

    assert pending.tenant_id == tenant
    assert pending.endpoint_id == endpoint.id

    # a created replay row's refused enqueue is marked as dispatch marks it
    assert pending.status ==
             if(operation == :event_replay_missing, do: :enqueue_failed, else: :pending)

    assert pending.attempts == 0
    assert pending.enqueue_token == nil
    assert pending.enqueue_lease_expires_at == nil

    if operation in [:reconcile, :public_reconcile, :event_replay_missing],
      do: assert(pending.last_error == "inside_transaction")

    if operation != :worker do
      id = pending.id
      assert_receive {:inline_driver_result, ^id, {:error, :inside_transaction}}
    end

    :ok
  end

  defp refusal_operation(:resend, ctx, tenant, _endpoint, row, enqueue) do
    terminal = change_fixture(row, %{status: :dead_letter}, tenant)

    assert {:ok,
            %{
              status: :resent,
              delivery: %{status: :pending},
              enqueue: {:error, "inside_transaction"}
            }} =
             Delivery.resend(terminal,
               endpoints: ctx.endpoint,
               requested_by: "operator",
               tenant: tenant,
               enqueue: enqueue
             )
  end

  defp refusal_operation(:delivery_replay, ctx, tenant, _endpoint, row, enqueue) do
    change_fixture(row, %{status: :dead_letter}, tenant)

    assert {:ok, %{resent: 1, skipped: 0}} =
             Delivery.replay(ctx.delivery,
               endpoints: ctx.endpoint,
               requested_by: "operator",
               status: [:dead_letter],
               tenant: tenant,
               enqueue: enqueue
             )
  end

  defp refusal_operation(operation, ctx, tenant, endpoint, row, enqueue)
       when operation in [:event_replay, :event_replay_missing] do
    if operation == :event_replay_missing do
      Ash.destroy!(row, authorize?: false, tenant: tenant)
    else
      change_fixture(row, %{status: :dead_letter}, tenant)
    end

    # the driver's refusal is an enqueue failure: reported, never counted,
    # in one classified form for created and re-armed rows alike
    expected = %{
      created: 0,
      re_sent: 0,
      skipped: 0,
      errors: [{:enqueue_failed, "inside_transaction"}]
    }

    assert {:ok, ^expected} =
             OutboundEvent.replay(ctx.event_log, endpoint,
               deliveries: ctx.delivery,
               endpoints: ctx.endpoint,
               declaration: {ctx.emitter, :event},
               event_type: "event",
               requested_by: "operator",
               tenant: tenant,
               enqueue: enqueue,
               enqueue_key: "inline"
             )
  end

  defp refusal_operation(operation, ctx, tenant, _endpoint, _row, enqueue)
       when operation in [:reconcile, :public_reconcile] do
    module = if operation == :reconcile, do: Dispatcher, else: AshHooks

    assert {:ok, [%{status: :enqueue_failed, error: "inside_transaction"}]} =
             module.reconcile_pending(ctx.emitter, :event,
               tenant: tenant,
               enqueue: enqueue,
               enqueue_key: "inline",
               older_than: DateTime.add(DateTime.utc_now(), 60)
             )
  end

  defp refusal_operation(:worker, ctx, tenant, _endpoint, row, _enqueue) do
    assert {:error, :inside_transaction} =
             ctx.worker.perform(
               struct(Oban.Job,
                 args: %{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(row)}
               )
             )
  end

  def driver_refusal(ctx) do
    for tenant <- ["tenant_b", "tenant_a"] do
      assert {:ok, :ok} =
               Ash.DataLayer.transaction(
                 ctx.delivery,
                 fn ->
                   assert_driver_refusal(ctx, tenant)
                 end,
                 nil,
                 %{type: :custom, tenant: tenant, metadata: %{}}
               )
    end
  end

  defp assert_driver_refusal(ctx, tenant) do
    assert Ash.DataLayer.in_transaction?(ctx.delivery)

    row =
      Ash.create!(
        ctx.delivery,
        delivery_input(ctx, Ash.UUID.generate(), Ash.UUID.generate()),
        action: :dispatch,
        authorize?: false,
        tenant: tenant
      )

    query = Ash.Query.set_context(ctx.delivery, %{data_layer: %{repo: ctx.repo}})

    before =
      Enum.map(
        Ash.read!(query, authorize?: false, tenant: tenant),
        &PrimaryKey.encode/1
      )

    parent = self()
    collector = spawn(fn -> collect_process_traces(parent) end)
    on_exit(fn -> Process.exit(collector, :kill) end)
    :erlang.trace(parent, true, [:procs, {:tracer, collector}])
    probe = spawn(fn -> :ok end)
    assert_receive {:guard_trace, {:trace, ^parent, :spawn, ^probe, _}}
    handler = {__MODULE__, make_ref()}
    event = ctx.repo.config()[:telemetry_prefix] ++ [:query]

    :telemetry.attach(
      handler,
      event,
      fn _, _, _, _ -> send(parent, :guard_query) end,
      nil
    )

    try do
      ctx.repo.query!("SELECT 1", [], log: false)
      assert_receive :guard_query

      assert {:error, :inside_transaction} =
               Delivery.run(
                 %{"tenant" => tenant, "delivery_pk" => PrimaryKey.encode(row)},
                 deliveries: ctx.delivery,
                 endpoints: ctx.endpoint,
                 attempt_timeout: 50,
                 finalization_allowance: 50
               )

      assert {:error, :inside_transaction} =
               Delivery.test_send(struct(ctx.endpoint, id: row.endpoint_id),
                 declaration: {ctx.emitter, :event},
                 occurred_at: AshHooks.TestPayload.occurred_at(),
                 tenant: tenant
               )
    after
      :erlang.trace(parent, false, [:procs])
      :telemetry.detach(handler)
    end

    delivered = :erlang.trace_delivered(parent)
    assert_receive {:trace_delivered, ^parent, ^delivered}
    send(collector, {:finish, delivered})
    assert_receive {:guard_trace_finished, ^delivered}
    refute_received {:guard_trace, {:trace, ^parent, :spawn, _, _}}
    refute_received :guard_query

    assert before ==
             Enum.map(
               Ash.read!(query, authorize?: false, tenant: tenant),
               &PrimaryKey.encode/1
             )

    assert Ash.get!(ctx.delivery, row.id,
             authorize?: false,
             tenant: tenant,
             context: %{data_layer: %{repo: ctx.repo}}
           ).status ==
             :pending

    :ok
  end

  defp collect_process_traces(parent) do
    receive do
      {:finish, delivered} ->
        send(parent, {:guard_trace_finished, delivered})

      event ->
        send(parent, {:guard_trace, event})
        collect_process_traces(parent)
    end
  end
end
