# CLAUDE.md

@AGENTS.md

`AGENTS.md` is canonical and wins on any conflict. This file adds only what is
specific to Claude Code.

- Project skill: `.claude/skills/run-cell-lang/`. Its driver runs one program
  through all three backends and checks exit status and output:
  `.claude/skills/run-cell-lang/driver.sh --expect 42 examples/hello.cell`
- The gate outlasts the default Bash timeout: run it in the background with
  output redirected to a log, then read the `== verdict ==` line.
- Before changing a module, read its `//!` comment; it records the decisions.

## Tools beside the gate

```sh
python3 tools/qualify.py --strict      # gate plus a JSON report under .cell-cache/qualification/
tools/sweep-backends.sh                # hunts LLVM/MLIR splits; run after ownership lowering changes
tools/tests/test-gate-integrity.sh     # tests the gate itself
sh tools/tests/test-grok-bots.sh
python3 tools/tests/test_qualify.py
sh tools/measure-result-layouts.sh     # after changing the layout rule in src/cell/abi.zig
sh tools/prelude-signatures.sh ./zig-out/bin/cell
sh tools/check-rule-lists.sh           # stage 11 alone, no build needed
```

`check-rule-lists.sh` requires this file to mention every enforced rule, so run
it after editing here. The list: R1, R2, R2.a, R2.b, R3, R3a, R4, R5, R6, R7,
R8, R9, R10 (one clause), R14, R15, R18. `AGENTS.md` says what each
partial one covers.
