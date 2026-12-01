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

  alias AshHooks.Event

  @payload Jason.encode!(%{"order" => 1, "total" => 42})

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

    # Delta-review regression: String.length counts GRAPHEMES, the injected
    # event_uuid/event_type max_length: 255 counts codepoints under Ash
    # 3.33 :codepoints — 128 combining graphemes (512 bytes) passed this
    # check and then failed every endpoint's :dispatch create. The bound is
    # bytes now, holding in either counting mode.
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

    test "rejects a missing type" do
      assert {:error, _reason} = Event.new(payload: @payload)
    end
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
