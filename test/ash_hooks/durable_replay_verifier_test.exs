# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.DurableReplayVerifierTest do
  use ExUnit.Case, async: false

  alias AshHooks.Provider.Scheme
  alias AshHooks.Test.{BodyMacHandshakeProvider, Dsl, OtherSourceProvider}

  defmodule UnsignedTimestampProvider do
    @moduledoc false
    use AshHooks.Provider,
      verify: [
        algorithm: :hmac_sha256,
        signature: {:header, "x-signature"},
        timestamp: {:header, "x-time"}
      ]
  end

  defmodule HandWrittenProvider do
    @moduledoc false
    @behaviour AshHooks.Provider

    @impl true
    def verify_signature(_body, _context, _key), do: {:error, :invalid_signature}

    @impl true
    def parse_event_type(_payload), do: {:error, :malformed_payload}

    @impl true
    def handle_event(_type, _payload), do: {:error, :unhandled}
  end

  defmodule SignedHandshakeProvider do
    @moduledoc false
    use AshHooks.Provider,
      verify: [
        algorithm: :hmac_sha256,
        signature: {:header, "x-signature"},
        signed_timestamp: {{:body_field, "sent_at"}, 120, 20, 3}
      ]

    @impl true
    def handshake(_request), do: :deliver
  end

  defmodule ConnectionProvider do
    @moduledoc false
    use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

    @impl true
    def webhook_secret_scope, do: :per_connection
  end

  defmodule IdentityCheckDomain do
    @moduledoc false
    use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

    resources do
      allow_unregistered?(true)
    end
  end

  test "a binding requires durable admission" do
    assert_refusal(
      "source_binding :authenticated requires replay_protection :durable_identity",
      replay_protection: :legacy
    )
  end

  test "durable admission requires an opted-in SQL ledger with compaction attributes" do
    for {options, message} <- [
          {[retain: :off], "requires inbound_delivery retain_replay_identities :on"},
          {[storage: :ets], "requires a SQLite or PostgreSQL ledger"},
          {[timestamps?: false],
           "requires inserted_at and a primary key unaffected by compaction"}
        ] do
      assert_refusal(message, options)
    end
  end

  test "durable admission owns identity, binding and key selection" do
    for {options, message} <- [
          {[event_id?: true], "owns the event identity and cannot use a replay window"},
          {[binding: nil], "requires source_binding :authenticated and unique enrolled keys"},
          {[scoped?: true],
           "scoped durable replay routes require a source_record with its own enrolled keys per scope"},
          {[provider: AshHooks.CountingProvider],
           "requires a provider with body-only MAC coverage"},
          {[provider: ConnectionProvider, keys: :none],
           "requires declaration or source record keys"}
        ] do
      assert_refusal(message, options)
    end
  end

  test "durable admission refuses a generated signature scheme with a timestamp" do
    assert_refusal("requires a provider with body-only MAC coverage",
      provider: AshHooks.TestBatchProvider
    )
  end

  test "single-tenant durable admission accepts app-wide declaration keys" do
    assert {_ledger, []} = declaration_errors([])
  end

  test "attribute tenancy refuses app-wide signing keys at compile time" do
    assert_refusal(
      "tenant-scoped durable replay routes require tenant-aware key functions or source records",
      tenancy: :attribute
    )
  end

  test "attribute tenancy accepts a tenant-aware declaration key function" do
    assert {_ledger, []} = declaration_errors(tenancy: :attribute, keys: :tenant)
  end

  test "context tenancy refuses app-wide signing keys at compile time" do
    assert_refusal(
      "tenant-scoped durable replay routes require tenant-aware key functions or source records",
      storage: :postgres,
      tenancy: :context
    )
  end

  test "a durable declaration refuses a body-only MAC provider with a handshake" do
    assert_refusal("cannot use a provider that implements handshake/1",
      provider: BodyMacHandshakeProvider
    )

    # the refusal is durable-only: legacy routes still dispatch the handshake
    assert {:respond, 200, [], "challenge"} =
             AshHooks.Provider.handshake(BodyMacHandshakeProvider, %{})
  end

  test "retired declarations refuse residual signing keys" do
    assert_refusal("retired declarations cannot configure signing keys",
      replay_protection: :retired,
      binding: nil
    )
  end

  test "a signed timestamp route refuses a missing or unsigned timestamp declaration" do
    for provider <- [OtherSourceProvider, UnsignedTimestampProvider, HandWrittenProvider] do
      assert_signed_refusal("must declare covered signed timestamp origin and protocol limits",
        provider: provider
      )
    end

    assert_raise ArgumentError, ~r/signed_timestamp requires a covered/, fn ->
      Scheme.new!(
        algorithm: :hmac_sha256,
        signature: {:header, "x-signature"},
        timestamp: {:header, "x-time"},
        signed_timestamp: {:timestamp, 120, 20, 3}
      )
    end
  end

  test "signed timestamp routes pin package and protocol limits including retention" do
    for {policy, message} <- [
          {{:signed_timestamp, 604_801, 0, 604_801}, "exceeds the package bounds"},
          {{:signed_timestamp, 30, 301, 350}, "exceeds the package bounds"},
          {{:signed_timestamp, 30, 15, 2_592_001}, "exceeds the package bounds"},
          {{:signed_timestamp, 121, 20, 150}, "protocol limits"},
          {{:signed_timestamp, 30, 21, 60}, "protocol limits"},
          {{:signed_timestamp, 30, 15, 47}, "plus the clock allowance (3s)"}
        ] do
      assert_signed_refusal(message, replay_protection: policy)
    end

    assert_raise ArgumentError, ~r/signed_timestamp .*exceeds the package bounds/, fn ->
      Scheme.new!(
        algorithm: :hmac_sha256,
        signature: {:header, "x-signature"},
        signed_timestamp: {{:body_field, "sent_at"}, 120, 20, 301}
      )
    end
  end

  test "signed timestamp routes require insertion time and refuse alternate admission checks" do
    assert_signed_refusal("requires inserted_at", timestamps?: false)

    assert_signed_refusal("cannot use replay_window_seconds",
      provider: UnsignedTimestampProvider,
      replay_window: 60
    )

    assert_signed_refusal("cannot use a provider that implements handshake/1",
      provider: SignedHandshakeProvider
    )
  end

  defp assert_signed_refusal(message, opts) do
    defaults = [
      retain: :off,
      binding: nil,
      provider: AshHooks.Test.SignedBodyProvider,
      replay_protection: {:signed_timestamp, 30, 15, 48}
    ]

    assert_refusal(message, Keyword.merge(defaults, opts))
  end

  defp assert_refusal(expected, opts) do
    {ledger, errors} = declaration_errors(opts)
    assert [{^ledger, [%Spark.Error.DslError{} = error]}] = errors
    assert error.path == [:webhooks, :inbound, :checked]
    assert error.message =~ expected
  end

  defp declaration_errors(opts) do
    ledger = Module.concat(__MODULE__, "Ledger#{System.unique_integer([:positive])}")

    on_exit(fn ->
      :code.purge(ledger)
      :code.delete(ledger)
    end)

    errors =
      Dsl.errors(fn -> Module.create(ledger, declaration(opts), Macro.Env.location(__ENV__)) end)

    {ledger, errors}
  end

  defp declaration(opts) do
    {data_layer, data_layer_options} = storage(Keyword.get(opts, :storage, :sqlite))
    scope = if opts[:scoped?], do: [:account_id], else: []
    timestamps = if Keyword.get(opts, :timestamps?, true), do: quote(do: timestamps())

    binding =
      if name = Keyword.get(opts, :binding, :authenticated),
        do: quote(do: source_binding(unquote(name)))

    extractor = if opts[:event_id?], do: quote(do: event_id(fn _ -> :error end))

    window =
      if window = opts[:replay_window], do: quote(do: replay_window_seconds(unquote(window)))

    replay = Macro.escape(Keyword.get(opts, :replay_protection, :durable_identity))

    quote do
      use Ash.Resource,
        domain: nil,
        validate_domain_inclusion?: false,
        data_layer: unquote(data_layer),
        extensions: [AshHooks, AshHooks.InboundDelivery]

      unquote(data_layer_options)
      unquote(tenancy(opts[:tenancy]))

      attributes do
        attribute(:account_id, :string, allow_nil?: false)
        unquote(timestamps)
      end

      actions do
        defaults([:read])
      end

      inbound_delivery do
        retain_replay_identities(unquote(Keyword.get(opts, :retain, :on)))
        scope_identity(unquote(scope))
      end

      webhooks do
        inbound :checked do
          provider(unquote(Keyword.get(opts, :provider, OtherSourceProvider)))
          unquote(key_declaration(opts[:keys]))
          replay_protection(unquote(replay))
          unquote(binding)
          unquote(extractor)
          unquote(window)
        end
      end
    end
  end

  defp key_declaration(:tenant) do
    quote do
      secret fn tenant ->
        case Application.fetch_env(:ash_hooks, :durable_replay_fixture_keys) do
          {:ok, %{^tenant => key}} -> {:ok, key}
          _ -> {:error, :no_webhook_secret}
        end
      end
    end
  end

  defp key_declaration(:none), do: nil
  defp key_declaration(nil), do: quote(do: secret({:app_env, [:durable_replay_fixture_key]}))

  defp storage(:sqlite) do
    {AshSqlite.DataLayer,
     quote do
       sqlite do
         table("replay_verifier")
         repo(AshHooks.Test.Repo)
       end
     end}
  end

  defp storage(:postgres) do
    {AshPostgres.DataLayer,
     quote do
       postgres do
         table("replay_verifier")
         repo(AshHooks.TestPostgres.Repo)
       end
     end}
  end

  defp storage(:ets) do
    {Ash.DataLayer.Ets,
     quote do
       identities do
         identity :unique_ingest, [:provider, :external_event_id] do
           pre_check_with(IdentityCheckDomain)
         end
       end
     end}
  end

  defp tenancy(:attribute) do
    quote do
      multitenancy do
        strategy(:attribute)
        attribute(:account_id)
      end
    end
  end

  defp tenancy(:context) do
    quote do
      multitenancy do
        strategy(:context)
      end
    end
  end

  defp tenancy(nil), do: nil
end
