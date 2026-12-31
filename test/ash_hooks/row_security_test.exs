# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.RowSecurityTest.Repo do
  use AshSqlite.Repo, otp_app: :ash_hooks
  def write_transactions?, do: Application.get_env(:ash_hooks, :row_security_transactions, true)
  def min_sqlite_version, do: %Version{major: 3, minor: 54, patch: 1}
end

defmodule AshHooks.RowSecurityTest.ReadRepo do
  use AshSqlite.Repo, otp_app: :ash_hooks
  def write_transactions?, do: true
  def min_sqlite_version, do: %Version{major: 3, minor: 54, patch: 1}
end

defmodule AshHooks.RowSecurityTest do
  use ExUnit.Case, async: false
  alias AshHooks.RowSecurityTest.ReadRepo
  alias AshHooks.Test.RowSecurityCases, as: Cases

  setup_all do
    Cases.setup_sqlite(__MODULE__, ReadRepo)
  end

  setup context do
    Cases.clean(context)
  end

  test "a data layer without transactions preserves the operation result", context do
    refute Ash.DataLayer.can?(:transact, context.emitter)
    assert AshHooks.Phase.context(context.emitter) == %{}
    assert :ok = AshHooks.Phase.outside_transaction(context.emitter)

    assert {:error, :unsupported_phase} =
             AshHooks.Phase.run(context.emitter, "tenant_a", fn ->
               {:error, :unsupported_phase}
             end)
  end

  test "the driver refuses a repository transaction even with Ash write transactions disabled",
       context do
    Application.put_env(:ash_hooks, :row_security_transactions, false)
    on_exit(fn -> Application.delete_env(:ash_hooks, :row_security_transactions) end)
    refute Ash.DataLayer.can?(:transact, context.delivery)

    assert {:ok, :ok} =
             context.repo.transaction(fn ->
               assert context.repo.in_transaction?()
               refute Ash.DataLayer.in_transaction?(context.delivery)

               assert {:error, :inside_transaction} =
                        AshHooks.Delivery.run(%{},
                          deliveries: context.delivery,
                          endpoints: context.endpoint,
                          attempt_timeout: 50,
                          finalization_allowance: 50
                        )

               assert {:error, :inside_transaction} =
                        AshHooks.Delivery.test_send(
                          struct(context.endpoint, id: Ash.UUID.generate()),
                          declaration:
                            AshHooks.TestPayload.probe(
                              struct(context.endpoint, id: Ash.UUID.generate()),
                              context.delivery,
                              :event
                            ),
                          occurred_at: AshHooks.TestPayload.occurred_at(),
                          tenant: "tenant_a"
                        )

               :ok
             end)
  end

  test "the registry refuses a native transaction with Ash write transactions disabled",
       context do
    Application.put_env(:ash_hooks, :row_security_transactions, false)
    on_exit(fn -> Application.delete_env(:ash_hooks, :row_security_transactions) end)
    refute Ash.DataLayer.can?(:transact, context.registry)

    assert {:ok, :ok} =
             context.repo.transaction(fn ->
               refute Ash.DataLayer.in_transaction?(context.registry)

               assert {:error, :inside_transaction} =
                        AshHooks.KeyRegistry.sweep(context.registry, tenant: "tenant_a")

               owner = struct(context.custody_owner, secret_ref: "byte")

               assert {:error, :inside_transaction} =
                        AshHooks.Endpoint.create_with_key(context.custody_owner, %{},
                          tenant: "tenant_a",
                          generate: {:standard_webhooks, :v1}
                        )

               assert {:error, :inside_transaction} =
                        AshHooks.Endpoint.roll_secret(owner,
                          tenant: "tenant_a",
                          generate: {:standard_webhooks, :v1}
                        )

               assert {:error, :inside_transaction} =
                        AshHooks.Endpoint.reissue_secret(owner, tenant: "tenant_a")

               assert {:error, :inside_transaction} =
                        AshHooks.Endpoint.adopt_keys(owner, tenant: "tenant_a")

               :ok
             end)
  end

  for configuration <- [:primary, :split] do
    @tag configuration: configuration
    test "host rollback removes the joined enqueue failure with #{configuration} reads",
         context do
      Cases.joined_enqueue_rollback(context)
    end

    @tag configuration: configuration
    test "joined pruning rolls back when history deletion fails with #{configuration} reads",
         context do
      Cases.joined_prune_failure(context)
    end

    for failure <- [:refusal, :read_error] do
      @tag configuration: configuration
      test "joined #{failure} preserves host writes with #{configuration} reads", context do
        Cases.joined_phase_error(context, unquote(failure))
      end
    end

    @tag configuration: configuration
    test "a failed package write rolls back the host with #{configuration} reads", context do
      Cases.joined_write_failure(context)
    end

    @tag configuration: configuration
    test "driver refusal inside a host transaction with #{configuration} reads", context do
      Cases.driver_refusal(context)
    end

    @tag configuration: configuration
    test "a struct tenant binds its key for the phase's resources with #{configuration} reads",
         context do
      Cases.struct_tenant(context)
    end

    @tag configuration: configuration
    test "outbound_phases with #{configuration} reads", context do
      Cases.outbound_phases(context)
    end

    @tag configuration: configuration
    test "history pages and health stats apply reader policies with #{configuration} reads",
         context do
      Cases.policy_scoped_history(context)
    end

    @tag configuration: configuration
    test "history reads return policy refusals and respect authorization defaults with #{configuration} reads",
         context do
      Cases.policy_history_options(context)
    end

    @tag configuration: configuration
    test "history reads validate options before storage access with #{configuration} reads",
         context do
      Cases.policy_history_validation(context)
    end

    @tag configuration: configuration
    test "a stored body is read within its tenant and policies with #{configuration} reads",
         context do
      Cases.payload_reads(context)
    end

    @tag configuration: configuration
    test "captured text expires within its tenant with #{configuration} reads", context do
      Cases.capture_expiry(context)
    end

    @tag configuration: configuration
    test "health sweeps use the system read with #{configuration} reads", context do
      Cases.policy_history_sweep(context)
    end

    @tag configuration: configuration
    test "event-log replay filters and pins with #{configuration} reads", context do
      Cases.filtered_replay(context)
    end

    @tag configuration: configuration
    test "subscription pages retain the tenant phase with #{configuration} reads", context do
      Cases.subscription_pages(context)
    end

    @tag configuration: configuration
    test "enqueue repair and route binding phases with #{configuration} reads", context do
      Cases.enqueue_repair(context)
    end

    @tag configuration: configuration
    @tag :observation
    test "tracking-off counts exclude retained verification failures with #{configuration} reads",
         context do
      Cases.tracking_off_counts(context)
    end

    @tag configuration: configuration
    @tag :observation
    test "observation read failures preserve endpoint evidence with #{configuration} reads",
         context do
      Cases.observation_reads(context)
    end

    @tag configuration: configuration
    @tag :observation
    test "inbound_phases with #{configuration} reads", context do
      Cases.inbound_phases(context)
    end

    @tag configuration: configuration
    test "inline_refusal with #{configuration} reads", context do
      Cases.inline_refusal(context)
    end

    for operation <- [
          :resend,
          :delivery_replay,
          :event_replay,
          :event_replay_missing,
          :reconcile,
          :public_reconcile
        ] do
      @tag configuration: configuration
      test "#{operation} inherits the driver refusal with #{configuration} reads", context do
        Cases.inherited_refusal(context, unquote(operation))
      end
    end

    if Code.ensure_loaded?(Oban) do
      @tag configuration: configuration
      test "the generated worker inherits the driver refusal with #{configuration} reads",
           context do
        Cases.inherited_refusal(context, :worker)
      end
    end

    @tag configuration: configuration
    test "source phases with #{configuration} reads", context do
      Cases.source_phases(context)
    end

    @tag configuration: configuration
    test "issuing phases with #{configuration} reads", context do
      Cases.issuing_phases(context)
    end

    @tag configuration: configuration
    test "registry phases with #{configuration} reads", context do
      Cases.registry_phases(context)
    end

    @tag configuration: configuration
    test "tracer context with #{configuration} reads", context do
      Cases.tracer_context(context)
    end

    @tag :real_receiver
    @tag configuration: configuration
    test "driver finalization and recovery phases with #{configuration} reads", context do
      Cases.driver_state_phases(context)
    end

    @tag :real_receiver
    @tag configuration: configuration
    test "the attempt deadline and finalizer retain tracer context with #{configuration} reads",
         context do
      Cases.tracer_deadline(context)
    end
  end
end
