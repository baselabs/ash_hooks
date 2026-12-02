# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.EventTest do
  @moduledoc """
  The `%AshHooks.Event{}` contract: the outbound pipeline's unit of work.
  Ids follow the SW canonical-string constraints (msg_-prefixable, never
  `.`-carrying), types canonicalize to strings (the single representation
  subscriptions filter on), and the payload is the exact binary bytes to
  sign — never a re-encodable structure.
  """

  use ExUnit.Case, async: true

  alias AshHooks.{Event, Outbound}
  alias AshHooks.Type.EventType

  defmodule Global do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule StringTenant do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple

    attributes do
      uuid_primary_key :id
      attribute :tenant_id, :string, allow_nil?: false
    end

    multitenancy do
      strategy :attribute
      attribute :tenant_id
    end
  end

  defmodule IntegerTenant do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple

    attributes do
      uuid_primary_key :id
      attribute :tenant_id, :integer, allow_nil?: false
    end

    multitenancy do
      strategy :attribute
      attribute :tenant_id
    end
  end

  defmodule UUIDTenant do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple

    attributes do
      uuid_primary_key :id
      attribute :tenant_id, :uuid, allow_nil?: false
    end

    multitenancy do
      strategy :attribute
      attribute :tenant_id
    end
  end

  @payload Jason.encode!(%{"order" => 1, "total" => 42})

  test "representation IDs use canonical tenant text" do
    assert {:ok, event} =
             Event.new(id: "fact_42", type: "order.paid_v2", payload: @payload)

    vectors = [
      {Global, nil, "msg_vb6ogylkivmd2d5otbmdjsdy42bbk22zpnvfxo5crfnqpwmsnufq"},
      {StringTenant, "7", "msg_5ay3zatthobhbf3jtcykoi3eb3inxv5ekjv5k333mcc2lld42brq"},
      {IntegerTenant, 7, "msg_5ay3zatthobhbf3jtcykoi3eb3inxv5ekjv5k333mcc2lld42brq"},
      {UUIDTenant, "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF",
       "msg_64prgk6vhfrwdt7bdjsr5ronoayf4ob7h6xrgynen7ypwdfga5aa"}
    ]

    outbound = %Outbound{wire_id: :derived, version: 2}

    for {resource, tenant, id} <- vectors do
      assert {:ok, %Event{id: ^id, fact_id: "fact_42", version: 2}} =
               Event.representation(event, outbound, resource, tenant)
    end

    assert {:ok, %Event{id: "fact_42", fact_id: "fact_42", version: 2}} =
             Event.representation(event, %Outbound{wire_id: :fact, version: 2}, Global, nil)

    assert {:error, :invalid_tenant} =
             Event.representation(event, %Outbound{wire_id: :derived}, IntegerTenant, "invalid")
  end

  test "explicit base versions must be positive integers" do
    assert {:ok, %Event{version: 3}} = Event.new(type: :changed, payload: @payload, version: 3)

    assert {:error, "event version must be a positive integer"} =
             Event.new(type: :changed, payload: @payload, version: 0)
  end

  describe "new/1 id generation" do
    test "generates a msg_-prefixed id when absent" do
      assert {:ok, %Event{id: id}} = Event.new(type: :order_paid, payload: @payload)
      assert String.starts_with?(id, "msg_")
      refute String.contains?(id, ".")
    end

    test "generated ids are unique per call" do
      assert {:ok, %Event{id: a}} = Event.new(type: :order_paid, payload: @payload)
      assert {:ok, %Event{id: b}} = Event.new(type: :order_paid, payload: @payload)
      assert a != b
    end
  end

  describe "new/1 caller-supplied ids" do
    test "accepts a valid id verbatim" do
      assert {:ok, %Event{id: "msg_fixed_1"} = event} =
               Event.new(id: "msg_fixed_1", type: "order_paid", payload: @payload)

      assert event.type == "order_paid"
    end

    test "rejects an id containing a dot (the canonical-string delimiter)" do
      assert {:error, reason} = Event.new(id: "msg_evil.id", type: :order_paid, payload: @payload)
      assert reason =~ "dot"
    end

    test "rejects multi-byte ids and types past the 255-byte ledger bound" do
      combining = String.duplicate("à́", 128)

      assert {:error, reason} = Event.new(id: combining, type: :order_paid, payload: @payload)
      assert reason =~ "255 bytes"

      assert {:error, reason} = Event.new(type: combining, payload: @payload)
      assert reason =~ "255 bytes"
    end

    test "rejects an empty id" do
      assert {:error, _reason} = Event.new(id: "", type: :order_paid, payload: @payload)
    end

    test "rejects a non-binary id" do
      assert {:error, _reason} = Event.new(id: 123, type: :order_paid, payload: @payload)
    end
  end

  describe "new/1 type canonicalization" do
    test "stringifies an atom type" do
      assert {:ok, %Event{type: "order_paid"}} = Event.new(type: :order_paid, payload: @payload)
    end

    test "keeps a binary type verbatim" do
      assert {:ok, %Event{type: "order.paid" = kept}} =
               Event.new(type: "order.paid", payload: @payload)

      assert kept == "order.paid"
    end

    test "rejects surrounding whitespace in event types" do
      for type <- [" order.paid", "order.paid\t", "　order.paid"] do
        assert {:error, reason} = Event.new(type: type, payload: @payload)
        assert reason =~ "whitespace"
      end
    end

    test "rejects invalid UTF-8 in event types" do
      assert {:error, "event type must be valid UTF-8"} =
               Event.new(type: <<255>>, payload: @payload)
    end

    test "rejects a missing type" do
      assert {:error, _reason} = Event.new(payload: @payload)
    end
  end

  test "the event type accepts atomic literals and refuses pre-cast expressions" do
    require Ash.Expr

    assert {:ok, nil} = Ash.Type.cast_input(EventType, nil)
    assert {:atomic, "order_paid"} = EventType.cast_atomic(:order_paid, [])
    assert {:ok, "order_paid"} = Ash.Type.apply_atomic_constraints(EventType, "order_paid", [])

    assert {:error, "event type requires a literal value"} =
             Ash.Type.apply_atomic_constraints(EventType, Ash.Expr.expr(event_type), [])
  end

  describe "new/1 payload" do
    test "rejects a non-binary payload (no re-encodable structures)" do
      assert {:error, reason} = Event.new(type: :order_paid, payload: %{"order" => 1})
      assert reason =~ "binary"
    end

    test "rejects a missing payload" do
      assert {:error, _reason} = Event.new(type: :order_paid)
    end
  end

  describe "new/1 malformed input (never raises — review regression)" do
    test "a non-pair list returns an error tuple" do
      assert {:error, _reason} = Event.new([1, 2, 3])
    end

    test "a non-map non-list returns an error tuple" do
      assert {:error, _reason} = Event.new(:wat)
    end
  end

  describe "new/1 bounds (review regressions)" do
    test "rejects an id longer than the 255-char ledger column" do
      long = "msg_" <> String.duplicate("a", 300)
      assert {:error, reason} = Event.new(id: long, type: :order_paid, payload: @payload)
      assert reason =~ "255"
    end

    test "rejects a type longer than the 255-char ledger column" do
      long = String.duplicate("t", 300)
      assert {:error, reason} = Event.new(type: long, payload: @payload)
      assert reason =~ "255"
    end

    test "rejects ids with whitespace/control characters (future HTTP header)" do
      assert {:error, _} = Event.new(id: "msg_a b", type: :order_paid, payload: @payload)
      assert {:error, _} = Event.new(id: "msg_a\nb", type: :order_paid, payload: @payload)
    end
  end

  describe "new/1 metadata" do
    test "defaults to an empty map" do
      assert {:ok, %Event{metadata: %{}}} = Event.new(type: :order_paid, payload: @payload)
    end

    test "accepts a map" do
      assert {:ok, %Event{metadata: %{tenant: "t1"}}} =
               Event.new(type: :order_paid, payload: @payload, metadata: %{tenant: "t1"})
    end

    test "rejects a non-map metadata" do
      assert {:error, _reason} =
               Event.new(type: :order_paid, payload: @payload, metadata: :oops)
    end
  end
end
