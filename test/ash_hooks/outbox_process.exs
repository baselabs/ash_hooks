# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboxProcess do
  @moduledoc false

  def checkpoint(stage) do
    case Application.get_env(:ash_hooks, :outbox_checkpoint) do
      {^stage, path} ->
        File.write!(path <> ".writing", System.pid())
        File.rename!(path <> ".writing", path)
        wait_for_release(path)

      _other ->
        :ok
    end
  end

  defp wait_for_release(path) do
    if File.exists?(path <> ".release") do
      :ok
    else
      Process.sleep(10)
      wait_for_release(path)
    end
  end

  def variant(%{body: body}, _context) when body in ["catalog sample", "invalid variant"],
    do: {:error, :required_input_missing}

  def variant(data, _context) do
    count = Process.get(:outbox_builder_calls, 0) + 1
    Process.put(:outbox_builder_calls, count)

    observer =
      Process.get(:outbox_variant_observer) ||
        Application.get_env(:ash_hooks, :outbox_variant_observer)

    if observer do
      send(observer, {:outbox_variant_ready, self()})

      receive do
        :insert_delivery -> :ok
      end
    end

    if count == 2, do: checkpoint(:mid_fanout)
    {:ok, %{data | body: "v2:" <> data.body}}
  end

  def admit(runtime, row, event) do
    checkpoint(:before_admission)
    namespace = runtime |> Module.split() |> Enum.drop(-1) |> Module.concat()
    marker = Application.get_env(:ash_hooks, :outbox_admission_marker)

    cond do
      marker && (event.payload != row.payload or event.version != row.payload_version) ->
        {:error, :unexpected_admission}

      marker && not File.exists?(marker) ->
        File.write!(marker, "refused")
        {:error, :closed}

      true ->
        worker = Module.concat(namespace, :RouteWorker)
        oban = Module.concat(namespace, :Oban)

        args = %{
          "delivery_pk" => AshHooks.PrimaryKey.encode(row),
          "delivery_resource" => Atom.to_string(row.__struct__),
          "endpoint_resource" => Atom.to_string(Module.concat(namespace, :Endpoint)),
          "endpoint_id" => row.endpoint_id,
          "event_uuid" => row.event_uuid,
          "dispatch_source" => row.dispatch_source,
          "dispatch_route" => row.dispatch_route,
          "tenant" => AshHooks.Tenancy.from_row(row)
        }

        result =
          AshHooks.Phase.run(row.__struct__, args["tenant"], fn ->
            Oban.insert(
              oban,
              worker.new(args,
                unique: [
                  fields: [:args],
                  period: :infinity,
                  states: [:available, :scheduled, :executing, :retryable]
                ]
              )
            )
          end)

        case result do
          {:ok, %{id: id}} when is_integer(id) ->
            checkpoint(:after_admission)
            :ok

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def secret(_reference), do: {:ok, Base.encode64(:crypto.strong_rand_bytes(32))}

  def loopback_policy(url, _context) do
    if URI.parse(url).host == "localhost", do: :allow, else: :deny
  end

  def deliver(namespace, args) do
    AshHooks.Delivery.run(args,
      deliveries: Module.concat(namespace, :Delivery),
      endpoints: Module.concat(namespace, :Endpoint),
      secret_resolver: {__MODULE__, :secret},
      ssrf_check: &AshHooks.Ssrf.registration_safe?/1,
      http_opts: [validate_destination: false, timeout: 500],
      attempt_timeout: 2_000,
      finalization_allowance: 1_000
    )
  end

  def build_entry(record, context) do
    with {:ok, event} <- build_revision(record, context) do
      event =
        if record.value == "refuse publication",
          do: %{event | metadata: %{"host_refused" => true}},
          else: event

      {:ok, {{record.__struct__, :changed}, event}}
    end
  end

  def build_representations(record, context) do
    emitter = record.__struct__

    with {:ok, event} <- build_revision(record, context) do
      typed = %{
        event
        | type: "changed_v2",
          data: %{event.data | body: "typed " <> event.data.body}
      }

      {:ok, [{{emitter, :changed}, event}, {{emitter, :changed_v2}, typed}]}
    end
  end

  def build_invalid_representations(record, context) do
    with {:ok, [first, {declaration, second}]} <- build_representations(record, context) do
      {:ok, [first, {declaration, %{second | data: %{body: "untyped"}}}]}
    end
  end

  def build_revision(record, _context) do
    AshHooks.TestPayload.event(
      id: "msg_revision_" <> record.id,
      type: :changed,
      body: record.value
    )
  end

  def nested(changeset, record, _context) do
    resource = record.__struct__
    opts = [authorize?: false, tenant: changeset.tenant]

    result =
      case Ash.Changeset.get_argument(changeset, :inner_kind) do
        :normal ->
          Ash.create(resource, %{value: "inner"}, opts)

        :bulk ->
          case Ash.bulk_create([%{value: "one"}, %{value: "two"}], resource, :create,
                 authorize?: false,
                 tenant: changeset.tenant,
                 return_records?: true,
                 return_errors?: true
               ) do
            %Ash.BulkResult{status: :success} -> {:ok, :bulk}
            %Ash.BulkResult{errors: errors} -> {:error, errors}
          end

        :atomic ->
          with {:ok, inner} <-
                 Ash.get(resource, Ash.Changeset.get_argument(changeset, :inner_id), opts) do
            Ash.update(inner, %{value: "revised"}, Keyword.put(opts, :action, :revise))
          end
      end

    with {:ok, _inner} <- result do
      if Ash.Changeset.get_argument(changeset, :undo),
        do: {:error, "outer action refused"},
        else: {:ok, record}
    end
  end

  def boot(repo, config, oban_options) do
    for app <- [:ash_hooks, :ash_postgres, :ash_sqlite] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    Application.put_env(:ash_hooks, repo, config)
    {:ok, pid} = repo.start_link()
    Process.unlink(pid)

    if oban_options do
      {:ok, _} = Application.ensure_all_started(:oban)
      {:ok, oban} = Oban.start_link(oban_options)
      Process.unlink(oban)
    end

    :ok
  end

  defp bind(AshHooks.OutboxFixtures.Postgres.Repo = repo),
    do:
      repo.query!("SELECT set_config('outbox_acceptance.tenant', $1, true)", ["tenant-a"],
        log: false
      )

  defp bind(_repo), do: :ok

  defp redeploy(emitter, rewrite) do
    source = File.read!(Path.expand("test/ash_hooks/outbox_resources.exs"))
    {:__block__, _, modules} = Code.string_to_quoted!(source)

    definition =
      Enum.find(modules, fn
        {:defmodule, _, [alias_ast, _]} -> Module.concat(elem(alias_ast, 2)) == emitter
        _ -> false
      end)

    definition |> Macro.prewalk(rewrite) |> Code.compile_quoted()
  end

  def execute(namespace, stage, event, path, marker) do
    Application.put_env(:ash_hooks, :outbox_checkpoint, {stage, path})
    if marker, do: Application.put_env(:ash_hooks, :outbox_admission_marker, marker)
    spawn(fn -> execute_stage(namespace, stage, event) end)
    :ok
  end

  defp execute_stage(namespace, stage, event) do
    outbox = Module.concat(namespace, :Outbox)
    emitter = Module.concat(namespace, :Emitter)
    repo = AshHooks.Phase.repo(outbox)

    case stage do
      :before_commit ->
        repo.transaction(fn ->
          bind(repo)

          {:ok, :accepted} =
            AshHooks.publish(outbox, {emitter, :changed}, event, tenant: "tenant-a")

          checkpoint(stage)
        end)

      :after_commit ->
        {:ok, :ok} =
          repo.transaction(fn ->
            bind(repo)

            {:ok, :accepted} =
              AshHooks.publish(outbox, {emitter, :changed}, event, tenant: "tenant-a")

            :ok
          end)

        checkpoint(stage)

      version when version in [:version_one, :version_one_partial, :version_one_unpinned] ->
        redeploy(emitter, fn
          {:version, meta, [2]} -> {:version, meta, [1]}
          node -> node
        end)

        name = if version == :version_one_unpinned, do: :changed_v2, else: :changed

        {:ok, :accepted} =
          AshHooks.publish(outbox, {emitter, name}, event, tenant: "tenant-a")

        if version == :version_one_partial do
          {:pending, :unknown_pinned_version} =
            AshHooks.fanout(outbox, event.id, tenant: "tenant-a")
        end

        checkpoint(stage)

      :builder_removed ->
        redeploy(emitter, fn
          {:transform, meta, [opts]} ->
            {:transform, meta, [Keyword.put(opts, :via, {__MODULE__, :unavailable_transform})]}

          node ->
            node
        end)

        :done = AshHooks.fanout(outbox, event.id, tenant: "tenant-a")
        checkpoint(stage)

      :admission_failure ->
        {:pending, _} = AshHooks.fanout(outbox, event.id, tenant: "tenant-a")
        checkpoint(stage)

      _fanout ->
        AshHooks.fanout(outbox, event.id, tenant: "tenant-a")
    end
  end
end

if Code.ensure_loaded?(Oban) do
  defmodule AshHooks.OutboxFixtures.SQLite.RouteWorker do
    use Oban.Worker, queue: :outbox_acceptance

    def perform(%Oban.Job{args: args}),
      do: AshHooks.OutboxProcess.deliver(AshHooks.OutboxFixtures.SQLite, args)
  end

  defmodule AshHooks.OutboxFixtures.Postgres.RouteWorker do
    use Oban.Worker, queue: :outbox_acceptance

    def perform(%Oban.Job{args: args}),
      do: AshHooks.OutboxProcess.deliver(AshHooks.OutboxFixtures.Postgres, args)
  end

  defmodule AshHooks.OutboxFixtures.ObanMigration do
    use Ecto.Migration
    def change, do: Oban.Migrations.up(prefix: "outbox_acceptance_oban")
  end
end
