# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshHooks.Plug do
    @moduledoc """
    Optional Plug adapter for the synchronous inbound webhook pipeline.

    Captures exact raw request bytes and drives the request through ingress.
    Legacy routes resolve the source and consult the provider's optional
    handshake before checking the method. Durable and signed-timestamp routes
    check the method before ingress resolves the source. Every answer is sent and the
    connection halted. Plug must be installed by the host; this module is
    absent when Plug is unavailable.

    Configure `AshHooks.BodyReader` on the endpoint's `Plug.Parsers`, then
    `forward` a webhook route to this plug from the router, outside
    browser/session/CSRF pipelines: with `:source` for a fixed source on a
    single-tenant ledger, or with `:resolve` for a scoped or multitenant one. The
    [Mounting the plug](receive-http.md#mounting-the-plug)
    section shows both in a Phoenix endpoint and router; the test suite compiles
    and runs those examples as written.

    `:resolve` is called with the conn followed by its configured arguments.
    It must return `{:ok, %{source: atom}}`, optionally including `:tenant`,
    `:scope`, `:connection`, and opaque `:host_context` for ingress, and
    `:route_binding` for verification-first routes, and `:signature_header`, which
    overrides the plug option of that name for the resolved source. Look up stored endpoint records;
    never trust a path string as a module or tenant. `{:error, :not_found}`
    answers 404 and `{:error, :unavailable}` answers 503, with no ledger write.

    Options (validated by `init/1` without resource introspection):

      * `:resource`: required ledger module carrying `AshHooks.InboundDelivery`.
      * Exactly one of `:source` (inbound name atom for a fixed single-tenant
        route) or `:resolve` (`{module, function, args}`).
      * `:request_uri`: `nil` (default, no URI in ctx), a public base URL
        string, or an MFA called with the conn to return the full public URI.
        A base has trailing slashes trimmed and the original request path and
        query appended. The conn's host, scheme and port are never used.
      * `:methods`: uppercase HTTP method strings, default `["POST"]`.
        On legacy routes, a provider handshake is consulted before a 405
        refusal with `allow`.
      * `:length`: positive total body limit, default 8,000,000 bytes;
        `:read_length`: positive socket read size, default 1,000,000 bytes;
        `:read_timeout`: socket read timeout, default 15,000 milliseconds.
        These apply only to reads made by this plug. Configure preceding
        parsers' limits separately.
      * `:respond`: optional MFA called with the exact ingest outcome,
        returning `{status, headers, body}` or `:default`.
      * `:refuse`: optional MFA called with `:not_found`, `:unavailable`,
        `:method_not_allowed`, `:too_large`, or `:body_consumed`, returning
        `{headers, body}` or `:default`. Status stays fixed. Required `allow`
        and `retry-after` headers win over conflicting host headers.
      * `:retry_after`: positive seconds, default 60, for `retry-after` on
        resolver unavailability and every 503 from `default_response/2`.
      * `:signature_header`: lowercase request header name, default `nil`.
        Its value becomes `ctx.signature` for providers whose
        `signature_source/0` is `:header`, the default for a provider written
        directly against `AshHooks.Provider`. A request with no such header,
        or with more than one line of it, carries no signature and is refused
        as unsigned (400). With `ingress_tracking :on`, ingress may store a
        rejection row.

    All MFAs receive their configured arguments after the request/outcome/reason.
    Response headers use lowercase names, as required by Plug.

    Cached bytes from `AshHooks.BodyReader.raw_body/1` take priority. A host's
    own endpoint reader can supply the complete exact bytes through
    `AshHooks.BodyReader.put_raw_body/2`, without a second read. Otherwise the
    plug reads and accumulates chunks up to `:length` (413 on overflow). An
    empty read with a positive declared content-length means a parser consumed
    the body without `AshHooks.BodyReader`: answer 500, log the configuration
    fix once, and write nothing. Parsed params are never re-encoded.

    On legacy declarations, `AshHooks.Provider.handshake/2` dispatches a
    provider's optional `handshake/1` before method and signature checks.
    A handshake response writes nothing. Protected routes verify deliveries
    without calling the legacy handshake. Response precedence is
    provider `response/1`, then `:respond`, then `default_response/2`;
    `:default` falls through each policy. Protected source lookup errors use
    the pinned provider when configured, followed by the host and default
    policies. Plug refusals and retired routes use their fixed response paths.
    Custom provider or host 503s own their headers. Protected replay storage
    failures take the default retry response.

    Configured providers (`use AshHooks.Provider, verify: [...]`) extract their
    signature from request headers or the body and need no `:signature_header`.
    A provider whose signature source is `:header` reads only `ctx.signature`;
    name its header with `:signature_header`, here or from the resolver.
    `AshHooks.Ingress.ingest/4` remains available for lower-level composition.
    """

    @behaviour Plug
    require Logger

    alias AshHooks.{BodyReader, Info, Ingress, Provider, VerificationKeys}
    alias AshHooks.Errors.Invalid.{InvalidSignature, MalformedPayload, StaleTimestamp}
    alias AshHooks.Errors.Invalid.{KeyKindMismatch, UnknownKey, UnknownSource}
    alias AshHooks.Errors.Unknown.ReplayStoreUnavailable
    alias AshHooks.Inbound.MemberDelivery
    alias AshHooks.Ingress.BatchResult
    alias Plug.Conn.Query

    @mfa {:tuple, [:atom, :atom, {:list, :any}]}
    @options [
      resource: [type: :atom, required: true],
      source: [type: :atom],
      resolve: [type: @mfa],
      request_uri: [type: {:or, [nil, :string, @mfa]}, default: nil],
      methods: [type: {:list, {:custom, __MODULE__, :validate_method, []}}, default: ["POST"]],
      length: [type: :pos_integer, default: 8_000_000],
      read_length: [type: :pos_integer, default: 1_000_000],
      read_timeout: [type: :timeout, default: 15_000],
      respond: [type: @mfa],
      refuse: [type: @mfa],
      retry_after: [type: :pos_integer, default: 60],
      signature_header: [type: {:or, [nil, {:custom, __MODULE__, :validate_header, []}]}]
    ]
    @refusal_statuses %{
      not_found: 404,
      unavailable: 503,
      method_not_allowed: 405,
      too_large: 413,
      body_consumed: 500
    }

    @impl true
    def init(options) do
      options = Spark.Options.validate!(options, @options)

      source? = not is_nil(options[:source])
      resolver? = Keyword.has_key?(options, :resolve)

      if source? == resolver? do
        raise Spark.Options.ValidationError,
          message: "expected exactly one of :source or :resolve"
      end

      if source?, do: options, else: Keyword.delete(options, :source)
    end

    @doc false
    def validate_method(method) do
      if is_binary(method) and Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9A-Z]+\z/, method),
        do: {:ok, method},
        else: {:error, "expected an uppercase HTTP method string"}
    end

    @doc false
    def validate_header(name) do
      if is_binary(name) and Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9a-z]+\z/, name),
        do: {:ok, name},
        else: {:error, "expected a lowercase HTTP header name string"}
    end

    @impl true
    def call(conn, options) do
      started = System.monotonic_time()

      case resolve(conn, options) do
        {:ok, context} ->
          receive_body(conn, context, options, started)

        {:error, reason} ->
          refuse(conn, reason, options)
      end
    end

    defp receive_body(conn, context, options, started) do
      inbound = Info.inbound(options[:resource], context.source)
      capture = capture_options(options, inbound, started)

      case raw_body(conn, capture) do
        {:ok, raw, conn} -> deliver(conn, raw, context, inbound, options, started)
        {:error, reason, conn} -> capture_refusal(conn, reason, inbound, options)
      end
    end

    defp capture_options(options, %{delivery: {:members, _}} = inbound, started) do
      body_limit =
        case inbound.verification_keys do
          {:remote, _} -> VerificationKeys.profile(options[:resource], inbound).max_body_bytes
          _ -> 1_048_576
        end

      options
      |> Keyword.update!(:length, &min(&1, body_limit))
      |> Keyword.put(:deadline, MemberDelivery.deadline(inbound, started))
    end

    defp capture_options(options, %{verification_keys: {:remote, _}} = inbound, started) do
      profile = VerificationKeys.profile(options[:resource], inbound)
      deadline = VerificationKeys.deadline(profile, started)

      options
      |> Keyword.update!(:length, &min(&1, profile.max_body_bytes))
      |> Keyword.put(:deadline, deadline)
    end

    defp capture_options(options, %{source_resolution: {:verified, _}}, _started),
      do: Keyword.update!(options, :length, &min(&1, 1_048_576))

    defp capture_options(options, _inbound, _started), do: options

    defp capture_refusal(conn, :unavailable, %{delivery: {:members, _}}, options),
      do: answer(conn, protocol_response(503, :dependency_unavailable, options))

    defp capture_refusal(conn, :too_large, %{delivery: {:members, _}}, options),
      do: answer(conn, protocol_response(413, :malformed_payload, options))

    defp capture_refusal(conn, reason, _inbound, options), do: refuse(conn, reason, options)

    @doc """
    Maps an ingest outcome to `{status, headers, body}` using validated plug
    options returned by `init/1`. A host `:respond` policy may call this function
    explicitly with the same options.

    Terminal rows (`:processed`, `:failed_permanent`, `:superseded`) get 200;
    other successful ledger outcomes get 500 to request a sender retry. Typed
    invalid-signature, stale-timestamp and malformed-payload errors get 400.
    `UnknownSource` gets 404; `KeyKindMismatch` and `UnknownKey` get 500.
    `KeyUnavailable` and unrecognized failures get 503 with `retry-after`
    from `options[:retry_after]`.
    All default bodies are empty. Custom policies' responses are never amended.
    """
    @spec default_response(Provider.ingest_outcome(), keyword()) :: Provider.http_response()
    def default_response(outcome, options) do
      case outcome do
        {:ok, _, %{status: status}} when status in [:processed, :failed_permanent, :superseded] ->
          {200, [], ""}

        {:ok, _, _} ->
          {500, [], ""}

        {:error, %error{}} when error in [InvalidSignature, StaleTimestamp, MalformedPayload] ->
          {400, [], ""}

        {:error, %UnknownSource{}} ->
          {404, [], ""}

        {:error, %error{}} when error in [KeyKindMismatch, UnknownKey] ->
          {500, [], ""}

        {:error, %ReplayStoreUnavailable{}} ->
          {503, [{"webhook-error-code", "dependency_unavailable"} | retry_header(options)], ""}

        _ ->
          {503, retry_header(options), ""}
      end
    end

    defp resolve(conn, options) do
      case options[:resolve] do
        nil -> {:ok, %{source: options[:source]}}
        {module, function, args} -> apply(module, function, [conn | args])
      end
    end

    defp deliver(conn, raw, context, %{delivery: {:members, _}} = inbound, options, started) do
      if conn.method in options[:methods] do
        ctx = request_context(conn, context, options)
        outcome = Ingress.ingest_batch(options[:resource], context.source, raw, ctx, started)
        answer(conn, batch_response(inbound, outcome, options, started))
      else
        refuse(conn, :method_not_allowed, options)
      end
    end

    defp deliver(
           conn,
           raw,
           context,
           %{verification_keys: {:remote, _}} = inbound,
           options,
           started
         ),
         do: deliver_authenticated(conn, raw, context, inbound, options, started)

    defp deliver(
           conn,
           raw,
           context,
           %{source_resolution: {:verified, _}} = inbound,
           options,
           started
         ),
         do: deliver_authenticated(conn, raw, context, inbound, options, started)

    defp deliver(conn, raw, context, inbound, options, _started) do
      case inbound do
        %{replay_protection: :retired} ->
          answer(conn, default_response({:error, UnknownSource.exception([])}, options))

        %{replay_protection: mode, provider: provider} when mode != :legacy ->
          deliver_request(conn, raw, context, provider, options, :protected)

        _ ->
          deliver_legacy(conn, raw, context, inbound, options)
      end
    end

    defp deliver_authenticated(conn, raw, context, inbound, options, started) do
      if conn.method in options[:methods] do
        ctx = request_context(conn, context, options)

        {provider, outcome} =
          Ingress.ingest_with_source(options[:resource], context.source, raw, ctx, started)

        answer(conn, authenticated_response(inbound, provider, outcome, options))
      else
        refuse(conn, :method_not_allowed, options)
      end
    end

    defp remote_response(_provider, {:error, reason}, options) do
      {status, code} =
        case reason do
          %InvalidSignature{} -> {400, :invalid_signature}
          %StaleTimestamp{} -> {400, :stale_timestamp}
          %MalformedPayload{} -> {400, :malformed_payload}
          %UnknownSource{} -> {404, :unknown_source}
          _ -> {503, :dependency_unavailable}
        end

      protocol_response(status, code, options)
    end

    defp remote_response(provider, outcome, options), do: response(provider, outcome, options)

    defp authenticated_response(
           %{verified_control: {:confirm_subscription, _}},
           _provider,
           {:ok, _,
            %{
              status: status,
              external_event_id: "x509-control-sha256:v1:" <> _,
              payload: %{"confirmation_reference" => _}
            }},
           _options
         )
         when status in [:received, :claimed, :failed_retryable],
         do: {200, [], ""}

    defp authenticated_response(inbound, provider, outcome, options) do
      response = remote_response(provider, outcome, options)
      receipt_response(inbound, outcome, response, options)
    end

    defp receipt_response(
           %{payload_retention: :none},
           {:ok, _, %{status: status}},
           {http_status, _, _},
           options
         )
         when status in [:received, :claimed, :failed_retryable] and http_status in 200..299,
         do: protocol_response(503, :dependency_unavailable, options)

    defp receipt_response(_inbound, _outcome, response, _options), do: response

    defp protocol_response(status, code, options) do
      headers = if status == 503, do: retry_header(options), else: []
      {status, [{"webhook-error-code", Atom.to_string(code)} | headers], ""}
    end

    defp batch_response(inbound, outcome, options, started) do
      default = default_batch_response(outcome, options)
      deadline = MemberDelivery.deadline(inbound, started)

      with true <- function_exported?(inbound.provider, :response_batch, 1),
           :ok <- VerificationKeys.remaining(deadline),
           {status, headers, body} <-
             MemberDelivery.run([], deadline, fn _progress ->
               inbound.provider.response_batch(outcome)
             end) do
        merge_batch_response(default, {status, headers, body})
      else
        _ -> default
      end
    end

    defp default_batch_response({:error, _} = outcome, options),
      do: remote_response(nil, outcome, options)

    defp default_batch_response({:ok, %BatchResult{reason: nil}}, _options), do: {200, [], ""}

    defp default_batch_response({:ok, %BatchResult{reason: reason}}, options) do
      status =
        case reason do
          :dependency_unavailable -> 503
          :unknown_source -> 404
          _invalid -> 400
        end

      protocol_response(status, reason, options)
    end

    defp merge_batch_response({status, required, _}, {status, headers, body}) do
      headers =
        Enum.reject(headers, fn {name, _} ->
          name in ["request-id", "webhook-error-code", "retry-after"]
        end)

      {status, headers ++ required, body}
    end

    defp merge_batch_response(default, _response), do: default

    defp deliver_legacy(conn, raw, context, inbound, options) do
      case Ingress.resolve_source(options[:resource], context.source, Map.to_list(context)) do
        {:ok, resolved} ->
          deliver_resolved(
            conn,
            raw,
            Map.put(context, :resolved_source, resolved),
            resolved.provider,
            options
          )

        {:error, error} ->
          provider = if inbound, do: inbound.provider

          record_source? = inbound != nil and inbound.source_record != nil

          if match?(%UnknownSource{}, error) and record_source? do
            answer(conn, default_response({:error, error}, options))
          else
            deliver_resolved(conn, raw, context, provider, options)
          end
      end
    end

    defp deliver_resolved(conn, raw, context, provider, options) do
      request = %{
        method: conn.method,
        query_params: Query.decode(conn.query_string),
        headers: conn.req_headers,
        raw_body: raw
      }

      case Provider.handshake(provider, request) do
        {:respond, status, headers, body} ->
          answer(conn, {status, headers, body})

        :deliver ->
          deliver_request(conn, raw, context, provider, options)
      end
    end

    defp deliver_request(conn, raw, context, provider, options, mode \\ :legacy) do
      if conn.method in options[:methods] do
        ctx = request_context(conn, context, options)
        {provider, outcome} = ingest(options[:resource], context.source, raw, ctx, provider, mode)
        inbound = Info.inbound(options[:resource], context.source)
        response = response(provider, outcome, options)
        answer(conn, receipt_response(inbound, outcome, response, options))
      else
        refuse(conn, :method_not_allowed, options)
      end
    end

    defp request_context(conn, context, options) do
      context
      |> Map.take([
        :tenant,
        :scope,
        :connection,
        :resolved_source,
        :host_context,
        :actor,
        :route_binding
      ])
      |> Map.merge(%{headers: conn.req_headers, method: conn.method})
      |> signature(conn, Map.get(context, :signature_header, options[:signature_header]))
      |> request_uri(conn, options[:request_uri])
    end

    defp ingest(resource, name, raw, ctx, pinned_provider, :protected) do
      {provider, outcome} = Ingress.ingest_with_source(resource, name, raw, ctx)
      {provider || pinned_provider, outcome}
    end

    defp ingest(resource, name, raw, ctx, provider, :legacy),
      do: {provider, Ingress.ingest(resource, name, raw, ctx)}

    defp response(_provider, {:error, %ReplayStoreUnavailable{}} = outcome, options),
      do: default_response(outcome, options)

    defp response(provider, outcome, options) do
      case Provider.response(provider, outcome) do
        :default ->
          case invoke(options[:respond], outcome) do
            :default -> default_response(outcome, options)
            response -> response
          end

        response ->
          response
      end
    end

    # Exactly one header line carries the signature; none or several leave
    # ctx.signature unset, so ingress refuses the delivery as unsigned.
    defp signature(ctx, _conn, nil), do: ctx

    defp signature(ctx, conn, name) do
      case Plug.Conn.get_req_header(conn, name) do
        [value] -> Map.put(ctx, :signature, value)
        _ -> ctx
      end
    end

    defp request_uri(ctx, _conn, nil), do: ctx

    defp request_uri(ctx, conn, {module, function, args}),
      do: Map.put(ctx, :request_uri, apply(module, function, [conn | args]))

    defp request_uri(ctx, conn, base) do
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
      Map.put(ctx, :request_uri, String.trim_trailing(base, "/") <> conn.request_path <> query)
    end

    defp raw_body(conn, options) do
      case BodyReader.raw_body(conn) do
        nil -> read_body(conn, options, [], 0)
        raw -> check_cached_body(raw, conn, options)
      end
    end

    defp check_cached_body(raw, conn, options) do
      if Keyword.has_key?(options, :deadline) and byte_size(raw) > options[:length],
        do: {:error, :too_large, conn},
        else: {:ok, raw, conn}
    end

    defp read_body(conn, options, chunks, size) do
      case options[:deadline] do
        nil ->
          read_chunk(conn, options, chunks, size, options[:read_timeout])

        deadline ->
          remaining = deadline - System.monotonic_time(:millisecond)

          if remaining > 0,
            do: read_chunk(conn, options, chunks, size, min(options[:read_timeout], remaining)),
            else: {:error, :unavailable, conn}
      end
    end

    defp read_chunk(conn, options, chunks, size, timeout) do
      read_options = [
        length: min(options[:length], options[:read_length]),
        read_length: options[:read_length],
        read_timeout: timeout
      ]

      case Plug.Conn.read_body(conn, read_options) do
        {tag, chunk, conn} when tag in [:ok, :more] ->
          size = size + byte_size(chunk)

          cond do
            size > options[:length] -> {:error, :too_large, conn}
            tag == :more -> read_body(conn, options, [chunk | chunks], size)
            true -> check_consumed(conn, IO.iodata_to_binary(Enum.reverse([chunk | chunks])))
          end

        {:error, _reason} ->
          {:error, :unavailable, conn}
      end
    end

    defp check_consumed(conn, raw) do
      if raw == "" and positive_content_length?(conn) do
        Logger.error(
          "AshHooks.Plug: request body already consumed; configure " <>
            "body_reader: {AshHooks.BodyReader, :read_body, []} on Plug.Parsers"
        )

        {:error, :body_consumed, conn}
      else
        {:ok, raw, conn}
      end
    end

    defp positive_content_length?(conn) do
      Enum.any?(Plug.Conn.get_req_header(conn, "content-length"), fn value ->
        case Integer.parse(value) do
          {length, ""} when length > 0 -> true
          _ -> false
        end
      end)
    end

    defp refuse(conn, reason, options) do
      {headers, body} =
        case invoke(options[:refuse], reason) do
          :default -> {[], ""}
          response -> response
        end

      required =
        case reason do
          :method_not_allowed -> [{"allow", Enum.join(options[:methods], ", ")}]
          :unavailable -> retry_header(options)
          _ -> []
        end

      conn
      |> Plug.Conn.merge_resp_headers(headers)
      |> answer({Map.fetch!(@refusal_statuses, reason), required, body})
    end

    defp retry_header(options), do: [{"retry-after", Integer.to_string(options[:retry_after])}]

    defp invoke(nil, _value), do: :default
    defp invoke({module, function, args}, value), do: apply(module, function, [value | args])

    # Default replies have empty bodies. Host callbacks own custom response encoding.
    # sobelow_skip ["XSS.SendResp"]
    defp answer(conn, {status, headers, body}) do
      conn
      |> Plug.Conn.merge_resp_headers(headers)
      |> Plug.Conn.send_resp(status, body)
      |> Plug.Conn.halt()
    end
  end
end
