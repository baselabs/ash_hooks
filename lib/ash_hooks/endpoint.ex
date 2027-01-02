# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Endpoint do
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshHooks.Endpoint.{Info, Url}
  alias AshHooks.Keys
  alias Spark.Dsl.Extension

  @moduledoc """
  Configures an Ash resource as an outbound webhook destination, including
  its enable/disable state and references to signing secrets.


  <!-- not-run: This resource fragment requires a host resource with its own attributes and data layer configuration. -->

      use Ash.Resource,
        data_layer: AshSqlite.DataLayer,
        extensions: [AshHooks.Endpoint]

      # Map a declared :active boolean instead of injecting :status.
      endpoint do
        status_attribute :active
        enabled_values [true]
        disabled_value false
      end

  The injected `url` uses `AshHooks.Endpoint.Url`, which validates destination
  safety at registration. Set `destination_schemes [:https]` in the
  `endpoint` block to require HTTPS at registration and delivery, including
  for stored rows. A host-declared Url attribute or Url NewType must carry
  the same schemes. With both schemes enabled (the default), a host may use
  `:string` or a String NewType to validate destinations only at send time.

  The extension injects `url`, `status` (`:enabled | :disabled`), and four
  secret references (`secret_ref` required,
  `previous_secret_ref` / `legacy_secret_ref` / `legacy_previous_secret_ref`
  for rotation and the legacy envelope). All four are
  `AshHooks.Endpoint.SecretRef`. To issue keys with a vendor prefix, configure
  `key_format` as described in [Declare a vendor key format](../how-to/declare-a-vendor-key-format.md).

  The type rejects secret-shaped literals
  (`whsec_` / `whsk_` / `whpk_` prefixed material) at cast, on every write
  path including consumer-defined actions: secrets live behind consumer
  callbacks; store references to those secrets in the endpoint rows.

  With `key_lifecycle :on`, a standard previous key signs only before its
  `previous_secret_retired_at`, even if the retirement sweep is delayed.
  A roll inside an active overlap returns `{:error, :overlap_active}`;
  use `expire_previous_secret/2` before rolling again immediately. An ended
  window permits rolling before the sweep.

  `default_overlap_seconds`
  configures the overlap (86,400 seconds when unset), and optional
  `max_overlap_seconds` caps both rolling and retirement scheduling from now.
  A stored previous reference without a retirement time is an undated state:
  it keeps signing, the sweep skips it, and `roll_secret/2` refuses it with
  `{:error, :previous_secret_undated}`.

  Resolve it with
  `schedule_previous_retirement/3` or `expire_previous_secret/2`. No retirement
  date is inferred when lifecycle tracking is adopted. Without lifecycle
  tracking, previous keys keep signing until their references are removed.

  With `legacy_key_lifecycle :on` (requires `key_lifecycle :on`), the legacy
  slot follows the same lifecycle. Migrate its five nullable timestamps:
  `legacy_secret_created_at`, `legacy_secret_first_used_at`,
  `legacy_previous_secret_created_at`, `legacy_previous_secret_first_used_at`,
  and `legacy_previous_secret_retired_at`.

  The actions
  `:mark_legacy_current_secret_used` and `:mark_legacy_previous_secret_used`
  record first use with the same reference fence. The lifecycle helpers
  accept `slot: :standard | :legacy`, defaulting to `:standard`, and operate
  only on the selected slot. Overlap defaults and caps apply to both slots.
  An empty legacy incumbent installs the new key without a previous key.

  With the legacy option off, no legacy timestamps or actions are injected.

  With `status_attribute` set, the extension uses that attribute instead of
  injecting `status`. The dispatcher skips endpoints whose
  mapped value is outside `enabled_values`, and the 410 auto-disable flips
  the mapped attribute to `disabled_value`. The mapped attribute must be
  declared by the consumer (fail-closed at compile).

  The dispatcher skips non-enabled endpoints entirely (no delivery row).
  URL casting checks the scheme, metadata hostnames, and literal IP addresses
  on every write path. Send-time validation resolves hostnames and rejects
  nonpublic addresses; the HTTP adapter pins the validated connection address.

  Govern read access to target URLs and secret references with your own
  resource policies. The package does not inject read policies.

  Policy obligation: protect the injected `:disable` action wherever you
  expose it to application callers. The 410 rule uses it as a system write
  (`authorize?: false`). A permissive resource policy can otherwise allow
  callers to disable endpoints. See `AshHooks.OutboundDelivery` for the
  delivery ledger's action policy requirements.

  Caller-initiated key changes run owner actions under the Ash domain's
  authorization default. Pass `:scope` or `:actor` with the caller's tenant,
  context, and tracer. Registry writes and scheduled sweeps run as system
  operations. See the key custody guide for transactional host actions.

  With `custodian Module`, declare `key_registry Resource` and
  `key_lifecycle :on`. The registry uses `AshHooks.KeyRegistry`, the same
  transactional AshPostgres or AshSqlite data layer and repository for writes,
  with matching attribute tenancy.

  Migrate nullable `:term` columns `secret_kind` and `previous_secret_kind`;
  with legacy lifecycle also migrate `legacy_secret_kind` and
  `legacy_previous_secret_kind`. Each kind marks only its adjacent reference
  as custody-owned. A null kind leaves the slot under its host byte resolver.
  Host create and update actions refuse direct kind input. Direct reference
  writes require a byte resolver and never mark the slot as custody-owned.

  Signing reads the custodian from this resource and derives its canonical
  tenant inside the database transaction that reads the owner. Current and
  previous kinds may differ. Declare `secret_resolver {module, function}` for unmarked byte slots;
  delivery and worker resolvers are also supported. Without a resolver, an
  occupied unmarked slot fails permanently as `key_kind_mismatch`.
  Sender HMAC kinds are refused as `kind_not_allowed` before custody is called.

  An unsupported tenant attribute type requires `custody_tenant_key {m, f, a}`.
  The MFA receives the cast tenant value followed by its arguments and must
  return equal UTF-8 binaries for tenants the database treats as equal. This
  equality contract belongs to the host. Compilation refuses an unsupported
  type without the option.

  With `config :ash_hooks, key_material: :custody_only`, endpoint and worker
  `secret_resolver`, inbound `secret` and `previous_secret` sources, and provider
  `webhook_signing_secret/1` and `/2` implementations are refused at compile time.
  The setting is off by default; direct byte signing APIs remain supported.

  Rolling moves kinds with their references. Expiration and ended-window
  displacement retire custody references in the owner's transaction; the
  separately scheduled registry sweep destroys them after commit. See
  `AshHooks.KeyRegistry` and the [migration instructions](../topics/support/upgrading.md#upgrade-3-2).

  Create custody endpoints with `create_with_key/3`, roll with `material:` or
  `generate: kind`, recover a lost disclosure with `reissue_secret/2`, and
  migrate existing byte slots with `adopt_keys/2`. These issuing operations
  refuse enclosing transactions before issuing anything. Storage runs outside
  transactions; owner changes and registry attachment commit together. A failed
  attempt retires its own issues, and the registry sweep recovers crashed issues.

  Without `secret_resolver`, ordinary create actions refuse direct references.

  Custody owners also receive the reserved `read_custody_owner` system action.
  It has no action filter, preparation or pagination; the resource's own
  `base_filter` still applies. Lifecycle retirement reads the persisted owner
  after the write and retains references held in any slot. A refusal before
  a write leaves an enclosing host transaction usable. A failure after a
  package write rolls back that write and its registry retirement together.
  """

  @statuses [:enabled, :disabled]
  @destination_schemes Url.default_schemes()

  @doc false
  @spec destination_schemes(module() | map()) :: [:http | :https]
  def destination_schemes(resource_or_state) do
    Info.endpoint_destination_schemes!(resource_or_state)
  end

  @doc """
  The endpoint lifecycle statuses: `:disabled` is the durable circuit
  breaker the 410 rule and operators flip.
  """
  @spec statuses() :: list(atom())
  def statuses, do: @statuses

  @doc """
  Whether an endpoint row is deliverable under its configured status
  source: the injected `status` attribute (default) or the consumer-owned
  `status_attribute` mapping (`enabled_values` / `disabled_value`). The
  dispatcher's skip decision and the send path's dead-letter decision
  both route through here, so exactly one switch governs delivery.
  """
  @spec enabled?(map()) :: boolean()
  def enabled?(endpoint) do
    resource = endpoint.__struct__

    case Info.endpoint_status_attribute(resource) do
      {:ok, attribute} when not is_nil(attribute) ->
        values = Info.endpoint_enabled_values!(resource)
        definition = ResourceInfo.attribute(resource, attribute)

        Enum.any?(values, fn enabled ->
          Ash.Type.equal?(
            definition.type,
            Map.get(endpoint, attribute),
            enabled,
            definition.constraints
          )
        end)

      _ ->
        Map.get(endpoint, :status) == :enabled
    end
  end

  @doc """
  Rolls the selected signing slot with an overlap window. The incumbent
  reference moves to that slot's previous reference and the new reference
  takes its place. Both keys sign before the previous key's retirement time;
  at that instant, signing stops using the previous key independently of
  `expire_previous_secrets/2`, which removes expired references.

  A dated previous key still inside its window refuses the roll with
  `{:error, :overlap_active}`. Call `expire_previous_secret/2` before rolling
  again immediately, or wait for the window to end. An ended but unswept
  window does not block rolling.

  An undated previous reference refuses the roll with
  `{:error, :previous_secret_undated}`. Schedule its retirement with
  `schedule_previous_retirement/3` or remove it with `expire_previous_secret/2`
  before rolling.


  <!-- not-run: This rotation requires a persisted endpoint and a new reference already present in host secret storage. -->

      {:ok, rolled} =
        AshHooks.Endpoint.roll_secret(endpoint,
          # your store already holds the new secret under this reference
          new_secret_ref: "signing-key-2026-11",
          overlap_seconds: 24 * 3_600
        )

  Byte endpoints take `:new_secret_ref` (a fresh store reference; rolling
  onto the selected incumbent or previous reference is `{:error, :same_reference}`).
  Custody endpoints take exactly one of `material:` (decoded from the signing
  API's wire encoding) or `generate: kind`. With a declared `secret_resolver`,
  a custody endpoint may also select the byte `new_secret_ref:` path. Without
  it, that path returns `:secret_resolver_required`. Missing or conflicting
  custody inputs return `:key_input_required`.

  Standard slots generate `{:standard_webhooks, :v1}` or
  `{:standard_webhooks, :v1a}`; legacy slots generate `{:legacy_hmac, :sha256}`.
  Other kinds return `:kind_not_allowed` before issuing anything. All generation
  uses 32 cryptographically random bytes. Generation returns
  `{:ok, endpoint, disclosure}`: a `whsec_` secret for v1, a `whpk_` public half
  for v1a, or the exact raw key bytes for legacy. Import and byte rolls return
  `{:ok, endpoint}`. Never persist, log, or emit the one-time disclosure.
  Custody issuance refuses enclosing transactions with `:inside_transaction`.
  Attachment returns `:key_issue_expired` when the issue exceeds the registry's
  `:issue_timeout` or the sweep has already retired it.

  Other options:
  `:slot` (`:standard` by default, or `:legacy` with `legacy_key_lifecycle :on`),
  `:overlap_seconds`
  (a non-negative integer, defaulting to the resource's
  `default_overlap_seconds` or 86,400 when unset), `:now` (the application
  clock), `:tenant`. A negative or non-integer overlap returns
  `{:error, :invalid_overlap}`. Zero stops the old key signing at the roll
  instant. Above the resource's optional `max_overlap_seconds`, rolling
  returns `{:error, {:overlap_exceeds_max, max}}`. Emits
  `[:ash_hooks, :endpoint, :roll]` with the endpoint id. The row carries
  references and lifecycle timestamps only, never secret material. The
  current reference is the generation fence. Pass `:expected_ref` to
  override the reference in the owner snapshot. A mismatch returns
  `AshHooks.Errors.Invalid.RolledUnderneath`. Requires `key_lifecycle :on`.
  """
  @spec roll_secret(struct(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), binary()} | {:error, term()}
  def roll_secret(endpoint, opts \\ []) do
    AshHooks.KeyLifecycle.roll_secret(endpoint, opts)
  end

  @doc """
  Creates an endpoint with its current custody key. Requires `custodian` and
  `key_registry`. Supply exactly one of `generate: kind` or `material: wire_key`.
  Standard slots generate `{:standard_webhooks, :v1}` or
  `{:standard_webhooks, :v1a}`. Material uses the signing API's wire encoding.

  Generation returns `{:ok, endpoint, disclosure}` with a v1 secret or the
  v1a public half. By default the encodings are `whsec_` and `whpk_`.
  A declared `key_format` sets the disclosed encoding. Import returns `{:ok, endpoint}`.
  Disclosure is returned once and is never persisted or emitted as telemetry.
  Options: `:action` (the resource's primary create action by default), `:tenant`
  and `:now`. Pass caller authorization options for the selected create action.

  Issuance refuses enclosing transactions with `:inside_transaction`. A timed
  out issue returns `:key_issue_expired`; an owner that did not persist every
  issued reference in its intended slot returns `:owner_mismatch`. Failed
  attempts retire their issued references for the registry sweep.
  """
  @spec create_with_key(module(), map(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), binary()} | {:error, term()}
  def create_with_key(resource, attrs, opts \\ []) do
    Keys.create(resource, attrs, opts)
  end

  @doc """
  Issues and attaches a native key to a host-only custody endpoint. Requires
  `native_signing :optional`. Options: `:slot` (`:standard` or `:legacy`),
  `:generate` or `:material`, and explicit `:tenant`. Returns the endpoint and
  one-time disclosure for generated keys. An occupied slot is refused.
  """
  def enable_native_signing(endpoint, opts \\ []), do: Keys.enable_native(endpoint, opts)

  @doc """
  Removes native keys from an optional-native custody endpoint, atomically
  retiring every custody-owned slot for durable registry disposal. Host signing
  attributes remain on the row. Pass caller authorization options for
  `:set_custody_keys`. No key material is disclosed.
  """
  def disable_native_signing(endpoint, opts \\ []), do: Keys.disable_native(endpoint, opts)

  @doc """
  Returns the endpoint ID to share with the v2a receiver alongside the public
  keys. Uses the configured endpoint ID attribute or the sole primary key.
  """
  @spec v2a_endpoint_id(struct()) :: String.t()
  def v2a_endpoint_id(%resource{} = endpoint) do
    field = Extension.get_opt(resource, [:endpoint], :v2a_endpoint_id_attribute)
    if field, do: Map.fetch!(endpoint, field), else: AshHooks.PrimaryKey.scalar!(endpoint)
  end

  @doc """
  Replaces the selected current custody key with a generated key of the same
  kind and returns `{:ok, endpoint, disclosure}`. Options: `:slot` (`:standard`
  or `:legacy`), `:tenant`, and `:now`. A byte slot returns `:byte_slot`;
  a kind that cannot be generated returns `:kind_not_allowed` before issuance.

  The replaced key stops signing at once. A counterparty holding only that
  key is cut off immediately. The separate previous key and its retirement
  time stay unchanged, and only that previous key keeps working through its
  existing window. This operation ignores the overlap gate and recovers a
  committed generation whose one-time disclosure was lost. It refuses an
  enclosing transaction with `:inside_transaction`. Pass `:expected_ref` to
  override the reference in the owner snapshot.
  """
  @spec reissue_secret(struct(), keyword()) :: {:ok, struct(), binary()} | {:error, term()}
  def reissue_secret(endpoint, opts \\ []) do
    Keys.reissue(endpoint, opts)
  end

  @doc """
  Replaces an unusable current key with a generated key of the requested `:kind`.
  Returns the owner and a one-time disclosure. A usable current key returns
  `:incumbent_usable`. Preserves the previous slot unless it is unusable and due
  for retirement. The current reference is the generation fence. Pass
  `:expected_ref` to override the reference in the supplied owner snapshot.
  """
  @spec recover_secret(struct(), keyword()) :: {:ok, struct(), binary()} | {:error, term()}
  def recover_secret(endpoint, opts \\ []), do: Keys.recover(endpoint, opts)

  @doc """
  Adopts the occupied standard current and previous byte slots through the
  resource's `secret_resolver` without changing lifecycle timestamps. Legacy
  slots are also adopted when `legacy_key_lifecycle :on` supplies their kind
  columns. Otherwise legacy slots remain host byte references and keep signing
  through `secret_resolver`. Kind-marked slots remain unchanged, making adoption
  resumable and idempotent. Original host byte references remain host-owned
  and never enter the registry.

  Options: `:tenant`, `:now`, and `:tenant_aware_secrets` (pass the tenant as
  the resolver's second argument). An undated previous key returns
  `:previous_secret_undated`; schedule or expire it first. A concurrent roll
  returns `AshHooks.Errors.Invalid.RolledUnderneath` and retires this attempt's
  issued references. Returns `{:ok, endpoint}` and refuses enclosing
  transactions with `:inside_transaction`.
  """
  @spec adopt_keys(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def adopt_keys(endpoint, opts \\ []) do
    Keys.adopt(endpoint, opts)
  end

  @doc """
  Sets the selected previous key's retirement time, including for an undated
  previous reference adopted with lifecycle tracking. The key signs only
  before that time; the sweep can remove its reference afterward.

  `at` must be a `DateTime` at or after the application clock. A past time
  returns `{:error, :retirement_in_past}`, an invalid value returns
  `{:error, :invalid_retirement_time}`, and an endpoint without a previous
  reference returns `{:error, :no_previous_secret}`. The atomic write checks
  that the previous reference is still the one supplied; a concurrent change
  returns `{:error, :previous_secret_changed}`.

  If the resource declares `max_overlap_seconds`, a retirement time beyond
  that many seconds from now returns `{:error, {:overlap_exceeds_max, max}}`.

  Options: `:slot` (`:standard` by default, or `:legacy` with
  `legacy_key_lifecycle :on`), `:now` (the application clock, default UTC now),
  and `:tenant`
  (required on multitenant resources). Requires `key_lifecycle :on`.
  Pass caller authorization options for the scheduling action.
  """
  @spec schedule_previous_retirement(struct(), term(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def schedule_previous_retirement(endpoint, at, opts \\ []) do
    AshHooks.KeyLifecycle.schedule_previous_retirement(endpoint, at, opts)
  end

  @doc """
  Retires one endpoint's selected previous signing key at once: the old
  reference leaves the row and its retirement timestamp records the actual retirement
  time, including early removal. A row with no previous key is returned unchanged.
  This also resolves an undated previous reference without assigning it an
  overlap window.

  `:slot` selects `:standard` (default) or `:legacy` (requires
  `legacy_key_lifecycle :on`). `:now` supplies the application clock (default UTC now).
  `:tenant` applies to the gated write (required on multitenant
  resources; the tenancy pre-flight runs before it).
  """
  @spec expire_previous_secret(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def expire_previous_secret(endpoint, opts \\ []) do
    AshHooks.KeyLifecycle.expire_previous_secret(endpoint, opts)
  end

  @doc """
  The scheduled retirement sweep: expires every endpoint whose selected
  previous key's overlap window has ended (retirement time at or before now).
  Schedule it alongside your retention sweeps. Signing already omits dated
  previous keys at their deadline. Undated previous references are skipped;
  resolve them with `schedule_previous_retirement/3` or
  `expire_previous_secret/2`. Returns `{:ok, retired_count}`.

  Options: `:slot` (`:standard` by default, or `:legacy` with
  `legacy_key_lifecycle :on`), `:now` (the application clock), and `:tenant` (required on
  multitenant resources).
  """
  @spec expire_previous_secrets(module(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def expire_previous_secrets(resource, opts \\ []) do
    AshHooks.KeyLifecycle.expire_previous_secrets(resource, opts)
  end

  @auto_disable %Spark.Dsl.Section{
    name: :auto_disable,
    describe: """
    Use `AshHooks.EndpointHealth.sweep/3` to disable an endpoint after sustained
    failures. The trailing window must meet the configured failure share and
    `min_attempts`, and one full `warning_interval_seconds` (default 60) must
    elapse after the stored warning time.

    Migrate the `disable_warned_at` column with the declaration. Recovery below
    the warning band clears the marker. Re-enable through an explicit
    application action.
    """,
    schema: [
      failure_window_seconds: [
        type: :pos_integer,
        default: 3_600,
        doc: "The trailing window the failure share is computed over."
      ],
      failure_share: [
        type: {:custom, AshHooks.Endpoint, :validate_share, []},
        default: 0.95,
        doc: """
        The failed-attempt share (0 < share <= 1) at or above which the
        window counts as sustained failure.
        """
      ],
      min_attempts: [
        type: :pos_integer,
        default: 10,
        doc: "Minimum attempts in the window before the policy may disable."
      ],
      warning_interval_seconds: [
        type: :pos_integer,
        default: 60,
        doc: "Minimum seconds after the warning marker before sustained failure can disable."
      ],
      warning_share: [
        type: {:custom, AshHooks.Endpoint, :validate_share, []},
        doc: """
        The warning threshold's failure share (default: `failure_share`).
        """
      ],
      warning_min_attempts: [
        type: :pos_integer,
        doc: """
        Minimum attempts before a warning fires (default: half of
        `min_attempts`, at least 1).
        """
      ]
    ]
  }

  @status_section %Spark.Dsl.Section{
    name: :endpoint,
    sections: [@auto_disable],
    describe: """
    Configuration of this resource as the outbound webhook endpoint.
    """,
    schema:
      [
        signer: [
          type: :module,
          doc:
            "Host module implementing AshHooks.Signer. Runs after native signing and delivery_headers with the complete prepared request and explicit delivery context. Requires a prepared-request adapter."
        ],
        v2a_signer: [
          type: :module,
          doc:
            "Host module implementing AshHooks.V2aSigner. Appends endpoint-bound Ed25519 signatures to the Standard Webhooks signature header in standard and dual mode."
        ],
        v2a_endpoint_id_attribute: [
          type: :atom,
          doc:
            "Stored endpoint ID attribute for v2a signing. Defaults to the sole primary key. Must be a non-nullable UUID, UUIDv7 or string attribute with no update action accepting it and must be the sole primary key or have an unfiltered identity across tenants."
        ],
        signer_attributes: [
          type: {:list, :atom},
          default: [],
          doc:
            "Non-sensitive endpoint attributes selecting host signing keys and scheme. Included in the typed 410 configuration fence. Store references only."
        ],
        native_signing: [
          type: {:in, [:required, :optional]},
          default: :required,
          doc:
            "With :optional, secret_ref is nullable and native signing uses the selected mode's occupied slots only. Requires signer or v2a_signer. Relax the database NOT NULL before enabling. Nothing unsigned is sent."
        ],
        custodian: [
          type: :module,
          doc:
            "Opaque-key custodian implementing AshHooks.Custody. Requires key_lifecycle :on and key_registry. Injects per-slot kind markers; migrate them before enabling. Create with create_with_key/3, roll with material: or generate:, recover disclosures with reissue_secret/2, and migrate byte slots with adopt_keys/2. Issuing operations refuse enclosing transactions."
        ],
        key_format: [
          type: :module,
          doc:
            "AshHooks.KeyFormat module for Standard Webhooks key disclosures, imports and byte resolvers. The legacy slot uses raw bytes."
        ],
        custody_tenant_key: [
          type: :mfa,
          doc:
            "Canonical custody tenant for an otherwise unsupported tenant type: {module, function, args}, called with the cast tenant value followed by args. Must return equal UTF-8 binaries for tenants the database treats as equal. This equality contract belongs to the host."
        ],
        secret_resolver: [
          type: {:tuple, [:module, :atom]},
          doc:
            "Byte-reference resolver {module, function}. Unmarked slots use this resolver; custody slots use the custodian. Keep it during adopt_keys/2 migration. Without it, custody create actions refuse direct references and rolls require material: or generate:. Delivery and worker resolvers remain supported for byte signing. Refused with key_material: :custody_only."
        ],
        key_registry: [
          type: :module,
          doc: """
          Host resource using `AshHooks.KeyRegistry`, with the same transactional
          AshPostgres or AshSqlite data layer and repository for writes as this
          endpoint, and matching attribute tenancy.
          """
        ],
        destination_schemes: [
          type: {:custom, Url, :validate_schemes, []},
          default: @destination_schemes,
          doc:
            "Non-empty list of permitted destination schemes drawn from `:https` and `:http`. Applies at URL registration and before any delivery transport or destination policy."
        ],
        status_attribute: [
          type: :atom,
          doc: """
          The consumer's enable/disable attribute the package maps onto
          (e.g. `active`). When set, `status` is not injected; the mapped
          attribute is the one durable switch: the dispatcher skips
          endpoints whose value is outside `enabled_values`, and the 410
          auto-disable sets it to `disabled_value`. The attribute must be
          declared in the resource's own `attributes` block (not another
          extension's injection), and `enabled_values`/`disabled_value`
          must be spelled out explicitly, or compilation fails closed.
          """
        ],
        version_pinning: [
          type: {:in, [:off, :on]},
          default: :off,
          doc: """
          Whether the payload-version pinning column is injected (default
          `:off`, leaving existing schemas untouched). With `:on`, the
          extension injects `pinned_payload_version` (integer, nullable).
          Endpoints without a pin, or pinned to the declaration's current
          `version`, receive the dispatch payload. Other pins select the
          declared source-to-target transform; a pin on an undeclared
          version fails that endpoint closed at dispatch, before any row is
          written. Declaring `:on` requires a migration
          for the column.
          """
        ],
        key_lifecycle: [
          type: {:in, [:off, :on]},
          default: :off,
          doc: """
          Whether the signing-key lifecycle columns are injected (default
          `:off`, leaving existing schemas untouched). With `:on`, the
          extension injects `secret_created_at`, `secret_first_used_at`,
          `secret_retired_at`, `previous_secret_created_at`,
          `previous_secret_first_used_at`, and `previous_secret_retired_at`
          (the scheduled deadline while the previous reference remains, then the
          actual retirement time when the reference is removed). Signing omits
          the standard previous key at its deadline, before the sweep removes
          its reference. An undated previous key keeps signing and blocks
          rolling until `schedule_previous_retirement/3` or
          `expire_previous_secret/2` resolves it; the sweep skips it.
          An active overlap refuses another roll with `:overlap_active`;
          expire the previous key before rolling again immediately, or wait
          for the window to end. An ended window permits rolling before the sweep.
          `roll_secret/2`, `schedule_previous_retirement/3`,
          `expire_previous_secret/2` (one endpoint), and
          `expire_previous_secrets/2` (a resource) accept optional arguments.
          Declaring `:on`
          requires a migration for the six columns. Timestamps only, never
          secret material.
          """
        ],
        legacy_key_lifecycle: [
          type: {:in, [:off, :on]},
          default: :off,
          doc: """
          Opts the legacy signing slot into the same lifecycle as standard keys.
          Requires `key_lifecycle :on`. Injects five nullable `utc_datetime_usec`
          columns: `legacy_secret_created_at`, `legacy_secret_first_used_at`,
          `legacy_previous_secret_created_at`, `legacy_previous_secret_first_used_at`,
          and `legacy_previous_secret_retired_at`. Migrate these columns before
          enabling. Lifecycle helpers accept `slot: :legacy`; the default remains
          `slot: :standard`. The same overlap gate, defaults, caps, retirement
          scheduling, sweep, and fenced first-use stamps apply to each slot.
          Signing omits a dated legacy previous key at its retirement instant.
          """
        ],
        max_overlap_seconds: [
          type: :pos_integer,
          doc: """
          Optional maximum overlap for each enabled signing slot, in seconds.
          `roll_secret/2` refuses a longer overlap with
          `{:error, {:overlap_exceeds_max, max}}`. Retirement scheduling
          refuses a deadline beyond that many seconds from the application
          clock. Must be at least the effective `default_overlap_seconds`.
          """
        ],
        default_overlap_seconds: [
          type: :non_neg_integer,
          doc: """
          Default overlap for each enabled signing slot in seconds when `roll_secret/2`
          receives no `:overlap_seconds`. If unset, the default is 86,400.
          Zero stops the old key signing at the roll instant. Must not exceed
          `max_overlap_seconds` when a maximum is configured.
          """
        ],
        response_capture_attributes: [
          type: {:in, [:off, :on]},
          default: :off,
          doc: """
          Whether the per-endpoint response-capture columns are injected
          (default `:off`, leaving existing schemas untouched). With `:on`,
          the extension injects `response_capture` (boolean, default
          `false`), `response_capture_max_bytes` (integer, default 2048),
          `response_capture_retention_seconds` (integer, default 30 days),
          and `response_header_allowlist` (string array, default none).
          Capture is still per ROW: an endpoint records response bodies in
          its attempt history only when its `response_capture` value is
          `true`. The captured bytes are bounded by the row's cap, pass the
          package's redaction floor, and only allowlisted response header
          names are kept. Schedule `AshHooks.ResponseCapture.expire/2` to
          remove captured text once `response_capture_retention_seconds` has
          passed. Declaring `:on` requires a migration for the four new
          columns.
          """
        ],
        enabled_values: [
          type: {:list, :any},
          doc: """
          Required with `status_attribute`: the mapped attribute's values
          that make the endpoint deliverable (e.g. `[true]`). A defaulted
          list against a boolean or custom-enum switch would silently
          match nothing (zero deliveries, no error), so the mapping
          refuses to compile without it.
          """
        ],
        disabled_value: [
          type: :any,
          doc: """
          REQUIRED with `status_attribute`: the value the injected
          `:disable` action (and the 410 auto-disable) writes to the
          mapped attribute (e.g. `false`).
          """
        ]
      ] ++ AshHooks.KeyLifecycle.Hooks.schema()
  }

  @doc false
  def validate_share(share) when is_number(share) and share > 0 and share <= 1,
    do: {:ok, share}

  def validate_share(_invalid),
    do: {:error, "must be a number in (0, 1]: a share of the window's attempts"}

  @doc """
  The resolved auto-disable policy for an endpoint resource, or nil when
  the resource declares no `auto_disable` section: a map with
  `:failure_window_seconds`, `:failure_share`, `:min_attempts`,
  `:warning_share`, `:warning_min_attempts`, and `:warning_interval_seconds`
  (defaults applied).
  """
  @spec auto_disable_policy(module()) :: map() | nil
  def auto_disable_policy(resource) do
    configured = Extension.fetch_opt(resource, [:endpoint, :auto_disable], :failure_share)

    if match?({:ok, _}, configured) do
      policy = Info.endpoint_auto_disable_options(resource)

      policy
      |> Map.put_new(:warning_share, policy.failure_share)
      |> Map.put_new(:warning_min_attempts, max(div(policy.min_attempts, 2), 1))
    end
  end

  use Spark.Dsl.Extension,
    sections: [@status_section],
    transformers: [
      AshHooks.Endpoint.Transformers.AddEndpointFields,
      AshHooks.Endpoint.Transformers.AddEndpointActions
    ],
    verifiers: [
      AshHooks.KeyLifecycle.Hooks,
      AshHooks.Verifiers.InjectedAttributes,
      AshHooks.Verifiers.KeyFormat,
      AshHooks.Endpoint.Verifiers.Custody,
      AshHooks.Endpoint.Verifiers.Signer,
      AshHooks.Endpoint.Verifiers.Overlap,
      AshHooks.Endpoint.Verifiers.LegacyLifecycle,
      AshHooks.Verifiers.MultitenancyNoBypass
    ]
end
