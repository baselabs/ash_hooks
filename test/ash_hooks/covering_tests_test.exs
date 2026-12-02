# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.CoveringTestsTest do
  # Each case builds and cross-references a fixture project in child `mix`
  # processes; run them after the async suite so they do not compete with it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.CoveringTests

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "ash_hooks_covering_#{suffix}")
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    git!(root, ~w(init --quiet))

    write!(root, "mix.exs", """
    defmodule CoveringFixture.MixProject do
      use Mix.Project
      def project, do: [app: :covering_fixture, version: "0.1.0"]
    end
    """)

    commit!(root)
    git!(root, ~w(tag base))
    %{root: root}
  end

  test "selects changed test files in sorted order", %{root: root} do
    write!(root, "test/z_test.exs", "# base\n")
    base = commit!(root)
    write!(root, "test/z_test.exs", "# first edit\n")
    write!(root, "test/a space_test.exs", "# second edit\n")
    commit!(root)

    assert selection(root, [base]) == "test/a space_test.exs\ntest/z_test.exs\n"
  end

  test "selects names and grouped aliases for a changed library module", %{root: root} do
    write!(root, "lib/subject.ex", module_source("CoveringFixture.Subject"))
    write!(root, "test/full_name_test.exs", "alias CoveringFixture.Subject\n")
    write!(root, "test/grouped_test.exs", "alias CoveringFixture.{Other, Subject}\n")
    write!(root, "test/unrelated_test.exs", "alias CoveringFixture.SubjectOther\n")
    base = commit!(root)

    write!(
      root,
      "lib/subject.ex",
      module_source("CoveringFixture.Subject", "\n  def value, do: 1")
    )

    commit!(root)
    compile!(root)

    assert selection(root, [base]) == "test/full_name_test.exs\ntest/grouped_test.exs\n"
  end

  test "selects tests naming a deleted library module from the base", %{root: root} do
    write!(root, "lib/legacy.ex", module_source("Legacy"))
    write!(root, "test/legacy_contract_test.exs", "alias Legacy\n")
    base = commit!(root)

    git!(root, ~w(rm --quiet lib/legacy.ex))
    commit!(root)

    assert selection(root, [base]) == "test/legacy_contract_test.exs\n"
  end

  test "selects the old and new mirror paths for a library rename", %{root: root} do
    write!(root, "lib/original.ex", module_source("CoveringFixture.Moved"))
    write!(root, "test/original_test.exs", "# old mirror\n")
    write!(root, "test/moved_test.exs", "# new mirror\n")
    base = commit!(root)

    git!(root, ~w(mv lib/original.ex lib/moved.ex))
    commit!(root)
    compile!(root)

    assert selection(root, [base]) == "test/moved_test.exs\ntest/original_test.exs\n"
  end

  test "selects a mirror test even when it does not name the module", %{root: root} do
    write!(root, "test/target_test.exs", "# mirror\n")
    base = commit!(root)

    write!(root, "lib/target.ex", module_source("CoveringFixture.Target"))
    commit!(root)
    compile!(root)

    assert selection(root, [base]) == "test/target_test.exs\n"
  end

  test "selects direct xref dependents one edge away", %{root: root} do
    write!(root, "lib/direct.ex", module_source("Direct", "\n  def value, do: Subject.value()"))
    write!(root, "lib/outer.ex", module_source("Outer", "\n  def value, do: Direct.value()"))
    write!(root, "lib/subject.ex", module_source("Subject", "\n  def value, do: 1"))
    write!(root, "test/outer_test.exs", "alias Outer\n")
    write!(root, "test/uses_direct_test.exs", "alias Direct\n")
    base = commit!(root)

    write!(root, "lib/subject.ex", module_source("Subject", "\n  def value, do: 2"))
    commit!(root)
    compile!(root)

    assert selection(root, [base]) == "test/uses_direct_test.exs\n"
  end

  test "runs both lanes for a changed build file", %{root: root} do
    write!(root, "config/config.exs", "import Config\n")
    commit!(root)

    assert selection(root) == "all\n"
    assert selection(root, ~w(base --with-postgres)) == "true\nall\n"
  end

  test "runs both lanes for a changed shared test file", %{root: root} do
    write!(root, "test/nested/shared_support.exs", "# required by tests\n")
    write!(root, "test/nested/user_test.exs", "# user\n")
    base = commit!(root)
    write!(root, "test/nested/shared_support.exs", "# edited\n")
    commit!(root)

    assert selection(root, [base]) == "all\n"
    assert selection(root, [base, "--with-postgres"]) == "true\nall\n"
  end

  test "uses the merge base and returns none for unrelated changes", %{root: root} do
    write!(root, "README.md", "# Fixture\n")
    commit!(root)
    git!(root, ~w(checkout --quiet --detach base))
    write!(root, "test/base_only_test.exs", "# upstream only\n")
    upstream = commit!(root)
    git!(root, ~w(checkout --quiet -))

    assert selection(root, [upstream, "--with-postgres"]) == "false\nnone\n"
  end

  test "uses PostgreSQL for a changed test with a PostgreSQL variant", %{root: root} do
    write!(root, "test/contract_test.exs", "@tag :postgres\n")
    commit!(root)

    assert selection(root, ~w(base --with-postgres)) == "true\ntest/contract_test.exs\n"
  end

  test "uses PostgreSQL for tenancy changes even when the selected test has no tag", %{root: root} do
    write!(root, "test/contract_test.exs", "alias CoveringFixture.Tenancy\n")
    base = commit!(root)
    write!(root, "lib/tenancy.ex", module_source("CoveringFixture.Tenancy"))
    commit!(root)
    compile!(root)

    assert selection(root, [base, "--with-postgres"]) == "true\ntest/contract_test.exs\n"
  end

  test "rejects an invalid base instead of printing a selection", %{root: root} do
    assert_raise Mix.Error, ~r/git merge-base failed/, fn ->
      CoveringTests.run(["missing-base"], root)
    end
  end

  test "requires a base ref" do
    assert_raise Mix.Error, ~r/usage: mix covering_tests/, fn -> CoveringTests.run([]) end
  end

  defp selection(root, args \\ ["base"]) do
    capture_io(fn -> CoveringTests.run(args, root) end)
  end

  defp module_source(name, body \\ ""), do: "defmodule #{name} do#{body}\nend\n"

  defp write!(root, path, content) do
    file = Path.join(root, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content)
  end

  defp compile!(root) do
    {output, status} =
      System.cmd("mix", ~w(compile --warnings-as-errors),
        cd: root,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  defp commit!(root) do
    git!(root, ~w(add --all))
    git!(root, ~w(commit --quiet -m Fixture))
    root |> git!(~w(rev-parse HEAD)) |> String.trim()
  end

  defp git!(root, args) do
    config = ~w(-c core.hooksPath=/dev/null -c commit.gpgsign=false)
    identity = ~w(-c user.name=Fixture -c user.email=fixture@example.invalid)
    {output, status} = System.cmd("git", config ++ identity ++ args, cd: root)
    assert status == 0, "git #{Enum.join(args, " ")} exited #{status}"
    output
  end
end
