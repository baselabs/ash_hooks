# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.TestPayload do
  @moduledoc false

  use Ash.TypedStruct

  typed_struct do
    field :body, :string,
      allow_nil?: false,
      constraints: [
        max_length: 131_072,
        length_count: :codepoints,
        trim?: false,
        allow_empty?: true
      ]
  end

  def event(attrs) do
    {body, attrs} = Keyword.pop!(attrs, :body)

    AshHooks.Event.new(
      Keyword.merge([occurred_at: occurred_at(), data: %__MODULE__{body: body}], attrs)
    )
  end

  def occurred_at, do: ~U[2026-11-14 12:00:00.000000Z]

  def wire(type, body, version \\ 1) do
    Jason.encode!(
      Jason.OrderedObject.new([
        {"type", to_string(type)},
        {"timestamp", DateTime.to_iso8601(occurred_at())},
        {"data", %{"body" => body}},
        {"version", version}
      ])
    )
  end

  def body(bytes), do: Jason.decode!(bytes)["data"]["body"]

  def probe(endpoint, delivery, type) do
    name = if is_atom(type), do: type, else: String.to_atom(type)
    suffix = System.unique_integer([:positive])
    emitter = Module.concat(__MODULE__, "Probe#{suffix}")
    subscription = Module.concat(emitter, Subscription)

    Module.create(
      subscription,
      quote do
        use Ash.Resource,
          domain: nil,
          data_layer: Ash.DataLayer.Simple,
          extensions: [AshHooks.Subscription]

        subscription do
          endpoint_resource unquote(endpoint.__struct__)
        end
      end,
      Macro.Env.location(__ENV__)
    )

    Module.create(
      emitter,
      quote do
        use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple, extensions: [AshHooks]

        attributes do
          uuid_primary_key :id
        end

        webhooks do
          outbound unquote(name) do
            subscriptions unquote(subscription)
            deliveries unquote(delivery)
            payload_version 1, data: AshHooks.TestPayload, example: %{body: "example"}
          end
        end
      end,
      Macro.Env.location(__ENV__)
    )

    {emitter, name}
  end

  def seed_legacy_delivery!(resource, attrs, opts) do
    tenant = opts[:tenant]

    {:ok, row} =
      AshHooks.Phase.run(resource, tenant, fn ->
        changeset =
          Ash.Changeset.for_create(resource, :dispatch, attrs,
            tenant: tenant,
            authorize?: false,
            context: AshHooks.Phase.context(resource)
          )

        Ash.DataLayer.create(resource, changeset)
      end)

    row
  end

  def transform(data, _context), do: {:ok, data}
end
