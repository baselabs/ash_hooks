# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

[
  # CI disables the Mix build lock. The package check and Livebook test also
  # write the candidate archive at the same path.
  parallel: false,
  retry: false,
  tools: [
    {:dialyzer, false},
    {:check_formatter, command: "mix spark.check"},
    {:doctor, false},
    {:reuse,
     command: [
       "pipx",
       "run",
       "--spec",
       "reuse[charset-normalizer]==6.3.0",
       "reuse",
       "lint",
       "-q"
     ]},
    {:ex_doc, command: "mix docs --warnings-as-errors"},
    {:document_dashes,
     command: ["python3", "scripts/check-document-dashes.py", "--docs", "doc"],
     deps: [{:ex_doc, status: :ok}]},
    {:package, command: ["./scripts/check-package.sh"]},
    {:documentation_examples, command: "mix test test/ash_hooks/documentation_examples_test.exs"}
  ]
]
