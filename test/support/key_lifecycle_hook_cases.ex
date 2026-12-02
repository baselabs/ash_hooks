# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.KeyLifecycleHookCases do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias AshHooks.Errors.Invalid.{KeyKindMismatch, RolledUnderneath}
  alias AshHooks.Errors.Unknown.CommitUnknown
  alias AshHooks.KeyRegistry.Transitions
  alias AshHooks.Test.KeyLifecycleHook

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
    Map.merge(ctx, %{
      lifecycle_table: Map.fetch!(ctx, table_key),
      owner_lifecycle: lifecycle(),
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
    host = create_host(ctx)
    owner = create_owner(api, owner_resource, host)
    opts = access(host, 17)
    assert host_count(host) == 2
    assert_receive {:store, ref, _, _}
    assert ref == owner.secret_ref
    assert_receive {:lifecycle, :before, operation, %{key_admin?: true}, nil, nil, nil, "17"}
    assert_receive {:lifecycle, :after, ^operation, %{key_admin?: true}, nil, record, facts, "17"}
    assert operation in [:create_with_key, :create_source]
    assert record.id == owner.id
    assert facts.current_ref == owner.secret_ref

    aborts(ctx, api, owner, host)
    owner = commit_unknown(ctx, api, owner, host)
    owner = recovery(ctx, api, owner, opts)
    owner = recover_inconsistent_data(ctx, api, owner, opts)
    assert_write_target_failure(ctx, api, owner, opts)
    authorization(ctx, api, owner, owner_resource, host)
    assert {:ok, expired} = api.expire_previous_secret(owner, opts)

    assert {:error, :previous_secret_changed} =
             api.schedule_previous_retirement(owner, DateTime.add(@clock, 60), opts)

    assert {:ok, unchanged} = api.expire_previous_secret(expired, opts)
    assert unchanged.id == expired.id
    assert unchanged.previous_secret_ref == nil

    if api == AshHooks.Endpoint do
      endpoint_modes(ctx, expired, opts)
    end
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

  defp create_owner(api, resource, host, opts \\ []) do
    opts = access(host, Keyword.get(opts, :tenant, 17)) |> Keyword.merge(opts)
    assert {:ok, owner, _} = create(api, resource, Keyword.put(opts, :generate, @kind))
    owner
  end

  defp create(AshHooks.Endpoint, resource, opts),
    do: AshHooks.Endpoint.create_with_key(resource, %{url: "https://hooks.example.test"}, opts)

  defp create(AshHooks.InboundSource, resource, opts) do
    account_id = Keyword.get(opts, :fixture_account, "account")
    attrs = %{source: :checked, account_id: account_id, provider: :first}
    AshHooks.InboundSource.create_source(resource, attrs, opts)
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

    opts =
      access(host, 17)
      |> Keyword.merge(generate: @kind, context: %{host: host, commit_outcome: :raise})

    assert {:error, %CommitUnknown{operation: :roll_secret, issued_ref: ref}} =
             api.roll_secret(owner, opts)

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

    assert {:error, %RolledUnderneath{}} =
             api.roll_secret(owner, opts ++ [generate: @kind, expected_ref: "stale"])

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
    context = Map.put(opts[:context], :unavailable_table, {ctx.repo, ctx.registry_table})
    before = host_count(context.host)

    assert {:error, %{__exception__: true}} =
             api.recover_secret(owner, Keyword.put(opts, :context, context))

    assert reload(owner).secret_ref == owner.secret_ref
    assert registry(ctx, owner.secret_ref).state == :attached
    assert host_count(context.host) == before
  end

  defp assert_write_target_failure(ctx, api, owner, opts) do
    context = Map.put(opts[:context], :unavailable_table, {ctx.repo, ctx.lifecycle_table})
    before = host_count(context.host)

    assert {:error, %{__exception__: true}} =
             api.schedule_previous_retirement(
               owner,
               DateTime.add(@clock, 60),
               Keyword.put(opts, :context, context)
             )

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
    alias AshHooks.Endpoint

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

    assert {:error, %Ash.Error.Forbidden{}} =
             Endpoint.roll_secret(enabled, denied ++ [new_secret_ref: "denied-byte-ref"])

    assert {:ok, byte_owner} =
             Endpoint.roll_secret(
               enabled,
               opts ++ [new_secret_ref: "missing-byte-ref", overlap_seconds: 0]
             )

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

  defp legacy_policy(owner, opts) do
    alias AshHooks.Endpoint

    legacy = {:legacy_hmac, :sha256}
    opts = opts ++ [slot: :legacy, generate: legacy]
    denied = expression_denied(opts)

    assert {:ok, owner, _} = Endpoint.enable_native_signing(owner, opts)
    assert {:error, %Ash.Error.Forbidden{}} = Endpoint.roll_secret(owner, denied)
    assert {:ok, rolled, _} = Endpoint.roll_secret(owner, opts)

    assert {:error, %Ash.Error.Forbidden{}} =
             Endpoint.schedule_previous_retirement(rolled, DateTime.add(@clock, 60), denied)

    assert {:error, %Ash.Error.Forbidden{}} = Endpoint.expire_previous_secret(rolled, denied)
    assert reload(rolled).legacy_previous_secret_ref == owner.legacy_secret_ref
  end

  defp expression_denied(opts),
    do: Keyword.put(opts, :actor, %{key_admin?: true, write_tenant: 18})

  def commit_reply({:ok, _} = result) do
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

  alias AshHooks.Test.KeyLifecycleHookCases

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

    if registry = config[:registry] do
      observe_registry(stage, registry, args[:facts], tenant)
    end

    if stage == :before and config[:unavailable_table] do
      {repo, table} = config.unavailable_table
      repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")
    end

    if stage == :after and config[:commit_outcome] do
      Process.put({KeyLifecycleHookCases, :commit_outcome}, config.commit_outcome)
    end

    finish(stage, config[:failure])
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
