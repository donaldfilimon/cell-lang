# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

@AGENTS.md

`AGENTS.md` is canonical for build, test, layout and invariants, and wins on any
conflict. This file adds what takes several files to see, and what is specific
to Claude Code.

## The whole-program path

A compile is over a module graph, not one file:

1. `load.loadGraph` resolves `use` imports and stem pairs into units.
2. `checkGraph` typechecks and borrow-checks each unit in its own import context.
3. `symbols.decideSymbols` fixes every C ABI name and rejects collisions.
4. `program.compose` clones all units into one AST with those names and drops
   unreferenced bodyless imports.
5. The CLI runs `check` again on the composed AST, then a backend emits it.

`cell check` stops after step 3; `emit` goes through all five (see
`loadForCompilation` in `src/main.zig`), so a bug in `compose` passes `check`.
`compose` also copies each definition field by field: a new slice or `Type` on
an AST definition must be cloned there, and on an enum or struct usually carried
through `hir.lower` as well.

`dropfacts.zig` is the only channel from the borrow checker to HIR cleanup: the
checker implements it, `hir.zig` never imports the checker, and a missing fact
means no drop.

## Claude Code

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
python3 tools/tests/test_zig_parity.py # tests tools/zig-parity.py (active plan)
sh tools/measure-result-layouts.sh     # after changing the layout rule in src/cell/abi.zig
sh tools/prelude-signatures.sh ./zig-out/bin/cell
sh tools/check-rule-lists.sh           # stage 11 alone, no build needed
```

`check-rule-lists.sh` requires this file to mention every enforced rule, so run
it after editing here. The list: R1, R2, R2.a, R2.b, R3, R3a, R4, R5, R6, R7,
R8, R9, R10 (one clause), R14, R15, R18. `AGENTS.md` says what each
partial one covers.
