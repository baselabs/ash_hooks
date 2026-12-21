# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Payload.Type do
  @moduledoc false

  alias Ash.Type.NewType
  alias Ash.TypedStruct
  alias Jason.OrderedObject

  @max_depth 32
  @safe_integer 9_007_199_254_740_991
  @primitive_nodes %{
    Ash.Type.Boolean => :boolean,
    Ash.Type.Date => :date,
    Ash.Type.UtcDatetime => :utc_datetime,
    Ash.Type.UtcDatetimeUsec => :utc_datetime_usec,
    Ash.Type.UUID => :uuid
  }

  def compile(module) do
    case compile_type(module, [], 2, []) do
      {:object, _, _} = node -> node
      _other -> invalid!("data must be an Ash.TypedStruct")
    end
  end

  defp compile_type({:array, item_type} = type, constraints, depth, ancestors) do
    check_container_depth!(depth)
    require_constraints!(type, constraints, [:max_length, :min_length, :items])
    limit = bound!(constraints, :max_length)
    min = min_length!(constraints)

    if min > limit, do: invalid!("array requires valid length bounds")

    item = compile_type(item_type, constraints[:items] || [], depth + 1, ancestors)
    {:array, item, min, limit}
  end

  defp compile_type(type, constraints, depth, ancestors) do
    compile_node(Ash.Type.get_type(type), constraints, depth, ancestors)
  end

  defp compile_node(Ash.Type.Union, constraints, depth, ancestors),
    do: union(constraints, depth, ancestors)

  defp compile_node(Ash.Type.String, constraints, _depth, _ancestors), do: string(constraints)
  defp compile_node(Ash.Type.Integer, constraints, _depth, _ancestors), do: integer(constraints)
  defp compile_node(Ash.Type.Decimal, constraints, _depth, _ancestors), do: decimal(constraints)
  defp compile_node(Ash.Type.Atom, constraints, _depth, _ancestors), do: atom(constraints)

  defp compile_node(type, constraints, depth, ancestors) do
    case Map.fetch(@primitive_nodes, type) do
      {:ok, node} ->
        require_constraints!(type, constraints, [])
        node

      :error ->
        object(type, constraints, depth, ancestors)
    end
  end

  defp object(module, constraints, depth, ancestors) when is_atom(module) do
    if module in ancestors, do: invalid!("cycle in payload types")

    with {:module, ^module} <- Code.ensure_compiled(module),
         true <- Spark.Dsl.is?(module, TypedStruct) do
      check_container_depth!(depth)
      # preserve_nil_values? applies to Ash storage loads. The wire always includes null fields.
      require_constraints!(module, constraints, [:preserve_nil_values?])

      fields =
        Enum.map(TypedStruct.Info.fields(module), fn field ->
          {field.name, Atom.to_string(field.name),
           compile_type(field.type, field.constraints, depth + 1, [module | ancestors]),
           field.allow_nil?}
        end)

      {:object, module, fields}
    else
      _other -> invalid!("unsupported Ash payload type #{inspect(module)}")
    end
  end

  defp check_container_depth!(depth) do
    if depth > @max_depth, do: invalid!("payload exceeds depth #{@max_depth}")
  end

  defp union(constraints, depth, ancestors) do
    # Ash's storage mode and source propagation have no effect on these TypedStruct variants.
    require_constraints!(Ash.Type.Union, constraints, [:types, :storage, :include_source?])
    types = Keyword.get(constraints, :types, [])

    variants = Enum.map(types, &compile_variant(&1, depth, ancestors))

    if variants == [] or
         Enum.uniq_by(variants, fn {_name, key, tag, _node} -> {key, tag} end) != variants,
       do: invalid!("union tag selectors must be distinct")

    {:union, variants}
  end

  defp compile_variant({name, opts}, depth, ancestors) do
    with {:object, _module, _fields} = node <-
           compile_type(opts[:type], opts[:constraints] || [], depth, ancestors),
         tag when is_atom(tag) or is_binary(tag) <- opts[:tag],
         true <- not is_nil(tag) and Keyword.has_key?(opts, :tag_value) do
      key = to_string(tag)
      {wire, node} = variant_tag(node, key, opts)
      {name, key, wire, node}
    else
      _invalid -> invalid!("union variants must be tagged Ash.TypedStructs")
    end
  end

  defp variant_tag({:object, module, fields} = node, key, opts) do
    case List.keyfind(fields, key, 1) do
      {_, ^key, type, nullable?} ->
        {field_tag(type, opts[:tag_value], nullable?), node}

      nil ->
        unless opts[:cast_tag?] == false,
          do: invalid!("a cast union tag must be declared on the variant")

        wire = tag_literal(opts[:tag_value])
        {wire, {:object, module, [{nil, key, {:const, wire}, false} | fields]}}
    end
  end

  defp field_tag(_type, nil, true), do: nil

  defp field_tag(type, input, _nullable?) do
    with {:ok, value} <- Ash.Type.cast_input(tag_ash_type(type), input),
         wire <- encode(type, value),
         {:ok, _value} <- decode(type, wire) do
      wire
    else
      _invalid -> invalid!("union tag violates its declared field contract")
    end
  end

  defp tag_literal(value) when value in [nil, true, false], do: value
  defp tag_literal(value) when is_atom(value), do: Atom.to_string(value)
  defp tag_literal(value) when is_binary(value), do: value
  defp tag_literal(_value), do: invalid!("union tags must be scalar literals")

  defp tag_ash_type({:string, _, _}), do: :string
  defp tag_ash_type({:atom, _}), do: :atom
  defp tag_ash_type({:integer, _, _}), do: :integer
  defp tag_ash_type(:boolean), do: :boolean
  defp tag_ash_type(_node), do: invalid!("union tags must be scalar literals")

  defp string(constraints) do
    require_constraints!(Ash.Type.String, constraints, [
      :max_length,
      :min_length,
      :length_count,
      :trim?,
      :allow_empty?
    ])

    max = bound!(constraints, :max_length)
    min = min_length!(constraints)

    unless constraints[:length_count] == :codepoints and constraints[:trim?] == false and
             constraints[:allow_empty?] == true and min <= max do
      invalid!("string requires codepoint bounds, trim?: false and allow_empty?: true")
    end

    {:string, min, max}
  end

  defp integer(constraints) do
    require_constraints!(Ash.Type.Integer, constraints, [:min, :max])
    {min, max} = {constraints[:min], constraints[:max]}

    if is_integer(min) and is_integer(max) and min >= -@safe_integer and max <= @safe_integer and
         min <= max do
      {:integer, min, max}
    else
      invalid!("integer requires min and max within the JSON safe integer range")
    end
  end

  defp decimal(constraints) do
    require_constraints!(Ash.Type.Decimal, constraints, [:precision, :scale, :min])
    precision = bound!(constraints, :precision)
    scale = bound!(constraints, :scale)
    nonnegative? = Keyword.has_key?(constraints, :min)

    if precision == 0 or (nonnegative? and !zero?(constraints[:min])),
      do: invalid!("decimal requires positive precision, scale and an optional zero minimum")

    {:decimal, precision, scale, nonnegative?}
  end

  defp zero?(value), do: is_struct(value, Decimal) and Decimal.equal?(value, Decimal.new(0))

  defp atom(constraints) do
    require_constraints!(Ash.Type.Atom, constraints, [:one_of])

    values = constraints[:one_of]

    if is_list(values) and values != [] and Enum.all?(values, &(is_atom(&1) and not is_nil(&1))) do
      {:atom, Map.new(values, &{Atom.to_string(&1), &1})}
    else
      invalid!("atom requires a nonempty one_of list")
    end
  end

  defp bound!(constraints, key) do
    case constraints[key] do
      value when is_integer(value) and value >= 0 and value <= @safe_integer -> value
      _value -> invalid!("payload requires a finite #{key}")
    end
  end

  defp min_length!(constraints),
    do: bound!(Keyword.put_new(constraints, :min_length, 0), :min_length)

  defp require_constraints!(type, constraints, allowed) do
    case Keyword.drop(constraints, allowed) do
      [] ->
        :ok

      additional ->
        defaults = constraint_defaults(type)

        unsupported =
          for {key, value} <- additional, Keyword.fetch(defaults, key) !== {:ok, value}, do: key

        if unsupported != [],
          do: invalid!("unsupported payload constraints #{inspect(unsupported)}")
    end
  end

  defp constraint_defaults(type) do
    if is_atom(type) and NewType.new_type?(type) do
      # NewTypes initialize their own defaults, including UTC precision and TypedStruct fields.
      {:ok, defaults} = Ash.Type.init(type, [])
      defaults
    else
      for {key, options} <- Ash.Type.constraints(type),
          {:ok, default} <- [Keyword.fetch(options, :default)],
          do: {key, default}
    end
  end

  defp invalid!(message), do: raise(ArgumentError, message)

  def admit({:object, module, _} = node, input) when is_struct(input, module) do
    with {:ok, ^input} <- Ash.Type.cast_input(module, input),
         {:ok, ^input} <- Ash.Type.apply_constraints(module, input, []),
         wire <- encode(node, input),
         {:ok, _typed} <- decode(node, wire) do
      {:ok, wire}
    else
      _failure -> :error
    end
  rescue
    _error -> :error
  end

  def admit(_node, _input), do: :error

  def encode({:object, module, fields}, data) when is_struct(data, module) do
    fields
    |> Enum.map(fn
      {nil, key, {:const, value}, false} ->
        {key, value}

      {name, key, node, nullable?} ->
        {key, encode_nullable(node, Map.fetch!(data, name), nullable?)}
    end)
    |> OrderedObject.new()
  end

  def encode({:array, node, _, _}, values), do: Enum.map(values, &encode(node, &1))

  def encode({:union, variants}, %Ash.Union{type: type, value: data}) do
    {^type, key, tag, node} = List.keyfind(variants, type, 0)
    %OrderedObject{values: values} = encoded = encode(node, data)
    {^key, ^tag} = List.keyfind(values, key, 0)
    encoded
  end

  def encode({:atom, _values}, value) when is_atom(value) and not is_nil(value),
    do: Atom.to_string(value)

  def encode({:decimal, _precision, scale, _nonnegative?}, %Decimal{} = value),
    do: decimal_string(value, scale)

  def encode(:date, %Date{calendar: Calendar.ISO} = value), do: Date.to_iso8601(value)
  def encode(:utc_datetime, %DateTime{} = value), do: timestamp(value, 0)
  def encode(:utc_datetime_usec, %DateTime{} = value), do: timestamp(value, 6)
  def encode({:integer, _, _}, value) when is_integer(value), do: value
  def encode({:string, _, _}, value) when is_binary(value), do: value
  def encode(:uuid, value) when is_binary(value), do: value
  def encode(:boolean, value) when is_boolean(value), do: value

  defp encode_nullable(_node, nil, true), do: nil
  defp encode_nullable(node, value, _nullable?), do: encode(node, value)

  def timestamp(
        %DateTime{calendar: Calendar.ISO, time_zone: "Etc/UTC", utc_offset: 0, std_offset: 0} =
          value,
        precision
      ) do
    {microseconds, _} = value.microsecond
    DateTime.to_iso8601(%{value | microsecond: {microseconds, precision}})
  end

  defp decimal_string(%Decimal{coef: coefficient, exp: exponent} = value, scale) do
    digits = byte_size(Integer.to_string(coefficient))

    if max(digits + exponent, 1) + scale > 1_048_576 or exponent < -scale,
      do: invalid!("decimal exceeds the payload bounds")

    value = if coefficient == 0, do: Decimal.new(0), else: value
    [integer | fraction] = String.split(Decimal.to_string(value, :normal), ".")

    if scale == 0,
      do: integer,
      else: integer <> "." <> String.pad_trailing(List.first(fraction) || "", scale, "0")
  end

  # Puts each object's members into declared order so that `decode/2` reads
  # them. Every member name must be unique and declared.
  def order({:object, _module, fields}, %OrderedObject{values: pairs}) do
    members = Map.new(pairs)

    if map_size(members) == length(pairs) and length(pairs) == length(fields) do
      fields
      |> collect(fn {_name, key, node, _nullable?} ->
        case Map.fetch(members, key) do
          {:ok, nil} -> {:ok, {key, nil}}
          {:ok, value} -> with {:ok, ordered} <- order(node, value), do: {:ok, {key, ordered}}
          :error -> :error
        end
      end)
      |> case do
        {:ok, ordered} -> {:ok, OrderedObject.new(ordered)}
        :error -> :error
      end
    else
      :error
    end
  end

  def order({:array, node, _min, _max}, values) when is_list(values),
    do: collect(values, &order(node, &1))

  def order({:union, variants}, %OrderedObject{values: pairs} = object) do
    case Enum.filter(variants, fn {_name, key, tag, _node} -> {key, tag} in pairs end) do
      [{_name, _key, _tag, node}] -> order(node, object)
      _none_or_ambiguous -> :error
    end
  end

  def order(_node, value), do: {:ok, value}

  def decode({:object, module, fields}, %OrderedObject{values: pairs}) do
    with true <- length(pairs) == length(fields),
         {:ok, values} <- decode_fields(fields, pairs) do
      {:ok, struct(module, Keyword.delete(values, nil))}
    end
  end

  def decode({:array, node, min, max}, values) when is_list(values) do
    count = length(values)
    if count >= min and count <= max, do: collect(values, &decode(node, &1)), else: :error
  end

  def decode({:union, variants}, %OrderedObject{values: pairs} = object) do
    variants
    |> Enum.flat_map(fn {name, key, tag, node} ->
      with {^key, ^tag} <- List.keyfind(pairs, key, 0),
           {:ok, data} <- decode(node, object) do
        [%Ash.Union{type: name, value: data}]
      else
        _other -> []
      end
    end)
    |> case do
      [%Ash.Union{} = union] -> {:ok, union}
      _other -> :error
    end
  end

  def decode({:string, min, max}, value) when is_binary(value) do
    if String.valid?(value) do
      count = value |> String.to_charlist() |> length()
      if count >= min and count <= max, do: {:ok, value}, else: :error
    else
      :error
    end
  end

  def decode({:integer, min, max}, value)
      when is_integer(value) and value >= min and value <= max,
      do: {:ok, value}

  def decode({:atom, values}, value) when is_binary(value), do: Map.fetch(values, value)
  def decode(:boolean, value) when is_boolean(value), do: {:ok, value}
  def decode({:const, expected}, value) when expected === value, do: {:ok, value}
  def decode(:uuid, value), do: formatted(value, :uuid, &{:ok, &1})
  def decode(:date, value), do: formatted(value, :date, &Date.from_iso8601/1)
  def decode(:utc_datetime, value), do: formatted(value, :utc_datetime, &decode_datetime/1)

  def decode(:utc_datetime_usec, value),
    do: formatted(value, :utc_datetime_usec, &decode_datetime/1)

  def decode({:decimal, precision, scale, nonnegative?}, value) when is_binary(value) do
    with {decimal, ""} <- Decimal.parse(value),
         %Decimal{coef: coefficient, sign: sign} = decimal <- normalize_decimal(decimal),
         true <- byte_size(Integer.to_string(coefficient)) <= precision,
         true <- not nonnegative? or sign == 1,
         ^value <- decimal_string(decimal, scale) do
      {:ok, decimal}
    else
      _failure -> :error
    end
  end

  def decode(_node, _value), do: :error

  defp decode_fields(fields, pairs) do
    collect(Enum.zip(fields, pairs), fn
      {{name, key, _node, true}, {key, nil}} ->
        {:ok, {name, nil}}

      {{name, key, node, _nullable?}, {key, value}} ->
        with {:ok, decoded} <- decode(node, value), do: {:ok, {name, decoded}}

      _mismatch ->
        :error
    end)
  end

  defp collect(values, fun) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case fun.(value) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        _failure -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp decode_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> {:ok, datetime}
      _invalid -> :error
    end
  end

  defp formatted(value, type, parse) when is_binary(value) do
    if Regex.match?(format(type), value),
      do: parse.(value),
      else: :error
  end

  defp formatted(_value, _type, _parse), do: :error

  # The decoder and the exported schema share these sources: the schema
  # pattern is the regex source without its \A and \z anchors.
  defp format(:uuid), do: ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  defp format(:date), do: ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/
  defp format(:utc_datetime), do: ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/

  defp format(:utc_datetime_usec),
    do: ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z\z/

  defp normalize_decimal(%Decimal{coef: 0}), do: Decimal.new(0)

  defp normalize_decimal(%Decimal{coef: coefficient, exp: exponent} = value)
       when is_integer(coefficient) do
    digits = Integer.to_string(coefficient)
    significant = String.trim_trailing(digits, "0")

    %{
      value
      | coef: String.to_integer(significant),
        exp: exponent + byte_size(digits) - byte_size(significant)
    }
  end

  defp normalize_decimal(_value), do: :error

  def schema({:object, _module, fields}) do
    object_schema(
      Enum.map(fields, fn {_name, key, node, nullable?} ->
        field = schema(node)
        {key, if(nullable?, do: %{"anyOf" => [field, %{"type" => "null"}]}, else: field)}
      end)
    )
  end

  def schema({:array, node, min, max}),
    do: %{"type" => "array", "items" => schema(node), "minItems" => min, "maxItems" => max}

  def schema({:union, variants}) do
    %{
      "oneOf" =>
        Enum.map(variants, fn {_name, key, tag, node} ->
          update_in(schema(node), ["properties", key], &Map.put(&1, "const", tag))
        end)
    }
  end

  def schema({:integer, min, max}),
    do: %{"type" => "integer", "minimum" => min, "maximum" => max}

  def schema({:string, min, max}),
    do: %{"type" => "string", "minLength" => min, "maxLength" => max}

  def schema({:atom, values}), do: %{"type" => "string", "enum" => Enum.sort(Map.keys(values))}
  def schema(:boolean), do: %{"type" => "boolean"}
  def schema({:const, value}), do: %{"const" => value}
  def schema(:date), do: formatted_schema("date", :date)
  def schema(:utc_datetime), do: formatted_schema("date-time", :utc_datetime)
  def schema(:utc_datetime_usec), do: formatted_schema("date-time", :utc_datetime_usec)
  def schema(:uuid), do: formatted_schema("uuid", :uuid)

  def schema({:decimal, precision, scale, nonnegative?}) do
    # The distance between the first and last nonzero digits determines the
    # smallest Ash coefficient. Padding to the declared scale adds no digits
    # to this span.
    span = "(?![^1-9]*[1-9](?:\\.?[0-9]){#{precision - 1}}[0-9.]*[1-9])"
    sign = if nonnegative?, do: "", else: "(?:-(?=[0-9.]*[1-9]))?"
    fraction = if scale == 0, do: "", else: "\\.[0-9]{#{scale}}"

    %{
      "type" => "string",
      "pattern" => "^" <> span <> sign <> "(?:0|[1-9][0-9]*)" <> fraction <> "(?![\\s\\S])"
    }
  end

  def object_schema(fields) do
    %{
      "type" => "object",
      "properties" => Map.new(fields),
      "required" => Enum.map(fields, &elem(&1, 0)),
      "additionalProperties" => false
    }
  end

  defp formatted_schema(name, type) do
    "\\A" <> anchored = Regex.source(format(type))
    pattern = String.replace_suffix(anchored, "\\z", "")
    %{"type" => "string", "format" => name, "pattern" => "^" <> pattern <> "(?![\\s\\S])"}
  end
end
