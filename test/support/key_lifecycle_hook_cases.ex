# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.KeyLifecycleHookCases do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias AshHooks.{Endpoint, InboundSource, Signing}
  alias AshHooks.Errors.Invalid.{KeyKindMismatch, RolledUnderneath}
  alias AshHooks.Errors.Unknown.CommitUnknown
  alias AshHooks.KeyLifecycle.Hooks
  alias AshHooks.KeyRegistry.Transitions

  alias AshHooks.Test.{
    KeyLifecycleHook,
    KeyLifecyclePolicy,
    KeyRegistryCases,
    LifecycleReadPreparation,
    LifecycleRegistryChange
  }

  @kind {:standard_webhooks, :v1}
  @clock ~U[2026-11-14 12:00:00.000000Z]
  @operations [
    :create_with_key,
    :create_source,
    :roll_secret,
    :reissue_secret,
    :recover_secret,
    :enable_native_signing,
    :disable_native_signing,
    :adopt_keys,
    :schedule_previous_retirement,
    :expire_previous_secret
  ]

  def configure(ctx, table_key) do
    registry = Module.concat(ctx.registry, LifecycleHooks)
    preparations = quote(do: preparations(do: prepare(LifecycleReadPreparation)))
    changes = quote(do: changes(do: change(LifecycleRegistryChange, on: [:update])))

    ctx =
      Map.merge(ctx, %{
        registry: registry,
        registry_preparations: preparations,
        registry_changes: changes
      })

    KeyRegistryCases.compile_registry(ctx)

    on_exit(fn ->
      :code.purge(registry)
      :code.delete(registry)
    end)

    Map.merge(ctx, %{
      lifecycle_table: Map.fetch!(ctx, table_key),
      owner_lifecycle: lifecycle(),
      owner_preparations: preparations,
      owner_actions: actions(),
      owner_authorizers: [Ash.Policy.Authorizer],
      owner_policies: policies(table_key)
    })
  end

  defp lifecycle do
    quote do
      before_key_attach :host_before
      after_key_attach :host_after
    end
  end

  defp actions do
    quote do
      action :host_before do
        unquote(arguments())
        run({KeyLifecycleHook, stage: :before})
      end

      action :host_after, :boolean do
        unquote(arguments())
        argument(:record, :struct, constraints: [instance_of: __MODULE__], allow_nil?: false)
        argument(:facts, :map, allow_nil?: false)
        run({KeyLifecycleHook, stage: :after})
      end
    end
  end

  defp arguments do
    quote do
      argument(:operation, :atom, constraints: [one_of: unquote(@operations)], allow_nil?: false)
      argument(:tenant, :string)
      argument(:identity, :map)
      argument(:context, :map, allow_nil?: false)
    end
  end

  defp policies(table_key) do
    retirement =
      if table_key == :source_table, do: :expire_previous_secret, else: :retire_previous_secret

    actions = [
      :create,
      :roll_secret,
      :recover_secret,
      retirement,
      :schedule_previous_retirement,
      :set_custody_keys
    ]

    actions =
      if table_key == :endpoint_table do
        actions ++
          [
            :roll_legacy_secret,
            :schedule_legacy_previous_retirement,
            :retire_legacy_previous_secret
          ]
      else
        actions
      end

    tenant_id = Macro.var(:tenant_id, nil)

    quote do
      policies do
        policy action(unquote(actions)) do
          forbid_unless(AshHooks.Test.KeyLifecyclePolicy)
          authorize_if expr(unquote(tenant_id) == ^actor(:write_tenant))
        end

        policy always() do
          authorize_if(always())
        end
      end
    end
  end

  def exercise(ctx, owner_resource, api) do
    assert_hook_schema(api)
    assert KeyLifecyclePolicy.describe([]) == "tenant key administrator"
    host = create_host(ctx)
    owner = create_scoped_owner(api, owner_resource, host)
    opts = access(host, 17)
    assert host_count(host) == 2
    assert_receive {:store, ref, _, _}
    assert ref == owner.secret_ref
    assert_receive {:lifecycle, :before, operation, %{key_admin?: true}, nil, nil, nil, "17"}
    assert_receive {:lifecycle, :after, ^operation, %{key_admin?: true}, nil, record, facts, "17"}
    assert operation in [:create_with_key, :create_source]
    assert record.id == owner.id
    assert facts.current_ref == owner.secret_ref
    assert_direct_recovery_refused(owner)

    aborts(ctx, api, owner, host)
    owner = commit_unknown(ctx, api, owner, host)
    owner = recovery(ctx, api, owner, opts)
    owner = recover_inconsistent_data(ctx, api, owner, opts)
    assert_retirement_failures(ctx, api, owner, opts)
    assert_write_target_failure(api, owner, opts)

    assert {:error, :previous_secret_changed} =
             api.expire_previous_secret(owner, access(host, 18))

    authorization(ctx, api, owner, owner_resource, host)
    assert {:ok, expired} = api.expire_previous_secret(owner, opts)

    assert {:error, :previous_secret_changed} =
             api.schedule_previous_retirement(owner, DateTime.add(@clock, 60), opts)

    assert {:ok, unchanged} = api.expire_previous_secret(expired, opts)
    assert unchanged.id == expired.id
    assert unchanged.previous_secret_ref == nil

    if api == Endpoint do
      endpoint_modes(ctx, expired, opts)
    end
  end

  defp assert_hook_schema(api) do
    section = if api == Endpoint, do: :endpoint, else: :inbound_source
    %{schema: schema} = Enum.find(api.sections(), &(&1.name == section))
    hooks = Hooks.schema()
    assert Keyword.take(schema, Keyword.keys(hooks)) == hooks
  end

  defp create_scoped_owner(api, resource, host) do
    scope = %{tenant: 17, actor: %{key_admin?: true, write_tenant: 17}, shared: %{locale: "en"}}
    context = %{host: host, shared: %{region: "us"}}
    opts = [scope: scope, context: context, generate: @kind, now: @clock]
    assert {:ok, owner, _} = create(api, resource, opts)
    assert_receive {:lifecycle_scope, :before, %{locale: "en", region: "us"}}
    assert_receive {:lifecycle_scope, :after, %{locale: "en", region: "us"}}
    owner
  end

  defp assert_direct_recovery_refused(owner) do
    changeset = Ash.Changeset.for_update(owner, :recover_secret, %{}, tenant: owner.tenant_id)
    assert {:error, %Ash.Error.Invalid{} = error} = Ash.update(changeset, authorize?: false)
    assert Exception.message(error) =~ "use recover_secret/2"
  end

  defp create_host(ctx) do
    resource = Module.concat(ctx.endpoint, LifecycleHost)
    table = ctx.lifecycle_table <> "_host"

    storage =
      {ctx.storage, [],
       [
         [
           do:
             quote(
               do:
                 (
                   table(unquote(table))
                   repo(unquote(ctx.repo))
                 )
             )
         ]
       ]}

    Module.create(
      resource,
      quote do
        use Ash.Resource, domain: unquote(ctx.domain), data_layer: unquote(ctx.layer)

        unquote(storage)

        attributes do
          integer_primary_key(:id, generated?: false, writable?: true)
          attribute(:count, :integer, public?: true, allow_nil?: false)
          attribute(:tenant_id, :integer, public?: true, allow_nil?: false)
        end

        multitenancy do
          strategy(:attribute)
          attribute(:tenant_id)
        end

        actions do
          defaults([:read, create: :*, update: :*])
        end
      end,
      Macro.Env.location(__ENV__)
    )

    ctx.repo.query!(
      "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, count INTEGER, tenant_id INTEGER)"
    )

    on_exit(fn ->
      ctx.repo.query!("DROP TABLE #{table}")
      :code.purge(resource)
      :code.delete(resource)
    end)

    for tenant <- [17, 18] do
      resource
      |> Ash.Changeset.for_create(:create, %{id: tenant, count: 0, tenant_id: tenant},
        tenant: tenant
      )
      |> Ash.create!()
    end

    resource
  end

  defp host_count(host), do: Ash.get!(host, 17, tenant: 17).count

  defp access(host, tenant) do
    [
      tenant: tenant,
      actor: %{key_admin?: true, write_tenant: tenant},
      context: %{host: host},
      now: @clock
    ]
  end

  defp create_owner(api, resource, host, opts) do
    opts = access(host, Keyword.get(opts, :tenant, 17)) |> Keyword.merge(opts)
    assert {:ok, owner, _} = create(api, resource, Keyword.put(opts, :generate, @kind))
    owner
  end

  defp create(Endpoint, resource, opts),
    do: Endpoint.create_with_key(resource, %{url: "https://hooks.example.test"}, opts)

  defp create(InboundSource, resource, opts) do
    account_id = Keyword.get(opts, :fixture_account, "account")
    attrs = %{source: :checked, account_id: account_id, provider: :first}
    InboundSource.create_source(resource, attrs, opts)
  end

  defp reload(owner), do: Ash.get!(owner.__struct__, owner.id, tenant: owner.tenant_id)

  defp registry(ctx, ref), do: Ash.get!(ctx.registry, ref, tenant: 17)

  defp aborts(ctx, api, owner, host) do
    before = host_count(host)

    for stage <- [:before, :after], failure <- [:returned, :raised, :thrown, :exited] do
      opts =
        access(host, 17)
        |> Keyword.merge(
          generate: @kind,
          context: %{host: host, failure: {stage, failure}, registry: ctx.registry}
        )

      assert {:error, %Ash.Error.Unknown{}} = api.roll_secret(owner, opts)
      assert_receive {:store, issued_ref, _, _}
      assert registry(ctx, issued_ref).state == :retired

      if stage == :after do
        assert_receive {:lifecycle_registry, ^issued_ref, :attached}
      end

      assert host_count(host) == before
      assert reload(owner).secret_ref == owner.secret_ref
      assert reload(owner).previous_secret_ref == nil
      assert registry(ctx, owner.secret_ref).state == :attached
    end
  end

  defp commit_unknown(ctx, api, owner, host) do
    before = host_count(host)
    observe_lock_order(ctx)

    task = Task.async(fn -> host_count(host) end)
    assert Task.await(task) == before
    refute_received {:lock_order, _}

    opts =
      access(host, 17)
      |> Keyword.merge(generate: @kind, context: %{host: host, commit_outcome: :raise})

    assert {:error, %CommitUnknown{operation: :roll_secret, issued_ref: ref} = error} =
             api.roll_secret(owner, opts)

    assert Exception.message(error) == "the webhook key lifecycle commit outcome is unknown"
    assert_receive {:lock_order, first}
    assert first == :host

    if ctx.storage == :postgres do
      assert_receive {:lock_order, second}
      assert second == :owner
    end

    assert host_count(host) == before + 2
    assert registry(ctx, ref).state == :attached
    updated = reload(owner)
    assert updated.secret_ref == ref
    assert updated.previous_secret_ref == owner.secret_ref

    Enum.reduce([:exit, :throw], updated, fn outcome, current ->
      opts = Keyword.put(opts, :context, %{host: host, commit_outcome: outcome})

      assert {:error, %CommitUnknown{operation: :reissue_secret, issued_ref: replacement}} =
               api.reissue_secret(current, opts)

      assert registry(ctx, current.secret_ref).state == :retired
      assert registry(ctx, replacement).state == :attached
      updated = reload(current)
      assert updated.secret_ref == replacement
      updated
    end)
  end

  defp observe_lock_order(ctx) do
    handler = {__MODULE__, make_ref()}
    table = ctx.lifecycle_table
    event = ctx.repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &observe_query/4, {self(), table})
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def observe_query(_, _, %{query: query}, {sink, table}) when sink == self() do
    cond do
      String.contains?(query, table <> "_host") and String.starts_with?(query, "SELECT") ->
        send(sink, {:lock_order, :host})

      String.contains?(query, table) and String.contains?(query, "FOR UPDATE") ->
        send(sink, {:lock_order, :owner})

      true ->
        :ok
    end
  end

  def observe_query(_, _, _, _), do: :ok

  defp recovery(ctx, api, owner, opts) do
    assert {:error, :overlap_active} = api.roll_secret(owner, opts ++ [generate: @kind])

    assert {:error, %RolledUnderneath{} = error} =
             api.roll_secret(owner, opts ++ [generate: @kind, expected_ref: "stale"])

    assert Exception.message(error) == "the current webhook key reference changed"

    assert {:error, %RolledUnderneath{}} =
             api.reissue_secret(owner, opts ++ [expected_ref: "stale"])

    assert {:error, %RolledUnderneath{}} =
             api.recover_secret(owner, opts ++ [kind: @kind, expected_ref: "stale"])

    assert {:error, :incumbent_usable} = api.recover_secret(owner, opts ++ [kind: @kind])
    assert :ok = ctx.custodian.destroy(owner.secret_ref, "17")
    assert {:ok, recovered, _} = api.recover_secret(owner, opts ++ [kind: @kind])
    assert recovered.previous_secret_ref == owner.previous_secret_ref
    assert recovered.previous_secret_retired_at == owner.previous_secret_retired_at
    assert recovered.secret_ref != owner.secret_ref
    assert registry(ctx, owner.secret_ref).state == :retired

    options = Keyword.put(opts, :expected_ref, recovered.secret_ref)
    assert {:ok, reissued, _} = api.reissue_secret(owner, options)
    assert reissued.previous_secret_ref == recovered.previous_secret_ref
    reissued
  end

  defp recover_inconsistent_data(ctx, api, owner, opts) do
    recover_opts = Keyword.put(opts, :kind, @kind)
    host = opts[:context].host
    owner = recover_unresolved_source(ctx, api, owner, recover_opts)

    foreign = create_owner(api, owner.__struct__, host, fixture_account: "foreign-registry-owner")
    assert {:ok, issued} = Transitions.issue(owner.__struct__, @kind, opts)

    refs = [
      "",
      "ahk_invalid-uuid",
      "ahk_" <> Ash.UUIDv7.generate(),
      issued.ref,
      foreign.secret_ref
    ]

    recovered =
      Enum.reduce(refs, owner, fn unusable, current ->
        corrupt_owner!(ctx, current, :secret_ref, unusable)
        bad_owner = reload(current)
        assert bad_owner.secret_ref == unusable
        assert {:ok, repaired, _} = api.recover_secret(bad_owner, recover_opts)
        assert repaired.secret_ref != unusable
        assert registry(ctx, repaired.secret_ref).state == :attached
        repaired
      end)

    assert registry(ctx, issued.ref).state == :retired
    assert registry(ctx, foreign.secret_ref).state == :attached
    assert reload(foreign).secret_ref == foreign.secret_ref

    # Keep the reference attached while making its declared kind disagree
    # with the real custodian's stored kind.
    wrong_kind = {:standard_webhooks, :v1a}
    {:ok, kind_storage} = Ash.Type.dump_to_native(:term, wrong_kind, [])
    corrupt_owner!(ctx, recovered, :secret_kind, kind_storage)
    inconsistent = reload(recovered)
    before = host_count(host)

    assert {:error, %KeyKindMismatch{}} = api.recover_secret(inconsistent, recover_opts)
    assert reload(inconsistent).secret_ref == inconsistent.secret_ref
    assert host_count(host) == before

    {:ok, kind_storage} = Ash.Type.dump_to_native(:term, @kind, [])
    corrupt_owner!(ctx, recovered, :secret_kind, kind_storage)
    assert_registry_read_failure(ctx, api, recovered, recover_opts)
    reload(recovered)
  end

  defp recover_unresolved_source(ctx, InboundSource = api, owner, opts) do
    corrupt_owner!(ctx, owner, :secret_kind, nil)
    assert {:ok, recovered, _} = api.recover_secret(reload(owner), opts)
    assert recovered.secret_ref != owner.secret_ref
    recovered
  end

  defp recover_unresolved_source(_ctx, _api, owner, _opts), do: owner

  defp corrupt_owner!(ctx, owner, field, value) do
    {value_param, id_param, id} =
      if ctx.storage == :postgres,
        do: {"$1", "$2", Ecto.UUID.dump!(owner.id)},
        else: {"?", "?", owner.id}

    ctx.repo.query!(
      "UPDATE #{ctx.lifecycle_table} SET #{field} = #{value_param} WHERE id = #{id_param}",
      [value, id]
    )
  end

  defp assert_registry_read_failure(ctx, api, owner, opts) do
    context = Map.put(opts[:context], :fail_read, ctx.registry)
    before = host_count(context.host)

    assert {:error, error} = api.recover_secret(owner, Keyword.put(opts, :context, context))
    assert Exception.message(error) =~ "lifecycle read refused"
    assert reload(owner).secret_ref == owner.secret_ref
    assert registry(ctx, owner.secret_ref).state == :attached
    assert host_count(context.host) == before
  end

  defp assert_retirement_failures(ctx, api, owner, opts) do
    before = host_count(opts[:context].host)
    assert :ok = ctx.custodian.destroy(owner.secret_ref, "17")
    assert_registry_retirement_refused(ctx, api, owner, opts)
    assert_previous_probe_failed(ctx, api, owner, opts)
    assert_post_write_read_failed(ctx, api, owner, opts)
    assert reload(owner).secret_ref == owner.secret_ref
    assert reload(owner).previous_secret_ref == owner.previous_secret_ref
    assert registry(ctx, owner.secret_ref).state == :attached
    assert registry(ctx, owner.previous_secret_ref).state == :attached
    assert host_count(opts[:context].host) == before
  end

  defp assert_registry_retirement_refused(ctx, api, owner, opts) do
    context = Map.put(opts[:context], :refuse_retirement, ctx.registry)
    opts = Keyword.merge(opts, kind: @kind, context: context)
    assert {:error, error} = api.recover_secret(owner, opts)
    assert Exception.message(error) =~ "retirement refused"
  end

  defp assert_previous_probe_failed(ctx, api, owner, opts) do
    {:ok, mismatched} = Ash.Type.dump_to_native(:term, {:standard_webhooks, :v1a}, [])
    corrupt_owner!(ctx, owner, :previous_secret_kind, mismatched)
    recovery = Keyword.merge(opts, now: owner.previous_secret_retired_at, kind: @kind)
    assert {:error, %KeyKindMismatch{}} = api.recover_secret(reload(owner), recovery)
    {:ok, restored} = Ash.Type.dump_to_native(:term, owner.previous_secret_kind, [])
    corrupt_owner!(ctx, owner, :previous_secret_kind, restored)
  end

  defp assert_post_write_read_failed(ctx, api, owner, opts) do
    handler = {__MODULE__, make_ref()}
    event = ctx.repo.config()[:telemetry_prefix] ++ [:query]
    resource = owner.__struct__
    config = {self(), ctx.lifecycle_table, resource}
    :ok = :telemetry.attach(handler, event, &refuse_post_write_read/4, config)

    try do
      opts = Keyword.put(opts, :authorize?, false)
      assert {:error, error} = api.expire_previous_secret(owner, opts)
      assert Exception.message(error) =~ "post-retirement read refused"
      assert_received {:post_retirement_read_refused, ^resource}
    after
      :telemetry.detach(handler)
      Process.delete({LifecycleReadPreparation, resource})
    end
  end

  def refuse_post_write_read(_event, _measurements, %{query: query}, {sink, table, resource}) do
    if sink == self() and String.starts_with?(query, "UPDATE") and
         String.contains?(query, ~s("#{table}")) do
      Process.put({LifecycleReadPreparation, resource}, :post_write)
    end
  end

  defp assert_write_target_failure(api, owner, opts) do
    context = Map.put(opts[:context], :fail_read, owner.__struct__)
    before = host_count(context.host)

    assert {:error, error} =
             api.schedule_previous_retirement(
               owner,
               DateTime.add(@clock, 60),
               Keyword.put(opts, :context, context)
             )

    assert Exception.message(error) =~ "lifecycle read refused"
    assert reload(owner).previous_secret_ref == owner.previous_secret_ref
    assert host_count(context.host) == before
  end

  defp authorization(ctx, api, owner, resource, host) do
    other = create_owner(api, resource, host, tenant: 18, authorize?: false)
    other_options = access(host, 18) ++ [authorize?: false, generate: @kind]
    assert {:ok, other, _} = api.roll_secret(other, other_options)

    for {row, opts} <- [
          {owner, expression_denied(access(host, 17))},
          {owner, Keyword.put(access(host, 17), :actor, %{key_admin?: false, write_tenant: 17})},
          {other, access(host, 18)}
        ] do
      tenant = row.tenant_id
      before = Ash.get!(host, tenant, tenant: tenant).count

      assert {:error, %Ash.Error.Forbidden{}} =
               create(api, resource, opts ++ [generate: @kind, fixture_account: "denied"])

      assert {:error, %Ash.Error.Forbidden{}} = api.reissue_secret(row, opts)

      assert {:error, %Ash.Error.Forbidden{}} =
               api.roll_secret(
                 row,
                 Keyword.merge(opts, generate: @kind, now: DateTime.add(@clock, 86_401))
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               api.schedule_previous_retirement(row, DateTime.add(@clock, 45), opts)

      assert {:error, %Ash.Error.Forbidden{}} = api.expire_previous_secret(row, opts)
      assert :ok = ctx.custodian.destroy(row.secret_ref, Integer.to_string(tenant))
      assert {:error, %Ash.Error.Forbidden{}} = api.recover_secret(row, opts ++ [kind: @kind])
      unchanged = reload(row)
      assert unchanged.secret_ref == row.secret_ref
      assert unchanged.previous_secret_ref == row.previous_secret_ref
      assert unchanged.previous_secret_retired_at == row.previous_secret_retired_at
      assert Ash.get!(host, tenant, tenant: tenant).count == before
    end
  end

  defp endpoint_modes(ctx, owner, opts) do
    denied = expression_denied(opts)
    assert {:error, %Ash.Error.Forbidden{}} = Endpoint.disable_native_signing(owner, denied)
    assert {:ok, disabled} = Endpoint.disable_native_signing(owner, opts)
    assert disabled.secret_ref == nil
    assert {:error, :no_current_secret} = Endpoint.recover_secret(disabled, opts ++ [kind: @kind])

    assert {:error, %Ash.Error.Forbidden{}} =
             Endpoint.enable_native_signing(disabled, denied ++ [generate: @kind])

    assert {:ok, enabled, _} = Endpoint.enable_native_signing(disabled, opts ++ [generate: @kind])
    assert {:ok, _} = Endpoint.adopt_keys(enabled, opts)
    assert {:error, %Ash.Error.Forbidden{}} = Endpoint.adopt_keys(enabled, denied)
    assert_adoption_failures(enabled, opts)

    assert {:error, %Ash.Error.Forbidden{}} =
             Endpoint.roll_secret(enabled, denied ++ [new_secret_ref: "denied-byte-ref"])

    assert {:ok, byte_owner} =
             Endpoint.roll_secret(
               enabled,
               opts ++ [new_secret_ref: "missing-byte-ref", overlap_seconds: 0]
             )

    assert_resolvable_byte_refused(byte_owner, opts)
    assert {:ok, repaired, _} = Endpoint.recover_secret(byte_owner, opts ++ [kind: @kind])
    assert repaired.previous_secret_ref == enabled.secret_ref
    assert {:error, %RolledUnderneath{}} = Endpoint.reissue_secret(byte_owner, opts)

    assert :ok = ctx.custodian.destroy(repaired.secret_ref, "17")
    assert :ok = ctx.custodian.destroy(repaired.previous_secret_ref, "17")
    assert {:ok, recovered, _} = Endpoint.recover_secret(repaired, opts ++ [kind: @kind])
    assert recovered.previous_secret_ref == nil
    assert registry(ctx, enabled.secret_ref).state == :retired

    assert {:ok, _, _} =
             Endpoint.roll_secret(recovered, opts ++ [generate: @kind, overlap_seconds: 0])

    before = host_count(opts[:context].host)
    assert {:ok, 1} = Endpoint.expire_previous_secrets(owner.__struct__, tenant: 17, now: @clock)
    assert host_count(opts[:context].host) == before
    legacy_policy(reload(recovered), opts)
  end

  defp assert_adoption_failures(owner, opts) do
    context = Map.put(opts[:context], :fail_read, owner.__struct__)
    assert {:error, read_error} = Endpoint.adopt_keys(owner, context: context, tenant: 17)
    assert Exception.message(read_error) =~ "lifecycle read refused"

    opts = Keyword.update!(opts, :actor, &Map.put(&1, :policy_error?, true))
    assert {:error, policy_error} = Endpoint.adopt_keys(owner, opts)
    assert Exception.message(policy_error) =~ "key policy unavailable"
  end

  defp assert_resolvable_byte_refused(owner, opts) do
    bytes = %{owner.secret_ref => Signing.generate_secret()}
    Application.put_env(:ash_hooks, :issuing_bytes, bytes)

    try do
      assert {:error, :incumbent_usable} =
               Endpoint.recover_secret(owner, opts ++ [kind: @kind])
    after
      Application.put_env(:ash_hooks, :issuing_bytes, %{})
    end
  end

  defp legacy_policy(owner, opts) do
    legacy = {:legacy_hmac, :sha256}
    opts = opts ++ [slot: :legacy, generate: legacy]
    denied = expression_denied(opts)

    assert {:ok, owner, _} = Endpoint.enable_native_signing(owner, opts)

    assert {:error, :incumbent_usable} =
             Endpoint.recover_secret(owner, Keyword.put(opts, :kind, legacy))

    assert {:error, %Ash.Error.Forbidden{}} = Endpoint.roll_secret(owner, denied)
    assert {:ok, rolled, _} = Endpoint.roll_secret(owner, opts)

    assert {:error, %Ash.Error.Forbidden{}} =
             Endpoint.schedule_previous_retirement(rolled, DateTime.add(@clock, 60), denied)

    assert {:error, %Ash.Error.Forbidden{}} = Endpoint.expire_previous_secret(rolled, denied)
    assert reload(rolled).legacy_previous_secret_ref == owner.legacy_secret_ref
  end

  defp expression_denied(opts),
    do: Keyword.put(opts, :actor, %{key_admin?: true, write_tenant: 18})

  def after_next_commit(fun), do: Process.put({__MODULE__, :after_commit}, fun)

  def commit_reply({:ok, _} = result) do
    if after_commit = Process.delete({__MODULE__, :after_commit}), do: after_commit.()

    case Process.delete({__MODULE__, :commit_outcome}) do
      :raise -> raise DBConnection.ConnectionError, message: "lost commit reply"
      :exit -> exit(:lost_commit_reply)
      :throw -> throw(:lost_commit_reply)
      nil -> result
    end
  end

  def commit_reply(result), do: result
end

defmodule AshHooks.Test.KeyLifecycleHook do
  @moduledoc false
  use Ash.Resource.Actions.Implementation

  alias AshHooks.Test.{KeyLifecycleHookCases, LifecycleReadPreparation, LifecycleRegistryChange}

  @impl true
  def run(input, opts, context) do
    args = input.arguments
    config = args.context
    stage = opts[:stage]
    tenant = context.tenant

    host =
      config.host
      |> Ash.Query.do_filter(id: tenant)
      |> lock()
      |> Ash.read_one!(tenant: tenant)

    host
    |> Ash.Changeset.for_update(:update, %{count: host.count + 1}, tenant: tenant)
    |> Ash.update!()

    event =
      {:lifecycle, stage, args.operation, context.actor, args[:identity], args[:record],
       args[:facts], args.tenant}

    send(self(), event)

    if shared = config[:shared], do: send(self(), {:lifecycle_scope, stage, shared})

    if registry = config[:registry] do
      observe_registry(stage, registry, args[:facts], tenant)
    end

    if stage == :before do
      prepare_faults(config)
    end

    if stage == :after and config[:commit_outcome] do
      Process.put({KeyLifecycleHookCases, :commit_outcome}, config.commit_outcome)
    end

    finish(stage, config[:failure])
  end

  defp prepare_faults(config) do
    if resource = config[:fail_read], do: Process.put({LifecycleReadPreparation, resource}, true)

    if registry = config[:refuse_retirement],
      do: Process.put({LifecycleRegistryChange, registry}, true)
  end

  defp observe_registry(:after, registry, %{current_ref: ref}, tenant) do
    row = Ash.get!(registry, ref, tenant: tenant)
    send(self(), {:lifecycle_registry, ref, row.state})
  end

  defp observe_registry(:before, _registry, _facts, _tenant), do: :ok

  defp lock(query) do
    if Ash.DataLayer.data_layer(query.resource) == AshPostgres.DataLayer,
      do: Ash.Query.lock(query, :for_update),
      else: query
  end

  defp finish(stage, {stage, :returned}), do: {:error, "host hook refused the write"}
  defp finish(stage, {stage, :raised}), do: raise("host hook aborted")
  defp finish(stage, {stage, :thrown}), do: throw(:hook_abort)
  defp finish(stage, {stage, :exited}), do: exit(:hook_abort)
  defp finish(:before, _failure), do: :ok
  defp finish(:after, _failure), do: {:ok, true}
end

defmodule AshHooks.Test.KeyLifecyclePolicy do
  @moduledoc false
  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "tenant key administrator"

  @impl true
  def match?(%{policy_error?: true}, _context, _opts), do: {:error, "key policy unavailable"}

  def match?(%{key_admin?: true}, %{subject: %{tenant: tenant}}, _opts)
      when tenant in [17, "17"],
      do: true

  def match?(_actor, _context, _opts), do: false
end

defmodule AshHooks.Test.LifecycleSigner do
  @moduledoc false
  @behaviour AshHooks.Signer

  @impl true
  def sign(_request, _context), do: :skip
end

defmodule AshHooks.Test.LifecycleReadPreparation do
  @moduledoc false
  use Ash.Resource.Preparation

  @impl true
  def prepare(query, _opts, _context) do
    key = {__MODULE__, query.resource}
    fault = Process.get(key)

    cond do
      fault == true ->
        Process.delete(key)
        Ash.Query.add_error(query, "lifecycle read refused")

      fault == :post_write and retirement_read?(query) ->
        Process.delete(key)
        Ash.Query.before_action(query, &refuse_retirement_read/1)

      true ->
        query
    end
  end

  defp retirement_read?(query) do
    # The consistency read is prepared before the lifecycle adds the owner filter.
    query.action.name == :read_custody_owner and is_nil(query.filter) and
      query.context[:private][:internal?] == true
  end

  defp refuse_retirement_read(query) do
    send(self(), {:post_retirement_read_refused, query.resource})
    Ash.Query.add_error(query, "post-retirement read refused")
  end
end

defmodule AshHooks.Test.LifecycleRegistryChange do
  @moduledoc false
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    key = {__MODULE__, changeset.resource}

    if Ash.Changeset.changing_attribute?(changeset, :destroy_after) && Process.delete(key),
      do: Ash.Changeset.add_error(changeset, field: :state, message: "retirement refused"),
      else: changeset
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
