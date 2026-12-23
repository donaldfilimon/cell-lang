# AGENTS.md

Cell compiler (Zig host) with a C/C++/Swift runtime, emitting a C ABI.
Design: `README.md`, `docs/SPEC.md`, `docs/OWNERSHIP.md`. Current status:
`docs/FEATURES.md`. Example contracts: `examples/README.md`.

**Active plan:** `docs/superpowers/plans/2026-10-08-zig-parity-selfhost.md`.

## Check

```sh
tools/check.sh          # the gate; its exit code is the verdict
```

Fifteen stages plus a verdict: build, tests, corpus, backend agreement, MLIR
lowering, execution, leaks, backend answers, sanitized execution, declared
signatures, rule lists, cli build/run, prelude signatures, cli test, grok bots.
`grep -E '^== '` on a gate log is the authority. It runs well past two minutes.

- `zig build test` and `zig build examples` (only `hello.cell`) prove nothing
  about language behaviour. Do not stop at them.
- A skipped stage (missing LLVM tools, `leaks` or ASan) is a weaker run, not a
  pass. `llc`, `mlir-opt` and `mlir-translate` come from the Homebrew keg, not
  PATH: `/opt/homebrew/opt/llvm/bin`, override with `LLVM_BIN=`.
- Capture exit codes from the command itself, never through `| tail`.
- A failed `zig build` leaves the previous `zig-out/bin/cell` in place.

## Build and focused tests

Zig master, pinned by `.minimum_zig_version` in `build.zig.zon` (the gate
refuses any other `zig version`). When a std API surprises you, read `zig env`'s
`.std_dir`.

**Always pass `-Dswift=false`.** The default builds the Swift bridge, which
hardcodes `/Applications/Xcode-beta.app` paths. C++ stays on unless you pass
`-Dcxx=false`.

```sh
zig build -Dswift=false
zig build test -Dswift=false             # library, CLI and runtime harness; silent on success
zig build test-runtime -Dswift=false     # C ABI harness alone
zig test src/root.zig --test-filter "escaping borrow"
zig test src/cell/borrowck.zig --test-filter "R5"
./zig-out/bin/cell check examples/hello.cell
./zig-out/bin/cell emit --target=c|llvm|mlir examples/hello.cell
./zig-out/bin/cell run examples/arc.cell examples/arc_host.c   # .c positionals are hand-written hosts
./zig-out/bin/cell test tests
```

- `zig build test` does not accept `--test-filter`; run `zig test` on the file.
- **A filter that matches nothing still exits 0** and prints only the unnamed
  tests as passed (`src/root.zig`'s `refAllDecls` block and `typecheck.zig`'s
  imports block), currently `All 2 tests passed.`. Confirm the named test
  appears in the output; counts include those unnamed blocks.
- `src/main.zig` cannot be tested directly (`no module named 'cell'`); its
  tests run only under `zig build test`.
- Add tests with the code you change and cite the count.

After lexer, parser, typecheck, borrowck or codegen changes, run the gate. The
corpus contracts (`examples/README.md`): `examples/*.cell` pass `cell check`;
`examples/future/` fail it; `examples/rejected/` match their `// EXPECT:` line;
`examples/pairing/` is the stem-pairing contract; `examples/signatures/` and
`examples/modules/` are checked too. The gate only sees shapes the
corpus carries, so a fix for a silent miscompile needs an example too.
`examples/leaks/` counts are pinned constants in `tools/check.sh`; never loosen
one.

## Layout

`load.zig` (classifies the extension, pairs `.body`/`.bod` with the same-stem
`.cell`/`.cel`; its diagnostics are not OWNERSHIP.md rules) -> lexer, parser ->
`ast.Module` -> `typecheck.Checker` and `borrowck.Checker`, independent, each
with its own `diag.Bag` -> emit.

- `src/root.zig`: library surface. `src/main.zig`: CLI. Stages in `src/cell/`.
- `borrowck.zig` and `codegen.zig` are roots over `src/cell/borrowck/` and
  `src/cell/codegen/`, whose `tests_*.zig` are pulled in by a `comptime` block
  in the root. The enforced-rule list is read from `borrowck.zig`'s `//!`
  header, so keep it there; gate stage 11 then requires `README.md`,
  `AGENTS.md`, `CLAUDE.md` and `docs/SPEC.md` to mention every rule it names.
- `runtime/cell_rt.h` is the ABI contract: change it and the emitters together.
  The four `extern fn`s in `src/main.zig` pin runtime signatures that the C
  compiler cannot check. `cell build` and `cell run` use the runtime embedded
  in the binary, so rebuild after editing `runtime/`.
- `stdlib/prelude.cell`: bodyless declarations only.

## Status honesty

Syntax is not implementation. Verify by running the compiler.
`docs/SPEC.md` section 12 is the construct-by-construct status index.

- Borrow rules enforced by `borrowck.zig` (its header is the authority): R1,
  R2, R2.a, R2.b, R3, R3a, R4, R5, R6, R7's consumption clause, R8, R9, R14,
  R15, R18, and one clause of R10 (an `arc` value may not be made unique). The
  rest of R10 is designed only, except move-into-`arc` of a whole `owned`
  `String` or list binding at five positions.
- Non-lexical lifetimes cover named loans only. The liveness window whitelists
  one position, a direct call argument. `loanStatusAt` is cross-checked against
  `oracleDead`; a disagreement panics. `liveness.zig` is not what enforces this.
- Leak gaps: the authority is the gate's `== leaks ==` stage, not prose.
- Do not claim "arc never dangles". `docs/OWNERSHIP.md` R11 records only the
  positions that were searched.

**Recurring hazard here:** code or a brief enumerates some forms of a construct
and asserts a property of all of them. It has produced double frees more than
twenty times, found by review rather than by the gate. Ask the question of
every consumption site (including `return`, call argument, list element), every
expression shape (value positions such as `match`, `if` and block tails, not
only places), every source (including a callee's return type) and every exit
path. Make the unknown case refuse (`arcUniqueSource`, `ownedMoveSource`). When
you change a representation, check everything that reads it, and measure with
ASan.

## Backends

- `c` (default): walks the AST; the only backend that lowers the whole
  language. Its drop pass is written to fail toward a leak, and its `arc`
  retain toward retaining; keep both directions. Do not merge
  `emitArcConversion` (type-directed) with `returnedArcNeedsRetain` (position
  policy for `return`).
- `llvm`, `mlir`: go through `hir.lower`; scalar-first. They refuse what they
  cannot lower with a `cannot lower` diagnostic and must never emit plausible
  wrong code. Their ownership cleanup is partial.
- Direction (Donald, 2026-09-21): `.cell -> HIR -> LLVM IR/MLIR` is primary and
  C is emitted only where still needed, so new lowering lands in `hir.lower`
  first. `c` stays default until every LLVM/MLIR leak pin in gate stage 7 reads
  0, then the default becomes `llvm`. Open IR work is specified in
  `docs/superpowers/specs/2026-09-17-ir-*.md`.
- `liveness.zig` mirrors `cfg.Builder`'s traversal function for function;
  change the two walks together.
- `cfg.zig`, `liveness.zig` and `abi.zig` are leaf modules over
  `hir`/`cfg`/`types`; keep them that way so target knowledge cannot bypass
  them.
- Plain `cc` compiles `.ll` (`zig cc -x ir` fails). Never emit a
  `target triple` in IR.
- MLIR must use the `cf` dialect, not `scf`: an early `return` inside `scf.if`
  is rejected obscurely. `mlirmit.zig` writes its own `// lower with:
  mlir-opt ...` line into every emitted module and `tools/check.sh` reads the
  pipeline back from the file; never hardcode a second copy in the script.

## Conventions

Match the Zig already present (master idioms: `std.ArrayList(T) = .empty`,
allocator-passing methods, `std.Io`, `pub fn main(init: std.process.Init)`); do
not rewrite toward older forms. No em dashes in source comments, docs or commit
messages. Gate stage 15 (`tools/check-grok-bots.sh`) requires every overlay
under `.grok/` to name the gate and its traps; run it after editing `.grok/`.
