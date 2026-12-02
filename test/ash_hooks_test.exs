# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooksTest do
  use ExUnit.Case, async: true

  alias AshHooks.Test.Dsl

  defmodule Subject do
    use Ash.Resource,
      domain: nil,
      data_layer: Ash.DataLayer.Simple,
      extensions: [AshHooks]

    attributes do
      uuid_primary_key :id
    end

    webhooks do
      inbound :mock do
        provider(AshHooks.Provider.Mock)
        secret {AshHooksTest, :secret, []}
        event_id &AshHooksTest.extract_event_id/1
      end

      outbound :thing_changed do
        signing_mode :dual
        payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
      end
    end
  end

  def secret, do: {:ok, "test-secret"}

  def extract_event_id(_payload), do: {:ok, "evt_1"}

  describe "DSL sections" do
    test "inbound entity parses with its options" do
      assert [%{name: :mock}, %{name: :thing_changed}] = AshHooks.Info.webhooks(Subject)
      inbound = AshHooks.Info.webhooks(Subject) |> Enum.find(&(&1.name == :mock))
      assert {AshHooksTest, :secret, []} = inbound.secret
      assert is_function(inbound.event_id)
      assert is_nil(inbound.replay_window_seconds)
      assert inbound.provider == AshHooks.Provider.Mock
    end

    test "outbound entity parses with its options" do
      outbound = AshHooks.Info.webhooks(Subject) |> Enum.find(&(&1.name == :thing_changed))
      assert outbound.signing_mode == :dual
    end

    test "duplicate declarations produce a Spark DSL error" do
      module = Module.concat(__MODULE__, DuplicateDeclarations)

      errors =
        Dsl.errors(fn ->
          Module.create(
            module,
            quote do
              use Ash.Resource,
                domain: nil,
                data_layer: Ash.DataLayer.Simple,
                extensions: [AshHooks]

              attributes do
                uuid_primary_key :id
              end

              webhooks do
                outbound :changed do
                  payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
                end

                outbound :changed do
                  payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
                end
              end
            end,
            Macro.Env.location(__ENV__)
          )
        end)

      assert [{^module, [_ | _] = errors}] = errors

      assert Enum.any?(errors, fn
               %Spark.Error.DslError{path: [:webhooks, :changed], message: message} ->
                 message =~ "Got duplicate AshHooks.Outbound: changed"

               _ ->
                 false
             end)
    end

    test "outbound declarations reserve the wildcard name" do
      module = Module.concat(__MODULE__, InvalidOutboundDeclarations)

      errors =
        Dsl.errors(fn ->
          Module.create(
            module,
            quote do
              use Ash.Resource,
                domain: nil,
                data_layer: Ash.DataLayer.Simple,
                extensions: [AshHooks]

              attributes do
                uuid_primary_key :id
              end

              webhooks do
                outbound :* do
                  wildcard :exclude
                  payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
                end
              end
            end,
            Macro.Env.location(__ENV__)
          )
        end)

      assert [{^module, [error]}] = errors
      assert Exception.message(error) =~ "outbound event name * is reserved"
    end

    test "derived IDs require the wildcard policy to be written explicitly" do
      module = Module.concat(__MODULE__, MissingWildcardPolicy)

      errors =
        Dsl.errors(fn ->
          Module.create(
            module,
            quote do
              use Ash.Resource,
                domain: nil,
                data_layer: Ash.DataLayer.Simple,
                extensions: [AshHooks]

              attributes do
                uuid_primary_key :id
              end

              webhooks do
                outbound :changed do
                  wire_id :derived
                  payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
                end
              end
            end,
            Macro.Env.location(__ENV__)
          )
        end)

      assert [{^module, [error]}] = errors
      assert Exception.message(error) =~ "derived wire IDs require an explicit wildcard policy"
    end

    test "an explicit provider option parses onto the entity" do
      defmodule ExplicitProvider do
        use Ash.Resource,
          domain: nil,
          data_layer: Ash.DataLayer.Simple,
          extensions: [AshHooks]

        attributes do
          uuid_primary_key :id
        end

        webhooks do
          inbound :mock do
            provider(AshHooks.Provider.Mock)
            secret {AshHooksTest, :secret, []}
          end
        end
      end

      assert [%{provider: AshHooks.Provider.Mock}] = AshHooks.Info.webhooks(ExplicitProvider)
    end
  end

  describe "replay-window-requires-timestamp verifier (fail-closed)" do
    test "a replay window on a provider with no trustworthy timestamp is rejected" do
      errors =
        Dsl.errors(fn ->
          Module.create(
            Module.concat(__MODULE__, "WindowedNoTimestamp"),
            quote do
              use Ash.Resource,
                domain: nil,
                data_layer: Ash.DataLayer.Simple,
                extensions: [AshHooks]

              attributes do
                uuid_primary_key :id
              end

              webhooks do
                inbound :mock do
                  provider(AshHooks.Provider.Mock)
                  secret {AshHooksTest, :secret, []}
                  replay_window_seconds 300
                end
              end
            end,
            Macro.Env.location(__ENV__)
          )
        end)

      assert [{_module, [%Spark.Error.DslError{} = error]}] = errors
      assert error.message =~ "trustworthy timestamp"
    end

    test "a replay window on a provider that declares a timestamp header compiles" do
      defmodule TimestampedProvider do
        @behaviour AshHooks.Provider

        def timestamp_header, do: "x-timestamp"
        def verify_signature(_raw_body, _ctx, _secret), do: :ok
        def parse_event_type(_payload), do: {:ok, :mock}
        def handle_event(_event_type, _payload), do: {:ok, %{}}
      end

      defmodule WindowedTimestamped do
        use Ash.Resource,
          domain: nil,
          data_layer: Ash.DataLayer.Simple,
          extensions: [AshHooks]

        attributes do
          uuid_primary_key :id
        end

        webhooks do
          inbound :timestamped do
            provider(TimestampedProvider)
            secret {AshHooksTest, :secret, []}
            replay_window_seconds 300
          end
        end
      end

      assert [%{replay_window_seconds: 300}] = AshHooks.Info.webhooks(WindowedTimestamped)
    end

    test "replay_window_seconds accepts a positive integer" do
      defmodule Windowed do
        use Ash.Resource,
          domain: nil,
          data_layer: Ash.DataLayer.Simple,
          extensions: [AshHooks]

        attributes do
          uuid_primary_key :id
        end

        webhooks do
          inbound :hubspot do
            provider(AshHooks.UnavailableTimestampProvider)
            secret {AshHooksTest, :secret, []}
            replay_window_seconds 300
          end
        end
      end

      assert [%{replay_window_seconds: 300}] = AshHooks.Info.webhooks(Windowed)
    end
  end

  describe "parse-time validation" do
    test "literal binary secrets are rejected at compile time" do
      assert_raise Spark.Error.DslError, ~r/literal binary/, fn ->
        defmodule BadSecret do
          use Ash.Resource,
            domain: nil,
            data_layer: Ash.DataLayer.Simple,
            extensions: [AshHooks]

          attributes do
            uuid_primary_key :id
          end

          webhooks do
            inbound :mock do
              provider(AshHooks.Provider.Mock)
              secret "super-secret-bytes"
            end
          end
        end
      end
    end
  end

  describe "Info accessors" do
    test "inbound/outbound are type-disambiguated on name collision" do
      defmodule Collide do
        use Ash.Resource,
          domain: nil,
          data_layer: Ash.DataLayer.Simple,
          extensions: [AshHooks]

        attributes do
          uuid_primary_key :id
        end

        webhooks do
          inbound :thing do
            provider(AshHooks.Provider.Mock)
            secret {AshHooksTest, :secret, []}
          end

          outbound :thing do
            signing_mode :legacy
            payload_version 1, data: AshHooks.TestPayload, example: %{body: "sample"}
          end
        end
      end

      assert %AshHooks.Inbound{} = AshHooks.Info.inbound(Collide, :thing)
      assert %AshHooks.Outbound{signing_mode: :legacy} = AshHooks.Info.outbound(Collide, :thing)
      assert AshHooks.Info.inbound(Collide, :nonexistent) == nil
      assert AshHooks.Info.outbound(Collide, :nonexistent) == nil
    end
  end
end
