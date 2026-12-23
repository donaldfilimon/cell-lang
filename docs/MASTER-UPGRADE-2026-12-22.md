# Zig master migration: 2026-12-22

The pin moves from `0.18.0-dev.1708+99ab0934a` to
`0.18.0-dev.1936+475c4cee8` (`475c4cee8e`, 228 commits ahead in
`ziglang/zig`). Installed and selected with `zvm`; the previous version stays
installed for rollback. The official `aarch64-macos` archive from
`ziglang.org/download/index.json` has SHA-256
`a5b993c26a618cfa07ff4412c3e8efb77ed04c49df7a601d39dc7dfe33fd17d5`.

Source changes:

- Managed hash-map APIs are gone in the new standard library. `std.StringHashMap`
  and `std.AutoHashMap` (and their `*Unmanaged` aliases) now resolve to
  `std.hash_map.String`/`std.hash_map.Auto`, with `.empty` initialization and
  allocator passed to mutating methods and `deinit`. Migrated
  `src/cell/{program,load,typecheck,symbols,borrowck,borrowck/model,borrowck/resource,codegen/module}.zig`
  to the canonical `std.hash_map.*` names and unmanaged call shape.
- `std.debug.assert` is now an alias for `std.lang.assert`; migrated every
  Cell call site and comment in `src/cell/{hir,cfg,liveness,codegen,codegen/lower,codegen/helpers,codegen/expr}.zig`.
- Compile-checked the remaining used std surfaces (`std.process`, `std.Io.Writer`,
  `std.Io.Dir`, `std.Build`, `std.zig.Ast`) with no further source changes
  required. C++ stayed enabled; Swift stayed disabled for the gate.

Parity inventory and coverage map:

- Regenerated `docs/zig-parity-contracts.json` for `0.18.0-dev.1936+475c4cee8`.
  A 6,797,496-byte inventory with SHA-256
  `3f0391e2a75a7b88029ce5cfaefbad46063b0fba354ed87381244dcd578237f3`.
- Covered 363 reference headings, 126 builtin headings, 87 reflected std root
  names, 29 compiler help commands, 32 stdlib directory families and 558 source
  files with 28,901 public declarations.
- Reviewed shifts from the language-reference rewrite: added headings for
  address spaces, concurrency, conditional compilation, modules, C interaction,
  `while ... else`, `for ... else`, `noalias`, address spaces, `export fn`,
  cold functions, `@deprecated`, `@freeze`, documentation guidance and keywords.
- `python3 tools/zig-parity.py --check-contracts` exited 0; inventory helper
  tests 3/3 passed; `python3 -m unittest discover -s tools/tests -p test_zig_parity.py`
  13 tests passed.

Measured gate on native macOS ARM64 with `-Dswift=false`, C++ enabled and
`LLVM_BIN=/opt/homebrew/opt/llvm/bin`:

```text
LLVM_BIN=/opt/homebrew/opt/llvm/bin tools/check.sh
exit 0, verdict clean
923 root tests printed; 52 backend-answer programs compared (50 printing,
50 pinned by EXPECT-OUTPUT); 56 ASan checks ok; all disclosed leak pins matched;
866 function signatures compared across 65 examples, 7 C-only, 0 disagreements.
```

Receipt: `.work/opencode-cell-4c1a/cell-zig-1936-gate.log` and `.exit`
(exit `0`). This qualifies the local macOS ARM64 gate configuration only; it
does not qualify Swift-enabled builds, Linux/Windows native execution,
cross-target ABIs, full Zig parity or self-hosting. Historical verification
records retain their original snapshots.
