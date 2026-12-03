# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.PayloadCustodyFixtures.Store do
  use Ecto.Schema
  import Ecto.Query
  @behaviour AshHooks.PayloadCustody

  @table "ash_hooks_test_payload_store"
  @primary_key {:ref, :string, autogenerate: false}
  schema @table do
    field :tenant, :string
    field :kind, :string
    field :row_key, :string
    field :scope, :string
    field :bytes, :binary
    field :fault, :string
  end

  def setup(fixture) do
    type = if fixture.sqlite?, do: "BLOB", else: "BYTEA"

    fixture.owner.query!("""
    CREATE TABLE #{@table} (
      ref TEXT PRIMARY KEY, tenant TEXT NOT NULL, kind TEXT NOT NULL,
      row_key TEXT NOT NULL, scope TEXT NOT NULL, bytes #{type} NOT NULL, fault TEXT
    )
    """)

    unless fixture.sqlite? do
      fixture.owner.query!(
        "GRANT SELECT, INSERT, DELETE ON #{@table} TO #{fixture.roles.runtime}"
      )
    end

    ExUnit.Callbacks.on_exit(fn -> fixture.owner.query!("DROP TABLE #{@table}") end)
  end

  def clean(fixture) do
    fixture.owner.query!("DELETE FROM #{@table}")
    Application.put_env(:ash_hooks, __MODULE__, {fixture.repo, self()})
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:ash_hooks, __MODULE__) end)
  end

  def rows(fixture), do: fixture.owner.all(__MODULE__)

  def fault(fixture, ref, fault) do
    fixture.owner.update_all(from(row in __MODULE__, where: row.ref == ^ref), set: [fault: fault])
  end

  def fault_next_write(fault), do: Process.put({__MODULE__, :write_fault}, fault)

  def pause_next_fetch, do: Process.put({__MODULE__, :pause_fetch}, true)
  def refuse_second_delete, do: Process.put({__MODULE__, :deletes_until_refusal}, 2)

  def store(bytes, context) do
    {repo, observer} = runtime()
    true = repo.in_transaction?()
    fault = Process.delete({__MODULE__, :write_fault})
    ref = Ash.UUID.generate()

    repo.insert!(%__MODULE__{
      ref: ref,
      tenant: context.tenant,
      kind: Atom.to_string(context.kind),
      row_key: Jason.encode!(context.id),
      scope: context.scope,
      bytes: bytes,
      fault: if(fault == :refuse_delete, do: "refuse_delete")
    })

    send(observer, {:store, ref, context})

    case fault do
      :unavailable -> {:error, :unavailable}
      :invalid_ref -> {:ok, ""}
      _ -> {:ok, ref}
    end
  end

  def fetch(ref, context) do
    {repo, observer} = runtime()
    send(observer, {:fetch, ref, context})

    if Process.delete({__MODULE__, :pause_fetch}) do
      receive do
        :resume_fetch -> :ok
      end
    end

    stored_result(repo.one(bound(ref, context)))
  end

  defp stored_result(stored) do
    case stored do
      nil ->
        {:error, :not_found}

      %{fault: "unavailable"} ->
        {:error, :unavailable}

      %{fault: "raise"} ->
        raise "custody fault"

      %{fault: "throw"} ->
        throw(:custody_fault)

      %{fault: "exit"} ->
        exit(:custody_fault)

      %{fault: "mismatch", bytes: <<first, rest::binary>>} ->
        {:ok, <<rem(first + 1, 256), rest::binary>>}

      %{fault: "size", bytes: bytes} ->
        {:ok, bytes <> " "}

      %{bytes: bytes} ->
        {:ok, bytes}
    end
  end

  def delete(refs, context) do
    {repo, observer} = runtime()
    true = repo.in_transaction?()
    send(observer, {:delete, refs, context})

    if refuse_delete?() do
      {:error, :unavailable}
    else
      Enum.reduce_while(Enum.zip(refs, context.id), :ok, fn {ref, key}, :ok ->
        row = repo.one!(bound(ref, %{context | id: key}))
        delete_row(repo, row)
      end)
    end
  end

  defp refuse_delete? do
    case Process.delete({__MODULE__, :deletes_until_refusal}) do
      nil ->
        false

      1 ->
        true

      remaining ->
        Process.put({__MODULE__, :deletes_until_refusal}, remaining - 1)
        false
    end
  end

  defp delete_row(_repo, %{fault: "refuse_delete"}), do: {:halt, {:error, :unavailable}}

  defp delete_row(repo, row) do
    repo.delete!(row)
    if row.fault == "delete", do: {:halt, {:error, :unavailable}}, else: {:cont, :ok}
  end

  defp bound(ref, context) do
    kind = Atom.to_string(context.kind)
    key = Jason.encode!(context.id)

    from(row in __MODULE__,
      where:
        row.ref == ^ref and row.tenant == ^context.tenant and row.kind == ^kind and
          row.scope == ^context.scope and row.row_key == ^key
    )
  end

  defp runtime, do: Application.fetch_env!(:ash_hooks, __MODULE__)
end

defmodule AshHooks.PayloadCustodyFixtures.Signer do
  @behaviour AshHooks.Signer

  def sign(_request, %{endpoint: %{secret_ref: ref}}) when not is_nil(ref), do: :skip

  def sign(request, context) do
    headers = Map.new(request.headers)
    timestamp = String.to_integer(headers["webhook-timestamp"])
    key = Application.fetch_env!(:ash_hooks, __MODULE__)
    signature = AshHooks.Signing.sign(context.event_id, timestamp, request.body, key)

    {:ok, [{"x-host-signature", signature}], %{key_refs: ["host-ref"]}}
  end
end

defmodule AshHooks.PayloadCustodyFixtures do
  alias AshHooks.OutboxFixtures
  alias AshHooks.PayloadCustodyFixtures.{Signer, Store}

  def define(namespace, sqlite?, host?) do
    layer = if sqlite?, do: AshSqlite.DataLayer, else: AshPostgres.DataLayer
    repo = if sqlite?, do: OutboxFixtures.SQLiteRepo, else: OutboxFixtures.Postgres.Repo

    names = [
      Endpoint,
      Subscription,
      Delivery,
      EventLog,
      UnscopedEventLog,
      Attempt,
      Emitter,
      Outbox,
      Domain
    ]

    resources = Map.new(names, &{&1, Module.concat(namespace, &1)})

    common = storage_config(repo, sqlite?)

    modules = [
      domain(resources[Domain]),
      endpoint(resources, layer, common, host?),
      subscription(resources, layer, common),
      ledger(resources, layer, common, Delivery, scope: "binding"),
      ledger(resources, layer, common, EventLog, scope: "binding"),
      ledger(resources, layer, common, UnscopedEventLog, []),
      attempt(resources, layer, common),
      outbox(resources, layer, common),
      emitter(resources, layer, common)
    ]

    Code.compile_quoted({:__block__, [], modules})

    ExUnit.Callbacks.on_exit(fn ->
      for module <- Map.values(resources) do
        :code.delete(module)
        :code.purge(module)
      end
    end)
  end

  defp storage_config(repo, sqlite?) do
    dsl = if sqlite?, do: :sqlite, else: :postgres

    fn table ->
      body =
        quote do
          table unquote(table)
          repo(unquote(repo))
        end

      {dsl, [], [[do: body]]}
    end
  end

  defp domain(domain) do
    quote do
      defmodule unquote(domain) do
        use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

        resources do
          allow_unregistered? true
        end
      end
    end
  end

  defp endpoint(resources, layer, storage, host?) do
    host_config =
      if host? do
        quote do
          signer unquote(Signer)
          native_signing :optional
        end
      end

    quote do
      defmodule unquote(resources[Endpoint]) do
        use Ash.Resource,
          domain: unquote(resources[Domain]),
          data_layer: unquote(layer),
          extensions: [AshHooks.Endpoint]

        unquote(storage.("payload_custody_endpoints"))
        unquote(tenant())

        actions do
          default_accept :*
          defaults [:read, :create, :update]
        end

        endpoint do
          version_pinning :on
          unquote(host_config)
        end
      end
    end
  end

  defp subscription(resources, layer, storage) do
    quote do
      defmodule unquote(resources[Subscription]) do
        use Ash.Resource,
          domain: unquote(resources[Domain]),
          data_layer: unquote(layer),
          extensions: [AshHooks.Subscription]

        unquote(storage.("payload_custody_subscriptions"))
        unquote(tenant())

        actions do
          default_accept :*
          defaults [:read, :create]
        end

        subscription do
          endpoint_resource unquote(resources[Endpoint])
        end
      end
    end
  end

  defp ledger(resources, layer, storage, kind, custody_opts) do
    {extension, table, options} = ledger_config(kind, {Store, custody_opts})
    composite? = kind == EventLog
    tenant = tenant(composite?)

    event_key =
      if composite? do
        quote do
          attribute :event_uuid, :string,
            primary_key?: true,
            allow_nil?: false,
            constraints: [max_length: 255]
        end
      end

    quote do
      defmodule unquote(resources[kind]) do
        use Ash.Resource,
          domain: unquote(resources[Domain]),
          data_layer: unquote(layer),
          extensions: [unquote(extension)]

        unquote(storage.(table))
        unquote(tenant)

        attributes do
          timestamps()
          unquote(event_key)
        end

        actions do
          read :read do
            primary? true

            pagination do
              keyset? true
              required? false
            end
          end
        end

        unquote(options)
      end
    end
  end

  defp ledger_config(Delivery, custody) do
    options =
      quote do
        outbound_delivery do
          payload_custody unquote(custody)
          test_tracking :on
          resend_tracking :on
        end
      end

    {AshHooks.OutboundDelivery, "payload_custody_deliveries", options}
  end

  defp ledger_config(UnscopedEventLog, custody), do: ledger_config(EventLog, custody)

  defp ledger_config(EventLog, custody) do
    options =
      quote do
        outbound_event do
          payload_custody unquote(custody)
          replay_context :on
        end
      end

    {AshHooks.OutboundEvent, "payload_custody_events", options}
  end

  defp attempt(resources, layer, storage) do
    quote do
      defmodule unquote(resources[Attempt]) do
        use Ash.Resource,
          domain: unquote(resources[Domain]),
          data_layer: unquote(layer),
          extensions: [AshHooks.OutboundAttempt]

        unquote(storage.("payload_custody_attempts"))
        unquote(tenant())

        actions do
          defaults [:read]
          destroy :operator_prune
        end

        # The host reserves attempt retention for its operator action.
        validations do
          validate action_is(:operator_prune),
            on: [:destroy],
            message: "attempt history is retained"
        end
      end
    end
  end

  defp outbox(resources, layer, storage) do
    quote do
      defmodule unquote(resources[Outbox]) do
        use Ash.Resource,
          domain: unquote(resources[Domain]),
          data_layer: unquote(layer),
          extensions: [AshHooks.OutboundOutbox]

        unquote(storage.("payload_custody_publications"))
        unquote(tenant())

        actions do
          defaults [:read]
        end

        outbox do
          declarations [
            {unquote(resources[Emitter]), :changed},
            {unquote(resources[Emitter]), :changed_v2}
          ]

          delivery_routes default: nil
          payload_custody {unquote(Store), scope: "binding"}
          deduplication_horizon_seconds 3600
        end
      end
    end
  end

  defp emitter(resources, layer, storage) do
    quote do
      defmodule unquote(resources[Emitter]) do
        use Ash.Resource,
          domain: unquote(resources[Domain]),
          data_layer: unquote(layer),
          extensions: [AshHooks]

        unquote(storage.("payload_custody_emitters"))
        unquote(tenant())

        attributes do
          uuid_primary_key :id
          attribute :value, :string, public?: true
        end

        actions do
          create :create do
            primary? true
            accept [:value]

            change {AshHooks.Changes.Publish,
                    outbox: unquote(resources[Outbox]),
                    declaration: {__MODULE__, :changed},
                    build: {unquote(__MODULE__), :event}}
          end
        end

        webhooks do
          outbound :changed do
            subscriptions unquote(resources[Subscription])
            deliveries unquote(resources[Delivery])
            events unquote(resources[EventLog])
            version 2

            payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
            payload_version 2, data: AshHooks.TestPayload, example: %{body: "sample"}
            transform from: 1, to: 2, via: {AshHooks.OutboxProcess, :variant}
            transform from: 2, to: 1, via: {AshHooks.OutboxProcess, :variant}
          end

          outbound :changed_v2 do
            subscriptions unquote(resources[Subscription])
            deliveries unquote(resources[Delivery])
            events unquote(resources[EventLog])
            wire_id :derived
            wildcard :exclude
            payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
          end
        end
      end
    end
  end

  defp tenant(primary_key? \\ false) do
    quote do
      attributes do
        attribute :org_id, :string, allow_nil?: false, primary_key?: unquote(primary_key?)
      end

      multitenancy do
        strategy :attribute
        attribute :org_id
      end
    end
  end

  def event(row, _context) do
    AshHooks.TestPayload.event(
      id: row.id,
      type: :changed,
      body: row.value,
      metadata: %{"binding" => "scope-1"}
    )
  end
end
