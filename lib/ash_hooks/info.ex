# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Info do
  @moduledoc """
  Reads compiled webhook declarations and delivery configuration.

  Use `inbound/2` or `outbound/2` with the name declared on your resource.
  Look up trust profiles and confirmation policies with their own functions.
  """

  alias AshHooks.{ConfirmationPolicy, Inbound, Outbound, RemoteKeyProfile}
  alias AshHooks.OutboundDelivery.Info, as: DeliveryInfo
  alias Spark.Dsl.Extension

  defmodule Declarations do
    @moduledoc false
    use Spark.InfoGenerator, extension: AshHooks, sections: [:webhooks]
  end

  @doc "Returns the inbound and outbound declarations on `resource` as a list."
  @spec webhooks(Ash.Resource.t()) :: [AshHooks.Inbound.t() | AshHooks.Outbound.t()]
  def webhooks(resource) do
    resource
    |> Declarations.webhooks()
    |> Enum.filter(&(is_struct(&1, Inbound) or is_struct(&1, Outbound)))
  end

  @doc "Returns the inbound declaration with this name on `resource`, or `nil`."
  @spec inbound(Ash.Resource.t(), atom()) :: AshHooks.Inbound.t() | nil
  def inbound(resource, provider) do
    webhooks(resource) |> Enum.find(&(is_struct(&1, AshHooks.Inbound) and &1.name == provider))
  end

  @doc "Returns the named remote verification profile on `resource`, or `nil`."
  @spec remote_key_profile(Ash.Resource.t(), atom()) :: RemoteKeyProfile.t() | nil
  def remote_key_profile(resource, name) do
    resource
    |> Declarations.webhooks()
    |> Enum.find(&(is_struct(&1, RemoteKeyProfile) and &1.name == name))
  end

  @doc "Returns the named signed-confirmation policy on `resource`, or `nil`."
  @spec confirmation_policy(Ash.Resource.t(), atom()) :: ConfirmationPolicy.t() | nil
  def confirmation_policy(resource, name) do
    resource
    |> Declarations.webhooks()
    |> Enum.find(&(is_struct(&1, ConfirmationPolicy) and &1.name == name))
  end

  @doc "Returns the outbound declaration with this name on `resource`, or `nil`."
  @spec outbound(Ash.Resource.t(), atom()) :: AshHooks.Outbound.t() | nil
  def outbound(resource, event) do
    if Spark.Dsl.is?(resource, Ash.Resource) do
      webhooks(resource) |> Enum.find(&(is_struct(&1, Outbound) and &1.name == event))
    end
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
