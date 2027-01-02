# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Keys do
  @moduledoc false
  alias Ash.Resource.Info
  alias AshHooks.Custody.PublicKey
  alias AshHooks.Errors.Invalid.RolledUnderneath
  alias AshHooks.{KeyFormat, KeyIssuing, KeyLifecycle, Phase, PrimaryKey}
  alias AshHooks.KeyLifecycle.{Recovery, ReferenceGuard, Transaction}
  alias AshHooks.KeyRegistry.{Storage, Transitions}
  alias Spark.Dsl.Extension

  def roll(%resource{} = owner, opts) do
    with :ok <- Phase.outside_transaction(resource),
         {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_custody(resource),
         :ok <- KeyLifecycle.validate_roll(resource, opts),
         {:ok, spec, disclosure} <- input(opts, Keyword.get(opts, :slot, :standard), resource) do
      owner
      |> KeyIssuing.run(:roll_secret, [spec], opts, &roll_issued(owner, &1, opts))
      |> disclose(disclosure)
    end
  end

  defp roll_issued(owner, [issued], opts) do
    opts = Keyword.merge(opts, new_secret_ref: issued.ref, new_secret_kind: issued.kind)

    with {:ok, rolled, retired} <- KeyLifecycle.roll_in_transaction(owner, opts),
         do: {:ok, rolled, retired, []}
  end

  def enable_native(%resource{} = owner, opts) do
    with {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- optional_native(resource),
         :ok <- require_custody(resource),
         slot = Keyword.get(opts, :slot, :standard),
         fields = KeyLifecycle.fields(slot),
         nil <- Map.get(owner, fields.ref),
         {:ok, spec, disclosure} <- input(opts, slot, resource) do
      result =
        KeyIssuing.run(owner, :enable_native_signing, [spec], opts, fn issued ->
          values = current_values(issued, fields, opts)
          write_custody(owner, [{fields.ref, [is_nil: true]}], values, opts)
        end)

      disclose(result, disclosure)
    else
      ref when is_binary(ref) -> {:error, :native_key_exists}
      error -> error
    end
  end

  def disable_native(%resource{} = owner, opts) do
    with {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- optional_native(resource),
         :ok <- require_custody(resource),
         :ok <- Phase.outside_transaction(resource) do
      Transaction.run(owner, :disable_native_signing, opts, nil, fn ->
        disable_native_in_transaction(owner, opts)
      end)
    end
  end

  defp disable_native_in_transaction(%resource{} = owner, opts) do
    slots = [:secret_ref, :previous_secret_ref, :legacy_secret_ref, :legacy_previous_secret_ref]

    fence =
      Enum.map(slots, fn field ->
        {field,
         if(is_nil(Map.get(owner, field)), do: [is_nil: true], else: Map.get(owner, field))}
      end)

    values =
      Map.new(Transitions.slots(resource), fn {ref, _kind} -> {ref, nil} end)
      |> Map.merge(Map.new(Transitions.slots(resource), fn {_ref, kind} -> {kind, nil} end))
      |> Map.merge(Map.new(slots, &{&1, nil}))

    with {:ok, updated} <- replace(owner, fence, values, opts),
         {:ok, retired} <- retire_native(owner, opts) do
      {:ok, updated, retired}
    end
  end

  defp retire_native(owner, opts) do
    resource = owner.__struct__

    refs =
      resource
      |> Transitions.slots()
      |> Enum.flat_map(fn {field, kind} ->
        ref = Map.get(owner, field)
        if ref && Map.get(owner, kind), do: [ref], else: []
      end)
      |> Enum.uniq()

    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, retired} ->
      case Transitions.retire(resource, ref, Transitions.now(opts), opts) do
        :ok -> {:cont, {:ok, [ref | retired]}}
        error -> {:halt, error}
      end
    end)
  end

  defp optional_native(resource) do
    if Extension.get_opt(resource, [:endpoint], :native_signing, :required) == :optional,
      do: :ok,
      else: {:error, :native_signing_required}
  end

  def reissue(%resource{} = owner, opts) do
    with :ok <- Phase.outside_transaction(resource),
         {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_custody(resource),
         slot = Keyword.get(opts, :slot, :standard),
         fields = KeyLifecycle.fields(slot),
         expected = Transaction.expected_ref(owner, fields, opts),
         {:ok, current} <- Transaction.read_owner(owner, opts[:tenant], false),
         :ok <- Transaction.check_generation(current, expected, fields),
         {:ok, kind} <- current_kind(current, fields),
         {:ok, spec, disclosure} <- generate(kind, slot, resource) do
      write = &reissue_owner(owner, &1, expected, fields, opts)

      owner
      |> KeyIssuing.run(:reissue_secret, [spec], opts, write)
      |> disclose(disclosure)
    end
  end

  defp reissue_owner(owner, issued, expected, fields, opts) do
    values = current_values(issued, fields, opts)

    with {:ok, current} <- Transaction.read_owner(owner, opts[:tenant], true),
         :ok <- Transaction.check_generation(current, expected, fields),
         {:ok, updated} <- replace(current, [], values, opts) do
      {:ok, updated, [], [expected]}
    end
  end

  defp current_kind(owner, fields) do
    case Map.get(owner, fields.kind) do
      nil -> {:error, :byte_slot}
      kind -> {:ok, kind}
    end
  end

  def recover(%resource{} = owner, opts) do
    with :ok <- Phase.outside_transaction(resource),
         {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_custody(resource),
         slot = Keyword.get(opts, :slot, :standard),
         fields = KeyLifecycle.fields(slot),
         {:ok, spec, disclosure} <- generate(opts[:kind], slot, resource) do
      result =
        KeyIssuing.run(owner, :recover_secret, [spec], opts, fn issued ->
          recover_owner(owner, current_values(issued, fields, opts), fields, opts)
        end)

      disclose(result, disclosure)
    end
  end

  defp recover_owner(owner, values, fields, opts) do
    expected = Transaction.expected_ref(owner, fields, opts)

    with {:ok, current} <- Transaction.read_owner(owner, opts[:tenant], true),
         :ok <- Transaction.check_generation(current, expected, fields),
         {:ok, changes, retired} <- Recovery.plan(current, fields, opts),
         {:ok, updated} <-
           replace(current, [], Map.merge(values, changes), opts, :recover_secret) do
      {:ok, updated, [], retired}
    end
  end

  defp current_values(issued, fields, opts) do
    issued
    |> KeyIssuing.attributes()
    |> Map.put(fields.created_at, Transitions.now(opts))
    |> Map.put(fields.first_used_at, nil)
  end

  def adopt(%resource{} = owner, opts) do
    with :ok <- Phase.outside_transaction(resource),
         {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_custody(resource),
         :ok <- dated_previous(owner),
         {:ok, specs} <- adoption_specs(owner, opts) do
      adopt_specs(owner, specs, opts)
    end
  end

  defp adopt_specs(owner, [], opts) do
    Transaction.run(owner, :adopt_keys, opts, nil, fn -> authorize_adoption(owner, opts) end)
  end

  defp adopt_specs(owner, specs, opts) do
    fence =
      Enum.flat_map(specs, fn spec ->
        [{spec.field, Map.fetch!(owner, spec.field)}, {spec.kind_field, [is_nil: true]}]
      end)

    KeyIssuing.run(owner, :adopt_keys, specs, opts, fn issued ->
      write_custody(owner, fence, KeyIssuing.attributes(issued), opts)
    end)
  end

  defp authorize_adoption(owner, opts) do
    case Transaction.read_owner(owner, opts[:tenant], true) do
      {:ok, nil} ->
        {:error, RolledUnderneath.exception([])}

      {:ok, current} ->
        with :ok <- Transaction.authorize_noop(current, :set_custody_keys, %{}, opts),
             do: {:ok, current, []}

      error ->
        error
    end
  end

  defp dated_previous(owner) do
    undated? =
      Enum.any?([:standard, :legacy], fn slot ->
        fields = KeyLifecycle.fields(slot)
        Map.get(owner, fields.previous_ref) && is_nil(Map.get(owner, fields.retired_at))
      end)

    if undated?, do: {:error, :previous_secret_undated}, else: :ok
  end

  defp adoption_specs(owner, opts) do
    owner.__struct__
    |> Transitions.slots()
    |> Enum.filter(fn {field, kind_field} ->
      Map.get(owner, field) && is_nil(Map.get(owner, kind_field))
    end)
    |> Enum.reduce_while({:ok, []}, fn {field, kind_field}, {:ok, specs} ->
      slot = if field in [:secret_ref, :previous_secret_ref], do: :standard, else: :legacy

      with {:ok, material} <- resolve_byte(owner, Map.fetch!(owner, field), opts),
           {:ok, spec, nil} <- decode(material, slot, owner.__struct__) do
        {:cont, {:ok, specs ++ [%{spec | field: field, kind_field: kind_field}]}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp resolve_byte(owner, ref, opts) do
    case Extension.get_opt(owner.__struct__, [:endpoint], :secret_resolver) do
      nil ->
        {:error, :secret_resolver_required}

      {module, function} ->
        args = if opts[:tenant_aware_secrets], do: [ref, opts[:tenant]], else: [ref]

        case apply(module, function, args) do
          {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
          _ -> AshHooks.Errors.from_custody_result(:invalid_resolver_result)
        end
    end
  end

  defp write_custody(owner, fence, values, opts) do
    with {:ok, updated} <- replace(owner, fence, values, opts),
         do: {:ok, updated, [], []}
  end

  defp replace(owner, fence, values, opts, action \\ :set_custody_keys) do
    resource = owner.__struct__

    result =
      resource
      |> Storage.query()
      |> Ash.Query.do_filter(PrimaryKey.filter(owner))
      |> Ash.Query.do_filter(fence)
      |> Transaction.atomic_write(action, values, opts, %{ash_hooks_issued_attributes: values})

    case result do
      %Ash.BulkResult{status: :success, records: [row]} -> {:ok, row}
      %Ash.BulkResult{status: :success, records: []} -> {:error, RolledUnderneath.exception([])}
      %Ash.BulkResult{errors: [error | _]} -> {:error, error}
    end
  end

  def create(resource, attrs, opts) do
    with :ok <- Phase.outside_transaction(resource),
         {:ok, opts} <- Transaction.options(resource, opts),
         :ok <- require_custody(resource),
         :ok <- ReferenceGuard.check_create(resource, attrs),
         {:ok, specs, disclosure, opts} <- create_specs(resource, opts) do
      resource
      |> create_with_specs(attrs, specs, opts)
      |> disclose(disclosure)
    end
  end

  defp create_with_specs(resource, attrs, specs, opts) do
    operation =
      if Storage.section(resource) == :inbound_source,
        do: :create_source,
        else: :create_with_key

    KeyIssuing.run(resource, operation, specs, opts, fn issued ->
      with {:ok, row} <- create_owner(resource, attrs, issued, opts),
           do: {:ok, row, [], []}
    end)
  end

  defp create_specs(resource, opts) do
    if Storage.section(resource) == :inbound_source do
      with :ok <- check_source_pin_options(opts),
           {:ok, specs, disclosure, opts} <- source_current(resource, opts),
           {:ok, previous} <- source_previous(resource, opts, specs) do
        {:ok, specs ++ previous, disclosure, opts}
      end
    else
      with {:ok, spec, disclosure} <- input(opts, :standard, resource),
           do: {:ok, [spec], disclosure, opts}
    end
  end

  defp check_source_pin_options(opts) do
    if not is_nil(opts[:public_key]) and match?({:standard_webhooks, :v2a, _}, opts[:kind]) and
         (Enum.any?([:generate, :material, :new_secret_ref], &Keyword.has_key?(opts, &1)) or
            active_previous_input?(opts)) do
      {:error, :active_custody_key}
    else
      :ok
    end
  end

  defp active_previous_input?(opts) do
    with true <- Keyword.has_key?(opts, :previous),
         %DateTime{} = retires_at <- opts[:previous_retires_at] do
      DateTime.compare(retires_at, DateTime.utc_now()) == :gt
    else
      _ -> false
    end
  end

  defp source_current(resource, opts) do
    if not is_nil(opts[:public_key]) and
         not Enum.any?([:generate, :material, :new_secret_ref], &Keyword.has_key?(opts, &1)) do
      with {:ok, pin} <-
             PublicKey.new(opts[:public_key], opts[:kind], Storage.option(resource, :key_format)),
           do: {:ok, [], nil, Keyword.put(opts, :public_key, pin.key)}
    else
      with {:ok, spec, disclosure} <- source_input(resource, opts),
           do: {:ok, [spec], disclosure, opts}
    end
  end

  defp source_previous(resource, opts, current) do
    if Keyword.has_key?(opts, :previous),
      do: previous_spec(resource, opts, current, opts[:previous_retires_at]),
      else: {:ok, []}
  end

  defp previous_spec(resource, opts, current, %DateTime{}) do
    kind = Keyword.get(opts, :previous_kind, previous_kind(current))

    with {:ok, spec, nil} <- source_input(resource, material: opts[:previous], kind: kind),
         do: {:ok, [%{spec | field: :previous_secret_ref, kind_field: :previous_secret_kind}]}
  end

  defp previous_spec(_resource, _opts, _current, nil), do: {:error, :previous_secret_undated}
  defp previous_spec(_resource, _opts, _current, _invalid), do: {:error, :invalid_retirement_time}
  defp previous_kind([spec]), do: spec.kind
  defp previous_kind([]), do: nil

  defp create_owner(resource, attrs, issued, opts) do
    action = opts[:action] || Info.primary_action!(resource, :create).name

    attributes =
      issued
      |> KeyIssuing.attributes()
      |> Map.put(:secret_created_at, Transitions.now(opts))
      |> Map.put(:secret_first_used_at, nil)
      |> creation_attributes(resource, issued, opts)

    access =
      Transaction.access(resource, opts, %{ash_hooks_issued_attributes: attributes}) ++
        [require?: Storage.section(resource) != :inbound_source]

    resource
    |> Ash.Changeset.for_create(action, attrs, access)
    |> Ash.create()
  end

  defp tenant_attributes(attributes, resource, tenant) do
    case Info.multitenancy_attribute(resource) do
      nil ->
        attributes

      field ->
        {module, function, args} = Info.multitenancy_parse_attribute(resource)
        value = apply(module, function, [Ash.ToTenant.to_tenant(tenant, resource) | args])
        Map.put(attributes, field, value)
    end
  end

  defp creation_attributes(attributes, resource, issued, opts) do
    if Storage.section(resource) == :inbound_source do
      attributes =
        if opts[:public_key],
          do:
            Map.merge(attributes, %{
              public_key: opts[:public_key],
              public_key_kind: opts[:kind],
              secret_created_at: nil
            }),
          else: attributes

      if Enum.any?(issued, &(&1.field == :previous_secret_ref)),
        do:
          Map.merge(attributes, %{
            previous_secret_created_at: Transitions.now(opts),
            previous_secret_first_used_at: nil,
            previous_secret_retired_at: opts[:previous_retires_at]
          }),
        else: attributes
    else
      tenant_attributes(attributes, resource, opts[:tenant])
    end
  end

  defp input(opts, slot, resource) do
    if Storage.section(resource) == :inbound_source do
      source_input(resource, opts)
    else
      case Enum.filter([:generate, :material, :new_secret_ref], &Keyword.has_key?(opts, &1)) do
        [:generate] -> generate_for_slot(opts[:generate], slot, resource)
        [:material] -> decode(opts[:material], slot, resource)
        _ -> {:error, :key_input_required}
      end
    end
  end

  defp source_input(resource, opts) do
    case Enum.filter(
           [:generate, :material, :new_secret_ref, :public_key],
           &Keyword.has_key?(opts, &1)
         ) do
      [:generate] ->
        source_generate(opts[:generate], resource)

      [:material] ->
        if source_kind?(opts[:kind]) and is_binary(opts[:material]) and opts[:material] != "",
          do: {:ok, spec(:standard, opts[:kind], opts[:material]), nil},
          else: {:error, :invalid_material}

      _ ->
        {:error, :key_input_required}
    end
  end

  defp source_kind?({:standard_webhooks, version}), do: version in [:v1, :v1a]
  defp source_kind?({:sender_hmac, digest}), do: digest in [:sha1, :sha256, :sha384, :sha512]
  defp source_kind?({:legacy_hmac, :sha256}), do: true
  defp source_kind?(_), do: false

  defp source_generate({:standard_webhooks, :v1} = kind, resource),
    do: generate_for_slot(kind, :standard, resource)

  defp source_generate(_kind, _resource), do: {:error, :kind_not_allowed}

  defp generate(kind, slot, resource) do
    if Storage.section(resource) == :inbound_source,
      do: source_generate(kind, resource),
      else: generate_for_slot(kind, slot, resource)
  end

  defp generate_for_slot(kind, slot, resource) do
    if allowed?(kind, slot) do
      material = :crypto.strong_rand_bytes(32)
      format = Storage.option(resource, :key_format)

      with {:ok, key} <- disclosure(kind, material, format),
           do: {:ok, spec(slot, kind, material), key}
    else
      {:error, :kind_not_allowed}
    end
  end

  defp allowed?({:standard_webhooks, version}, :standard), do: version in [:v1, :v1a]
  defp allowed?({:legacy_hmac, :sha256}, :legacy), do: true
  defp allowed?(_kind, _slot), do: false

  defp decode(material, :legacy, _resource) when is_binary(material) and material != "",
    do: {:ok, spec(:legacy, {:legacy_hmac, :sha256}, material), nil}

  defp decode(value, :standard, resource) do
    case KeyFormat.decode(value, Storage.option(resource, :key_format)) do
      {:ok, :hmac_secret, bytes} ->
        {:ok, spec(:standard, {:standard_webhooks, :v1}, bytes), nil}

      {:ok, :ed25519_private, bytes} ->
        {:ok, spec(:standard, {:standard_webhooks, :v1a}, bytes), nil}

      _ ->
        {:error, :invalid_material}
    end
  end

  defp decode(_material, :legacy, _resource), do: {:error, :invalid_material}

  defp spec(slot, kind, material) do
    fields = KeyLifecycle.fields(slot)
    %{field: fields.ref, kind_field: fields.kind, kind: kind, material: material}
  end

  defp disclosure({:standard_webhooks, :v1}, material, format),
    do: KeyFormat.encode(:hmac_secret, material, format)

  defp disclosure({:standard_webhooks, :v1a}, material, format) do
    {public, _} = :crypto.generate_key(:eddsa, :ed25519, material)
    KeyFormat.encode(:ed25519_public, public, format)
  end

  defp disclosure({:legacy_hmac, :sha256}, material, _format), do: {:ok, material}

  defp disclose({:ok, row}, nil), do: {:ok, row}
  defp disclose({:ok, row}, disclosure), do: {:ok, row, disclosure}
  defp disclose(error, _disclosure), do: error

  defp require_custody(resource) do
    if Storage.custodian(resource), do: :ok, else: {:error, :custody_required}
  end
end
