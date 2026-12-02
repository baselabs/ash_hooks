# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Changes.Publish do
  @moduledoc """
  Publishes from an action's result record without changing that result.

  Options are `:outbox`, `:build` (`{module, function}`), and optional
  `:route` (default `:default`). The builder receives
  `(record, changeset.context)` and returns `{:ok, event}`, one declaration
  and event pair, a list of such pairs, or an error. Set `:declaration` to
  `{resource, name}` when the builder returns an event without its declaration.
  The builder runs in `after_action`, inside the action transaction, after the
  result record is available. A refusal rolls back that action.
  Known outbox refusals are returned as `AshHooks.Errors.Invalid.Publication`
  inside an Ash invalid error. Tenant and context come from the changeset. Normal, bulk, and atomic
  writes all use this same hook and `AshHooks.publish/4` operation.

  Use the `AshHooks` extension on the publishing resource for compile-time
  repository verification. A runtime repository or instance mismatch is
  refused before the outbox write. AshSqlite repositories must implement
  `write_transactions?/0` as true.

  <!-- not-run: This action fragment requires the host outbox and result-to-event builder. -->

      change {AshHooks.Changes.Publish,
              outbox: MyApp.Publication,
              declaration: {MyApp.Emitter, :changed},
              build: {MyApp.Events, :from_record},
              route: :default}
  """

  use Ash.Resource.Change

  alias AshHooks.Errors.Invalid.Publication

  @options Spark.Options.new!(
             outbox: [type: :module, required: true],
             declaration: [type: {:tuple, [:module, :atom]}],
             build: [type: {:tuple, [:module, :atom]}, required: true],
             route: [type: :atom, default: :default]
           )

  @refusals [
    :invalid_enqueue_key,
    :invalid_enqueuer,
    :duplicate_subscription_event_type,
    :invalid_event,
    :invalid_payload_data,
    :invalid_publication_batch,
    :invalid_publication_metadata,
    :invalid_tenant,
    :nontransactional_outbox,
    :publication_conflict,
    :publication_id_collision,
    :publication_repository_mismatch,
    :retired_payload_version,
    :tenancy_mismatch,
    :tenant_required,
    :unknown_declaration,
    :unresolved_route
  ]

  @doc false
  def validate_options(opts), do: Spark.Options.validate(opts, @options)

  @impl true
  def init(opts) do
    case validate_options(opts) do
      {:ok, opts} -> {:ok, opts}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, result ->
      {module, function} = Keyword.fetch!(opts, :build)

      with :ok <-
             AshHooks.Outbox.atomicity(opts[:outbox], changeset.resource,
               context: changeset.context
             ),
           {:ok, event} <- apply(module, function, [result, changeset.context]),
           {:ok, _disposition, notifications} <-
             publish(opts[:outbox], opts[:declaration], event,
               return_notifications?: true,
               tenant: changeset.tenant,
               context: changeset.context,
               caller_resource: changeset.resource,
               route: opts[:route]
             ) do
        {:ok, result, notifications}
      else
        {:error, reason} when reason in @refusals ->
          {:error, Publication.exception(reason: reason)}

        {:error, _reason} = error ->
          error
      end
    end)
  end

  defp publish(outbox, _declaration, {{_resource, _name} = declaration, event}, opts),
    do: AshHooks.publish(outbox, declaration, event, opts)

  defp publish(outbox, _declaration, entries, opts) when is_list(entries),
    do: AshHooks.publish(outbox, entries, opts)

  defp publish(outbox, declaration, event, opts),
    do: AshHooks.publish(outbox, declaration, event, opts)

  @doc false
  def rollback_error(reason, opts) when reason in @refusals do
    if opts[:caller_resource], do: Publication.exception(reason: reason), else: reason
  end

  def rollback_error(reason, _opts), do: reason

  @impl true
  def atomic(changeset, opts, context), do: {:atomic, change(changeset, opts, context), %{}}
end
