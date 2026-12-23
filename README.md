# Cell

**Cell** is a systems language that combines:

| From | What Cell takes |
|------|-----------------|
| **Rust** | Ownership, borrowing, move semantics, algebraic data types, `Result` |
| **Swift** | Value/reference clarity, ergonomic syntax, optionals (`T?`), ARC for shared objects |
| **Zig** | Explicit control, comptime-friendly host, zero-hidden-control-flow ethos, C ABI first |

The **toolchain host** is Zig **0.18 master** (`build.zig`), and the project
first-class supports:

- **`.zig`**: compiler, typechecker, codegen driver
- **`.c` / `.cpp`**: runtime + C++ helpers
- **`.swift`**: optional Apple-platform bridge
- **`.cell` / `.cel` / `.body` / `.bod`**: Cell source programs

## Documentation

- **[`docs/SPEC.md`](docs/SPEC.md)**: the language specification. Every
  construct is tagged **implemented**, **parsed but not enforced**, or
  **designed but not implemented**, and the tags were assigned by reading the
  source and running the compiler.
- **[`docs/OWNERSHIP.md`](docs/OWNERSHIP.md)**: the numbered, enforceable rules
  a borrow checker must implement, each with a violating example and the
  diagnostic a user should see.
- **[`examples/README.md`](examples/README.md)**: the pass/fail contract every
  example satisfies, and how to check it.
- **`runtime/cell_rt.h`**: the authoritative C ABI value model.

## Layout

```
cell-lang/
  build.zig / build.zig.zon   # Zig master multi-language build
  src/                        # Cell compiler (Zig)
  runtime/                    # C + C++ runtime (cell_rt)
  swift/                      # Swift bridge (CellBridge.swift)
  docs/                       # language specification and ownership rules
  examples/                   # .cell samples, with checkable expectations
  stdlib/                     # prelude and compile-time declarations
```

## Ownership keywords

```cell
owned T        // unique owner (Rust T / move)
shared T       // immutable borrow (Rust &T, Swift borrowing)
exclusive T    // mutable borrow (Rust &mut T, Swift inout)
arc T          // shared ownership (Swift class / Arc)
copy T         // value / trivial copy (Swift struct default)
```

Ownership defaults to `owned` when omitted, in every position, so a bare
`f(x)` is a move. Move, aliasing, escape, immutable-assignment and call-site
agreement rules are enforced, and so is `arc` retain/release in the C backend.
See *Status* for what that does and does not cover.

## Source file extensions

Cell recognizes four extensions in two roles: `.cell` and `.cel` are module
files, `.body` and `.bod` are body files, and a body is paired to its module by
filename stem. `docs/SPEC.md` section 1.2 is normative, and
`examples/pairing/` is a worked example.

Stem pairing is implemented: `cell check examples/pairing/geometry.body`
resolves names from `geometry.cell`. A body with no stem-mate is an error.
`.txt` and extensionless paths still load as a standalone module.

## Requirements

- Zig master `0.18.0-dev.1936+475c4cee8` (pinned in `build.zig.zon`; migrated 2026-12-22).
- A C toolchain (Clang).
- Optional: C++20 (`-Dcxx=true`, default on).
- Optional: Swift (`swiftc`, macOS; `-Dswift=true`, default on).

## Build

The canonical checkout is `~/sources/repos/cell-lang`.

```sh
cd ~/sources/repos/cell-lang

# zig + c + cxx, the verified configuration
zig build -Dswift=false

# full host, including the Swift bridge (macOS)
zig build

# zig + c only
zig build -Dswift=false -Dcxx=false

# run the CLI
zig build run -Dswift=false -- version
zig build run -Dswift=false -- check examples/hello.cell
zig build run -Dswift=false -- dump  examples/ownership.cell
zig build run -Dswift=false -- emit  examples/hello.cell

# tests
zig build test -Dswift=false
```

Two notes on the build, both worth knowing before you trust a green result:

- `-Dswift=false` is the configuration this tree's documentation was verified
  against. The default Swift path hardcodes `/Applications/Xcode-beta.app`
  library paths in `build.zig`, so it is machine-specific.
- Always pass `-Dswift=false` unless you are deliberately testing the Swift
  bridge. `zig build test -Dswift=false` now covers typecheck, borrow check,
  and emit, including a `cc -c` of generated C.

## Status

Cell has three backends with different current coverage. The primary pipeline
is `.cell -> HIR -> LLVM IR / MLIR` (ruled 2026-09-21), with C emitted only
where it is still needed: C is today the only backend that lowers the whole
language, and it stays the default `--target` until every LLVM and MLIR leak
pin in gate stage 7 reads 0 (at the ruling, `LEAK_IR_OWNED_STRING_*` 3000,
`LEAK_IR_STRING_CONVERSION_*` 9000 and `LEAK_OWNED_STRING_*` 8 per backend in
`tools/check.sh`), when the default flips to LLVM. Parsing, checking,
lowering, execution and resource cleanup are separate capabilities. See
[the capability matrix](docs/FEATURES.md) for current boundaries and the
[completion program](docs/superpowers/plans/2026-09-08-full-language-completion.md)
for the approved parity and release target.

`cell check` typechecks and borrow-checks. The retained fixture contracts say
that C emission compiles for `examples/hello.cell`,
`examples/control_flow.cell`, and `examples/ownership.cell`; the recorded
execution expectations are `42` for `examples/hello.cell` and a live refcount
for `examples/arc.cell` linked with `examples/arc_host.c`. A current
qualification report, rather than these present source descriptions, is the
evidence that those contracts pass on a particular revision and machine.

`cell run examples/hello.cell` compiles that file's C against an embedded copy
of the runtime with `$CC` (default `cc`) in a temporary directory, executes
it, and returns the program's own exit status (a signal death comes back as
128 plus the signal number, the shell convention). `cell build -o hello
examples/hello.cell` leaves the executable behind instead; without `-o` the
output is the source stem. Both are the C path only today (`--target=llvm`/`mlir`
are refused with a pointer to `emit`), because C is still the only backend
that lowers the whole language. A positional ending in `.c` is a
hand-written host for the program's bodyless declarations, handed to cc as
given between the emitted C and the runtime, so
`cell run examples/arc.cell examples/arc_host.c` prints the live refcount 13
and `examples/owned_string.cell` with its host prints 44. Scalar `T?` and
`Result<T, E>` values construct and match through the C backend
(`examples/optionals.cell` prints 43, `examples/results.cell` prints 9),
and since 2026-09-17 through LLVM and MLIR too, for scalar payloads; an owning
`String?` or String-sided Result is C only (`docs/FEATURES.md` TYPE-04,
TYPE-06, PAT-02). Every other
command refuses a `.c` positional rather than loading it as Cell source.
`cell test [dir]` runs every `.cell` program in a directory (default
`tests/`) through the run recipe, honours `// EXPECT-OUTPUT:`, and exits 0
(all passed), 1 (any failed) or 2 (missing directory or no program). An
empty suite is never green. The prelude links through `cell build`/`cell
run` (`examples/prelude.cell` prints 123); gate stage 13 keeps every
emitted prelude prototype in `runtime/cell_rt.h`; stage 14 pins `cell
test`.

`cell emit --target=llvm` and `cell emit --target=mlir` produce textual LLVM IR
and MLIR by way of a typed IR in `src/cell/hir.zig`. Their retained execution
contracts expect `examples/backends.cell` to print `24` through all three
backends and `examples/hello.cell` to print `42`. The gate tests those outputs;
this paragraph does not claim a fresh run.

The LLVM and MLIR backends, the primary direction but not yet complete, are
deliberately **scalar-first**, with selected aggregate
operations. Support depends on ownership, expression position and ABI placement,
not just the type name. Unsupported operations should produce `cannot lower`;
the gate separately records disclosed ABI defects where this contract is still
incomplete. Runtime aggregate helpers that are `static inline` need callable
equivalents before IR backends can use them. The MLIR backend carries structs
as `!llvm.struct`, including the `examples/hello.cell` execution contract.

Enforced ownership rules, read off `src/cell/borrowck.zig`'s own header
rather than from memory: **R1, R2, R2.a, R2.b, R3, R3a, R4, R5, R6, R7's
consumption clause, R8, R9,
R14, R15 and R18**, plus one clause of **R10** (an `arc` value may not be made
unique, refused at **six** consumption sites). `arc` retain and release are
emitted by the C backend, with the gaps named honestly in
`docs/OWNERSHIP.md` R11 and measured rather than guessed.

That sentence claimed to be read off the header and was not: it omitted R2.a,
R2.b, R9 and R18, said four positions where the header says six, and named
non-lexical lifetimes as unimplemented. **Non-lexical lifetimes ARE enforced
for named loans** (slices 1 and 2 of `docs/OWNERSHIP.md` 0.3): a named loan
ends as soon as its holder is provably never reached again. Only slice 3, a
taint closure over derived bindings, is absent, and `let exclusive f = e`
therefore stays `ineligible`, which rejects, and rejecting is safe. The list
even contradicted itself, since the paragraph below names R2.a as a rule that
loops brought in. Cite the header; do not copy it.

Still designed and not implemented: generics and enum payloads. Scalar
`Result<T, E>` constructs and matches in all three backends
(`examples/results.cell` prints 9 on each). `.cell`/`.cel` modules pair with
`.body`/`.bod` by stem. See `docs/SPEC.md` section 12 and `docs/OWNERSHIP.md`.

**Loops exist.** `while` and `loop` are statements, with `break`, `continue`,
and labelled exits; the retained `examples/loops.cell` contract expects `55`
from all three backends. An earlier
version of this section said the opposite and cited a rejected
example that no longer exists, which is the kind of claim this project's own
status-honesty standard exists to prevent. Loops also brought their own
ownership rule, R2.a, for a move inside a loop body. `for name in start..end`
over `Int` ranges runs on all three backends (`examples/for_range.cell` prints
24); there is no collection iteration.

Cell has no measured performance characteristics and no ABI-stability
guarantee. Memory-safety claims cover only the rules the checker actually
enforces.

## Checking any of this yourself

`tools/check.sh` is the local compiler gate and its exit code is the verdict.
Its fifteen stages cover build, unit tests, corpus contracts, backend acceptance
agreement, MLIR lowering, execution, disclosed leak fixtures, backend answers,
AddressSanitizer execution, declared ABI signatures, rule-list agreement
with `src/cell/borrowck.zig`'s header, `cell build`/`cell run` through
the embedded runtime, prelude signatures (stage 13: emitted prototypes match
`runtime/cell_rt.h`), `cell test` (stage 14: a directory of programs
through the run recipe), and grok bots (stage 15: the project Grok overlays
under `.grok/` still name this gate, `-Dswift=false` and the `--test-filter`
trap). Signature-only
fixtures participate in lowering validation. A clean gate can retain explicitly
pinned defects; those disclosures are separate from release qualification.

```sh
zig build -Dswift=false     # -Dswift=false is required; see Requirements
tools/check.sh
```

For a structured report and preserved log, run:

```sh
python3 tools/qualify.py --strict
# Optional output destination; defaults to .cell-cache/qualification/
python3 tools/qualify.py --strict --report /private/tmp/cell-report.json
```

The report records the source revision and content fingerprint before and
after the run, tool versions, observed test counts, actual stages, skips,
disclosures and process status. `--strict` rejects skipped checks and missing
stages. `--release` adds clean-input and zero-disclosure requirements to this
local gate. `local_gate_ready` describes that local result; `release_ready`
remains false until complete feature, platform and extracted-package evidence
is evaluated. This command cannot certify the full language or all platforms.

To run one program of your own through all three backends,
`.claude/skills/run-cell-lang/driver.sh --expect <value> yourfile.cell` emits,
compiles, links, runs and compares for each. It checks the program's exit
status as well as its output, because a program that prints the right answer
and then dies is not a pass.

Counts are deliberately not quoted here. The test count moved by more than
thirty in a single evening, and a number this file cannot keep current is worse
than no number: run the gate and read its own output.

## License

MIT
