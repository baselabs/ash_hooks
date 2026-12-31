# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.ResponseCapture do
  @moduledoc """
  Removes captured response text when its retention period ends.

  An endpoint with `response_capture: true` stores receiver text in its
  attempt history. `response_capture_retention_seconds` on the endpoint row
  sets how long that text may stay. The application owns the schedule: call
  `expire/2` for each tenant at least as often as your shortest period
  requires. Text stays until the first call after its period ends.
  """

  require Ash.Expr
  require Ash.Query

  alias AshHooks.{Keyset, OutboundAttempt, Phase, PrimaryKey, Tenancy}

  @prefix "[captured] "
  @default_retention_seconds 2_592_000
  @page_size 250

  @options Spark.Options.new!(
             endpoints: [type: :atom, required: true],
             attempts: [type: :atom, required: true],
             now: [type: {:struct, DateTime}],
             tenant: [type: :any]
           )

  @doc """
  Removes captured response text whose retention period has ended.

  Pass the delivery resource, with `:endpoints` and `:attempts` naming the
  endpoint and attempt resources. `:tenant` is required on multitenant
  resources. `:now` overrides the clock.

  Each captured body excerpt and header map is removed from:

    * attempt rows, once the endpoint's period has passed since `attempted_at`.
    * a delivery's `response_snippet`, once the period has passed since the
      delivery's `inserted_at`.
    * the copy that an HTTP 410 response leaves in a delivery's
      `endpoint_snapshot`. A finished delivery loses it on the first call. An
      unfinished one loses it once the period has passed since `inserted_at`.

  Status, reason, attempt number, latency, and signing references stay.
  Summaries without receiver text also stay. The endpoint's current period
  applies, including to rows already stored. Text for a deleted endpoint, or
  an endpoint without a period, is removed after 30 days.

  The delivery resource needs `inserted_at`, and the primary read actions of
  the delivery and attempt resources must enable keyset pagination. The call
  runs as the system, without your read policies. Work commits in batches, so
  a call that returns an error can be repeated.

  Returns the number of changed rows in each resource.

  <!-- not-run: This call requires host endpoint, delivery, and attempt resources. -->

      {:ok, %{attempts: 12, deliveries: 1}} =
        AshHooks.ResponseCapture.expire(MyApp.OutboundDelivery,
          endpoints: MyApp.WebhookEndpoint,
          attempts: MyApp.OutboundAttempt
        )
  """
  @spec expire(module(), keyword()) ::
          {:ok, %{attempts: non_neg_integer(), deliveries: non_neg_integer()}}
          | {:error, term()}
  def expire(deliveries, opts) do
    with {:ok, opts} <- Spark.Options.validate(opts, @options),
         %{endpoints: endpoints, attempts: attempts} = Map.new(opts),
         {:ok, tenant} <- Tenancy.resolve([deliveries, endpoints, attempts], opts[:tenant]),
         :ok <- AshHooks.Delivery.require_list_columns(deliveries),
         {:ok, periods} <- retention_periods(endpoints, tenant) do
      now = opts |> Keyword.get(:now, DateTime.utc_now()) |> DateTime.truncate(:microsecond)
      expired? = &expired?(&1, &2, periods, now)
      latest = DateTime.add(now, -shortest(periods), :second)

      with {:ok, attempt_count} <- expire_attempts(attempts, latest, expired?, tenant),
           {:ok, delivery_count} <- expire_deliveries(deliveries, expired?, tenant) do
        {:ok, %{attempts: attempt_count, deliveries: delivery_count}}
      end
    end
  end

  @doc false
  def prefix, do: @prefix

  # A snapshot read back from storage has string keys. One held by the
  # attempt that wrote it can still have atom keys.
  @text_keys ["response_snippet", "response_headers", :response_snippet, :response_headers]

  @doc false
  def without_text(%{"attempt_history" => %{} = history} = snapshot),
    do: %{snapshot | "attempt_history" => Map.drop(history, @text_keys)}

  def without_text(snapshot), do: snapshot

  defp retention_periods(endpoints, tenant) do
    with {:ok, rows} <- Phase.read(endpoints, tenant, authorize?: false) do
      {:ok,
       Map.new(rows, fn row ->
         seconds = Map.get(row, :response_capture_retention_seconds)
         {to_string(PrimaryKey.scalar!(row)), seconds || @default_retention_seconds}
       end)}
    end
  end

  defp shortest(periods), do: Enum.min([@default_retention_seconds | Map.values(periods)])

  defp expired?(row, captured_at, periods, now) do
    seconds = Map.get(periods, to_string(row.endpoint_id), @default_retention_seconds)
    DateTime.diff(now, captured_at, :microsecond) >= seconds * 1_000_000
  end

  defp expire_attempts(resource, latest, expired?, tenant) do
    resource
    |> Ash.Query.filter(not is_nil(response_headers) or contains(response_snippet, ^@prefix))
    |> OutboundAttempt.filter_time_range(nil, latest)
    |> Ash.Query.select([:endpoint_id, :attempted_at, :response_snippet, :response_headers])
    |> each_page(:attempted_at, tenant, fn rows ->
      # SQLite stores a nil map as JSON null, which the query still selects.
      case Enum.filter(rows, &(holds_text?(&1) and expired?.(&1, &1.attempted_at))) do
        [] ->
          {:ok, 0}

        expired ->
          keys = Enum.map(expired, &PrimaryKey.filter/1)
          resource |> Ash.Query.do_filter(or: keys) |> update(%{}, tenant)
      end
    end)
  end

  defp expire_deliveries(resource, expired?, tenant) do
    resource
    |> Ash.Query.filter(not is_nil(endpoint_snapshot) or contains(response_snippet, ^@prefix))
    |> Ash.Query.select([
      :endpoint_id,
      :status,
      :attempts,
      :response_snippet,
      :endpoint_snapshot,
      :inserted_at
    ])
    |> each_page(:inserted_at, tenant, fn rows ->
      sum(rows, &expire_delivery(&1, expired?.(&1, &1.inserted_at), tenant))
    end)
  end

  # Finalization reads the snapshot of an unfinished disable, so its text
  # stays until the period ends. The fence skips a row that moved on.
  defp expire_delivery(%resource{} = row, expired?, tenant) do
    finished? = row.status != :disable_pending

    input = %{
      endpoint_snapshot:
        if(expired? or finished?,
          do: without_text(row.endpoint_snapshot),
          else: row.endpoint_snapshot
        ),
      response_snippet: if(expired? and captured?(row), do: nil, else: row.response_snippet)
    }

    if input == Map.take(row, [:endpoint_snapshot, :response_snippet]) do
      {:ok, 0}
    else
      resource
      |> Ash.Query.do_filter(PrimaryKey.filter(row))
      |> Ash.Query.filter(status == ^row.status and attempts == ^row.attempts)
      |> update(input, tenant)
    end
  end

  defp holds_text?(attempt), do: attempt.response_headers != nil or captured?(attempt)

  defp captured?(row), do: String.starts_with?(row.response_snippet || "", @prefix)

  defp each_page(query, time_field, tenant, fun, cursor \\ nil) do
    opts = [authorize?: false, limit: @page_size, after: cursor]

    with {:ok, %{records: rows, next_cursor: next}} <-
           Keyset.read_page(query, opts, time_field, tenant),
         {:ok, count} <- fun.(rows),
         {:ok, rest} <- next_page(next, query, time_field, tenant, fun) do
      {:ok, count + rest}
    end
  end

  defp next_page(nil, _query, _time_field, _tenant, _fun), do: {:ok, 0}

  defp next_page(cursor, query, time_field, tenant, fun),
    do: each_page(query, time_field, tenant, fun, cursor)

  defp sum(rows, fun) do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, total} ->
      case fun.(row) do
        {:ok, count} -> {:cont, {:ok, total + count}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp update(query, input, tenant) do
    result =
      Phase.bulk(
        query,
        tenant,
        &Ash.bulk_update(&1, :expire_capture, input,
          authorize?: false,
          return_records?: true,
          return_errors?: true,
          strategy: [:atomic],
          tenant: tenant
        )
      )

    case result do
      %Ash.BulkResult{status: :success, records: rows} -> {:ok, length(rows)}
      %Ash.BulkResult{} = failure -> {:error, List.first(failure.errors || []) || failure}
    end
  end
end
