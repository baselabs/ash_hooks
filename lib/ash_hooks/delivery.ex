# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Delivery do
  @moduledoc """
  Drives one durable outbound delivery through signing, HTTP, and result
  persistence. It uses your resource modules and configured HTTP adapter.
  `AshHooks.Worker` adds an Oban trigger; this driver also works without Oban.

  The delivery row owns retry policy: the
  driver refuses to re-send `:succeeded`/`:dead_letter` rows, waits on
  `next_attempt_at`, counts `attempts` against the ceiling, and honors
  `Retry-After` (bounded). Oban is the durable trigger; `{:snooze, s}`
  re-drives later without consuming a job attempt; only this module's
  ceiling decides dead-letter.

  Every attempt runs in an owned monitored process under one finite deadline.
  The budget includes endpoint reads, secret resolution, signing, destination
  validation, DNS/connect/HTTP work, response handling, and the result write.
  The durable send lease is derived from that deadline plus a bounded
  finalization allowance, and every result write is fenced by the row's full
  primary key, source, attempt token, sending state, and live lease.

  Lease construction and comparisons use the configured application clock
  (`:now`) or `DateTime.utc_now/0`. Deploy executors with synchronized clocks;
  clock skew can shorten or extend admission windows, so this module does not
  claim a database-clock distributed timing guarantee.

  Response classification:

    * 2xx → `:succeeded` (status + allowlisted content-type summary, with no
      body bytes by default; a per-call `snippet_capture: true` config
      persists a bounded, redacted body marked `[captured]`)
    * 408/429/5xx → retryable, `Retry-After` when present (integer seconds or
      HTTP-date; clamped `[1, retry_after_cap_seconds]`), else backoff
    * 410 → `:disable_pending`, then conditional endpoint disable and `:dead_letter`
    * other 4xx → `:dead_letter` (client errors do not self-heal)
    * 3xx → `:dead_letter` (`redirect_refused_<status>`, such as
      `redirect_refused_302`; redirects are never followed)
    * transport error / byte-secret-resolution failure / unavailable custody →
      retryable backoff
    * `KeyKindMismatch`, `UnknownKey` after the one-time owner refresh, or
      `:kind_not_allowed` → `:dead_letter` (permanent key configuration failures)
    * a transport resolver that raises, throws, exits, or returns an invalid
      value refuses the attempt and retries under `transport_resolution`;
      `nil` keeps the HTTP adapter
    * unresolvable DNS at the send-time destination check → retryable
      backoff under `nxdomain` (every family answered authoritatively
      negative) or `resolve_timeout` (resolver outage, congestion, mixed
      evidence). These failures are transport errors, not a verdict on the
      destination; a permanently dead domain dead-letters at the row ceiling carrying
      its label. The HTTP adapter's umbrella for the same failures is
      `unresolved_host`
    * send-time SSRF refusal / disabled-or-gone endpoint → `:dead_letter`
    * a URL excluded by the resource's `:destination_schemes` dead-letters
      under `destination_denied` before transport selection or policy evaluation
    * a configured `:destination_policy` decides ahead of the packaged SSRF
      gate (`AshHooks.DestinationPolicy`): `:deny` → `:dead_letter`
      (`destination_denied`), `:allow` → the send proceeds without the
      packaged gate, `:default` → the gate runs unchanged; a contained
      callback failure retries under `destination_policy_failed`

  Backoff: let `step = min(base * 2^min(attempts, 16), max_backoff)`.
  Add a random value from zero through `step - 1`, then apply the maximum
  again. The delay is at least one second.

  The 410 auto-disable is a durable two-step system write. A live attempt
  first stores `:disable_pending` with the endpoint configuration snapshot;
  recovery then conditionally disables that same configuration and finalizes
  the row. A changed endpoint is never disabled by an older 410. One
  410 disables the matching endpoint as a system action (`authorize?: false`).
  The write has no application actor. Applications that keep an audit history
  must attribute this system change themselves.
  Without application notifications, delivery stops silently from the tenant's
  perspective. Attach `[:ash_hooks, :delivery, :disable]` to your operator or
  notification surface; it carries `endpoint_id`, `reason: :gone_410`, and
  `tenant` so hosts can notify the right tenant. The endpoint's
  status or mapped switch also exposes the durable disabled state.
  """

  require Ash.Query

  alias Ash.Actions.Helpers
  alias Ash.Error.Forbidden
  alias Ash.Notifier.Notification
  alias Ash.Resource.Info, as: ResourceInfo

  alias AshHooks.{Catalog, Dispatcher, Event, Info, Payload, Phase}
  alias AshHooks.Custody
  alias AshHooks.Custody.Key
  alias AshHooks.Endpoint.Url
  alias AshHooks.Errors.Invalid.{InvalidSignature, KeyKindMismatch, UnknownKey}
  alias AshHooks.Errors.Unknown.{KeyUnavailable, UnknownError}
  alias AshHooks.Http.{Bounded, Headers, Httpc, Request}
  alias AshHooks.KeyFormat
  alias AshHooks.KeyRegistry.Transitions
  alias AshHooks.{Keyset, OutboundBinding, PrimaryKey, RepoBinding, Signing, Tenancy}
  alias AshHooks.Outbound.Message
  alias AshHooks.OutboundAttempt.Info, as: AttemptInfo
  alias AshHooks.OutboundDelivery.TestNotifier
  alias AshHooks.PayloadCustody.Storage
  alias AshHooks.ResponseCapture
  alias Spark.Dsl.Extension
  alias Spark.Options.ValidationError

  # Secret markers are
  # case-blind (NFKC folds homoglyphs, never case) and tolerate ≤3
  # separator chars at EVERY internal juncture: the split-token evasion
  # class ("whs-ec_…", "wh-sk_…", "whs.ec …", form-encoded "Bearer+…").
  # The entropy rule dies on any ≥16-char union-alphabet run: markerless
  # base32/hex/base64url material. Bearer keeps its own dot-bearing
  # material class (JWT separators).
  # A defp, NOT a module attribute: an attribute's value is injected into
  # every consuming function body at compile time, and a %Regex{} carries
  # the compiled re_pattern, a reference on OTP 28, which Elixir < 1.19
  # cannot escape ("cannot inject attribute ... cannot escape
  # #Reference"). The window floor is 1.20, so that combination is
  # out-of-window today; the defp keeps the escape class dead if the
  # floor ever drops below 1.19.
  defp redaction_patterns do
    [
      ~r/w[\s._+\-]{0,3}h[\s._+\-]{0,3}(?:s[\s._+\-]{0,3}(?:e[\s._+\-]{0,3}c|k)|p[\s._+\-]{0,3}k)[\s._+\-]{0,3}[A-Za-z0-9+\/%=_\-]+/i,
      ~r/Bearer[\s._+\-]{0,3}[A-Za-z0-9._\-%]+/i,
      ~r/[A-Za-z0-9+\/=%_\-]{16,}/
    ]
  end

  @snippet_max 2_048
  # The longest marker has five letters and five separators of up to three
  # bytes. Allow it and 16 credential bytes to be JSON Unicode escapes (six
  # bytes each), with each escape byte double-percent encoded (five bytes).
  @capture_lookahead (5 + 5 * 3 + 16) * 6 * 5
  @binary_placeholder "[binary]"
  @summary_max 120
  # the decode chain runs as a bounded fixpoint: a JSON \u0025 escape can
  # materialize "%" only AFTER the percent layers have run, so one linear
  # pass is not closed under composition; re-decode until stable
  @decode_passes 8

  # the ONLY content-type tokens summarize/1 may ever emit besides "other"
  @content_type_allowlist MapSet.new([
                            "application/json",
                            "application/xml",
                            "text/xml",
                            "text/html",
                            "text/plain",
                            "text/csv",
                            "text/event-stream",
                            "text/javascript",
                            "application/javascript",
                            "application/x-ndjson",
                            "application/x-www-form-urlencoded",
                            "application/octet-stream"
                          ])

  @typedoc "Filters, pagination, and Ash read options for the delivery log."
  @type list_options :: [
          endpoint_id: term(),
          status: [atom()],
          event_type: String.t(),
          event_uuid: String.t(),
          response_status: integer() | Range.t(),
          test: boolean(),
          from: DateTime.t(),
          to: DateTime.t(),
          limit: pos_integer(),
          after: String.t(),
          tenant: term(),
          actor: term(),
          scope: Ash.Scope.t(),
          context: map(),
          tracer: module() | [module()],
          action: atom(),
          authorize?: boolean()
        ]

  @doc """
  Lists delivery rows by filter with keyset pagination (newest first),
  providing the delivery-log view behind endpoint pages and resend UIs.

  Options:

    * `:endpoint_id`: one endpoint's deliveries.
    * `:status`: a list of statuses (e.g. `[:failed_retryable, :dead_letter]`).
    * `:event_type`: one event type's deliveries.
    * `:event_uuid`: one event's deliveries, by the `webhook-id` receivers get.
    * `:response_status`: a status code (`410`) or an inclusive range
      (`500..599`), compared with the delivery's latest recorded response.
      Deliveries without a recorded response do not match.
    * `:test`: `true`/`false` on `test_tracking :on` resources: filter
      the delivery log to (or exclude) test sends.
    * `:from` / `:to`: `DateTime` bounds on `inserted_at` (inclusive).
    * `:limit`: positive requested page size (default 50). Ash caps it at
      the read action's `max_page_size` (default 250).
    * `:after`: the cursor from a previous page's `:next_cursor` (a
      malformed cursor is `{:error, :invalid_cursor}`).
    * `:tenant`: required on multitenant resources (the named
      `{:error, :tenant_required}` pre-flight otherwise).
    * `:actor`, `:scope`, `:context`, and `:tracer`: Ash read context.
    * `:action`: the Ash read action name. Omit it or pass `nil` for the primary read.
    * `:authorize?`: an override of the Ash domain's default.

  Invalid read options return `{:error, %Spark.Options.ValidationError{}}`.
  Unknown actions or actions of the wrong kind return Ash errors.

  The resource needs `inserted_at` (add `timestamps()`). The primary key
  breaks ties between rows with the same timestamp.

  Returns `{:ok, %{records: [row], next_cursor: binary | nil}}`.
  The read action must enable keyset pagination. A full page's cursor comes
  from its last returned row. Pass it unchanged as `:after` with the same query.
  A policy refusal returns the Ash forbidden error.
  """
  @spec list(module(), list_options()) ::
          {:ok, %{records: [struct()], next_cursor: binary() | nil}} | {:error, term()}
  def list(deliv_mod, opts \\ []) do
    with {:ok, opts} <- AshHooks.Phase.validate_read_options(opts),
         {:ok, tenant} <- AshHooks.Phase.read_tenant(deliv_mod, opts),
         {:ok, statuses} <- response_statuses(opts[:response_status]),
         :ok <- require_list_columns(deliv_mod) do
      deliv_mod
      |> Ash.Query.new()
      |> list_filters(opts)
      |> response_status_range(statuses)
      |> Keyset.read_page(opts, :inserted_at, tenant)
    end
  end

  @doc """
  Reads the exact request body stored for one delivery.

  Every attempt of a delivery sends these bytes. `key` is the delivery's
  primary key value, its key map, or an attempt row's `delivery_pk`. The bytes
  come from the delivery row or, with `payload_custody`, from the host's
  store after a check against the saved digest and size.

  The delivery is read through your read action and its policies. Accepts
  `:tenant`, `:actor`, `:scope`, `:context`, `:tracer`, `:action`, and
  `:authorize?` as `list/2` does. The body can hold customer data, so authorize
  this read for the people who may see it.

  Errors:

    * `{:error, :not_found}`: no delivery with that key is readable. A
      missing delivery, a row your policies filter out, and another tenant's
      delivery give the same answer.
    * `{:error, :primary_key_mismatch}` or `{:error, :invalid_primary_key}`:
      the key does not fit the resource.
    * `{:error, :tenant_required}`: a multitenant resource without a tenant.
    * `{:error, :payload_custody_missing}`, `{:error, :payload_custody_mismatch}`,
      or `{:error, :payload_custody_unavailable}`: the host's store did not
      return the saved bytes.
    * The Ash forbidden error when a policy refuses the read or a field policy
      hides the body.

  <!-- not-run: This call requires a host delivery resource with a stored delivery. -->

      {:ok, body} =
        AshHooks.Delivery.fetch_payload(MyApp.OutboundDelivery, delivery.id, actor: current_user)
  """
  @spec fetch_payload(module(), term(), keyword()) :: {:ok, binary()} | {:error, term()}
  def fetch_payload(deliv_mod, key, opts \\ []) do
    with {:ok, opts} <- Phase.validate_read_options(opts),
         {:ok, tenant} <- Phase.read_tenant(deliv_mod, opts),
         {:ok, key} <- PrimaryKey.decode(deliv_mod, encoded_key(deliv_mod, key)),
         fields = Storage.fields(deliv_mod, :delivery),
         query = deliv_mod |> Ash.Query.do_filter(key) |> Ash.Query.ensure_selected(fields),
         {:ok, rows} <- Phase.read(query, tenant, opts) do
      stored_payload(rows, fields, tenant)
    end
  end

  defp encoded_key(_deliv_mod, key) when is_map(key) and not is_struct(key),
    do: Map.new(key, fn {name, value} -> {to_string(name), value} end)

  defp encoded_key(deliv_mod, key) do
    case ResourceInfo.primary_key(deliv_mod) do
      [name] -> %{to_string(name) => key}
      _composite -> %{}
    end
  end

  defp stored_payload([], _fields, _tenant), do: {:error, :not_found}

  defp stored_payload([row], fields, tenant) do
    if Enum.any?(fields, &is_struct(Map.fetch!(row, &1), Ash.ForbiddenField)),
      do: {:error, Forbidden.exception([])},
      else: Storage.fetch(row, :delivery, tenant)
  end

  @doc false
  def require_list_columns(deliv_mod) do
    if ResourceInfo.attribute(deliv_mod, :inserted_at) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           inspect(deliv_mod) <>
             " has no :inserted_at; add `timestamps()` to its attributes " <>
             "(and the columns to its migration) to use the list queries"
       )}
    end
  end

  defp list_filters(query, opts) do
    query
    |> optional_list_eq(:endpoint_id, opts[:endpoint_id])
    |> optional_list_eq(:event_type, opts[:event_type])
    |> optional_list_eq(:event_uuid, opts[:event_uuid])
    |> optional_list_in(:status, opts[:status])
    |> optional_list_eq(:test, opts[:test])
    |> list_time_range(opts[:from], opts[:to])
  end

  defp response_statuses(nil), do: {:ok, nil}
  defp response_statuses(status) when is_integer(status), do: {:ok, {status, status}}
  defp response_statuses(first..last//_step), do: {:ok, {min(first, last), max(first, last)}}

  defp response_statuses(value) do
    {:error,
     ValidationError.exception(
       key: :response_status,
       value: value,
       message: "expected a status code or a range of status codes"
     )}
  end

  defp response_status_range(query, nil), do: query

  defp response_status_range(query, {first, last}),
    do: Ash.Query.filter(query, response_status >= ^first and response_status <= ^last)

  defp optional_list_eq(query, _field, nil), do: query

  defp optional_list_eq(query, field, value) do
    require Ash.Expr
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref == ^value)
    Ash.Query.filter(query, ^expression)
  end

  defp optional_list_in(query, _field, nil), do: query

  defp optional_list_in(query, field, values) when is_list(values) do
    require Ash.Expr
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref in ^values)
    Ash.Query.filter(query, ^expression)
  end

  defp list_time_range(query, nil, nil), do: query

  defp list_time_range(query, from, to) do
    require Ash.Expr
    time = Ash.Expr.ref(:inserted_at)

    lower = if from, do: Ash.Expr.expr(^time >= ^from)
    upper = if to, do: Ash.Expr.expr(^time <= ^to)

    expression =
      case {lower, upper} do
        {one, nil} -> one
        {nil, one} -> one
        {lower, upper} -> Ash.Expr.expr(^lower and ^upper)
      end

    if expression, do: Ash.Query.filter(query, ^expression), else: query
  end

  @cutoff_options Spark.Options.new!(older_than: [type: {:struct, DateTime}, required: true])

  @doc """
  Retention hook: deletes TERMINAL delivery rows (`:succeeded`,
  `:dead_letter`) older than `older_than`, by the resource's
  `inserted_at` (add Ash `timestamps()` to the resource and its
  migration). Non-terminal rows are never deleted. Returns
  `{:ok, deleted_count}`, or `{:error, error}` when the resource lacks
  `inserted_at`, following the same error contract as `AshHooks.Ingress.prune/2`.

  `:tenant` scopes the sweep (required on multitenant resources; a
  tenant-less global sweep over them is the named
  `{:error, :tenant_required}` before any data access).
  `:batch_size` defaults to 500 and accepts integers from 1 through 5,000;
  invalid values return `{:error, :invalid_batch_size}`.

  With `:attempts` (an `AshHooks.OutboundAttempt` resource), each batch deletes
  deliveries and their history in one transaction. A history-deletion error is
  returned and rolls back the batch, retaining both the delivery and its history.
  Both resources must support transactions; otherwise this returns
  `{:error, :transactions_not_supported}` before deleting anything. For SQLite,
  enable `write_transactions?/0` on the repo.
  """
  @spec prune(module(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune(deliv_mod, opts) do
    cutoff_opts = Keyword.take(opts, [:older_than])

    with {:ok, cutoff} <- Spark.Options.validate(cutoff_opts, @cutoff_options),
         older_than = DateTime.truncate(cutoff[:older_than], :microsecond),
         {:ok, tenant} <-
           Tenancy.resolve(Enum.reject([deliv_mod, opts[:attempts]], &is_nil/1), opts[:tenant]) do
      cond do
        is_nil(ResourceInfo.action(deliv_mod, :prune)) ->
          # prune_action :none (the append-only opt-out): the hook must
          # fail LOUD, never reach for an action the consumer chose not
          # to carry
          {:error,
           UnknownError.exception(
             error:
               inspect(deliv_mod) <>
                 " does not carry the destroy :prune action (prune_action :none); " <>
                 "deletion is the consumer's own surface on an append-only ledger"
           )}

        ResourceInfo.attribute(deliv_mod, :inserted_at) ->
          prune!(deliv_mod, older_than, tenant, Keyword.get(opts, :batch_size, 500), opts)

        true ->
          {:error,
           UnknownError.exception(
             error:
               inspect(deliv_mod) <>
                 " has no :inserted_at; add `timestamps()` to its attributes " <>
                 "(and the columns to its migration) to use the retention hooks"
           )}
      end
    end
  end

  defp prune!(deliv_mod, older_than, tenant, batch_size, opts)
       when is_integer(batch_size) and batch_size > 0 and batch_size <= 5_000 do
    prune_batch(deliv_mod, older_than, tenant, batch_size, 0, opts)
  end

  defp prune!(_deliv_mod, _older_than, _tenant, _batch_size, _opts),
    do: {:error, :invalid_batch_size}

  defp prune_batch(deliv_mod, older_than, tenant, batch_size, total, opts) do
    require Ash.Query

    result = prune_delivery_batch(deliv_mod, older_than, tenant, batch_size, opts[:attempts])

    case result do
      {:ok, rows} when length(rows) < batch_size ->
        {:ok, total + length(rows)}

      {:ok, rows} ->
        prune_batch(deliv_mod, older_than, tenant, batch_size, total + length(rows), opts)

      {:error, _} = error ->
        error
    end
  end

  defp prune_delivery_batch(deliv_mod, older_than, tenant, batch_size, attempts_mod) do
    query =
      deliv_mod
      |> Ash.Query.filter(status in [:succeeded, :dead_letter] and inserted_at < ^older_than)
      |> Ash.Query.limit(batch_size)

    operation = fn ->
      Storage.prune(query, :delivery, tenant, &prune_history(attempts_mod, &1, tenant))
    end

    if attempts_mod do
      prune_transaction([deliv_mod, attempts_mod], operation, tenant)
    else
      AshHooks.Phase.run(deliv_mod, tenant, operation)
    end
  end

  defp prune_history(attempts_mod, rows, tenant) do
    case prune_attempt_history(attempts_mod, rows, tenant) do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{} = failure -> bulk_failure(failure)
    end
  end

  defp prune_transaction(resources, operation, tenant) do
    if Enum.all?(resources, &Ash.DataLayer.can?(:transact, &1)) do
      AshHooks.Phase.run(resources, tenant, operation)
    else
      {:error, :transactions_not_supported}
    end
  end

  defp prune_attempt_history(nil, _rows, _tenant), do: %Ash.BulkResult{status: :success}
  defp prune_attempt_history(_attempts_mod, [], _tenant), do: %Ash.BulkResult{status: :success}

  defp prune_attempt_history(attempts_mod, rows, tenant) do
    keys = Enum.map(rows, &PrimaryKey.encode(&1))

    AshHooks.Phase.bulk(
      attempts_mod
      |> Ash.Query.filter(delivery_pk in ^keys),
      tenant,
      &Ash.bulk_destroy(&1, :prune, %{},
        authorize?: false,
        return_records?: false,
        return_errors?: true,
        strategy: [:atomic],
        tenant: tenant
      )
    )
  end

  @retry_options Spark.Options.new!(
                   retryable_statuses: [type: {:custom, __MODULE__, :validate_status_list, []}]
                 )

  @doc """
  Drives one delivery from the worker's JSON-safe args. Current jobs carry
  `delivery_pk`, `delivery_resource`, `endpoint_resource`, `endpoint_id`,
  `event_uuid`, `dispatch_source`, `dispatch_route`, and an optional `tenant`.
  String keys are Oban's JSON round-trip shape; atom keys are tolerated.
  Legacy jobs carrying only `endpoint_id` and `event_uuid` remain readable.
  The tenant arg is the enqueue seam's serialized row tenant
  (the worker applies `tenant_from_attribute` to the stored attribute);
  `run/2` re-parses it through the resource's tenancy pipeline by passing
  it as the tenant on every data call; a worker restart or replica
  handoff recovers full tenant context from args alone.

  Returns `:ok` (terminal or attempted-to-terminal), `{:snooze, seconds}`
  (retry later), `{:cancel, :delivery_missing}` when no row is visible,
  `{:cancel, :invalid_delivery_identity}` for invalid or absent identity,
  or `{:error, term}` for a retryable failure. A hidden row is indistinguishable
  from an absent row and emits `[:ash_hooks, :delivery, :missing]`.
  A tenant-less trigger against
  multitenant resources is `{:error, :tenant_required}` before any data
  access. A trigger whose resource, source, route, or complete primary key does
  not match the fetched row fails explicitly.

  An enclosing transaction on the delivery resource returns
  `{:error, :inside_transaction}` before starting a process or accessing the
  database. Enqueue a job for execution after the host transaction commits.

  Required config keys are `:deliveries` and `:endpoints`. Byte slots need
  `:secret_resolver` here or on the endpoint resource; custody slots read the
  endpoint's custodian and kind markers. `:attempt_timeout` defaults to 25,000 ms and
  `:finalization_allowance` to 5,000 ms. Retry defaults are 10 attempts,
  2-second base backoff, 3,600-second maximum backoff, and an 86,400-second
  `Retry-After` cap. Omitted or `nil` retry options use these defaults.
  `:http`, `:http_opts`, `:tenant_aware_secrets`,
  `:snippet_capture`, `:snippet_redactor`, `:transport`, `:destination_policy`
  (`{module, function}` or a 2-arity fn, as described in `AshHooks.DestinationPolicy`), and
  `:now` customize delivery. `:transport` accepts `{module, function}` or a
  two-argument function receiving the endpoint and tenant. Return an
  `AshHooks.Transport` module or `nil` for the HTTP adapter.

  Optional `:retryable_statuses` replaces the retry set with a list of HTTP
  status integers/ranges. `nil` preserves the default; `[]` retries no ordinary
  HTTP failures. 2xx success, redirect refusal, and 410 disablement remain fixed.
  Invalid sets return `{:error, %Spark.Options.ValidationError{}}` before any claim.

  `:delivery_headers` is a map/list, `{module, function}`, or three-argument
  function `(delivery, endpoint, tenant) -> headers`. Package signature,
  content-type, and framing headers are reserved case-insensitively. Invalid
  headers or callback failure retry without sending.

  `:certificate_pin` is a pin or `(endpoint, tenant)` resolver (`{module,
  function}` or function). It overrides `http_opts[:certificate_pin]`, including
  a `nil` result. Pins require `AshHooks.Http.Bounded` and HTTPS; resolver/config
  failures and mismatches are non-retryable. See `AshHooks.Http.Bounded` for pin
  formats. No configuration is cached in process-local state.

  Set `:max_attempts` here to configure the delivery row's ceiling. The worker
  macro calls this option `:delivery_max_attempts`; its own `:max_attempts`
  configures Oban's job attempts. Other retry option names are the same.
  """
  @spec run(map(), keyword()) ::
          :ok | {:snooze, pos_integer()} | {:cancel, term()} | {:error, term()}
  def run(args, config) when is_map(args) do
    with {:ok, _} <-
           Spark.Options.validate(
             Keyword.take(config, [:retryable_statuses]),
             @retry_options
           ),
         :ok <- AshHooks.Phase.outside_transaction(config[:deliveries]) do
      run_configured(args, config)
    end
  end

  @doc false
  def validate_status_list(nil), do: {:ok, nil}

  def validate_status_list(statuses) when is_list(statuses) do
    if Enum.all?(statuses, &valid_retry_status?/1),
      do: {:ok, statuses},
      else: validate_status_list(:invalid)
  end

  def validate_status_list(_), do: {:error, "expected a list of HTTP statuses or ranges"}

  defp valid_retry_status?(code) when is_integer(code), do: code in 100..599

  defp valid_retry_status?(%Range{first: first, last: last}),
    do: first in 100..599 and last in 100..599

  defp valid_retry_status?(_), do: false

  defp run_configured(args, config) do
    config =
      Enum.reduce(
        [
          max_attempts: 10,
          base_backoff_seconds: 2,
          max_backoff_seconds: 3600,
          retry_after_cap_seconds: 86_400
        ],
        config,
        fn {key, default}, normalized ->
          Keyword.update(normalized, key, default, fn
            nil -> default
            value -> value
          end)
        end
      )

    timeout = config[:attempt_timeout] || 25_000
    allowance = config[:finalization_allowance] || 5_000
    started = System.monotonic_time(:millisecond)
    attempt_deadline = started + timeout
    final_deadline = attempt_deadline + allowance

    context =
      Ash.ProcessHelpers.get_context_for_transfer(tracer: Application.get_env(:ash, :tracer))

    binding =
      RepoBinding.capture_child(
        [config[:deliveries], config[:endpoints], config[:attempts]],
        config[:repo_binding]
      )

    reply = Process.alias([])

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          with :ok <- RepoBinding.install_child(binding) do
            Ash.ProcessHelpers.transfer_context(context)

            config =
              Keyword.merge(config,
                claim_reply: reply,
                driver_deadline: DateTime.add(now(config), timeout + allowance, :millisecond)
              )

            execute(args, config)
          end

        send(reply, {reply, :result, result})
      end)

    case await_worker(reply, pid, monitor, attempt_deadline, final_deadline) do
      {:result, result} ->
        result

      {:down, reason, nil} ->
        {:error, {:driver_crash, AshHooks.Telemetry.classify_token(reason)}}

      {:down, _reason, {row, tenant}} ->
        finalize_driver_failure(row, "driver_crash", config, tenant, final_deadline)

      {:attempt_timeout, {row, tenant}} ->
        finalize_driver_failure(row, "attempt_timeout", config, tenant, final_deadline)

      {timeout, _claimed} ->
        {:error, timeout}
    end
  end

  defp execute(args, config) do
    config = resolve_http_opts(config)

    with {:ok, tenant} <-
           Tenancy.resolve(
             Enum.reject([config[:deliveries], config[:endpoints], config[:attempts]], &is_nil/1),
             value(args, :tenant)
           ),
         {:ok, row} <- fetch_row_result(config[:deliveries], args, tenant),
         {:ok, row} <- validate_or_bind_execution(row, args, config, tenant) do
      drive_row(row, config, tenant)
    end
  end

  defp resolve_http_opts(config) do
    case config[:http_opts] do
      {module, function, args}
      when is_atom(module) and is_atom(function) and is_list(args) ->
        Keyword.put(config, :http_opts, apply(module, function, args))

      _literal_or_nil ->
        config
    end
  end

  defp await_worker(reply, pid, monitor, deadline, final_deadline) do
    case receive_worker(reply, monitor, deadline, nil, :attempt_timeout) do
      {:attempt_timeout, claimed} ->
        Process.exit(pid, :kill)
        timeout = await_termination(monitor, final_deadline)
        close_worker(reply, monitor)

        # The worker's replies precede its DOWN. Drain any that arrived even
        # if the cleanup deadline expired before the monitor signaled.
        receive_worker(reply, monitor, System.monotonic_time(:millisecond), claimed, timeout)

      outcome ->
        close_worker(reply, monitor)
        outcome
    end
  end

  defp close_worker(reply, monitor) do
    Process.unalias(reply)
    Process.demonitor(monitor, [:flush])
  end

  defp receive_worker(reply, monitor, deadline, claimed, timeout) do
    receive do
      {^reply, :claimed, row, tenant} ->
        receive_worker(reply, monitor, deadline, {row, tenant}, timeout)

      {^reply, :result, result} ->
        {:result, result}

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:down, reason, claimed}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {timeout, claimed}
    end
  end

  defp await_termination(monitor, deadline) do
    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :attempt_timeout
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :finalization_timeout
    end
  end

  defp finalize_driver_failure(row, reason, config, tenant, deadline) do
    context =
      Ash.ProcessHelpers.get_context_for_transfer(tracer: Application.get_env(:ash, :tracer))

    binding =
      RepoBinding.capture_child(
        [config[:deliveries], config[:endpoints], config[:attempts]],
        config[:repo_binding]
      )

    reply = Process.alias([:reply])

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          with :ok <- RepoBinding.install_child(binding) do
            Ash.ProcessHelpers.transfer_context(context)
            retry(row, reason, config, tenant, nil)
          end

        send(reply, {reply, :result, result})
      end)

    case await_worker(reply, pid, monitor, deadline, deadline) do
      {:result, result} ->
        result

      {:down, crash_reason, _claimed} ->
        {:error, {:finalization_crash, AshHooks.Telemetry.classify_token(crash_reason)}}

      {_timeout, _claimed} ->
        {:error, :finalization_timeout}
    end
  end

  defp drive_row(row, config, tenant) do
    case row.status do
      status when status in [:succeeded, :dead_letter] -> :ok
      :disable_pending -> complete_disable(row, config, tenant)
      :failed_retryable -> maybe_wait(row, config, tenant)
      :sending -> maybe_reclaim_sending(row, config, tenant)
      _attemptable -> attempt(row, config, tenant)
    end
  end

  defp maybe_reclaim_sending(row, config, tenant) do
    now = now(config)

    if row.send_lease_expires_at && DateTime.compare(row.send_lease_expires_at, now) == :gt do
      {:snooze, clamp_snooze(DateTime.diff(row.send_lease_expires_at, now, :second))}
    else
      attempt(row, config, tenant)
    end
  end

  # Row security can hide an existing row. Cancel visibly instead of treating
  # an unreadable identity as completed work; storage errors remain retryable.
  defp fetch_row_result(deliv_mod, args, tenant) do
    case fetch_row(deliv_mod, args, tenant) do
      {:ok, row} ->
        {:ok, row}

      :missing ->
        identity =
          Map.new([:endpoint_id, :event_uuid, :delivery_pk], &{&1, value(args, &1)})
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.put(:tenant, tenant)

        :telemetry.execute([:ash_hooks, :delivery, :missing], %{}, identity)
        {:cancel, :delivery_missing}

      {:error, reason} ->
        {:error, reason}

      {:cancel, reason} ->
        {:cancel, reason}
    end
  end

  # the tenant rides args in its JSON round-trip shape (string/integer,
  # never stringified: Ash.ToTenant accepts those verbatim, and the
  # resource's parse_attribute is applied by Ash itself)
  defp value(args, name) do
    Map.get(args, Atom.to_string(name)) || Map.get(args, name)
  end

  defp fetch_row(deliv_mod, args, tenant) do
    case delivery_query(deliv_mod, args) do
      {:ok, query} ->
        AshHooks.Phase.run(query, tenant, &Ash.read_one(&1, authorize?: false, tenant: tenant))
        |> case do
          {:ok, nil} -> :missing
          {:ok, row} -> {:ok, row}
          {:error, reason} -> {:error, reason}
        end

      {:cancel, reason} ->
        {:cancel, reason}
    end
  end

  defp delivery_query(deliv_mod, args) do
    case value(args, :delivery_pk) do
      nil -> legacy_delivery_query(deliv_mod, args)
      encoded -> primary_key_delivery_query(deliv_mod, encoded)
    end
  end

  defp primary_key_delivery_query(deliv_mod, encoded) do
    case PrimaryKey.decode(deliv_mod, encoded) do
      {:ok, key} -> {:ok, Ash.Query.do_filter(deliv_mod, key)}
      {:error, _reason} -> {:cancel, :invalid_delivery_identity}
    end
  end

  defp legacy_delivery_query(deliv_mod, args) do
    attribute = ResourceInfo.attribute(deliv_mod, :endpoint_id)

    with {endpoint_id, event_uuid} when is_binary(endpoint_id) and is_binary(event_uuid) <-
           {value(args, :endpoint_id), value(args, :event_uuid)},
         true <- byte_size(event_uuid) > 0,
         {:ok, endpoint_id} <-
           Ash.Type.cast_input(attribute.type, endpoint_id, attribute.constraints),
         {:ok, endpoint_id} <-
           Ash.Type.apply_constraints(attribute.type, endpoint_id, attribute.constraints) do
      {:ok,
       Ash.Query.filter(deliv_mod, endpoint_id == ^endpoint_id and event_uuid == ^event_uuid)}
    else
      _invalid -> {:cancel, :invalid_delivery_identity}
    end
  end

  defp validate_or_bind_execution(row, args, config, tenant) do
    with :ok <- validate_resource_arg(args, :delivery_resource, config[:deliveries]),
         :ok <- validate_resource_arg(args, :endpoint_resource, config[:endpoints]),
         :ok <- validate_expected(value(args, :dispatch_source), row.dispatch_source, :source),
         :ok <- validate_expected(value(args, :dispatch_route), row.dispatch_route, :route),
         :ok <- validate_config_route(row, config),
         {:ok, row} <- bind_direct_source(row, config, tenant),
         true <- OutboundBinding.endpoint_resource?(row.dispatch_source, config[:endpoints]) do
      {:ok, row}
    else
      false -> {:error, :endpoint_resource_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp validate_resource_arg(args, key, expected) do
    expected = Atom.to_string(expected)

    case value(args, key) do
      nil -> :ok
      ^expected -> :ok
      _ -> {:error, :worker_resource_mismatch}
    end
  end

  defp validate_expected(nil, _stored, _kind), do: :ok
  defp validate_expected(value, value, _kind), do: :ok
  defp validate_expected(_value, _stored, :source), do: {:error, :dispatch_source_conflict}
  defp validate_expected(_value, _stored, :route), do: {:error, :dispatch_route_conflict}

  defp validate_config_route(row, config) do
    case config[:dispatch_route] do
      nil -> :ok
      route when route == row.dispatch_route -> :ok
      _ -> {:error, :dispatch_route_conflict}
    end
  end

  defp bind_direct_source(%{dispatch_source: source} = row, config, tenant)
       when source == "v1:direct:unbound" do
    bound = OutboundBinding.direct_source(config[:deliveries], config[:endpoints])

    result =
      AshHooks.Phase.bulk(
        config[:deliveries]
        |> Ash.Query.do_filter(PrimaryKey.filter(row))
        |> Ash.Query.filter(dispatch_source == ^OutboundBinding.direct_unbound_source()),
        tenant,
        &Ash.bulk_update(&1, :bind_dispatch_source, %{dispatch_source: bound},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: [updated]} -> {:ok, updated}
      %Ash.BulkResult{status: :success, records: []} -> {:error, :dispatch_source_conflict}
      %Ash.BulkResult{} = result -> bulk_failure(result)
    end
  end

  defp bind_direct_source(row, _config, _tenant), do: {:ok, row}

  @rate_options Spark.Options.new!(per_second: [type: :pos_integer])

  @doc """
  Re-arms matching terminal delivery rows through `resend/2`.

  Filters: `:endpoint_id`, `:event_type`, required `:status` list, and
  `:from` / `:to` DateTime bounds on `inserted_at`. The resource needs that
  timestamp attribute.

  Options: required `:endpoints` and `:requested_by`, plus `:enqueue`,
  `:tenant`, `:now`, `:dry_run`, `:limit` (default 100, maximum 1,000), and
  `:per_second` (default 50). Dry run counts the selected batch after applying
  `:limit`, returning `{:ok, %{count: n}}` without changing rows.

  A mutating call sleeps between second-sized batches to limit re-arming.
  Gone or disabled endpoints are skipped: `{:ok, %{resent: n, skipped: n}}`.
  Repeated calls can select skipped rows again; this API returns no pagination
  cursor.
  """
  @spec replay(module(), keyword()) ::
          {:ok, %{resent: non_neg_integer(), skipped: non_neg_integer()}}
          | {:ok, %{count: non_neg_integer()}}
          | {:error, term()}
  def replay(deliv_mod, opts \\ []) do
    with {:ok, _rate} <- Spark.Options.validate(Keyword.take(opts, [:per_second]), @rate_options),
         {:ok, requested_by} <- validate_requested_by(opts[:requested_by]),
         :ok <- require_resend_tracking(deliv_mod),
         {:ok, endpoints} <- require_endpoint_module(opts[:endpoints]),
         {:ok, tenant} <- Tenancy.resolve([deliv_mod, endpoints], opts[:tenant]),
         {:ok, candidates} <- replay_candidates(deliv_mod, opts, tenant) do
      if opts[:dry_run] do
        {:ok, %{count: length(candidates)}}
      else
        replay_rows(candidates, requested_by, opts, endpoints, tenant)
      end
    end
  end

  defp replay_candidates(deliv_mod, opts, tenant) do
    statuses = opts[:status]
    limit = replay_limit(opts[:limit])

    if is_nil(limit) do
      {:error, :invalid_limit}
    else
      replay_candidates_query(deliv_mod, statuses, limit, opts, tenant)
    end
  end

  defp replay_candidates_query(deliv_mod, statuses, limit, opts, tenant) do
    if is_list(statuses) and statuses != [] do
      if ResourceInfo.attribute(deliv_mod, :inserted_at) do
        query =
          deliv_mod
          |> Ash.Query.filter(status in ^statuses)
          |> replay_optional_filters(opts)
          |> Ash.Query.sort(inserted_at: :asc)
          |> Ash.Query.limit(limit)

        AshHooks.Phase.run(query, tenant, &Ash.read(&1, authorize?: false, tenant: tenant))
      else
        {:error,
         UnknownError.exception(
           error:
             inspect(deliv_mod) <>
               " has no :inserted_at; add `timestamps()` to its attributes " <>
               "(and the columns to its migration) to use replay"
         )}
      end
    else
      {:error, :status_filter_required}
    end
  end

  defp replay_optional_filters(query, opts) do
    query
    |> replay_eq(:endpoint_id, opts[:endpoint_id])
    |> replay_eq(:event_type, opts[:event_type])
    |> replay_time_range(opts[:from], opts[:to])
  end

  defp replay_eq(query, _field, nil), do: query

  defp replay_eq(query, field, value) do
    require Ash.Expr
    ref = Ash.Expr.ref(field)
    expression = Ash.Expr.expr(^ref == ^value)
    Ash.Query.filter(query, ^expression)
  end

  defp replay_time_range(query, nil, nil), do: query

  defp replay_time_range(query, from, to) do
    require Ash.Expr
    time = Ash.Expr.ref(:inserted_at)

    lower = if from, do: Ash.Expr.expr(^time >= ^from)
    upper = if to, do: Ash.Expr.expr(^time <= ^to)

    expression =
      case {lower, upper} do
        {one, nil} -> one
        {nil, one} -> one
        {lower, upper} -> Ash.Expr.expr(^lower and ^upper)
      end

    Ash.Query.filter(query, ^expression)
  end

  defp replay_limit(nil), do: 100

  defp replay_limit(n) when is_integer(n) and n in 1..1_000, do: n

  defp replay_limit(_invalid), do: nil

  defp replay_rows([], _requested_by, _opts, _endpoints, _tenant),
    do: {:ok, %{resent: 0, skipped: 0}}

  defp replay_rows(candidates, requested_by, opts, endpoints, tenant) do
    per_second = opts[:per_second] || 50

    candidates
    |> Enum.chunk_every(per_second)
    |> Enum.with_index()
    |> Enum.reduce({0, 0}, fn {batch, index}, counts ->
      # the rate limit: one second between second-sized batches
      if index > 0, do: Process.sleep(1_000)
      merge_counts(counts, replay_batch(batch, requested_by, opts, endpoints, tenant))
    end)
    |> then(fn {resent, skipped} -> {:ok, %{resent: resent, skipped: skipped}} end)
  end

  defp merge_counts({r1, s1}, {r2, s2}), do: {r1 + r2, s1 + s2}

  # a row is skipped when its endpoint is not live OR its re-arm lost a
  # race (a concurrent writer moved the row); both are counted, never
  # fatal to the sweep
  defp replay_batch(batch, requested_by, opts, endpoints, tenant) do
    Enum.reduce(batch, {0, 0}, fn row, counts ->
      cond do
        live_endpoint(endpoints, row.endpoint_id, tenant) != :ok ->
          merge_counts(counts, {0, 1})

        match?({:ok, _}, rearm_row(row, requested_by, opts, tenant)) ->
          merge_counts(counts, {1, 0})

        true ->
          merge_counts(counts, {0, 1})
      end
    end)
  end

  @doc """
  Sends a declaration's test message synchronously to one endpoint.

  Pass `:declaration` as `{emitter, name}`. The declaration's typed example
  supplies data unless you pass a typed `:data` override. The endpoint pin
  selects the version and the message uses the standard body and headers.
  Use an endpoint reserved for tests. Receivers treat every verified message
  as real.

  The endpoint must be live. This call refuses an enclosing transaction
  and drives one delivery attempt before returning its status and row.
  Driver options include `:secret_resolver`, `:tenant`, `:http` and
  `:destination_policy`.
  """
  @spec test_send(struct(), keyword()) ::
          {:ok, %{status: atom(), delivery: struct()}} | {:error, term()}
  def test_send(%endpoints{} = endpoint, opts \\ []) do
    with {:ok, {emitter, name}} <- test_source(opts),
         {:ok, entity} <- test_declaration(emitter, name, endpoints),
         :ok <- Phase.outside_transaction(entity.deliveries),
         {:ok, tenant} <-
           Tenancy.resolve(
             Enum.reject([entity.deliveries, endpoints, opts[:attempts]], &is_nil/1),
             opts[:tenant]
           ),
         {:match, endpoint} <-
           Dispatcher.resolve_endpoint(endpoints, PrimaryKey.scalar!(endpoint), tenant),
         {:ok, message} <-
           catalog_test_message(emitter, entity, endpoint, nil, tenant, opts),
         binding = %{
           source: OutboundBinding.source(emitter, name, endpoints),
           route: OutboundBinding.unbound_route()
         },
         mode = opts[:signing_mode] || Dispatcher.signing_mode(nil, entity),
         {:ok, row} <-
           create_test_row(entity.deliveries, endpoint, message, mode, tenant, binding) do
      :telemetry.execute(
        [:ash_hooks, :delivery, :test],
        %{},
        %{endpoint_id: row.endpoint_id, type: message.type}
      )

      drive_test_row(row, opts, endpoints, tenant)
    else
      :skip -> {:error, :endpoint_not_live}
      {:error, _reason} = error -> error
    end
  end

  defp test_source(opts) do
    case opts[:declaration] do
      {emitter, name} when is_atom(emitter) and is_atom(name) -> {:ok, {emitter, name}}
      _invalid -> {:error, :declaration_required}
    end
  end

  @doc """
  Persists a pending test delivery for an outbound declaration.

  Pass a typed `:data` override or use the declared example.
  Pass `:subscription` to use its pins and signing mode after an authorized
  primary read under the caller's `:actor` or `:scope`. Without it, the
  endpoint pin and declaration signing mode apply. The resource must
  enable `test_tracking :on`.

  Supply a recoverable `:enqueue` route, with `:enqueue_key` for an anonymous
  callback. A generated Oban worker joins the delivery transaction if it
  shares the repository instance. Otherwise normal per-tenant reconciliation
  recovers the row. This call performs no HTTP.
  """
  @spec enqueue_test(struct(), {module(), atom()}, keyword()) ::
          {:ok, struct()} | {:error, term()}
  def enqueue_test(%endpoints{} = endpoint, {emitter, name}, opts) do
    with {:ok, entity} <- test_declaration(emitter, name, endpoints),
         :ok <- test_tracking(entity.deliveries),
         {:ok, tenant} <- Phase.read_tenant(entity.deliveries, opts),
         {:ok, tenant} <-
           Tenancy.resolve([endpoints, entity.subscriptions, entity.deliveries], tenant),
         {:ok, route} <- test_route(opts),
         {:match, endpoint} <-
           Dispatcher.resolve_endpoint(endpoints, PrimaryKey.scalar!(endpoint), tenant),
         {:ok, subscription} <- test_subscription(opts, entity, endpoint, tenant),
         {:ok, event} <-
           catalog_test_message(emitter, entity, endpoint, subscription, tenant, opts) do
      binding = %{source: OutboundBinding.source(emitter, name, endpoints), route: route}
      mode = Dispatcher.signing_mode(subscription, entity)
      enqueue_test_row(entity.deliveries, endpoint, event, mode, binding, tenant, opts[:enqueue])
    else
      :skip -> {:error, :endpoint_not_live}
      {:error, _reason} = error -> error
    end
  end

  defp test_declaration(emitter, name, endpoints) do
    case Info.outbound(emitter, name) do
      %{deliveries: deliveries, subscriptions: subscriptions} = entity
      when is_atom(deliveries) and not is_nil(deliveries) and is_atom(subscriptions) and
             not is_nil(subscriptions) ->
        configured = Extension.get_opt(subscriptions, [:subscription], :endpoint_resource, nil)

        if configured == endpoints, do: {:ok, entity}, else: {:error, :declaration_mismatch}

      _unknown ->
        {:error, :unknown_declaration}
    end
  end

  defp test_tracking(resource) do
    if Extension.get_opt(resource, [:outbound_delivery], :test_tracking, :off) == :on,
      do: :ok,
      else: {:error, :test_tracking_required}
  end

  defp test_route(opts) do
    with {:ok, route} <- OutboundBinding.route(opts[:enqueue], opts) do
      if OutboundBinding.recoverable_route?(route),
        do: {:ok, route},
        else: {:error, :unresolved_route}
    end
  end

  defp test_subscription(opts, entity, endpoint, tenant) do
    case opts[:subscription] do
      nil ->
        {:ok, nil}

      %resource{} = subscription when resource == entity.subscriptions ->
        read_test_subscription(resource, PrimaryKey.scalar!(subscription), endpoint, tenant, opts)

      key when is_binary(key) ->
        read_test_subscription(entity.subscriptions, key, endpoint, tenant, opts)

      _invalid ->
        {:error, :subscription_mismatch}
    end
  end

  defp read_test_subscription(resource, key, endpoint, tenant, opts) do
    read_opts =
      opts
      |> Keyword.take([:actor, :scope, :tracer])
      |> Keyword.merge(authorize?: true, tenant: tenant, context: Phase.context(resource))

    endpoint_id = PrimaryKey.scalar!(endpoint)

    case Phase.run(resource, tenant, fn -> Ash.get(resource, key, read_opts) end) do
      {:ok, %{endpoint_id: ^endpoint_id} = subscription} -> {:ok, subscription}
      {:ok, _other} -> {:error, :subscription_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp catalog_test_message(emitter, entity, endpoint, subscription, tenant, opts) do
    contracts = Payload.contracts(emitter, entity.name)
    occurred_at = Keyword.get_lazy(opts, :occurred_at, &DateTime.utc_now/0)

    metadata =
      if Storage.config(entity.deliveries, :delivery), do: opts[:metadata] || %{}, else: %{}

    with {:ok, base} <- Payload.fetch(contracts, entity.version),
         {:ok, data} <- test_data(base, opts),
         {:ok, event} <-
           Event.new(
             type: entity.name,
             data: data,
             occurred_at: occurred_at,
             version: entity.version,
             metadata: metadata
           ),
         {:ok, message} <- Message.encode(event, contracts, event.version, event.id),
         {rank, version} <- Dispatcher.payload_pin(subscription, endpoint, message, entity),
         :ok <- Dispatcher.validate_pin(rank, version, contracts),
         {:ok, bytes} <- Catalog.render(message, entity, contracts, version, tenant) do
      {:ok, %{message | version: version, payload: bytes}}
    end
  end

  defp test_data(base, opts) do
    cond do
      Keyword.has_key?(opts, :payload) -> {:error, :invalid_payload_data}
      Keyword.has_key?(opts, :data) -> Keyword.fetch(opts, :data)
      true -> Payload.example(base)
    end
  end

  defp enqueue_test_row(deliveries, endpoint, event, mode, binding, tenant, enqueue) do
    persist = fn ->
      persist_test_delivery(deliveries, endpoint, event, mode, binding, tenant, enqueue)
    end

    with {:ok, {row, hint}} <- Phase.run(deliveries, tenant, persist) do
      notify_test_hint(hint)
      {:ok, row}
    end
  end

  defp persist_test_delivery(deliveries, endpoint, event, mode, binding, tenant, enqueue) do
    with {:ok, row} <- create_test_row(deliveries, endpoint, event, mode, tenant, binding),
         {:ok, hint} <- join_test_queue(row, enqueue) do
      {:ok, {row, hint}}
    end
  end

  defp join_test_queue(row, callback) do
    case test_worker(callback) do
      nil ->
        {:ok, nil}

      worker ->
        case worker.enqueue_test_job(row, :transaction) do
          :ok ->
            {:ok, nil}

          :deferred ->
            hint =
              Notification.new(row.__struct__,
                data: row,
                for: [TestNotifier],
                metadata: %{worker: worker}
              )

            {:ok, hint}

          {:error, reason} ->
            Ash.DataLayer.rollback(row.__struct__, reason)
        end
    end
  end

  defp test_worker({module, function}) do
    if function == :enqueue and Code.ensure_loaded?(module) and
         function_exported?(module, :enqueue_test_job, 2),
       do: module
  end

  defp test_worker(callback) when is_function(callback, 2) do
    info = Function.info(callback)
    if info[:type] == :external, do: test_worker({info[:module], info[:name]})
  end

  defp notify_test_hint(nil), do: :ok

  defp notify_test_hint(notification) do
    if Process.get(:ash_started_transaction?) do
      Helpers.queue_notifications([notification])
    else
      Ash.Notifier.notify([notification])
    end
  end

  defp create_test_row(deliveries, endpoint, event, mode, tenant, binding) do
    with {:ok, scope} <- Storage.scope(Storage.config(deliveries, :delivery), event.metadata) do
      persist_test_row(deliveries, endpoint, event, mode, tenant, binding, scope)
    end
  end

  defp persist_test_row(deliveries, endpoint, event, mode, tenant, binding, scope) do
    input =
      %{test: true}
      |> Map.merge(%{
        event_uuid: event.id,
        event_type: event.type,
        endpoint_id: PrimaryKey.scalar!(endpoint),
        subscription_id: nil,
        payload_version: event.version,
        dispatch_source: binding.source,
        dispatch_route: binding.route,
        signing_mode: mode
      })
      |> Map.merge(Storage.input(deliveries, :delivery, event.payload, scope))
      |> Map.drop(if ResourceInfo.attribute(deliveries, :test), do: [], else: [:test])

    AshHooks.Phase.run(
      deliveries,
      tenant,
      &Ash.create(&1.resource, input,
        context: AshHooks.Phase.context(deliveries),
        action: :dispatch,
        authorize?: false,
        tenant: tenant
      )
    )
  end

  defp drive_test_row(row, opts, endpoints, tenant) do
    config =
      opts
      |> Keyword.put(:deliveries, row.__struct__)
      |> Keyword.put(:endpoints, endpoints)
      |> Keyword.put_new(:max_attempts, 1)

    args = %{
      "delivery_pk" => PrimaryKey.encode(row),
      "delivery_resource" => Atom.to_string(row.__struct__),
      "endpoint_resource" => Atom.to_string(endpoints),
      "endpoint_id" => row.endpoint_id,
      "event_uuid" => row.event_uuid,
      "dispatch_source" => row.dispatch_source,
      "dispatch_route" => row.dispatch_route
    }

    args = if tenant, do: Map.put(args, "tenant", tenant), else: args

    case run(args, config) do
      :ok -> final_test_row(row, tenant)
      {:snooze, _delay} -> final_test_row(row, tenant)
      {:cancel, reason} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp final_test_row(row, tenant) do
    final =
      AshHooks.Phase.run(
        row.__struct__,
        tenant,
        &Ash.get!(&1.resource, PrimaryKey.map(row),
          authorize?: false,
          tenant: tenant,
          context: AshHooks.Phase.context(row.__struct__)
        )
      )

    {:ok, %{status: final.status, delivery: final}}
  end

  # ────────────────────────── gating ──────────────────────────

  defp maybe_wait(row, config, tenant) do
    now = now(config)

    if row.next_attempt_at && DateTime.compare(row.next_attempt_at, now) == :gt do
      {:snooze, clamp_snooze(DateTime.diff(row.next_attempt_at, now, :second))}
    else
      attempt(row, config, tenant)
    end
  end

  defp attempt(row, config, tenant) do
    if series_attempts(row) >= config[:max_attempts] do
      terminalize_exhausted(row, config, tenant)
    else
      claim_then_attempt(row, config, tenant)
    end
  end

  # The row's attempt series: monotonic lifetime attempts minus the ladder
  # baseline a resend set. Without resend tracking (no column) the series
  # IS the lifetime count, keeping the pre-2.2 gate unchanged.
  defp series_attempts(row), do: row.attempts - Map.get(row, :resend_baseline, 0)

  @doc """
  Re-arms one TERMINAL delivery row (`:succeeded` / `:dead_letter`) for a
  resend: the row keeps its id and `event_uuid` (a Standard Webhooks
  receiver deduplicates the repeat POST by webhook-id), its lifetime
  `attempts` counter keeps climbing (attempt-history rows stay unique),
  and a fresh retry ladder starts at the current count
  (`resend_baseline`).

  Options:

    * `:endpoints` (required): the endpoint resource, for the live check.
    * `:requested_by` (required, nonempty binary ≤ 255): recorded on the
      row (`last_resend_by`/`last_resend_at`, `resend_count` bumps).
    * `:enqueue`: the same enqueue seam dispatch uses (`{module, function}`
      or a 2-arity fn); `nil` re-arms the row and leaves driving to your
      worker/recovery.
    * `:tenant`: the tenancy pre-flight applies.
    * `:now`: the application clock for `last_resend_at`.

  Only live endpoints resend: gone or disabled endpoints return
  `{:error, :endpoint_not_live}` before any write; a non-terminal row is
  `{:error, :not_resendable}`; a resource without `resend_tracking :on`
  fails with a named error (the columns are its migration). Every resend
  emits `[:ash_hooks, :delivery, :resend]` carrying the ids and
  `requested_by`. Returns `{:ok, %{status: :resent, delivery: row}}`. A
  failed, raising or invalid enqueue leaves the row re-armed and adds
  `enqueue: {:error, reason}`, with `reason` classified as dispatch records
  it in `last_error`: raised messages and thrown terms never reach the caller.
  With an enqueue seam, missing or corrupt payload custody bytes return the row
  to `:dead_letter`.
  """
  @spec resend(struct(), keyword()) ::
          {:ok, %{optional(:enqueue) => {:error, term()}, status: :resent, delivery: struct()}}
          | {:error, term()}
  def resend(row, opts \\ []) do
    resource = row.__struct__

    with {:ok, requested_by} <- validate_requested_by(opts[:requested_by]),
         :ok <- require_resend_tracking(resource),
         {:ok, endpoints} <- require_endpoint_module(opts[:endpoints]),
         {:ok, tenant} <- Tenancy.resolve([resource, endpoints], opts[:tenant]),
         :ok <- resendable(row),
         :ok <- live_endpoint(endpoints, row.endpoint_id, tenant) do
      rearm_row(row, requested_by, opts, tenant)
    end
  end

  defp validate_requested_by(requested_by)
       when is_binary(requested_by) and requested_by != "" and byte_size(requested_by) <= 255,
       do: {:ok, requested_by}

  defp validate_requested_by(_invalid), do: {:error, :requested_by_required}

  defp require_resend_tracking(resource) do
    if ResourceInfo.action(resource, :resend) do
      :ok
    else
      {:error,
       UnknownError.exception(
         error:
           inspect(resource) <>
             " does not carry the resend-tracking columns (resend_tracking :off); " <>
             "declare `resend_tracking :on` under `outbound_delivery` and migrate the " <>
             "four columns to use resend/replay"
       )}
    end
  end

  defp require_endpoint_module(nil),
    do: {:error, UnknownError.exception(error: "resend/replay require the :endpoints resource")}

  defp require_endpoint_module(module) when is_atom(module), do: {:ok, module}

  defp resendable(%{status: status}) when status in [:succeeded, :dead_letter], do: :ok
  defp resendable(_other_status), do: {:error, :not_resendable}

  defp live_endpoint(endpoints, endpoint_id, tenant) do
    case AshHooks.Phase.run(
           endpoints,
           tenant,
           &Ash.get(&1.resource, endpoint_id,
             authorize?: false,
             tenant: tenant,
             context: AshHooks.Phase.context(endpoints)
           )
         ) do
      {:ok, endpoint} ->
        if AshHooks.Endpoint.enabled?(endpoint), do: :ok, else: {:error, :endpoint_not_live}

      {:error, _reason} ->
        {:error, :endpoint_not_live}
    end
  end

  defp rearm_row(row, requested_by, opts, tenant) do
    requested_at = now(opts)

    result =
      AshHooks.Phase.bulk(
        row.__struct__
        |> Ash.Query.do_filter(PrimaryKey.filter(row))
        |> Ash.Query.filter(
          dispatch_source == ^row.dispatch_source and status in [:succeeded, :dead_letter] and
            attempts == ^row.attempts
        ),
        tenant,
        &Ash.bulk_update(
          &1,
          :resend,
          %{
            resend_baseline: row.attempts,
            requested_by: requested_by,
            requested_at: requested_at
          },
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: [updated]} ->
        :telemetry.execute(
          [:ash_hooks, :delivery, :resend],
          %{},
          %{
            endpoint_id: updated.endpoint_id,
            event_uuid: updated.event_uuid,
            requested_by: requested_by
          }
        )

        # a raise/exit/throw is an enqueue failure, never a resend failure;
        # the re-arm is durable and the reason is classified as dispatch's
        case Dispatcher.enqueue_result(opts[:enqueue], updated, tenant) do
          {:dead_letter, settled, reason} ->
            {:ok, %{status: :resent, delivery: settled, enqueue: {:error, reason}}}

          {:error, reason} ->
            {:ok, %{status: :resent, delivery: updated, enqueue: {:error, reason}}}

          _enqueued_or_deferred ->
            {:ok, %{status: :resent, delivery: updated}}
        end

      %Ash.BulkResult{status: :success, records: []} ->
        {:error, :not_resendable}

      %Ash.BulkResult{} = result ->
        bulk_failure(result)
    end
  end

  defp claim_then_attempt(row, config, tenant) do
    case mark_sending(row, config, tenant) do
      {:ok, sending} ->
        if reply = config[:claim_reply],
          do: send(reply, {reply, :claimed, sending, tenant})

        attempt_claimed(sending, config, tenant)

      :contended ->
        {:snooze, 1}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp attempt_claimed(row, config, tenant) do
    case AshHooks.Phase.run(
           config[:endpoints],
           tenant,
           &read_signing_endpoint(&1.resource, row.endpoint_id, tenant, config[:endpoints])
         ) do
      # the single enabled check: the injected status attribute or the
      # consumer-mapped switch; exactly one attribute dead-letters
      {:ok, {endpoint, custody_tenant}} ->
        config = Keyword.put(config, :custody_tenant, custody_tenant)

        if AshHooks.Endpoint.enabled?(endpoint) do
          attempt_enabled(row, endpoint, config, tenant)
        else
          dead_letter(row, "endpoint_disabled", config, tenant)
        end

      # only a GONE endpoint row is terminal; a transient read error must
      # retry, never permanently dead-letter
      {:error, %Ash.Error.Invalid{errors: reasons}} = error ->
        if Enum.all?(reasons, &is_struct(&1, Ash.Error.Query.NotFound)) do
          dead_letter(row, "endpoint_gone", config, tenant)
        else
          {:error, error}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_signing_endpoint(resource, id, tenant, endpoints) do
    with {:ok, endpoint} <-
           Ash.get(resource, id,
             authorize?: false,
             tenant: tenant,
             context: AshHooks.Phase.context(endpoints)
           ),
         {:ok, custody_tenant} <- custody_tenant(endpoint) do
      {:ok, {endpoint, custody_tenant}}
    end
  end

  defp custody_tenant(%resource{} = endpoint) do
    if Extension.get_opt(resource, [:endpoint], :custodian) do
      Custody.canonical_tenant(
        Tenancy.from_row(endpoint),
        resource,
        Custody.tenant_options(resource)
      )
    else
      {:ok, nil}
    end
  end

  defp attempt_enabled(row, endpoint, config, tenant) do
    schemes = AshHooks.Endpoint.destination_schemes(endpoint.__struct__)

    # The default keeps the existing address checks and trusted transport seams.
    if Url.default_schemes() -- schemes == [] or Url.allowed_scheme?(endpoint.url, schemes) do
      attempt_transport(row, endpoint, config, tenant)
    else
      dead_letter(row, "destination_denied", config, tenant)
    end
  end

  defp attempt_transport(row, endpoint, config, tenant) do
    case resolve_transport(endpoint, config, tenant) do
      {:ok, nil} ->
        attempt_gated(row, endpoint, config, tenant)

      {:ok, transport} ->
        # A routed transport owns destination semantics: the packaged
        # send-time gate and the policy seam describe HTTP destinations.
        send(row, endpoint, config, tenant, transport)

      {:error, reason} ->
        retry(row, error_string(reason), config, tenant, nil)
    end
  end

  defp attempt_gated(row, endpoint, config, tenant) do
    # the public destination-policy seam first: a consumer policy decides
    # allow/deny/default per URL ahead of the packaged gate, so an app can
    # carry its own allow and deny rules without forking the default
    # check. A configured policy TAKES PRECEDENCE over the boolean
    # :ssrf_check seam.
    case config[:destination_policy] do
      nil ->
        attempt_under_default_policy(row, endpoint, config, tenant)

      policy ->
        case run_destination_policy(policy, endpoint, tenant) do
          :allow ->
            send(row, endpoint, config, tenant)

          :deny ->
            dead_letter(row, "destination_denied", config, tenant)

          :default ->
            attempt_under_default_policy(row, endpoint, config, tenant)

          {:error, :policy_failed} ->
            retry(row, "destination_policy_failed", config, tenant, nil)
        end
    end
  end

  # the policy callback runs inside the driver's containment: a crash or a
  # term outside the decision vocabulary is a RETRYABLE failure (the row
  # retries with backoff while the app fixes its policy and dead-letters
  # only at its attempt ceiling)
  defp run_destination_policy({m, f}, endpoint, tenant) when is_atom(m) and is_atom(f),
    do:
      safe_destination_policy(fn ->
        apply(m, f, [endpoint.url, policy_context(endpoint, tenant)])
      end)

  defp run_destination_policy(policy, endpoint, tenant) when is_function(policy, 2),
    do: safe_destination_policy(fn -> policy.(endpoint.url, policy_context(endpoint, tenant)) end)

  defp run_destination_policy(_invalid_shape, _endpoint, _tenant),
    do: {:error, :policy_failed}

  defp safe_destination_policy(fun) do
    classify_destination_decision(fun.())
  rescue
    _reason -> {:error, :policy_failed}
  catch
    :exit, _reason -> {:error, :policy_failed}
    :throw, _value -> {:error, :policy_failed}
  end

  defp policy_context(endpoint, tenant),
    do: %{endpoint_id: PrimaryKey.scalar!(endpoint), tenant: tenant}

  defp classify_destination_decision(decision) when decision in [:allow, :deny, :default],
    do: decision

  defp classify_destination_decision(_invalid), do: {:error, :policy_failed}

  defp attempt_under_default_policy(row, endpoint, config, tenant) do
    # send-time re-check: full DNS re-resolution by default;
    # the seam is injectable so deterministic tests use the
    # literal-only variant. The default runs the tri-state resolver so an
    # UNRESOLVABLE host retries under its honest label (a resolver
    # outage is transport, not a verdict on the destination), and only a
    # validated-unsafe answer dead-letters. (The boolean `safe_url?/1`
    # folded both into one `false`, dead-lettering DNS outages as
    # "unsafe_destination" at attempts == 1.)
    case config[:ssrf_check] do
      nil ->
        case AshHooks.Ssrf.resolve_public(endpoint.url) do
          {:ok, validated} ->
            send(row, endpoint, config, tenant, nil, {endpoint.url, validated})

          {:error, :unsafe} ->
            dead_letter(row, "unsafe_destination", config, tenant)

          # nxdomain (authoritative negative) vs resolve_timeout (outage,
          # congestion, mixed evidence): both retry; the row ceiling
          # terminalizes a dead domain carrying the honest label
          {:error, dns_error} when dns_error in [:nxdomain, :resolve_timeout] ->
            retry(row, Atom.to_string(dns_error), config, tenant, nil)
        end

      check ->
        if check.(endpoint.url) do
          send(row, endpoint, config, tenant)
        else
          dead_letter(row, "unsafe_destination", config, tenant)
        end
    end
  end

  # ────────────────────────── the send ──────────────────────────

  defp send(row, endpoint, config, tenant, transport \\ nil, resolution \\ nil) do
    :telemetry.execute(
      [:ash_hooks, :delivery, :attempt],
      %{},
      %{
        endpoint_id: PrimaryKey.scalar!(endpoint),
        event_uuid: row.event_uuid,
        attempts: row.attempts
      }
    )

    adapter = transport || config[:http] || Bounded

    # adapter opts seam (test listeners' validate_destination: false; real
    # consumers' timeout overrides and a pinned :cacerts trust bundle for
    # private-CA endpoints). Consumer-trusted config like :ssrf_check: it
    # can disable adapter-side validation on paths without a package
    # resolution.
    adapter_opts = config[:http_opts] || []

    with {:ok, v2a} <- v2a_signing(row, endpoint),
         {:ok, bytes} <- Storage.fetch(row, :delivery, tenant),
         {:ok, endpoint, headers, used_refs} <-
           signing_headers_with_refresh(row, endpoint, config, tenant, bytes),
         {:ok, headers, v2a_refs} <- sign_v2a(v2a, headers, row, endpoint, config, tenant, bytes),
         {:ok, adapter_opts} <- endpoint_http_opts(adapter_opts, endpoint, config, tenant),
         :ok <- pin_adapter(adapter, adapter_opts),
         {:ok, headers} <- delivery_headers(headers, row, endpoint, config, tenant),
         :ok <- prepared_capability(adapter, endpoint),
         {:ok, prepared, host_refs} <-
           prepare_and_sign(adapter, headers, row, endpoint, config, tenant, bytes),
         extension_refs = v2a_refs ++ host_refs,
         :ok <- require_signature(used_refs, extension_refs) do
      stamp_key_first_used(endpoint, used_refs, config, tenant)
      provenance = signing_provenance(row, used_refs, extension_refs)
      request = {request_function(adapter, prepared, resolution), bytes}
      send_signed(request, endpoint, headers, row, adapter_opts, config, tenant, provenance)
    else
      {:error, reason}
      when reason in [
             :certificate_pin_resolution_failed,
             :certificate_pin_requires_bounded,
             :adapter_cannot_send_prepared,
             :invalid_endpoint_id,
             :payload_custody_missing,
             :payload_custody_mismatch
           ] ->
        dead_letter(row, error_string(reason), config, tenant)

      {:error, %error{} = reason}
      when error in [KeyKindMismatch, UnknownKey] ->
        dead_letter(row, error_string(reason), config, tenant)

      {:error, {:signer_failed, :terminal}} ->
        dead_letter(row, "signer_failed", config, tenant)

      {:error, {:signer_failed, _classification}} ->
        retry(row, "signer_failed", config, tenant, nil)

      {:error, :kind_not_allowed} ->
        dead_letter(row, "kind_not_allowed", config, tenant)

      # secret-resolution and signing failures are RETRYABLE (the
      # classification table): config is fixable while the row climbs
      {:error, reason} ->
        retry(row, error_string(reason), config, tenant, nil)
    end
  end

  defp prepared_adapter?(adapter) do
    is_atom(adapter) and Code.ensure_loaded?(adapter) and
      function_exported?(adapter, :send_prepared, 2)
  end

  defp prepared_capability(adapter, endpoint) do
    if Extension.get_opt(endpoint.__struct__, [:endpoint], :signer) &&
         not prepared_adapter?(adapter),
       do: {:error, :adapter_cannot_send_prepared},
       else: :ok
  end

  defp prepare_and_sign(adapter, headers, row, endpoint, config, tenant, bytes) do
    if prepared_adapter?(adapter) do
      with {:ok, request} <- Request.new(:post, endpoint.url, headers, bytes) do
        host_sign(request, row, endpoint, config, tenant)
      end
    else
      {:ok, nil, []}
    end
  end

  defp host_sign(request, row, endpoint, config, tenant) do
    case Extension.get_opt(endpoint.__struct__, [:endpoint], :signer) do
      nil ->
        {:ok, request, []}

      signer ->
        started = System.monotonic_time()

        result = call_signer(signer, request, signing_context(row, endpoint, config, tenant))

        outcome =
          case result do
            {:ok, _, []} -> :skip
            {:ok, _, _} -> :ok
            {:error, {:signer_failed, class}} -> class
          end

        :telemetry.execute(
          [:ash_hooks, :delivery, :sign],
          %{duration: System.monotonic_time() - started},
          %{outcome: outcome}
        )

        result
    end
  end

  defp signing_context(row, endpoint, config, tenant) do
    %{
      delivery: row,
      endpoint: endpoint,
      attempt: row.attempts,
      event_id: row.event_uuid,
      tenant: tenant,
      custody_tenant: config[:custody_tenant]
    }
  end

  defp v2a_signing(row, endpoint) do
    signer = Extension.get_opt(endpoint.__struct__, [:endpoint], :v2a_signer)

    if is_nil(signer) or row.signing_mode == :legacy do
      {:ok, nil}
    else
      endpoint_id = AshHooks.Endpoint.v2a_endpoint_id(endpoint)

      if Signing.valid_endpoint_id?(endpoint_id),
        do: {:ok, {signer, endpoint_id}},
        else: {:error, :invalid_endpoint_id}
    end
  end

  defp sign_v2a(nil, headers, _row, _endpoint, _config, _tenant, _body),
    do: {:ok, headers, []}

  defp sign_v2a({signer, endpoint_id}, headers, row, endpoint, config, tenant, body) do
    timestamp = headers |> Map.fetch!("webhook-timestamp") |> String.to_integer()
    digest = Signing.v2a_digest(endpoint_id, row.event_uuid, timestamp, body)
    context = Map.put(signing_context(row, endpoint, config, tenant), :endpoint_id, endpoint_id)
    call_v2a_signer(signer, digest, context, headers)
  end

  defp call_v2a_signer(signer, digest, context, headers) do
    case signer.sign(digest, context) do
      :skip -> {:ok, headers, []}
      {:error, class} when class in [:retry, :terminal] -> {:error, {:signer_failed, class}}
      {:ok, entries} when length(entries) in 1..4 -> append_v2a_entries(headers, entries)
      _ -> {:error, {:signer_failed, :invalid_result}}
    end
  rescue
    _ -> {:error, {:signer_failed, :callback_failed}}
  catch
    _, _ -> {:error, {:signer_failed, :callback_failed}}
  end

  defp append_v2a_entries(headers, entries) do
    if Enum.all?(entries, &valid_v2a_entry?/1) do
      signatures = Enum.map_join(entries, " ", &("v2a," <> Base.encode64(&1.signature)))
      headers = Map.update(headers, "webhook-signature", signatures, &(&1 <> " " <> signatures))
      {:ok, headers, Enum.map(entries, & &1.key_ref)}
    else
      {:error, {:signer_failed, :invalid_result}}
    end
  end

  defp valid_v2a_entry?(%{signature: <<_::512>>, key_ref: ref} = entry),
    do: map_size(entry) == 2 and valid_signer_ref?(ref)

  defp valid_v2a_entry?(_), do: false

  defp call_signer(signer, request, context) do
    case signer.sign(request, context) do
      :skip -> {:ok, request, []}
      {:error, class} when class in [:retry, :terminal] -> {:error, {:signer_failed, class}}
      {:ok, headers, %{key_refs: refs}} -> signer_headers(request, headers, refs)
      _ -> {:error, {:signer_failed, :invalid_result}}
    end
  rescue
    _ -> {:error, {:signer_failed, :callback_failed}}
  catch
    _, _ -> {:error, {:signer_failed, :callback_failed}}
  end

  defp signer_headers(request, headers, refs) do
    with true <- valid_signer_refs?(refs),
         true <- is_list(headers) and headers != [],
         {:ok, lines} <- Headers.validate_ordered(headers),
         false <-
           Enum.any?(lines, fn {name, _} ->
             reserved_delivery_header?(String.downcase(name, :ascii))
           end),
         {:ok, all} <- Headers.validate_ordered(request.headers ++ lines) do
      {:ok, %{request | headers: all}, refs}
    else
      _ -> {:error, {:signer_failed, :invalid_result}}
    end
  end

  defp valid_signer_refs?(refs) when is_list(refs) do
    length(refs) in 1..8 and Enum.all?(refs, &valid_signer_ref?/1)
  end

  defp valid_signer_refs?(_), do: false

  defp valid_signer_ref?(ref),
    do: is_binary(ref) and byte_size(ref) in 1..255 and String.valid?(ref)

  defp require_signature(native, host) do
    if map_size(native) > 0 or host != [], do: :ok, else: {:error, :unsigned}
  end

  defp signing_provenance(row, native, host) do
    slots = signing_fields(row.signing_mode || :standard)
    refs = Enum.flat_map(slots, fn slot -> if native[slot], do: [native[slot]], else: [] end)

    current =
      case row.signing_mode || :standard do
        :legacy -> native[:legacy_secret_ref]
        _ -> native[:secret_ref] || native[:legacy_secret_ref]
      end

    %{
      signing_key_ref: current || List.first(refs) || List.first(host),
      signing_key_refs: refs ++ host
    }
  end

  defp request_function(adapter, nil, resolution) when adapter in [Bounded, Httpc] do
    fn method, url, headers, body, opts ->
      adapter.request(method, url, headers, body, opts, resolution)
    end
  end

  defp request_function(Bounded, prepared, resolution) do
    fn _method, _url, _headers, _body, opts ->
      Bounded.send_prepared(prepared, opts, resolution)
    end
  end

  defp request_function(adapter, nil, _resolution) when is_function(adapter, 5), do: adapter
  defp request_function(adapter, nil, _resolution), do: &adapter.request/5

  defp request_function(adapter, prepared, _resolution),
    do: fn _method, _url, _headers, _body, opts -> adapter.send_prepared(prepared, opts) end

  defp endpoint_http_opts(opts, endpoint, config, tenant) do
    case config[:certificate_pin] do
      nil ->
        {:ok, opts}

      {m, f} when is_atom(m) and is_atom(f) ->
        {:ok, Keyword.put(opts, :certificate_pin, apply(m, f, [endpoint, tenant]))}

      fun when is_function(fun, 2) ->
        {:ok, Keyword.put(opts, :certificate_pin, fun.(endpoint, tenant))}

      pin ->
        {:ok, Keyword.put(opts, :certificate_pin, pin)}
    end
  rescue
    _ -> {:error, :certificate_pin_resolution_failed}
  catch
    _, _ -> {:error, :certificate_pin_resolution_failed}
  end

  defp pin_adapter(Bounded, _opts), do: :ok

  defp pin_adapter(_adapter, opts) do
    if is_nil(opts[:certificate_pin]), do: :ok, else: {:error, :certificate_pin_requires_bounded}
  end

  @reserved_delivery_headers ~w(host connection content-length content-type transfer-encoding
    te trailer upgrade proxy-connection keep-alive webhook-id webhook-timestamp
    webhook-signature x-webhook-signature)

  defp delivery_headers(signed, row, endpoint, config, tenant) do
    source = config[:delivery_headers]

    extra =
      case source do
        nil -> %{}
        {m, f} when is_atom(m) and is_atom(f) -> apply(m, f, [row, endpoint, tenant])
        fun when is_function(fun, 3) -> fun.(row, endpoint, tenant)
        headers -> headers
      end

    with {:ok, headers} <- Headers.validate(extra) do
      normalized = Map.new(headers, fn {name, value} -> {String.downcase(name), value} end)

      if Enum.any?(Map.keys(normalized), &reserved_delivery_header?/1) do
        {:error, :reserved_delivery_header}
      else
        {:ok, Map.merge(normalized, signed)}
      end
    end
  rescue
    _ -> {:error, :delivery_headers_failed}
  catch
    _, _ -> {:error, :delivery_headers_failed}
  end

  defp reserved_delivery_header?(name) do
    name in @reserved_delivery_headers
  end

  defp send_signed(request, endpoint, headers, row, adapter_opts, config, tenant, provenance) do
    case send_request(request, endpoint, headers, adapter_opts) do
      {:ok, response, started} ->
        history = Map.merge(attempt_history(endpoint, response, started), provenance)
        record(row, endpoint, response, config, tenant, history)

      # An adapter-side destination or certificate refusal is terminal.
      # The adapter call ran, so its duration and signing key ride the
      # history row even when no request bytes left.
      {:error, reason, started}
      when reason in [
             :unsafe_destination,
             :certificate_pin_mismatch,
             :invalid_certificate_pin,
             :certificate_pin_requires_https
           ] ->
        dead_letter(
          row,
          error_string(reason),
          config,
          tenant,
          nil,
          Map.merge(failed_request_history(started), provenance)
        )

      {:error, reason, started} ->
        retry(
          row,
          error_string(reason),
          config,
          tenant,
          nil,
          nil,
          Map.merge(failed_request_history(started), provenance)
        )
    end
  end

  # First-use stamps for the key lifecycle (key_lifecycle :on resources):
  # A key that signed was used, whatever the receiver said. Each atomic
  # write checks that the same ref still occupies its slot and its stamp
  # is nil. Stamp failures never break the send.
  defp stamp_key_first_used(endpoint, used_refs, config, tenant) do
    resource = endpoint.__struct__

    if ResourceInfo.attribute(resource, :secret_first_used_at) do
      used_at = now(config)

      for {ref_field, stamp_field, action} <- [
            {:secret_ref, :secret_first_used_at, :mark_current_secret_used},
            {:previous_secret_ref, :previous_secret_first_used_at, :mark_previous_secret_used},
            {:legacy_secret_ref, :legacy_secret_first_used_at, :mark_legacy_current_secret_used},
            {:legacy_previous_secret_ref, :legacy_previous_secret_first_used_at,
             :mark_legacy_previous_secret_used}
          ],
          ResourceInfo.attribute(resource, stamp_field),
          ref = used_refs[ref_field],
          not is_nil(ref),
          is_nil(Map.get(endpoint, stamp_field)) do
        require Ash.Expr

        fence =
          Ash.Expr.expr(^Ash.Expr.ref(ref_field) == ^ref and is_nil(^Ash.Expr.ref(stamp_field)))

        _ =
          AshHooks.Phase.bulk(
            resource
            |> Ash.Query.do_filter(PrimaryKey.filter(endpoint))
            |> Ash.Query.filter(^fence),
            tenant,
            &Ash.bulk_update(&1, action, %{used_at: used_at},
              authorize?: false,
              return_records?: false,
              return_errors?: false,
              strategy: [:atomic],
              tenant: tenant
            )
          )
      end
    end
  end

  # an adapter RAISE must not crash the job out of the row-owned policy;
  # classify it as a retryable transport failure. The start stamp rides
  # EVERY outcome: a request that failed still RAN for a measurable time,
  # and the attempt history records it (failed_request_history). The try
  # is explicit so the stamp (bound before it) stays visible in rescue.
  defp send_request({request, bytes}, endpoint, headers, adapter_opts) do
    started = System.monotonic_time(:millisecond)

    try do
      case request.(:post, endpoint.url, headers, bytes, adapter_opts) do
        {:ok, response} -> {:ok, response, started}
        {:error, reason} -> {:error, reason, started}
      end
    rescue
      reason -> {:error, {:adapter_crash, error_string(reason)}, started}
    end
  end

  # The failed-request history: the request was ATTEMPTED (transport
  # error, pin-time refusal, adapter crash); its duration and the
  # signing key that signed it are facts; no response exists to
  # summarize, so the response-derived fields stay nil. Pre-send failures
  # (destination policy, DNS at the gate, secret resolution) never reach
  # here and keep latency nil: no request, no duration.
  defp failed_request_history(started) do
    %{
      latency_ms: max(System.monotonic_time(:millisecond) - started, 0),
      signing_key_ref: nil,
      response_snippet: nil,
      response_headers: nil
    }
  end

  # ────────────────────────── the per-endpoint transport ──────────────────────────

  # The transport resolver (`transport: {m, f}` or a 2-arity fn of the
  # endpoint record and tenant) routes ONE endpoint's deliveries to the
  # app's own transport module instead of the HTTP adapter. It runs inside
  # the send path's containment: nil keeps HTTP; a crash or invalid return
  # refuses the attempt without retaining any resolver error contents.
  defp resolve_transport(endpoint, config, tenant) do
    case config[:transport] do
      nil ->
        {:ok, nil}

      {m, f} when is_atom(m) and is_atom(f) ->
        contained_transport(fn -> apply(m, f, [endpoint, tenant]) end)

      resolver when is_function(resolver, 2) ->
        contained_transport(fn -> resolver.(endpoint, tenant) end)

      _malformed ->
        {:error, :transport_resolution}
    end
  end

  defp contained_transport(fun) do
    case fun.() do
      nil ->
        {:ok, nil}

      module when is_atom(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :request, 5),
          do: {:ok, module},
          else: {:error, :transport_resolution}

      _invalid ->
        {:error, :transport_resolution}
    end
  rescue
    _reason -> {:error, :transport_resolution}
  catch
    :exit, _reason -> {:error, :transport_resolution}
    :throw, _value -> {:error, :transport_resolution}
  end

  # ────────────────────────── attempt history ──────────────────────────

  # The per-attempt audit record: latency, the signing key REFERENCE (the
  # endpoint's secret store reference string, never secret material), and
  # the per-endpoint-opt-in response capture (bounded bytes, redaction
  # floor, allowlisted headers only). Without an :attempts resource
  # configured, none of this work happens.
  defp attempt_history(endpoint, response, started) do
    %{
      latency_ms: max(System.monotonic_time(:millisecond) - started, 0),
      signing_key_ref: nil,
      response_snippet: captured_attempt_snippet(endpoint, response),
      response_headers: captured_attempt_headers(endpoint, response)
    }
  end

  # capture is per-endpoint-row opt-in: the resource declared
  # `response_capture_attributes :on` AND the row set response_capture
  defp capture_enabled?(endpoint) do
    resource = endpoint.__struct__

    ResourceInfo.attribute(resource, :response_capture) != nil and
      Map.get(endpoint, :response_capture) == true
  end

  defp captured_attempt_snippet(endpoint, %{status: status} = response) do
    headers = response[:headers]
    body = response[:body]

    if capture_enabled?(endpoint) and is_binary(body) do
      cap = min(Map.get(endpoint, :response_capture_max_bytes, @snippet_max), @snippet_max)

      body
      |> attempt_capture_window(cap + @capture_lookahead)
      |> redact()
      |> AshHooks.BoundedText.cap(cap)
      |> then(&AshHooks.BoundedText.cap(ResponseCapture.prefix() <> &1, @snippet_max))
    else
      summarize(status, headers)
    end
  end

  defp attempt_capture_window(body, bytes) do
    window = binary_part(body, 0, min(byte_size(body), bytes))

    # Either the adapter or the window can cut the last codepoint.
    case :unicode.characters_to_binary(window) do
      {:incomplete, prefix, _tail} -> prefix
      _ -> window
    end
  end

  defp captured_attempt_headers(endpoint, response) do
    headers = response[:headers]

    if capture_enabled?(endpoint) and is_list(headers) do
      allowlist = Map.get(endpoint, :response_header_allowlist, [])
      captured = allowlisted_headers(headers, allowlist)
      if captured == %{}, do: nil, else: captured
    end
  end

  defp allowlisted_headers(headers, allowlist) do
    headers
    |> Enum.flat_map(fn
      {name, value} when is_binary(name) and is_binary(value) ->
        normalized = String.downcase(name)

        if normalized in allowlist, do: [{normalized, header_value(value)}], else: []

      _malformed ->
        []
    end)
    |> Map.new()
  end

  # Receiver bytes reach the history row only as clean text, so they can
  # never make its write, and with it the delivery result, fail.
  defp header_value(value) do
    if String.valid?(value) do
      value
      |> String.replace(~r/[\x00-\x1F\x7F]/, "")
      |> AshHooks.BoundedText.cap(@snippet_max)
    else
      @binary_placeholder
    end
  end

  # The fenced result and its history row commit in one transaction. A
  # history write error rolls the result back: the row stays :sending under
  # its lease and recovery re-sends it with the same webhook-id. Callers
  # emit result telemetry only after this returns, so after the commit.
  defp settle(row, config, action, input, statuses, tenant, record) do
    resources = Enum.reject([config[:deliveries], config[:attempts]], &is_nil/1)
    recording = :counters.new(1, [])

    result =
      Phase.run(resources, tenant, fn ->
        with {:ok, [final]} <- fenced_update(row, config, action, input, statuses, tenant),
             :ok <- track_record(recording, record, final) do
          {:ok, [final]}
        end
      end)

    attempt_record_outcome(result, row, :counters.get(recording, 1) == 1)
  end

  # Ash throws a rollback when a write fails inside a transaction, so the
  # history write cannot tag its own error. The counter stays set when that
  # write is the one that failed.
  defp track_record(recording, record, final) do
    :counters.put(recording, 1, 1)
    with :ok <- record.(final), do: :counters.put(recording, 1, 0)
  end

  defp attempt_record_outcome({:error, reason} = error, row, true) do
    :telemetry.execute(
      [:ash_hooks, :attempt, :record_failed],
      %{},
      %{
        endpoint_id: row.endpoint_id,
        event_uuid: row.event_uuid,
        reason: AshHooks.Telemetry.classify_token(reason)
      }
    )

    error
  end

  defp attempt_record_outcome(result, _row, _recording?), do: result

  # One history row per attempt, written in the fenced result's
  # transaction. The unique (delivery_pk, attempt) identity makes re-drives
  # idempotent.
  defp record_attempt(row, outcome, reason, summary, history, config, tenant) do
    case config[:attempts] do
      nil ->
        :ok

      attempts_mod ->
        write_attempt(attempts_mod, row, outcome, reason, summary, history || %{}, tenant)
    end
  end

  # the flag rides history rows: the extension ships the column, and the
  # delivery's own value (absent on test_tracking :off rows → false) is
  # the truth for the attempt
  defp write_attempt(attempts_mod, row, outcome, reason, summary, history, tenant) do
    input =
      Map.merge(%{test: Map.get(row, :test) == true}, %{
        delivery_pk: PrimaryKey.encode(row),
        endpoint_id: row.endpoint_id,
        event_uuid: row.event_uuid,
        event_type: row.event_type,
        attempt: row.attempts,
        outcome: outcome,
        reason: reason,
        response_status: summary_status(summary),
        response_snippet: attempt_snippet(summary, history),
        response_headers: history[:response_headers],
        latency_ms: history[:latency_ms],
        signing_key_ref: history[:signing_key_ref]
      })

    # A recovered disable records when its response arrived.
    input =
      if history[:attempted_at],
        do: Map.put(input, :attempted_at, history[:attempted_at]),
        else: input

    input =
      if AttemptInfo.outbound_attempt_record_signing_provenance!(attempts_mod) ==
           :on,
         do: Map.put(input, :signing_key_refs, history[:signing_key_refs]),
         else: input

    opts = [
      context: Phase.context(attempts_mod),
      action: :record,
      authorize?: false,
      tenant: tenant
    ]

    operation = &Ash.create(&1.resource, input, opts)
    with {:ok, _attempt} <- Phase.run(attempts_mod, tenant, operation), do: :ok
  end

  # the attempt row prefers the history's captured snippet (per-endpoint
  # capture) over the delivery row's summary tuple
  defp attempt_snippet(_summary, %{response_snippet: captured}) when is_binary(captured),
    do: captured

  defp attempt_snippet({_status, snippet}, _history), do: snippet
  defp attempt_snippet(nil, _history), do: nil

  defp record(row, _endpoint, %{status: status} = response, config, tenant, history)
       when status in 200..299 do
    mark_succeeded(row, response, config, tenant, history)
  end

  # The 410 disable rides the ROW's tenant: a cross-tenant 410 (org_b's
  # worker seeing org_a's endpoint id) cannot even resolve org_a's
  # endpoint (the tenant-scoped fetch dead-letters it as endpoint_gone
  # first), and the disable write itself is tenant-filtered. The matched
  # count is checked: a zero-match "success" (the endpoint vanished
  # between fetch and write) is surfaced, never counted as a completed
  # circuit-break.
  defp record(row, endpoint, %{status: 410} = response, config, tenant, history) do
    {status, snippet} = failure_summary(response)

    case fenced_update(
           row,
           config,
           :mark_disable_pending,
           %{
             response_status: status,
             response_snippet: snippet,
             endpoint_snapshot:
               Map.put(
                 endpoint_snapshot(endpoint),
                 "attempt_history",
                 Map.put(history, :attempted_at, DateTime.to_iso8601(DateTime.utc_now()))
               )
           },
           [:sending],
           tenant
         ) do
      {:ok, [pending]} -> complete_disable(pending, config, tenant)
      {:ok, []} -> {:snooze, 1}
      {:error, reason} -> {:error, {:reconcile_failed, reason}}
    end
  end

  defp record(row, _endpoint, %{status: status} = response, config, tenant, history)
       when status in 300..399 do
    dead_letter(
      row,
      "redirect_refused_#{status}",
      config,
      tenant,
      failure_summary(response),
      history
    )
  end

  defp record(row, _endpoint, %{status: status} = response, config, tenant, history) do
    # The retryable 5xx class: Retry-After is honored here exactly as on 408/429;
    # a 503 carrying the header names the receiver's own recovery window, and the
    # parser/clamp path is shared (absent/malformed header → nil → backoff).
    if retryable_status?(status, config[:retryable_statuses]) do
      retry(
        row,
        "http_#{status}",
        config,
        tenant,
        retry_after(response, config),
        failure_summary(response),
        history
      )
    else
      dead_letter(row, "http_#{status}", config, tenant, failure_summary(response), history)
    end
  end

  defp retryable_status?(status, nil), do: status in [408, 429] or status not in 200..499

  defp retryable_status?(status, statuses) when is_list(statuses) do
    Enum.any?(statuses, fn
      %Range{} = range -> status in range
      code -> status == code
    end)
  end

  # Failed rows retain the status and error kind, never response body bytes.
  defp failure_summary(response),
    do: {response[:status], summarize(response[:status], response[:headers])}

  # ────────────────────────── signing ──────────────────────────

  defp signing_headers_with_refresh(row, endpoint, config, tenant, bytes) do
    case signing_headers(row, endpoint, config, tenant, bytes) do
      {:error, %UnknownKey{ref: ref} = reason} when is_binary(ref) ->
        refresh_signing_headers(row, endpoint, config, tenant, bytes, reason)

      {:ok, {headers, refs}} ->
        {:ok, endpoint, headers, refs}

      error ->
        error
    end
  end

  defp refresh_signing_headers(
         row,
         endpoint,
         config,
         tenant,
         bytes,
         %UnknownKey{ref: ref} = reason
       ) do
    with {:ok, {fresh, canonical}} <-
           AshHooks.Phase.run(
             config[:endpoints],
             tenant,
             &read_signing_endpoint(&1.resource, row.endpoint_id, tenant, config[:endpoints])
           ),
         false <- admitted_signing_ref?(fresh, ref, row.signing_mode || :standard, config) do
      # Keep the authorized destination and refresh only its signing metadata.
      fields = Enum.flat_map([:standard, :legacy], &Map.values(AshHooks.KeyLifecycle.fields(&1)))
      snapshot = Map.merge(endpoint, Map.take(fresh, fields))
      refreshed_config = Keyword.put(config, :custody_tenant, canonical)

      with {:ok, {headers, refs}} <-
             signing_headers(row, snapshot, refreshed_config, tenant, bytes),
           do: {:ok, snapshot, headers, refs}
    else
      true -> {:error, reason}
      error -> error
    end
  end

  defp admitted_signing_ref?(endpoint, ref, mode, config) do
    slots =
      case mode do
        :standard -> [:standard]
        :legacy -> [:legacy]
        :dual -> [:standard, :legacy]
      end

    Enum.any?(slots, fn slot ->
      fields = AshHooks.KeyLifecycle.fields(slot)

      (Map.get(endpoint, fields.ref) == ref and not is_nil(Map.get(endpoint, fields.kind))) or
        (previous_signing_ref(endpoint, slot, config) == ref and
           not is_nil(Map.get(endpoint, fields.previous_kind)))
    end)
  end

  defp signing_headers(row, endpoint, config, tenant, bytes) do
    # the worker macro's :tenant_aware_secrets switch: the resolver
    # contract becomes f(ref, tenant): explicit, no arity magic
    mode = row.signing_mode || :standard

    optional? =
      Extension.get_opt(endpoint.__struct__, [:endpoint], :native_signing, :required) == :optional

    selected = if optional?, do: Map.take(endpoint, signing_fields(mode)), else: endpoint

    with {:ok, secret} <-
           resolve_native_current(
             endpoint,
             Map.get(selected, :secret_ref),
             optional?,
             config,
             tenant
           ),
         previous_ref = previous_signing_ref(endpoint, :standard, config),
         legacy_previous_ref = previous_signing_ref(endpoint, :legacy, config),
         {:ok, previous} <-
           resolve_slot(
             endpoint,
             :previous_secret_ref,
             if(Map.has_key?(selected, :previous_secret_ref), do: previous_ref),
             config,
             tenant
           ),
         {:ok, legacy} <-
           resolve_slot(
             endpoint,
             :legacy_secret_ref,
             Map.get(selected, :legacy_secret_ref),
             config,
             tenant
           ),
         {:ok, legacy_previous} <-
           resolve_slot(
             endpoint,
             :legacy_previous_secret_ref,
             if(Map.has_key?(selected, :legacy_previous_secret_ref), do: legacy_previous_ref),
             config,
             tenant
           ) do
      format = Extension.get_opt(endpoint.__struct__, [:endpoint], :key_format)

      opts =
        sw_options(mode, secret, previous, format)
        |> Keyword.merge(legacy_signing_options(optional?, legacy, legacy_previous))

      result =
        native_headers(
          optional?,
          mode,
          row.event_uuid,
          System.system_time(:second),
          bytes,
          opts
        )

      fields = signing_fields(mode)

      used_refs = signing_refs(endpoint, fields, previous_ref, legacy_previous_ref, result)

      case result do
        {:error, _} = error -> error
        headers -> {:ok, {Map.put(headers, "content-type", "application/json"), used_refs}}
      end
    end
  rescue
    _ in [ArgumentError, Spark.Options.ValidationError] -> {:error, :signing_failed}
  end

  defp legacy_signing_options(false, legacy, previous), do: legacy_secret(legacy, previous)

  defp legacy_signing_options(true, legacy, previous),
    do: legacy_secret(legacy || previous, if(is_nil(legacy), do: nil, else: previous))

  defp signing_refs(endpoint, fields, previous_ref, legacy_previous_ref, headers) do
    endpoint
    |> Map.take(fields)
    |> Map.replace(:previous_secret_ref, previous_ref)
    |> Map.replace(:legacy_previous_secret_ref, legacy_previous_ref)
    |> Map.reject(fn {slot, ref} -> is_nil(ref) or not signed_slot?(slot, headers) end)
  end

  defp signed_slot?(slot, headers) when is_map(headers) do
    header =
      if slot in [:secret_ref, :previous_secret_ref],
        do: "webhook-signature",
        else: "x-webhook-signature"

    Map.has_key?(headers, header)
  end

  defp signed_slot?(_slot, _headers), do: false

  defp signing_fields(:standard), do: [:secret_ref, :previous_secret_ref]
  defp signing_fields(:legacy), do: [:legacy_secret_ref, :legacy_previous_secret_ref]
  defp signing_fields(:dual), do: signing_fields(:standard) ++ signing_fields(:legacy)

  defp resolve_native_current(_endpoint, nil, true, _config, _tenant), do: {:ok, nil}

  defp resolve_native_current(endpoint, ref, _optional?, config, tenant),
    do: resolve_slot(endpoint, :secret_ref, ref, config, tenant)

  defp native_headers(false, mode, id, timestamp, body, opts),
    do: Signing.headers_for_mode(mode, id, timestamp, body, signing_options(mode, opts))

  defp native_headers(true, mode, id, timestamp, body, opts) do
    base = %{"webhook-id" => id, "webhook-timestamp" => Integer.to_string(timestamp)}

    standard? =
      Enum.any?([:whsec, :whsk, :previous_whsec, :previous_whsk], &Keyword.has_key?(opts, &1))

    with standard when is_map(standard) <-
           if(mode in [:standard, :dual] and standard?,
             do: Signing.headers(id, timestamp, body, signing_options(:standard, opts)),
             else: base
           ),
         legacy when is_map(legacy) <-
           if(mode in [:legacy, :dual] and opts[:legacy_secret],
             do:
               Signing.headers_for_mode(
                 :legacy,
                 id,
                 timestamp,
                 body,
                 signing_options(:legacy, opts)
               ),
             else: %{}
           ) do
      Map.merge(standard, legacy)
    end
  end

  @legacy_signing_keys [:legacy_secret, :legacy_previous_secret]

  defp signing_options(:standard, opts), do: Keyword.drop(opts, @legacy_signing_keys)
  defp signing_options(:legacy, opts), do: Keyword.take(opts, @legacy_signing_keys)
  defp signing_options(:dual, opts), do: opts

  # an empty optional slot signs nothing; an empty current slot reaches the
  # resolver and fails as :no_secret, as before custody
  defp resolve_slot(_endpoint, field, ref, _config, _tenant)
       when field != :secret_ref and ref in [nil, ""],
       do: {:ok, nil}

  defp resolve_slot(%resource{} = endpoint, field, ref, config, tenant) do
    custodian = Extension.get_opt(resource, [:endpoint], :custodian)
    kind_field = Keyword.get(Transitions.slots(resource), field)
    kind = kind_field && Map.get(endpoint, kind_field)

    resolver =
      Extension.get_opt(resource, [:endpoint], :secret_resolver) ||
        config[:secret_resolver]

    cond do
      match?({:sender_hmac, _}, kind) ->
        {:error, :kind_not_allowed}

      custodian && kind ->
        {:ok,
         %Key{
           custodian: custodian,
           ref: ref,
           tenant: config[:custody_tenant],
           kind: kind
         }}

      is_nil(resolver) ->
        {:error, KeyKindMismatch.exception([])}

      true ->
        resolve(ref, resolver, tenant, config[:tenant_aware_secrets] == true)
    end
  end

  defp previous_signing_ref(endpoint, slot, config) do
    fields = AshHooks.KeyLifecycle.fields(slot)
    at = Map.get(endpoint, fields.retired_at)

    if ResourceInfo.attribute(endpoint.__struct__, fields.created_at) && at &&
         DateTime.compare(at, now(config)) != :gt do
      nil
    else
      Map.get(endpoint, fields.previous_ref)
    end
  end

  # No ref means no secret; checked FIRST so a config-shaped resolver can
  # never be misclassified as a missing reference (and vice versa).
  defp resolve(ref, _resolver, _tenant, _tenant_aware?)
       when not is_binary(ref) or ref == "",
       do: {:error, :no_secret}

  defp resolve(ref, {m, f}, tenant, tenant_aware?)
       when is_binary(ref) and is_atom(m) and is_atom(f) do
    if tenant_aware? do
      resolve_checked(fn -> apply(m, f, [ref, tenant]) end)
    else
      resolve_checked(fn -> apply(m, f, [ref]) end)
    end
  end

  defp resolve(ref, resolver, _tenant, false) when is_binary(ref) and is_function(resolver, 1),
    do: resolve_checked(fn -> resolver.(ref) end)

  defp resolve(ref, resolver, tenant, true) when is_binary(ref) and is_function(resolver, 2),
    do: resolve_checked(fn -> resolver.(ref, tenant) end)

  # a resolver whose shape does not match the declared contract (e.g. a
  # 1-arity resolver under :tenant_aware_secrets) classifies as a
  # retryable secret-resolution failure; a crash here would burn the job
  # without a classified ledger write
  defp resolve(_ref, _resolver, _tenant, _tenant_aware?),
    do: {:error, {:secret_resolution, :invalid_resolver}}

  defp resolve_checked(fun) do
    case fun.() do
      {:ok, secret} when is_binary(secret) and secret != "" -> {:ok, secret}
      {:error, reason} -> {:error, {:secret_resolution, reason}}
      _other -> {:error, {:secret_resolution, :invalid_resolver_result}}
    end
  rescue
    _bad_arity_or_undef -> {:error, {:secret_resolution, :invalid_resolver}}
  catch
    :exit, _ -> {:error, {:secret_resolution, :invalid_resolver}}
    :throw, _ -> {:error, {:secret_resolution, :invalid_resolver}}
  end

  defp sw_options(:legacy, _secret, _previous, _format), do: []

  defp sw_options(_mode, secret, previous, format) do
    sw_option(:base, standard_resolved_key(secret, format)) ++
      sw_option(:previous, standard_resolved_key(previous, format))
  end

  # Normalize only encoded Standard Webhooks slots. A legacy resolver returns raw bytes.
  defp standard_resolved_key(bytes, format) when is_binary(bytes) and not is_nil(format) do
    case KeyFormat.decode(bytes, format) do
      {:ok, type, raw} when type in [:hmac_secret, :ed25519_private] ->
        KeyFormat.standard_key(type, raw)

      _ ->
        raise ArgumentError, "invalid signing key"
    end
  end

  defp standard_resolved_key(key, _format), do: key

  defp sw_option(_kind, nil), do: []

  defp sw_option(kind, secret) do
    asymmetric? =
      case secret do
        %Key{kind: key_kind} -> key_kind == {:standard_webhooks, :v1a}
        bytes when is_binary(bytes) -> String.starts_with?(bytes, "whsk_")
      end

    key =
      case {kind, asymmetric?} do
        {:base, true} -> :whsk
        {:base, false} -> :whsec
        {:previous, true} -> :previous_whsk
        {:previous, false} -> :previous_whsec
      end

    [{key, secret}]
  end

  defp legacy_secret(nil, _), do: []
  defp legacy_secret(legacy, nil), do: [legacy_secret: legacy]

  defp legacy_secret(legacy, previous),
    do: [legacy_secret: legacy, legacy_previous_secret: previous]

  # ────────────────────────── durable disable recovery ──────────────────────────

  defp complete_disable(row, config, tenant) do
    snapshot = row.endpoint_snapshot || %{}

    result =
      case PrimaryKey.decode(config[:endpoints], snapshot["endpoint_pk"] || %{}) do
        {:ok, key} ->
          with_endpoint(
            config[:endpoints],
            key,
            tenant,
            fn -> finalize_disable(row, "gone_410_endpoint_gone", config, tenant) end,
            fn endpoint ->
              apply_disable_obligation(row, endpoint, snapshot, config, tenant)
            end
          )

        {:error, reason} ->
          {:error, reason}
      end

    case result do
      :ok -> :ok
      {:error, reason} -> {:error, {:disable_failed, reason}}
    end
  end

  defp read_endpoint(resource, key, tenant) do
    AshHooks.Phase.run(
      resource
      |> Ash.Query.do_filter(key),
      tenant,
      &Ash.read_one(&1, authorize?: false, tenant: tenant)
    )
    |> case do
      {:ok, nil} -> :missing
      {:ok, endpoint} -> {:ok, endpoint}
      {:error, reason} -> {:error, reason}
    end
  end

  defp with_endpoint(resource, key, tenant, missing, found) do
    case read_endpoint(resource, key, tenant) do
      :missing -> missing.()
      {:ok, endpoint} -> found.(endpoint)
      {:error, _reason} = error -> error
    end
  end

  defp apply_disable_obligation(row, endpoint, snapshot, config, tenant) do
    switch = endpoint_switch(config[:endpoints])

    cond do
      snapshot["status_attribute"] != Atom.to_string(switch) ->
        finalize_disable(row, "gone_410_endpoint_reconfigured", config, tenant)

      not endpoint_configuration_matches?(endpoint, snapshot, switch) ->
        finalize_disable(row, "gone_410_endpoint_reconfigured", config, tenant)

      not AshHooks.Endpoint.enabled?(endpoint) ->
        finalize_disable(row, "gone_410_endpoint_already_disabled", config, tenant)

      true ->
        disable_matching_endpoint(row, endpoint, snapshot, switch, config, tenant)
    end
  end

  defp endpoint_configuration_matches?(endpoint, snapshot, switch) do
    fields = [
      :url,
      :secret_ref,
      :previous_secret_ref,
      :legacy_secret_ref,
      :legacy_previous_secret_ref
    ]

    Enum.all?(fields, fn field -> Map.get(endpoint, field) == snapshot[Atom.to_string(field)] end) and
      snapshot_status_matches?(endpoint, snapshot, switch) and
      signer_configuration_matches?(endpoint, snapshot)
  end

  defp signer_attributes(resource),
    do: Extension.get_opt(resource, [:endpoint], :signer_attributes, [])

  defp signer_configuration_matches?(endpoint, snapshot) do
    values = snapshot["signer_attributes"] || %{}

    Enum.all?(signer_attributes(endpoint.__struct__), fn field ->
      definition = ResourceInfo.attribute(endpoint.__struct__, field)

      with {:ok, stored} <- Map.fetch(values, Atom.to_string(field)),
           {:ok, cast} <- Ash.Type.cast_input(definition.type, stored, definition.constraints),
           {:ok, value} <-
             Ash.Type.apply_constraints(definition.type, cast, definition.constraints) do
        Ash.Type.equal?(definition.type, Map.get(endpoint, field), value, definition.constraints)
      else
        _ -> false
      end
    end)
  end

  defp signer_snapshot_filter(query, endpoint) do
    Enum.reduce(signer_attributes(endpoint.__struct__), query, fn field, query ->
      optional_snapshot_filter(query, field, Map.get(endpoint, field))
    end)
  end

  defp snapshot_status_matches?(endpoint, snapshot, switch) do
    definition = ResourceInfo.attribute(endpoint.__struct__, switch)

    with {:ok, cast} <-
           Ash.Type.cast_input(definition.type, snapshot["status_value"], definition.constraints),
         {:ok, value} <- Ash.Type.apply_constraints(definition.type, cast, definition.constraints) do
      Ash.Type.equal?(definition.type, Map.get(endpoint, switch), value, definition.constraints)
    else
      _ -> false
    end
  end

  defp disable_matching_endpoint(row, endpoint, snapshot, switch, config, tenant) do
    result =
      AshHooks.Phase.bulk(
        config[:endpoints]
        |> Ash.Query.do_filter(PrimaryKey.filter(endpoint))
        |> Ash.Query.filter(url == ^snapshot["url"])
        |> optional_snapshot_filter(:secret_ref, snapshot["secret_ref"])
        |> optional_snapshot_filter(:previous_secret_ref, snapshot["previous_secret_ref"])
        |> optional_snapshot_filter(:legacy_secret_ref, snapshot["legacy_secret_ref"])
        |> optional_snapshot_filter(
          :legacy_previous_secret_ref,
          snapshot["legacy_previous_secret_ref"]
        )
        |> signer_snapshot_filter(endpoint)
        |> Ash.Query.do_filter(%{switch => Map.get(endpoint, switch)}),
        tenant,
        &Ash.bulk_update(&1, :disable, %{},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: [_]} ->
        :telemetry.execute(
          [:ash_hooks, :delivery, :disable],
          %{},
          %{endpoint_id: row.endpoint_id, reason: :gone_410, tenant: tenant}
        )

        finalize_disable(row, "gone_410", config, tenant)

      %Ash.BulkResult{status: :success, records: []} ->
        resolve_disable_endpoint(
          row,
          PrimaryKey.filter(endpoint),
          snapshot,
          switch,
          config,
          tenant
        )

      %Ash.BulkResult{} = result ->
        bulk_failure(result)
    end
  end

  defp optional_snapshot_filter(query, field, nil),
    do: Ash.Query.do_filter(query, %{field => [is_nil: true]})

  defp optional_snapshot_filter(query, field, value),
    do: Ash.Query.do_filter(query, %{field => [eq: value]})

  defp resolve_disable_endpoint(row, key, snapshot, switch, config, tenant) do
    with_endpoint(
      config[:endpoints],
      key,
      tenant,
      fn -> finalize_disable(row, "gone_410_endpoint_gone", config, tenant) end,
      fn endpoint ->
        resolve_disable_endpoint_state(row, endpoint, snapshot, switch, config, tenant)
      end
    )
  end

  defp resolve_disable_endpoint_state(row, endpoint, snapshot, switch, config, tenant) do
    cond do
      not AshHooks.Endpoint.enabled?(endpoint) ->
        finalize_disable(row, "gone_410_endpoint_already_disabled", config, tenant)

      not endpoint_configuration_matches?(endpoint, snapshot, switch) ->
        finalize_disable(row, "gone_410_endpoint_reconfigured", config, tenant)

      true ->
        {:error, :endpoint_changed}
    end
  end

  defp finalize_disable(row, error, config, tenant) do
    record = fn final ->
      summary = {final.response_status, final.response_snippet}
      history = disable_attempt_history(row.endpoint_snapshot)
      record_attempt(final, :dead_letter, error, summary, history, config, tenant)
    end

    # The attempt row takes over the captured text and its retention.
    input = %{
      error: error,
      endpoint_snapshot: ResponseCapture.without_text(row.endpoint_snapshot)
    }

    case settle(row, config, :finalize_disable, input, [:disable_pending], tenant, record) do
      {:ok, [final]} ->
        emit_result(final, {final.response_status, final.response_snippet}, :dead_letter, error)

        :telemetry.execute(
          [:ash_hooks, :delivery, :dead_letter],
          %{},
          %{
            endpoint_id: final.endpoint_id,
            event_uuid: final.event_uuid,
            reason: error,
            response_status: final.response_status
          }
        )

        :ok

      {:ok, []} ->
        {:error, :stale_disable_obligation}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp disable_attempt_history(snapshot) do
    history = (snapshot || %{})["attempt_history"] || %{}

    Map.new(
      [
        :attempted_at,
        :latency_ms,
        :signing_key_ref,
        :signing_key_refs,
        :response_snippet,
        :response_headers
      ],
      fn key ->
        {key, Map.get(history, Atom.to_string(key), Map.get(history, key))}
      end
    )
  end

  defp endpoint_snapshot(endpoint) do
    switch = endpoint_switch(endpoint.__struct__)

    %{
      "endpoint_pk" => PrimaryKey.encode(endpoint),
      "url" => endpoint.url,
      "secret_ref" => endpoint.secret_ref,
      "previous_secret_ref" => endpoint.previous_secret_ref,
      "legacy_secret_ref" => endpoint.legacy_secret_ref,
      "legacy_previous_secret_ref" => endpoint.legacy_previous_secret_ref,
      "status_attribute" => Atom.to_string(switch),
      "status_value" => Map.get(endpoint, switch),
      "signer_attributes" =>
        Map.new(signer_attributes(endpoint.__struct__), fn field ->
          definition = ResourceInfo.attribute(endpoint.__struct__, field)

          {:ok, value} =
            Ash.Type.dump_to_embedded(
              definition.type,
              Map.get(endpoint, field),
              definition.constraints
            )

          {Atom.to_string(field), value}
        end)
    }
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp endpoint_switch(resource),
    do: Extension.get_opt(resource, [:endpoint], :status_attribute, nil) || :status

  defp terminalize_exhausted(row, config, tenant) do
    now = now(config)

    query =
      config[:deliveries]
      |> Ash.Query.do_filter(PrimaryKey.filter(row))
      |> Ash.Query.filter(
        dispatch_source == ^row.dispatch_source and
          ^exhausted_ceiling(row, config[:max_attempts])
      )
      |> eligible_exhausted_query(row.status, now)

    result =
      AshHooks.Phase.bulk(
        query,
        tenant,
        &Ash.bulk_update(
          &1,
          :mark_send_failed,
          %{
            error: "attempt_ceiling",
            next_attempt_at: nil,
            dead_letter?: true,
            response_status: nil,
            response_snippet: nil
          },
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: [final]} ->
        emit_result(final, nil, :dead_letter, "attempt_ceiling")

        :telemetry.execute(
          [:ash_hooks, :delivery, :dead_letter],
          %{},
          %{
            endpoint_id: final.endpoint_id,
            event_uuid: final.event_uuid,
            reason: "attempt_ceiling",
            response_status: nil
          }
        )

        :ok

      %Ash.BulkResult{status: :success, records: []} ->
        {:snooze, 1}

      %Ash.BulkResult{} = result ->
        bulk_failure(result)
    end
  end

  defp eligible_exhausted_query(query, :sending, now),
    do:
      Ash.Query.filter(
        query,
        status == :sending and
          (is_nil(send_lease_expires_at) or send_lease_expires_at <= ^now)
      )

  defp eligible_exhausted_query(query, :failed_retryable, now),
    do:
      Ash.Query.filter(
        query,
        status == :failed_retryable and
          (is_nil(next_attempt_at) or next_attempt_at <= ^now)
      )

  defp eligible_exhausted_query(query, status, _now)
       when status in [:pending, :enqueue_failed],
       do: Ash.Query.filter(query, status == ^status)

  # ────────────────────────── transitions ──────────────────────────

  defp mark_sending(row, config, tenant) do
    now = now(config)
    token = Ash.UUID.generate()

    lease = config[:driver_deadline]

    query =
      config[:deliveries]
      |> Ash.Query.do_filter(PrimaryKey.filter(row))
      |> Ash.Query.filter(
        dispatch_source == ^row.dispatch_source and ^series_ceiling(row, config[:max_attempts])
      )
      |> claimable_state_query(row.status, row.attempt_token, now)
      |> maybe_baseline_fence(row)

    result =
      AshHooks.Phase.bulk(
        query,
        tenant,
        &Ash.bulk_update(
          &1,
          :mark_sending,
          %{attempt_token: token, send_lease_expires_at: lease},
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: [updated]} -> {:ok, updated}
      %Ash.BulkResult{status: :success, records: []} -> :contended
      %Ash.BulkResult{} = result -> bulk_failure(result)
    end
  end

  defp series_ceiling(row, max_attempts) do
    require Ash.Expr

    if ResourceInfo.attribute(row.__struct__, :resend_baseline) do
      attempts = Ash.Expr.ref(:attempts)
      baseline = Ash.Expr.ref(:resend_baseline)

      Ash.Expr.expr(
        ^attempts - ^baseline < ^max_attempts and ^baseline == ^Map.get(row, :resend_baseline, 0)
      )
    else
      Ash.Expr.expr(^Ash.Expr.ref(:attempts) < ^max_attempts)
    end
  end

  defp exhausted_ceiling(row, max_attempts) do
    require Ash.Expr

    if ResourceInfo.attribute(row.__struct__, :resend_baseline) do
      attempts = Ash.Expr.ref(:attempts)
      baseline = Ash.Expr.ref(:resend_baseline)

      Ash.Expr.expr(
        ^attempts - ^baseline >= ^max_attempts and
          ^baseline == ^Map.get(row, :resend_baseline, 0)
      )
    else
      Ash.Expr.expr(^Ash.Expr.ref(:attempts) >= ^max_attempts)
    end
  end

  # a resend BETWEEN claim and result changes the baseline: the fence must
  # invalidate the stale claim (the same CAS discipline as the token)
  defp maybe_baseline_fence(query, row) do
    if ResourceInfo.attribute(row.__struct__, :resend_baseline) do
      Ash.Query.filter(query, resend_baseline == ^Map.get(row, :resend_baseline, 0))
    else
      query
    end
  end

  defp claimable_state_query(query, status, previous_token, now) do
    query
    |> prior_token_filter(previous_token)
    |> case do
      query when status in [:pending, :enqueue_failed] ->
        Ash.Query.filter(query, status == ^status)

      query when status == :failed_retryable ->
        Ash.Query.filter(
          query,
          status == :failed_retryable and
            (is_nil(next_attempt_at) or next_attempt_at <= ^now)
        )

      query when status == :sending ->
        Ash.Query.filter(
          query,
          status == :sending and
            (is_nil(send_lease_expires_at) or send_lease_expires_at <= ^now)
        )
    end
  end

  defp prior_token_filter(query, nil), do: Ash.Query.filter(query, is_nil(attempt_token))

  defp prior_token_filter(query, token),
    do: Ash.Query.filter(query, attempt_token == ^token)

  # Reconcile writes are NEVER swallowed. A lost terminal write leaves the
  # row recoverable as an expired :sending lease, and the worker must surface
  # the error so Oban can re-drive it.
  defp mark_succeeded(row, response, config, tenant, history) do
    input = %{
      response_status: response.status,
      response_snippet: snippet_for(response, config)
    }

    record = fn _final ->
      record_attempt(row, :succeeded, nil, {response.status, nil}, history, config, tenant)
    end

    case settle(row, config, :mark_succeeded, input, [:sending], tenant, record) do
      {:ok, [_]} ->
        :telemetry.execute(
          [:ash_hooks, :delivery, :result],
          %{},
          %{
            endpoint_id: row.endpoint_id,
            event_uuid: row.event_uuid,
            status: :succeeded,
            response_status: response.status,
            reason: nil
          }
        )

        :ok

      {:ok, []} ->
        {:snooze, 1}

      {:error, reason} ->
        {:error, {:reconcile_failed, reason}}
    end
  end

  defp retry(row, error, config, tenant, retry_after, summary \\ nil, history \\ nil) do
    if series_attempts(row) >= config[:max_attempts] do
      dead_letter(row, error, config, tenant, summary, history)
    else
      delay = delay_seconds(row, config, retry_after)
      next_at = DateTime.add(now(config), delay, :second)

      input =
        summary_input(summary, %{error: error, next_attempt_at: next_at, dead_letter?: false})

      record = fn _final ->
        record_attempt(row, :failed_retryable, error, summary, history, config, tenant)
      end

      case settle(row, config, :mark_send_failed, input, [:sending], tenant, record) do
        {:ok, [_]} ->
          emit_result(row, summary, :failed_retryable, error)

          :telemetry.execute(
            [:ash_hooks, :delivery, :backoff],
            %{},
            %{
              endpoint_id: row.endpoint_id,
              event_uuid: row.event_uuid,
              attempts: row.attempts,
              delay_seconds: delay
            }
          )

          {:snooze, delay}

        {:ok, []} ->
          {:snooze, 1}

        {:error, reason} ->
          {:error, {:reconcile_failed, reason}}
      end
    end
  end

  defp dead_letter(row, error, config, tenant, summary \\ nil, history \\ nil) do
    input = summary_input(summary, %{error: error, next_attempt_at: nil, dead_letter?: true})

    record = fn _final ->
      record_attempt(row, :dead_letter, error, summary, history, config, tenant)
    end

    case settle(row, config, :mark_send_failed, input, [:sending], tenant, record) do
      {:ok, [_]} ->
        emit_result(row, summary, :dead_letter, error)

        :telemetry.execute(
          [:ash_hooks, :delivery, :dead_letter],
          %{},
          %{
            endpoint_id: row.endpoint_id,
            event_uuid: row.event_uuid,
            reason: error,
            response_status: summary_status(summary)
          }
        )

        :ok

      {:ok, []} ->
        {:snooze, 1}

      {:error, reason} ->
        {:error, {:reconcile_failed, reason}}
    end
  end

  defp emit_result(row, summary, status, reason) do
    :telemetry.execute(
      [:ash_hooks, :delivery, :result],
      %{},
      %{
        endpoint_id: row.endpoint_id,
        event_uuid: row.event_uuid,
        status: status,
        response_status: summary_status(summary),
        reason: reason
      }
    )
  end

  defp summary_status({status, _snippet}), do: status
  defp summary_status(nil), do: nil

  # a response-derived summary rides the failure write when the attempt
  # actually saw a response; pre-send failures (disabled endpoint, SSRF
  # refusal, transport errors) write nils
  defp summary_input(nil, base),
    do: Map.merge(base, %{response_status: nil, response_snippet: nil})

  defp summary_input({status, snippet}, base),
    do: Map.merge(base, %{response_status: status, response_snippet: snippet})

  # The WHERE gate IS the fence (portable pattern): id + a status set the
  # transition legitimately starts from. :mark_sending re-drives :sending
  # (crash recovery: at-least-once, receivers dedup by webhook-id); the
  # reconcile marks are owned by the attempt that flipped to :sending.
  defp fenced_update(row, config, action, input, statuses, tenant) do
    now = now(config)

    query =
      config[:deliveries]
      |> Ash.Query.do_filter(PrimaryKey.filter(row))
      |> Ash.Query.filter(dispatch_source == ^row.dispatch_source and status in ^statuses)
      |> maybe_attempt_fence(row, statuses, now)

    AshHooks.Phase.bulk(
      query,
      tenant,
      &Ash.bulk_update(&1, action, input,
        authorize?: false,
        return_records?: true,
        return_errors?: true,
        strategy: [:atomic],
        tenant: tenant
      )
    )
    |> case do
      %Ash.BulkResult{status: :success, records: records} -> {:ok, records}
      %Ash.BulkResult{} = result -> bulk_failure(result)
    end
  end

  defp bulk_failure(%Ash.BulkResult{} = result),
    do: {:error, List.first(result.errors || []) || result}

  defp maybe_attempt_fence(query, _row, [:disable_pending], _now), do: query

  defp maybe_attempt_fence(query, row, _statuses, now) do
    Ash.Query.filter(
      query,
      attempt_token == ^row.attempt_token and send_lease_expires_at >= ^now
    )
  end

  # ────────────────────────── scheduling math ──────────────────────────

  defp delay_seconds(_row, config, retry_after) when is_integer(retry_after) do
    clamp_snooze(min(retry_after, config[:retry_after_cap_seconds]))
  end

  defp delay_seconds(row, config, _no_retry_after) do
    base = config[:base_backoff_seconds]
    max_backoff = config[:max_backoff_seconds]
    exponent = row.attempts |> min(16) |> max(0)
    step = base * Bitwise.bsl(1, exponent)

    step
    |> min(max_backoff)
    |> then(&min(&1 + :rand.uniform(max(&1, 1)) - 1, max_backoff))
    |> clamp_snooze()
  end

  defp retry_after(%{headers: headers}, config) when is_list(headers) do
    case List.keyfind(headers, "retry-after", 0) || List.keyfind(headers, "Retry-After", 0) do
      {_name, value} -> parse_retry_after(value, config)
      nil -> nil
    end
  end

  defp retry_after(_, _config), do: nil

  defp parse_retry_after(value, config) when is_binary(value) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {seconds, ""} ->
        max(seconds, 0)

      _not_integer ->
        case parse_http_date(trimmed) do
          %DateTime{} = at -> max(DateTime.diff(at, now(config), :second), 0)
          _unparseable -> nil
        end
    end
  end

  # Remote-controlled header value: ANY failure must parse to nil (backoff
  # fallback), never raise out of the driver.
  defp parse_http_date(string) do
    case DateTime.from_iso8601(string) do
      {:ok, dt, _offset} ->
        dt

      _rfc1123 ->
        # "Mon, 01 Jan 2026 00:00:00 GMT": parse the fields tolerantly
        with [_wd, date, month, year, time, "GMT"] <- String.split(string, " "),
             {:ok, month_n} <- month_number(month),
             {d, ""} <- Integer.parse(date),
             {y, ""} <- Integer.parse(year),
             [h, m, s] <- parse_hms(time),
             {:ok, date_d} <- Date.new(y, month_n, d),
             {:ok, time_t} <- Time.new(h, m, s) do
          DateTime.new!(date_d, time_t, "Etc/UTC")
        else
          _malformed -> nil
        end
    end
  end

  defp parse_hms(time) do
    case Enum.map(String.split(time, ":"), &parse_int_or_nil/1) do
      [_, _, _] = parts ->
        if nil in parts, do: nil, else: parts

      _wrong_shape ->
        nil
    end
  end

  defp parse_int_or_nil(string) do
    case Integer.parse(string) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp month_number("Jan"), do: {:ok, 1}
  defp month_number("Feb"), do: {:ok, 2}
  defp month_number("Mar"), do: {:ok, 3}
  defp month_number("Apr"), do: {:ok, 4}
  defp month_number("May"), do: {:ok, 5}
  defp month_number("Jun"), do: {:ok, 6}
  defp month_number("Jul"), do: {:ok, 7}
  defp month_number("Aug"), do: {:ok, 8}
  defp month_number("Sep"), do: {:ok, 9}
  defp month_number("Oct"), do: {:ok, 10}
  defp month_number("Nov"), do: {:ok, 11}
  defp month_number("Dec"), do: {:ok, 12}
  defp month_number(_), do: :error

  defp clamp_snooze(seconds) when is_integer(seconds), do: max(seconds, 1)

  defp now(config) do
    (config[:now] || fn -> DateTime.utc_now() end).() |> DateTime.truncate(:microsecond)
  end

  # ────────────────────────── snippets + redaction ──────────────────────────

  @doc """
  The default response summary:
  a fixed grammar over the status and one ALLOWLISTED content-type token,
  never body bytes or a body-derived digest (a hash is correlation
  material that explains nothing).


  <!-- not-run: These strings illustrate response summaries, not executable delivery operations. -->

      # the type was allowlisted
      "200 json token=application/json"
      # anything else collapses to other
      "200 text token=other"

  The status is an integer, the kind comes from a fixed vocabulary
  (`json | html | text | xml | binary | other`), and the token is either an
  exact allowlist member or the literal `other`; a hostile Content-Type
  header cannot smuggle material into the ledger through this string.
  """
  @spec summarize(integer() | nil, keyword() | list() | nil) :: String.t()
  def summarize(status, headers) do
    type = content_type(headers)
    kind = content_kind(type)
    token = if allowlisted_content_type?(type), do: type, else: "other"

    "#{status_string(status)} #{kind} token=#{token}"
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, "")
    |> String.slice(0, @summary_max)
  end

  @doc """
  The built-in response-body redaction for opt-in capture.

  Normalizes Unicode, decodes encoded text, removes recognized secret patterns
  and control characters, and limits the result to 2,048 bytes. Invalid UTF-8
  returns `[binary]`. Applications must add rules for sensitive values the
  built-in patterns do not recognize.
  """
  @spec redact(term()) :: String.t() | nil
  def redact(body) when is_binary(body) do
    if String.valid?(body) do
      body
      |> decode_fixpoint(@decode_passes)
      |> apply_redaction_patterns()
      # strip control bytes; a hostile NUL would make the post-send
      # ledger write fail on TEXT columns AFTER a successful send
      #
      |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, "")
      |> String.replace(~r/[\r\n]+/, " ")
      |> AshHooks.BoundedText.cap(@snippet_max)
    else
      @binary_placeholder
    end
  end

  def redact(_other), do: nil

  # which snippet a reconciled row persists: the no-body summary by
  # default, the marked floor-redacted body on the per-call opt-in
  defp snippet_for(response, config) do
    body = response[:body]

    if config[:snippet_capture] && is_binary(body) do
      captured_snippet(body, response, config)
    else
      summarize(response[:status], response[:headers])
    end
  end

  defp captured_snippet(body, response, config) do
    case apply_snippet_redactor(body, config[:snippet_redactor]) do
      {:ok, material} ->
        # the combined string re-capped so the 2048 attribute constraint
        # holds WITH the marker inside it; a byte cap bounds codepoints
        # and graphemes alike, in either counting mode
        AshHooks.BoundedText.cap(ResponseCapture.prefix() <> redact(material), @snippet_max)

      :sanitize ->
        # crash / invalid / nil callback return: the sanitized summary,
        # no marker (it promises captured material exists; here none does)
        summarize(response[:status], response[:headers])
    end
  end

  # The consumer callback ({m, f} | fun, like :secret_resolver) sees the
  # RAW body (consumer tokens need raw input), and its output is
  # type-checked, size-bounded, and caught (raise/exit/throw): a broken
  # callback can never poison the send or leak past the floor.
  defp apply_snippet_redactor(body, nil), do: {:ok, body}

  defp apply_snippet_redactor(body, redactor) do
    case redactor_fun(redactor).(body) do
      out when is_binary(out) -> {:ok, AshHooks.BoundedText.cap(out, @snippet_max)}
      nil -> :sanitize
      _other -> :sanitize
    end
  catch
    :error, _reason -> :sanitize
    :exit, _reason -> :sanitize
    :throw, _value -> :sanitize
  end

  defp redactor_fun({m, f}) when is_atom(m) and is_atom(f), do: &apply(m, f, [&1])
  defp redactor_fun(fun) when is_function(fun, 1), do: fun

  # ── the floor's decode chain ──
  # One pass: percent (×2 for double-encoded disguises) → JSON \u unescape →
  # NFKC. The pass re-runs until stable: json_unescape can produce % that
  # the percent step must then decode (probed composed evasion), and NFKC
  # must see every decoded layer (a percent-encoded fullwidth marker
  # materializes only after decoding). Each pass strictly shrinks encoded
  # material; the bound is the brake.
  defp decode_fixpoint(body, 0), do: body

  defp decode_fixpoint(body, passes) do
    decoded =
      body
      |> decode_step(&URI.decode/1)
      |> decode_step(&URI.decode/1)
      |> decode_step(&json_unescape/1)
      |> normalize_step()

    if decoded == body, do: body, else: decode_fixpoint(decoded, passes - 1)
  end

  # a decode that would MATERIALIZE invalid UTF-8 ("%FF"-class escapes)
  # is refused; the floor's output must never fail the ledger's TEXT
  # write post-send (the re-send poison class)
  defp decode_step(input, decoder) do
    case decoder.(input) do
      decoded when is_binary(decoded) -> if String.valid?(decoded), do: decoded, else: input
    end
  end

  # NFKC folds fullwidth homoglyphs (ｗｈｓｅｃ → whsec) and leaves ordinary
  # Cyrillic prose untouched (probed); invalid UTF-8 falls back to the
  # input; the patterns and entropy rule still run over it
  defp normalize_step(body), do: :unicode.characters_to_nfkc_binary(body)

  # per-escape fallback: a surrogate/high escape must not abort the whole
  # replace (that would fail the LAYER open and let a co-resident disguise
  # survive)
  defp json_unescape(string) do
    Regex.replace(~r/\\u([0-9a-fA-F]{4})/, string, &escape_to_char/2)
  end

  defp escape_to_char(whole, code) do
    <<String.to_integer(code, 16)::utf8>>
  rescue
    ArgumentError -> whole
  end

  defp apply_redaction_patterns(body) do
    Enum.reduce(redaction_patterns(), body, &String.replace(&2, &1, "[redacted]"))
  end

  # ── summarize's fixed vocabulary ──

  defp status_string(status) when is_integer(status), do: Integer.to_string(status)
  defp status_string(_nil_or_other), do: "0"

  # Bounded downcases header names; other adapters may not (retry_after's
  # dual-keyfind precedent
  defp content_type(headers) when is_list(headers) do
    case List.keyfind(headers, "content-type", 0) || List.keyfind(headers, "Content-Type", 0) do
      {_name, value} when is_binary(value) ->
        value |> String.split(";") |> hd() |> String.trim() |> String.downcase()

      _missing ->
        nil
    end
  end

  defp content_type(_other), do: nil

  defp allowlisted_content_type?(nil), do: false
  defp allowlisted_content_type?(type), do: MapSet.member?(@content_type_allowlist, type)

  defp content_kind(nil), do: :other

  defp content_kind(type) do
    cond do
      String.contains?(type, "json") -> :json
      String.contains?(type, "html") -> :html
      String.contains?(type, "xml") -> :xml
      String.starts_with?(type, "text/") -> :text
      binary_type?(type) -> :binary
      true -> :other
    end
  end

  defp binary_type?(type) do
    String.contains?(type, "octet-stream") or
      String.starts_with?(type, "image/") or
      String.starts_with?(type, "audio/") or
      String.starts_with?(type, "video/") or
      String.starts_with?(type, "application/")
  end

  # Classify without contents (the dispatcher's rule: an arbitrary
  # consumer adapter/resolver term can carry secret or body material):
  # atoms are our own vocabulary; binaries pass only in the fixed error
  # grammar; everything else collapses to "unclassified".
  # Telemetry and last_error retain fixed classification tokens only.
  defp error_string({:secret_resolution, _reason}), do: "secret_resolution"
  defp error_string({:adapter_crash, _inner}), do: "adapter_crash"
  defp error_string(:transport_resolution), do: "transport_resolution"

  defp error_string(%KeyKindMismatch{}), do: "key_kind_mismatch"
  defp error_string(%UnknownKey{}), do: "unknown_key"
  defp error_string(%KeyUnavailable{}), do: "key_unavailable"
  defp error_string(%InvalidSignature{}), do: "invalid_signature"
  defp error_string(%UnknownError{}), do: "unknown_error"

  defp error_string(term), do: AshHooks.Telemetry.classify_token(term)
end
