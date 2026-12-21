# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.TypedPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshHooks.{OpenApi, Payload, TestPayload}
  alias AshHooks.Payload.Version
  alias AshHooks.Test.Dsl

  @occurred_at ~U[2026-11-14 12:00:00.123456Z]

  defmodule Card do
    use Ash.TypedStruct

    typed_struct do
      field(:kind, :atom, constraints: [one_of: [:card]], allow_nil?: false)
      field(:verified, :boolean, allow_nil?: false)
    end
  end

  defmodule Transfer do
    use Ash.TypedStruct

    typed_struct do
      field(:account, :uuid, allow_nil?: false)
    end
  end

  defmodule EscapedField do
    use Ash.TypedStruct

    typed_struct do
      field(:"label\u000B", :boolean)
    end
  end

  defmodule LargeData do
    use Ash.TypedStruct

    typed_struct do
      field(:body, :string,
        constraints: [
          max_length: 1_048_576,
          length_count: :codepoints,
          trim?: false,
          allow_empty?: true
        ],
        allow_nil?: false
      )
    end
  end

  defmodule Data do
    use Ash.TypedStruct

    typed_struct do
      field(:label, :string,
        constraints: [
          min_length: 1,
          max_length: 1,
          length_count: :codepoints,
          trim?: false,
          allow_empty?: true
        ],
        allow_nil?: false
      )

      field(:count, :integer, constraints: [min: -10, max: 10], allow_nil?: false)
      field(:amount, :decimal, constraints: [precision: 2, scale: 2], allow_nil?: false)
      field(:units, :decimal, constraints: [precision: 1, scale: 0, min: 0], allow_nil?: false)
      field(:confirmed, :boolean, allow_nil?: false)
      field(:state, :atom, constraints: [one_of: [:open, :closed]], allow_nil?: false)
      field(:day, :date, allow_nil?: false)
      field(:at, :utc_datetime_usec, allow_nil?: false)
      field(:settled_at, :utc_datetime, allow_nil?: false)
      field(:id, :uuid, allow_nil?: false)

      field(:attempts, {:array, :integer},
        constraints: [min_length: 1, max_length: 4, nil_items?: false, items: [min: 1, max: 4]],
        allow_nil?: false
      )

      field(:note, TestPayload)

      field(:method, :union,
        allow_nil?: false,
        constraints: [
          types: [
            card: [type: Card, tag: :kind, tag_value: :card],
            transfer: [type: Transfer, tag: :kind, tag_value: :transfer, cast_tag?: false]
          ]
        ]
      )
    end
  end

  defmodule Emitter do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple, extensions: [AshHooks]

    attributes do
      uuid_primary_key(:id)
    end

    webhooks do
      outbound :"order.paid" do
        payload_version 1,
          data: Data,
          example: %{
            label: "é",
            count: -1,
            amount: "1.20",
            units: "1",
            confirmed: true,
            state: "open",
            day: "2026-11-14",
            at: "2026-11-14T12:00:00.123456Z",
            settled_at: "2026-11-14T12:00:00Z",
            id: "a1a1a1a1-b2b2-43c3-84d4-e5e5e5e5e5e5",
            attempts: [1],
            note: nil,
            method: %{kind: "card", verified: true}
          }
      end

      outbound :"order.flagged" do
        payload_version 1, data: EscapedField, example: %{:"label\u000B" => true}
      end
    end
  end

  defmodule Conflict do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple, extensions: [AshHooks]

    attributes do
      uuid_primary_key(:id)
    end

    webhooks do
      outbound :"order.paid" do
        payload_version 1, data: TestPayload, example: %{body: "different shape"}
      end
    end
  end

  defmodule MultiSource do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple, extensions: [AshHooks]

    alias AshHooks.Test.SignedBodyProvider

    attributes do
      uuid_primary_key(:id)
    end

    webhooks do
      inbound :first do
        provider SignedBodyProvider
        secret {:app_env, [:ash_hooks, :typed_payload_first]}
      end

      inbound :second do
        provider SignedBodyProvider
        secret {:app_env, [:ash_hooks, :typed_payload_second]}
      end

      outbound :order_paid do
        payload_version 1, data: TestPayload, example: %{body: "paid"}
      end

      outbound :order_refunded do
        payload_version 1, data: TestPayload, example: %{body: "refunded"}
      end
    end
  end

  defmodule Domain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource Emitter
    end
  end

  defmodule ConflictDomain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource Conflict
    end
  end

  if Code.ensure_loaded?(AshOaskit) do
    defmodule Spec do
      use AshOaskit, domains: [Domain], version: "3.1"

      @impl AshOaskit.Spec
      def modify_spec(spec), do: OpenApi.merge!(spec, [Domain])
    end

    test "AshOaskit serves resolvable webhook references and the same canonical component" do
      spec = Spec.spec()
      name = "order.paid.v1"

      ref =
        get_in(spec, [
          "webhooks",
          name,
          "post",
          "requestBody",
          "content",
          "application/json",
          "schema",
          "$ref"
        ])

      assert "#/components/schemas/order.paid.v1" = ref
      assert String.starts_with?(spec["openapi"], "3.1")
      assert {:ok, bytes} = OpenApi.json_schema(Emitter, :"order.paid", 1)
      assert Jason.decode!(bytes) == get_in(spec, ["components", "schemas", name])

      assert Jason.decode!(bytes, objects: :ordered_objects).values
             |> Enum.map(&elem(&1, 0)) ==
               ~w(additionalProperties properties required type)
    end
  end

  test "same-name components must agree across domains and host documentation" do
    name = "order.paid.v1"

    assert {:error, {:conflicting_component, ^name}} =
             OpenApi.webhooks([Domain, ConflictDomain])

    assert {:error, {:conflicting_component, ^name}} =
             OpenApi.merge(%{"components" => %{"schemas" => %{name => %{}}}}, [Domain])

    assert_raise ArgumentError, ~r/conflicting_component/, fn ->
      OpenApi.merge!(%{"components" => %{"schemas" => %{name => %{}}}}, [Domain])
    end

    assert {:ok, catalog} = OpenApi.webhooks([Domain])
    assert {:ok, ^catalog} = OpenApi.merge(catalog, [Domain])
  end

  test "OTP application discovery preserves canonical control escapes in schema property names" do
    otp_app = :ash_hooks_typed_payload_test
    Application.put_env(otp_app, :ash_domains, [Domain])
    on_exit(fn -> Application.delete_env(otp_app, :ash_domains) end)

    assert OpenApi.webhooks(otp_app) == OpenApi.webhooks([Domain])
    assert {:ok, bytes} = OpenApi.json_schema(Emitter, :"order.flagged", 1)
    assert bytes =~ ~S(label\u000b)
    refute bytes =~ ~S(label\u000B)
  end

  test "standalone components match a complete canonical JSON vector" do
    expected =
      ~S'{"additionalProperties":false,"properties":{' <>
        ~S'"data":{"additionalProperties":false,"properties":{' <>
        ~S'"body":{"maxLength":131072,"minLength":0,"type":"string"' <>
        ~S'}},"required":["body"],"type":"object"},' <>
        ~S'"timestamp":{"format":"date-time",' <>
        ~S'"pattern":"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{6}Z(?![\\s\\S])",' <>
        ~S'"type":"string"},"type":{"const":"order.paid","type":"string"},' <>
        ~S'"version":{"const":1,"type":"integer"}},' <>
        ~S'"required":["type","timestamp","data","version"],"type":"object"}'

    assert {:ok, ^expected} = OpenApi.json_schema(Conflict, :"order.paid", 1)
    assert {:ok, spec} = OpenApi.webhooks([ConflictDomain])
    assert get_in(spec, ["components", "schemas", "order.paid.v1"]) == Jason.decode!(expected)
  end

  property "the owned wire representation conforms to its 2020-12 schema across all closed types" do
    contract = contract()

    schema =
      JSV.build!(
        Map.put(
          Payload.schema(contract),
          "$schema",
          "https://json-schema.org/draft/2020-12/schema"
        )
      )

    check all(
            label <- member_of(["é", " ", "a", "中"]),
            count <- integer(-10..10),
            sign <- member_of([-1, 1]),
            coefficient <- integer(0..99),
            exponent <- integer(-2..2),
            units <- integer(0..9),
            confirmed <- boolean(),
            state <- member_of([:open, :closed]),
            days <- integer(-40_000..40_000),
            micros <- integer(0..3_155_759_999_999_999),
            seconds <- integer(0..3_155_759_999),
            uuid_prefix <- integer(0..4_294_967_295),
            attempts <- list_of(integer(1..4), min_length: 1, max_length: 4),
            transfer? <- boolean(),
            note <- one_of([constant(nil), string(:alphanumeric, max_length: 16)])
          ) do
      id = uuid(uuid_prefix)

      method =
        if transfer? do
          %Ash.Union{type: :transfer, value: %Transfer{account: id}}
        else
          %Ash.Union{type: :card, value: %Card{kind: :card, verified: confirmed}}
        end

      data = %Data{
        label: label,
        count: count,
        amount: Decimal.new(sign, coefficient, exponent),
        units: Decimal.new(units),
        confirmed: confirmed,
        state: state,
        day: Date.add(~D[2000-01-01], days),
        at: DateTime.from_unix!(micros, :microsecond),
        settled_at: DateTime.from_unix!(seconds),
        id: id,
        attempts: attempts,
        method: method,
        note: if(note, do: %TestPayload{body: note})
      }

      assert {:ok, bytes} = Payload.encode(contract, data, @occurred_at)
      assert {:ok, _decoded, @occurred_at} = Payload.decode(contract, bytes)
      assert {:ok, _} = JSV.validate(Jason.decode!(bytes), schema)
    end
  end

  test "the decimal wire format preserves a negative amount and canonicalizes signed zero" do
    contract = contract()
    {:ok, example} = Payload.example(contract)
    schema = JSV.build!(Payload.schema(contract))

    for {value, expected} <- [{"-0.50", "-0.50"}, {"-0.00", "0.00"}] do
      data = %{example | amount: Decimal.new(value)}
      assert {:ok, bytes} = Payload.encode(contract, data, @occurred_at)
      assert {:ok, _decoded, @occurred_at} = Payload.decode(contract, bytes)

      json = Jason.decode!(bytes)
      assert json["data"]["amount"] == expected
      assert {:ok, _} = JSV.validate(json, schema)
    end

    zero = %{example | amount: Decimal.new("0.00")}
    assert {:ok, bytes} = Payload.encode(contract, zero, @occurred_at)
    signed_zero = String.replace(bytes, ~s("amount":"0.00"), ~s("amount":"-0.00"))
    assert {:error, :invalid_payload_data} = Payload.decode(contract, signed_zero)
    assert {:error, _} = JSV.validate(Jason.decode!(signed_zero), schema)
  end

  test "an example for a variant with an injected tag accepts an atom key" do
    contract = contract()
    account = contract.example.id
    variant = %{kind: "transfer", account: account}
    contract = %{contract | example: %{contract.example | method: variant}}

    assert {:ok, %Data{method: %Ash.Union{type: :transfer, value: %Transfer{account: ^account}}}} =
             Payload.example(contract)
  end

  test "codepoint length includes untrimmed whitespace and decimal precision excludes 11" do
    contract = contract()
    {:ok, example} = Payload.example(contract)
    schema = JSV.build!(Payload.schema(contract))

    for label <- ["é", " "] do
      assert {:ok, bytes} = Payload.encode(contract, %{example | label: label}, @occurred_at)
      assert {:ok, _} = JSV.validate(Jason.decode!(bytes), schema)
      assert {:ok, %{label: ^label}, @occurred_at} = Payload.decode(contract, bytes)
    end

    assert {:error, :invalid_payload_data} =
             Payload.encode(contract, %{example | units: Decimal.new("11")}, @occurred_at)

    {:ok, bytes} = Payload.encode(contract, example, @occurred_at)
    invalid = put_in(Jason.decode!(bytes), ["data", "units"], "11")
    assert {:error, _} = JSV.validate(invalid, schema)
  end

  test "the decoder refuses whitespace, alternate escapes, duplicates, extra levels and size" do
    contract = contract()
    {:ok, example} = Payload.example(contract)
    {:ok, bytes} = Payload.encode(contract, example, @occurred_at)
    invalid_timestamp = ~s("2026-02-31T12:00:00.123456Z")

    for unadmitted <- [
          " " <> bytes,
          String.replace(bytes, "é", "\\u00e9"),
          String.replace(bytes, ~s("version":1), ~s("version":1,"version":1)),
          String.trim_trailing(bytes, "}"),
          String.replace(bytes, ~s("count":-1), ~s("unexpected":-1)),
          String.replace(bytes, ~s("kind":"card"), ~s("kind":"unknown")),
          String.replace(bytes, ~s("1.20"), ~s("NaN")),
          String.replace(bytes, ~s("1.20"), ~s("0.001")),
          String.replace(bytes, ~s("2026-11-14T12:00:00.123456Z"), invalid_timestamp),
          String.replace(bytes, ~s("2026-11-14"), "1"),
          String.duplicate("[", 33) <> bytes <> String.duplicate("]", 33),
          bytes <> String.duplicate(" ", 1_048_576)
        ] do
      assert {:error, :invalid_payload_data} = Payload.decode(contract, unadmitted)
    end
  end

  test "stored pre-4.0 bytes decode in any member order and nothing wider" do
    contract = contract()
    {:ok, example} = Payload.example(contract)
    {:ok, bytes} = Payload.encode(contract, example, @occurred_at)
    {:ok, data, @occurred_at} = Payload.decode(contract, bytes)
    reordered = Jason.encode!(reverse_members(Jason.decode!(bytes, objects: :ordered_objects)))
    timestamp = ~s("timestamp":"2026-11-14T12:00:00.123456Z")

    assert String.starts_with?(reordered, ~s({"version":1,"data":{))
    assert {:ok, ^data, @occurred_at} = Payload.decode_stored(contract, reordered, nil)
    assert {:ok, ^data, @occurred_at} = Payload.decode_stored(contract, bytes, nil)
    assert {:ok, ^data, @occurred_at} = Payload.decode_stored(contract, bytes, "msg_fact")

    assert {:error, :invalid_payload_data} =
             Payload.decode_stored(contract, reordered, "msg_fact")

    for unadmitted <- [
          " " <> reordered,
          "[]",
          String.replace(reordered, "é", "\\u00e9"),
          String.replace(reordered, ~s("version":1), ~s("version":1,"version":1)),
          String.replace(reordered, ~s("count":-1), ~s("count":-1,"count":-1)),
          String.replace(reordered, ~s("version":1), ~s("version":2)),
          String.replace(reordered, ~s("version":1,), ""),
          String.replace(reordered, ~s("version":1), ~s("version":1,"id":"extra")),
          String.replace(reordered, ~s("type":"order.paid"), ~s("type":"order.flagged")),
          String.replace(reordered, timestamp, ~s("timestamp":"2026-11-14T12:00:00Z")),
          String.replace(reordered, ~s("count":-1), ~s("unexpected":-1)),
          String.replace(reordered, ~s("kind":"card"), ~s("kind":"unknown")),
          String.replace(reordered, ~s("attempts":[1]), ~s("attempts":[5])),
          String.duplicate("[", 33) <> reordered <> String.duplicate("]", 33),
          reordered <> String.duplicate(" ", 1_048_576)
        ] do
      assert {:error, :invalid_payload_data} = Payload.decode_stored(contract, unadmitted, nil)
    end
  end

  test "examples require the exact fields, one discriminator and compatible typed data" do
    contract = contract()
    example = contract.example
    assert {:ok, data} = Payload.example(contract)
    assert {:ok, ^data} = Payload.example(%{contract | example: data})
    assert {:error, :invalid_payload_data} = Payload.encode(contract, data, nil)

    string_keys = Map.new(example, fn {key, value} -> {Atom.to_string(key), value} end)
    assert {:ok, ^data} = Payload.example(%{contract | example: string_keys})

    transfer = %{"kind" => "transfer", "account" => example.id}
    assert {:ok, _} = Payload.example(%{contract | example: %{example | method: transfer}})

    for invalid <- [
          nil,
          %{data | count: nil},
          Map.delete(example, :count),
          example |> Map.delete(:count) |> Map.put(:unexpected, true),
          %{example | method: %{"account" => example.id}},
          %{example | method: Map.put(transfer, :kind, "transfer")}
        ] do
      assert {:error, :invalid_payload_data} = Payload.example(%{contract | example: invalid})
    end

    version = field_version({:array, TestPayload}, [max_length: 1], [%{unexpected: true}])
    nested = Payload.compile("order.paid", version)
    assert {:error, :invalid_payload_data} = Payload.example(nested)
  end

  test "a decimal too large to encode is refused without expanding its wire form" do
    version = field_version(:decimal, [precision: 2, scale: 1_048_576], "1")
    contract = Payload.compile("order.paid", version)
    data = struct(version.data, value: Decimal.new(1))
    assert {:error, :invalid_payload_data} = Payload.encode(contract, data, @occurred_at)
  end

  for {type, constraints, wire} <- [
        {:string, [max_length: 4, length_count: :codepoints, trim?: false, allow_empty?: true],
         "text"},
        {:integer, [min: 0, max: 10], 2},
        {:decimal, [precision: 2, scale: 2], "0.25"},
        {:boolean, [], true},
        {:atom, [one_of: [:open]], "open"},
        {:date, [], "2026-11-14"},
        {:utc_datetime, [], "2026-11-14T12:00:00Z"},
        {:utc_datetime_usec, [], "2026-11-14T12:00:00.000000Z"},
        {:uuid, [], "a1a1a1a1-b2b2-43c3-84d4-e5e5e5e5e5e5"},
        {TestPayload, [], %{body: "text"}},
        {{:array, :boolean}, [max_length: 2], [false, true]},
        {:union, [types: [card: [type: Card, tag: :kind, tag_value: :card]]],
         %{kind: "card", verified: true}}
      ] do
    test "#{inspect(type)} compiles with Ash type defaults" do
      version =
        field_version(
          unquote(Macro.escape(type)),
          unquote(Macro.escape(constraints)),
          unquote(Macro.escape(wire))
        )

      contract = Payload.compile("order.paid", version)
      assert {:ok, %{value: _}} = Payload.example(contract)
    end
  end

  test "an explicit array default is accepted" do
    version = field_version({:array, :boolean}, [max_length: 2, empty_values: [""]], [false])
    contract = Payload.compile("order.paid", version)
    assert {:ok, %{value: [false]}} = Payload.example(contract)
  end

  test "refuses declarations with unsupported types or constraints" do
    for {type, constraints} <- [
          {:map, []},
          {:atom, [one_of: [:known], unsafe_to_atom?: true]},
          {:atom, []},
          {:term, []},
          {:float, []},
          {:ci_string, []},
          {:naive_datetime, []},
          {:time, []},
          {:string, [length_count: :bytes, trim?: false, allow_empty?: true, max_length: 1]},
          {:string,
           [length_count: :codepoints, trim?: false, allow_empty?: false, max_length: 1]},
          {:decimal, [precision: 3, scale: 2, max: 10]},
          {:decimal, [precision: 3, scale: 2, min: 1]},
          {:integer, [min: 2, max: 1]},
          {:utc_datetime_usec, [cast_dates_as: :error]},
          {{:array, :boolean}, []},
          {{:array, :boolean}, [min_length: 2, max_length: 1]},
          {{:array, :boolean}, [max_length: 1, nil_items?: true]},
          {{:array, :boolean}, [max_length: 1, remove_nil_items?: true]},
          {{:array, :boolean}, [max_length: 1, empty_values: ["custom"]]},
          {:union, [types: [card: [type: Card]]]}
        ] do
      version = field_version(type, constraints, nil)

      assert_raise ArgumentError, fn ->
        Payload.compile("order.paid", version)
      end
    end
  end

  test "payload roots must be typed structs rather than primitive or unknown types" do
    for {type, diagnostic} <- [
          {:boolean, ~r/data must be an Ash.TypedStruct/},
          {__MODULE__, ~r/unsupported Ash payload type/}
        ] do
      version = %Version{version: 1, data: type, example: %{}}
      assert_raise ArgumentError, diagnostic, fn -> Payload.compile("order.paid", version) end
    end
  end

  test "union discriminators keep their declared wire values" do
    string_bounds = [max_length: 12, length_count: :codepoints, trim?: false, allow_empty?: true]

    for {type, constraints, tag} <- [
          {:string, string_bounds, "string"},
          {:integer, [min: 0, max: 9], 4},
          {:boolean, [], true},
          {:boolean, [], nil}
        ] do
      variant = field_version(type, constraints, nil).data
      options = [type: variant, tag: :value, tag_value: tag]
      assert {:union, [{:variant, "value", ^tag, _node}]} = compile_union(variant: options)
    end

    for tag <- [false, nil, "transfer"] do
      options = [type: Transfer, tag: :kind, tag_value: tag, cast_tag?: false]
      assert {:union, [{:variant, "kind", ^tag, _node}]} = compile_union(variant: options)
    end
  end

  test "union discriminators must be distinct scalar values admitted by their variants" do
    card = [type: Card, tag: :kind, tag_value: :card]
    date_variant = field_version(:date, [], nil).data

    for {types, diagnostic} <- [
          {[card: card, duplicate: card], ~r/tag selectors must be distinct/},
          {[transfer: [type: Transfer, tag: :kind, tag_value: :transfer]],
           ~r/tag must be declared on the variant/},
          {[card: Keyword.put(card, :tag_value, :transfer)], ~r/tag violates its declared field/},
          {[transfer: [type: Transfer, tag: :kind, tag_value: %{}, cast_tag?: false]],
           ~r/tags must be scalar literals/},
          {[dated: [type: date_variant, tag: :value, tag_value: "2026-11-14"]],
           ~r/tags must be scalar literals/}
        ] do
      assert_raise ArgumentError, diagnostic, fn -> compile_union(types) end
    end
  end

  test "Ash rejects self-referential typed structs before payload compilation" do
    cyclic = Module.concat(__MODULE__, CyclicPayload)

    assert_raise RuntimeError, ~r/CyclicPayload is not a valid type/, fn ->
      Module.create(
        cyclic,
        quote do
          use Ash.TypedStruct

          typed_struct do
            field(:child, unquote(cyclic))
          end
        end,
        Macro.Env.location(__ENV__)
      )
    end
  end

  test "payload type graphs reject depth beyond the envelope bound" do
    beyond_limit = nested_array_version(31)

    assert_raise ArgumentError, ~r/exceeds depth/, fn ->
      Payload.compile("order.paid", beyond_limit)
    end
  end

  test "the compiler and decoder accept 32 containers including the envelope" do
    version = nested_array_version(30)
    contract = Payload.compile("order.paid", version)
    nested = version.example.child

    assert {:ok, %{child: ^nested} = data} = Payload.example(contract)
    assert {:ok, bytes} = Payload.encode(contract, data, @occurred_at)
    assert {:ok, ^data, @occurred_at} = Payload.decode(contract, bytes)
  end

  test "payload version identifiers are scoped to each outbound declaration" do
    assert Enum.sort(Enum.map(AshHooks.Info.webhooks(MultiSource), & &1.name)) ==
             [:first, :order_paid, :order_refunded, :second]

    assert {:ok, %Payload{type: "order_paid"}} =
             MultiSource |> Payload.contracts(:order_paid) |> Payload.fetch(1)

    assert {:ok, %Payload{type: "order_refunded"}} =
             MultiSource |> Payload.contracts(:order_refunded) |> Payload.fetch(1)
  end

  test "the payload compiler refuses a duplicate version" do
    block =
      quote do
        payload_version 1, data: TestPayload, example: %{body: "first"}
        payload_version 1, data: TestPayload, example: %{body: "second"}
      end

    assert_raise Spark.Error.DslError, ~r/duplicate payload version/, fn ->
      compile_payload_declarations(Module.concat(__MODULE__, DuplicateVersionEmitter), block)
    end
  end

  test "Spark refuses a missing transform or an example outside its contract" do
    for {block, reason, path} <- [
          {quote do
             payload_version 1, data: TestPayload, example: %{body: "v1"}
             payload_version 2, data: TestPayload, example: %{body: "v2"}
             transform from: 1, to: 2, via: {TestPayload, :transform}
           end, ~r/every ordered pair/, [:webhooks, :outbound, :"order.paid"]},
          {quote do
             payload_version 1, data: TestPayload, example: %{body: 1}
           end, ~r/example must satisfy/,
           [:webhooks, :outbound, :"order.paid", :payload_version, 1]}
        ] do
      emitter = Module.concat(__MODULE__, "BadEmitter#{System.unique_integer([:positive])}")
      errors = Dsl.errors(fn -> compile_payload_declarations(emitter, block) end)

      assert [{^emitter, [%Spark.Error.DslError{path: ^path} = error]}] = errors
      assert Exception.message(error) =~ reason
    end
  end

  test "Spark refuses a catalog example whose complete envelope exceeds the payload cap" do
    emitter = Module.concat(__MODULE__, OversizedExampleEmitter)
    body = String.duplicate("x", 1_048_576)

    block =
      quote do
        payload_version 1, data: LargeData, example: %{body: unquote(body)}
      end

    assert [{^emitter, [%Spark.Error.DslError{} = error]}] =
             Dsl.errors(fn -> compile_payload_declarations(emitter, block) end)

    assert error.path == [:webhooks, :outbound, :"order.paid", :payload_version, 1]
    assert Exception.message(error) =~ "catalog example's encoded envelope exceeds"
  end

  test "payload encoding counts envelope and escaping before building the binary" do
    version = %Version{version: 1, data: LargeData, example: %{body: ""}}
    contract = Payload.compile("order.paid", version)
    cap = 1_048_576
    assert {:ok, empty} = Payload.encode(contract, %LargeData{body: ""}, @occurred_at)

    body = String.duplicate("x", cap - byte_size(empty) - 2)
    assert {:ok, encoded} = Payload.encode(contract, %LargeData{body: body <> "\n"}, @occurred_at)
    assert byte_size(encoded) == cap

    session = :trace.session_create(:payload_binary_encoder, self(), [])

    try do
      # Jason.encode/1 calls the flattening encode/2 locally.
      assert 1 =
               :trace.function(session, {Jason, :encode, 2}, [{:_, [], [{:return_trace}]}], [
                 :local
               ])

      task =
        Task.async(fn ->
          receive do
            :encode ->
              result = Payload.encode(contract, %LargeData{body: body <> "\n\n"}, @occurred_at)
              {result, Jason.encode("trace probe")}
          end
        end)

      assert 1 = :trace.process(session, task.pid, true, [:call, :arity])
      send(task.pid, :encode)
      assert {{:error, :invalid_payload_data}, {:ok, "\"trace probe\""}} = Task.await(task)

      pid = task.pid
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
      assert_received {:trace, ^pid, :return_from, {Jason, :encode, 2}, {:ok, "\"trace probe\""}}

      refute_received(
        {:trace, ^pid, :return_from, {Jason, :encode, 2}, {:ok, bytes}}
        when byte_size(bytes) > cap,
        "Jason produced an oversized payload binary"
      )
    after
      :trace.session_destroy(session)
    end
  end

  test "Spark accepts the payload version and transform option blocks" do
    emitter = Module.concat(__MODULE__, BlockOptionsEmitter)

    block =
      quote do
        payload_version 1 do
          data TestPayload
          example %{body: "old"}
        end

        payload_version 2, data: TestPayload, example: %{body: "new"}

        transform do
          from 1
          to 2
          via {TestPayload, :transform}
        end

        transform from: 2, to: 1, via: {TestPayload, :transform}
      end

    compile_payload_declarations(emitter, block)
    assert %{1 => %Payload{}, 2 => %Payload{}} = Payload.contracts(emitter, :"order.paid")
  end

  test "Spark refuses outbound declarations without a default or with an invalid wire type" do
    for {block, diagnostic} <- [
          {quote(do: outbound(:empty)), ~r/default payload version must be declared/},
          {quote do
             outbound :"invalid-type" do
               payload_version 1, data: TestPayload, example: %{body: "sample"}
             end
           end, ~r/invalid outbound event type/}
        ] do
      emitter = Module.concat(__MODULE__, "InvalidOutbound#{System.unique_integer([:positive])}")
      assert [{^emitter, [error]}] = Dsl.errors(fn -> compile_webhooks(emitter, block) end)
      assert Exception.message(error) =~ diagnostic
    end
  end

  test "Spark identifies the path to a payload version outside the JSON safe integer range" do
    emitter = Module.concat(__MODULE__, UnsafeVersionEmitter)
    version = 9_007_199_254_740_992

    block =
      quote do
        payload_version unquote(version), data: TestPayload, example: %{body: "sample"}
      end

    error =
      assert_raise Spark.Error.DslError, ~r/JSON safe integer range/, fn ->
        compile_payload_declarations(emitter, block)
      end

    assert error.path == [:webhooks, :outbound, :"order.paid", :payload_version, version]
  end

  # One test per case: a Spark compile error leaves builder state in the
  # process dictionary, so each failing compile needs its own test process.
  for {label, block, options} <- [
        {"payload_version without options", quote(do: payload_version(1)), [:data, :example]},
        {"payload_version without data",
         quote(do: payload_version(1, example: %{body: "sample"})), [:data]},
        {"payload_version without example", quote(do: payload_version(1, data: TestPayload)),
         [:example]},
        {"transform without options", quote(do: transform()), [:from, :to, :via]},
        {"transform without from", quote(do: transform(to: 2, via: {TestPayload, :transform})),
         [:from]},
        {"transform without to", quote(do: transform(from: 1, via: {TestPayload, :transform})),
         [:to]},
        {"transform without via", quote(do: transform(from: 1, to: 2)), [:via]}
      ] do
    @missing_block block
    @missing_options options

    test "Spark requires every option: #{label}" do
      emitter = Module.concat(__MODULE__, "MissingOptions#{System.unique_integer([:positive])}")

      error =
        assert_raise Spark.Error.DslError, fn ->
          compile_payload_declarations(emitter, @missing_block)
        end

      message = Exception.message(error)
      assert Enum.any?(@missing_options, &(message =~ "required #{inspect(&1)} option not found"))
    end
  end

  defp compile_payload_declarations(emitter, block) do
    compile_webhooks(
      emitter,
      quote do
        outbound :"order.paid" do
          unquote(block)
        end
      end
    )
  end

  defp compile_webhooks(emitter, block) do
    Module.create(
      emitter,
      quote do
        use Ash.Resource,
          domain: nil,
          data_layer: Ash.DataLayer.Simple,
          extensions: [AshHooks]

        attributes do
          uuid_primary_key(:id)
        end

        webhooks do
          unquote(block)
        end
      end,
      Macro.Env.location(__ENV__)
    )
  end

  defp contract do
    {:ok, contract} = Payload.fetch(Payload.contracts(Emitter, :"order.paid"), 1)
    contract
  end

  defp reverse_members(%Jason.OrderedObject{values: values}) do
    values
    |> Enum.reverse()
    |> Enum.map(fn {key, value} -> {key, reverse_members(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp reverse_members(values) when is_list(values), do: Enum.map(values, &reverse_members/1)
  defp reverse_members(value), do: value

  defp compile_union(types) do
    version = field_version(:union, [types: types], nil)

    %Payload{data: {:object, _, [{:value, "value", union, true}]}} =
      Payload.compile("order.paid", version)

    union
  end

  defp field_version(type, constraints, value) do
    module = Module.concat(__MODULE__, "FieldPayload#{System.unique_integer([:positive])}")

    Module.create(
      module,
      quote do
        use Ash.TypedStruct

        typed_struct do
          field(:value, unquote(Macro.escape(type)),
            constraints: unquote(Macro.escape(constraints))
          )
        end
      end,
      Macro.Env.location(__ENV__)
    )

    %Version{version: 1, data: module, example: %{value: value}}
  end

  defp uuid(prefix) do
    hex = prefix |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(8, "0")
    hex <> "-b2b2-43c3-84d4-e5e5e5e5e5e5"
  end

  defp nested_array_version(arrays) do
    {type, constraints, value} =
      Enum.reduce(1..arrays, {:boolean, [], true}, fn _, {type, constraints, value} ->
        {{:array, type}, [max_length: 1, nil_items?: false, items: constraints], [value]}
      end)

    module = Module.concat(__MODULE__, "NestedArray#{arrays}")

    Module.create(
      module,
      quote do
        use Ash.TypedStruct

        typed_struct do
          field(:child, unquote(Macro.escape(type)),
            constraints: unquote(Macro.escape(constraints))
          )
        end
      end,
      Macro.Env.location(__ENV__)
    )

    %Version{version: 1, data: module, example: %{child: value}}
  end
end
