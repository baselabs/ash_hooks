<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Bind webhook work to physical databases

Use an application binding when your deployments choose a physical database at
runtime. Start with compatible attribute tenancy and named, supervised write
repositories. For an existing deployment, first follow the
[tenant adoption tutorial](../tutorials/tenancy-adoption-checklist.md).

## Physical database bindings

A physical database binding selects Ecto repository instances. The explicit
`:tenant` option still selects rows inside that database for resources that
declare attribute multitenancy. Install the physical binding in the calling
process before using the outbound entry points.

For example, start two instances of the same repo under `MyApp.LiveRepo` and
`MyApp.TestRepo`, with each instance configured for its own database. Migrate
the webhook resources and Oban tables in each database. Start one Oban
instance per database with the shared repo module and its own
`:get_dynamic_repo` callback. This wraps Oban's own repo calls, including
polling and staging outside a request process.

Job callbacks establish their own repository binding.

In Oban testing mode, bind the repository in the process that calls
`Oban.start_link/1` so the startup migration check queries the intended database.

<!-- not-run: This example requires two supervised repository and Oban instances in a host application. -->
```elixir
defmodule MyApp.HooksBinding do
  @behaviour AshHooks.Binding

  @impl true
  def current do
    case MyApp.Repo.get_dynamic_repo() do
      MyApp.LiveRepo -> "live"
      MyApp.TestRepo -> "test"
    end
  end

  @impl true
  def bind("live") do
    MyApp.Repo.put_dynamic_repo(MyApp.LiveRepo)
    :ok
  end

  def bind("test") do
    MyApp.Repo.put_dynamic_repo(MyApp.TestRepo)
    :ok
  end

  def bind(_name), do: {:error, :unknown_binding}

  @impl true
  def oban("live"), do: MyApp.LiveOban
  def oban("test"), do: MyApp.TestOban
end

defmodule MyApp.WebhookWorker do
  use AshHooks.Worker,
    deliveries: MyApp.OutboundDelivery,
    endpoints: MyApp.WebhookEndpoint,
    outbox: MyApp.WebhookPublication,
    binding: MyApp.HooksBinding,
    queue: :webhooks
end

children = [
  {Oban,
   name: MyApp.LiveOban,
   repo: MyApp.Repo,
   queues: [webhooks: 10],
   get_dynamic_repo: fn -> MyApp.LiveRepo end},
  {Oban,
   name: MyApp.TestOban,
   repo: MyApp.Repo,
   queues: [webhooks: 10],
   get_dynamic_repo: fn -> MyApp.TestRepo end}
]
```

Call `MyApp.HooksBinding.bind("live")` in a process that publishes to the live
database. Configure `bind/1` to select every repo module used by the job's
resources and host callbacks, including a separate signing-key store when used.
Derive `current/0` from the selected repositories. Keep names stable while
queued jobs refer to them. A job with an unknown name is canceled with
`:unknown_binding`.

### Maintenance jobs

When scheduling publication sweeps, delivery reconciliation, or reapers with
Oban Cron or another plugin, schedule each job once per physical binding.
Call `bind/1` from the host worker's `perform/1` before calling AshHooks. For
multitenant resources, run each maintenance operation for every tenant in
that binding.

<!-- not-run: This Cron worker requires a host binding, declaration, and webhook resources. -->
```elixir
defmodule MyApp.WebhookMaintenance do
  use Oban.Worker, queue: :webhooks

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"binding" => name}}) do
    with :ok <- MyApp.HooksBinding.bind(name),
         {:ok, _} <- AshHooks.fanout_pending(MyApp.WebhookPublication, 100),
         {:ok, _} <-
           AshHooks.reconcile_pending(MyApp.Order, :paid,
             enqueue: {MyApp.WebhookWorker, :enqueue}
           ),
         {:ok, _} <- AshHooks.KeyRegistry.sweep(MyApp.WebhookKeyRegistry) do
      :ok
    else
      {:error, :unknown_binding} -> {:cancel, :unknown_binding}
      {:error, _} = error -> error
    end
  end
end

# In each binding's Oban instance, set the corresponding name in the Cron entry.
live_cron =
  {Oban.Plugins.Cron,
   crontab: [
     {"*/5 * * * *", MyApp.WebhookMaintenance, args: %{binding: "live"}}
   ]}
```

Select the same repositories before sending returned publication notifications.
For forced row security, retain the tenant and engine role configuration from
the [row-security guide](../tutorials/row-security.md) in each database.

## Next steps

Use [PostgreSQL row security](../tutorials/row-security.md) to enforce tenant
visibility inside each selected database and [inspect delivery attempts](observe-deliveries.md)
for the same tenant.
