# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Info do
  @moduledoc """
  Reads compiled webhook declarations and delivery configuration.
  """

  alias AshHooks.{ConfirmationPolicy, Inbound, Outbound, RemoteKeyProfile}
  alias AshHooks.OutboundDelivery.Info, as: DeliveryInfo
  alias Spark.Dsl.Extension

  defmodule Declarations do
    @moduledoc false
    use Spark.InfoGenerator, extension: AshHooks, sections: [:webhooks]
  end

  @doc "All webhook entities (inbound + outbound) declared on `resource`."
  @spec webhooks(Ash.Resource.t()) :: [AshHooks.Inbound.t() | AshHooks.Outbound.t()]
  def webhooks(resource) do
    resource
    |> Declarations.webhooks()
    |> Enum.filter(&(is_struct(&1, Inbound) or is_struct(&1, Outbound)))
  end

  @doc "The inbound declaration for `provider`, if any."
  @spec inbound(Ash.Resource.t(), atom()) :: AshHooks.Inbound.t() | nil
  def inbound(resource, provider) do
    webhooks(resource) |> Enum.find(&(is_struct(&1, AshHooks.Inbound) and &1.name == provider))
  end

  @doc "The named remote verification profile declared on the resource, if any."
  @spec remote_key_profile(Ash.Resource.t(), atom()) :: RemoteKeyProfile.t() | nil
  def remote_key_profile(resource, name) do
    resource
    |> Declarations.webhooks()
    |> Enum.find(&(is_struct(&1, RemoteKeyProfile) and &1.name == name))
  end

  @doc "The named signed-confirmation policy declared on the resource, if any."
  @spec confirmation_policy(Ash.Resource.t(), atom()) :: ConfirmationPolicy.t() | nil
  def confirmation_policy(resource, name) do
    resource
    |> Declarations.webhooks()
    |> Enum.find(&(is_struct(&1, ConfirmationPolicy) and &1.name == name))
  end

  @doc "The outbound declaration for `event`, if any."
  @spec outbound(Ash.Resource.t(), atom()) :: AshHooks.Outbound.t() | nil
  def outbound(resource, event) do
    webhooks(resource) |> Enum.find(&(is_struct(&1, AshHooks.Outbound) and &1.name == event))
  end

  @doc """
  The configured exact-bytes payload attribute name on an
  `AshHooks.OutboundDelivery` resource (default `:payload`).
  """
  @spec payload_attribute(module()) :: atom()
  def payload_attribute(resource),
    do: DeliveryInfo.outbound_delivery_payload_attribute!(resource)

  @doc """
  Returns whether the compiled ingest or dispatch action accepts a
  caller-supplied `:id`.
  """
  @spec writable_id?(module()) :: boolean()
  def writable_id?(resource),
    do: Extension.get_persisted(resource, :id_accepted?) == true
end
