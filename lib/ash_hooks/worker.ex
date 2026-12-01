# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Worker do
  @moduledoc """
  Defines an Oban worker in the consuming application. Define the worker in
  your application when Oban is installed. The package also compiles and works
  without Oban; use `AshHooks.Delivery.run/2` for direct delivery.


  <!-- not-run: This worker requires host delivery and endpoint resources, a secret resolver, and an Oban instance. -->

      defmodule MyApp.WebhookDeliveryWorker do
        use AshHooks.Worker,
          deliveries: MyApp.OutboundDelivery,
          endpoints: MyApp.WebhookEndpoint,
          secret_resolver: {MyApp.Secrets, :webhook_secret},
          queue: :webhooks,
          oban: MyApp.Oban
      end

  Consumers pass `enqueue: {MyApp.WebhookDeliveryWorker, :enqueue}` to
  `AshHooks.dispatch/4`; the generated `enqueue/2` is that seam.

  Hosts that select a physical database with Ecto dynamic repositories can
  configure `binding: MyApp.HooksBinding`. Each new job carries the stable
  binding name in `args["ash_hooks_binding"]`. The worker installs that
  binding before reading or writing any of the job's resources and cancels
  unrecognized bindings with `{:cancel, :unknown_binding}`. Jobs without the
  key use the calling process's repository selection. See the
  [dynamic repository guide](tenancy-adoption-checklist.md#physical-database-bindings).

  Multitenant jobs store the row's tenant in `args["tenant"]`. The tenant must
  survive Oban's JSON encoding unchanged: strings (UUIDs and slugs) and integers
  do; an atom arrives as a string. Pair a custom `parse_attribute` with
  `tenant_from_attribute` so the stored attribute and job tenant round-trip.
  Use `args->>'tenant'`, the tenant's text form, in the runtime role's job
  policies. The queue engine needs separate policies over all job and peer rows.

  Enqueue inserts in a bounded phase after the delivery persists. Configure
  the Oban instance with the ledger's repo to share its tenant binding. When
  PostgreSQL job tables use forced row security, configure the `oban:` instance
  with queues, plugins, peer leadership, and staging disabled. Run
  queues and maintenance through a second instance on an engine-role repo
  with the same prefix and PostgreSQL notifier. `perform/1` binds its own
  tenant phases through the ledger repo. A hidden row looks absent: fanout
  cancels with `:publication_missing` and delivery with `:delivery_missing`,
  emitting outbox claim or delivery missing telemetry with the run's `tenant`
  identifier. Alarm per tenant on these outcomes and bind the tenant in the
  repository's transaction-begin callback.
  Fanout `:busy`, `:stale`, and pending successes depend on the required
  host-scheduled per-tenant `AshHooks.fanout_pending/3` sweep; delivery success
  means a terminal row, while Oban snoozes or retries the same delivery job
  and `AshHooks.reconcile_pending/3` recovers stranded delivery rows. See the
  [row-level security guide](row-security.md) for SQL and supervision entries.

  Options:

    * `:deliveries`, `:endpoints` (required): the consumer's resource
      modules carrying the `AshHooks.OutboundDelivery` / `AshHooks.Endpoint`
      extensions.
    * `:attempts` (optional): the consumer's resource module carrying
      `AshHooks.OutboundAttempt`: when set, every delivery attempt records
      a durable history row (time, outcome, classified reason, HTTP
      status, latency, the signing key reference; per-endpoint-opt-in
      response capture) beside the delivery row. A history write failure
      never fails the send; it surfaces as
      `[:ash_hooks, :attempt, :record_failed]` telemetry.
    * `:secret_resolver` (optional, `{m, f}`): resolves an endpoint's
      secret reference: `f(ref) :: {:ok, secret_binary} | {:error, term}`.
      The returned value signs the Standard Webhooks envelope
      (`whsk_` selects Ed25519; `whsec_` selects HMAC-SHA256); legacy envelopes,
      when the signing mode uses them, are
      signed from the endpoint's `legacy_secret_ref` /
      `legacy_previous_secret_ref` references through this same resolver.
      Custody slots use the endpoint resource's custodian and kind markers;
      no worker custodian option is needed. Omit this resolver when every slot
      uses custody or the endpoint declares its own byte resolver.
      `key_material: :custody_only` refuses this option at compile time.
    * `:tenant_aware_secrets` (optional, default `false`): switches the
      resolver contract to 2-arity: `f(ref, tenant)`. The tenant is the
      run's args-threaded tenant (the delivery row's tenant, serialized at
      enqueue). Explicit, no arity magic: the default 1-arity contract is
      unchanged.
    * `:snippet_redactor` (`{m, f}`, optional): a consumer callback run
      on the raw captured body ahead of the package's snippet floor
      (domain-specific tokens need raw input). Only consulted on per-call
      `snippet_capture: true` diagnostic runs; a crash or invalid return
      degrades to the sanitized summary, never raw bytes. The capture
      flag is not a macro option. Enable diagnostic capture through a direct
      `AshHooks.Delivery.run/2` call.
    * `:destination_policy` (`{module, function}`, optional): the public
      send-time destination policy seam (`AshHooks.DestinationPolicy`):
      the callback receives the endpoint's URL and a context map
      (`%{endpoint_id:, tenant:}`) and returns `:allow` (skip the packaged
      SSRF gate; pair it with the adapter's validation override for
      destinations that check would refuse), `:deny` (terminal
      `destination_denied`), or `:default` (the packaged tri-state check
      runs unchanged). A crashing or out-of-vocabulary callback is
      contained as a retryable `destination_policy_failed`. A configured
      policy takes precedence over the boolean `:ssrf_check` seam.
    * `:transport`: the per-endpoint delivery transport resolver, a
      `{module, function}` called with the endpoint record and tenant (a
      function literal is refused at compile time; the direct delivery
      config also accepts a 2-arity function), returning an
      `AshHooks.Transport` module for one endpoint's
      deliveries (a developer's local forwarder behind a CLI "listen"
      command, for example), or `nil` to keep the HTTP adapter. The same signing,
      attempts, and telemetry apply. A transport module must export `request/5`.
      A resolver that raises, throws, exits, or returns an invalid value
      refuses the attempt as a retryable `transport_resolution` failure,
      without falling back to HTTP or storing or emitting error contents.
    * `:http`: the `AshHooks.Http` adapter (default `AshHooks.Http.Bounded`).
    * `:retryable_statuses`: optional literal list of HTTP statuses/ranges
      that replaces the ordinary retry set. Omit it for 408/429/5xx. 2xx success,
      redirect refusal, and 410 disablement stay fixed.
    * `:delivery_headers`: optional `{module, function}` called with
      `(delivery, endpoint, tenant)` before each send. Return binary header
      pairs. Package signing, content-type, and framing headers cannot be
      overridden. Callback/validation failures retry without sending.
    * `:certificate_pin`: optional `{module, function}` called with
      `(endpoint, tenant)` each attempt. Return a pin supported by
      `AshHooks.Http.Bounded` or `nil` for off. Pin failure is non-retryable;
      a configured pin requires the bounded adapter and HTTPS. Computed
      host-wide pins can also be returned in `:http_opts`.
    * `:http_opts`: adapter options as a literal keyword list or a
      `{module, function, args}` callback resolved inside each job's monitored
      delivery deadline. Consumer-trusted config: a literal `timeout:` here
      must stay below `:attempt_timeout` (the macro refuses a larger one),
      and `validate_destination: false` (the test seam loopback listeners
      use) disables the adapter's resolve-and-pin defense, leaving only the
      driver's send-time destination check. The macro refuses to compile a
      literal bypass outside `:test`; never ship it to production.
    * `:outbox`: optional `AshHooks.OutboundOutbox` resource. Adds
      `enqueue_fanout/2` and handles jobs with `kind: "fanout"` through
      `AshHooks.fanout/3`, separately from delivery jobs. The host still
      schedules per-tenant sweeps; this job is a latency hint.
    * `:oban`: the Oban instance name (default the unnamed instance).
    * `:binding`: optional `AshHooks.Binding` implementation. It chooses the
      Oban instance for each enqueue and restores the persisted binding when
      a job executes. With this option, the binding's `oban/1` chooses the
      instance in place of `:oban`. An invalid name from `current/0` returns
      `{:error, :invalid_binding_name}` on enqueue.
    * `:queue` (default `:ash_hooks`), `:timeout` (35,000 ms), and
      `:max_attempts` (20): Oban Worker options. The job timeout must be
      greater than `:attempt_timeout + :finalization_allowance`, and Oban's
      `:max_attempts` must exceed `:delivery_max_attempts`: error-class
      results (attempt timeout, driver crash, endpoint read errors) consume
      Oban executions in step with row attempts while snooze-class results
      consume none, so only the row ceiling may decide dead-letter.
    * `:attempt_timeout` (25,000 ms) and `:finalization_allowance` (5,000 ms):
      the driver deadline and extra send-lease interval. The attempt budget
      includes endpoint lookup, secret resolution, signing, destination and
      DNS checks, HTTP, and result persistence. A literal `:http_opts`
      `timeout:` must stay below `:attempt_timeout` (the macro refuses a
      larger one; an `{m, f, a}` bundle resolves per-perform and cannot be
      compile-checked). Keep application clocks
      synchronized because lease comparisons use the application clock.
    * `:delivery_max_attempts` (default 10), `:base_backoff_seconds` (2),
      `:max_backoff_seconds` (3600), `:retry_after_cap_seconds` (86_400):
      the row-driven retry policy. Every budget option must be a positive
      integer and `:max_backoff_seconds` at least `:base_backoff_seconds`.
      For direct `AshHooks.Delivery.run/2` calls,
      `:delivery_max_attempts` becomes `:max_attempts`; the other retry option
      names and defaults are unchanged. Omitted worker options use these defaults;
      explicit `nil` budgets are rejected. Direct runner retry options use the
      defaults when omitted or `nil`. The `Retry-After` cap is
      the maximum delay a receiver can request on each attempt. A large
      `Retry-After` can keep a delivery and its job pending for up to the cap
      on each attempt. The default permits 24 hours per attempt.
      Lower the cap when failures need to reach the attempt
      limit sooner. The cap does not alter exponential backoff.
    * `:runtime_config` (`{module, function}`, optional): resolves the
      worker-timing options PER PERFORM: `f(job_args) :: keyword()` returns
      overrides for `:delivery_max_attempts`, `:base_backoff_seconds`,
      `:max_backoff_seconds`, `:retry_after_cap_seconds`, `:attempt_timeout`,
      and `:finalization_allowance`, merged over the compiled defaults (the
      compiled values are defaults; overrides may be lower or higher while
      staying within the compiled job timeout and attempt limits). The Oban job
      `:timeout` and `:max_attempts` stay compile-time (they are Oban Worker
      options baked into the generated module), so the compile-time misfit
      checks re-run at runtime against every resolved set: an override that
      overruns the baked job envelope, meets or exceeds the Oban attempt
      ceiling, is not a positive integer, inverts the backoff ladder,
      collides a literal `:http_opts` `timeout:` with a lowered
      `:attempt_timeout`, or names an unknown key fails
      `perform/1` with `{:error, {:invalid_runtime_config, reason}}` BEFORE
      any delivery work; the row is untouched, Oban re-drives the job, and
      a `[:ash_hooks, :worker, :invalid_runtime_config]` telemetry event
      carries the reason. A callback that raises or returns a non-keyword
      is contained the same way (`:callback_failed`). Raise the compiled
      `:timeout`/`:max_attempts` ceilings to the maximum you will ever
      resolve at runtime, then lower per run.

  The generated enqueue uses `fields: [:args]` with the complete delivery
  key, delivery and endpoint resource names, source, route, endpoint/event,
  and tenant keys. Uniqueness has an infinite period over runnable states
  (`available`, `scheduled`, `executing`, and `retryable`). Completed,
  canceled, and discarded jobs therefore permit a later recovery trigger.
  Enqueue succeeds only after Oban returns a persisted runnable job whose
  identity args match the request. Oban.Basic may briefly report a uniqueness
  conflict without the winning job's ID while its advisory-lock peer commits;
  the generated path retries that result for at most twenty 5 ms waits, then
  returns `{:error, :job_not_persisted}`. Before insertion it binds a deferred
  route once with a compare-and-set update; a different stored route returns
  `{:error, :dispatch_route_conflict}`.
  Multitenant jobs store the row's tenant in `args["tenant"]`. The tenant must
  survive Oban's JSON encoding unchanged: strings (UUIDs and slugs) and integers
  do; an atom arrives as a string. Pair a custom `parse_attribute` with
  `tenant_from_attribute` so the stored attribute and job tenant round-trip.
  Use `args->>'tenant'`, the tenant's text form, in the runtime role's job
  policies, alongside separate engine-role policies over all rows of
  `oban_jobs` and `oban_peers`. A tenant-only policy cannot run the queue.
  """

  require Ash.Query

  alias AshHooks.RepoBinding

  @binding_arg :ash_hooks_binding
  @binding_arg_key Atom.to_string(@binding_arg)

  defp maybe_expand(nil, _expand), do: nil
  defp maybe_expand(value, expand), do: expand.(value)

  defp validate_binding!(nil), do: nil

  defp validate_binding!(module) do
    if is_atom(module) and Code.ensure_compiled(module) == {:module, module} and
         Enum.all?(AshHooks.Binding.behaviour_info(:callbacks), fn {name, arity} ->
           function_exported?(module, name, arity)
         end) do
      module
    else
      raise ArgumentError,
            "AshHooks.Worker :binding must implement AshHooks.Binding " <>
              "(current/0, bind/1, and oban/1), got #{inspect(module)}"
    end
  end

  defp validate_redactor(m, f) when is_atom(m) and is_atom(f), do: {m, f}

  defp validate_redactor(m, f), do: raise(ArgumentError, redactor_error(m, f))

  defp validate_positive_budgets!(budgets) do
    Enum.each(budgets, fn {key, value} ->
      unless is_integer(value) and value > 0 do
        raise ArgumentError,
              "AshHooks.Worker #{inspect(key)} must be a positive integer, got #{inspect(value)}"
      end
    end)
  end

  # a literal driver timeout at or above the attempt budget walls off every
  # slow send at the runtime's kill line before the driver's own deadline
  # fires; an {m, f, a} bundle is resolved per-perform and cannot be
  # compile-checked
  defp validate_literal_driver_timeout!(literal, attempt_timeout) do
    case Keyword.get(literal, :timeout) do
      driver_timeout when is_integer(driver_timeout) and driver_timeout >= attempt_timeout ->
        raise ArgumentError,
              "AshHooks.Worker :http_opts timeout (#{driver_timeout}ms) must stay below " <>
                ":attempt_timeout (#{attempt_timeout}ms)"

      _absent_or_below ->
        :ok
    end
  end

  # the destination-validation bypass is the TEST seam for loopback
  # listeners; with it on, the driver's send-time check is the only
  # remaining layer. Refuse to bake it outside :test; a dev/prod worker
  # must not silently lose the adapter's resolve-and-pin. An {m, f, a}
  # bundle resolves per-perform and cannot be compile-checked
  defp validate_literal_destination_bypass!(literal) do
    if Mix.env() != :test and literal[:validate_destination] == false do
      raise ArgumentError,
            "AshHooks.Worker :http_opts validate_destination: false is the test seam for " <>
              "loopback listeners, which would leave the driver's send-time check as the only remaining " <>
              "layer. Refusing to compile it outside :test"
    end
  end

  defp redactor_error(m, f) do
    "AshHooks.Worker :snippet_redactor must be {module, function} " <>
      "(a 1-arity fn is accepted in the delivery config); got {#{inspect(m)}, #{inspect(f)}}"
  end

  defp runtime_config_error(other) do
    "AshHooks.Worker :runtime_config must be {module, function} " <>
      "(f receives the job args and returns a keyword of timing overrides); " <>
      "got #{inspect(other)}"
  end

  defp destination_policy_error(other) do
    "AshHooks.Worker :destination_policy must be {module, function} " <>
      "(f receives the URL and a context map; see AshHooks.DestinationPolicy); " <>
      "got #{inspect(other)}"
  end

  defp transport_error(other) do
    "AshHooks.Worker :transport must be nil or {module, function} " <>
      "(f receives the endpoint record and tenant; a 2-arity function is " <>
      "accepted in the direct delivery config). Got: #{Macro.to_string(other)}"
  end

  # Function literals (`fn ... end`, `&fun/arity`) reach the macro as AST and
  # cannot be baked into the compiled config; refuse them at compile time
  # instead of letting the runtime receive quoted syntax. Literal data passes.
  defp refuse_function_literal!(option, {form, _meta, _args} = ast) when form in [:fn, :&] do
    raise ArgumentError,
          "AshHooks.Worker #{inspect(option)} must be {module, function} or literal data " <>
            "(a function is accepted in the direct delivery config). Got: #{Macro.to_string(ast)}"
  end

  defp refuse_function_literal!(_option, value), do: value

  # ──────────────── the per-perform runtime-config seam ────────────────

  @doc """
  Resolves a worker's delivery config for one perform: when the worker
  declared `runtime_config: {module, function}`, the callback runs with
  the job's args map (string keys, tenant included when the row carries
  one) and its overrides are merged over the compiled defaults. Then
  the compiled-budget misfit checks re-run as runtime validation.

  Returns `{:ok, config}` (the driver-ready keyword list) or
  `{:error, {:invalid_runtime_config, reason}}`, where `reason` is
  `:callback_failed` (a crash or a non-keyword return, contained and never
  raised through), `{:unknown_key, key}`, `:not_positive_integer`,
  `:backoff_inversion`, `:envelope_exceeded` (the resolved attempt
  deadline overruns the baked Oban job timeout, or a literal
  `:http_opts` `timeout:` collides with a lowered `:attempt_timeout`),
  or `:oban_ceiling_exceeded` (the resolved delivery ceiling reaches the
  baked Oban job ceiling; only the row ceiling may decide dead-letter).
  A rejection emits `[:ash_hooks, :worker, :invalid_runtime_config]` and
  leaves the delivery row untouched.
  """
  @spec resolve_config(keyword(), map()) ::
          {:ok, keyword()} | {:error, {:invalid_runtime_config, term()}}
  def resolve_config(config, args) do
    case config[:runtime_config] do
      nil ->
        {:ok, config}

      {module, function} = seam when is_atom(module) and is_atom(function) ->
        resolve_runtime_seam(seam, config, args)

      _invalid ->
        reject_runtime_config({:error, :callback_failed})
    end
  end

  defp resolve_runtime_seam(seam, config, args) do
    with {:ok, overrides} <- runtime_overrides(seam, args),
         :ok <- check_unknown_keys(overrides) do
      merged = merge_runtime_overrides(config, overrides)
      resolve_merged_config(merged)
    else
      {:error, reason} -> reject_runtime_config({:error, reason})
    end
  end

  defp resolve_merged_config(merged) do
    case validate_runtime_budgets(merged) do
      :ok -> {:ok, merged}
      {:error, _reason} = error -> reject_runtime_config(error)
    end
  end

  # the callback runs OUTSIDE the driver's monitor (it must not consume the
  # attempt budget); a raise/exit/throw is contained as an invalid config;
  # the row is untouched and Oban re-drives the trigger
  defp runtime_overrides(seam, args) do
    overrides = apply(elem(seam, 0), elem(seam, 1), [args])

    if Keyword.keyword?(overrides) do
      {:ok, overrides}
    else
      {:error, :callback_failed}
    end
  rescue
    _reason -> {:error, :callback_failed}
  catch
    :exit, _reason -> {:error, :callback_failed}
    :throw, _value -> {:error, :callback_failed}
  end

  # the overridable set, in the WORKER'S option vocabulary; the delivery
  # ceiling maps onto the driver's :max_attempts key
  @runtime_budget_keys ~w(delivery_max_attempts base_backoff_seconds max_backoff_seconds
     retry_after_cap_seconds attempt_timeout finalization_allowance)a

  defp merge_runtime_overrides(config, overrides) do
    Enum.reduce(overrides, config, fn
      {:delivery_max_attempts, value}, config ->
        Keyword.put(config, :max_attempts, value)

      {key, value}, config ->
        Keyword.put(config, key, value)
    end)
  end

  # The compiled tripwires re-run at runtime over the EFFECTIVE values:
  # every overridable key is now runtime data, and a silent misfit here
  # has the same failure class the compile gate closes (stalled rows, a
  # budget wall ahead of the driver deadline, an Oban ceiling deciding
  # dead-letter). The Oban job timeout and ceiling stay the compiled
  # envelope the overrides must fit inside.
  defp validate_runtime_budgets(config) do
    with :ok <- check_runtime_positive(config),
         :ok <- check_runtime_backoff(config),
         :ok <- check_runtime_envelope(config) do
      check_runtime_oban_ceiling(config)
    end
  end

  defp check_unknown_keys(overrides) do
    case Enum.find(overrides, fn {key, _} -> key not in @runtime_budget_keys end) do
      nil -> :ok
      {key, _} -> {:error, {:unknown_key, key}}
    end
  end

  defp check_runtime_positive(config) do
    budgets = [
      attempt_timeout: config[:attempt_timeout],
      finalization_allowance: config[:finalization_allowance],
      max_attempts: config[:max_attempts],
      base_backoff_seconds: config[:base_backoff_seconds],
      max_backoff_seconds: config[:max_backoff_seconds],
      retry_after_cap_seconds: config[:retry_after_cap_seconds]
    ]

    case Enum.find(budgets, fn {_key, value} ->
           not (is_integer(value) and value > 0)
         end) do
      nil -> :ok
      {_key, _value} -> {:error, :not_positive_integer}
    end
  end

  defp check_runtime_backoff(config) do
    if config[:max_backoff_seconds] >= config[:base_backoff_seconds] do
      :ok
    else
      {:error, :backoff_inversion}
    end
  end

  defp check_runtime_envelope(config) do
    attempt_timeout = config[:attempt_timeout]
    allowance = config[:finalization_allowance]

    cond do
      attempt_timeout + allowance >= config[:job_timeout] ->
        {:error, :envelope_exceeded}

      literal_http_timeout(config) >= attempt_timeout ->
        {:error, :envelope_exceeded}

      true ->
        :ok
    end
  end

  # the compile-time literal check re-runs against the EFFECTIVE attempt
  # budget: a runtime override may lower :attempt_timeout beneath a baked
  # literal driver timeout, walling slow sends off at the runtime's kill
  # line. An {m, f, a} bundle resolves later and stays unchecked (the
  # compiled posture's documented caveat).
  defp literal_http_timeout(config) do
    case config[:http_opts] do
      literal when is_list(literal) -> Keyword.get(literal, :timeout, 0)
      _mfa_or_nil -> 0
    end
  end

  defp check_runtime_oban_ceiling(config) do
    if config[:oban_max_attempts] > config[:max_attempts] do
      :ok
    else
      {:error, :oban_ceiling_exceeded}
    end
  end

  defp reject_runtime_config({:error, reason}) do
    :telemetry.execute(
      [:ash_hooks, :worker, :invalid_runtime_config],
      %{},
      %{reason: classify_rejection(reason)}
    )

    {:error, {:invalid_runtime_config, reason}}
  end

  # the event's reason is the fixed validation vocabulary; a contained
  # callback failure's arbitrary term never rides the metadata
  defp classify_rejection({:unknown_key, _key}), do: "unknown_key"
  defp classify_rejection(reason) when is_atom(reason), do: Atom.to_string(reason)

  @doc false
  def bind_route(delivery, route, tenant) do
    unbound_route = AshHooks.OutboundBinding.unbound_route()

    case delivery.dispatch_route do
      ^route ->
        {:ok, delivery}

      ^unbound_route ->
        bind_unbound_route(delivery, route, tenant, unbound_route)

      _other ->
        {:error, :dispatch_route_conflict}
    end
  end

  defp bind_unbound_route(delivery, route, tenant, unbound_route) do
    AshHooks.Phase.bulk(
      delivery.__struct__
      |> Ash.Query.do_filter(AshHooks.PrimaryKey.filter(delivery))
      |> Ash.Query.filter(dispatch_route == ^unbound_route),
      tenant,
      &Ash.bulk_update(&1, :bind_dispatch_route, %{dispatch_route: route},
        authorize?: false,
        return_records?: true,
        return_errors?: true,
        strategy: [:atomic],
        tenant: tenant
      )
    )
    |> bind_route_result(delivery, route, tenant)
  end

  defp bind_route_result(%Ash.BulkResult{} = result, delivery, route, tenant) do
    cond do
      result.status == :success and match?([_], result.records) ->
        {:ok, hd(result.records)}

      result.status == :success and result.records == [] ->
        reload_bound_route(delivery, route, tenant)

      true ->
        {:error, List.first(result.errors || []) || result}
    end
  end

  defp reload_bound_route(delivery, route, tenant) do
    with {:ok, updated} <-
           AshHooks.Phase.run(
             delivery.__struct__
             |> Ash.Query.do_filter(AshHooks.PrimaryKey.filter(delivery)),
             tenant,
             &Ash.read_one(&1, authorize?: false, tenant: tenant)
           ) do
      case updated do
        %{dispatch_route: ^route} -> {:ok, updated}
        _ -> {:error, :dispatch_route_conflict}
      end
    end
  end

  @doc false
  def enqueue_binding(nil, oban), do: {:ok, oban, %{}}

  def enqueue_binding(binding, _oban) do
    name = binding.current()

    if valid_binding_name?(name),
      do: {:ok, binding.oban(name), %{@binding_arg_key => name}},
      else: {:error, :invalid_binding_name}
  end

  defp valid_binding_name?(name) do
    is_binary(name) and name != "" and String.valid?(name) and not String.contains?(name, <<0>>)
  end

  @doc false
  def perform_job(binding, config, outbox, args) do
    case Map.fetch(args, @binding_arg_key) do
      :error -> run_job(config, outbox, args, nil)
      {:ok, name} -> run_bound_job(binding, name, config, outbox, args)
    end
  end

  defp run_bound_job(binding, name, config, outbox, args) do
    if binding && valid_binding_name?(name) do
      resources = [config[:deliveries], config[:endpoints], config[:attempts]]

      resources =
        if args["kind"] == "fanout" and outbox do
          resources ++ AshHooks.Outbox.dispatch_resources(outbox)
        else
          resources
        end

      repositories = RepoBinding.capture_running() ++ RepoBinding.capture(resources)
      host_binding = {binding, name}

      try do
        case RepoBinding.bind(host_binding) do
          :ok -> run_job(config, outbox, args, host_binding)
          {:error, :unknown_binding} -> {:cancel, :unknown_binding}
          {:error, :binding_failed} = error -> error
        end
      after
        RepoBinding.apply(repositories)
      end
    else
      {:cancel, :unknown_binding}
    end
  end

  defp run_job(_config, outbox, %{"kind" => "fanout"} = args, binding),
    do: perform_fanout(outbox, args, binding)

  defp run_job(config, _outbox, args, binding) do
    with {:ok, config} <- resolve_config(config, args) do
      AshHooks.Delivery.run(args, Keyword.put(config, :repo_binding, binding))
    end
  end

  defmacro __using__(opts) do
    # resolved at macro time: `use Oban.Worker` needs literal options,
    # and the config is baked into the host module as a compile-time term.
    # Module-valued options arrive as alias or `__MODULE__` AST; expand them
    # against the CALLER so the baked config holds modules, not quoted AST.
    caller = __CALLER__

    expand = fn
      {:__aliases__, _, _} = ast -> Macro.expand(ast, caller)
      {:__MODULE__, _, context} = ast when is_atom(context) -> Macro.expand(ast, caller)
      other -> other
    end

    oban_opts = [
      queue: Keyword.get(opts, :queue, :ash_hooks),
      max_attempts: Keyword.get(opts, :max_attempts, 20)
    ]

    job_timeout = Keyword.get(opts, :timeout, 35_000)
    attempt_timeout = Keyword.get(opts, :attempt_timeout, 25_000)
    finalization_allowance = Keyword.get(opts, :finalization_allowance, 5_000)
    oban_max_attempts = Keyword.get(opts, :max_attempts, 20)
    delivery_max_attempts = Keyword.get(opts, :delivery_max_attempts, 10)
    base_backoff = Keyword.get(opts, :base_backoff_seconds, 2)
    max_backoff = Keyword.get(opts, :max_backoff_seconds, 3600)
    retry_after_cap = Keyword.get(opts, :retry_after_cap_seconds, 86_400)

    # compiled budget tripwires: these are related budgets, and a silent
    # misfit either stalls rows or walls off every slow send; refuse at
    # compile time, where every value but an MFA-resolved http_opts is
    # in hand
    validate_positive_budgets!(
      attempt_timeout: attempt_timeout,
      finalization_allowance: finalization_allowance,
      delivery_max_attempts: delivery_max_attempts,
      timeout: job_timeout,
      max_backoff_seconds: max_backoff,
      base_backoff_seconds: base_backoff,
      retry_after_cap_seconds: retry_after_cap
    )

    if job_timeout <= attempt_timeout + finalization_allowance do
      raise ArgumentError,
            "AshHooks.Worker :timeout must exceed :attempt_timeout plus :finalization_allowance"
    end

    if max_backoff < base_backoff do
      raise ArgumentError,
            "AshHooks.Worker :max_backoff_seconds must be at least :base_backoff_seconds"
    end

    # error-class results (attempt timeout, driver crash, endpoint read
    # errors) consume Oban executions in step with row attempts while
    # snooze-class results consume none, so Oban's ceiling must sit above
    # the row ceiling; only the row ceiling may decide dead-letter
    if oban_max_attempts <= delivery_max_attempts do
      raise ArgumentError,
            "AshHooks.Worker :max_attempts (the Oban job ceiling) must exceed " <>
              ":delivery_max_attempts (the row-owned retry ceiling)"
    end

    resolver = Keyword.get(opts, :secret_resolver)

    if Application.get_env(:ash_hooks, :key_material) == :custody_only and resolver do
      raise ArgumentError, "key_material: :custody_only refuses worker secret_resolver"
    end

    resolver =
      case resolver do
        nil -> nil
        {module, function} -> {expand.(module), function}
      end

    destination_policy =
      case Keyword.get(opts, :destination_policy) do
        nil ->
          nil

        # the module half arrives as alias AST; expand against the caller
        # (the secret_resolver precedent)
        {m, f} = pair ->
          case {expand.(m), f} do
            {module, function} when is_atom(module) and is_atom(function) ->
              {module, function}

            _malformed ->
              raise ArgumentError, destination_policy_error(pair)
          end

        other ->
          raise ArgumentError, destination_policy_error(other)
      end

    runtime_config =
      case Keyword.get(opts, :runtime_config) do
        nil ->
          nil

        # the module half arrives as alias AST; expand against the caller
        # (the secret_resolver precedent); anything that does not resolve
        # to a module atom is the malformed shape, fail-closed at compile
        {m, f} = pair ->
          case {expand.(m), f} do
            {module, function} when is_atom(module) and is_atom(function) ->
              {module, function}

            _malformed ->
              raise ArgumentError, runtime_config_error(pair)
          end

        other ->
          raise ArgumentError, runtime_config_error(other)
      end

    http_opts =
      case Keyword.get(opts, :http_opts) do
        {:{}, _, [m, f, a]} when is_atom(f) and is_list(a) -> {expand.(m), f, a}
        other -> other
      end

    case http_opts do
      literal when is_list(literal) ->
        validate_literal_driver_timeout!(literal, attempt_timeout)
        validate_literal_destination_bypass!(literal)

      _mfa_or_nil ->
        :ok
    end

    worker_module = caller.module
    dispatch_route = AshHooks.OutboundBinding.named_route(worker_module, :enqueue)

    snippet_redactor =
      case Keyword.get(opts, :snippet_redactor) do
        nil ->
          nil

        # the module half arrives as alias AST; expand against the caller
        # (the secret_resolver precedent)
        {m, f} when is_atom(f) ->
          validate_redactor(expand.(m), f)

        other ->
          raise ArgumentError,
                "AshHooks.Worker :snippet_redactor must be {module, function} " <>
                  "(a 1-arity fn is accepted in the delivery config); got #{inspect(other)}"
      end

    delivery_config =
      [
        deliveries: expand.(Keyword.fetch!(opts, :deliveries)),
        endpoints: expand.(Keyword.fetch!(opts, :endpoints)),
        attempts: maybe_expand(Keyword.get(opts, :attempts), expand),
        transport:
          case Keyword.get(opts, :transport) do
            # the module half arrives as alias AST; expand, then check both
            {m, f} = pair ->
              case {expand.(m), f} do
                {module, function} when is_atom(module) and is_atom(function) ->
                  {module, function}

                _malformed ->
                  raise ArgumentError, transport_error(pair)
              end

            nil ->
              nil

            # a function literal arrives as AST and cannot be baked into the
            # compiled config; it would reach the runtime as data and silently
            # keep the HTTP adapter
            other ->
              raise ArgumentError, transport_error(other)
          end,
        secret_resolver: resolver,
        retryable_statuses: retryable_statuses!(Keyword.get(opts, :retryable_statuses)),
        delivery_headers:
          case Keyword.get(opts, :delivery_headers) do
            {m, f} when is_atom(f) -> {expand.(m), f}
            other -> refuse_function_literal!(:delivery_headers, other)
          end,
        certificate_pin:
          case Keyword.get(opts, :certificate_pin) do
            {m, f} when is_atom(f) -> {expand.(m), f}
            other -> refuse_function_literal!(:certificate_pin, other)
          end,
        snippet_redactor: snippet_redactor,
        tenant_aware_secrets: Keyword.get(opts, :tenant_aware_secrets, false),
        http: maybe_expand(Keyword.get(opts, :http), expand),
        # the adapter-opts seam (timeout overrides, :cacerts private-CA
        # bundles). Compile-time LITERALS bake as-is; anything computed
        # must arrive as {m, f, a} and is applied per-perform (a macro-time
        # function call would otherwise bake as unevaluated AST)
        http_opts: http_opts,
        attempt_timeout: attempt_timeout,
        finalization_allowance: finalization_allowance,
        dispatch_route: dispatch_route,
        # the runtime-config seam (per-perform overrides) and the baked
        # envelope those overrides must fit inside; the compile-time misfit
        # checks re-run against every resolved set
        runtime_config: runtime_config,
        destination_policy: destination_policy,
        job_timeout: job_timeout,
        oban_max_attempts: oban_max_attempts,
        max_attempts: delivery_max_attempts,
        base_backoff_seconds: base_backoff,
        max_backoff_seconds: max_backoff,
        retry_after_cap_seconds: retry_after_cap
      ]
      |> Macro.escape()

    oban_instance = maybe_expand(Keyword.get(opts, :oban, Oban), expand)
    outbox = maybe_expand(Keyword.get(opts, :outbox), expand)
    binding = opts |> Keyword.get(:binding) |> maybe_expand(expand) |> validate_binding!()

    delivery_unique_keys =
      ~w(delivery_pk delivery_resource endpoint_resource endpoint_id event_uuid dispatch_source
         dispatch_route tenant)a

    delivery_unique_keys =
      if binding, do: delivery_unique_keys ++ [@binding_arg], else: delivery_unique_keys

    quote do
      unless Code.ensure_loaded?(Oban) do
        raise ArgumentError,
              "AshHooks.Worker requires Oban. Add Oban to the application's dependencies; " <>
                "it is optional in ash_hooks."
      end

      use Oban.Worker, unquote(oban_opts)

      # the job timeout (a stalled peer must not occupy a worker slot
      # forever; OSS Oban's default is :infinity)
      @impl Oban.Worker
      def timeout(_job), do: unquote(job_timeout)

      @ash_hooks_delivery_config unquote(delivery_config)
      @ash_hooks_oban unquote(oban_instance)
      @ash_hooks_outbox unquote(outbox)
      @ash_hooks_binding unquote(binding)

      @impl Oban.Worker
      def perform(%Oban.Job{args: args}) do
        AshHooks.Worker.perform_job(
          @ash_hooks_binding,
          @ash_hooks_delivery_config,
          @ash_hooks_outbox,
          args
        )
      end

      @doc "Schedules one committed publication's fanout using the configured Oban instance."
      @spec enqueue_fanout(Ash.Resource.Record.t(), term()) :: :ok | {:error, term()}
      def enqueue_fanout(publication, tenant) do
        if publication.__struct__ == @ash_hooks_outbox do
          enqueue_publication(publication, tenant)
        else
          {:error, :unknown_source}
        end
      end

      defp enqueue_publication(publication, tenant) do
        with {:ok, oban, binding_args} <-
               AshHooks.Worker.enqueue_binding(@ash_hooks_binding, @ash_hooks_oban) do
          args =
            %{
              "kind" => "fanout",
              "outbox_resource" => Atom.to_string(publication.__struct__),
              "event_uuid" => publication.event_uuid,
              "tenant" => tenant,
              "dispatch_source" => publication.dispatch_source,
              "dispatch_route" => publication.dispatch_route
            }
            |> Map.reject(fn {_key, value} -> is_nil(value) end)
            |> Map.merge(binding_args)

          changeset =
            __MODULE__.new(args,
              unique: [
                fields: [:args],
                period: :infinity,
                states: [:available, :scheduled, :executing, :retryable]
              ]
            )

          insert_durably(oban, changeset, args, 20)
        end
      end

      # The enqueue seam (`enqueue: {__MODULE__, :enqueue}`) suppresses a
      # duplicate runnable job for the same delivery identity. Terminal jobs
      # do not block a later recovery enqueue. Multitenant deliveries carry
      # their row tenant in the args (read off the multitenancy attribute;
      # Ash itself set it from the dispatch tenant at create); single-tenant
      # rows serialize no tenant key at all.
      def enqueue(delivery, _event) do
        expected_route = unquote(dispatch_route)
        tenant = AshHooks.Tenancy.from_row(delivery)

        with {:ok, oban, binding_args} <-
               AshHooks.Worker.enqueue_binding(@ash_hooks_binding, @ash_hooks_oban),
             {:ok, delivery} <- AshHooks.Worker.bind_route(delivery, expected_route, tenant) do
          args =
            %{
              delivery_pk: AshHooks.PrimaryKey.encode(delivery),
              delivery_resource: Atom.to_string(delivery.__struct__),
              endpoint_resource: Atom.to_string(@ash_hooks_delivery_config[:endpoints]),
              endpoint_id: to_string(delivery.endpoint_id),
              event_uuid: delivery.event_uuid,
              dispatch_source: delivery.dispatch_source,
              dispatch_route: delivery.dispatch_route,
              tenant: tenant
            }
            |> Enum.reject(fn {_key, value} -> is_nil(value) end)
            |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
            |> Map.merge(binding_args)

          changeset =
            __MODULE__.new(args,
              unique: [
                fields: [:args],
                keys: unquote(delivery_unique_keys),
                period: :infinity,
                states: [:available, :scheduled, :executing, :retryable]
              ]
            )

          insert_durably(oban, changeset, args, 20)
        end
      end

      defp insert_durably(oban, changeset, expected, retries_left) do
        result =
          AshHooks.Phase.run(@ash_hooks_delivery_config[:deliveries], expected["tenant"], fn ->
            Oban.insert(oban, changeset)
          end)

        case result do
          {:ok, %Oban.Job{} = job} ->
            if job.conflict? == true and not job_persisted?(job) and retries_left > 0 do
              Process.sleep(5)
              insert_durably(oban, changeset, expected, retries_left - 1)
            else
              durable_admission(job, expected)
            end

          {:error, reason} ->
            {:error, reason}
        end
      end

      # Oban.Job.t() omits the unsaved uniqueness-conflict case (id: nil).
      # Read the map in a helper so consumer type checks retain that runtime case.
      defp job_persisted?(job), do: not is_nil(Map.get(job, :id))

      defp durable_admission(%Oban.Job{state: state, args: args} = job, expected) do
        cond do
          not job_persisted?(job) ->
            {:error, :job_not_persisted}

          state in ["available", "scheduled", "executing", "retryable"] ->
            if Map.take(args, Map.keys(expected)) == expected do
              :ok
            else
              {:error, :job_identity_mismatch}
            end

          true ->
            {:error, :job_not_runnable}
        end
      end
    end
  end

  @doc false
  def perform_fanout(outbox, args, binding \\ nil)

  def perform_fanout(nil, _args, _binding), do: {:cancel, :unknown_source}

  def perform_fanout(outbox, %{"outbox_resource" => resource, "event_uuid" => id} = args, binding)
      when is_binary(id) and byte_size(id) > 0 do
    if Atom.to_string(outbox) == resource do
      case AshHooks.fanout(outbox, id, tenant: args["tenant"], repo_binding: binding) do
        result when result in [:done, :busy, :stale] -> :ok
        :missing -> {:cancel, :publication_missing}
        :failed -> {:cancel, :publication_failed}
        {:pending, _reason} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      {:cancel, :unknown_source}
    end
  end

  def perform_fanout(_outbox, _args, _binding), do: {:cancel, :invalid_event}

  defp retryable_statuses!(statuses) do
    resolved =
      if is_list(statuses) do
        Enum.map(statuses, fn
          {:.., _, [first, last]} when is_integer(first) and is_integer(last) ->
            Range.new(first, last)

          value ->
            value
        end)
      else
        statuses
      end

    case AshHooks.Delivery.validate_retryable_statuses(resolved) do
      :ok ->
        resolved

      {:error, _} ->
        raise ArgumentError,
              "AshHooks.Worker :retryable_statuses must be a literal list of HTTP status integers or ranges"
    end
  end
end
