# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.OutboxFixtures.StringURL do
  use Ash.Type.NewType, subtype_of: :string
end

defmodule AshHooks.OutboxFixtures.HostNotifier do
  use Ash.Notifier

  def notify(notification) do
    if observer = Application.get_env(:ash_hooks, :outbox_host_observer),
      do: send(observer, {:host_notification, notification})

    :ok
  end
end

defmodule AshHooks.OutboxFixtures.HostNotifications do
  use Ash.Resource.Change

  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, row ->
      notification = %Ash.Notifier.Notification{
        resource: row.__struct__,
        action: changeset.action,
        for: [AshHooks.OutboxFixtures.HostNotifier],
        data: row,
        metadata: %{host: true}
      }

      {:ok, row, [notification]}
    end)
  end
end

defmodule AshHooks.OutboxFixtures.PublicationMetadata do
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    if match?(%{"host_refused" => true}, Ash.Changeset.get_attribute(changeset, :metadata)) do
      {:error, InvalidAttribute.exception(field: :metadata, message: "host refused metadata")}
    else
      :ok
    end
  end
end

defmodule AshHooks.OutboxFixtures.UntrackedDelivery do
  use Ash.Resource,
    domain: nil,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshHooks.OutboundDelivery]
end

defmodule AshHooks.OutboxFixtures.HintWorker do
  alias AshHooks.OutboxProcess

  def enqueue(row, event) do
    runtime =
      row.__struct__
      |> Module.split()
      |> Enum.drop(-1)
      |> Module.concat()
      |> Module.concat(:Runtime)

    OutboxProcess.admit(runtime, row, event)
  end

  def enqueue_test_job(_row, :transaction), do: :deferred

  def enqueue_test_job(row, :committed) do
    send(self(), {:test_hint, row.event_uuid})

    case AshHooks.TestPayload.body(row.payload) do
      "raise" -> raise "host enqueue error"
      "throw" -> throw(:host_enqueue_error)
    end
  end
end

defmodule AshHooks.OutboxFixtures.SubscriptionPreparation do
  use Ash.Resource.Preparation
  alias Ash.Query

  def prepare(query, _opts, _context) do
    case Application.get_env(:ash_hooks, :outbox_read_failure) do
      :raise -> raise "subscription preparation failed"
      :throw -> throw(:subscription_preparation_failed)
      _other -> probe_page(query, Application.get_env(:ash_hooks, :outbox_page_probe))
    end
  end

  defp probe_page(query, nil), do: query

  defp probe_page(query, {limit, delay}) do
    query
    |> Query.page(limit: limit)
    |> Query.after_action(fn _query, rows ->
      Process.sleep(delay)
      {:ok, rows}
    end)
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Repo do
  use AshPostgres.Repo, otp_app: :ash_hooks, warn_on_missing_ash_functions?: false
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}

  @impl true
  def prepare_query(:all, %{from: %{source: {"outbox_postgres_deliveries", _}}} = query, opts) do
    if observer = Application.get_env(:ash_hooks, :outbox_delivery_observer) do
      %{rows: [[backend]]} = query!("SELECT pg_backend_pid()")
      send(observer, {:outbox_delivery_read, self(), backend})
    end

    {query, opts}
  end

  def prepare_query(_operation, query, opts), do: {query, opts}

  def on_transaction_begin(reason) do
    tenant = reason[:tenant]

    if tenant && not Application.get_env(:ash_hooks, :outbox_skip_tenant_binding, false) do
      query!(
        "SELECT set_config('outbox_acceptance.tenant', $1, true)",
        [to_string(tenant)],
        log: false
      )
    end

    :ok
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.EngineRepo do
  use AshPostgres.Repo, otp_app: :ash_hooks, warn_on_missing_ash_functions?: false
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end

defmodule AshHooks.OutboxFixtures.SQLiteRepo do
  use AshSqlite.Repo, otp_app: :ash_hooks
  def write_transactions?, do: true
  def min_sqlite_version, do: %Version{major: 3, minor: 54, patch: 1}
end

defmodule AshHooks.OutboxFixtures.SQLite.QueueRepo do
  use AshSqlite.Repo, otp_app: :ash_hooks
  def min_sqlite_version, do: %Version{major: 3, minor: 54, patch: 1}
end

defmodule AshHooks.OutboxFixtures.SQLite.Runtime do
  def build(record, _context) do
    AshHooks.TestPayload.event(id: "msg_record_" <> record.id, type: :changed, body: record.value)
  end

  def variant(data, context), do: AshHooks.OutboxProcess.variant(data, context)

  def trigger(row, tenant) do
    case Application.get_env(:ash_hooks, __MODULE__) do
      nil ->
        :ok

      pid when is_pid(pid) ->
        send(pid, {:triggered, row.event_uuid, tenant})
        :ok

      :oban ->
        worker =
          row.__struct__
          |> Module.split()
          |> Enum.drop(-1)
          |> Module.concat()
          |> Module.concat(:Worker)

        worker.enqueue_fanout(row, tenant)

      :raise ->
        raise "trigger failed"

      :exit ->
        exit(:trigger_failed)

      :throw ->
        throw(:trigger_failed)

      :error ->
        {:error, :trigger_failed}
    end
  end

  def enqueue(row, event), do: AshHooks.OutboxProcess.admit(__MODULE__, row, event)
end

defmodule AshHooks.OutboxFixtures.SQLite.Endpoint do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.SQLite.Domain,
    data_layer: AshSqlite.DataLayer,
    extensions: [AshHooks.Endpoint]

  sqlite do
    table "outbox_sqlite_endpoints"
    repo(AshHooks.OutboxFixtures.SQLiteRepo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    attribute :url, :string, allow_nil?: false, public?: true

    attribute :status, :atom,
      allow_nil?: true,
      default: :enabled,
      public?: true,
      constraints: [one_of: [:enabled, :disabled]]

    attribute :response_capture, :boolean, allow_nil?: true, default: false, public?: true

    attribute :response_capture_retention_seconds, :integer,
      allow_nil?: true,
      default: 2_592_000,
      public?: true
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    default_accept :*
    defaults [:read, :create, :update]
  end

  endpoint do
    version_pinning :on
    response_capture_attributes :on
  end
end

defmodule AshHooks.OutboxFixtures.SQLite.Subscription do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.SQLite.Domain,
    data_layer: AshSqlite.DataLayer,
    extensions: [AshHooks.Subscription]

  sqlite do
    table "outbox_sqlite_subscriptions"
    repo(AshHooks.OutboxFixtures.SQLiteRepo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    default_accept :*
    defaults [:create, :update]

    read :read do
      primary? true

      pagination do
        required? false
        offset? true
      end
    end
  end

  preparations do
    prepare AshHooks.OutboxFixtures.SubscriptionPreparation
  end

  subscription do
    endpoint_resource AshHooks.OutboxFixtures.SQLite.Endpoint
    filter_attributes [:region, :flag, :disabled, :nullable, :count, :nested, :__invalid__]
    pausable :on
    version_pinning :on
  end
end

defmodule AshHooks.OutboxFixtures.SQLite.Delivery do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.SQLite.Domain,
    data_layer: AshSqlite.DataLayer,
    extensions: [AshHooks.OutboundDelivery]

  sqlite do
    table "outbox_sqlite_deliveries"
    repo(AshHooks.OutboxFixtures.SQLiteRepo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    timestamps()
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    defaults [:read]
  end

  outbound_delivery do
    resend_tracking :on
    test_tracking :on
  end
end

if Code.ensure_loaded?(Oban) do
  defmodule AshHooks.OutboxFixtures.SQLite.Worker do
    use AshHooks.Worker,
      deliveries: AshHooks.OutboxFixtures.SQLite.Delivery,
      endpoints: AshHooks.OutboxFixtures.SQLite.Endpoint,
      outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
      oban: AshHooks.OutboxFixtures.SQLite.Oban,
      queue: :outbox_acceptance
  end

  defmodule AshHooks.OutboxFixtures.SQLite.SplitWorker do
    use AshHooks.Worker,
      deliveries: AshHooks.OutboxFixtures.SQLite.Delivery,
      endpoints: AshHooks.OutboxFixtures.SQLite.Endpoint,
      oban: AshHooks.OutboxFixtures.SQLite.SplitOban,
      secret_resolver: {AshHooks.OutboxProcess, :secret},
      http_opts: [validate_destination: false, timeout: 2_000],
      destination_policy: {AshHooks.OutboxProcess, :loopback_policy},
      queue: :outbox_acceptance
  end
end

defmodule AshHooks.OutboxFixtures.SQLite.EventLog do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.SQLite.Domain,
    data_layer: AshSqlite.DataLayer,
    extensions: [AshHooks.OutboundEvent]

  sqlite do
    table "outbox_sqlite_events"
    repo(AshHooks.OutboxFixtures.SQLiteRepo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    timestamps()
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    defaults [:read]
  end
end

defmodule AshHooks.OutboxFixtures.SQLite.Outbox do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.SQLite.Domain,
    data_layer: AshSqlite.DataLayer,
    extensions: [AshHooks.OutboundOutbox],
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    table "outbox_sqlite_publications"
    repo(AshHooks.OutboxFixtures.SQLiteRepo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    defaults [:read]

    update :renew do
      accept []
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:id, "operator")
    end
  end

  validations do
    validate AshHooks.OutboxFixtures.PublicationMetadata, on: [:create]
  end

  outbox do
    declarations [
      {AshHooks.OutboxFixtures.SQLite.Emitter, :removed},
      {AshHooks.OutboxFixtures.SQLite.Emitter, :changed},
      {AshHooks.OutboxFixtures.SQLite.Emitter, :changed_v2},
      {AshHooks.OutboxFixtures.SQLite.Emitter, :changed_alt}
    ]

    delivery_routes default: nil, queued: {AshHooks.OutboxFixtures.SQLite.Runtime, :enqueue}
    # Worker routes are exercised where Oban is installed.
    trigger {AshHooks.OutboxFixtures.SQLite.Runtime, :trigger}
    deduplication_horizon_seconds 3600
    fanout_timeout 1_000
    fanout_lease_seconds 2
    fanout_max_attempts 3
    fanout_base_backoff_seconds 1
    fanout_max_backoff_seconds 2
  end
end

defmodule AshHooks.OutboxFixtures.SQLite.Emitter do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.SQLite.Domain,
    data_layer: AshSqlite.DataLayer,
    extensions: [AshHooks]

  sqlite do
    table "outbox_sqlite_emitters"
    repo(AshHooks.OutboxFixtures.SQLiteRepo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    uuid_primary_key :id
    attribute :value, :string, default: "body", public?: true
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    default_accept :*
    defaults [:read]

    create :create do
      primary? true

      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
              declaration: {AshHooks.OutboxFixtures.SQLite.Emitter, :changed},
              build: {AshHooks.OutboxFixtures.SQLite.Runtime, :build}}
    end

    update :update do
      primary? true
      require_atomic? true

      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
              declaration: {AshHooks.OutboxFixtures.SQLite.Emitter, :changed},
              build: {AshHooks.OutboxFixtures.SQLite.Runtime, :build}}
    end

    update :revise do
      require_atomic? true

      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
              declaration: {AshHooks.OutboxFixtures.SQLite.Emitter, :changed},
              build: {AshHooks.OutboxProcess, :build_revision}}
    end

    create :publish_entry do
      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
              build: {AshHooks.OutboxProcess, :build_entry}}
    end

    create :publish_both do
      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
              build: {AshHooks.OutboxProcess, :build_representations}}
    end

    create :publish_invalid_both do
      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.SQLite.Outbox,
              build: {AshHooks.OutboxProcess, :build_invalid_representations}}
    end

    create :outer do
      argument :inner_kind, :atom, constraints: [one_of: [:normal, :bulk, :atomic]]
      argument :inner_id, :uuid
      argument :undo, :boolean, default: false
      change after_action(&AshHooks.OutboxProcess.nested/3)
    end
  end

  webhooks do
    outbound :changed do
      subscriptions AshHooks.OutboxFixtures.SQLite.Subscription
      deliveries AshHooks.OutboxFixtures.SQLite.Delivery
      events AshHooks.OutboxFixtures.SQLite.EventLog
      version 2

      payload_version 1, data: AshHooks.TestPayload, example: %{body: "catalog sample"}
      payload_version 2, data: AshHooks.TestPayload, example: %{body: "catalog sample"}
      transform from: 1, to: 2, via: {AshHooks.OutboxFixtures.SQLite.Runtime, :variant}
      transform from: 2, to: 1, via: {AshHooks.OutboxFixtures.SQLite.Runtime, :variant}
    end

    outbound :changed_v2 do
      subscriptions AshHooks.OutboxFixtures.SQLite.Subscription
      deliveries AshHooks.OutboxFixtures.SQLite.Delivery
      events AshHooks.OutboxFixtures.SQLite.EventLog
      wire_id :derived
      wildcard :exclude
      version 2
      payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      payload_version 2, data: AshHooks.TestPayload, example: %{body: "sample"}
      transform from: 1, to: 2, via: {AshHooks.TestPayload, :transform}
      transform from: 2, to: 1, via: {AshHooks.TestPayload, :transform}
    end

    outbound :untracked do
      subscriptions AshHooks.OutboxFixtures.SQLite.Subscription
      deliveries AshHooks.OutboxFixtures.UntrackedDelivery
      payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
    end

    outbound :changed_alt do
      subscriptions AshHooks.OutboxFixtures.SQLite.Subscription
      deliveries AshHooks.OutboxFixtures.SQLite.Delivery
      payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
    end
  end
end

defmodule AshHooks.OutboxFixtures.SQLite.Domain do
  use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

  resources do
    resource AshHooks.OutboxFixtures.SQLite.Endpoint
    resource AshHooks.OutboxFixtures.SQLite.Subscription
    resource AshHooks.OutboxFixtures.SQLite.Delivery
    resource AshHooks.OutboxFixtures.SQLite.Outbox
    resource AshHooks.OutboxFixtures.SQLite.Emitter
    resource AshHooks.OutboxFixtures.SQLite.EventLog
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Runtime do
  def build(record, _context) do
    AshHooks.TestPayload.event(id: "msg_record_" <> record.id, type: :changed, body: record.value)
  end

  def variant(data, context), do: AshHooks.OutboxProcess.variant(data, context)

  def trigger(row, tenant) do
    case Application.get_env(:ash_hooks, __MODULE__) do
      nil ->
        :ok

      pid when is_pid(pid) ->
        send(pid, {:triggered, row.event_uuid, tenant})
        :ok

      :oban ->
        worker =
          row.__struct__
          |> Module.split()
          |> Enum.drop(-1)
          |> Module.concat()
          |> Module.concat(:Worker)

        worker.enqueue_fanout(row, tenant)

      :raise ->
        raise "trigger failed"

      :exit ->
        exit(:trigger_failed)

      :throw ->
        throw(:trigger_failed)

      :error ->
        {:error, :trigger_failed}
    end
  end

  def enqueue(row, event), do: AshHooks.OutboxProcess.admit(__MODULE__, row, event)
end

defmodule AshHooks.OutboxFixtures.Postgres.Endpoint do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.Postgres.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshHooks.Endpoint]

  postgres do
    table "outbox_postgres_endpoints"
    repo(AshHooks.OutboxFixtures.Postgres.Repo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    attribute :url, AshHooks.OutboxFixtures.StringURL, allow_nil?: false, public?: true

    attribute :status, :atom,
      allow_nil?: true,
      default: :enabled,
      public?: true,
      constraints: [one_of: [:enabled, :disabled]]

    attribute :response_capture, :boolean, allow_nil?: true, default: false, public?: true

    attribute :response_capture_retention_seconds, :integer,
      allow_nil?: true,
      default: 2_592_000,
      public?: true
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    default_accept :*
    defaults [:read, :create, :update]
  end

  endpoint do
    version_pinning :on
    response_capture_attributes :on
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Subscription do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.Postgres.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshHooks.Subscription]

  postgres do
    table "outbox_postgres_subscriptions"
    repo(AshHooks.OutboxFixtures.Postgres.Repo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    default_accept :*
    defaults [:create, :update]

    read :read do
      primary? true

      pagination do
        required? false
        offset? true
      end
    end
  end

  preparations do
    prepare AshHooks.OutboxFixtures.SubscriptionPreparation
  end

  subscription do
    endpoint_resource AshHooks.OutboxFixtures.Postgres.Endpoint
    filter_attributes [:region, :flag, :disabled, :nullable, :count, :nested, :__invalid__]
    pausable :on
    version_pinning :on
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Delivery do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.Postgres.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshHooks.OutboundDelivery]

  postgres do
    table "outbox_postgres_deliveries"
    repo(AshHooks.OutboxFixtures.Postgres.Repo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    uuid_v7_primary_key :id
    timestamps()
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    defaults [:read]
  end

  outbound_delivery do
    resend_tracking :on
    test_tracking :on
  end
end

if Code.ensure_loaded?(Oban) do
  defmodule AshHooks.OutboxFixtures.Postgres.Worker do
    use AshHooks.Worker,
      deliveries: AshHooks.OutboxFixtures.Postgres.Delivery,
      endpoints: AshHooks.OutboxFixtures.Postgres.Endpoint,
      outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
      oban: AshHooks.OutboxFixtures.Postgres.Oban,
      queue: :outbox_acceptance
  end

  defmodule AshHooks.OutboxFixtures.Postgres.SplitWorker do
    use AshHooks.Worker,
      deliveries: AshHooks.OutboxFixtures.Postgres.Delivery,
      endpoints: AshHooks.OutboxFixtures.Postgres.Endpoint,
      oban: AshHooks.OutboxFixtures.Postgres.EngineOban,
      secret_resolver: {AshHooks.OutboxProcess, :secret},
      http_opts: [validate_destination: false, timeout: 2_000],
      destination_policy: {AshHooks.OutboxProcess, :loopback_policy},
      queue: :outbox_acceptance
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.EventLog do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.Postgres.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshHooks.OutboundEvent]

  postgres do
    table "outbox_postgres_events"
    repo(AshHooks.OutboxFixtures.Postgres.Repo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    timestamps()
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    defaults [:read]
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Outbox do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.Postgres.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshHooks.OutboundOutbox],
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "outbox_postgres_publications"
    repo(AshHooks.OutboxFixtures.Postgres.Repo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    defaults [:read]
  end

  policies do
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:id, "operator")
    end
  end

  validations do
    validate AshHooks.OutboxFixtures.PublicationMetadata, on: [:create]
  end

  outbox do
    declarations [
      {AshHooks.OutboxFixtures.Postgres.Emitter, :removed},
      {AshHooks.OutboxFixtures.Postgres.Emitter, :changed},
      {AshHooks.OutboxFixtures.Postgres.Emitter, :changed_v2},
      {AshHooks.OutboxFixtures.Postgres.Emitter, :changed_alt}
    ]

    delivery_routes default: nil, queued: {AshHooks.OutboxFixtures.Postgres.Runtime, :enqueue}
    # Worker routes are exercised where Oban is installed.
    trigger {AshHooks.OutboxFixtures.Postgres.Runtime, :trigger}
    deduplication_horizon_seconds 3600
    fanout_timeout 1_000
    fanout_lease_seconds 2
    fanout_max_attempts 3
    fanout_base_backoff_seconds 1
    fanout_max_backoff_seconds 2
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Emitter do
  use Ash.Resource,
    domain: AshHooks.OutboxFixtures.Postgres.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshHooks]

  postgres do
    table "outbox_postgres_emitters"
    repo(AshHooks.OutboxFixtures.Postgres.Repo)
  end

  attributes do
    attribute :org_id, :string, allow_nil?: false
    uuid_primary_key :id
    attribute :value, :string, default: "body", public?: true
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  actions do
    default_accept :*
    defaults [:read]

    create :create do
      primary? true

      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
              declaration: {AshHooks.OutboxFixtures.Postgres.Emitter, :changed},
              build: {AshHooks.OutboxFixtures.Postgres.Runtime, :build}}
    end

    update :update do
      primary? true
      require_atomic? true

      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
              declaration: {AshHooks.OutboxFixtures.Postgres.Emitter, :changed},
              build: {AshHooks.OutboxFixtures.Postgres.Runtime, :build}}
    end

    update :revise do
      require_atomic? true

      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
              declaration: {AshHooks.OutboxFixtures.Postgres.Emitter, :changed},
              build: {AshHooks.OutboxProcess, :build_revision}}
    end

    create :publish_entry do
      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
              build: {AshHooks.OutboxProcess, :build_entry}}
    end

    create :publish_both do
      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
              build: {AshHooks.OutboxProcess, :build_representations}}
    end

    create :publish_invalid_both do
      change {AshHooks.Changes.Publish,
              outbox: AshHooks.OutboxFixtures.Postgres.Outbox,
              build: {AshHooks.OutboxProcess, :build_invalid_representations}}
    end

    create :outer do
      argument :inner_kind, :atom, constraints: [one_of: [:normal, :bulk, :atomic]]
      argument :inner_id, :uuid
      argument :undo, :boolean, default: false
      change after_action(&AshHooks.OutboxProcess.nested/3)
    end
  end

  webhooks do
    outbound :changed do
      subscriptions AshHooks.OutboxFixtures.Postgres.Subscription
      deliveries AshHooks.OutboxFixtures.Postgres.Delivery
      events AshHooks.OutboxFixtures.Postgres.EventLog
      version 2

      payload_version 1, data: AshHooks.TestPayload, example: %{body: "catalog sample"}
      payload_version 2, data: AshHooks.TestPayload, example: %{body: "catalog sample"}
      transform from: 1, to: 2, via: {AshHooks.OutboxFixtures.Postgres.Runtime, :variant}
      transform from: 2, to: 1, via: {AshHooks.OutboxFixtures.Postgres.Runtime, :variant}
    end

    outbound :changed_v2 do
      subscriptions AshHooks.OutboxFixtures.Postgres.Subscription
      deliveries AshHooks.OutboxFixtures.Postgres.Delivery
      events AshHooks.OutboxFixtures.Postgres.EventLog
      wire_id :derived
      wildcard :exclude
      version 2
      payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      payload_version 2, data: AshHooks.TestPayload, example: %{body: "sample"}
      transform from: 1, to: 2, via: {AshHooks.TestPayload, :transform}
      transform from: 2, to: 1, via: {AshHooks.TestPayload, :transform}
    end

    outbound :untracked do
      subscriptions AshHooks.OutboxFixtures.Postgres.Subscription
      deliveries AshHooks.OutboxFixtures.UntrackedDelivery
      payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
    end

    outbound :changed_alt do
      subscriptions AshHooks.OutboxFixtures.Postgres.Subscription
      deliveries AshHooks.OutboxFixtures.Postgres.Delivery
      payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
    end
  end
end

defmodule AshHooks.OutboxFixtures.Postgres.Domain do
  use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

  resources do
    resource AshHooks.OutboxFixtures.Postgres.Endpoint
    resource AshHooks.OutboxFixtures.Postgres.Subscription
    resource AshHooks.OutboxFixtures.Postgres.Delivery
    resource AshHooks.OutboxFixtures.Postgres.Outbox
    resource AshHooks.OutboxFixtures.Postgres.Emitter
    resource AshHooks.OutboxFixtures.Postgres.EventLog
  end
end
