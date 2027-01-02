# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource.Transformers.AddSourceActions do
  @moduledoc false
  use Spark.Dsl.Transformer
  alias Ash.Resource.Builder
  alias Ash.Resource.Change.Builtins
  alias AshHooks.InboundSource.Changes.RegisterPublicKey
  alias AshHooks.InboundSource.VerifiedEnrollment
  alias AshHooks.KeyLifecycle.{Actions, ReferenceGuard}
  alias AshHooks.VerificationKeys.Source, as: RemoteSource
  alias Spark.Dsl.Transformer
  import Ash.Expr, only: [arg: 1, expr: 1]

  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def before?(Ash.Resource.Transformers.RequireUniqueActionNames), do: true
  def before?(_), do: false
  def after?(AshHooks.InboundSource.Transformers.AddSourceFields), do: true
  def after?(_), do: false

  def transform(state) do
    verified? = VerifiedEnrollment.enabled?(state)
    switches = [switch(:pause, true, verified?), switch(:unpause, false, verified?)]
    state = Enum.reduce(switches, state, &Transformer.add_entity(&2, [:actions], &1))

    cond do
      verified? -> VerifiedEnrollment.add_actions(state)
      RemoteSource.enabled?(state) -> RemoteSource.add_actions(state)
      true -> local_actions(state)
    end
  end

  defp local_actions(state) do
    fields = %{AshHooks.KeyLifecycle.fields(:standard) | retire: :expire_previous_secret}
    {:ok, read} = Builder.build_action(:read, :read_custody_owner, pagination: false)

    {:ok, lock} = Builder.build_action_change(Builtins.atomic_update(:paused, expr(paused)))

    {:ok, guard} =
      Builder.build_action(:update, :guard_local_keys,
        accept: [],
        public?: false,
        atomic_upgrade_with: :read_custody_owner,
        changes: [lock]
      )

    {:ok, replace} =
      Builder.build_action(:update, :set_custody_keys,
        accept: [:secret_ref, :secret_kind, :secret_created_at, :secret_first_used_at]
      )

    {:ok, public_key} =
      Builder.build_action_argument(:public_key, :term, allow_nil?: false, sensitive?: true)

    {:ok, public_kind} = Builder.build_action_argument(:public_key_kind, :term, allow_nil?: false)

    {:ok, verify_pin} = Builder.build_action_change({RegisterPublicKey, []})

    {:ok, register} =
      Builder.build_action(:update, :register_public_key,
        accept: [],
        arguments: [public_key, public_kind],
        changes: [
          verify_pin,
          Actions.change_attribute(:public_key, arg(:public_key)),
          Actions.change_attribute(:public_key_kind, arg(:public_key_kind))
        ]
      )

    actions =
      [
        Actions.build_roll_secret(fields, true, true),
        Actions.build_schedule_previous_retirement(fields),
        Actions.build_retire_previous_secret(fields, true),
        read,
        guard,
        replace,
        Actions.build_recover_secret([
          fields.ref,
          fields.kind,
          fields.created_at,
          fields.first_used_at,
          fields.previous_ref,
          fields.previous_kind,
          fields.previous_created_at,
          fields.previous_first_used_at
        ]),
        register
      ] ++ Actions.build_first_used_actions(fields)

    state = Enum.reduce(actions, state, &Transformer.add_entity(&2, [:actions], &1))

    with {:ok, state} <-
           Builder.add_change(state, {AshHooks.Endpoint.Changes.RequireIssuedKeys, source?: true},
             on: [:create, :update]
           ),
         do: ReferenceGuard.inject(state)
  end

  defp switch(name, value, verified?) do
    {:ok, change} = Builder.build_action_change(Builtins.set_attribute(:paused, value))
    changes = if verified?, do: [change, VerifiedEnrollment.advance()], else: [change]
    {:ok, action} = Builder.build_action(:update, name, accept: [], changes: changes)
    action
  end
end
