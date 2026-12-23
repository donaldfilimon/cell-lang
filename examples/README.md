# Cell examples

Every file here has a **declared, checkable expectation**. That is the point of
the layout: a green `zig build` proves the compiler builds, and proves nothing
whatsoever about whether these programs work. The directories below are what
turns "it parses" into something a reader can trust.

Verified with a binary built by `~/.zvm/bin/zig build -Dswift=false`.

## The five directories

| Directory | Expectation | If it breaks |
|---|---|---|
| `examples/*.cell` | must **pass** `cell check` (exit 0) | a regression in the parser or checker |
| `examples/future/` | must **fail** `cell check` | the parser grew a feature: move the file up and rewrite its header |
| `examples/rejected/` | each file declares `// EXPECT: currently-accepted` or `// EXPECT: currently-rejected` | a checker rule landed, or one regressed |
| `examples/pairing/` | both `geometry.cell` and `geometry.body` must **pass** now that stem pairing is implemented | `geometry.body` failing means pairing regressed |
| `examples/signatures/` | signature fixtures with no `main`: each must **pass** `cell check`, and gate stage 10 compares the declared signatures every backend emits for it against C's | a backend changed a calling convention, or a pinned disagreement closed |

A rejected file may also carry `// EXPECT-ERROR: text`. The gate then requires
that text in the output, so a file refused for another reason fails.

## Running the checks

`tests/` is a separate directory of whole programs `cell test` runs; see
`tests/README.md`. Gate stage 14 pins that command green, red, and empty.

`tools/check.sh` is the gate: build, tests (with the count printed), the four
corpus contracts below, backend agreement (LLVM vs MLIR must reach the same
verdict), and execution (emit, `cc`, link, run, and compare the output) for
the key cases. Run it from the repository root:

```sh
tools/check.sh
```

Its own header comment records why it exists: these four loops used to be the
only way to check the corpus, and they were retyped by hand more than a dozen
times in a single session, each retype a chance to run a subtly different
check and believe a different answer. They are kept below because they
document WHAT the four contracts are, not as instructions to paste and run by
hand instead of the gate.

Top-level examples, all must pass:

```sh
for f in examples/*.cell; do
  ./zig-out/bin/cell check "$f" >/dev/null 2>&1 \
    && printf 'PASS %s\n' "$f" || printf 'FAIL %s  <-- must pass\n' "$f"
done
```

Future examples, all must fail:

```sh
for f in examples/future/*.cell; do
  ./zig-out/bin/cell check "$f" >/dev/null 2>&1 \
    && printf 'PASS %s  <-- parser grew, move it up\n' "$f" \
    || printf 'fails as expected %s\n' "$f"
done
```

Rejected corpus, each against its own declared expectation:

```sh
for f in examples/rejected/*.cell; do
  want=$(grep -m1 '^// EXPECT:' "$f" | sed 's|^// EXPECT: ||')
  if ./zig-out/bin/cell check "$f" >/dev/null 2>&1; then got=currently-accepted; else got=currently-rejected; fi
  [ "$want" = "$got" ] && printf 'ok       %s\n' "$f" || printf 'MISMATCH %s want=%s got=%s\n' "$f" "$want" "$got"
done
```

## Checking a file through every backend

`cell check` is one gate; agreement between the backends is another, and only
`backends.cell` exercises it. All three must print `24`:

```sh
# C
./zig-out/bin/cell emit examples/backends.cell > /tmp/b.c
cc -I runtime /tmp/b.c runtime/cell_rt.c -o /tmp/b_c && /tmp/b_c

# LLVM IR   (cc, NOT zig cc: `zig cc -x ir` fails outright)
./zig-out/bin/cell emit --target=llvm examples/backends.cell > /tmp/b.ll
cc -Wno-override-module -x ir /tmp/b.ll -c -o /tmp/b.o
cc /tmp/b.o runtime/cell_rt.c -I runtime -o /tmp/b_llvm && /tmp/b_llvm

# MLIR      (tools live in the Homebrew keg, not on PATH)
L=/opt/homebrew/opt/llvm/bin
./zig-out/bin/cell emit --target=mlir examples/backends.cell > /tmp/b.mlir
$L/mlir-opt /tmp/b.mlir --expand-strided-metadata --finalize-memref-to-llvm \
    --convert-cf-to-llvm --convert-func-to-llvm --convert-arith-to-llvm \
    --reconcile-unrealized-casts -o /tmp/b_low.mlir
$L/mlir-translate --mlir-to-llvmir /tmp/b_low.mlir -o /tmp/b_m.ll
$L/llc -filetype=obj /tmp/b_m.ll -o /tmp/b_m.o
printf 'extern void cell_main(void);\nint main(void){cell_main();return 0;}\n' > /tmp/drv.c
cc /tmp/b_m.o /tmp/drv.c runtime/cell_rt.c -I runtime -o /tmp/b_mlir && /tmp/b_mlir
```

Note `hello.cell` is NOT in this set. It declares a struct, and the MLIR
backend carried no structs. It does now (`!llvm.struct`), so `hello.cell`
runs through all three and prints `42` from each. (Corrected 2026-09-21: this
paragraph used to end "what all three still refuse is `[T]`, which SPEC 3.3
says has no representation at all". SPEC 3.3 was corrected on 2026-09-07:
`[T]` is `cell_slice_t`, C builds and indexes lists, and LLVM/MLIR lower an
`exclusive` list parameter while refusing indexing.)

`owned_string.cell` runs through all three backends and prints `44` from
each since IR String step (a) (2026-09-17). It was C only until then.
Turning a borrowed view into an owning `String` is a call to
`cell_string_from_str`, which is a real runtime symbol (this paragraph used
to say every such constructor was `static inline`; that is true of
`cell_str_from_parts` and friends, not of this one). `hir.lower` inserts the
call at each declared destination for both IR backends. The host and the
caller now release all nine allocations. See [the measured leak counts](leaks/README.md).

`optionals.cell` (prints 43), `results.cell` (prints 9) and
`results_wide.cell` (prints -8999999983, a 64-bit error) run on all three
backends since 2026-09-17: scalar `Some`/`None`/`Ok`/`Err` payloads only.

`index.cell` (prints 1142125) runs on all three backends: postfix `a[i]` for
`String` and `[Byte]` lowers through `cell_str_byte_at` / `cell_bytes_at`,
and for `[Int]`/`[Int32]`/`[Float]`/`[Bool]` through `cell_list_*_at`. LLVM and
MLIR index since 2026-09-22 (IR step (b)); scalar list construction followed
in step (d). `ir_index.cell` (prints 1838, with
`ir_index_host.c` supplying the lists) runs every reader and base form through
all three backends.

`prelude.cell` (prints 123) runs on all three backends since 2026-09-17. It
calls prelude functions that return `Byte?`, a 2-byte optional clang returns
as `i16`, and take `shared [Byte]`, a 24-byte view clang passes as a pointer
to a copy; both IR backends now place those the way clang does.

## What `cell check` covers

`cell check` parses, typechecks, and borrow-checks. A file in `examples/`
passing means those three stages accepted it. Emit is a separate claim, and
both halves of it are measured over every file here rather than a chosen few:

- **`cc -std=c11 -Wall -Wextra -c`: they all compile.** `arc.cell` was the
  last one that did not, and now does.

  **Read that as a statement about this directory, not about the language.
  The hole this paragraph used to describe is CLOSED, and how it was found is
  worth more than the fix.** Until `owned_string.cell` existed, no file here
  returned a `String` from a body: `primitives.cell:33` only *declares*
  `take_string(shared v: String) -> String` with no body, so this stage had
  never once compiled a conversion from a string literal to an owned
  `String`. A string literal is a 16-byte borrowed `cell_str_t` and an owned
  `String` is a 24-byte `cell_string_t`, and nothing converted between them
  outside the `arc` direction, so eight one-line programs passed `cell check`
  with exit 0 and emitted C that this command rejected outright, as errors
  rather than warnings, so the absent `-Werror` did not save them.

  **The recorded defect said SIX, and six was short.** The six were a `return`
  from `-> String`, a `let owned` initializer, a `var owned` initializer, an
  `owned` call argument, a struct-literal field, and an assignment's right
  side. The seventh and eighth are a value-slot `match` arm at a `let` and the
  same at a `return`, and they were found by asking which positions route
  through the conversion rather than by re-reading the list. The fix is one
  predicate at one funnel (`emitConversion` in `codegen/conversion.zig`), so a ninth position
  inherits the answer instead of needing a ninth patch; `owned_string.cell`
  exercises all eight and prints 44, the sum of their lengths, so a
  conversion that produced an empty or mis-sized value changes the answer
  rather than passing quietly.

  The reusable point is that a corpus-wide check is only as strong as the
  shapes the corpus contains, and the shapes it lacks are invisible by
  construction. That is the sanitizer lesson from `AGENTS.md` one stage over:
  at one commit the entire corpus was AddressSanitizer-clean while a real
  use-after-free was live. A magnifier is not a net.
- **Link and run**, measured 2026-09-08: seven link on their own
  (`hello` 42, `backends` 24, `loops` 55, `while_is_now_a_loop` 10,
  `arc_return_field` 7, and `ownership` and `borrows` both silent at exit 0);
  four more link once their host is added (`arc` 13 with `arc_host.c`,
  `write_through` 142 with `write_through_host.c`, `owned_string` 44 with
  `owned_string_host.c`, which gate stage 6 also runs through LLVM and MLIR
  since 2026-09-17; and `ir_index` 1838 with `ir_index_host.c`, through C,
  LLVM and MLIR since IR step (b), 2026-09-22); the rest do not link for
  one reason, and it is not a codegen defect: they declare no `pub fn main()`
  with a body, so no C `main` is emitted and the link stops at `_main`.

**Counts are deliberately not stated here as totals.** This section said
"fourteen" for two days after the corpus reached seventeen, and its
six-plus-seven arithmetic stopped adding up at the same moment. A count in
prose is stale the next time anyone adds a file, and this corpus grew by three
in one evening. `tools/check.sh` runs every contract on this directory as it
actually is, so **the gate is the authority and this file is the explanation.**
Run it rather than trusting a number here, including this paragraph's.

`if` / `match` / blocks / struct and list literals lower to C, not placeholder
comments.

Still not implemented: collection iteration, `for...else`/`while...else`,
generics, enum payloads, Unicode identifiers, and raw / interpolated strings.
`for name in start..end` over Int ranges, `while`, `loop`, labels, breaks and
continues are implemented. Hex / binary / octal integers, underscore
separators, exponent and hexadecimal floats, and Zig-style multiline strings
are implemented; see `silent_literals.cell`, `hex_floats.cell`,
`for_range.cell` and `multiline_strings.cell`. Scalar
`Result<T, E>` constructs and matches on all three backends (`results.cell`,
`results_wide.cell`). `arc` retain/release is implemented in the C backend, with the gaps
`docs/OWNERSHIP.md` R11 names.
Stem pairing and `while`/`loop`/`break`/`continue`/`for`/labels are
implemented; `defer` remains reserved.

## The top-level examples

| File | What it demonstrates |
|---|---|
| `hello.cell` | the flagship: struct, enum, a function, a call |
| `primitives.cell` | all sixteen primitives and their exact C mapping |
| `widths.cell` | Int8/Int16/UInt8/UInt16/UInt32 arithmetic; prints 16 through C, LLVM and MLIR |
| `wide_literals.cell` | Signed minimum and unsigned maximum in expressions, patterns and scalar payloads. The C caller in `wide_literals_host.c` compares all 64 bits on each backend. Expected output is 42. |
| `expressions.cell` | operator precedence and left associativity |
| `bindings.cell` | `let`, `var`, `let mut`, the optional type annotation |
| `control_flow.cell` | `if` / `else` / `else if`, and block expressions |
| `pattern_matching.cell` | `match` and every pattern form that exists |
| `structs_enums.cell` | struct layout emission and per-field ownership |
| `declarations.cell` | bodyless declarations, the C-ABI-first form |
| `ownership.cell` | all five ownership modes; R2/R3/R5/R8/R14 enforced |
| `arc.cell` | the `arc` mode: boxing, call-site retains, the `shared` non-retain, and scope release. Prints `13`, a refcount measurement. Needs `arc_host.c`, below |
| `backends.cell` | the cross-backend agreement case: scalar-only, carried by C, LLVM and MLIR alike, and all three print `24` |
| `borrows.cell` | every borrow spelling (`shared`/`&`, `exclusive`/`&mut`/`&var`/`&exclusive`) and the keyword-wins rule for mixing |
| `loops.cell` | `while`, both spellings, plus `break` and `continue`; prints 55 through all three backends |
| `loop.cell` | `loop { }`, which is exactly `while true { }` (SPEC 7.6); prints 21 through all three backends |
| `labels.cell` | labelled loops, `break :outer` and `continue :outer` from a nested loop, and the R2.a case a labelled `continue` accepts (SPEC 7.7); prints 227 through all three backends |
| `comparisons.cell` | `==` and `!=` as the whole condition of `if`, `else if` and `while`; prints 621 through all three backends, and is the corpus's only guard against the doubled `if ((a == 2))` that clang rejects under `-Werror` |
| `while_is_now_a_loop.cell` | the same program that once passed and silently did nothing, now looping correctly; its header records all four meanings it has had |
| `unit_type.cell` | explicit `()` in type position: `-> ()` is the same unit as an omitted `->`; a `let` of `()` is refused |
| `escapes.cell` | SPEC 2.8 simple escapes: `"\n"` is one newline byte and `"\\"` is one backslash; prints 11 through all three backends |
| `silent_literals.cell` | SPEC 2.6/2.7: `0x1F` is 31, `1_000` is 1000, `1e9` is a Float; prints 31 through all three backends |
| `index.cell` | postfix `a[i]` for `String` and `[Byte]` as `Byte?`, and for `[Int]`/`[Int32]`/`[Float]`/`[Bool]` as the element's optional; prints 1142125 through all three backends |
| `ir_index.cell` | every index reader and base form, lists from `ir_index_host.c`; prints 1838 through C, LLVM and MLIR (IR step (b), 2026-09-22) |
| `ir_list_literal.cell` | all five scalar list writers, return, owned argument, reassignment and loop local; prints 15157 through all three backends (IR step (d), 2026-09-24) |
| `ir_list_order.cell` | host-observed source-order, exactly-once element evaluation; prints 246 through all three backends |
| `borrow_list_temp.cell` | Borrowed scalar-list calls, literals and indexes, with an early return and loop jumps in later arguments. The answer is 146 on C, LLVM and MLIR. |
| `exclusive_aggregates.cell` | Whole String, scalar list and optional writes through exclusive addresses. The caller releases the replaced buffers and the output is 7320. |
| `exclusive_replace.cell` | Repeated two-owner setters, an early return and a list growth operation. The output is 135 with six allocations and six frees on all backends. |
| `exclusive_empty.cell` | Clearing and filling a list repeatedly, including a null initial header. The output is 705. |
| `exclusive_spellings.cell` | Five ways to pass two exclusive arguments, including a keyword that overrides a sigil. The output is 42. |
| `exclusive_guarded.cell` | One branch clears the list and returns. Later calls replace both buffers on opposite branches. All backends print 4127 and release all seven allocations. |
| `early_return.cell` | an `if` branch or `match` arm that always leaves keeps its moves out of the code after it; prints 1124 through all three backends |
| `results_wide.cell` | 16-byte per-pair Results with a 64-bit error; prints -8999999983 through all three backends |
| `results_small.cell` | 8-byte and 2-byte per-pair Results crossing calls in one word; prints 7533 through all three backends |
| `optional_string.cell` | an owning `String?`: `Some(x)` moves, `Some(owned s)`, `Some(shared s)`, `Some(_)`, released on every path that still holds it; prints 1005210143 through C; LLVM and MLIR refuse together |
| `results_err_string.cell` | an owning `String` in `Err` and in both sides of `Result<String, String>`: `Err(x)` moves, `Err(owned e)`, `Err(shared e)`; prints 678034242 through C; LLVM and MLIR refuse together |
| `results_string.cell` | an owning `String` in `Ok`: `Ok(x)` moves, `Ok(owned s)`, `Ok(shared s)`, `Ok(_)`, released on every path that still holds it; prints 1105240143 through C; LLVM and MLIR refuse together |

## Running `arc.cell`, the one example with a C host

`arc.cell` declares `observe` and `inspect` without bodies, because what it
demonstrates is the `arc` and `shared` calling conventions at the C boundary.
`examples/arc_host.c` defines them, and `observe` reads
`cell_arc_strong_count`, which no Cell body can reach. That is why the example
is not self-contained: without the host it would prove the emitted program does
not crash, not that the retains balance.

```sh
./zig-out/bin/cell emit examples/arc.cell > /tmp/arc.c
cc -std=c11 -Wall -Wextra -Werror -I runtime    /tmp/arc.c examples/arc_host.c runtime/cell_rt.c -o /tmp/arc && /tmp/arc
# 13
```

13 is a measurement, not arithmetic: `observe` returns the strong count it was
handed (3 each time, the original plus the `alias` handle plus that call's own
retain) and `inspect` returns the borrowed view's length, 7. Under `leaks` the
program reports `0 leaks for 0 total leaked bytes`, because the host releases
its `arc` parameter as `runtime/cell_rt.h` section 7 requires. A Cell body
does too since R11 row 1 closed on 2026-09-16: the C backend now releases
`owned` and `arc` parameters (`examples/leaks/param_never_released.cell`,
pinned at 0). Until then a Cell-bodied `arc` parameter leaked its caller's
retain. `tools/check.sh` runs this case through
`run_c_host`.

The LLVM and MLIR backends refuse this file, identically and on purpose.

## The future corpus

Syntax this specification defines and the parser rejects today. Each file names
the `docs/SPEC.md` section that specifies it.

| File | Missing feature |
|---|---|
| `result.cell` | returning a `String` where `Result<String, Int>` is declared (`Ok`/`Err` exist; this file is still a type error) |
| `generics.cell` | type parameters on functions |
| `enum_payload.cell` | enum variants carrying data |
| `optional_list.cell` | `[T]?` and nested optionals |

## The rejected corpus

Programs a conforming Cell implementation must reject. Each file declares
`// EXPECT: currently-accepted` or `currently-rejected`. R2, R3, R5, R8, and
R14 files are rejected, and so is call-site mismatch (R15) since `67529a9`:
the parser now keeps the argument ownership prefix and borrowck compares it
against the parameter.

`exclusive_alias.cell` passes the same owner to both exclusive parameters of
a setter. All three emit targets must reject the overlapping loans under R5
and write no generated code.

`owned_from_borrow.cell` carries R18, an `owned` binding initialized from a
borrow, and it is one file rather than nine because the point is that the nine
spellings agree. Before R18 they did not: six were AddressSanitizer double
frees at exit 134 and two exited 0 while silently moving the lender under a
written `shared` prefix. A refused program emits no C, so the ASan stage cannot
pin this either; the `EXPECT` line is what does.

Two files carry R10, and they differ on the axis that made the rule escape
twice, so keep both:

- `arc_to_owned.cell`: the `arc`-ness comes from a **binding annotation**
  (`let arc xs = ...`, then `take(owned xs)`).
- `arc_call_to_owned.cell`: it comes from a **signature's return type**
  (`fresh() -> arc [Int]`, then `take(owned fresh())`). This one was a live
  AddressSanitizer double free at exit 134, not a masked one, and neither the
  place machinery nor the expression-shape widening that fixed the first file
  could see it. A refused program emits no C, so the ASan stage cannot run
  either; the rejected loop's `EXPECT` line is what pins them.

Two files carry the `match` half of the same family, and they look alike and
fail for opposite reasons, so keep both:

- `owned_move_through_match.cell`: R2.b, a `match` in an `owned` SLOT.
  `placeOf` returned null for the value shape and the site READ it.
- `owned_move_through_match_binding.cell`: R7's consumption clause, a `match`
  BINDING in an `owned` slot. `placeOf` returned a perfectly good place and the
  site MOVED it, and the move was of the wrong thing: the scrutinee is never
  moved, so an arm binding is an alias of it and not a second owner. Exit 134
  under AddressSanitizer at `2b05a2a`, and ELEVEN shapes were live rather than
  the one the reproducer shows. Its header carries the whole enumeration,
  including the row where an arm binding launders R10's `arc` refusal, the
  twelfth shape that the rule's own first version created and its second
  removed, and one neighbouring double free that is still live and belongs to
  R2.b rather than to R7. A refused program emits no C, so the ASan stage
  cannot pin either file; the `EXPECT` line is what does.

`owned_payload_bare_binding.cell` (2026-09-17) pins the pattern-mode rule for
an owning payload: `Ok(s)` on a `Result<String, E>` must say `owned` or
`shared`, because a bare binding would not say whether the arm takes the buffer.
`owned_err_bare_binding.cell` pins the same rule for an owning `Err`
(sub-project 3), and `owned_some_bare_binding.cell` for an owning `String?`
(sub-project 4).
- `owned_field_alias.cell`: a resource-bearing owned struct field formerly
  shallow-copied an existing place. Moving the field out and dropping the
  original produced an AddressSanitizer double free. It is refused until
  aggregate transfer and partial-move drop state exist. Copy String/list fields
  are rejected structurally at declaration time for the same two-owner hazard.

`unknown_label.cell` and `duplicate_label.cell` pin SPEC 7.7's two label
refusals (a label no enclosing loop carries, and a label repeating an
enclosing loop's), and `labelled_continue_move.cell` pins R2.a asked of the
loop a `continue :outer` targets (2026-09-22); its accepted twin is
`moved_then_continue` in `examples/labels.cell`.

`skip_revival_jump.cell` carries R2.a's jump clause (2026-09-16): five loop
shapes that the body-end check never saw (a `continue` or `break` between a
move and its revival, a condition move, a revival that reordered the dead
list, and a body that may run zero times). Each was accepted and ran as an
AddressSanitizer double free at exit 134. Its header lists the diagnostics.

Two other files are not ownership bugs at all:

- `hex_float.cell`: currently-rejected. Hexadecimal floats (`0x1p1`) are not
  implemented; the diagnostic names that, rather than splitting the form into
  `0` plus an identifier.
- `unknown_type.cell`: currently-rejected. A name that is not a primitive, a
  declared struct, a declared enum, or an implemented constructed type is
  `unknown type`. `Int128` stands in for a width Cell still does not have;
  `UInt32` is a real primitive as of the additional-widths landing.

`silent_literals.cell` used to live here, rejected as `unknown identifier
'x1F'` because the lexer split `0x1F`. Hex, separators, and exponent floats
now parse; the accepted successor is `examples/silent_literals.cell`.

A third file used to live here for the same reason: `while_is_not_a_loop.cell`,
rejected as `unknown identifier 'while'` because `while` was not yet a
keyword. Once `while` became a reserved word and then grew loops, the file was
moved and renamed rather than deleted, since its SOURCE never changed while
its MEANING changed four times. It now lives at
`examples/while_is_now_a_loop.cell` (see the top-level table above), and its
own header comment records the full history.

## The pairing demo

`geometry.cell` and `geometry.body` show the declaration/implementation split
that `docs/SPEC.md` section 1.2 specifies for the four recognized extensions
(`.cell`, `.cel`, `.body`, `.bod`).

Both `geometry.cell` and `geometry.body` pass `cell check`. The body is paired
with the module by filename stem in the same directory, so `Point` and
`Quadrant` resolve. A `.body` file with no `.cell`/`.cel` stem-mate is an
error that names the body and the missing module. `.cel` is an alias of
`.cell`. `.txt` and extensionless paths still load as a standalone module.


## Module graph contracts

`examples/modules/main.cell` is the accepted graph entry. It imports `geo`,
the stem-paired `grid.cell`/`grid.body`, and embedded `std.prelude`, and carries
`EXPECT-OUTPUT: 43`. Its own `Point` differs from `geo.Point`; qualified
functions, struct literals, enum values and patterns resolve through direct
exports. `grid.extent` remains public through its interface even though its
body omits `pub`. `geo.twice` is private.

```sh
./zig-out/bin/cell check examples/modules/main.cell
./zig-out/bin/cell run examples/modules/main.cell
./zig-out/bin/cell emit --target=llvm examples/modules/main.cell
./zig-out/bin/cell emit --target=mlir examples/modules/main.cell
```

The gate includes the module corpus and the expected output on all three
backends. `public_link_host.c` and `private_link_host.c` are linkage controls:
the public host must link and compute the expected result; linking the private
host must fail specifically for `cell_geo_twice`. This describes the gate's
contracts, not a claim that the latest full gate or three-host qualification
has finished.

`examples/rejected/module_missing.cell`, `module_private.cell`, and the
`module_cycle_a.cell`/`module_cycle_b.cell` pair pin missing-module, private
access, and cycle rejection. `module_pub_use.cell` pins the refusal of
re-export syntax. The current frontend also refuses public
signatures exposing private types, duplicate module identities/qualifiers,
unknown or mismatched enum patterns, and nominal declaration heads used as
ordinary values; focused compiler tests cover those cases.

Both directions of stem pairing apply to entries and imported units. Imported
extern declarations may be repeated only with a compatible ABI signature.
Unused imported externs are omitted after validation, so using `print_int`
does not force IR backends to lower unused ARC APIs in the prelude. Entry
standalone declarations keep their emission contracts. Only the graph entry's
`main` creates a process wrapper.

`examples/modules/enum_patterns.cell` prints `11` on C, LLVM, and MLIR:
a bare enum pattern uses the scrutinee's nominal type even when an imported
enum defines the same variant in a different position.
`module_enum_identity.cell` rejects a variant explicitly belonging to another
enum. `module_runtime_symbol.cell` and `module_runtime_signature.cell` reject
a definition colliding with a runtime symbol and an incompatible runtime
prototype, respectively.

`integer_bits.cell` checks the nine existing integer type spellings across
bitwise/complement/checked-shift operations. Its EXPECT-OUTPUT-ESCAPED pins
width preservation, arithmetic/logical right shifts, truncating left shifts,
literal peer typing, and left-before-right exactly-once calls. Both the driver
and the gate compare the emitted output exactly (apart from trailing newlines).
The escaped expectation form decodes only `\n`, accepts at most 4096 encoded
characters, and rejects malformed or duplicate declarations. Ordinary
EXPECT-OUTPUT declarations remain verbatim.
`rejected/shift_count.cell` and `rejected/bitwise_float.cell` pin known invalid
counts and noninteger operands. Dynamic invalid counts are exercised by the
compiler/runtime tests and abort before performing a shift.

`integer_overflow.cell` checks integer results exactly at each limit, and
`float_nan.cell` checks every comparison against NaN, on all three backends.
`float_literals.cell` checks that extreme float literals keep their value.

`comptime_scalar.cell` runs functions while compiling and compares several
answers with the same call at run time. `comptime_positions.cell` uses a
constant in every value position. `modules/constants.cell` uses constants
and functions of an imported module that way and prints `123`. The
`rejected/comptime_*.cell`, `rejected/const_*.cell` and
`rejected/meta_at_runtime.cell` files pin one refusal each, including the loop
and call limits. `rejected/pattern_type.cell` pins a literal pattern whose type
differs from the value it is compared with.

`comptime_aggregates.cell` builds structs and optionals while compiling and
reads and writes their fields. `comptime_recipes.cell` does so with strings and
lists, which need `meta.instantiate` to become run-time values.
`modules/frozen_values.cell` uses such constants from another module. The
`rejected/frozen_*.cell` files pin each place that would need an owner and the
nesting limit, `rejected/struct_field_twice.cell` a repeated field, and
`leaks/frozen_owners.cell` that every owner made is freed.

`comptime_params.cell` calls functions with `comptime` parameters: types,
integers and enums as arguments, branches chosen by type, recursion that ends in
a branch not taken, and owned strings passed through. `modules/templates.cell`
does so across modules, with types the other module never imports. The
`rejected/template_*.cell` files pin one refusal each. `declaration_order.cell`
uses types above their declarations, which LLVM and MLIR refused until
2026-12-23.

`integer_division.cell` checks truncating `/` and dividend-signed `%` across
signed, unsigned and narrow integers on all three backends.
`rejected/division_by_zero.cell` and `rejected/remainder_float.cell` pin the
literal zero divisor and the float operand. A dynamic zero divisor and
MIN / -1 panic; the compiler and runtime tests cover both.
