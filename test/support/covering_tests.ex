# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.CoveringTests do
  use Mix.Task

  @shortdoc "Selects tests that cover changes since the merge base"
  @moduledoc """
  After compiling the test build, run `MIX_ENV=test mix covering_tests BASE_REF`.
  Prints `all`, `none`, or one test path per line in sorted order. Pass
  `--with-postgres` after the base ref to emit a PostgreSQL lane flag (`true`
  or `false`) on the first line as well.
  """

  @suite_inputs ~w(mix.exs mix.lock .tool-versions .formatter.exs test/test_helper.exs
    test/floor/mix.lock test/consumer/mix.exs test/consumer/mix.lock
    .github/workflows/quick.yml .github/workflows/ci.yml .github/postgres.ref .github/postgres-lanes
    scripts/toolchain.sh scripts/postgres-lanes.py)
  @suite_directories ~w(config/ ci/ test/support/ test/fixtures/
    .github/actions/beam/ .github/actions/toolchain/ .github/actions/postgres/)
  @shared_test ~r{\Atest/ash_hooks/outbox_(process|resources|type_resources)\.exs\z}
  @postgres_path ~r{(?:^|[/_])(?:postgres|tenancy|worker|storage|repo_binding)(?:[/_.]|$)}
  @postgres_source ~r{\b(?:AshPostgres|Postgrex|TestPostgres|ASH_HOOKS_POSTGRES|RealReceiver)\b|\b(?:postgres|real_receiver)\s*:|:(?:postgres|real_receiver)\b}

  @impl Mix.Task
  def run(args, root \\ File.cwd!())

  def run([base], root) do
    {tests, _postgres?} = select(base, root)
    print_tests(tests)
  end

  def run([base, "--with-postgres"], root) do
    {tests, postgres?} = select(base, root)
    IO.puts(to_string(postgres?))
    print_tests(tests)
  end

  def run(_args, _root), do: Mix.raise("usage: mix covering_tests BASE_REF [--with-postgres]")

  defp print_tests(:all), do: IO.puts("all")
  defp print_tests([]), do: IO.puts("none")
  defp print_tests(paths), do: IO.puts(Enum.join(paths, "\n"))

  defp select(base, root) do
    merge_base = root |> git!(["merge-base", "--", base, "HEAD"]) |> String.trim()

    changes =
      root
      |> git!(["diff", "--name-status", "-z", "-M", merge_base, "HEAD", "--"])
      |> String.split(<<0>>, trim: true)
      |> diff_entries()

    if Enum.any?(changes, fn {path, _side} -> whole_suite?(path) end) do
      {:all, true}
    else
      select_paths(root, changes, merge_base)
    end
  end

  defp whole_suite?(path) do
    path in @suite_inputs or String.starts_with?(path, @suite_directories) or
      Regex.match?(@shared_test, path)
  end

  defp diff_entries(["D", path | rest]), do: [{path, :old} | diff_entries(rest)]

  defp diff_entries(["R" <> _, old, new | rest]) do
    [{old, :old}, {new, :current} | diff_entries(rest)]
  end

  defp diff_entries([_status, path | rest]), do: [{path, :current} | diff_entries(rest)]
  defp diff_entries([]), do: []

  defp select_paths(root, changes, merge_base) do
    current = for {path, :current} <- changes, do: path
    lib = Enum.filter(current, &lib?/1)
    lib = Enum.uniq(lib ++ direct_dependents(root, lib))
    old_lib = for {path, :old} <- changes, lib?(path), do: path

    modules =
      (Enum.flat_map(lib, &modules_in(read!(root, &1))) ++
         Enum.flat_map(old_lib, &modules_in(git!(root, ["show", "#{merge_base}:#{&1}"]))))
      |> Enum.uniq()
      |> Enum.map(&module_pattern/1)

    suite = MapSet.new(current ++ Enum.map(lib ++ old_lib, &mirror/1))
    selected = matching_tests(root, suite, modules)
    postgres? = postgres_needed?(lib ++ old_lib, selected)

    {selected |> Enum.map(&elem(&1, 0)) |> Enum.sort(), postgres?}
  end

  defp matching_tests(root, suite, modules) do
    for path <- tracked_tests(root),
        source = read!(root, path),
        MapSet.member?(suite, path) or Enum.any?(modules, &Regex.match?(&1, source)) do
      {path, source}
    end
  end

  defp tracked_tests(root) do
    root
    |> git!(["ls-tree", "-r", "--name-only", "-z", "HEAD", "--", "test"])
    |> String.split(<<0>>, trim: true)
    |> Enum.filter(&String.ends_with?(&1, "_test.exs"))
  end

  defp postgres_needed?(_lib, []), do: false

  defp postgres_needed?(lib, tests) do
    Enum.any?(lib, &Regex.match?(@postgres_path, &1)) or
      Enum.any?(tests, fn {path, source} ->
        Regex.match?(@postgres_path, path) or Regex.match?(@postgres_source, source)
      end)
  end

  # Using individual graph edges keeps this to direct dependents for every edge label.
  # The quick workflow compiles first, so xref can read the current build's manifest.
  defp direct_dependents(_root, []), do: []

  defp direct_dependents(root, paths) do
    graph =
      command!(root, "mix", ~w(xref graph --format json --output - --no-compile --no-deps-check))
      |> JSON.decode!()

    for {source, edges} <- graph,
        lib?(source),
        Enum.any?(paths, &Map.has_key?(edges, &1)),
        do: source
  end

  defp lib?(path), do: Regex.match?(~r{\Alib/.*\.exs?\z}, path)

  defp modules_in(source) do
    ~r/^\s*defmodule\s+([A-Z][\w.]*)/m
    |> Regex.scan(source, capture: :all_but_first)
    |> List.flatten()
  end

  defp mirror(path) do
    path
    |> String.replace_prefix("lib/", "test/")
    |> String.replace(~r/\.exs?\z/, "_test.exs")
  end

  defp module_pattern(module) do
    full = "\\b#{Regex.escape(module)}\\b"

    case Enum.split(String.split(module, "."), -1) do
      {[], [_single]} ->
        Regex.compile!(full)

      {parent, [last]} ->
        prefix = parent |> Enum.join(".") |> Regex.escape()
        Regex.compile!("#{full}|\\b#{prefix}\\.\\{[^}]*\\b#{Regex.escape(last)}\\b")
    end
  end

  defp read!(root, path), do: root |> Path.join(path) |> File.read!()
  defp git!(root, args), do: command!(root, "git", args)

  defp command!(root, command, args) do
    case System.cmd(command, args, cd: root, stderr_to_stdout: false) do
      {output, 0} -> output
      {_output, status} -> Mix.raise("#{command} #{hd(args)} failed with exit status #{status}")
    end
  end
end
