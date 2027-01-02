# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource do
  @moduledoc """
  A host-owned resource for inbound webhook keys, provider selection and pause.

  Local sources use opaque keys through `AshHooks.Custody`. The host owns the data
  layer, policies and migrations. Source and ledger resources have the same
  tenancy and non-nullable scope attributes. Ingress holds the local source
  lock through receipt admission. Provider aliases select modules from a
  compile-time allowlist. Each ledger declaration's `source_record` must name
  a source whose `ledger` is that declaring resource.

  Keyless sources declare `remote_verification :on`. Migrate
  `:remote_key_url` and `:remote_key_audience` as nullable strings,
  `:remote_key_revision` as a non-null integer defaulting to zero, and
  `:remote_key_trust_revision` as a nullable integer. Postgres uses bigint
  for revisions. Add the `:unique_remote_audience` index across all tenants.
  Only the enrollment action writes these fields.

  Restrict access to
  `:read_inbound_source`, `:enroll_remote_keys`, and `:guard_remote_keys`.

  Verification-first sources declare `verified_enrollment :on`. The tenant
  source records immutable authority, enrollment, subject, topic and provider
  binding, with a revision of one at enrollment. The named read and guard
  actions run with the ingress actor. Use `:enroll_verified_source` to create
  the source and `:renew_verified_enrollment` to advance its revision. Pause
  and unpause also advance the revision.

  The host maintains its authorized
  subject index and provisions the `:unique_verified_enrollment` index across
  tenants. See the verification-first guide for migration columns.

  The extension injects the following attributes for host migrations:

  * The declaration-name attribute (`:source` by default) is a required atom.
    Each locally declared scope attribute is required. `:provider` is a required
    atom constrained to the allowlist's aliases.
  * For local sources, `:secret_ref` and `:previous_secret_ref` are nullable opaque reference
    strings. `:secret_kind` and `:previous_secret_kind` are nullable terms.
  * For local sources, `:public_key` and `:public_key_kind` are nullable terms for pinned sender
    verification material outside custody. Its kind must be one of
    `AshHooks.Custody.PublicKey`'s closed asymmetric kinds, and the material
    must decode under that kind before creation or registration. `:paused` is a required boolean
    defaulting to false.
  * For local sources, `:secret_created_at`, `:secret_first_used_at`,
    `:previous_secret_created_at`, `:previous_secret_first_used_at` and
    `:previous_secret_retired_at` are nullable microsecond UTC datetimes.

  Without a host primary key, the extension adds a writable UUID `:id` with a
  generated default. The `:unique_source` identity comprises the declaration-name
  attribute and scope attributes, under the resource's tenancy. Host attributes
  with injected names must match their type, constraints and nullability.

  Caller-initiated key changes run owner actions under the Ash domain's
  authorization default. Pass `:scope` or `:actor` with the caller's tenant,
  context, and tracer. Registry writes and scheduled sweeps run as system
  operations. Generated disclosures are returned once and must be delivered
  to the sender securely.

  Local machine actions include `:roll_secret`, `:schedule_previous_retirement`,
  `:expire_previous_secret`, `:recover_secret`, `:register_public_key`, `:pause`, `:unpause`,
  `:mark_current_secret_used`, `:mark_previous_secret_used`, `:set_custody_keys`,
  `:guard_local_keys`, and `:read_custody_owner`. Secret-bearing arguments are sensitive. Direct
  kind input is refused on host create and update actions.

  Direct reference
  input is always refused; use `create_source/3` to issue and attach
  references through the key registry.
  """

  alias AshHooks.Custody.{Key, PublicKey}
  alias AshHooks.Errors.Invalid.RolledUnderneath
  alias AshHooks.Errors.Unknown.KeyUnavailable
  alias AshHooks.InboundSource.VerifiedEnrollment
  alias AshHooks.{KeyLifecycle, Keys, Phase, PrimaryKey, Tenancy}
  alias AshHooks.KeyRegistry.Storage
  alias AshHooks.VerificationKeys.Source, as: RemoteSource

  @doc """
  Creates a source with `material:` and `kind:`, `generate: {:standard_webhooks,
  :v1}`, or a pinned `public_key:` and `kind:`. Pass decoded bytes to
  `material:` and `previous:`. A declared `key_format` affects generated
  disclosures and encoded Standard Webhooks public pins. When supplying
  `previous:`, also pass `previous_retires_at:`. The previous kind defaults
  to the current kind.
  Returns `{:ok, source}` or `{:ok, source, disclosure}` for generation.
  Issuing refuses enclosing transactions. Direct reference input is refused.
  Options include `:tenant`, `:action` and the application clock `:now`.
  """
  @spec create_source(module(), map(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), term()} | {:error, term()}
  def create_source(resource, attributes, opts \\ []), do: Keys.create(resource, attributes, opts)

  @doc """
  Rolls the current custody key with sender-issued `material:` and `kind:`,
  or `generate: {:standard_webhooks, :v1}`. Generation returns a one-time
  disclosure in the declared `key_format`, using `whsec_` by default.
  Other generation kinds return `:kind_not_allowed` before issuance. Options
  include `:tenant`, `:now`, and `:overlap_seconds`.
  An active overlap refuses another roll. Expire the previous key first or
  wait for its deadline. Issuing refuses an enclosing transaction. Pass
  `:expected_ref` to override the reference in the supplied snapshot.
  """
  @spec roll_secret(struct(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), term()} | {:error, term()}
  def roll_secret(source, opts \\ []), do: Keys.roll(source, opts)

  @doc """
  Generates a replacement current key of the same kind, leaving the previous
  key and its retirement time unchanged. Returns the one-time disclosure.
  Only the symmetric standard v1 kind may be generated; sender-issued kinds
  return `:kind_not_allowed` before issuance. The replaced current key stops
  verifying immediately. Only the separate previous key keeps working until
  its own deadline. Options include `:tenant`, `:now`, and `:expected_ref`.
  Refuses enclosing transactions.
  """
  @spec reissue_secret(struct(), keyword()) :: {:ok, struct(), term()} | {:error, term()}
  def reissue_secret(source, opts \\ []), do: Keys.reissue(source, opts)

  @doc false
  def persist_verified(%source{} = snapshot, verified_key, tenant, operation) do
    VerifiedEnrollment.persist_local(source, tenant, fn ->
      with :ok <- guard_local_key(snapshot, verified_key, tenant), do: operation.()
    end)
  end

  defp guard_local_key(%source{} = snapshot, verified_key, tenant) do
    scope = Enum.map(Storage.option(source, :scope, []), &elem(&1, 0))
    source_attribute = Storage.option(source, :source_attribute, :source)
    binding = Map.take(snapshot, [source_attribute, :provider | scope])

    result =
      source
      |> Storage.owner_query(tenant)
      |> Ash.Query.do_filter(PrimaryKey.filter(snapshot))
      |> Ash.Query.do_filter(binding)
      |> Ash.Query.do_filter(paused: false)
      |> Ash.bulk_update(:guard_local_keys, %{},
        authorize?: false,
        tenant: tenant,
        strategy: [:atomic],
        return_records?: true,
        return_errors?: true,
        rollback_on_error?: false
      )

    # Rotation can move the verified key to the previous slot. Check that key
    # against the locked row through the receipt write.
    with %Ash.BulkResult{status: :success, records: [current]} <- result,
         true <- admits_key?(current, verified_key) do
      :ok
    else
      %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      _ -> {:error, KeyUnavailable.exception([])}
    end
  end

  defp admits_key?(row, %Key{ref: ref, kind: kind}) do
    Enum.any?(active_key_slots(row), fn {ref_field, kind_field} ->
      Map.get(row, ref_field) == ref and Map.get(row, kind_field) == kind
    end)
  end

  defp admits_key?(row, %PublicKey{} = verified) do
    PublicKey.matches?(verified, row.public_key_kind, row.public_key) and
      Enum.all?(active_key_slots(row), fn {ref_field, _kind_field} ->
        is_nil(Map.get(row, ref_field))
      end)
  end

  @doc false
  def active_key_slots(row) do
    previous = row.previous_secret_retired_at

    if previous && DateTime.compare(previous, DateTime.utc_now()) == :gt,
      do: [{:secret_ref, :secret_kind}, {:previous_secret_ref, :previous_secret_kind}],
      else: [{:secret_ref, :secret_kind}]
  end

  @doc """
  Replaces an unusable current key with a generated key of the requested `:kind`.
  Returns the owner and a one-time disclosure. A usable current key returns
  `:incumbent_usable`. Preserves the previous slot unless it is unusable and due
  for retirement. The current reference is the generation fence. Pass
  `:expected_ref` to override the reference in the supplied owner snapshot.
  """
  @spec recover_secret(struct(), keyword()) :: {:ok, struct(), binary()} | {:error, term()}
  def recover_secret(source, opts \\ []), do: Keys.recover(source, opts)

  @doc "Sets a previous key's retirement time, fenced on its reference. Options: `:tenant`, `:now`."
  @spec schedule_previous_retirement(struct(), term(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def schedule_previous_retirement(source, at, opts \\ []),
    do: KeyLifecycle.schedule_previous_retirement(source, at, opts)

  @doc "Removes the previous key and retires its custody reference for disposal. Options: `:tenant`, `:now`."
  @spec expire_previous_secret(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def expire_previous_secret(source, opts \\ []),
    do: KeyLifecycle.expire_previous_secret(source, opts)

  @doc "Sweeps dated previous keys whose deadlines have ended. Returns `{:ok, count}`. Options: `:tenant`, `:now`."
  @spec expire_previous_secrets(module(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def expire_previous_secrets(resource, opts \\ []),
    do: KeyLifecycle.expire_previous_secrets(resource, opts)

  @doc """
  Pins a sender's public verification key outside custody. The required
  `:kind` is one of `AshHooks.Custody.PublicKey`'s asymmetric kinds. Invalid
  kinds or undecodable keys return `KeyKindMismatch` before writing.
  An active current or previous custody key takes precedence. Registering a
  v2a pin while either slot is active returns `{:error, :active_custody_key}`;
  once a previous slot retires, it no longer blocks registration. With a v2a
  rotation list, admission checks that the key that verified is still trusted.
  Option: `:tenant`.
  """
  @spec register_public_key(struct(), term(), keyword()) :: {:ok, struct()} | {:error, term()}
  def register_public_key(%resource{} = source, public_key, opts \\ []) do
    with false <- RemoteSource.enabled?(resource) or VerifiedEnrollment.enabled?(resource),
         {:ok, _tenant} <- Tenancy.resolve([resource], opts[:tenant]),
         {:ok, pin} <-
           PublicKey.new(public_key, opts[:kind], Storage.option(resource, :key_format)) do
      update(
        source,
        :register_public_key,
        %{public_key: pin.key, public_key_kind: pin.kind},
        opts
      )
    else
      true -> {:error, :remote_enrollment_required}
      error -> error
    end
  end

  @doc """
  Enrolls an exact JWKS URL and an immutable audience on a keyless source.
  The URL must use the declaration profile's HTTPS origin. The audience must
  identify this enrollment alone. Create the keyless source with the host's
  Ash action first. Pass the source's explicit `:tenant`. Authorize callers
  before invoking this system action. A stale row returns
  `{:error, :stale_remote_enrollment}`.
  """
  @spec enroll_remote_keys(struct(), String.t(), String.t(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def enroll_remote_keys(%resource{} = source, url, audience, opts \\ []) do
    if RemoteSource.enabled?(resource),
      do: RemoteSource.enroll(source, url, audience, opts),
      else: {:error, :remote_enrollment_required}
  end

  @doc "Pauses new requests; authenticated receipts remain recoverable. Option: `:tenant`."
  @spec pause(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def pause(source, opts \\ []), do: update(source, :pause, %{}, opts)

  @doc "Resumes new requests. Option: `:tenant`."
  @spec unpause(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def unpause(source, opts \\ []), do: update(source, :unpause, %{}, opts)

  @doc """
  Adopts pre-cutover nil-alias receipts for this source resource's ledger.
  `name` must select a declaration fed by this resource, and `alias` must be
  in its allowlist. `expected_provider:` can pin the old declaration's module.
  Each claim atomically stamps its alias and commits before handling.
  Options: `:tenant`, positive `:limit` (default 100), `:expected_provider`.
  Returns `{:ok, %{driven: count, remaining: count}}`. Remaining includes live
  pre-cutover claims; repeat until it reaches zero. Refuses enclosing transactions
  before reading with `{:error, :inside_transaction}`. Terminal nil-alias rows
  remain unchanged. Receipt-only routes return zero counts and recover
  events on verified sender redelivery. Returns `{:error, :invalid_limit}` for
  a nonpositive or noninteger limit, `{:error, :source_mismatch}` when the declaration does not
  use this source resource, and `{:error, :provider_mismatch}` for an unknown
  alias or a mismatched `:expected_provider`. Correct the arguments before retrying.
  """
  @spec adopt_provider_alias(module(), atom(), atom(), keyword()) ::
          {:ok, %{driven: non_neg_integer(), remaining: non_neg_integer()}} | {:error, term()}
  def adopt_provider_alias(resource, name, alias, opts \\ []),
    do: AshHooks.Ingress.adopt_provider_alias(resource, name, alias, opts)

  defp update(%resource{} = source, action, input, opts) do
    with {:ok, tenant} <- Tenancy.resolve([resource], opts[:tenant]) do
      query =
        resource |> RemoteSource.query(tenant) |> Ash.Query.do_filter(PrimaryKey.filter(source))

      Phase.bulk(
        query,
        tenant,
        &Ash.bulk_update(&1, action, input,
          authorize?: false,
          tenant: tenant,
          strategy: [:atomic],
          return_records?: true,
          return_errors?: true
        )
      )
      |> case do
        %Ash.BulkResult{status: :success, records: [row]} -> {:ok, row}
        %Ash.BulkResult{status: :success, records: []} -> missing_update(query, input, tenant)
        %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      end
    end
  end

  defp missing_update(query, %{public_key_kind: {:standard_webhooks, :v2a, _}}, tenant) do
    # Check existence only for the result code. The action's update predicate
    # checks the custody slots on the row that would be written.
    with {:ok, row} <-
           Phase.run(query, tenant, &Ash.read_one(&1, authorize?: false, tenant: tenant)) do
      if is_nil(row),
        do: {:error, RolledUnderneath.exception([])},
        else: {:error, :active_custody_key}
    end
  end

  defp missing_update(_query, _input, _tenant), do: {:error, RolledUnderneath.exception([])}

  @source %Spark.Dsl.Section{
    name: :inbound_source,
    describe: "An inbound source with key enrollment and a durable provider allowlist.",
    schema:
      [
        ledger: [
          type: :module,
          required: true,
          doc: "The InboundDelivery resource this source feeds."
        ],
        source_attribute: [
          type: :atom,
          default: :source,
          doc: "Attribute holding the inbound declaration name."
        ],
        scope: [
          type: {:list, {:tuple, [:atom, :any, :keyword_list]}},
          default: [],
          doc:
            "Locally declared {name, type, constraints} scope attributes, matching the ledger's scope_identity."
        ],
        providers: [
          type: :keyword_list,
          required: true,
          doc: "Provider alias to module allowlist. Rows store aliases."
        ],
        verified_enrollment: [
          type: {:in, [:off, :on]},
          default: :off,
          doc: "Store immutable binding and revision for verification-first source resolution."
        ],
        remote_verification: [
          type: {:in, [:off, :on]},
          default: :off,
          doc:
            "Use keyless remote verification enrollment instead of local verification and custody lifecycle actions."
        ],
        custodian: [
          type: :module,
          doc: "The AshHooks.Custody implementation, required for local keys."
        ],
        key_format: [
          type: :module,
          doc:
            "AshHooks.KeyFormat module for generated key disclosures and encoded public key pins."
        ],
        custody_tenant_key: [
          type: :mfa,
          doc:
            "Canonical custody tenant hook for a tenant type without built-in canonicalization."
        ],
        key_registry: [
          type: :module,
          doc: """
          KeyRegistry resource with the same transactional data layer and repository
          for writes, and matching attribute tenancy. Required for local keys.
          """
        ],
        max_overlap_seconds: [
          type: :pos_integer,
          doc: "Maximum permitted overlap in seconds, at least the effective default."
        ],
        default_overlap_seconds: [
          type: :non_neg_integer,
          doc: "Default overlap in seconds. Defaults to 86,400; zero is a hard cut."
        ]
      ] ++ AshHooks.KeyLifecycle.Hooks.schema()
  }

  use Spark.Dsl.Extension,
    sections: [@source],
    transformers: [
      AshHooks.InboundSource.Transformers.AddSourceFields,
      AshHooks.InboundSource.Transformers.AddSourceActions
    ],
    verifiers: [
      AshHooks.KeyLifecycle.Hooks,
      AshHooks.Verifiers.InjectedAttributes,
      AshHooks.Verifiers.KeyFormat,
      AshHooks.InboundSource.Verifiers.Source,
      AshHooks.Verifiers.MultitenancyNoBypass,
      AshHooks.Endpoint.Verifiers.Overlap
    ]
end
