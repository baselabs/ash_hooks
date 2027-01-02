# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.EndpointOverlapVerifierTest do
  use ExUnit.Case, async: false

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshHooks.Test.Dsl

  test "the compiler reports verifier refusals without a test collector" do
    assert is_nil(Process.get({Spark.Dsl, :test_collector}))

    for {options, refused?} <- [
          {[max_overlap_seconds: 86_399], true},
          {[max_overlap_seconds: 86_400], false}
        ] do
      module = fixture_module()

      warning =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          Code.compile_quoted(
            quote do
              defmodule unquote(module) do
                unquote(endpoint_body(options))
              end
            end
          )
        end)

      assert String.contains?(warning, "max_overlap_seconds") == refused?
      assert String.contains?(warning, "default_overlap_seconds (86400)") == refused?
      assert String.contains?(warning, "Spark.Error.DslError") == refused?
    end

    IO.puts(
      "VERIFIER COMPILE PROOF: Spark #{Application.spec(:spark, :vsn)}; " <>
        "Code.compile_quoted reported the refused endpoint and accepted the valid control"
    )
  end

  test "a maximum below the built-in effective default is rejected" do
    module = fixture_module()

    errors =
      Dsl.errors(fn ->
        compile_endpoint(module, max_overlap_seconds: 86_399)
      end)

    assert [{^module, [%Spark.Error.DslError{} = error]}] = errors
    assert error.path == [:endpoint, :max_overlap_seconds]
    assert Exception.message(error) =~ "default_overlap_seconds (86400)"
  end

  test "a configured default above the maximum is rejected" do
    module = fixture_module()

    errors =
      Dsl.errors(fn ->
        compile_endpoint(module, max_overlap_seconds: 60, default_overlap_seconds: 61)
      end)

    assert [{^module, [%Spark.Error.DslError{} = error]}] = errors
    assert error.path == [:endpoint, :max_overlap_seconds]
    assert Exception.message(error) =~ "default_overlap_seconds (61)"
  end

  test "the maximum must be a positive integer" do
    for max <- [0, -1, 1.5, "60"] do
      assert_raise Spark.Error.DslError, ~r/max_overlap_seconds/, fn ->
        compile_endpoint(fixture_module(), max_overlap_seconds: max)
      end
    end
  end

  test "the configured default must be a non-negative integer" do
    for default <- [-1, 1.5, "60"] do
      assert_raise Spark.Error.DslError, ~r/default_overlap_seconds/, fn ->
        compile_endpoint(fixture_module(), default_overlap_seconds: default)
      end
    end
  end

  test "unset limits, equality, a zero default, and an uncapped default compile" do
    for opts <- [
          [],
          [max_overlap_seconds: 86_400],
          [max_overlap_seconds: 60, default_overlap_seconds: 60],
          [max_overlap_seconds: 1, default_overlap_seconds: 0],
          [default_overlap_seconds: 120]
        ] do
      errors =
        Dsl.errors(fn ->
          compile_endpoint(fixture_module(), opts)
        end)

      assert errors == []
    end
  end

  test "legacy lifecycle requires the standard lifecycle" do
    module = fixture_module()

    errors =
      Dsl.errors(fn ->
        compile_endpoint(module, key_lifecycle: :off, legacy_key_lifecycle: :on)
      end)

    assert [{^module, [%Spark.Error.DslError{} = error]}] = errors
    assert error.path == [:endpoint, :legacy_key_lifecycle]
    assert Exception.message(error) =~ "requires key_lifecycle :on"
  end

  test "legacy lifecycle off injects no legacy timestamps or actions" do
    for opts <- [[], [legacy_key_lifecycle: :off]] do
      module = fixture_module()
      compile_endpoint(module, opts)

      for field <- legacy_fields() do
        assert is_nil(ResourceInfo.attribute(module, field))
      end

      for action <- [:mark_legacy_current_secret_used, :mark_legacy_previous_secret_used] do
        assert is_nil(ResourceInfo.action(module, action))
      end
    end
  end

  test "legacy lifecycle on injects five nullable timestamps and first-use actions" do
    module = fixture_module()
    compile_endpoint(module, legacy_key_lifecycle: :on)

    standard_roll = ResourceInfo.action(module, :roll_secret)
    legacy_roll = ResourceInfo.action(module, :roll_legacy_secret)
    refute Enum.find(standard_roll.arguments, &(&1.name == :old_ref)).allow_nil?
    assert Enum.find(legacy_roll.arguments, &(&1.name == :old_ref)).allow_nil?

    for field <- legacy_fields() do
      attribute = ResourceInfo.attribute(module, field)
      assert attribute.type == Ash.Type.UtcDatetimeUsec
      assert attribute.allow_nil?
    end

    for action <- [:mark_legacy_current_secret_used, :mark_legacy_previous_secret_used] do
      assert ResourceInfo.action(module, action).type == :update
    end
  end

  defmodule DigestSigner do
    @behaviour AshHooks.V2aSigner
    @impl true
    def sign(_, _), do: :skip
  end

  test "v2a verifies an immutable non-null unique endpoint attribute across tenants" do
    for {fixture, expected} <- [
          {:default, nil},
          {:valid, nil},
          {:missing, "must name"},
          {:nullable, "non-nullable"},
          {:wrong_type, "non-nullable"},
          {:tenant_local, "unique across tenants"},
          {:filtered, "unique across tenants"},
          {:composite, "unique across tenants"},
          {:accepted, "must not be accepted"},
          {:composite_pk, "must name"}
        ] do
      module = fixture_module()

      errors =
        Dsl.errors(fn ->
          Module.create(module, v2a_endpoint_body(fixture), Macro.Env.location(__ENV__))
        end)

      if expected do
        assert [{^module, [%Spark.Error.DslError{} = error]}] = errors
        assert error.path == [:endpoint, :v2a_endpoint_id_attribute]
        assert Exception.message(error) =~ expected
      else
        assert errors == []
      end
    end
  end

  test "v2a refuses a module without the v2a signer behaviour" do
    module = fixture_module()

    assert [{^module, [%Spark.Error.DslError{} = error]}] =
             Dsl.errors(fn -> compile_endpoint(module, v2a_signer: __MODULE__) end)

    assert error.path == [:endpoint, :v2a_signer]
    assert Exception.message(error) =~ "AshHooks.V2aSigner"
  end

  defp v2a_endpoint_body(fixture) do
    name = if fixture == :missing, do: :absent, else: :endpoint_id
    options = [native_signing: :optional, v2a_signer: DigestSigner]

    options =
      if fixture in [:default, :composite_pk],
        do: options,
        else: Keyword.put(options, :v2a_endpoint_id_attribute, name)

    declared_attributes =
      if fixture == :composite_pk do
        quote do
          attribute(:first, :uuid, primary_key?: true, allow_nil?: false)
          attribute(:second, :uuid, primary_key?: true, allow_nil?: false)
        end
      end

    identity =
      if fixture not in [:default, :missing, :composite_pk] do
        keys = if fixture == :composite, do: [:endpoint_id, :tenant_id], else: [:endpoint_id]

        quote do
          identities do
            identity :endpoint_identity, unquote(keys) do
              all_tenants?(unquote(fixture != :tenant_local))
              unquote(if fixture == :filtered, do: tenant_filter())
            end
          end
        end
      end

    accept = if fixture == :accepted, do: [:endpoint_id], else: []
    type = if fixture in [:wrong_type, :default, :composite_pk], do: :integer, else: :string

    quote do
      unquote(endpoint_body(options))

      attributes do
        attribute(:tenant_id, :string, allow_nil?: false)

        attribute(:endpoint_id, unquote(type),
          allow_nil?: unquote(fixture == :nullable),
          public?: true
        )

        unquote(declared_attributes)
      end

      multitenancy do
        strategy(:attribute)
        attribute(:tenant_id)
      end

      actions do
        update :edit do
          accept(unquote(accept))
        end
      end

      unquote(identity)
    end
  end

  # Ash reads a bare name as an attribute only when it carries no quote context.
  defp tenant_filter do
    quote do: where(expr(unquote(Macro.var(:tenant_id, nil)) == "example"))
  end

  defp legacy_fields do
    [
      :legacy_secret_created_at,
      :legacy_secret_first_used_at,
      :legacy_previous_secret_created_at,
      :legacy_previous_secret_first_used_at,
      :legacy_previous_secret_retired_at
    ]
  end

  defp fixture_module do
    module = Module.concat(__MODULE__, "Endpoint#{System.unique_integer([:positive])}")

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    module
  end

  defp compile_endpoint(module, opts) do
    # Module.create runs verification in the defining process, where every
    # supported Spark version can find Spark.Test's collector. Compiler-built
    # modules only gained collector propagation in Spark 2.7.9.
    Module.create(module, endpoint_body(opts), Macro.Env.location(__ENV__))
  end

  defp endpoint_body(opts) do
    {lifecycle, opts} = Keyword.pop(opts, :key_lifecycle, :on)
    options = Enum.map(opts, fn {name, value} -> {name, [], [value]} end)

    quote do
      @moduledoc false
      use Ash.Resource,
        domain: nil,
        validate_domain_inclusion?: false,
        data_layer: AshSqlite.DataLayer,
        extensions: [AshHooks.Endpoint]

      sqlite do
        table("endpoint_overlap_verifier")
        repo(AshHooks.Test.Repo)
      end

      endpoint do
        key_lifecycle(unquote(lifecycle))
        unquote_splicing(options)
      end

      actions do
        defaults([:read])
      end
    end
  end
end
