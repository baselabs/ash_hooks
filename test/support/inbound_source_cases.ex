# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.SourceProvider do
  @moduledoc false
  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

  @compile {:no_warn_undefined, Plug.Conn}
  alias AshHooks.Provider.Signature

  @impl true
  def verify_signature(body, context, %AshHooks.Custody.Key{} = key) do
    digest = if elem(key.kind, 0) == :sender_hmac, do: elem(key.kind, 1), else: :sha256

    with :ok <- Signature.hmac(body, context.headers["x-signature"], key, digest: digest),
         :ok <- check_timestamp(context) do
      check_payload(body, context)
    end
  end

  def verify_signature(body, context, %AshHooks.Custody.PublicKey{} = public_key) do
    notify({:pinned_key, public_key})
    Signature.ed25519(body, context.headers["x-signature"], public_key)
  end

  defp check_payload(body, context) do
    if context.headers["x-json-check"] == "required" do
      case Jason.decode(body) do
        {:ok, _} -> :ok
        {:error, _} -> {:error, :malformed_payload}
      end
    else
      :ok
    end
  end

  defp check_timestamp(context) do
    case context.headers["x-timestamp"] do
      nil -> :ok
      timestamp -> Signature.check_timestamp(timestamp, context, 60)
    end
  end

  @impl true
  def parse_event_type(_payload, context) do
    notify({:parsed, context})
    {:ok, :checked}
  end

  @impl true
  def event_identity(%{"id" => id}, context) do
    notify({:identified, context})
    {:ok, id}
  end

  @impl true
  def handle_event(type, payload, context) do
    notify({:handled, __MODULE__, self(), context})

    if payload["block"], do: Process.sleep(:infinity)

    if payload["retry"],
      do: {:error, :retry, :requested_retry},
      else: {:ok, %AshHooks.Provider.Event{type: type, payload: payload}}
  end

  @impl true
  def handshake(%{query_params: %{"challenge" => challenge}}),
    do: {:respond, 200, [], challenge}

  def handshake(_), do: :deliver

  @impl true
  def response({:error, :source_paused}) do
    notify(:paused_response)
    :default
  end

  def response(_), do: :default

  defp notify(message) do
    if sink = Application.get_env(:ash_hooks, :source_test_sink), do: send(sink, message)
  end
end

defmodule AshHooks.Test.OtherSourceProvider do
  @moduledoc false
  alias AshHooks.Errors.Invalid.UnknownSource

  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

  @impl true
  def parse_event_type(_), do: {:ok, :checked}
  @impl true
  def event_identity(%{"id" => id}), do: {:ok, id}
  @impl true
  def handle_event(type, payload) do
    send(Application.fetch_env!(:ash_hooks, :source_test_sink), {:handled, __MODULE__})
    {:ok, %AshHooks.Provider.Event{type: type, payload: payload}}
  end

  @impl true
  def response({:error, %UnknownSource{}} = outcome) do
    send(Application.fetch_env!(:ash_hooks, :source_test_sink), {:provider_response, outcome})
    :default
  end

  def response(_outcome), do: :default
end

defmodule AshHooks.Test.EndpointBoundProvider do
  @moduledoc false
  use AshHooks.Provider, verify: [algorithm: :standard_webhooks]

  @impl true
  def verify_signature(body, context, key) do
    with :ok <- super(body, context, key) do
      if rotate = context[:host_context], do: rotate.(key)
      :ok
    end
  end
end

defmodule AshHooks.Test.BodyMacHandshakeProvider do
  @moduledoc false
  use AshHooks.Provider, verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

  @impl true
  def handshake(_request), do: {:respond, 200, [], "challenge"}
end

defmodule AshHooks.Test.DeclarationContextProvider do
  @moduledoc false
  alias AshHooks.Test.SourceProvider

  use AshHooks.Provider,
    verify: [algorithm: :hmac_sha256, signature: {:header, "x-signature"}]

  @impl true
  def parse_event_type(payload, context),
    do: SourceProvider.parse_event_type(payload, context)

  @impl true
  def event_identity(payload, context),
    do: SourceProvider.event_identity(payload, context)

  @impl true
  def handle_event(type, payload, context),
    do: SourceProvider.handle_event(type, payload, context)
end

defmodule AshHooks.Test.InboundSourceCases do
  @moduledoc false
  @compile {:no_warn_undefined, [AshHooks.Plug, Plug.Conn, Plug.Test]}
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  alias Ash.DataLayer.Ets
  alias AshHooks.Custody.PublicKey
  alias AshHooks.Errors.Invalid.{KeyKindMismatch, RolledUnderneath}
  alias AshHooks.Errors.Invalid.UnknownSource
  alias AshHooks.Errors.Unknown.KeyUnavailable
  alias AshHooks.{InboundSource, Ingress, KeyRegistry, Signing}
  alias AshHooks.KeyRegistry.Transitions

  alias AshHooks.Test.{
    AnswerCustodian,
    CustodySigningCases,
    EndpointBoundProvider,
    KeyIssuingCases,
    KeyLifecycleHookCases,
    KeyRegistryCases,
    OtherSourceProvider,
    SignedBodyProvider,
    SourceProvider,
    VendorKeyFormat
  }

  @kind {:standard_webhooks, :v1}
  @clock ~U[2026-11-14 12:00:00.000000Z]

  def setup_all(module, layer, repo, prefix) do
    ctx = CustodySigningCases.setup_all(module, layer, repo, prefix)
    source = Module.concat(module, Source)
    ledger = Module.concat(module, SourceLedger)

    ctx =
      Map.merge(ctx, %{
        source: source,
        source_ledger: ledger,
        source_table: prefix <> "_sources",
        source_ledger_table: prefix <> "_receipts"
      })

    compile_source_graph(ctx)
    id = if ctx.storage == :postgres, do: "UUID", else: "TEXT"
    time = if ctx.storage == :postgres, do: "TIMESTAMP(6)", else: "TEXT"
    term = if ctx.storage == :postgres, do: "BYTEA", else: "BLOB"

    ctx.repo.query!(
      "CREATE TABLE #{ctx.source_table} (id #{id} PRIMARY KEY, tenant_id bigint NOT NULL, source TEXT NOT NULL, account_id TEXT NOT NULL, provider TEXT NOT NULL, url TEXT, secret_ref TEXT, secret_kind #{term}, previous_secret_ref TEXT, previous_secret_kind #{term}, public_key #{term}, public_key_kind #{term}, paused BOOLEAN NOT NULL DEFAULT FALSE, secret_created_at #{time}, secret_first_used_at #{time}, previous_secret_created_at #{time}, previous_secret_first_used_at #{time}, previous_secret_retired_at #{time}, CHECK (url != 'https://hooks.example.test/refuse-use' OR secret_first_used_at IS NULL))",
      [],
      log: false
    )

    ctx.repo.query!(
      "CREATE UNIQUE INDEX #{ctx.source_table}_unique_source_index ON #{ctx.source_table} (tenant_id, source, account_id)",
      [],
      log: false
    )

    create_ledger_table(ctx, ctx.repo)

    on_exit(fn ->
      ctx.repo.query!("DROP TABLE #{ctx.source_ledger_table}", [], log: false)
      ctx.repo.query!("DROP TABLE #{ctx.source_table}", [], log: false)

      for module <- [source, ledger] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    ctx
  end

  def separate_ledger(ctx, layer, repo) do
    ctx =
      Map.merge(ctx, %{
        source: Module.concat(ctx.source, SeparateLedger),
        source_ledger: Module.concat(ctx.source_ledger, SeparateLedger),
        ledger_layer: layer,
        ledger_repo: repo
      })

    compile_source_graph(ctx)

    if repo, do: create_ledger_table(ctx, repo)

    on_exit(fn ->
      if layer == Ets, do: Ets.stop(ctx.source_ledger, 17)
      purge_modules([ctx.source, ctx.source_ledger])
    end)

    ctx
  end

  defp create_ledger_table(ctx, repo) do
    {id, json, time} =
      if ctx.storage == :postgres,
        do: {"UUID", "JSONB", "TIMESTAMP(6)"},
        else: {"TEXT", "TEXT", "TEXT"}

    repo.query!(
      "CREATE TABLE #{ctx.source_ledger_table} (id #{id} PRIMARY KEY, tenant_id bigint NOT NULL, account_id TEXT NOT NULL, provider TEXT NOT NULL, provider_alias TEXT, external_event_id TEXT NOT NULL, external_event_type TEXT, payload #{json} NOT NULL, payload_digest TEXT NOT NULL, status TEXT NOT NULL, fencing_token bigint NOT NULL DEFAULT 0, lease_expires_at #{time}, error_class TEXT, attempts bigint NOT NULL DEFAULT 0, replay_identity TEXT, inserted_at #{time}, updated_at #{time}, CHECK (external_event_id != 'refuse-claim' OR attempts = 0))",
      [],
      log: false
    )

    repo.query!(
      "CREATE UNIQUE INDEX #{ctx.source_ledger_table}_unique_ingest_index ON #{ctx.source_ledger_table} (tenant_id, provider, external_event_id, account_id)",
      [],
      log: false
    )
  end

  def clean(ctx) do
    KeyIssuingCases.clean(ctx)
    ctx.repo.query!("DELETE FROM #{ctx.source_ledger_table}", [], log: false)
    ctx.repo.query!("DELETE FROM #{ctx.source_table}", [], log: false)
    Application.put_env(:ash_hooks, :source_test_sink, self())
    on_exit(fn -> Application.delete_env(:ash_hooks, :source_test_sink) end)
    :ok
  end

  def cases do
    [
      :vendor_source_keys,
      :key_lifecycle_hooks,
      :parsed_attach,
      :parsed_delivery,
      :parsed_source,
      :creation,
      :direct_ref_refused,
      :import_kinds,
      :generation_refusals,
      :roll_gate,
      :concurrent_rolls,
      :reissue,
      :displaced_verification,
      :concurrent_reissue_roll,
      :retirement,
      :resolution,
      :verification,
      :first_use_failure,
      :previous_key,
      :protected_rotation,
      :protected_plug_resolution,
      :protected_plug_response_policy,
      :protected_enrollment_refusals,
      :signed_timestamp_enrollment,
      :signed_timestamp_reissue_race,
      :signed_timestamp_roll_race,
      :signed_timestamp_retirement_schedule_race,
      :overlap_failure,
      :overlap_stale_timestamp,
      :declaration_context,
      :two_tenants,
      :unknown_source,
      :plug_resolution_failures,
      :paused_source,
      :durable_provider,
      :independent_recovery,
      :nil_alias_exclusion,
      :adoption,
      :adoption_failure,
      :adoption_live_claim,
      :adoption_crash,
      :adoption_transaction,
      :concurrent_adoption,
      :adoption_validation,
      :callback_context,
      :composite_context,
      :public_key,
      :public_key_inputs,
      :public_key_hmac_confusion,
      :endpoint_bound_pins,
      :endpoint_bound_pin_rotation,
      :endpoint_bound_pin_custody_conflict,
      :outer_transaction,
      :required_tenant,
      :missing_previous_deadline,
      :unknown_alias,
      :undated_previous
    ]
  end

  def issuing_case(ctx, name) do
    source_ctx =
      ctx
      |> Map.put(:source_owner?, true)
      |> Map.put(:endpoint, ctx.source)
      |> Map.put(:endpoint_table, ctx.source_table)

    apply(KeyIssuingCases, name, [source_ctx])
  end

  def vendor_source_keys(ctx) do
    source = Module.concat(ctx.source, VendorFormat)
    compile_source(ctx, source, key_format: VendorKeyFormat)
    ctx = %{ctx | source: source}

    assert {:ok, generated, vendor} = create(ctx)
    assert {:ok, :hmac_secret, material} = VendorKeyFormat.decode(vendor)
    assert {:ok, signature} = ctx.custodian.sign(generated.secret_ref, "17", @kind, "{}")
    assert signature == :crypto.mac(:hmac, :sha256, material, "{}")

    for {kind, tenant} <- [
          {@kind, 18},
          {{:sender_hmac, :sha256}, 19},
          {{:legacy_hmac, :sha256}, 20}
        ] do
      raw = :crypto.strong_rand_bytes(24) |> Base.encode64()
      previous = :crypto.strong_rand_bytes(24) |> Base.encode64()
      assert byte_size(raw) == 32

      assert {:ok, row} =
               create(ctx,
                 tenant: tenant,
                 material: raw,
                 kind: kind,
                 previous: previous,
                 previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
               )

      assert_source_bytes(ctx, row, kind, raw, previous)
    end

    assert {:ok, rolled, disclosure} =
             InboundSource.roll_secret(generated, tenant: 17, generate: @kind)

    assert {:ok, :hmac_secret, _} = VendorKeyFormat.decode(disclosure)
    assert :ok = ctx.custodian.destroy(rolled.secret_ref, "17")
    assert {:ok, _, replacement} = InboundSource.recover_secret(rolled, tenant: 17, kind: @kind)
    assert {:ok, :hmac_secret, _} = VendorKeyFormat.decode(replacement)
    assert_raw_source_seeds(ctx)
    assert_vendor_public_pins(ctx)
  end

  defp assert_source_bytes(ctx, row, kind, current, previous) do
    for {ref, bytes} <- [{row.secret_ref, current}, {row.previous_secret_ref, previous}] do
      signature = :crypto.mac(:hmac, :sha256, bytes, "{}")

      assert :ok =
               ctx.custodian.verify(ref, Integer.to_string(row.tenant_id), kind, "{}", signature)
    end
  end

  defp assert_raw_source_seeds(ctx) do
    kind = {:standard_webhooks, :v1a}
    seed = :crypto.strong_rand_bytes(24) |> Base.encode64()
    previous = :crypto.strong_rand_bytes(24) |> Base.encode64()

    assert {:ok, row} =
             create(ctx,
               tenant: 23,
               material: seed,
               kind: kind,
               previous: previous,
               previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
             )

    for {ref, bytes} <- [{row.secret_ref, seed}, {row.previous_secret_ref, previous}] do
      {public, _} = :crypto.generate_key(:eddsa, :ed25519, bytes)
      assert {:ok, ^public} = ctx.custodian.public_key(ref, "23", kind)
    end
  end

  defp assert_vendor_public_pins(ctx) do
    attrs = %{attrs() | provider: :endpoint_bound}
    {public, secret} = endpoint_bound_pair()
    {other, _} = endpoint_bound_pair()
    "whpk_" <> first = public
    "whpk_" <> second = other
    vendor_public = VendorKeyFormat.encode(:ed25519_public, Base.decode64!(first))
    vendor_other = VendorKeyFormat.encode(:ed25519_public, Base.decode64!(second))
    kind = {:standard_webhooks, :v2a, "endpoint-a"}

    assert {:ok, pin} =
             create(ctx, tenant: 21, attrs: attrs, public_key: [vendor_other, public], kind: kind)

    assert pin.public_key == [other, public]

    assert {:ok, updated} =
             InboundSource.register_public_key(pin, [other, vendor_public],
               tenant: 21,
               kind: kind
             )

    assert updated.public_key == [other, public]
    {body, headers} = endpoint_bound_request(secret, "endpoint-a")

    assert {:ok, key} = PublicKey.new(updated.public_key, updated.public_key_kind)
    assert :ok = EndpointBoundProvider.verify_signature(body, %{headers: headers}, key)

    assert {:error, %KeyKindMismatch{}} =
             InboundSource.register_public_key(
               pin,
               VendorKeyFormat.invalid_checksum(vendor_public),
               tenant: 21,
               kind: kind
             )

    assert {:ok, v1a} =
             create(ctx,
               tenant: 22,
               attrs: attrs,
               public_key: vendor_public,
               kind: {:standard_webhooks, :v1a}
             )

    assert v1a.public_key == public

    assert {:ok, pin} =
             InboundSource.register_public_key(v1a, vendor_public, tenant: 22, kind: kind)

    assert pin.public_key == public

    assert {:ok, direct} =
             Ash.update(
               pin,
               %{public_key: vendor_other, public_key_kind: {:standard_webhooks, :v1a}},
               action: :register_public_key,
               tenant: 22,
               authorize?: false
             )

    assert direct.public_key == other

    args = %{public_key: VendorKeyFormat.invalid_checksum(vendor_other), public_key_kind: kind}

    assert {:error, error} =
             Ash.update(direct, args, action: :register_public_key, tenant: 22, authorize?: false)

    refute inspect(error) =~ args.public_key
    assert Ash.get!(ctx.source, direct.id, tenant: 22, authorize?: false).public_key == other

    bytes = Base.decode64!(first)
    assert {:ok, raw} = create(ctx, tenant: 24, public_key: bytes, kind: :ed25519)
    assert raw.public_key == bytes
  end

  def creation(ctx) do
    for tenant <- [17, 18] do
      assert {:ok, row, "whsec_" <> _ = disclosure} = create(ctx, tenant: tenant)
      assert row.secret_kind == @kind
      assert row.secret_created_at == @clock
      assert row.secret_first_used_at == nil
      assert [registry] = Ash.read!(ctx.registry, tenant: tenant, authorize?: false)
      assert registry.owner_resource == ctx.source
      assert registry.owner_key == AshHooks.PrimaryKey.encode(row)
      assert registry.custody_tenant == Integer.to_string(tenant)
      refute inspect(row) =~ disclosure
      assert {:ok, :created, %{status: :processed}} = ingest(ctx, disclosure, tenant: tenant)
    end
  end

  def direct_ref_refused(ctx) do
    assert {:error, _} =
             Ash.create(ctx.source, attrs() |> Map.put(:secret_ref, "direct"),
               tenant: 17,
               authorize?: false
             )

    assert {:error, _} = create(ctx, attrs: attrs() |> Map.put(:secret_ref, "direct"))
    assert Enum.all?(registry_rows(ctx), &(&1.state == :retired))
  end

  def import_kinds(ctx) do
    for kind <-
          [@kind, {:standard_webhooks, :v1a}, {:legacy_hmac, :sha256}] ++
            Enum.map([:sha1, :sha256, :sha384, :sha512], &{:sender_hmac, &1}),
        tenant <- [17, 18] do
      material = :crypto.strong_rand_bytes(32)

      assert {:ok, row} =
               create(ctx,
                 material: material,
                 kind: kind,
                 tenant: tenant,
                 attrs: Map.put(attrs(), :account_id, inspect(kind))
               )

      assert row.secret_kind == kind

      assert {:ok, _} =
               InboundSource.roll_secret(row, tenant: tenant, material: material, kind: kind)
    end
  end

  def generation_refusals(ctx) do
    for kind <- [
          {:sender_hmac, :sha256},
          {:standard_webhooks, :v1a},
          {:legacy_hmac, :sha256},
          :unknown
        ] do
      assert {:error, :kind_not_allowed} = create(ctx, generate: kind)
    end

    assert registry_rows(ctx) == []

    assert {:error, :key_input_required} =
             InboundSource.create_source(ctx.source, attrs(), tenant: 17)

    for opts <- [
          [material: nil, kind: @kind],
          [material: 123, kind: @kind],
          [material: "", kind: @kind],
          [material: "sender", kind: :unknown],
          [material: "sender", kind: @kind, generate: @kind],
          [new_secret_ref: "direct"],
          [public_key: nil, kind: :ed25519],
          [public_key: <<0::256>>, generate: @kind],
          [public_key: <<0::256>>, material: :crypto.strong_rand_bytes(32), kind: @kind],
          [
            public_key: <<0::256>>,
            previous: :crypto.strong_rand_bytes(32),
            previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
          ]
        ] do
      assert {:error, _} = InboundSource.create_source(ctx.source, attrs(), [tenant: 17] ++ opts)
    end

    assert registry_rows(ctx) == []
    assert {:ok, row} = create(ctx, material: "sender", kind: {:sender_hmac, :sha256})
    before = registry_rows(ctx)
    assert {:error, :kind_not_allowed} = InboundSource.reissue_secret(row, tenant: 17)

    for kind <- [
          {:sender_hmac, :sha256},
          {:standard_webhooks, :v1a},
          {:legacy_hmac, :sha256},
          :unknown
        ] do
      assert {:error, :kind_not_allowed} =
               InboundSource.roll_secret(row, tenant: 17, generate: kind)
    end

    assert registry_rows(ctx) == before
  end

  def roll_gate(ctx) do
    {:ok, row, _} = create(ctx)

    for overlap <- [-1, 1.5, "1"] do
      assert {:error, :invalid_overlap} =
               InboundSource.roll_secret(row,
                 tenant: 17,
                 generate: @kind,
                 overlap_seconds: overlap
               )
    end

    {:ok, rolled, _} =
      InboundSource.roll_secret(row,
        tenant: 17,
        generate: @kind,
        now: @clock,
        overlap_seconds: 10
      )

    assert {:error, :overlap_active} =
             InboundSource.roll_secret(rolled, tenant: 17, generate: @kind, now: @clock)

    assert {:ok, _, _} =
             InboundSource.roll_secret(rolled,
               tenant: 17,
               generate: @kind,
               now: DateTime.add(@clock, 10)
             )

    assert Enum.find(registry_rows(ctx), &(&1.ref == row.secret_ref)).state == :retired

    resource = Module.concat(ctx.source, BoundedOverlap)
    compile_source(ctx, resource, max_overlap_seconds: 60, default_overlap_seconds: 0)

    {:ok, bounded, _} =
      create(%{ctx | source: resource}, attrs: %{attrs() | account_id: "bounded"})

    before = registry_rows(ctx)

    assert {:error, {:overlap_exceeds_max, 60}} =
             InboundSource.roll_secret(bounded, tenant: 17, generate: @kind, overlap_seconds: 61)

    assert registry_rows(ctx) == before

    assert {:ok, immediate, _} =
             InboundSource.roll_secret(bounded, tenant: 17, generate: @kind, now: @clock)

    assert immediate.previous_secret_retired_at == @clock

    assert {:error, {:overlap_exceeds_max, 60}} =
             InboundSource.schedule_previous_retirement(immediate, DateTime.add(@clock, 61),
               tenant: 17,
               now: @clock
             )

    assert {:ok, _, _} =
             InboundSource.roll_secret(immediate, tenant: 17, generate: @kind, now: @clock)
  end

  def concurrent_rolls(ctx) do
    {:ok, row, _} = create(ctx)

    KeyIssuingCases.race(ctx, [
      fn -> InboundSource.roll_secret(row, tenant: 17, generate: @kind) end,
      fn -> InboundSource.roll_secret(row, tenant: 17, generate: @kind) end
    ])
  end

  def reissue(ctx) do
    {:ok, row, previous_disclosure} = create(ctx)

    {:ok, rolled, replaced_disclosure} =
      InboundSource.roll_secret(row, tenant: 17, generate: @kind)

    assert {:ok, replaced, disclosure} = InboundSource.reissue_secret(rolled, tenant: 17)
    assert replaced.previous_secret_ref == rolled.previous_secret_ref
    assert replaced.previous_secret_retired_at == rolled.previous_secret_retired_at
    assert {:ok, :created, %{status: :processed}} = ingest(ctx, disclosure)

    assert {:ok, :created, %{status: :processed}} =
             ingest(ctx, previous_disclosure, id: "previous-after-reissue")

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, replaced_disclosure, id: "replaced-after-reissue")

    assert Enum.find(registry_rows(ctx), &(&1.ref == rolled.secret_ref)).state == :retired

    assert {:ok, _} =
             KeyRegistry.sweep(ctx.registry,
               tenant: 17,
               now: DateTime.add(DateTime.utc_now(), 901)
             )

    assert Enum.find(registry_rows(ctx), &(&1.ref == rolled.secret_ref)).state == :destroyed
  end

  def concurrent_reissue_roll(ctx) do
    {:ok, row, _} = create(ctx)

    KeyIssuingCases.race(ctx, [
      fn -> InboundSource.reissue_secret(row, tenant: 17) end,
      fn -> InboundSource.roll_secret(row, tenant: 17, generate: @kind) end
    ])
  end

  def displaced_verification(ctx) do
    {:ok, row, _} = create(ctx)

    assert {:ok, resolved} =
             Ingress.resolve_source(ctx.source_ledger, :checked,
               tenant: 17,
               scope: %{account_id: "account"}
             )

    {:ok, fresh, disclosure} = InboundSource.reissue_secret(row, tenant: 17)
    assert fresh.secret_ref != row.secret_ref
    assert {:ok, _} = KeyRegistry.sweep(ctx.registry, tenant: 17)
    assert Enum.find(registry_rows(ctx), &(&1.ref == row.secret_ref)).state == :destroyed

    assert {:ok, :created, %{status: :processed}} =
             ingest(ctx, disclosure, resolved_source: resolved)

    # A missing reference still held by the source remains a configuration error.
    :ok = ctx.custodian.destroy(fresh.secret_ref, "17")

    assert {:error, %AshHooks.Errors.Invalid.UnknownKey{}} =
             ingest(ctx, disclosure, id: "still-held")

    Ash.destroy!(fresh, tenant: 17, authorize?: false)

    assert {:error, %UnknownSource{}} =
             ingest(ctx, disclosure, id: "owner-removed", resolved_source: resolved)
  end

  def retirement(ctx) do
    {:ok, row, _} = create(ctx)
    assert {:ok, _} = InboundSource.expire_previous_secret(row, tenant: 17)

    assert {:error, :no_previous_secret} =
             InboundSource.schedule_previous_retirement(row, DateTime.add(@clock, 10),
               tenant: 17,
               now: @clock
             )

    {:ok, rolled, _} = InboundSource.roll_secret(row, tenant: 17, generate: @kind, now: @clock)

    assert {:error, :invalid_retirement_time} =
             InboundSource.schedule_previous_retirement(rolled, :invalid, tenant: 17)

    assert {:error, :retirement_in_past} =
             InboundSource.schedule_previous_retirement(rolled, DateTime.add(@clock, -1),
               tenant: 17,
               now: @clock
             )

    assert {:ok, dated} =
             InboundSource.schedule_previous_retirement(rolled, DateTime.add(@clock, 10),
               tenant: 17,
               now: @clock
             )

    assert {:ok, 1} =
             InboundSource.expire_previous_secrets(ctx.source,
               tenant: 17,
               now: DateTime.add(@clock, 10)
             )

    assert {:ok, _, _} =
             InboundSource.roll_secret(reload(dated),
               tenant: 17,
               generate: @kind,
               overlap_seconds: 0
             )
  end

  def resolution(ctx) do
    {:ok, row, _} = create(ctx)
    observe_queries(ctx)

    assert {:ok, resolved} =
             Ingress.resolve_source(ctx.source_ledger, :checked,
               tenant: 17,
               scope: %{"account_id" => "account"}
             )

    assert resolved.name == :checked
    assert resolved.provider_alias == :first
    assert resolved.provider == SourceProvider
    assert resolved.scope == %{account_id: "account"}
    assert [%AshHooks.Custody.Key{ref: ref, tenant: "17"}] = resolved.keys
    assert ref == row.secret_ref
    assert_received {:source_query, _}

    for scope <- [
          %{},
          %{account_id: nil},
          %{account_id: %{}},
          %{account_id: ""},
          %{account_id: String.duplicate("a", 65)},
          %{account_id: "account", other: 1}
        ] do
      assert {:error, %AshHooks.Errors.Invalid.MalformedPayload{}} =
               Ingress.resolve_source(ctx.source_ledger, :checked, tenant: 17, scope: scope)
    end

    refute_received {:source_query, _}
  end

  def verification(ctx) do
    {:ok, row, disclosure} = create(ctx)
    assert {:ok, :created, %{status: :processed}} = ingest(ctx, disclosure)
    assert reload(row).secret_first_used_at
    refute reload(row).previous_secret_first_used_at

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, Signing.generate_secret())

    if Code.ensure_loaded?(Plug.Test) do
      assert plug(ctx, "{}", headers: [{"x-signature", String.duplicate("0", 64)}]).status == 400
      assert_received {:host_response, {:error, %AshHooks.Errors.Invalid.InvalidSignature{}}}
    end
  end

  def previous_key(ctx) do
    previous = :crypto.strong_rand_bytes(32)

    {:ok, row, current} =
      create(ctx, previous: previous, previous_retires_at: DateTime.add(DateTime.utc_now(), 60))

    assert {:ok, _, %{status: :processed}} =
             ingest(ctx, "whsec_" <> Base.encode64(previous), id: "previous")

    assert reload(row).previous_secret_first_used_at
    refute reload(row).secret_first_used_at
    assert {:ok, _, %{status: :processed}} = ingest(ctx, current, id: "current")

    ended =
      update!(reload(row), previous_secret_retired_at: DateTime.add(DateTime.utc_now(), -1))

    assert ended.previous_secret_ref == row.previous_secret_ref

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, "whsec_" <> Base.encode64(previous), id: "ended-before-sweep")

    assert {:ok, _} = InboundSource.expire_previous_secret(ended, tenant: 17)

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, "whsec_" <> Base.encode64(previous), id: "expired")
  end

  def overlap_failure(ctx) do
    previous = :crypto.strong_rand_bytes(32)

    {:ok, row, _} =
      create(ctx,
        previous: previous,
        previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
      )

    # Both callbacks still verify against the real store. Only the selected
    # previous reference reports the one-answer outage.
    AnswerCustodian.configure(
      ctx.custodian,
      {:for_ref, row.previous_secret_ref, {:error, :unavailable}},
      self()
    )

    Application.put_env(
      :ash_hooks,
      :issuing_custodian,
      {AshHooks.Test.AnswerCustodian, self(), ctx.repo}
    )

    assert {:error, %AshHooks.Errors.Unknown.KeyUnavailable{}} =
             ingest(ctx, "whsec_" <> Base.encode64(previous))

    assert_received {:custody_verify, current, "17", @kind}
    assert current == row.secret_ref
    assert_received {:custody_verify, previous_ref, "17", @kind}
    assert previous_ref == row.previous_secret_ref

    if Code.ensure_loaded?(Plug.Test) do
      assert AshHooks.Plug.default_response(
               {:error, KeyUnavailable.exception([])},
               AshHooks.Plug.init(resource: ctx.source_ledger, source: :checked)
             ) == {503, [{"retry-after", "60"}], ""}
    end
  end

  def protected_rotation(ctx) do
    enrollment = %{source: :protected, account_id: "account", provider: :second}
    {:ok, source, old} = create(ctx, attrs: enrollment)
    {:ok, _, sibling} = create(ctx, attrs: %{enrollment | account_id: "sibling"})

    {:ok, resolved} =
      Ingress.resolve_source(ctx.source_ledger, :protected,
        tenant: 17,
        scope: %{account_id: "account"}
      )

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, old,
               source: :protected,
               account_id: "sibling",
               resolved_source: resolved
             )

    assert receipts(ctx) == []

    assert {:ok, :created, first} = ingest(ctx, old, source: :protected)
    assert_receive {:handled, OtherSourceProvider}

    assert {:ok, 1} =
             Ingress.compact_replay_receipts(ctx.source_ledger,
               tenant: 17,
               older_than: DateTime.add(DateTime.utc_now(), 1)
             )

    clock = DateTime.utc_now()

    {:ok, rotated, current} =
      InboundSource.roll_secret(source,
        tenant: 17,
        generate: @kind,
        now: clock,
        overlap_seconds: 60
      )

    assert {:ok, :duplicate, %{id: id, replay_identity: :compacted}} =
             ingest(ctx, old, source: :protected)

    assert id == first.id

    assert {:ok, :duplicate, %{id: ^id}} = ingest(ctx, current, source: :protected)

    assert {:ok, _} =
             InboundSource.expire_previous_secret(rotated,
               tenant: 17,
               now: DateTime.add(clock, 61)
             )

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, old, source: :protected)

    assert {:ok, :duplicate, %{id: ^id}} = ingest(ctx, current, source: :protected)
    refute_receive {:handled, OtherSourceProvider}

    assert {:ok, :created, separate} =
             ingest(ctx, sibling, source: :protected, account_id: "sibling")

    assert separate.id != id
    assert separate.external_event_id == first.external_event_id
    assert_receive {:handled, OtherSourceProvider}
  end

  def protected_enrollment_refusals(ctx) do
    enrollment = %{source: :protected, account_id: "wrong-provider", provider: :first}
    assert {:ok, _, disclosure} = create(ctx, attrs: enrollment)

    assert {:error, %UnknownSource{}} =
             ingest(ctx, disclosure, source: :protected, account_id: "wrong-provider")

    if Code.ensure_loaded?(Plug.Test) do
      assert protected_plug(ctx, "{}", account_id: "wrong-provider").status == 404
    end

    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    attrs = %{enrollment | account_id: "public-key-only", provider: :second}

    assert {:ok, %{secret_ref: nil}} =
             create(ctx, attrs: attrs, public_key: public, kind: :ed25519)

    body = ~s({"id":"public-key-only"})
    signature = Base.encode64(:crypto.sign(:eddsa, :none, body, [private, :ed25519]))

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             Ingress.ingest(ctx.source_ledger, :protected, body, %{
               tenant: 17,
               scope: %{account_id: "public-key-only"},
               headers: %{"x-signature" => signature}
             })

    assert receipts(ctx) == []
    refute_received {:handled, OtherSourceProvider}
    refute_received {:handled, SourceProvider, _, _}
  end

  def protected_plug_resolution(ctx) do
    if Code.ensure_loaded?(Plug.Test) do
      enrollment = %{source: :protected, account_id: "account", provider: :second}
      {:ok, _source, "whsec_" <> key} = create(ctx, attrs: enrollment)
      body = ~s({"id":"http-protected"})
      signature = :crypto.mac(:hmac, :sha256, Base.decode64!(key), body)
      headers = [{"x-signature", Base.encode16(signature, case: :lower)}]

      observe_queries(ctx)
      assert protected_plug(ctx, body, headers: headers).status == 200
      assert_received {:source_query, "SELECT " <> _}
      refute_received {:source_query, "SELECT " <> _}
      assert_received {:handled, OtherSourceProvider}
      assert [%{status: :processed, account_id: "account", tenant_id: 17}] = receipts(ctx)

      assert protected_plug(ctx, body, method: :get, account_id: "absent").status == 405
      refute_received {:source_query, "SELECT " <> _}
    end
  end

  def signed_timestamp_enrollment(ctx) do
    attributes = %{source: :signed_time, account_id: "account", provider: :signed_body}
    assert {:ok, _, disclosure} = create(ctx, attrs: attributes)

    assert {:ok, _, wrong_key} =
             create(ctx, attrs: %{attributes | account_id: "wrong", provider: :first})

    body = Jason.encode!(%{"sent_at" => System.system_time(:millisecond)})

    assert {:error, %UnknownSource{}} =
             ingest(ctx, wrong_key, source: :signed_time, account_id: "wrong", body: body)

    assert {:ok, :created, %{provider_alias: :signed_body, status: :processed}} =
             ingest(ctx, disclosure, source: :signed_time, body: body)

    assert_received {:signed_body_handled, _}

    assert {:ok, 0} =
             Ingress.prune(ctx.source_ledger,
               tenant: 17,
               older_than: DateTime.add(DateTime.utc_now(), 3_600)
             )
  end

  def signed_timestamp_reissue_race(ctx) do
    {:ok, source, displaced} = create_signed_time(ctx)
    body = Jason.encode!(%{"sent_at" => System.system_time(:millisecond)})
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ash_hooks, :ingress, :verify],
        fn _, _, metadata, sink -> send(sink, {:verified_snapshot, self(), metadata}) end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    %Task{pid: pid} = request = pending_signed_request(ctx, displaced, source.secret_ref, body)
    assert {:ok, _, replacement} = InboundSource.reissue_secret(source, tenant: 17)
    assert Enum.find(registry_rows(ctx), &(&1.ref == source.secret_ref)).state == :retired

    send(pid, :verify)
    assert {:error, %KeyUnavailable{}} = Task.await(request, 15_000)
    assert_received {:verified_snapshot, ^pid, %{source: :signed_time, outcome: :ok}}
    assert receipts(ctx) == []

    assert {:ok, :created, %{status: :processed}} =
             ingest(ctx, replacement, source: :signed_time, body: body)
  end

  def signed_timestamp_roll_race(ctx) do
    {:ok, source, disclosure} = create_signed_time(ctx)
    body = Jason.encode!(%{"sent_at" => System.system_time(:millisecond)})
    request = pending_signed_request(ctx, disclosure, source.secret_ref, body)

    assert {:ok, rolled, _} =
             InboundSource.roll_secret(source, tenant: 17, generate: @kind, overlap_seconds: 60)

    assert rolled.previous_secret_ref == source.secret_ref
    send(request.pid, :verify)
    assert {:ok, :created, %{status: :processed}} = Task.await(request, 15_000)
  end

  def signed_timestamp_retirement_schedule_race(ctx) do
    previous = :crypto.strong_rand_bytes(32)
    time = DateTime.utc_now()

    {:ok, source, _} =
      create_signed_time(ctx, previous: previous, previous_retires_at: DateTime.add(time, 60))

    body = Jason.encode!(%{"sent_at" => System.system_time(:millisecond)})
    disclosure = "whsec_" <> Base.encode64(previous)
    request = pending_signed_request(ctx, disclosure, source.previous_secret_ref, body)

    assert {:ok, scheduled} =
             InboundSource.schedule_previous_retirement(source, DateTime.add(time, 120),
               tenant: 17
             )

    assert scheduled.secret_ref == source.secret_ref
    assert scheduled.previous_secret_ref == source.previous_secret_ref
    assert scheduled.previous_secret_retired_at != source.previous_secret_retired_at
    send(request.pid, :verify)
    assert {:ok, :created, %{status: :processed}} = Task.await(request, 15_000)
  end

  defp pending_signed_request(ctx, disclosure, ref, body) do
    owner = self()

    # The provider gate runs after the source read has released its transaction.
    request =
      Task.async(fn ->
        ingest(ctx, disclosure,
          source: :signed_time,
          body: body,
          host_context: {:verify_after, owner, ref, 10_000}
        )
      end)

    assert_receive {:source_read, pid}, 5_000
    assert pid == request.pid
    request
  end

  def create_signed_time(ctx, opts \\ []) do
    attributes = %{source: :signed_time, account_id: "account", provider: :signed_body}
    create(ctx, Keyword.put(opts, :attrs, attributes))
  end

  def protected_plug_response_policy(ctx) do
    if Code.ensure_loaded?(Plug.Test) do
      response = {410, [{"x-response-policy", "host"}], "unknown enrollment"}
      conn = protected_plug(ctx, "{}", account_id: "absent", response: response)

      assert conn.status == 410
      assert Plug.Conn.get_resp_header(conn, "x-response-policy") == ["host"]
      assert conn.resp_body == "unknown enrollment"
      assert_received {:provider_response, {:error, %UnknownSource{}} = outcome}
      assert_received {:host_response, ^outcome}
      assert receipts(ctx) == []
    end
  end

  defp protected_plug(ctx, body, opts) do
    account_id = Keyword.get(opts, :account_id, "account")
    resolution = %{source: :protected, tenant: 17, scope: %{"account_id" => account_id}}
    plug(ctx, body, Keyword.put(opts, :resolve_args, [resolution]))
  end

  def overlap_stale_timestamp(ctx) do
    previous = :crypto.strong_rand_bytes(32)

    {:ok, _, current} =
      create(ctx, previous: previous, previous_retires_at: DateTime.add(DateTime.utc_now(), 60))

    for secret <- [current, "whsec_" <> Base.encode64(previous)] do
      assert {:error, %AshHooks.Errors.Invalid.StaleTimestamp{} = error} =
               ingest(ctx, secret, headers: %{"x-timestamp" => "1"})

      if Code.ensure_loaded?(Plug.Test) do
        assert {400, [], ""} = AshHooks.Plug.default_response({:error, error}, [])
      end
    end

    for secret <- [current, "whsec_" <> Base.encode64(previous)] do
      assert {:error, %AshHooks.Errors.Invalid.MalformedPayload{} = error} =
               ingest(ctx, secret, body: "{", headers: %{"x-json-check" => "required"})

      if Code.ensure_loaded?(Plug.Test) do
        assert {400, [], ""} = AshHooks.Plug.default_response({:error, error}, [])
      end
    end

    assert receipts(ctx) == []
    assert {:ok, :created, _} = ingest(ctx, current, headers: %{"x-json-check" => "required"})
  end

  def declaration_context(ctx) do
    observe_queries(ctx)

    for {name, provider} <- [
          configured: AshHooks.Test.DeclarationContextProvider,
          legacy: OtherSourceProvider
        ] do
      assert {:ok, resolved} =
               Ingress.resolve_source(ctx.source_ledger, name,
                 tenant: 17,
                 scope: %{account_id: "account"}
               )

      assert resolved.provider == provider
      assert resolved.record == nil
      assert resolved.provider_alias == nil
      body = Jason.encode!(%{"id" => Atom.to_string(name)})

      signature =
        Base.encode16(:crypto.mac(:hmac, :sha256, elem(declaration_secret(), 1), body),
          case: :lower
        )

      assert {:ok, _, %{status: :processed}} =
               Ingress.ingest(ctx.source_ledger, name, body, %{
                 tenant: 17,
                 scope: %{account_id: "account"},
                 headers: %{"x-signature" => signature}
               })
    end

    assert_received {:handled, SourceProvider, _, context}
    assert context.provider_alias == nil
    assert context.source == :configured
    assert context.scope == %{account_id: "account"}
    assert_received {:handled, OtherSourceProvider}
    receipt!(ctx, "declaration-recovery", :claimed, nil, provider: :configured)
    assert {:ok, 1} = Ingress.reap(ctx.source_ledger, tenant: 17)
    assert_received {:handled, SourceProvider, _, recovered}
    assert recovered.source == :configured
    assert recovered.provider_alias == nil
    assert recovered.external_event_id == "declaration-recovery"
    refute_received {:source_query, _}
  end

  def declaration_secret, do: {:ok, "declaration-verification-key"}

  def observe_queries(ctx, table \\ :source_table) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        ctx.repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.observe_query/4,
        {self(), Map.fetch!(ctx, table)}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def observe_query(_, _, %{query: query}, {sink, table}) do
    if String.contains?(query, table), do: send(sink, {:source_query, query})
  end

  def key_lifecycle_hooks(ctx) do
    resource = Module.concat(ctx.source, KeyLifecycleHooks)
    configured = KeyLifecycleHookCases.configure(ctx, :source_table)
    compile_source(configured, resource, [])
    KeyLifecycleHookCases.exercise(configured, resource, InboundSource)
  end

  def two_tenants(ctx) do
    {:ok, first, disclosure} = create(ctx, tenant: "017")
    {:ok, second, _} = create(ctx, tenant: 18)

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, disclosure, tenant: 18)

    assert {:error, %RolledUnderneath{}} =
             InboundSource.roll_secret(first, tenant: 18, generate: @kind)

    assert {:error, :unknown_ref} =
             ctx.custodian.verify(first.secret_ref, "18", @kind, "input", <<0::256>>)

    assert {:error, :unknown_ref} =
             ctx.custodian.verify(second.secret_ref, "17", @kind, "input", <<0::256>>)

    assert {:ok, _, _} = ingest(ctx, disclosure, tenant: 17)

    for {owner, tenant, other} <- [{first, 17, 18}, {second, 18, 17}] do
      assert {:ok, rolled, generated} =
               InboundSource.roll_secret(owner, tenant: tenant, generate: @kind)

      assert {:ok, _, %{status: :processed}} =
               ingest(ctx, generated, tenant: tenant, id: "rolled")

      assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
               ingest(ctx, generated, tenant: other, id: "foreign-roll")

      assert {:error, %RolledUnderneath{}} =
               InboundSource.reissue_secret(rolled, tenant: other)

      assert {:ok, _, reissued} = InboundSource.reissue_secret(rolled, tenant: tenant)

      assert {:ok, _, %{status: :processed}} =
               ingest(ctx, reissued, tenant: tenant, id: "reissued")

      assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
               ingest(ctx, reissued, tenant: other, id: "foreign-reissue")
    end
  end

  def unknown_source(ctx) do
    assert {:error, %UnknownSource{}} =
             Ingress.resolve_source(ctx.source_ledger, :checked,
               tenant: 17,
               scope: %{account_id: "missing"}
             )

    if Code.ensure_loaded?(Plug.Test) do
      conn = plug(ctx, "{}")
      assert conn.status == 404
      assert plug(ctx, "", method: :get, path: "/webhooks?challenge=ready").status == 404
    end
  end

  def paused_source(ctx) do
    {:ok, row, disclosure} = create(ctx)
    assert {:ok, paused} = InboundSource.pause(row, tenant: 17)
    assert paused.paused
    assert {:error, :source_paused} = ingest(ctx, disclosure)

    if Code.ensure_loaded?(Plug.Test) do
      assert plug(ctx, "{}").status == 503
      assert_received :paused_response
      assert_received {:host_response, {:error, :source_paused}}
      challenge = plug(ctx, "", method: :get, path: "/webhooks?challenge=ready")
      assert challenge.status == 200
      assert challenge.resp_body == "ready"
      assert plug(ctx, "", method: :get).status == 405
    end

    assert {:ok, unpaused} = InboundSource.unpause(paused, tenant: 17)
    refute unpaused.paused
    assert {:ok, _, _} = ingest(ctx, disclosure)
  end

  def durable_provider(ctx) do
    {:ok, row, disclosure} = create(ctx)
    receipt = receipt!(ctx, "same", :failed_retryable, :first)
    update!(row, provider: :second)
    assert {:ok, :duplicate, %{status: :processed}} = ingest(ctx, disclosure, id: "same")
    assert_received {:handled, SourceProvider, _, context}
    assert context.delivery_id == receipt.id
    refute_received {:handled, OtherSourceProvider}
  end

  def independent_recovery(ctx) do
    for {mutation, status} <- [delete: :received, pause: :failed_retryable, rekey: :claimed] do
      {:ok, row, _} = create(ctx, attrs: Map.put(attrs(), :account_id, Atom.to_string(mutation)))

      receipt =
        receipt!(ctx, Atom.to_string(mutation), status, :first,
          account_id: Atom.to_string(mutation)
        )

      if status == :received,
        do: update!(receipt, inserted_at: DateTime.add(DateTime.utc_now(), -60))

      case mutation do
        :delete -> Ash.destroy!(row, tenant: 17, authorize?: false)
        :pause -> InboundSource.pause(row, tenant: 17)
        :rekey -> InboundSource.roll_secret(row, tenant: 17, generate: @kind)
      end
    end

    observe_queries(ctx)
    assert {:ok, 3} = Ingress.reap(ctx.source_ledger, tenant: 17)
    assert Enum.all?(receipts(ctx), &(&1.status == :processed))
    refute_received {:source_query, _}
  end

  def nil_alias_exclusion(ctx) do
    {:ok, _, disclosure} = create(ctx)

    for {status, id} <- [received: "received", failed_retryable: "retry", claimed: "claimed"] do
      row = receipt!(ctx, id, status, nil)
      assert {:error, :lease_held} = Ingress.claim_delivery(ctx.source_ledger, row.id, tenant: 17)
      assert {:ok, :duplicate, duplicate} = ingest(ctx, disclosure, id: id)
      assert duplicate.attempts == 0
    end

    assert {:ok, 0} = Ingress.reap(ctx.source_ledger, tenant: 17)
    refute_received {:handled, _, _, _}
  end

  def adoption(ctx) do
    for id <- ["one", "two"], do: receipt!(ctx, id, :received, nil)
    receipt!(ctx, "terminal", :processed, nil)
    receipt!(ctx, "other-tenant", :received, nil, tenant: 18)
    assert {:ok, %{driven: 1, remaining: 1}} = adopt(ctx, limit: 1)
    assert {:ok, %{driven: 1, remaining: 0}} = adopt(ctx, limit: 1)
    assert {:ok, %{driven: 0, remaining: 0}} = adopt(ctx)
    assert_received {:handled, SourceProvider, _, _}
    assert Enum.find(receipts(ctx), &(&1.external_event_id == "terminal")).provider_alias == nil
    assert hd(receipts(ctx, 18)).provider_alias == nil
  end

  def adoption_failure(ctx) do
    receipt!(ctx, "retry", :received, nil, payload: %{"id" => "retry", "retry" => true})
    assert {:ok, %{driven: 1, remaining: 0}} = adopt(ctx)
    assert hd(receipts(ctx)).status == :failed_retryable
  end

  def adoption_live_claim(ctx) do
    row = receipt!(ctx, "live", :claimed, nil, lease: DateTime.add(DateTime.utc_now(), 60))
    assert {:ok, %{driven: 0, remaining: 1}} = adopt(ctx)
    update!(row, lease_expires_at: DateTime.add(DateTime.utc_now(), -60))
    assert {:ok, %{driven: 1, remaining: 0}} = adopt(ctx)
  end

  def adoption_crash(ctx) do
    row = receipt!(ctx, "crash", :received, nil, payload: %{"id" => "crash", "block" => true})
    {pid, monitor} = spawn_monitor(fn -> adopt(ctx) end)
    assert_receive {:handled, SourceProvider, ^pid, _}, 15_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    row = Ash.get!(ctx.source_ledger, row.id, tenant: 17, authorize?: false)
    assert row.provider_alias == :first
    assert row.status == :claimed

    update!(row,
      lease_expires_at: DateTime.add(DateTime.utc_now(), -60),
      payload: %{"id" => "crash"}
    )

    assert {:ok, 1} = Ingress.reap(ctx.source_ledger, tenant: 17)
    assert hd(receipts(ctx)).status == :processed
  end

  def adoption_transaction(ctx) do
    receipt!(ctx, "transaction", :received, nil)
    observe_queries(ctx, :source_ledger_table)
    assert length(receipts(ctx)) == 1
    assert_received {:source_query, _}
    assert {:ok, {:error, :inside_transaction}} = ctx.repo.transaction(fn -> adopt(ctx) end)
    refute_received {:source_query, _}
    assert hd(receipts(ctx)).provider_alias == nil
    refute_received {:handled, _, _, _}
  end

  def concurrent_adoption(ctx) do
    for id <- 1..3, do: receipt!(ctx, "race-#{id}", :received, nil)

    results =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> adopt(ctx) end) end)
      |> Enum.map(&Task.await(&1, 15_000))

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert Enum.sum(Enum.map(results, fn {:ok, result} -> result.driven end)) == 3
    assert Enum.all?(receipts(ctx), &(&1.attempts == 1))
  end

  def adoption_validation(ctx) do
    for opts <- [[expected_provider: OtherSourceProvider], [limit: 0], [limit: -1]] do
      assert {:error, _} = adopt(ctx, opts)
    end

    assert {:error, _} =
             InboundSource.adopt_provider_alias(ctx.source, :missing, :first, tenant: 17)

    assert {:error, _} =
             InboundSource.adopt_provider_alias(ctx.source, :checked, :unknown, tenant: 17)

    assert {:error, :tenant_required} =
             InboundSource.adopt_provider_alias(ctx.source, :checked, :first)

    row = receipt!(ctx, "refuse-claim", :received, nil)
    assert {:error, _} = adopt(ctx)
    assert reload(row).provider_alias == nil
    assert reload(row).attempts == 0
    refute_received {:handled, _, _, _}
  end

  def first_use_failure(ctx) do
    {:ok, source, disclosure} =
      create(ctx, attrs: Map.put(attrs(), :url, "https://hooks.example.test/refuse-use"))

    assert {:error, _} = ingest(ctx, disclosure)
    assert reload(source).secret_first_used_at == nil
    assert receipts(ctx) == []
    refute_received {:handled, _, _, _}
  end

  def callback_context(ctx) do
    {:ok, _, disclosure} = create(ctx)
    assert {:ok, _, row} = ingest(ctx, disclosure, tenant: "017")
    assert_received {:parsed, parsed}
    assert_received {:identified, identified}

    for context <- [parsed, identified] do
      assert context.__struct__ == AshHooks.Provider.DeliveryContext
      assert context.tenant == "017"
      assert context.source == :checked
      assert context.scope == %{account_id: "account"}
      assert context.provider_alias == :first
      assert context.delivery_id == nil
      assert context.external_event_id == nil
    end

    assert_received {:handled, SourceProvider, _, handled}
    assert handled.tenant == row.tenant_id
    assert handled.delivery_id == row.id
    assert handled.external_event_id == row.external_event_id
    assert handled.scope == parsed.scope
    receipt!(ctx, "recovered", :claimed, :first)
    assert {:ok, 1} = Ingress.reap(ctx.source_ledger, tenant: 17)
    assert_receive {:handled, SourceProvider, _, recovered}
    assert recovered.tenant == row.tenant_id
    assert recovered.external_event_id == "recovered"
    assert recovered.scope == parsed.scope
  end

  def composite_context(ctx) do
    ctx = %{
      ctx
      | source: Module.concat(ctx.source, CompositeLedger),
        source_ledger: Module.concat(ctx.source_ledger, CompositeLedger)
    }

    compile_source_graph(ctx, true)
    on_exit(fn -> purge_modules([ctx.source, ctx.source_ledger]) end)

    {:ok, _, disclosure} = create(ctx)
    assert {:ok, _, row} = ingest(ctx, disclosure)
    assert_received {:handled, SourceProvider, _, context}
    assert context.delivery_id == %{id: row.id, account_id: row.account_id}

    receipt!(ctx, "composite-recovery", :claimed, :first)
    assert {:ok, 1} = Ingress.reap(ctx.source_ledger, tenant: 17)
    assert_received {:handled, SourceProvider, _, recovered}
    assert recovered.external_event_id == "composite-recovery"
    assert recovered.delivery_id.account_id == row.account_id
  end

  def public_key(ctx) do
    owners =
      for tenant <- [17, 18] do
        {public, private} = :crypto.generate_key(:eddsa, :ed25519)
        assert {:ok, row} = create(ctx, tenant: tenant, public_key: public, kind: :ed25519)
        {tenant, row, private}
      end

    for {tenant, row, private} <- owners do
      other = if tenant == 17, do: 18, else: 17
      body = Jason.encode!(%{"id" => "foreign-public"})
      signature = Base.encode64(:crypto.sign(:eddsa, :none, body, [private, :ed25519]))

      assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
               Ingress.ingest(ctx.source_ledger, :checked, body, %{
                 tenant: other,
                 scope: %{account_id: "account"},
                 headers: %{"x-signature" => signature}
               })

      assert {:error, %RolledUnderneath{}} =
               InboundSource.register_public_key(row, row.public_key,
                 tenant: other,
                 kind: :ed25519
               )
    end

    for {tenant, row, private} <- owners do
      assert row.secret_ref == nil
      assert row.public_key_kind == :ed25519
      body = Jason.encode!(%{"id" => "public"})
      signature = Base.encode64(:crypto.sign(:eddsa, :none, body, [private, :ed25519]))

      assert {:ok, _, %{status: :processed}} =
               Ingress.ingest(ctx.source_ledger, :checked, body, %{
                 tenant: tenant,
                 scope: %{account_id: "account"},
                 headers: %{"x-signature" => signature}
               })

      expected_public = row.public_key

      assert_received {:pinned_key,
                       %AshHooks.Custody.PublicKey{kind: :ed25519, key: ^expected_public}}

      {next_public, _} = :crypto.generate_key(:eddsa, :ed25519)

      assert {:ok, replaced} =
               InboundSource.register_public_key(row, next_public, tenant: tenant, kind: :ed25519)

      assert replaced.public_key == next_public

      assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
               Ingress.ingest(ctx.source_ledger, :checked, body, %{
                 tenant: tenant,
                 scope: %{account_id: "account"},
                 headers: %{"x-signature" => signature}
               })

      update!(replaced, public_key: nil)

      assert {:error, %AshHooks.Errors.Invalid.NoWebhookSecret{}} =
               Ingress.ingest(ctx.source_ledger, :checked, body, %{
                 tenant: tenant,
                 scope: %{account_id: "account"},
                 headers: %{"x-signature" => signature}
               })
    end

    assert registry_rows(ctx) == []
  end

  def public_key_inputs(ctx) do
    {public, _} = :crypto.generate_key(:eddsa, :ed25519)

    for {key, kind} <- [
          {public, nil},
          {public, @kind},
          {public, {:sender_hmac, :sha256}},
          {public, :unknown},
          {"undecodable", :ed25519}
        ] do
      assert {:error, %AshHooks.Errors.Invalid.KeyKindMismatch{}} =
               create(ctx, public_key: key, kind: kind)
    end

    assert Ash.read!(ctx.source, tenant: 17, authorize?: false) == []

    assert {:error, :invalid_material} =
             create(ctx,
               public_key: public,
               kind: :ed25519,
               previous: :crypto.strong_rand_bytes(32),
               previous_retires_at: DateTime.add(@clock, 60)
             )

    {:ok, row} = create(ctx, public_key: public, kind: :ed25519)

    for {key, kind} <- [{public, nil}, {public, @kind}, {public, :unknown}, {"bad", :ed25519}] do
      assert {:error, %AshHooks.Errors.Invalid.KeyKindMismatch{}} =
               InboundSource.register_public_key(row, key, tenant: 17, kind: kind)

      assert reload(row).public_key == public
    end
  end

  def endpoint_bound_pins(ctx) do
    {public, secret} = endpoint_bound_pair()
    {other, _} = endpoint_bound_pair()
    kind = {:standard_webhooks, :v2a, "endpoint-a"}
    attributes = Map.put(attrs(), :provider, :endpoint_bound)

    assert {:ok, row} =
             create(ctx, attrs: attributes, public_key: public, kind: {:standard_webhooks, :v1a})

    {body, v1a} = endpoint_bound_request(secret, :v1a)
    {_, v2a} = endpoint_bound_request(secret, "endpoint-a", body)

    assert endpoint_bound_status(ctx, body, v2a) == 400
    assert endpoint_bound_status(ctx, body, v1a) == 200

    assert {:ok, row} =
             InboundSource.register_public_key(row, [other, public], tenant: 17, kind: kind)

    assert row.public_key == [other, public]
    assert row.public_key_kind == kind
    assert row.secret_first_used_at == nil
    assert row.previous_secret_first_used_at == nil
    assert endpoint_bound_status(ctx, body, v1a) == 400

    {wrong_body, wrong_endpoint} = endpoint_bound_request(secret, "endpoint-b")
    forged = Map.put(wrong_endpoint, "webhook-endpoint-id", "endpoint-a")
    assert endpoint_bound_status(ctx, wrong_body, forged) == 400
    assert length(receipts(ctx)) == 1

    mixed =
      Map.put(
        v2a,
        "webhook-signature",
        v1a["webhook-signature"] <> " " <> v2a["webhook-signature"]
      )

    assert endpoint_bound_status(ctx, body, mixed) == 200

    assert {:ok, _} =
             create(ctx,
               tenant: 18,
               attrs: attributes,
               public_key: public,
               kind: {:standard_webhooks, :v2a, "endpoint-b"}
             )

    assert {:error, _} = endpoint_bound_ingest(ctx, body, v2a, tenant: 18)
    assert receipts(ctx, 18) == []
    assert registry_rows(ctx) == []
  end

  def endpoint_bound_pin_rotation(ctx) do
    {public, secret} = endpoint_bound_pair()
    {other, _} = endpoint_bound_pair()
    kind = {:standard_webhooks, :v2a, "endpoint-a"}
    attributes = Map.put(attrs(), :provider, :endpoint_bound)
    assert {:ok, row} = create(ctx, attrs: attributes, public_key: [public], kind: kind)

    {body, headers} = endpoint_bound_request(secret, "endpoint-a")

    add = fn pin ->
      assert pin.key == public

      assert {:ok, _} =
               InboundSource.register_public_key(row, [other, public], tenant: 17, kind: kind)
    end

    assert {:ok, :created, _} = endpoint_bound_ingest(ctx, body, headers, host_context: add)
    assert reload(row).public_key == [other, public]

    {body, headers} = endpoint_bound_request(secret, "endpoint-a")

    remove = fn pin ->
      assert pin.key == public
      assert {:ok, _} = InboundSource.register_public_key(row, [other], tenant: 17, kind: kind)
    end

    assert {:error, %KeyUnavailable{}} =
             endpoint_bound_ingest(ctx, body, headers, host_context: remove)

    assert reload(row).public_key == [other]
    assert length(receipts(ctx)) == 1
  end

  def endpoint_bound_pin_custody_conflict(ctx) do
    {public, _} = endpoint_bound_pair()
    pin_kind = {:standard_webhooks, :v2a, "endpoint-a"}
    material = :crypto.strong_rand_bytes(32)

    assert {:error, :active_custody_key} =
             create(ctx, public_key: public, kind: pin_kind, generate: @kind)

    assert {:error, :active_custody_key} =
             create(ctx, public_key: public, kind: pin_kind, material: material)

    assert {:error, :active_custody_key} =
             create(ctx,
               public_key: public,
               kind: pin_kind,
               previous: material,
               previous_kind: @kind,
               previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
             )

    assert Ash.read!(ctx.source, tenant: 17, authorize?: false) == []
    assert registry_rows(ctx) == []

    assert {:ok, row, _} = create(ctx)

    assert {:error, :active_custody_key} =
             InboundSource.register_public_key(row, public, tenant: 17, kind: pin_kind)

    assert reload(row).public_key == nil

    assert {:error, %RolledUnderneath{}} =
             InboundSource.register_public_key(row, public, tenant: 18, kind: pin_kind)

    assert {:error, _} =
             row
             |> Ash.Changeset.for_update(
               :register_public_key,
               %{public_key: "bad-key", public_key_kind: pin_kind},
               tenant: 17
             )
             |> Ash.update(authorize?: false)

    assert reload(row).public_key == nil

    assert {:ok, previous_only} =
             create(ctx,
               tenant: 18,
               public_key: public,
               kind: {:standard_webhooks, :v1a},
               previous: material,
               previous_kind: @kind,
               previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
             )

    assert previous_only.secret_ref == nil
    assert is_binary(previous_only.previous_secret_ref)

    assert {:error, :active_custody_key} =
             InboundSource.register_public_key(previous_only, [public],
               tenant: 18,
               kind: pin_kind
             )

    assert reload(previous_only).public_key_kind == {:standard_webhooks, :v1a}

    expired =
      update!(previous_only, previous_secret_retired_at: DateTime.add(DateTime.utc_now(), -60))

    assert {:ok, pinned} =
             InboundSource.register_public_key(expired, [public], tenant: 18, kind: pin_kind)

    assert pinned.public_key_kind == pin_kind
    assert pinned.previous_secret_ref == expired.previous_secret_ref
  end

  defp endpoint_bound_pair do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    {"whpk_" <> Base.encode64(public), "whsk_" <> Base.encode64(private)}
  end

  defp endpoint_bound_request(secret, version, body \\ nil) do
    body = body || Jason.encode!(%{"type" => "checked", "id" => Ash.UUID.generate()})
    id = Signing.generate_msg_id()
    ts = System.system_time(:second)

    signature =
      case version do
        :v1a -> Signing.sign_ed25519(id, ts, body, secret)
        endpoint -> Signing.sign_v2a(endpoint, id, ts, body, secret)
      end

    {body,
     %{
       "webhook-id" => id,
       "webhook-timestamp" => Integer.to_string(ts),
       "webhook-signature" => signature
     }}
  end

  # Direct ingest and the Plug agree. Lanes without optional packages have no Plug.
  defp endpoint_bound_status(ctx, body, headers) do
    status =
      case endpoint_bound_ingest(ctx, body, headers, []) do
        {:ok, _, _} -> 200
        {:error, _} -> 400
      end

    if Code.ensure_loaded?(Plug.Test),
      do: assert(plug(ctx, body, headers: Enum.to_list(headers)).status == status)

    status
  end

  defp endpoint_bound_ingest(ctx, body, headers, opts) do
    Ingress.ingest(ctx.source_ledger, :checked, body, %{
      headers: headers,
      tenant: Keyword.get(opts, :tenant, 17),
      scope: %{account_id: "account"},
      host_context: opts[:host_context]
    })
  end

  def public_key_hmac_confusion(ctx) do
    {public, _} = :crypto.generate_key(:eddsa, :ed25519)

    {:ok, _} =
      create(ctx, public_key: public, kind: :ed25519, attrs: Map.put(attrs(), :provider, :second))

    body = Jason.encode!(%{"id" => "public-key-hmac"})
    signature = Base.encode16(:crypto.mac(:hmac, :sha256, public, body), case: :lower)

    assert {:error, %AshHooks.Errors.Invalid.KeyKindMismatch{}} =
             Ingress.ingest(ctx.source_ledger, :checked, body, %{
               tenant: 17,
               scope: %{account_id: "account"},
               headers: %{"x-signature" => signature}
             })

    if Code.ensure_loaded?(Plug.Test) do
      conn = plug(ctx, body, headers: [{"x-signature", signature}])
      assert conn.status == 500
    end

    assert receipts(ctx) == []
  end

  def plug_resolution_failures(ctx) do
    if Code.ensure_loaded?(Plug.Test) do
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:ash_hooks, :ingress, :verify],
          &CustodySigningCases.receive_telemetry/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      for context <- [
            %{source: :checked, tenant: 17},
            %{source: :checked, tenant: 17, scope: %{account_id: %{bad: true}}},
            %{source: :checked, scope: %{account_id: "account"}}
          ] do
        conn = plug(ctx, "{}", resolve_args: [context])
        assert_resolution_outcome(conn, context)

        assert_received {:host_response, {:error, _}}
      end

      assert receipts(ctx) == []
    end
  end

  defp assert_resolution_outcome(conn, context) do
    if context[:tenant] do
      assert conn.status == 400

      assert_received {:telemetry, [:ash_hooks, :ingress, :verify],
                       %{source: :checked, outcome: :invalid, reason: :malformed_payload}}
    else
      assert conn.status == 503
      refute_received {:telemetry, [:ash_hooks, :ingress, :verify], _}
    end
  end

  def required_tenant(ctx) do
    {:ok, row, _} = create(ctx)

    for operation <- [
          fn -> InboundSource.create_source(ctx.source, attrs()) end,
          fn -> InboundSource.reissue_secret(row) end,
          fn -> InboundSource.schedule_previous_retirement(row, DateTime.utc_now()) end,
          fn -> InboundSource.expire_previous_secret(row) end,
          fn -> InboundSource.expire_previous_secrets(ctx.source) end,
          fn -> InboundSource.register_public_key(row, <<0::256>>) end,
          fn -> InboundSource.pause(row) end,
          fn -> InboundSource.unpause(row) end,
          fn -> InboundSource.adopt_provider_alias(ctx.source, :checked, :first) end
        ] do
      assert {:error, :tenant_required} = operation.()
    end

    assert {:error, :tenant_required} = InboundSource.roll_secret(row)

    assert {:error, %AshHooks.Errors.Invalid.MalformedPayload{}} =
             Ingress.resolve_source(ctx.source_ledger, :checked)
  end

  def outer_transaction(ctx) do
    {:ok, row, _} = create(ctx)
    before = registry_rows(ctx)

    assert {:ok, :ok} =
             ctx.repo.transaction(fn ->
               for operation <- [
                     fn -> create(ctx) end,
                     fn -> InboundSource.roll_secret(row, tenant: 17, generate: @kind) end,
                     fn -> InboundSource.reissue_secret(row, tenant: 17) end,
                     fn -> create(ctx, public_key: <<0::256>>, kind: :ed25519) end
                   ] do
                 assert {:error, :inside_transaction} = operation.()
               end

               :ok
             end)

    assert registry_rows(ctx) == before
  end

  def missing_previous_deadline(ctx) do
    assert {:error, :previous_secret_undated} =
             create(ctx, previous: :crypto.strong_rand_bytes(32))

    assert {:error, :invalid_retirement_time} =
             create(ctx, previous: :crypto.strong_rand_bytes(32), previous_retires_at: :invalid)

    assert registry_rows(ctx) == []
    Process.put(:issuing_store_answer, {:next_store, {:error, :invalid_material}})

    assert {:error, :invalid_material} =
             create(ctx,
               previous: :crypto.strong_rand_bytes(32),
               previous_retires_at: DateTime.add(DateTime.utc_now(), 60)
             )

    assert length(registry_rows(ctx)) == 2
    assert Enum.all?(registry_rows(ctx), &(&1.state == :retired))
  end

  def unknown_alias(ctx) do
    {:ok, row, _} = create(ctx)
    # Database rows can outlive a removed alias, so runtime resolution must fail closed.
    marker = if ctx.storage == :postgres, do: "$1", else: "?1"

    ctx.repo.query!(
      "UPDATE #{ctx.source_table} SET provider = 'removed' WHERE tenant_id = #{marker}",
      [17],
      log: false
    )

    assert {:error, %AshHooks.Errors.Unknown.UnknownError{}} =
             Ingress.resolve_source(ctx.source_ledger, :checked,
               tenant: 17,
               scope: %{account_id: row.account_id}
             )
  end

  def undated_previous(ctx) do
    previous = :crypto.strong_rand_bytes(32)

    {:ok, row, _} =
      create(ctx, previous: previous, previous_retires_at: DateTime.add(DateTime.utc_now(), 60))

    row = update!(row, previous_secret_retired_at: nil)

    assert {:error, :previous_secret_undated} =
             InboundSource.roll_secret(row, tenant: 17, generate: @kind)

    assert {:ok, resolved} =
             Ingress.resolve_source(ctx.source_ledger, :checked,
               tenant: 17,
               scope: %{account_id: "account"}
             )

    assert length(resolved.keys) == 1

    assert {:error, %AshHooks.Errors.Invalid.InvalidSignature{}} =
             ingest(ctx, "whsec_" <> Base.encode64(previous))

    assert {:ok, 0} = InboundSource.expire_previous_secrets(ctx.source, tenant: 17)
    assert {:ok, expired} = InboundSource.expire_previous_secret(row, tenant: 17)
    assert {:ok, _, _} = InboundSource.roll_secret(expired, tenant: 17, generate: @kind)
  end

  def parse("tenant:" <> value), do: String.to_integer(value)
  def parse(_value), do: nil
  def inverse(value), do: "tenant:" <> Integer.to_string(value)

  defp parsed_context(ctx) do
    original = ctx

    ctx =
      Enum.reduce(
        [:registry, :endpoint, :delivery, :attempt, :source, :source_ledger],
        ctx,
        fn field, acc -> Map.put(acc, field, Module.concat(Map.fetch!(ctx, field), Parsed)) end
      )
      |> Map.put(:tenant_transform, __MODULE__)

    KeyRegistryCases.compile_registry(ctx)

    KeyRegistryCases.compile_endpoint(ctx, ctx.endpoint,
      custodian: AnswerCustodian,
      secret_resolver: nil
    )

    for {field, extension, table} <- [
          {:delivery, AshHooks.OutboundDelivery, original.delivery_table},
          {:attempt, AshHooks.OutboundAttempt, original.attempt_table}
        ] do
      CustodySigningCases.compile_outbound_resource(ctx, ctx[field], extension, table, false)
    end

    compile_source_graph(ctx)

    on_exit(fn ->
      purge_modules(
        Enum.map([:registry, :endpoint, :delivery, :attempt, :source, :source_ledger], &ctx[&1])
      )
    end)

    ctx
  end

  def parsed_attach(ctx) do
    ctx = parsed_context(ctx)

    assert {:error, :invalid_tenant} =
             AshHooks.Custody.canonical_tenant(
               :invalid,
               ctx.endpoint,
               AshHooks.Custody.tenant_options(ctx.endpoint)
             )

    assert {:ok, owner, _} =
             AshHooks.Endpoint.create_with_key(
               ctx.endpoint,
               %{url: "https://hooks.example.test/parsed"},
               tenant: "tenant:17",
               generate: @kind
             )

    assert owner.tenant_id == 17

    assert [%{state: :attached, custody_tenant: "17"}] =
             Ash.read!(ctx.registry, tenant: "tenant:17", authorize?: false)
  end

  def parsed_delivery(ctx) do
    ctx = parsed_context(ctx)
    material = :crypto.strong_rand_bytes(32)
    {:ok, key} = Transitions.issue(ctx.endpoint, @kind, tenant: "tenant:17")
    :ok = ctx.custodian.store(key.ref, material, "17", @kind)

    owner =
      ctx.endpoint
      |> Ash.Changeset.for_create(:create, %{url: "https://hooks.example.test/parsed"},
        tenant: "tenant:17",
        context: %{
          ash_hooks_issued_attributes: %{secret_ref: key.ref, secret_kind: @kind, tenant_id: 17}
        }
      )
      |> Ash.create!(authorize?: false)

    row =
      AshHooks.TestPayload.seed_legacy_delivery!(
        ctx.delivery,
        %{
          endpoint_id: owner.id,
          event_uuid: Signing.generate_msg_id(),
          event_type: "checked",
          payload: "{}"
        },
        action: :dispatch,
        tenant: "tenant:17",
        authorize?: false
      )

    AnswerCustodian.configure(ctx.custodian, {:error, :unavailable}, self())

    assert {:snooze, _} =
             AshHooks.Delivery.run(
               %{
                 "endpoint_id" => owner.id,
                 "event_uuid" => row.event_uuid,
                 "tenant" => "tenant:17"
               },
               deliveries: ctx.delivery,
               endpoints: ctx.endpoint,
               attempts: ctx.attempt,
               destination_policy: &CustodySigningCases.allow/2
             )

    assert_received {:custody_sign, _, "17", @kind}
  end

  def parsed_source(ctx) do
    ctx = parsed_context(ctx)
    material = :crypto.strong_rand_bytes(32)
    {:ok, key} = Transitions.issue(ctx.source, @kind, tenant: "tenant:17")
    :ok = ctx.custodian.store(key.ref, material, "17", @kind)

    ctx.source
    |> Ash.Changeset.for_create(:create, attrs(),
      tenant: "tenant:17",
      context: %{
        ash_hooks_issued_attributes: %{secret_ref: key.ref, secret_kind: @kind, tenant_id: 17}
      }
    )
    |> Ash.create!(authorize?: false)

    assert {:ok, resolved} =
             Ingress.resolve_source(ctx.source_ledger, :checked,
               tenant: "tenant:17",
               scope: %{account_id: "account"}
             )

    assert [%{tenant: "17"}] = resolved.keys
    assert {:ok, _, _} = ingest(ctx, "whsec_" <> Base.encode64(material), tenant: "tenant:17")
  end

  def create(ctx, opts \\ []) do
    {attributes, opts} = Keyword.pop(opts, :attrs, attrs())
    opts = Keyword.merge([tenant: 17, now: @clock], opts)

    opts =
      if opts[:material] || opts[:public_key],
        do: opts,
        else: Keyword.put_new(opts, :generate, @kind)

    InboundSource.create_source(ctx.source, attributes, opts)
  end

  defp attrs, do: %{source: :checked, account_id: "account", provider: :first}

  def ingest(ctx, disclosure, opts \\ []) do
    body = Keyword.get(opts, :body, Jason.encode!(%{"id" => Keyword.get(opts, :id, "event")}))
    "whsec_" <> encoded = disclosure
    key = Base.decode64!(encoded)
    signature = Base.encode16(:crypto.mac(:hmac, :sha256, key, body), case: :lower)

    Ingress.ingest(
      ctx.source_ledger,
      Keyword.get(opts, :source, :checked),
      body,
      %{
        headers: Map.merge(%{"x-signature" => signature}, Keyword.get(opts, :headers, %{})),
        tenant: Keyword.get(opts, :tenant, 17),
        scope: %{account_id: Keyword.get(opts, :account_id, "account")}
      }
      |> Map.merge(Map.new(Keyword.take(opts, [:resolved_source, :host_context])))
    )
  end

  defp adopt(ctx, opts \\ []),
    do:
      InboundSource.adopt_provider_alias(
        ctx.source,
        :checked,
        :first,
        Keyword.merge([tenant: 17, expected_provider: SourceProvider], opts)
      )

  defp registry_rows(ctx), do: Ash.read!(ctx.registry, tenant: 17, authorize?: false)

  defp receipts(ctx, tenant \\ 17),
    do: Ash.read!(ctx.source_ledger, tenant: tenant, authorize?: false)

  defp reload(row), do: Ash.get!(row.__struct__, row.id, tenant: row.tenant_id, authorize?: false)

  defp update!(row, attributes),
    do:
      row
      |> Ash.Changeset.for_update(:update, %{}, tenant: row.tenant_id)
      |> Ash.Changeset.force_change_attributes(Map.new(attributes))
      |> Ash.update!(authorize?: false)

  defp receipt!(ctx, id, status, alias, opts \\ []) do
    tenant = Keyword.get(opts, :tenant, 17)

    ctx.source_ledger
    |> Ash.Changeset.for_create(
      :ingest,
      %{
        provider: Keyword.get(opts, :provider, :checked),
        provider_alias: alias,
        account_id: Keyword.get(opts, :account_id, "account"),
        external_event_id: id,
        payload: Keyword.get(opts, :payload, %{"id" => id}),
        payload_digest: "digest"
      },
      tenant: tenant
    )
    |> Ash.Changeset.force_change_attributes(%{
      status: status,
      lease_expires_at: Keyword.get(opts, :lease, DateTime.add(DateTime.utc_now(), -60))
    })
    |> Ash.create!(authorize?: false)
  end

  defp plug(ctx, body, opts \\ []) do
    options =
      AshHooks.Plug.init(
        resource: ctx.source_ledger,
        resolve: {__MODULE__, :plug_context, Keyword.get(opts, :resolve_args, [])},
        respond: {__MODULE__, :host_response, [Keyword.get(opts, :response, :default)]}
      )

    conn =
      Plug.Test.conn(
        Keyword.get(opts, :method, :post),
        Keyword.get(opts, :path, "/webhooks"),
        body
      )

    opts
    |> Keyword.get(:headers, [])
    |> Enum.reduce(conn, fn {name, value}, conn -> Plug.Conn.put_req_header(conn, name, value) end)
    |> AshHooks.Plug.call(options)
  end

  def host_response(outcome, response) do
    send(Application.fetch_env!(:ash_hooks, :source_test_sink), {:host_response, outcome})
    response
  end

  def plug_context(_conn),
    do: {:ok, %{source: :checked, tenant: 17, scope: %{account_id: "account"}}}

  def plug_context(_conn, context), do: {:ok, context}

  def compile_source(ctx, module, opts) do
    definitions = Code.compile_quoted(source_definition(ctx, module, opts))

    if module != ctx.source do
      modules = Enum.map(definitions, &elem(&1, 0))
      on_exit(fn -> purge_modules(modules) end)
    end

    module
  end

  defp source_definition(ctx, module, opts) do
    storage = storage(ctx, ctx.source_table)

    tenant_attribute =
      if is_nil(ctx[:endpoint_attributes]),
        do: quote(do: attribute(:tenant_id, :integer, allow_nil?: false, public?: true))

    overlap_options =
      for {option, value} <-
            Keyword.take(opts, [:max_overlap_seconds, :default_overlap_seconds, :key_format]),
          do: {option, [], [value]}

    quote do
      defmodule unquote(module) do
        use Ash.Resource,
          domain: unquote(ctx.domain),
          data_layer: unquote(ctx.layer),
          extensions: [AshHooks.InboundSource],
          authorizers: unquote(ctx[:owner_authorizers] || [])

        unquote(storage)
        unquote(ctx[:owner_policies])
        unquote(ctx[:owner_preparations])

        attributes do
          unquote(tenant_attribute)

          attribute(:url, AshHooks.Endpoint.Url, public?: true)
          unquote(ctx[:endpoint_attributes])
        end

        multitenancy do
          strategy(:attribute)
          attribute(:tenant_id)
          unquote(KeyRegistryCases.tenant_transform(ctx))
        end

        inbound_source do
          ledger(unquote(ctx.source_ledger))
          scope([{:account_id, :string, [max_length: 64]}])

          providers(
            first: SourceProvider,
            second: OtherSourceProvider,
            signed_body: SignedBodyProvider,
            endpoint_bound: AshHooks.Test.EndpointBoundProvider
          )

          custodian(unquote(Keyword.get(opts, :custodian, AshHooks.Test.IssuingCustodian)))
          key_registry(unquote(ctx.registry))

          unquote_splicing(overlap_options)
          unquote(ctx[:owner_lifecycle])
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
          unquote(ctx[:owner_actions])
        end

        unquote(ctx[:endpoint_changes])
        unquote(ctx[:endpoint_identities])
      end
    end
  end

  defp purge_modules(modules) do
    for module <- modules do
      :code.purge(module)
      :code.delete(module)
    end
  end

  defp compile_source_graph(ctx, composite? \\ false) do
    Code.compile_quoted(
      quote do
        unquote(ledger_definition(ctx, composite?))
        unquote(source_definition(ctx, ctx.source, []))
      end
    )
  end

  defp ledger_definition(ctx, composite?) do
    layer = Map.get(ctx, :ledger_layer, ctx.layer)

    storage =
      if layer == Ets do
        quote do
          ets do
            private? false
          end
        end
      else
        storage(%{ctx | repo: Map.get(ctx, :ledger_repo, ctx.repo)}, ctx.source_ledger_table)
      end

    attributes =
      if composite? do
        quote do
          uuid_primary_key(:id)

          attribute(:account_id, :string,
            allow_nil?: false,
            constraints: [max_length: 64],
            primary_key?: true
          )
        end
      else
        quote do
          attribute(:account_id, :string, allow_nil?: false, constraints: [max_length: 64])
        end
      end

    quote do
      defmodule unquote(ctx.source_ledger) do
        use Ash.Resource,
          domain: unquote(ctx.domain),
          data_layer: unquote(layer),
          extensions: [AshHooks, AshHooks.InboundDelivery]

        unquote(storage)

        attributes do
          attribute(:tenant_id, :integer, allow_nil?: false)
          unquote(attributes)
          timestamps()
        end

        multitenancy do
          strategy(:attribute)
          attribute(:tenant_id)
          unquote(KeyRegistryCases.tenant_transform(ctx))
        end

        inbound_delivery do
          scope_identity([:account_id])
          record_provider_alias(:on)
          retain_replay_identities(:on)
        end

        webhooks do
          inbound :checked do
            source_record(unquote(ctx.source))
          end

          unquote(protected_route(ctx.source, layer))

          inbound :signed_time do
            source_record(unquote(ctx.source))
            provider(SignedBodyProvider)
            replay_protection({:signed_timestamp, 30, 15, 48})
          end

          inbound :configured do
            provider(AshHooks.Test.DeclarationContextProvider)
            secret({unquote(__MODULE__), :declaration_secret, []})
          end

          inbound :legacy do
            provider(AshHooks.Test.OtherSourceProvider)
            secret({unquote(__MODULE__), :declaration_secret, []})
          end
        end

        actions do
          defaults([:read, update: :*])
        end
      end
    end
  end

  defp protected_route(_source, Ets), do: nil

  defp protected_route(source, _layer) do
    quote do
      inbound :protected do
        source_record(unquote(source))
        provider(OtherSourceProvider)
        replay_protection(:durable_identity)
        source_binding(:authenticated)
      end
    end
  end

  defp storage(ctx, table),
    do:
      {ctx.storage, [],
       [
         [
           do:
             quote(
               do:
                 (
                   repo(unquote(ctx.repo))
                   table(unquote(table))
                 )
             )
         ]
       ]}
end
