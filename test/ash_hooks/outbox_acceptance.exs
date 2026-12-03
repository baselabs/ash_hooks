# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

Code.require_file("outbox_process.exs", __DIR__)
Code.require_file("outbox_resources.exs", __DIR__)

defmodule AshHooks.OutboxAcceptance do
  @moduledoc false
  import ExUnit.Assertions

  def setup(namespace, opts \\ []) do
    sqlite? = Keyword.get(opts, :sqlite?, namespace == AshHooks.OutboxFixtures.SQLite)

    repo =
      if sqlite?,
        do: AshHooks.OutboxFixtures.SQLiteRepo,
        else: AshHooks.OutboxFixtures.Postgres.Repo

    # The PostgreSQL fixture owns the tables and provisions the RLS roles.
    owner = if sqlite?, do: repo, else: AshHooks.TestPostgres.AdminRepo
    database = Path.join(System.tmp_dir!(), "outbox_#{Ash.UUID.generate()}.sqlite3")

    if sqlite? do
      Application.put_env(:ash_hooks, repo,
        database: database,
        pool_size: 5,
        journal_mode: :wal,
        busy_timeout: 5_000
      )

      {:ok, pid} = repo.start_link()
      Process.unlink(pid)
    end

    resources =
      Map.new([:endpoint, :subscription, :delivery, :outbox, :emitter], fn name ->
        {name, Module.concat(namespace, name |> Atom.to_string() |> Macro.camelize())}
      end)
      |> Map.put(:event_log, Module.concat(namespace, :EventLog))

    resources =
      if opts[:attempts?],
        do: Map.put(resources, :attempt, Module.concat(namespace, :Attempt)),
        else: resources

    # One transaction: a pooled SQLite connection that loads the schema between
    # a table and its unique index keeps that stale schema, and an upsert then
    # fails to prepare with "ON CONFLICT clause does not match".
    {:ok, _} = owner.transaction(fn -> create_tables(resources, owner, sqlite?) end)

    roles = if sqlite?, do: nil, else: setup_roles(resources, repo, owner)

    oban_options =
      if Keyword.get(opts, :oban?, true), do: setup_oban(namespace, repo, owner, roles, sqlite?)

    fixture =
      Map.merge(resources, %{
        repo: repo,
        owner: owner,
        roles: roles,
        namespace: namespace,
        sqlite?: sqlite?,
        database: database,
        oban_options: oban_options
      })

    ExUnit.Callbacks.on_exit(fn -> cleanup(fixture) end)
    fixture
  end

  defp create_tables(resources, owner, sqlite?) do
    Enum.each(resources, fn {_name, resource} ->
      table = table(resource)
      attributes = Ash.Resource.Info.attributes(resource)
      primary_key = Ash.Resource.Info.primary_key(resource)

      fields =
        Enum.map(attributes, &column(&1, resource == resources.outbox, sqlite?))

      columns =
        if primary_key == [] do
          fields
        else
          key_fields = Enum.map_join(primary_key, ", ", &"\"#{&1}\"")
          fields ++ ["PRIMARY KEY (#{key_fields})"]
        end

      owner.query!("CREATE TABLE #{table} (#{Enum.join(columns, ", ")})")
    end)

    owner.query!(
      "CREATE UNIQUE INDEX #{table(resources.outbox)}_unique_publication_index ON #{table(resources.outbox)} (org_id, event_uuid)"
    )

    owner.query!(
      "CREATE UNIQUE INDEX #{table(resources.delivery)}_unique_delivery_index ON #{table(resources.delivery)} (org_id, endpoint_id, event_uuid)"
    )

    event_table = table(resources.event_log)

    owner.query!("""
    CREATE UNIQUE INDEX #{event_table}_unique_event_index
    ON #{event_table} (org_id, event_uuid)
    """)

    if attempt = resources[:attempt] do
      attempt_table = table(attempt)

      owner.query!("""
      CREATE UNIQUE INDEX #{attempt_table}_unique_attempt_index
      ON #{attempt_table} (org_id, delivery_pk, attempt)
      """)
    end

    info = if sqlite?, do: AshSqlite.DataLayer.Info, else: AshPostgres.DataLayer.Info

    for index <- info.custom_indexes(resources.outbox) do
      name =
        table(resources.outbox) <>
          "_" <> Enum.map_join(index.fields, "_", &to_string/1) <> "_index"

      fields = Enum.map_join(index.fields, ", ", &("\"" <> to_string(&1) <> "\""))

      owner.query!(
        "CREATE INDEX #{name} ON #{table(resources.outbox)} (#{fields}) WHERE #{index.where}"
      )
    end
  end

  defp column(attr, outbox?, sqlite?) do
    type =
      if not sqlite? and outbox? and attr.name == :metadata,
        do: "JSON",
        else: sql_type(Ash.Type.storage_type(attr.type, attr.constraints), sqlite?)

    "\"#{attr.name}\" #{type}" <> if(attr.primary_key?, do: " NOT NULL", else: "")
  end

  defp cleanup(fixture) do
    %{
      oban_options: oban_options,
      namespace: namespace,
      sqlite?: sqlite?,
      owner: owner,
      repo: repo,
      roles: roles,
      database: database
    } = fixture

    keys = [:endpoint, :subscription, :delivery, :outbox, :emitter, :event_log, :attempt]
    resources = Map.take(fixture, keys)

    if oban_options do
      name = Keyword.fetch!(oban_options, :name)
      if pid = Oban.whereis(name), do: Supervisor.stop(pid)

      if engine = Oban.whereis(Module.concat(namespace, :EngineOban)),
        do: Supervisor.stop(engine)

      if sqlite?,
        do: owner.query!("DROP TABLE oban_jobs"),
        else: owner.query!("DROP SCHEMA outbox_acceptance_oban CASCADE")
    end

    Enum.each(resources, fn {_name, resource} ->
      owner.query!("DROP TABLE #{table(resource)}")
    end)

    Application.delete_env(:ash_hooks, Module.concat(namespace, :Runtime))

    Supervisor.stop(Process.whereis(repo))
    Application.delete_env(:ash_hooks, repo)

    if sqlite? do
      Enum.each(["", "-shm", "-wal"], &File.rm(database <> &1))
    else
      engine_repo = AshHooks.OutboxFixtures.Postgres.EngineRepo
      Supervisor.stop(Process.whereis(engine_repo))
      Application.delete_env(:ash_hooks, engine_repo)
      for role <- Map.values(roles), do: owner.query!("DROP ROLE #{role}", [], log: false)
    end
  end

  def clean(fixture) do
    for key <- [:outbox, :delivery, :subscription, :endpoint, :emitter, :event_log, :attempt],
        resource = fixture[key] do
      fixture.owner.query!("DELETE FROM #{table(resource)}")
    end

    if fixture.oban_options do
      prefix = if fixture.sqlite?, do: "", else: "outbox_acceptance_oban."
      fixture.owner.query!("DELETE FROM #{prefix}oban_jobs")
    end

    Application.delete_env(:ash_hooks, Module.concat(fixture.namespace, :Runtime))
    :ok
  end

  defp setup_oban(namespace, repo, owner, roles, sqlite?) do
    if Code.ensure_loaded?(Oban) do
      if sqlite? do
        sqlite_jobs!(repo)
      else
        owner.query!("CREATE SCHEMA outbox_acceptance_oban")

        :ok =
          Ecto.Migrator.up(owner, 2_026_111_701, AshHooks.OutboxFixtures.ObanMigration,
            prefix: "outbox_acceptance_oban",
            log: false
          )
      end

      unless sqlite?, do: setup_oban_roles(owner, roles)

      options = [
        name: Module.concat(namespace, :Oban),
        repo: repo,
        engine: if(sqlite?, do: Oban.Engines.Lite, else: Oban.Engines.Basic),
        queues: false,
        plugins: [],
        peer: false,
        stage_interval: :infinity,
        testing: :disabled
      ]

      options =
        if sqlite?,
          do: options,
          else:
            Keyword.merge(options, prefix: "outbox_acceptance_oban", notifier: Oban.Notifiers.PG)

      {:ok, pid} = Oban.start_link(options)
      Process.unlink(pid)

      unless sqlite? do
        engine_options =
          Keyword.merge(options,
            repo: AshHooks.OutboxFixtures.Postgres.EngineRepo,
            name: Module.concat(namespace, :EngineOban)
          )

        {:ok, engine} = Oban.start_link(engine_options)
        Process.unlink(engine)
      end

      options
    end
  end

  def refuse_job_inserts(%{sqlite?: true} = fixture) do
    fixture.owner.query!("""
    CREATE TRIGGER refuse_test_job
    BEFORE INSERT ON oban_jobs FOR EACH ROW
    BEGIN
      SELECT RAISE(ABORT, 'test_queue_refused_insert');
    END
    """)

    ExUnit.Callbacks.on_exit(fn -> fixture.owner.query!("DROP TRIGGER refuse_test_job") end)
  end

  def refuse_job_inserts(fixture) do
    fixture.owner.query!("""
    CREATE FUNCTION outbox_acceptance_oban.refuse_test_job() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'test_queue_refused_insert'
        USING ERRCODE = '23514', CONSTRAINT = 'test_queue_refused_insert';
    END;
    $$
    """)

    ExUnit.Callbacks.on_exit(fn ->
      fixture.owner.query!("""
      DROP TRIGGER IF EXISTS refuse_test_job ON outbox_acceptance_oban.oban_jobs
      """)

      fixture.owner.query!("DROP FUNCTION outbox_acceptance_oban.refuse_test_job()")
    end)

    fixture.owner.query!("""
    CREATE TRIGGER refuse_test_job
    BEFORE INSERT ON outbox_acceptance_oban.oban_jobs
    FOR EACH ROW EXECUTE FUNCTION outbox_acceptance_oban.refuse_test_job()
    """)
  end

  def ambiguous_outbox(fixture) do
    emitter = Module.concat(fixture.namespace, :DuplicateEmitter)
    outbox = Module.concat(fixture.namespace, :AmbiguousOutbox)
    layer = Ash.DataLayer.data_layer(fixture.outbox)
    repo = fixture.repo
    table = table(fixture.outbox)
    path = if fixture.sqlite?, do: :sqlite, else: :postgres

    config =
      {path, [],
       [
         [
           do:
             quote do
               table(unquote(table))
               repo(unquote(repo))
             end
         ]
       ]}

    definition =
      quote do
        defmodule unquote(emitter) do
          use Ash.Resource, domain: nil, extensions: [AshHooks]

          attributes do
            uuid_primary_key :id
          end

          webhooks do
            outbound :changed do
              subscriptions unquote(fixture.subscription)
              deliveries unquote(fixture.delivery)
              payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
            end
          end
        end

        defmodule unquote(outbox) do
          use Ash.Resource,
            domain: nil,
            data_layer: unquote(layer),
            extensions: [AshHooks.OutboundOutbox]

          unquote(config)

          actions do
            defaults [:read]
          end

          outbox do
            declarations [{unquote(fixture.emitter), :changed}, {unquote(emitter), :changed}]
            delivery_routes default: nil
            deduplication_horizon_seconds 3600
          end
        end
      end

    Code.compile_quoted(definition)

    ExUnit.Callbacks.on_exit(fn ->
      for module <- [outbox, emitter] do
        :code.delete(module)
        :code.purge(module)
      end
    end)

    outbox
  end

  def split_queue(%{sqlite?: false} = fixture) do
    {Module.concat(fixture.namespace, :EngineOban), fixture.owner, "outbox_acceptance_oban."}
  end

  def split_queue(fixture) do
    repo = AshHooks.OutboxFixtures.SQLite.QueueRepo
    database = Path.join(System.tmp_dir!(), "outbox_queue_#{Ash.UUID.generate()}.sqlite3")
    name = Module.concat(fixture.namespace, :SplitOban)

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(["", "-shm", "-wal"], &File.rm(database <> &1))
    end)

    ExUnit.Callbacks.start_supervised!({repo, database: database})
    sqlite_jobs!(repo)
    options = Keyword.merge(fixture.oban_options, name: name, repo: repo)
    Supervisor.child_spec({Oban, options}, id: name) |> ExUnit.Callbacks.start_supervised!()
    {name, repo, ""}
  end

  defp sqlite_jobs!(repo) do
    repo.query!("""
    CREATE TABLE oban_jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    state TEXT NOT NULL DEFAULT 'available',
    queue TEXT NOT NULL DEFAULT 'default',
    worker TEXT NOT NULL,
    args TEXT NOT NULL DEFAULT '{}',
    meta TEXT NOT NULL DEFAULT '{}',
    tags TEXT NOT NULL DEFAULT '[]',
    errors TEXT NOT NULL DEFAULT '[]',
    attempt INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 20,
    priority INTEGER NOT NULL DEFAULT 0,
    inserted_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    scheduled_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    attempted_at TEXT,
    attempted_by TEXT NOT NULL DEFAULT '[]',
    cancelled_at TEXT,
    completed_at TEXT,
    discarded_at TEXT
    )
    """)
  end

  defp setup_oban_roles(owner, roles) do
    for role <- Map.values(roles) do
      owner.query!("GRANT USAGE ON SCHEMA outbox_acceptance_oban TO #{role}", [], log: false)

      owner.query!(
        "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA outbox_acceptance_oban TO #{role}",
        [],
        log: false
      )

      owner.query!(
        "GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA outbox_acceptance_oban TO #{role}",
        [],
        log: false
      )
    end

    for table <- ["oban_jobs", "oban_peers"] do
      relation = "outbox_acceptance_oban.#{table}"
      owner.query!("ALTER TABLE #{relation} ENABLE ROW LEVEL SECURITY")
      owner.query!("ALTER TABLE #{relation} FORCE ROW LEVEL SECURITY")

      owner.query!(
        "CREATE POLICY engine_access ON #{relation} TO #{roles.engine} USING (true) WITH CHECK (true)"
      )
    end

    owner.query!(
      "CREATE POLICY tenant_jobs ON outbox_acceptance_oban.oban_jobs TO #{roles.runtime} USING (args->>'tenant' = current_setting('outbox_acceptance.tenant', true)) WITH CHECK (args->>'tenant' = current_setting('outbox_acceptance.tenant', true))"
    )
  end

  defp setup_roles(resources, repo, owner) do
    suffix = Integer.to_string(System.unique_integer([:positive]))
    roles = %{runtime: "outbox_runtime_#{suffix}", engine: "outbox_engine_#{suffix}"}

    for {kind, role} <- roles do
      password = Base.encode16(:crypto.strong_rand_bytes(32))

      owner.query!("CREATE ROLE #{role} LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD '#{password}'", [],
        log: false
      )

      module = if kind == :runtime, do: repo, else: AshHooks.OutboxFixtures.Postgres.EngineRepo

      Application.put_env(
        :ash_hooks,
        module,
        Keyword.merge(owner.config(),
          username: role,
          password: password,
          pool_size: 5,
          log: false
        )
      )

      {:ok, pid} = module.start_link()
      Process.unlink(pid)
    end

    for {_name, resource} <- resources do
      relation = table(resource)

      owner.query!("GRANT SELECT, INSERT, UPDATE, DELETE ON #{relation} TO #{roles.runtime}", [],
        log: false
      )

      owner.query!("ALTER TABLE #{relation} ENABLE ROW LEVEL SECURITY")
      owner.query!("ALTER TABLE #{relation} FORCE ROW LEVEL SECURITY")

      owner.query!(
        "CREATE POLICY tenant_isolation ON #{relation} TO #{roles.runtime} USING (org_id = current_setting('outbox_acceptance.tenant', true)) WITH CHECK (org_id = current_setting('outbox_acceptance.tenant', true))"
      )
    end

    roles
  end

  def transaction(f, operation, opts \\ []) do
    f.repo.transaction(
      fn ->
        unless f.sqlite?,
          do:
            f.repo.query!("SELECT set_config('outbox_acceptance.tenant', $1, true)", ["tenant-a"],
              log: false
            )

        operation.()
      end,
      opts
    )
  end

  def ash_transact(f, operation), do: Ash.transact(f.outbox, operation, tenant: "tenant-a")

  def start_peer(f) do
    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: [~c"+S", ~c"2", ~c"-pa" | :code.get_path()],
        wait_boot: 30_000
      })

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:mix])
    :ok = :peer.call(peer, Mix, :env, [:test])
    :ok = :peer.call(peer, Application, :put_all_env, [[ash: Application.get_all_env(:ash)]])

    :peer.call(
      peer,
      Code,
      :require_file,
      [Path.expand("test/ash_hooks/outbox_process.exs")],
      30_000
    )

    :peer.call(
      peer,
      Code,
      :require_file,
      [Path.expand("test/ash_hooks/outbox_resources.exs")],
      30_000
    )

    :ok =
      :peer.call(
        peer,
        AshHooks.OutboxProcess,
        :boot,
        [f.repo, f.repo.config(), f.oban_options],
        30_000
      )

    ExUnit.Callbacks.on_exit(fn -> stop_peer(peer) end)
    peer
  end

  defp stop_peer(peer) do
    :peer.stop(peer)
  catch
    :exit, _reason -> :ok
  end

  def crash(f, stage, event, marker \\ nil) do
    peer = start_peer(f)
    path = Path.join(System.tmp_dir!(), "outbox_checkpoint_#{Ash.UUID.generate()}")

    try do
      :ok =
        :peer.call(peer, AshHooks.OutboxProcess, :execute, [
          f.namespace,
          stage,
          event,
          path,
          marker
        ])

      pid = await_file(path, System.monotonic_time(:millisecond) + 20_000)
      assert {"", 0} = System.cmd("kill", ["-KILL", pid])
      stop_peer(peer)
      pid
    after
      File.rm(path)
      File.rm(path <> ".release")
      File.rm(path <> ".writing")
      stop_peer(peer)
    end
  end

  defp await_file(path, deadline) do
    case File.read(path) do
      {:ok, pid} ->
        pid

      {:error, :enoent} ->
        assert System.monotonic_time(:millisecond) < deadline,
               "OS process did not reach checkpoint"

        Process.sleep(10)
        await_file(path, deadline)
    end
  end

  def expire(f, event) do
    set(f, event.id,
      lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second),
      next_attempt_at: DateTime.add(DateTime.utc_now(), -1, :second)
    )
  end

  def drain(f) do
    Oban.drain_queue(Module.concat(f.namespace, if(f.sqlite?, do: :Oban, else: :EngineOban)),
      queue: :outbox_acceptance,
      with_safety: false
    )
  end

  def table(resource) do
    info = Module.concat(Ash.DataLayer.data_layer(resource), :Info)
    info.table(resource)
  end

  defp sql_type({:array, _}, true), do: "TEXT"
  defp sql_type({:array, :map}, false), do: "JSONB[]"
  defp sql_type({:array, _}, false), do: "TEXT[]"
  defp sql_type(:uuid, true), do: "TEXT"
  defp sql_type(:uuid, false), do: "UUID"
  defp sql_type(:binary, true), do: "BLOB"
  defp sql_type(:binary, false), do: "BYTEA"
  defp sql_type(type, _) when type in [:integer, :bigint], do: "BIGINT"
  defp sql_type(:boolean, _), do: "BOOLEAN"
  defp sql_type(:map, true), do: "TEXT"
  defp sql_type(:map, false), do: "JSONB"

  defp sql_type(type, false)
       when type in [:utc_datetime_usec, :utc_datetime, :naive_datetime_usec, :naive_datetime],
       do: "TIMESTAMP(6)"

  defp sql_type(_type, _), do: "TEXT"

  def event(id \\ Ash.UUID.generate(), metadata \\ %{}) do
    {:ok, event} =
      AshHooks.TestPayload.event(id: id, type: :changed, body: "body", metadata: metadata)

    event
  end

  def publish(f, event, opts \\ []),
    do:
      AshHooks.publish(
        f.outbox,
        {f.emitter, :changed},
        event,
        Keyword.merge([tenant: "tenant-a"], opts)
      )

  def fanout(f, id), do: AshHooks.fanout(f.outbox, id, tenant: "tenant-a")

  def rows(f, resource, tenant \\ "tenant-a") do
    {:ok, rows} =
      AshHooks.Phase.run(f[resource], tenant, fn ->
        Ash.read(f[resource], authorize?: false, tenant: tenant)
      end)

    rows
  end

  def publication(f, id), do: Enum.find(rows(f, :outbox), &(&1.event_uuid == id))

  def endpoint(f, opts \\ []) do
    input =
      Map.new(
        Keyword.merge(
          [url: "https://receiver.example.test/hook", secret_ref: "key-reference"],
          opts
        )
      )

    endpoint = Ash.create!(f.endpoint, input, authorize?: false, tenant: "tenant-a")

    Ash.create!(f.subscription, %{endpoint_id: endpoint.id, event_types: ["changed"]},
      authorize?: false,
      tenant: "tenant-a"
    )

    endpoint
  end

  def set(f, id, values) do
    args =
      Enum.map(values, fn {name, value} ->
        attribute = Ash.Resource.Info.attribute(f.outbox, name)
        storage = Ash.Type.storage_type(attribute.type, attribute.constraints)

        if not f.sqlite? and storage == :uuid and is_binary(value),
          do: Ecto.UUID.dump!(value),
          else: encode_value(value, f.sqlite?)
      end) ++ [id]

    fields =
      values
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {{key, _}, n} -> "#{key} = #{parameter(f, n)}" end)

    f.owner.query!(
      "UPDATE #{table(f.outbox)} SET #{fields} WHERE event_uuid = #{parameter(f, length(args))}",
      args
    )
  end

  defp encode_value(%DateTime{} = value, true), do: DateTime.to_iso8601(value)
  defp encode_value(%DateTime{} = value, false), do: DateTime.to_naive(value)
  defp encode_value(value, true) when is_map(value), do: Jason.encode!(value)
  defp encode_value(value, _sqlite?), do: value

  defp parameter(%{sqlite?: true}, _), do: "?"
  defp parameter(_, n), do: "$#{n}"

  def raw_subscription(f, endpoint, filters, opts \\ []) do
    id = Ash.UUID.generate()
    types = Keyword.get(opts, :types, ["changed"])
    paused = Keyword.get(opts, :paused, false)
    json = if filters == :sql_null, do: nil, else: Jason.encode!(filters)
    types_json = if is_nil(types), do: nil, else: Jason.encode!(types)

    if f.sqlite? do
      f.owner.query!(
        "INSERT INTO #{table(f.subscription)} (id, org_id, endpoint_id, event_types, event_filters, paused) VALUES (?, ?, ?, ?, ?, ?)",
        [id, "tenant-a", endpoint.id, types_json, json, if(paused, do: 1, else: 0)]
      )
    else
      f.owner.query!(
        "INSERT INTO #{table(f.subscription)} (id, org_id, endpoint_id, event_types, event_filters, paused) VALUES ($1, $2, $3, $4, $5::text::jsonb, $6)",
        [Ecto.UUID.dump!(id), "tenant-a", Ecto.UUID.dump!(endpoint.id), types, json, paused]
      )
    end

    id
  end

  def entry(f, :raw, operation), do: transaction(f, operation)
  def entry(f, kind, operation), do: apply(Ash, kind, [f.outbox, operation, [tenant: "tenant-a"]])

  def observed(acc) do
    receive do
      {:observed, name, measurements, metadata} ->
        observed([{name, measurements, metadata} | acc])
    after
      0 -> acc
    end
  end

  def count_queries(f, operation) do
    key = {__MODULE__, make_ref()}
    parent = self()

    prefix =
      f.repo.config()[:telemetry_prefix] ||
        Enum.map(Module.split(f.repo), &String.to_atom(Macro.underscore(&1)))

    :telemetry.attach(
      key,
      prefix ++ [:query],
      fn _, _, metadata, _ ->
        if self() == parent, do: send(parent, {key, metadata.query})
      end,
      nil
    )

    try do
      result = operation.()
      {result, collect(key, [])}
    after
      :telemetry.detach(key)
    end
  end

  defp collect(key, acc) do
    receive do
      {^key, sql} -> collect(key, [sql | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  def await_blocked_delivery(f) do
    assert_receive {:outbox_delivery_read, runner, backend}, 5_000

    blocked? =
      Enum.any?(1..100, fn _ ->
        Process.sleep(5)

        %{rows: [[waiting?]]} =
          f.owner.query!(
            """
            SELECT EXISTS (
              SELECT 1 FROM pg_locks
              WHERE pid = $1 AND relation = $2::text::regclass
                AND mode = 'AccessShareLock' AND NOT granted
            )
            """,
            [backend, table(f.delivery)]
          )

        waiting?
      end)

    assert blocked?, "the fanout runner did not block on its delivery read"
    runner
  end
end
