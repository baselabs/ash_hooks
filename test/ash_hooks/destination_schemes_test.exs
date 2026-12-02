# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.DestinationSchemeFixtures do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias AshHooks.Endpoint.Url

  def endpoint(module, layer, domain, storage, options, attributes \\ nil) do
    compile(
      module,
      layer,
      domain,
      AshHooks.Endpoint,
      storage,
      quote do
        attributes do
          unquote(attributes)
        end

        actions do
          default_accept(:*)
          defaults([:read, :create, :update])

          update :change_target do
            accept([])
            argument(:target, Url, allow_nil?: false, constraints: [schemes: [:https]])
            change(set_attribute(:url, arg(:target)))
          end
        end

        unquote(options)
      end
    )
  end

  defp compile(module, layer, domain, extension, storage, body) do
    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    Module.create(
      module,
      quote do
        use Ash.Resource,
          domain: unquote(domain),
          data_layer: unquote(layer),
          extensions: [unquote(extension)],
          validate_domain_inclusion?: false

        unquote(storage)
        unquote(body)
      end,
      Macro.Env.location(__ENV__)
    )
  end

  def setup(namespace, layer, repo, storage) do
    tables = endpoint_tables(repo, storage)
    domain = Module.concat(namespace, Domain)
    layer_dsl = storage_dsl(storage, repo, tables.endpoints)
    default = Module.concat(namespace, DefaultEndpoint)
    restricted = Module.concat(namespace, RestrictedEndpoint)
    delivery = Module.concat(namespace, Delivery)

    endpoint(default, layer, domain, layer_dsl, nil)

    endpoint(
      restricted,
      layer,
      domain,
      layer_dsl,
      quote do
        endpoint do
          destination_schemes([:https])
        end
      end
    )

    compile(
      delivery,
      layer,
      domain,
      AshHooks.OutboundDelivery,
      storage_dsl(storage, repo, tables.deliveries),
      quote do
        actions do
          defaults([:read])
        end
      end
    )

    compile_domain(domain, [default, restricted, delivery])
    %{default: default, restricted: restricted, delivery: delivery}
  end

  defp compile_domain(domain, resources) do
    declarations = Enum.map(resources, fn module -> quote do: resource(unquote(module)) end)

    on_exit(fn ->
      :code.purge(domain)
      :code.delete(domain)
    end)

    Module.create(
      domain,
      quote do
        use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

        resources do
          (unquote_splicing(declarations))
        end
      end,
      Macro.Env.location(__ENV__)
    )
  end

  defp storage_dsl(storage, repo, table) do
    block =
      quote do
        table(unquote(table))
        repo(unquote(repo))
      end

    {storage, [], [[do: block]]}
  end

  defp endpoint_tables(repo, storage) do
    endpoints = "destination_schemes_endpoints"
    deliveries = "destination_schemes_deliveries"
    {id, time, bytes, json} = sql_types(storage)

    repo.query!("""
    CREATE TABLE #{endpoints} (
      id #{id} PRIMARY KEY, url TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'enabled',
      secret_ref TEXT NOT NULL, previous_secret_ref TEXT, legacy_secret_ref TEXT,
      legacy_previous_secret_ref TEXT
    )
    """)

    on_exit(fn -> repo.query!("DROP TABLE #{endpoints}") end)

    repo.query!("""
    CREATE TABLE #{deliveries} (
      id #{id} PRIMARY KEY, event_uuid TEXT NOT NULL,
      fact_id TEXT, payload_version INTEGER, event_type TEXT NOT NULL,
      payload #{bytes} NOT NULL, endpoint_id #{id} NOT NULL, subscription_id #{id},
      signing_mode TEXT, status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0, response_status INTEGER,
      response_snippet TEXT, last_error TEXT, next_attempt_at #{time},
      dispatch_source TEXT NOT NULL DEFAULT 'v1:direct:unbound',
      dispatch_route TEXT NOT NULL DEFAULT 'v1:route:unbound',
      attempt_token #{id}, send_lease_expires_at #{time},
      enqueue_token #{id}, enqueue_lease_expires_at #{time}, endpoint_snapshot #{json},
      UNIQUE (endpoint_id, event_uuid)
    )
    """)

    on_exit(fn -> repo.query!("DROP TABLE #{deliveries}") end)
    %{endpoints: endpoints, deliveries: deliveries}
  end

  defp sql_types(:sqlite), do: {"TEXT", "TEXT", "BLOB", "TEXT"}
  defp sql_types(:postgres), do: {"UUID", "TIMESTAMP(6)", "BYTEA", "JSONB"}
end

defmodule AshHooks.DestinationSchemeCases do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Invalid
  alias AshHooks.Delivery
  alias AshHooks.Test.HttpReceiver

  @http_url "http://hooks.example.test/events"
  @https_url "https://hooks.example.test/events"
  @body ~s({"order":1})

  def registration(%{restricted: resource}) do
    assert {:error, error} = Ash.create(resource, params(@http_url), authorize?: false)
    assert Exception.message(error) =~ "URL scheme must be one of: https"

    assert {:ok, %{url: @https_url} = endpoint} =
             Ash.create(resource, params(@https_url), authorize?: false)

    assert {:error, error} = Ash.update(endpoint, %{url: @http_url}, authorize?: false)
    assert Exception.message(error) =~ "URL scheme must be one of: https"

    https = @https_url <> "/new"
    assert {:ok, %{url: ^https}} = Ash.update(endpoint, %{url: https}, authorize?: false)
  end

  def consumer_argument(%{restricted: resource}) do
    endpoint = Ash.create!(resource, params(@https_url), authorize?: false)

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(endpoint, %{target: @http_url}, action: :change_target, authorize?: false)

    assert %InvalidArgument{field: :target} =
             error =
             Enum.find(errors, &is_struct(&1, InvalidArgument))

    assert Exception.message(error) =~ "URL scheme must be one of: https"

    https = @https_url <> "/new"

    assert {:ok, %{url: ^https}} =
             Ash.update(endpoint, %{target: https}, action: :change_target, authorize?: false)
  end

  def default_delivery(ctx) do
    url = receiver_url()
    endpoint = Ash.create!(ctx.default, params(url), authorize?: false)
    assert endpoint.url == url
    row = pending!(ctx.delivery, endpoint)

    assert :ok = Delivery.run(args(row), config(ctx, ctx.default, destination_policy: &allow/2))
    assert %{status: :succeeded, attempts: 1, response_status: 200} = reload!(row)
    assert_receive {:http_received, %{path: "/200", body: @body, headers: headers}}, 2_000
    assert headers["webhook-signature"] =~ "v1,"
    refute_received {:http_received, _}
  end

  def legacy_delivery(ctx, overrides) do
    url = receiver_url()
    endpoint = Ash.create!(ctx.default, params(url), authorize?: false)
    assert %{url: ^url} = Ash.get!(ctx.restricted, endpoint.id, authorize?: false)
    row = pending!(ctx.delivery, endpoint)
    observe_delivery()
    config = config(ctx, ctx.restricted, overrides)

    assert :ok = Delivery.run(args(row), config)
    assert :ok = Delivery.run(args(row), config)
    assert_denied(row)
  end

  def allow(_url, _context), do: :allow

  def allowing_policy do
    owner = self()

    fn _url, _context ->
      send(owner, :destination_policy_called)
      :allow
    end
  end

  def observing_transport do
    owner = self()

    fn _endpoint, _tenant ->
      send(owner, :transport_resolver_called)
      nil
    end
  end

  defp receiver_url do
    {server, port} = HttpReceiver.start()
    on_exit(fn -> :inets.stop(:httpd, server) end)
    "http://localhost:#{port}/200"
  end

  defp observe_delivery do
    handler = {__MODULE__, make_ref()}
    events = [[:ash_hooks, :delivery, :attempt], [:ash_hooks, :delivery, :dead_letter]]
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.relay_delivery_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def relay_delivery_event(event, _measurements, metadata, owner),
    do: send(owner, {event, metadata})

  defp assert_denied(row) do
    assert %{
             status: :dead_letter,
             last_error: "destination_denied",
             attempts: 1,
             next_attempt_at: nil,
             response_status: nil
           } = reload!(row)

    event_uuid = row.event_uuid

    assert_received {[:ash_hooks, :delivery, :dead_letter],
                     %{reason: "destination_denied", event_uuid: ^event_uuid}}

    refute_received {[:ash_hooks, :delivery, :dead_letter], %{event_uuid: ^event_uuid}}
    refute_received {[:ash_hooks, :delivery, :attempt], %{event_uuid: ^event_uuid}}
    refute_received {:http_received, _}
  end

  defp params(url), do: %{url: url, secret_ref: "scheme-test"}

  defp pending!(resource, endpoint) do
    AshHooks.TestPayload.seed_legacy_delivery!(
      resource,
      %{
        endpoint_id: endpoint.id,
        event_uuid: "msg_" <> Ash.UUID.generate(),
        event_type: "order_paid",
        payload: @body
      },
      action: :dispatch,
      authorize?: false
    )
  end

  defp reload!(row), do: Ash.get!(row.__struct__, row.id, authorize?: false)

  defp args(row), do: %{"endpoint_id" => row.endpoint_id, "event_uuid" => row.event_uuid}

  defp config(ctx, endpoints, overrides) do
    secret = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

    Keyword.merge(
      [
        deliveries: ctx.delivery,
        endpoints: endpoints,
        secret_resolver: fn "scheme-test" -> {:ok, secret} end,
        http_opts: [validate_destination: false]
      ],
      overrides
    )
  end
end

for {module, storage, layer, repo, tags} <- [
      {AshHooks.SQLiteDestinationSchemesTest, :sqlite, AshSqlite.DataLayer, AshHooks.Test.Repo,
       []},
      {AshHooks.PostgresDestinationSchemesTest, :postgres, AshPostgres.DataLayer,
       AshHooks.TestPostgres.Repo, [postgres: true]}
    ] do
  defmodule module do
    use ExUnit.Case, async: false

    alias AshHooks.DestinationSchemeCases, as: Cases
    alias AshHooks.DestinationSchemeFixtures, as: Fixtures

    @moduletag tags
    @storage storage
    @layer layer
    @repo repo

    setup_all do
      Fixtures.setup(__MODULE__, @layer, @repo, @storage)
    end

    test "HTTPS-only endpoints reject HTTP at create and update and accept HTTPS", ctx do
      Cases.registration(ctx)
    end

    test "a constrained consumer URL argument rejects HTTP and accepts HTTPS", ctx do
      Cases.consumer_argument(ctx)
    end

    test "default destinations register HTTP and deliver it to a real receiver", ctx do
      Cases.default_delivery(ctx)
    end

    test "legacy HTTP rows are terminal under the declared scheme on the first attempt", ctx do
      Cases.legacy_delivery(ctx, [])
    end

    test "an allowing destination policy cannot override the declared scheme", ctx do
      Cases.legacy_delivery(ctx, destination_policy: Cases.allowing_policy())
      refute_received :destination_policy_called
    end

    test "the scheme rule runs before selecting a transport", ctx do
      Cases.legacy_delivery(ctx, transport: Cases.observing_transport())
      refute_received :transport_resolver_called
    end
  end
end

defmodule AshHooks.DestinationSchemesDslTest do
  use ExUnit.Case, async: true

  alias AshHooks.DestinationSchemeFixtures, as: Fixtures
  alias AshHooks.Endpoint.Url
  alias AshHooks.Test.Dsl
  alias Spark.Error.DslError

  defmodule HttpUrl do
    use Ash.Type.NewType, subtype_of: Url, constraints: [schemes: [:http]]
  end

  defmodule HttpsUrl do
    use Ash.Type.NewType, subtype_of: Url, constraints: [schemes: [:https]]
  end

  test "destination_schemes refuses an empty list at compilation" do
    assert_raise DslError, ~r/destination_schemes.*non-empty/s, fn -> endpoint([]) end
  end

  test "destination_schemes refuses a scheme outside HTTP and HTTPS at compilation" do
    assert_raise DslError, ~r/destination_schemes.*:http.*:https/s, fn ->
      endpoint([:https, :ftp])
    end
  end

  test "destination_schemes refuses a scalar at compilation" do
    assert_raise DslError, ~r/destination_schemes.*non-empty list/s, fn ->
      endpoint(:https)
    end
  end

  test "a malformed URL cannot satisfy a scheme constraint at send time" do
    refute Url.allowed_scheme?("https://example.test/invalid space", [:https])
    refute Url.allowed_scheme?(nil, [:https])
  end

  test "a host URL attribute must match the declared schemes at compilation" do
    for type <- [Url, HttpUrl, :string] do
      errors = Dsl.errors(fn -> endpoint([:https], url_attribute(type)) end)
      assert [{_, [%DslError{} = error]}] = errors
      assert Exception.message(error) =~ "schemes: [:https]"
    end
  end

  test "a matching NewType supplies the URL attribute constraints" do
    assert [] = Dsl.errors(fn -> endpoint([:https], url_attribute(HttpsUrl)) end)
  end

  defp endpoint(schemes, attributes \\ nil) do
    module = Module.concat(__MODULE__, "Endpoint#{System.unique_integer([:positive])}")

    options =
      quote do
        endpoint do
          destination_schemes(unquote(Macro.escape(schemes)))
        end
      end

    Fixtures.endpoint(module, Ash.DataLayer.Ets, nil, nil, options, attributes)
  end

  defp url_attribute(type) do
    quote do
      attribute(:url, unquote(type), allow_nil?: false, public?: true)
    end
  end
end
