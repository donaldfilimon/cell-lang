#!/bin/sh
# The gate for cell-lang. Its exit code is the verdict.
#
# WHY THIS EXISTS. `examples/README.md` used to say, in as many words, "There
# is no gate script, because tools/ is not part of this change", and then
# printed four shell loops for a human to paste. Those loops were retyped by
# hand more than a dozen times in a single session, and every retype is a
# chance to run a subtly different check and believe a different answer. The
# loops are the same; the difference is that they now live somewhere.
#
# WHAT IT CHECKS, and why each one earns its place:
#
#   1. build            nothing else means anything if this fails
#   2. tests            with the count printed, because AGENTS.md asks for the
#                       count rather than a bare green
#   3. corpus           the four contracts in examples/README.md. A green
#                       `zig build test` proves nothing about the LANGUAGE:
#                       it does not run a single example.
#   4. agreement        every example must get the SAME verdict from the LLVM
#                       and MLIR backends. This is the check that caught MLIR
#                       vacuously ACCEPTING a program LLVM refused, because it
#                       renders struct types at each use and so never examined
#                       a declared-but-unused one. Neither backend alone could
#                       have found that.
#   5. mlir lowering    every example whose MLIR emit SUCCEEDS must actually
#                       lower. Stage 4 compares VERDICTS, accept or refuse, and
#                       a verdict says nothing about whether the accepted text
#                       is well formed. examples/borrows.cell emitted a module
#                       that declared `@cell_look(%llvm.ptr)` and then called it
#                       with an `!llvm.struct<(i64)>`, so mlir-opt refused it
#                       outright, and this gate was green the whole time
#                       because stage 6 runs only three programs.
#   6. execution        emitted code is compiled, linked against the real
#                       runtime, RUN, and its answer checked. Every backend
#                       defect found in this repo that mattered was invisible
#                       in the IR and visible only here.
#   7. leaks            docs/OWNERSHIP.md R11's "Still broken" table disclosed
#                       six `arc` retain/release gaps and MEASURED five of
#                       them with `leaks`, in prose that lived nowhere as a
#                       file: nobody could re-run a single one of those
#                       numbers, or tell whether a change moved them.
#                       examples/leaks/*.cell isolates each measurable gap in
#                       its own program (six fixtures since 2026-09-15: the
#                       value-position block residual joined the five, and
#                       FIVE of the six are closed and pinned at 0). THESE FIXTURES ASSERT LEAKS THAT
#                       CURRENTLY EXIST, ON PURPOSE: that is the entire value.
#                       A later change that closes one of R11's gaps makes a
#                       pinned number here go DOWN, which is visible instead
#                       of silent; a change that makes one WORSE, or opens a
#                       new one, makes a number go UP or a clean fixture start
#                       leaking, which fails the gate instead of shipping
#                       quietly. DO NOT "fix" a failing fixture by loosening
#                       its expected count. A dropped count means a gap
#                       closed: update the constant, cite the new commit, and
#                       update docs/OWNERSHIP.md's row. A risen count, or a
#                       new leak in a program that used to be clean, means
#                       codegen regressed. Either way the fix belongs in
#                       src/, never in the pinned number.
#   8. backend answers  every example with a runnable `main`, through every
#                       backend that emits it, compared on its OUTPUT. Stage 4
#                       compares VERDICTS, and verdict agreement is not answer
#                       agreement: three backends can accept one program and
#                       compute three different things, and the gate said
#                       "llvm and mlir agree on every example" while the LLVM
#                       backend discarded every write through an `exclusive`
#                       borrow and printed 737 where the other two printed 142.
#                       Stage 6 could not have caught it either, because it
#                       runs a fixed list of four programs. This stage needs no
#                       list, so an example is covered the day it lands, and an
#                       example may declare `// EXPECT-OUTPUT:` to pin the
#                       answer itself, since three backends agreeing is not the
#                       same as three backends being right.
#                       `// EXPECT-OUTPUT-ESCAPED:` explicitly supports internal
#                       newlines written as \n; ordinary expectations stay literal.
#                       AND IT STILL ONLY SEES THE SHAPES THE CORPUS CONTAINS.
#                       This stage was green over three further LLVM defects at
#                       once, because no example BOUND a borrow to a name
#                       before calling through it: a let-bound borrow took a
#                       copy, a borrow consumed by value handed over pointer
#                       bits, and `exclusive String` was classified by value
#                       while codegen passed a pointer. So the compiler fix for
#                       a silent class of defect is never the whole fix: the
#                       corpus has to carry the shape, or the next regression
#                       is silent again. examples/write_through_named.cell is
#                       that half for these three, and
#                       examples/let_binding_modes.cell is that half for the
#                       five in codegen/conversion.zig's `letType`.
#                       A SHAPE THIS STAGE STILL CANNOT CARRY, recorded so it
#                       is a known hole rather than a silence. The `let`
#                       family's fix covers OWNING types too: `let exclusive e
#                       = <a String or [T] place>` used to emit a shallow copy
#                       of the owning header, which is a double free rather
#                       than a wrong number. There is no corpus entry for it,
#                       because this stage runs every backend that EMITS a
#                       program and the MLIR backend emits this one wrongly:
#                       measured, it declares both `exclusive String` and
#                       `shared String` as `!llvm.struct<(ptr, i64)>`, passing
#                       a 16-byte view by value where the C ABI and
#                       runtime/cell_rt.h section 7 say `cell_string_t *`, and
#                       the linked program dies at exit 134. That is the
#                       unfixed twin of the `abi.classifyParam` defect 1fffcf8
#                       fixed for the LLVM backend, it predates the `letType`
#                       change (identical emission at ea36e3d), and it lives in
#                       src/cell/mlirmit.zig. Adding the example before that is
#                       fixed would mean either a red gate or teaching this
#                       stage to look away from a real defect, and stage 7's
#                       header already says which of those is allowed. The
#                       coverage lives meanwhile in codegen/tests_conversions.zig's test "an
#                       exclusive String let is not a double free, run under
#                       AddressSanitizer", which compiles and RUNS the shape.
#   9. sanitizers       the same programs, rebuilt with -fsanitize=address and
#                       run, with an ASan REPORT failing the gate. Eight
#                       use-after-frees were found in this repository in one
#                       evening and this gate caught none of them: every one
#                       passed `cell check`, compiled at -Wall -Wextra -Werror,
#                       ran to completion and printed a plausible answer, so
#                       stages 6 and 8 saw nothing wrong. Read this stage as a
#                       claim about the CORPUS rather than the compiler: at
#                       `99d2971^` every runnable example was measured
#                       ASan-clean while a real heap-use-after-free was live,
#                       because no example returned an `arc` field. That is
#                       what examples/arc_return_field.cell is for.
#  10. signatures     the C backend's DECLARED SIGNATURES against the other
#                       two, compared at the ABI level rather than the textual
#                       one, because runtime/cell_rt.h section 7 is the
#                       contract and the C backend is its reference
#                       implementation. Stage 4 compares LLVM against MLIR and
#                       NOTHING ELSE, so it is blind to both being wrong
#                       together and to either disagreeing with C, and it was:
#                       `pub fn f() -> arc String` declares
#                       `cell_arc_t cell_f(void)` in C, which clang lowers to
#                       `sret(%struct.cell_arc)`, a 24-byte {ptr,ptr,ptr}, and
#                       both other backends declare `sret(%cell_string)`, a
#                       24-byte {ptr,i64,i64}. Same arity, same sret-ness, same
#                       SIZE, different TYPE: a C host linked against either IR
#                       backend hands the callee a buffer it fills with the
#                       wrong struct. Every stage above was green on it, and
#                       stage 8 could not have caught it either, because the
#                       program has no `main` and prints nothing.
#  11. rule lists       tools/check-rule-lists.sh: every document that lists
#                       the rules borrowck.zig enforces must mention every
#                       rule its header names. The list was found stale in
#                       SIX places in one session on 2026-09-08 and two of
#                       them re-drifted within the hour; the script existed
#                       from that day but was never run by this gate, and on
#                       2026-09-15 it was red again (AGENTS.md and CLAUDE.md
#                       had missed R7's consumption clause) with nothing
#                       saying so. Understating what the checker enforces
#                       invites re-implementing a rule that already exists.
#                       Appended as the last stage so the ten cross-references
#                       above keep their numbers.
#  12. cli build/run    `cell run` and `cell build` (added 2026-09-16, closing
#                       the goal's opening gap 5: "no .cell to executable
#                       path"). Stage 6 is the oracle; this proves the CLI
#                       reproduces its recipe from the runtime the binary
#                       embeds, forwards the program's exit status, refuses
#                       the textual targets and a second source file, writes
#                       nothing for a rejected program, and leaves no staging
#                       directory behind. Since the same night, .c positionals
#                       are hand-written hosts handed to cc in run_c_host's
#                       order, so arc (13) and owned_string (44) run here too.
#  13. prelude sigs     every prototype the C backend emits for
#                       stdlib/prelude.cell appears verbatim in
#                       runtime/cell_rt.h. The prelude's own comments checked
#                       this by hand ("Emits ... / Runtime ...") and were
#                       found inverted once (2026-09-07); a program that
#                       calls a prelude function links only while this holds.
#  14. cli test         `cell test tests/` passes; a copy with a program
#                       that assert(false)s fails with exit 1 and names it;
#                       an empty directory is exit 2, never green.
#  15. grok bots        tools/check-grok-bots.sh: every project-scoped Grok
#                       bot file under .grok/{agents,personas,skills,rules}
#                       must name -Dswift=false, tools/check.sh,
#                       --test-filter, refAllDecls, and worktree, and the
#                       implementer overlays must exist. Bundled
#                       implementer still says fmt/clippy;
#                       this is the check that the overlay did not drift
#                       back to that bar. Needs no cell binary.
#
# TRAPS THIS SCRIPT IS WRITTEN AGAINST, each one having actually bitten:
#
#   * `cmd | tail` reports TAIL's exit code, not cmd's. Never pipe a command
#     whose status you are about to test.
#   * a failed `zig build` leaves the PREVIOUS binary in zig-out/bin/cell, so
#     running it after a failed build tests code that no longer exists.
#   * `zig cc -x ir` does not work ("language not recognized: ir"). Use cc.
#   * mlir-opt, mlir-translate and llc are NOT on PATH; they live in the
#     Homebrew LLVM keg. When they are absent the MLIR checks SKIP loudly
#     rather than passing silently, because a check that quietly succeeds when
#     its subject is missing is worse than no check.
#   * `zig cc -fsanitize=address` does NOT link here, the same way `zig cc -x ir`
#     does not work. Stage 9 uses `cc`, and skips loudly when even that cannot
#     link a sanitized binary.
#   * macOS's `leaks` tool is not always installed (CI, a minimal machine), and
#     the leaks stage below SKIPS loudly rather than passing silently when it
#     is absent, for the same reason as the MLIR tools above.
#   * `leaks -atExit` UNDER-counts by exactly ONE ITERATION'S ALLOCATIONS for
#     a program whose most recent allocation is still referenced by a stale CPU
#     register or stack slot at exit. A real false negative, not this script's
#     bug. Note the unit: it is one iteration, which is THREE allocations in
#     these fixtures, not the number three and not "one instance". A fixture
#     that allocates a different amount per iteration will be off by that
#     amount instead.
#
#     SINCE 2026-09-15 THE STAGE NO LONGER SEES THIS ARTIFACT, and it no longer
#     trusts `leaks` alone. Every fixture is linked behind
#     examples/leaks/leak_host.c (the real `main`, which runs the program and
#     then overwrites the stack before exit; the emitted C is compiled with
#     `-Dmain=cell_program_main` as its own object so the rename cannot touch
#     the host) and built with examples/leaks/malloc_counter.{h,c} injected
#     (`-include`, one shared definition across every translation unit). Each
#     fixture therefore yields TWO numbers, the `leaks` count and the counter's
#     LIVE, and the stage requires BOTH to equal the pin. The history below is
#     kept because it is the reason those two files exist and the reason a
#     one-witness stage must never come back.
#
#     PROVEN 2026-09-08, by two measurements rather than by argument, and the
#     first one falsified the competing explanation that used to live in
#     examples/leaks/block_scoped_local.cell (that the last iteration's box was
#     released by a function-scoped drop):
#
#       1. An interposed malloc counter, via a `-include` header redefining
#          malloc/free around the emitted C and runtime, reports
#          ALLOC=3000 FREE=0 LIVE=3000 for param_never_released,
#          struct_arc_field and block_scoped_local, and ALLOC=3003 FREE=3
#          LIVE=3000 for reassigned_var. Two of those three emit ZERO release
#          calls of any kind, so nothing is released and no drop can explain a
#          count that is short.
#       2. Re-linking the same emitted C behind a stack-clobbering epilogue (a
#          recursive function memset-ing a 4 KB volatile buffer, called after
#          the program) makes `leaks` report the true 3000.
#
#     SO ALL FOUR FIXTURES LEAK EXACTLY 3000 UNITS. The constants below differ
#     only in what `leaks` can SEE, and a reader must not conclude that
#     struct_arc_field leaks less than reassigned_var. reassigned_var reads the
#     full 3000 only because it allocates 3003 and frees the most recent 3,
#     which is precisely the group the other three still hold a stale reference
#     to.
#
#     THE HAZARD THIS CREATED, and it is the reason all of the above is written
#     down: the artifact is STACK-LAYOUT-SENSITIVE. Before the host existed, a
#     codegen change that added or removed a local in the emitted C could flip
#     a constant 2997 -> 3000 or 3000 -> 2997 without changing what the program
#     leaks, and the stage would have reported a RISE ("regression") or a DROP
#     ("good, re-pin"); the second is the honesty hazard, because someone
#     re-pins believing a leak closed. The stack clobber removes the artifact
#     and the counter is the witness that it is gone: if the two numbers ever
#     disagree, the stage fails and names which one moved. RULE, unchanged in
#     spirit: never re-pin on one witness. A `leaks` reading that the counter
#     does not reproduce is a measurement problem, not a closed leak.
#
#     The 2997s were re-measured 8 times each and were IDENTICAL every time,
#     so they were stable-but-undercounting numbers, not flaky ones. The 3000s
#     pinned below were measured 3 times each through the host and counter
#     (leaks and LIVE agreed on every run; the two controls, row 3 at 0 and
#     row 5 at 3000 with ALLOC=3003 FREE=3, held). If a future re-measurement
#     is not reproducible run to run, say so in the report rather than pinning
#     whichever number came up first.

set -u

# When sourced by test-gate-integrity.sh, $0 names the test. It already
# selected the checkout and owns its temporary directory and cleanup trap.
if [ "${CELL_GATE_LIBRARY_ONLY:-0}" != 1 ]; then
    cd "$(dirname "$0")/.." || exit 2
fi

LLVM_BIN=${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}
ZIG=${ZIG:-zig}
# build.zig.zon is the one place the pin is written; a second copy here drifted.
expected_zig=$(sed -n 's/^ *\.minimum_zig_version = "\([^"]*\)",.*/\1/p' build.zig.zon)
[ -n "$expected_zig" ] || { printf "No .minimum_zig_version in build.zig.zon\n" >&2; exit 2; }
actual_zig=$("$ZIG" version) || exit 2
[ "$actual_zig" = "$expected_zig" ] || { printf "Expected Zig %s; found %s\n" "$expected_zig" "$actual_zig" >&2; exit 2; }
CELL=${CELL:-./zig-out/bin/cell}
if [ "${CELL_GATE_LIBRARY_ONLY:-0}" != 1 ]; then
    TMP=$(mktemp -d) || exit 2
    trap 'rm -rf "$TMP"' EXIT
fi

# ---- docs/OWNERSHIP.md R11 disclosed-leak constants, pinned by commit -----
# Each number is the count this fixture produced when it was measured, over
# 1000 loop iterations, on THIS commit, read from BOTH witnesses the stage
# uses: the `leaks -atExit` count of the binary linked behind
# examples/leaks/leak_host.c, and the LIVE figure from
# examples/leaks/malloc_counter.c injected into the same binary. The stage
# fails unless both equal the pin. Not the number quoted in
# docs/OWNERSHIP.md's prose (that prose predates these fixtures and used a
# different string literal in one case, which changes byte totals but not
# leak counts): re-measured fresh so the constant and the fixture that
# produces it live in the same place.
#
# HISTORY, because the numbers moved once without any leak closing: from
# 2026-09-08 (35003ca) to 2026-09-15 three of these were pinned at 2997,
# measured at 78eadb22 with `leaks` alone, because the tool's conservative
# scan could still see the last iteration's three boxes through a stale stack
# slot. The header trap note on this stage carries the proof. Adding the host
# and the counter made the true 3000 visible and confirmable, and the pins
# moved 2997 -> 3000 on 2026-09-15 with NO change under src/: the codegen
# measured is still 178599028cf2aabf3e815947cae0f9926b601c81's, which is why
# that is the commit cited rather than the one that changed the method.
#
# When one of these changes because a gap in docs/OWNERSHIP.md R11 closed:
# update the constant AND that document's row, and cite the new commit here.
#
# 2026-09-15, second move: the block-scoped release that closed row 4 is a
# codegen change, so the tree the surviving 3000s describe is no longer
# 1785990's. They were re-measured (3 runs, both witnesses) on the tree that
# the closing commit changed, whose parent is 82f222e; a commit cannot cite
# its own hash, so the hash below is that parent and the codegen it names is
# "82f222e plus the codegen commits that follow it the same day" (4cf7852,
# block-scoped release; 973c23c, block-tail typing and inference, which added
# the sixth fixture). The gate re-verified every pin on each of those trees.
LEAKS_MEASURED_AT=82f222e903afdd01cdc9a384a000ffc2a8df70cc

# R11 row 1: a Cell body never released its own `arc` parameter.
# CLOSED 2026-09-16: `emitFn` admits every parameter to the drop pass, which
# still filters on an `owned` or `arc` annotation and on `wasMoved`, so the
# callee releases what runtime/cell_rt.h section 7 already said it owns, and
# `returnedArcNeedsRetain` lost its parameter exemption (a returned parameter
# is now retained, then released at scope end, 1 -> 2 -> 1). Measured 3000 ->
# 0 on both witnesses through this stage's host and counter. The `owned`
# half closed with it, and R10's refusal of an owned place moved into an
# `arc` box stays: releasing a box and boxing a place are separate jobs.
# Pinned at 0 because it is closed: any nonzero reading re-opens row 1.
LEAK_PARAM_NEVER_RELEASED=0
# R11 row 2: a struct holding an `arc` field was never dropped.
# CLOSED 2026-09-15 (late night): every struct with an `owned` or `arc` field
# whose lowered type needs a drop gets a generated
# `static inline __attribute__((unused)) void cell_drop_<Name>(cell_<Name> *r)`
# after the typedefs (prototypes first, then definitions, so nesting order does
# not matter), and a droppable local of that type is released through it by
# `pendingDrops`. The predicate is `needsDrop`, kept separate from
# `hasDropCall` because that one also keys the owning-header guard that makes
# records COPY into a slot. Two borrowck refusals landed first in c314a0e as
# preconditions: a `copy` binding or parameter of a resource-bearing type
# (three accepted routes would each have become a double free the day this
# glue landed), and an `owned` resource-bearing place in a list element (a
# MEASURED live heap-use-after-free for `String`, independent of this row).
# The gate went red on the old pin first ("both witnesses agree ... 0"), then
# the constant moved. A struct with one field moved out was still never
# dropped then (borrowck marked the whole binding moved), which leaked rather
# than double-freed; that residual closed 2026-09-16 (LEAK_PARTIAL_MOVE_FIELD
# below), and the field-store pre-drop is the one still stated.
# Stays pinned at 0: any nonzero reading here re-opens row 2.
LEAK_STRUCT_ARC_FIELD=0
# R11 row 3: an `arc` value unboxed for a `shared` parameter without ever
# being bound (`inspect(shared fresh())`) drops its handle on the floor.
# This is the one row whose count matches docs/OWNERSHIP.md's own prose
# exactly (2998 leaks / 63968 bytes), because that measurement used the same
# string length this fixture does.
# CLOSED 2026-09-07 by 460b9a3: the temporary is now hoisted into the statement
# expression and released, so this row measures 0 rather than 2998. It stays
# in the gate BECAUSE it is closed: pinned at 0, any nonzero reading here is a
# regression that re-opens R11 row 3.
LEAK_UNBOUND_SHARED_TEMP=0
# R11 row 4: an `arc` local declared inside a block used to be never released
# (function-scoped release, block-scoped binding); the "block form" row.
# CLOSED 2026-09-15: `emitStmts` is now a block-scope drop point and `break`/
# `continue` drop the loop's scopes, so this fixture releases every
# iteration's box and measures 0 on both witnesses (it was 3000 on both the
# same evening, through the same host and counter). It stays in the gate
# BECAUSE it is closed: pinned at 0, any nonzero reading here re-opens row 4.
# The codegen tests that pin the drop start at "an arc local declared in a
# while body is released at the end of every iteration" in src/cell/codegen/tests_arc.zig.
LEAK_BLOCK_SCOPED_LOCAL=0
# R11 row 5: reassigning an `arc` `var` leaked the previous box.
# CLOSED 2026-09-15 (night): `emitAssign` evaluates the new value into a
# temporary, drops the old box, then stores, for a whole-binding target
# naming a droppable `arc` local. (`owned` was excluded then because `[s]`
# copied the header without marking `s` moved; see LEAK_REASSIGNED_OWNED_VAR
# below for how that closed.) A droppable var declared without an initializer is now
# zero-initialized so the first pre-drop is a no-op. The gate went red on
# the old pin first ("both witnesses agree ... 0"), then the constant moved.
# Stays pinned at 0: any nonzero reading here re-opens row 5.
LEAK_REASSIGNED_VAR=0
# Row 5's `owned` twin, not an R11 row (R11 is about `arc`): reassigning a
# never-moved `owned` String or list var leaked the old value on every store.
# Measured 2000 on both witnesses before the change (`leaks` 2000, counter
# ALLOC=4000 FREE=2000 LIVE=2000), through this same host and counter.
# CLOSED 2026-09-16 in two steps: `emitAssign`'s pre-drop covers a droppable
# `owned` String or list local (the `[s]` header copy that excluded it is
# refused since c314a0e), first when borrowck's `wasMoved` said the binding
# was never moved (2d95a51), then per STORE from borrowck's `assign_liveness`,
# so a var moved only after its reassignment is released too. The fixture's
# two later-move helpers make the readings 4000 before either step, 2000 at
# 2d95a51, and 0 after (ALLOC=8000 FREE=8000 LIVE=0), ASan clean. A store
# whose target was already moved, or sits in a `while` body that moves it,
# gets no pre-drop (each guard measured as an ASan failure when removed), so
# R16's revival leak is unchanged and not measured here. Stays pinned at 0.
LEAK_REASSIGNED_OWNED_VAR=0
# Owned scalar Result<T, E> and T? values hold no heap memory (T is scalar and
# E is an int32_t code), so building, passing `owned`, returning, reassigning
# and dropping 1000 of each allocates nothing that could leak. Pinned at 0 so
# a future resource-bearing payload, which would need real drop glue, fails
# here instead of leaking silently.
LEAK_OWNED_SCALAR_WRAPPERS=0
# The revival leak (OWNERSHIP.md R16): a var moved and then revived by a
# fresh assignment (R3a) was never released at scope end, because the drop
# admission read borrowck's permanent `wasMoved`. Measured 5000 on both
# witnesses before the change (`leaks` 5000, counter ALLOC=10000 FREE=5000
# LIVE=5000) at bb38f95, through this same host and counter.
# CLOSED 2026-09-16: borrowck records each visible binding's liveness at
# every block end and every `return` (`exit_liveness`, with a binding moved
# inside a `while` never live at an exit in or after it) and codegen
# releases a moved var only where that says live; after, `leaks` 0 and
# ALLOC=10000 FREE=10000 LIVE=0, ASan clean. Removing either loop guard was
# measured as an ASan double free (exit 134). Stays pinned at 0.
LEAK_REVIVED_VAR=0
# The residual the 2026-09-15 block-scoped release left behind, measurable
# only since the same day (typing a block by its tail made the program
# expressible): an `arc` local declared inside a VALUE-position block was not
# released at that block's exit. Measured 3000 on both witnesses on the tree
# that added it. Not an OWNERSHIP.md "Still broken" row number; the CLOSED
# paragraph under that table carries it.
# CLOSED 2026-09-15 (evening): `emitValueBlockDrops` releases a value block's
# own locals after its tail is lowered into the destination, skipping any
# local the tail can still reach, transitively through the block's own lets
# and assignments (a borrowed view is copied OUTSIDE the braces, and an
# alias of it names the local nowhere in the tail: 85570d6 missed that)
# and dropping the tail itself only in the one case the lowering cloned it
# (an `arc` local into an `arc` destination, which this fixture is). The
# gate went red on the old pin first ("both witnesses agree ... 0"), then
# the constant moved. Stays pinned at 0: any nonzero reading re-opens it.
LEAK_VALUE_BLOCK_LOCAL=0
# Partial-move residual: a record with one owning field moved out
# (`let owned moved = p.a`) was skipped whole at scope end, because the drop
# admission read borrowck's binding-level `wasMoved`, so the record's other
# owning field was released by nothing. Not an OWNERSHIP.md "Still broken"
# row number; the CLOSED paragraph under that table carries it. Measured 1000
# on both witnesses (`leaks` 1000, counter ALLOC=2000 FREE=1000 LIVE=1000)
# through this same host and counter on the tree before the change.
# CLOSED 2026-09-16: borrowck records each move with its field path and
# codegen releases exactly the unmoved owning fields
# (`emitPartialRecordDrop`); after, `leaks` 0 and ALLOC=2000 FREE=2000 LIVE=0.
# ASan clean on the straight-line, single-owning-field, conditional and
# read-after-partial-move shapes. Stays pinned at 0: any nonzero reading
# re-opens it. A CONDITIONAL partial move is `branch_field.cell`.
LEAK_PARTIAL_MOVE_FIELD=0
# R10 move-into-`arc` at its five IMPLEMENTED positions (`let arc` since
# f9441cb; a direct `return` from `-> arc T`, an assignment into a whole
# `var arc`, an argument to an `arc` parameter and a struct literal's `arc`
# field since 2026-09-16; the assignment case raised the counter figures
# below to ALLOC=24000 FREE=24000, the call case to ALLOC=30000 FREE=30000
# and the field case to ALLOC=36000 FREE=36000, each measured with the leaks
# host under ASan before it was pinned). Not an R11
# row and never a measured leak: both positions were refused until they were
# built. Pinned because the move is correct only while borrowck records the
# source as moved AND codegen boxes it and skips its drop; a drift on either
# side is a double free or a leak here. Measured 0 on both witnesses (`leaks`
# 0, ALLOC=12000 FREE=12000 LIVE=0) and ASan clean outside the gate before it
# was added. Stays pinned at 0.
LEAK_ARC_BOX_MOVE=0
# R16 residual 1: a var moved on one branch. Measured 501 before
# (2026-09-16); CLOSED the same day by branch-end releases, 501 -> 0.
LEAK_BRANCH_MOVE=0
# R16 residual 2: a loop-local revived before continue. Measured 1000
# before; CLOSED 2026-09-16 by jump releases, 1000 -> 0.
LEAK_LOOP_JUMP_REVIVAL=0
# R16 residual 3: a var revived inside a value-position block. Measured
# 1000 before; CLOSED 2026-09-16 by value-block-end releases, 1000 -> 0.
LEAK_VALUE_BLOCK_REVIVAL=0
# R16 residual 4: a record moved whole then reassigned whole. Measured
# 1000 before; CLOSED 2026-09-16 by record-revival admission, 1000 -> 0.
LEAK_REVIVED_RECORD=0
# examples/leaks/frozen_owners.cell: every meta.instantiate makes one owner,
# which is released once.
LEAK_FROZEN_OWNERS=0
# R16 residual: a var moved inside a `while` it was declared outside of.
# Measured 1000 before (2026-09-16, ALLOC=2000 FREE=1000 LIVE=1000);
# CLOSED the same day by after_loop releases, 1000 -> 0.
LEAK_LOOP_CROSS=0
# R16 residual: a skip-revival `break` (moved, then `break` while dead,
# revived after it). Measured 500 before (2026-09-17, ALLOC=2000
# FREE=1500 LIVE=500); CLOSED the same day by after_loop_skip releases.
LEAK_SKIP_REVIVAL_BREAK=0
# examples/leaks/ir_owned_string.cell allocates three owned Strings per call,
# 1000 calls: one direct let, one var initializer, one call replacement.
# Terminal scalar-return cleanup and call replacement now free all three.
# IR rows have one witness (the malloc counter).
LEAK_IR_OWNED_STRING_C=0
LEAK_IR_OWNED_STRING_LLVM=0
LEAK_IR_OWNED_STRING_MLIR=0
# IR String step (a) (2026-09-17): the IR backends convert a borrowed view
# into an owned String with cell_string_from_str.
# examples/leaks/ir_string_conversion.cell runs the eight conversion
# positions 1000 times, nine allocations per call. Measured on first run:
# C ALLOC=9000 FREE=9000 LIVE=0 (and 0 leaks); LLVM and MLIR ALLOC=9000
# FREE=0 LIVE=9000 before terminal scalar-return cleanup. That cleanup now
# releases eight of the nine per call. The remaining record-owned field
# is released at scope end (2026-09-30): LLVM and MLIR ALLOC=9000
# FREE=9000 LIVE=0.
LEAK_IR_STRING_CONVERSION_C=0
LEAK_IR_STRING_CONVERSION_LLVM=0
LEAK_IR_STRING_CONVERSION_MLIR=0
# examples/owned_string.cell once, with its host (whose `take` frees the one
# owned argument it is handed). At ad5984d the final print call prevented
# HIR fallthrough cleanup. LLVM and MLIR went from 9/1/8 to 9/9/0 after
# admitting direct scalar and void calls. C was already at 9/9/0.
LEAK_OWNED_STRING_C=0
LEAK_OWNED_STRING_LLVM=0
LEAK_OWNED_STRING_MLIR=0
# At 1d7e388 the two overwritten buffers measured 4/2/2 on each backend.
# Caller snapshots now balance all four, and all six for the paired setter.
LEAK_EXCLUSIVE_AGGREGATES=0
LEAK_EXCLUSIVE_REPLACE=0
# At 1d7e388 an empty replacement broke the whole chain (5/2/3), and
# direct sigils bypassed the saves. All five spellings now balance 12/12.
LEAK_EXCLUSIVE_EMPTY=0
LEAK_EXCLUSIVE_SPELLINGS=0
# Before path checking the single early exit measured 3/2/1 and the
# mixed String/list setter measured 7/3/4 on all three backends.
LEAK_EXCLUSIVE_CONDITIONAL=0
LEAK_EXCLUSIVE_GUARDED=0
# IR step (b), indexing (2026-09-22): examples/leaks/ir_list_index.cell,
# three owners per call (two host lists and an owned String), 1000 calls.
# Indexing allocates nothing; terminal scalar-return cleanup frees the owners.
LEAK_IR_LIST_INDEX_C=0
LEAK_IR_LIST_INDEX_LLVM=0
LEAK_IR_LIST_INDEX_MLIR=0
# IR step (d), scalar list construction (2026-09-24): five owned buffers per
# call, 1000 calls. A terminal scalar return now evaluates into a scratch,
# releases the five list owners, and returns that scalar. Scratch is not owner.
LEAK_IR_LIST_LITERAL_C=0
LEAK_IR_LIST_LITERAL_LLVM=0
LEAK_IR_LIST_LITERAL_MLIR=0
# First shared HIR drop slice: one owning String per call, 1000 calls.
# Before insertion LLVM measured ALLOC=1000 FREE=0 LIVE=1000; after insertion
# both IR backends measure ALLOC=1000 FREE=1000 LIVE=0. C remains 0.
LEAK_IR_FALLTHROUGH_STRING_C=0
LEAK_IR_FALLTHROUGH_STRING_LLVM=0
LEAK_IR_FALLTHROUGH_STRING_MLIR=0
# Straight-line owned String replacement: two allocations per call, both
# released by the shared HIR path after borrowck vouches for the old value.
LEAK_IR_REASSIGN_STRING_C=0
LEAK_IR_REASSIGN_STRING_LLVM=0
LEAK_IR_REASSIGN_STRING_MLIR=0
# Five scalar list buffers per call, 1000 calls. The HIR drop pass releases
# confirmed owners at straight-line fallthrough; the list-literal scratch is
# not an owner and must never receive a second release.
LEAK_IR_FALLTHROUGH_LIST_C=0
LEAK_IR_FALLTHROUGH_LIST_LLVM=0
LEAK_IR_FALLTHROUGH_LIST_MLIR=0
# R16 residual: a `return` inside a loop after the outer var's revival.
# Measured 500 before (2026-09-17, ALLOC=2500 FREE=2000 LIVE=500); CLOSED
# the same day by sparing an accepted loop's `return` records.
LEAK_RETURN_IN_LOOP=0
# IR twin that always returns after the revival, so the loop exit has no
# leftover owner. 1000 calls. LLVM/MLIR were LIVE=1000 until 2026-09-30.
LEAK_IR_RETURN_IN_LOOP_C=0
LEAK_IR_RETURN_IN_LOOP_LLVM=0
LEAK_IR_RETURN_IN_LOOP_MLIR=0
# IR twin of loop_cross: the revived owner declared before the loop is
# released once after the loop. LLVM on the 12:35 binary (no after-loop
# drop) measured ALLOC=2000 FREE=1000 LIVE=1000. MLIR lowers the same HIR.
LEAK_IR_AFTER_LOOP_C=0
LEAK_IR_AFTER_LOOP_LLVM=0
LEAK_IR_AFTER_LOOP_MLIR=0
# Skip-revival break: the dead break jumps past the after-loop release.
# LLVM on the post-86b307a binary measured ALLOC=4000 FREE=3000 LIVE=1000.
# MLIR lowers the same HIR. once(0) is the dead break; once(5) runs the free.
LEAK_IR_SKIP_REVIVAL_C=0
LEAK_IR_SKIP_REVIVAL_LLVM=0
LEAK_IR_SKIP_REVIVAL_MLIR=0
# Unmoved owner in a function whose body contains a while. The after-loop
# release does not take it. LLVM on the post-b48b396 binary measured
# ALLOC=1000 FREE=0 LIVE=1000. C was already 0.
LEAK_IR_UNMOVED_WHILE_C=0
LEAK_IR_UNMOVED_WHILE_LLVM=0
LEAK_IR_UNMOVED_WHILE_MLIR=0
# A String field moved on one branch of an if. LLVM and MLIR on the
# post-unmoved compiler measured ALLOC=4000 FREE=1000 LIVE=3000. The
# keeping branch frees `p.a`. The scope-end partial drop now frees `p.b`
# once on both paths. After that release LLVM and MLIR measure ALLOC=4000
# FREE=4000 LIVE=0. C was already 0 (`branch_field.cell`).
LEAK_IR_BRANCH_FIELD_C=0
LEAK_IR_BRANCH_FIELD_LLVM=0
LEAK_IR_BRANCH_FIELD_MLIR=0
# Nested record field of a top-level let. LLVM and MLIR on the post-scope-end
# compiler measured ALLOC=3000 FREE=2000 LIVE=1000 (`p.inner.b`). The walk
# frees that sibling once. C was already 0.
LEAK_IR_NESTED_FIELD_C=0
LEAK_IR_NESTED_FIELD_LLVM=0
LEAK_IR_NESTED_FIELD_MLIR=0
# A record declared inside an if block. LLVM and MLIR on the post-nested-field
# compiler measured ALLOC=2000 FREE=0 LIVE=2000. The block-end walk frees both
# fields once. C was already 0.
LEAK_IR_BLOCK_RECORD_C=0
LEAK_IR_BLOCK_RECORD_LLVM=0
LEAK_IR_BLOCK_RECORD_MLIR=0
# An owned record parameter. LLVM and MLIR on the post-nested-block
# compiler measured ALLOC=2000 FREE=0 LIVE=2000. The function-end walk
# frees both fields once. C was already 0.
LEAK_IR_PARAM_RECORD_C=0
LEAK_IR_PARAM_RECORD_LLVM=0
LEAK_IR_PARAM_RECORD_MLIR=0
# A nested String field moved on one branch of an if. LLVM and MLIR on
# the post-parameter compiler measured ALLOC=6000 FREE=5000 LIVE=1000.
# The keeping branch frees `p.inner.a` once. C was already 0.
LEAK_IR_BRANCH_NESTED_C=0
LEAK_IR_BRANCH_NESTED_LLVM=0
LEAK_IR_BRANCH_NESTED_MLIR=0
# Owning String in Ok (2026-09-17): every shape results_string.cell pins,
# 1000 times. Measured 0 (ALLOC=8798 FREE=8798); with the temporary
# scrutinee release removed it measured 2000, so the fixture reaches it.
LEAK_OWNED_STRING_RESULT=0
# Owning String in Err and in both sides (sub-project 3, 2026-09-17), 1000
# times. Measured 0 (ALLOC=8000 FREE=8000); with the Err release emptied it
# measured 4000.
LEAK_OWNED_STRING_ERR=0
# Owning String? (sub-project 4, 2026-09-17), 1000 times. Measured 0
# (ALLOC=8000 FREE=8000); with the release glue emptied it measured 5000.
# Early-exit shapes added the same day: 0 (ALLOC=11000); with the
# early-exit temporary releases disabled, 3000.
LEAK_OWNED_STRING_OPTIONAL=0
# Disclosed C leaks found 2026-09-17 while grounding IR String steps (b)
# and (c). Measured before pinning; a drop means the gap closed.
# CLOSED 2026-09-21 (drop-pass spec open question 2, ruled: fix in C now):
# a discarded owned String call result is bound to a temporary and
# released on the spot; 2000 before. C only: LLVM/MLIR have no drop pass.
LEAK_DISCARDED_RESULT=0
# CLOSED 2026-09-21: a field store releases the old owned String/list
# value first when borrowck vouches (`field_assign_liveness`). Measured
# 0 leaks, ALLOC=2000 FREE=2000, ASan clean; 1000 before the fix.
LEAK_FIELD_STORE_OLD=0
# match_string_temp: CLOSED 2026-09-17 by releasing a call's owned String
# scrutinee at every arm end and early exit. The fixture gained a `return`
# and a `break` inside an arm the same day: 0 on both witnesses
# (ALLOC=4997 FREE=4997); with the String release emptied, 4997.
LEAK_MATCH_STRING_TEMP=0
# At ad5984d all three backends left both buffers live in every iteration
# (ALLOC=2000 FREE=0). A shared argument now releases its temporary owner
# after use. Keep the zero pin and verify that the allocations still ran.
LEAK_UNBOUND_LIST_TEMP=0
# Early exits (2026-09-17): shapes refused before the divergence rule, so a
# regression pin rather than a closed gap. Measured 0 on first run.
LEAK_EARLY_RETURN=0
# R16 residual: a nested field whose sibling was moved. `p.inner.a` is
# moved, and `fieldWasMoved` used to skip the whole `inner` field, so
# `p.inner.b` leaked. Measured 1000 before (2026-09-16, ALLOC=3000
# FREE=2000 LIVE=1000); CLOSED the same day by recursing
# `emitPartialRecordDrop`, 1000 -> 0.
LEAK_PARTIAL_NESTED_FIELD=0
# R16 residual 1 at field granularity: a field moved on only one branch of
# an `if` leaked on the other (`p.a` skipped at scope end because the merge
# records it dead). Measured 1000 before (2026-09-16, ALLOC=4000 FREE=3000
# LIVE=1000); CLOSED the same day by branch-end field releases, 1000 -> 0.
LEAK_BRANCH_FIELD=0
# R16 residual: a field revived after it was moved (`take(p.a)` then
# `p.a = "c"`) leaked the new value because `moved_paths` was never
# retracted. Measured 1000 before (2026-09-16, ALLOC=3000 FREE=2000
# LIVE=1000); CLOSED the same day by R3a retracting the revived field
# path from `fieldWasMoved`, 1000 -> 0.
LEAK_FIELD_REVIVAL=0
# FLOW-03 labelled jumps (2026-09-22): `break :outer` and `continue :outer`
# from inside a nested loop, each crossing an owning local in the outer body
# and one in the inner. C must release both on the jump: 0 is a requirement
# (spec invariant 13). The IR rows are the backends' measured counts, one
# witness. They were 3000/6000 until 2026-09-29, when HIR began releasing
# confirmed-live owned Strings and scalar lists before each jump and at each
# loop body's fall-through end; both now read 0 on LLVM and MLIR.
LEAK_LABELLED_BREAK_C=0
LEAK_LABELLED_BREAK_LLVM=0
LEAK_LABELLED_BREAK_MLIR=0
LEAK_LABELLED_CONTINUE_C=0
LEAK_LABELLED_CONTINUE_LLVM=0
LEAK_LABELLED_CONTINUE_MLIR=0

# ---- stage 10 disclosed signature disagreements, pinned by defect ---------
# Each line is `<example key>:<function>:<leg>` naming a place where the C
# backend's declared ABI and another backend's DISAGREE TODAY, on purpose,
# because the defect is real, unfixed, and lives in a file this gate does not
# own. Same contract as the leak constants above and read the same way:
#
#   * a disagreement that is pinned here is reported as `(disclosed)` and does
#     not fail the gate;
#   * a disagreement that is NOT pinned here FAILS, which is the whole point;
#   * a pin whose function AGREES again, or which is no longer compared at
#     all, ALSO FAILS, so a closed gap cannot go unnoticed and a pin cannot
#     rot into a line nobody reads. When that happens the fix is to delete the
#     pin and cite the commit that closed it, never to keep it "just in case".
#
# DO NOT "fix" a failure here by adding a pin. A new disagreement is a new ABI
# defect; it belongs in src/ or, if it is genuinely disclosed elsewhere, in a
# pin that says WHERE it is disclosed. The former LLVM and MLIR
# `arc_string_return` pins were deleted when HIR began preserving return
# ownership and both backends explicitly refused that unsupported contract.
#
# The list is EMPTY. The last two pins, `primitives:cell_take_list:MLIR` and
# `primitives:cell_take_nested:MLIR`, were deleted when mlirmit.zig began
# placing every parameter and return by `abi.classifyParam`/`classifyReturn`
# (2026-09-17). Their comment gave the wrong reason: a `shared` list is a
# by-value view in cell_rt.h section 7, and clang's `ptr` is the INDIRECT
# copy of that 24-byte struct, not a borrow. MLIR now passes the copy's
# address, coerces 16-byte-or-smaller aggregates to `[n x i64]`/`iN`, and
# agrees with C.
SIG_DISCLOSED=''

fails=0
skips=0

fail() { printf '  FAIL  %s\n' "$*"; fails=$((fails + 1)); }
pass() { printf '  ok    %s\n' "$*"; }
skip() { printf '  SKIP  %s\n' "$*"; skips=$((skips + 1)); }

# Accept exactly one complete macOS scanner summary. Reject conflicting
# counts, mismatched plurality and a zero count with nonzero byte totals.
read_leak_count() {
    awk '
        /^Process .*: .*leak/ {
            reports++
            if ($0 !~ /^Process [1-9][0-9]*: (0|[1-9][0-9]*) leaks? for (0|[1-9][0-9]*) total leaked bytes\.$/ ||
                ($3 == 1) != ($4 == "leak") || ($3 == 0) != ($6 == 0)) bad = 1
            count = $3
        }
        END { if (reports == 1 && !bad) print count }
    '
}

# Ordinary expectations stay verbatim. The explicit escaped form accepts only
# \n, at most 4096 encoded characters, and exactly one declaration. Shell
# command substitution removes trailing newlines from both actual and expected.
read_output_expectation() {
    EXPECT_OUTPUT_KIND=none
    EXPECT_OUTPUT_VALUE=''
    if _expectation=$(awk '
        function invalid(message) {
            print "invalid output expectation: " message > "/dev/stderr"
            bad = 1
            exit 1
        }
        /^[[:space:]]*\/\/[[:space:]]*EXPECT-OUTPUT(-ESCAPED)?([[:space:]:]|$)/ {
            if ($0 !~ /^\/\/ EXPECT-OUTPUT(-ESCAPED)?: /)
                invalid("expected // EXPECT-OUTPUT[-ESCAPED]: followed by a space")
            if (++count != 1) invalid("duplicate or conflicting declarations")
            escaped = ($0 ~ /^\/\/ EXPECT-OUTPUT-ESCAPED:/)
            prefix = escaped ? "// EXPECT-OUTPUT-ESCAPED:" : "// EXPECT-OUTPUT:"
            value = substr($0, length(prefix) + 1)
            if (substr(value, 1, 1) != " ") invalid("expected a space after colon")
            value = substr(value, 2)
            if (escaped) {
                if (length(value) > 4096) invalid("escaped value exceeds 4096 characters")
                decoded = ""
                for (i = 1; i <= length(value); i++) {
                    c = substr(value, i, 1)
                    if (c == "\\") {
                        if (substr(value, ++i, 1) != "n") invalid("only \\n is supported")
                        decoded = decoded "\n"
                    } else decoded = decoded c
                }
                value = decoded
            }
        }
        END {
            if (bad) exit 1
            if (count) printf "%s:%s", escaped ? "escaped" : "verbatim", value
            else printf "none:"
        }
    ' "$1"); then
        EXPECT_OUTPUT_KIND=${_expectation%%:*}
        EXPECT_OUTPUT_VALUE=${_expectation#*:}
    else
        return 1
    fi
}

check_expected_output() {
    [ "$EXPECT_OUTPUT_KIND" = none ] && return 0
    [ "$3" = "$EXPECT_OUTPUT_VALUE" ] ||
        fail "answers $1: $2 printed '$3', the file declares $EXPECT_OUTPUT_KIND output '$EXPECT_OUTPUT_VALUE'"
}

# A scanner's exit status belongs to the scanner. Verify the program's own
# status and answer in a separate invocation, including the C-only ASan run.
check_fixture_answer() {
    if ! read_output_expectation "$1" || [ "$EXPECT_OUTPUT_KIND" = none ]; then
        fail "$2: missing or invalid expected output in $1"
    elif [ "$3" != 0 ]; then
        fail "$2: $1 did not exit successfully (status $3)"
    elif [ "$4" != "$EXPECT_OUTPUT_VALUE" ]; then
        fail "$2: $1 printed '$4', expected '$EXPECT_OUTPUT_VALUE'"
    else
        pass "$2: $1 printed '$4' and exited 0"
    fi
}

# The mlir-opt pipeline, read back out of the emitted file's own
# `// lower with:` comment. Stage 5 says in as many words that the pipeline is
# NOT written into this script because a second copy could drift from the
# backend, and then run_mlir hardcoded the same six flags sixty lines below it,
# so the script contradicted itself in one file about one pipeline. Both call
# sites now ask here. An absent line is an error rather than a fallback to a
# remembered default, for exactly the reason stage 5 gives.
mlir_pipeline() {
    sed -n 's|^// lower with: mlir-opt ||p' "$1" | head -1
}

accepted_examples() {
    for _example in examples/*.cell examples/pairing/*.cell examples/signatures/*.cell examples/modules/*.cell; do
        [ -f "$_example" ] && printf '%s\n' "$_example"
    done
}

artifact_tag() {
    printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
}

backend_emit_verdict() {
    _backend=$1; _source=$2; _output=$3; _diagnostic=$4
    if "$CELL" emit --target="$_backend" "$_source" > "$_output" 2> "$_diagnostic"; then
        BACKEND_STATUS=0
    else
        BACKEND_STATUS=$?
    fi
    if [ "$BACKEND_STATUS" -eq 0 ]; then
        BACKEND_VERDICT=accept
    elif [ "$BACKEND_STATUS" -eq 1 ] && grep -q 'cannot lower' "$_diagnostic"; then
        BACKEND_VERDICT=refuse
    else
        BACKEND_VERDICT=error
    fi
}

collect_root_test_count() {
    _count_log=$1
    if "$ZIG" test src/root.zig > "$_count_log" 2>&1; then
        _count_status=0
    else
        _count_status=$?
    fi
    if [ "$_count_status" -eq 0 ]; then
        printf '  ....  %s\n' "$(tail -1 "$_count_log")"
    else
        fail "zig test src/root.zig for test count (exit $_count_status)"
        sed -n '1,10p' "$_count_log"
    fi
}

mlir_to_llvm() {
    _mlir=$1; _pipeline=$2; _low=$3; _llvm=$4; _log_prefix=$5
    # Unquoted on purpose: the pipeline is a list of flags and must split.
    if ! "$LLVM_BIN/mlir-opt" "$_mlir" $_pipeline -o "$_low" 2>"${_log_prefix}.opt"; then
        MLIR_LOWER_FAILURE=opt
        return 1
    fi
    if ! "$LLVM_BIN/mlir-translate" --mlir-to-llvmir "$_low" -o "$_llvm" 2>"${_log_prefix}.translate"; then
        MLIR_LOWER_FAILURE=translate
        return 1
    fi
    MLIR_LOWER_FAILURE=none
    return 0
}

# Stage 10 may print "C only" only when both IR backends explicitly refused.
# A crash, unavailable MLIR tools, or accepted MLIR that failed later is a
# failure/incomplete comparison, never a refusal.
signature_coverage_verdict() {
    _llvm_verdict=$1; _mlir_verdict=$2; _mlir_post=$3
    SIG_C_ONLY=no
    SIG_COVERAGE_FAILURE=no
    if [ "$_llvm_verdict" = refuse ] && [ "$_mlir_verdict" = refuse ]; then
        SIG_C_ONLY=yes
    fi
    if [ "$_llvm_verdict" = error ] || [ "$_mlir_verdict" = error ]; then
        SIG_COVERAGE_FAILURE=yes
    elif [ "$_mlir_verdict" = accept ] && [ "$_mlir_post" != compared ]; then
        SIG_COVERAGE_FAILURE=yes
    fi
}

# Emit the exact stage-10 canonicalizer for both the gate and its regression
# harness. Attribute removal stays an explicit allowlist: an unknown word is
# preserved and consequently fails type parsing.
write_signature_canonicalizer() {
    cat > "$1" <<'SIG_AWK_END'
# Reduce every `@cell_*` declaration in an LLVM IR file to an ABI-shaped
# signature: "name<TAB>ret|p0|p1|...". Stage 10's header says what the shape
# deliberately keeps and deliberately throws away, and why each.
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }

# Split s on TOP-LEVEL commas into arr[1..n]. Depth-aware, so a comma inside
# `{ ptr, i64 }` or `sret({ ... })` never splits a parameter in half.
function tsplit(s, arr,   i, d, cur, n, c) {
    n = 0; d = 0; cur = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "{" || c == "[" || c == "(" || c == "<") d++
        else if (c == "}" || c == "]" || c == ")" || c == ">") d--
        if (c == "," && d == 0) { n++; arr[n] = trim(cur); cur = "" }
        else cur = cur c
    }
    if (trim(cur) != "") { n++; arr[n] = trim(cur) }
    return n
}

# Size and alignment, AArch64/Darwin. Anything not listed returns -1 and the
# caller reports UNPARSEABLE rather than guessing a layout: a wrong size here
# would make two different ABIs compare equal, which is the one outcome this
# stage exists to prevent.
function talign(t,   inner, n, i, a, mx, parts) {
    t = trim(t)
    if (t == "ptr" || t == "i64" || t == "double") return 8
    if (t == "i32" || t == "float") return 4
    if (t == "i16") return 2
    if (t == "i8" || t == "i1") return 1
    if (substr(t, 1, 1) == "[") {
        inner = substr(t, 2, length(t) - 2)
        if (inner !~ /^[0-9]+ x /) return -1
        sub(/^[0-9]+ x /, "", inner)
        return talign(inner)
    }
    if (substr(t, 1, 1) == "{") {
        inner = trim(substr(t, 2, length(t) - 2))
        if (inner == "") return 1
        n = tsplit(inner, parts); mx = 1
        for (i = 1; i <= n; i++) { a = talign(parts[i]); if (a < 0) return -1; if (a > mx) mx = a }
        return mx
    }
    return -1
}

function tsize(t,   inner, cnt, n, i, off, a, s, mx, parts) {
    t = trim(t)
    if (t == "ptr" || t == "i64" || t == "double") return 8
    if (t == "i32" || t == "float") return 4
    if (t == "i16") return 2
    if (t == "i8" || t == "i1") return 1
    if (substr(t, 1, 1) == "[") {
        inner = substr(t, 2, length(t) - 2)
        if (inner !~ /^[0-9]+ x /) return -1
        cnt = inner; sub(/ x .*$/, "", cnt)
        sub(/^[0-9]+ x /, "", inner)
        s = tsize(inner); if (s < 0) return -1
        return (cnt + 0) * s
    }
    if (substr(t, 1, 1) == "{") {
        inner = trim(substr(t, 2, length(t) - 2))
        if (inner == "") return 0
        n = tsplit(inner, parts); off = 0; mx = 1
        for (i = 1; i <= n; i++) {
            a = talign(parts[i]); s = tsize(parts[i])
            if (a < 0 || s < 0) return -1
            if (a > mx) mx = a
            if (off % a != 0) off += a - (off % a)
            off += s
        }
        if (off % mx != 0) off += mx - (off % mx)
        return off
    }
    return -1
}

# An HFA and an integer aggregate of the SAME SIZE go to different register
# files, so `agg8` must not be able to mean both.
function allfp(t,   inner, n, i, parts) {
    t = trim(t)
    if (t == "float" || t == "double") return 1
    if (t ~ /^(ptr|i1|i8|i16|i32|i64)$/) return 0
    if (substr(t, 1, 1) == "[") { inner = substr(t, 2, length(t) - 2); sub(/^[0-9]+ x /, "", inner); return allfp(inner) }
    if (substr(t, 1, 1) == "{") {
        inner = trim(substr(t, 2, length(t) - 2))
        if (inner == "") return 0
        n = tsplit(inner, parts)
        for (i = 1; i <= n; i++) if (!allfp(parts[i])) return 0
        return 1
    }
    return 0
}

# A one-element aggregate occupies exactly what its element does, and the three
# emitters spell that three ways: i64, [1 x i64], { i64 }. Collapse, repeatedly.
function collapse(t,   inner, n, parts) {
    t = trim(t)
    while (1) {
        if (substr(t, 1, 1) == "{") {
            inner = trim(substr(t, 2, length(t) - 2))
            if (inner == "") return t
            delete parts
            n = tsplit(inner, parts)
            if (n != 1) return t
            t = trim(parts[1])
        } else if (substr(t, 1, 1) == "[") {
            inner = substr(t, 2, length(t) - 2)
            if (inner !~ /^1 x /) return t
            sub(/^1 x /, "", inner)
            t = trim(inner)
        } else return t
    }
}

# A DIRECTLY passed or returned type. clang has already coerced these into
# register-shaped types (any 16-byte aggregate becomes [2 x i64]), so the field
# structure is NOT recoverable from the C leg and comparing it would fail on
# spelling. Scalars keep their name; aggregates reduce to size plus float-ness.
function canon(t,   c, s) {
    c = collapse(t)
    # LLVM puts an extension before the return type and after a parameter.
    if (c ~ /^(signext|zeroext) i(1|8|16)$/) { sub(/ /, ":", c); return c }
    if (c ~ /^i(1|8|16) (signext|zeroext)$/) {
        s = index(c, " ")
        return substr(c, s + 1) ":" substr(c, 1, s - 1)
    }
    if (c ~ /^(ptr|i1|i8|i16|i32|i64|float|double|void)$/) return c
    if (substr(c, 1, 1) == "{" || substr(c, 1, 1) == "[") {
        s = tsize(c)
        if (s < 0) return "UNPARSEABLE<" c ">"
        return "agg" s (allfp(c) ? "f" : "")
    }
    return "UNPARSEABLE<" c ">"
}

# Named struct types, substituted into every use. An INDIRECT type is compared
# field by field, so the substitution must be complete; a name that never
# resolves is reported rather than silently dropped with the value names.
function resolve(t,   pass, i, c, out, tok, changed) {
    for (pass = 0; pass < 12; pass++) {
        changed = 0; out = ""; i = 1
        while (i <= length(t)) {
            c = substr(t, i, 1)
            if (c == "%") {
                tok = "%"; i++
                while (i <= length(t) && substr(t, i, 1) ~ /[A-Za-z0-9_.$]/) { tok = tok substr(t, i, 1); i++ }
                if (tok in ty) { out = out ty[tok]; changed = 1 } else { out = out tok }
            } else { out = out c; i++ }
        }
        t = out
        if (!changed) break
    }
    return t
}

# Drop the words that are HINTS rather than calling convention, and the value
# names. Preserve zeroext and signext for narrow scalars in canon().
# dead_on_return, like dead_on_unwind, describes the lifetime of memory
# reachable through a pointer; it changes neither the parameter type nor its
# register/stack classification. clang 23 emits it for indirect aggregates.
function bareType(s,   i, n, out, w, parts) {
    gsub(/align +[0-9]+/, " ", s)
    gsub(/dereferenceable(_or_null)?\([0-9]+\)/, " ", s)
    gsub(/(captures|initializes|range|memory|alignstack)\([^)]*\)/, " ", s)
    gsub(/#[0-9]+/, " ", s)
    gsub(/%[A-Za-z0-9_.$]+/, " ", s)
    gsub(/,/, " , ", s)
    n = split(s, parts, /[ \t]+/)
    out = ""
    for (i = 1; i <= n; i++) {
        w = parts[i]
        if (w == "") continue
        if (w ~ /^(dead_on_unwind|dead_on_return|writable|noalias|noundef|nonnull|nocapture|readonly|readnone|writeonly|inreg|returned|immarg|willreturn|nofree|nosync|nounwind|inalloca|swiftself|swifterror|disjoint|dso_local|local_unnamed_addr|internal|private|external|weak|weak_odr|linkonce|linkonce_odr|hidden|protected|available_externally|fastcc|ccc|coldcc|tailcc|swiftcc)$/) continue
        out = out (out == "" ? "" : " ") w
    }
    return out
}

# An unresolved NAMED type would be deleted by bareType along with the value
# names, and two different opaque structs would then compare equal. Refuse.
function unresolved(s) { return (s ~ /%(struct|union|class)\.|%cell_/) }

/^%[A-Za-z0-9_.$]+ = type / {
    body = $0; sub(/^[^=]*= type /, "", body)
    ty[$1] = trim(body)
    next
}

/^(declare|define)[^@]*@cell_[A-Za-z0-9_]*[ ]*\(/ {
    line = $0
    at = index(line, "@cell_")
    head = substr(line, 1, at - 1)
    rest = substr(line, at + 1)
    fname = rest; sub(/[ (].*$/, "", fname)

    # The balanced argument list, so `sret({ ptr, i64, i64 })` survives whole.
    depth = 0; args = ""; started = 0
    for (i = index(rest, "("); i <= length(rest); i++) {
        ch = substr(rest, i, 1)
        if (ch == "(") { depth++; if (depth == 1) { started = 1; continue } }
        else if (ch == ")") { depth--; if (depth == 0) break }
        if (started) args = args ch
    }

    sub(/^(declare|define) */, "", head)
    rt = resolve(head)
    if (unresolved(rt)) { print fname "\tUNRESOLVED-RETURN-TYPE"; next }
    sig = bareType(rt)
    sig = (sig == "" ? "void" : canon(sig))

    ra = resolve(args)
    delete ps
    np = tsplit(ra, ps)
    for (i = 1; i <= np; i++) {
        p = ps[i]
        if (match(p, /sret\(/) || match(p, /byval\(/)) {
            kind = (match(p, /sret\(/) ? "sret" : "byval")
            match(p, /(sret|byval)\(/)
            st = substr(p, RSTART + RLENGTH); d = 1; inner = ""
            for (j = 1; j <= length(st); j++) {
                ch = substr(st, j, 1)
                if (ch == "(") d++
                else if (ch == ")") { d--; if (d == 0) break }
                inner = inner ch
            }
            if (unresolved(inner)) { sig = sig "|" kind ":UNRESOLVED"; continue }
            gsub(/[ \t]/, "", inner)
            sig = sig "|" kind ":" inner
        } else if (unresolved(p)) {
            sig = sig "|UNRESOLVED-PARAM-TYPE"
        } else {
            sig = sig "|" canon(bareType(p))
        }
    }
    print fname "\t" sig
}
SIG_AWK_END
}

sig_pinned() { printf '%s\n' "$SIG_DISCLOSED" | grep -qx "$1"; }

# One (function, leg) verdict. Three outcomes, and the third is the one that
# keeps the pin list honest: a pin that stops disagreeing FAILS.
sig_verdict() {
    _key=$1; _fn=$2; _leg=$3; _c=$4; _b=$5
    _pin="$_key:$_fn:$_leg"
    if [ "$_c" = "$_b" ]; then
        if sig_pinned "$_pin"; then
            fail "signatures $_pin AGREES now: the disclosed gap is CLOSED. Delete the pin from SIG_DISCLOSED and cite the commit that closed it."
        fi
        : > "$TMP/sighit_$(printf '%s' "$_pin" | tr '/:' '__')"
        return
    fi
    sig_disagree=$((sig_disagree + 1))
    : > "$TMP/sighit_$(printf '%s' "$_pin" | tr '/:' '__')"
    if sig_pinned "$_pin"; then
        pass "signatures $_key $_fn: $_leg disagrees with C (DISCLOSED, pinned in SIG_DISCLOSED)"
        printf '        C    %s\n        %-4s %s\n' "$_c" "$_leg" "$_b"
    else
        sig_undisclosed=$((sig_undisclosed + 1))
        fail "signatures $_key $_fn: $_leg declares a DIFFERENT calling convention from C"
        printf '        C    %s\n        %-4s %s\n' "$_c" "$_leg" "$_b"
    fi
}

# join(1) needs both sides sorted in the SAME collation as its own comparison.
# LC_ALL=C on both sides rather than trusting the ambient locale.
sig_join() {
    _key=$1; _leg=$2; _cs=$3; _bs=$4
    LC_ALL=C join -t"$SIGTAB" "$_cs" "$_bs" > "$TMP/sig_join.txt"
    # Redirected from a FILE, not a pipe: a `while read` in a pipeline runs in
    # a subshell and every fails++ inside it would be discarded on exit.
    while IFS="$SIGTAB" read -r _fn _a _b; do
        [ -n "$_fn" ] || continue
        sig_compared=$((sig_compared + 1))
        case "$_a$_b" in
            *UNPARSEABLE*|*UNRESOLVED*)
                fail "signatures $_key $_fn: this stage could not parse a type it must compare exactly (C='$_a' $_leg='$_b'); teach tsize/talign the type rather than letting it compare equal"
                continue ;;
        esac
        sig_verdict "$_key" "$_fn" "$_leg" "$_a" "$_b"
    done < "$TMP/sig_join.txt"
}


# The public control uses the same generated object/runtime/link options as
# the private probe. Host compile errors and unrelated linker failures cannot
# count as a successful privacy test.
module_private_link_verdict() {
    _module_object=$1; _public_host=$2; _private_host=$3; _leg=$4
    if ! cc "$_module_object" "$_public_host" "$TMP/rt.o" -o "$TMP/module_public_$_leg" > "$TMP/module_public_$_leg.log" 2>&1; then
        fail "$_leg module public linkage control failed"
        return
    fi
    if ! "$TMP/module_public_$_leg"; then
        fail "$_leg module public linkage control computed the wrong answer"
        return
    fi
    pass "$_leg public cell_geo_area links and returns 42"
    if cc "$_module_object" "$_private_host" "$TMP/rt.o" -o "$TMP/module_private_$_leg" > "$TMP/module_private_$_leg.log" 2>&1; then
        fail "$_leg private cell_geo_twice is externally linkable"
    elif grep -Eq "(Undefined symbols|undefined reference|undefined symbol)" "$TMP/module_private_$_leg.log" \
        && grep -q 'cell_geo_twice' "$TMP/module_private_$_leg.log"; then
        pass "$_leg private cell_geo_twice refuses external linkage"
    else
        fail "$_leg private-link probe failed for a reason other than undefined cell_geo_twice"
    fi
}

if [ "${CELL_GATE_LIBRARY_ONLY:-0}" = 1 ]; then
    return 0 2>/dev/null || exit 0
fi

# ---------------------------------------------------------------- 1. build --
printf '\n== build ==\n'
"$ZIG" build -Dswift=false > "$TMP/build.log" 2>&1
build_status=$?
if [ $build_status -ne 0 ]; then
    fail "zig build -Dswift=false (exit $build_status)"
    sed -n '1,20p' "$TMP/build.log"
    # Everything downstream would run against a stale binary, so stop here.
    printf '\nBUILD FAILED. zig-out/bin/cell is now STALE; nothing below was run.\n'
    exit 1
fi
pass "zig build -Dswift=false"

# ---------------------------------------------------------------- 2. tests --
printf '\n== tests ==\n'
"$ZIG" build test -Dswift=false > "$TMP/test.log" 2>&1
test_status=$?
if [ $test_status -ne 0 ]; then
    fail "zig build test -Dswift=false (exit $test_status)"
    grep "^error: '" "$TMP/test.log" | head -10
else
    pass "zig build test -Dswift=false"
fi

# The count, not just the colour. AGENTS.md: check the count before citing a
# green run. `zig build test` prints nothing on success, so ask root.zig.
collect_root_test_count "$TMP/count.log"

# Inject a deterministic realloc failure at the first scalar-list push.
# A checked writer must panic; returning would silently truncate the value.
if cc -std=c11 -Wall -Wextra -Werror -I runtime \
    -include runtime/tests/fail_list_alloc.h \
    runtime/cell_rt.c runtime/tests/list_push_oom.c \
    -o "$TMP/list_push_oom" > "$TMP/list_push_oom_build.log" 2>&1; then
    for kind in byte i64 i32 f64 bool; do
        CELL_NO_CRASH_REPORTER=1 "$TMP/list_push_oom" "$kind" \
            > "$TMP/list_push_oom_$kind.log" 2>&1
        oom_status=$?
        if [ "$oom_status" -eq 134 ] && grep -q '^cell panic: cell_.*_push: out of memory$' "$TMP/list_push_oom_$kind.log"; then
            pass "typed list push $kind aborts on injected allocation failure"
        else
            fail "typed list push $kind: expected panic/abort on injected allocation failure (exit $oom_status)"
        fi
    done
else
    fail "typed list allocation-failure probe did not compile"
    sed -n '1,12p' "$TMP/list_push_oom_build.log"
fi

# --------------------------------------------------------------- 3. corpus --
# The four contracts declared in examples/README.md.
printf '\n== corpus ==\n'
corpus_before=$fails

for f in examples/*.cell examples/modules/*.cell; do
    if ! $CELL check "$f" > /dev/null 2>&1; then
        fail "$f must pass check"
    fi
done

for f in examples/future/*.cell; do
    if $CELL check "$f" > /dev/null 2>&1; then
        fail "$f must FAIL check (the parser grew: move it up and rewrite its header)"
    fi
done

for f in examples/rejected/*.cell; do
    want=$(grep -m1 '^// EXPECT:' "$f" | sed 's|^// EXPECT: ||')
    if $CELL check "$f" > "$TMP/rejected.log" 2>&1; then got=currently-accepted; else got=currently-rejected; fi
    # A file refused for some other reason proves nothing about its rule.
    want_error=$(sed -n 's|^// EXPECT-ERROR: ||p' "$f")
    if [ -n "$want_error" ] && ! grep -qF -- "$want_error" "$TMP/rejected.log"; then
        fail "$f was refused without saying '$want_error'"
    fi
    if [ "$want" != "$got" ]; then
        fail "$f declares $want but is $got"
    fi
done

# Reusing an owner for two exclusive arguments must fail before any backend
# can snapshot its buffer twice. A refusal for an unrelated reason is a failure.
for backend in c llvm mlir; do
    if $CELL emit --target="$backend" examples/rejected/exclusive_alias.cell \
        > "$TMP/alias.$backend" 2> "$TMP/alias.$backend.err" \
        || [ -s "$TMP/alias.$backend" ] \
        || ! grep -Fq "already borrowed as exclusive" "$TMP/alias.$backend.err"; then
        fail "exclusive_alias ($backend): expected the R5 rejection and no emitted code"
    else
        pass "exclusive_alias ($backend) rejected before emission"
    fi
done

# The common checker must refuse these before any backend emits a byte.
# Older C output silently narrowed values the two IR backends refused.
for value in -129 128; do
    printf 'pub fn main() { let copy small: Int8 = %s }\n' "$value" > "$TMP/bounds.cel"
    for backend in check c llvm mlir; do
        if [ "$backend" = check ]; then
            "$CELL" check "$TMP/bounds.cel" > "$TMP/bounds.out" 2> "$TMP/bounds.err"
        else
            "$CELL" emit --target="$backend" "$TMP/bounds.cel" > "$TMP/bounds.out" 2> "$TMP/bounds.err"
        fi
        if [ "$?" -ne 1 ] || [ -s "$TMP/bounds.out" ] || \
            ! grep -Fq "integer literal $value does not fit Int8" "$TMP/bounds.err"; then
            fail "Int8 literal $value ($backend): expected a range diagnostic and no output"
        fi
    done
done

# An out-of-range pattern used to alias a different value in LLVM and MLIR.
# Even the guard's side effect must be unreachable through the embedded CLI.
for kind in UInt8 Int8; do
    case "$kind" in
        UInt8) input=255; pattern=-1 ;;
        Int8) input=-1; pattern=255 ;;
    esac
    cat > "$TMP/pattern.cel" <<EOF
pub fn print_int(copy value: Int);
fn guard() -> Bool { print_int(777) return true }
pub fn main() {
    let copy n: $kind = $input
    print_int(match n {
        $pattern if guard() => 9,
        _ => 42,
    })
}
EOF
    for action in check c llvm mlir build run; do
        case "$action" in
            check|run) "$CELL" "$action" "$TMP/pattern.cel" ;;
            build) "$CELL" build "$TMP/pattern.cel" -o "$TMP/pattern-$kind" ;;
            *) "$CELL" emit --target="$action" "$TMP/pattern.cel" ;;
        esac > "$TMP/pattern.out" 2> "$TMP/pattern.err"
        if [ "$?" -ne 1 ] || [ -s "$TMP/pattern.out" ] || [ -e "$TMP/pattern-$kind" ] || \
            ! grep -Fq "pattern.cel:6:9: error: integer literal $pattern does not fit $kind" "$TMP/pattern.err"; then
            fail "$kind pattern $pattern ($action): expected a range diagnostic before emission or execution"
        fi
    done
done

for f in examples/pairing/*; do
    if ! $CELL check "$f" > /dev/null 2>&1; then
        fail "$f must pass check (stem pairing)"
    fi
done

# Against the corpus's OWN failures, not the global counter. Gating this on
# $fails meant an earlier stage failing printed NOTHING here: the loops above
# still ran and still passed, but the section went silent and read as skipped.
[ $fails -eq $corpus_before ] && pass "all four corpus contracts hold"

# ------------------------------------------------------------ 4. agreement --
# The two newer backends share an IR, so a disagreement means one of them is
# wrong. This is the check that caught MLIR accepting a program LLVM refused.
# THIS STAGE COMPARES LLVM AGAINST MLIR AND NOTHING ELSE, so it is blind to
# the two backends being wrong TOGETHER, and to either disagreeing with C.
# Measured 2026-09-08, a live instance rather than a hypothetical:
#
#     pub fn make() -> String;
#     pub fn f() -> arc String { return make() }
#
# C declares `cell_arc_t cell_f(void)`, returning by value. LLVM declares
# `cell_f(ptr sret(%cell_string) %sret)` and MLIR the same with an
# `llvm.sret` attribute: a different CALLING CONVENTION, not a different
# spelling. A C host linked against either would pass an argument the callee
# does not expect. All three accept, so no verdict splits; the two backends
# agree with each other, so this stage passes.
#
# The cause is upstream of the backends and neither can see it: `hir.Fn`
# carries `ret: Ty` with no ownership mode, so the `arc` is simply absent by
# the time either emitter reads it.
#
# THAT STAGE NOW EXISTS AND IT IS STAGE 10: it compares the C backend's
# DECLARED SIGNATURES against the other two, the way stage 8 compares printed
# answers, and it pins this exact case as a disclosed disagreement against
# examples/signatures/arc_string_return.cell. Still read a green line HERE as
# "llvm and mlir agree", never as "the backends agree"; stage 10 is the only
# line in this script that speaks for all three. This is the same lesson as
# stage 5's header (a verdict
# is not a lowering) and stage 8's (verdict agreement is not answer
# agreement), one level further out: AGREEMENT BETWEEN TWO PARTIES IS NOT
# CORRECTNESS WHEN A THIRD DEFINES THE CONTRACT, and here the third,
# runtime/cell_rt.h, is the one that does.
printf '\n== backend agreement ==\n'
disagreements=0
accepted_examples > "$TMP/accepted_examples"
while IFS= read -r f; do
    tag=$(artifact_tag "$f")
    backend_emit_verdict llvm "$f" "$TMP/agree_$tag.ll" "$TMP/agree_$tag.llvm.err"
    l=$BACKEND_VERDICT
    if [ "$l" = error ]; then
        fail "$f: llvm emit failed unexpectedly (exit $BACKEND_STATUS)"
        sed -n '1,4p' "$TMP/agree_$tag.llvm.err"
    fi
    backend_emit_verdict mlir "$f" "$TMP/agree_$tag.mlir" "$TMP/agree_$tag.mlir.err"
    m=$BACKEND_VERDICT
    if [ "$m" = error ]; then
        fail "$f: mlir emit failed unexpectedly (exit $BACKEND_STATUS)"
        sed -n '1,4p' "$TMP/agree_$tag.mlir.err"
    fi
    if [ "$l" != "$m" ]; then
        fail "$f: llvm=$l mlir=$m"
        disagreements=$((disagreements + 1))
    fi
done < "$TMP/accepted_examples"
# The leak fixtures are invisible to the corpus loops on purpose, but a
# VERDICT split hides there just as well: examples/leaks/field_revival.cell
# was accepted by LLVM and refused by MLIR (assignment through a field path)
# until 35d5c33, and nothing read it. Verdicts only; stage 7 owns their
# counts and no other stage lowers them.
for f in examples/leaks/*.cell; do
    [ -f "$f" ] || continue
    tag=$(artifact_tag "$f")
    backend_emit_verdict llvm "$f" "$TMP/agree_$tag.ll" "$TMP/agree_$tag.llvm.err"
    l=$BACKEND_VERDICT
    backend_emit_verdict mlir "$f" "$TMP/agree_$tag.mlir" "$TMP/agree_$tag.mlir.err"
    m=$BACKEND_VERDICT
    if [ "$l" = error ] || [ "$m" = error ]; then
        fail "$f: emit failed unexpectedly (llvm=$l mlir=$m)"
    elif [ "$l" != "$m" ]; then
        fail "$f: llvm=$l mlir=$m"
        disagreements=$((disagreements + 1))
    fi
done
[ $disagreements -eq 0 ] && pass "llvm and mlir agree on every example and leak fixture"

# --------------------------------------------------------- 5. mlir lowering --
# A VERDICT is not a lowering. Stage 4 asks each backend only whether it
# accepts a program; it never asks mlir-opt whether the accepted text means
# anything. examples/borrows.cell spent its whole life on the accepted side of
# that line while emitting a module mlir-opt refused, because stage 6 lowers
# three programs and borrows.cell is not one of them.
#
# The pipeline is NOT written out here. The emitter writes its own into every
# file it produces, as a `// lower with: mlir-opt ...` comment, so this stage
# reads it back from the file. A second copy in this script could drift from
# the backend, and then this stage would be pinning a pipeline nobody ships.
# When the line is absent the stage FAILS rather than falling back to a
# remembered default, for the same reason.
printf '\n== mlir lowering ==\n'
if [ ! -x "$LLVM_BIN/mlir-opt" ]; then
    skip "mlir lowering of every example (mlir-opt not found in $LLVM_BIN)"
else
    lower_before=$fails
    while IFS= read -r f; do
        n=$(artifact_tag "$f")
        # An emit REFUSAL is designed scalar-first behaviour and stage 4 already
        # pins it. A CRASH is not, so the two are told apart the way
        # .claude/skills/run-cell-lang/driver.sh tells them apart, and only what
        # emitted is lowered.
        backend_emit_verdict mlir "$f" "$TMP/low_$n.mlir" "$TMP/low_$n.emit"
        if [ "$BACKEND_VERDICT" = refuse ]; then
            continue
        elif [ "$BACKEND_VERDICT" = error ]; then
            fail "mlir emit $f failed unexpectedly (exit $BACKEND_STATUS)"
            sed -n '1,4p' "$TMP/low_$n.emit"
            continue
        fi
        pipeline=$(mlir_pipeline "$TMP/low_$n.mlir")
        if [ -z "$pipeline" ]; then
            fail "$f: emitted MLIR carries no '// lower with:' line to read the pipeline from"
            continue
        fi
        # Unquoted on purpose: $pipeline is a list of flags and must split.
        "$LLVM_BIN/mlir-opt" "$TMP/low_$n.mlir" $pipeline -o "$TMP/low_$n.out" \
            > /dev/null 2> "$TMP/low_$n.err" || {
            fail "mlir-opt $f"
            sed -n '1,4p' "$TMP/low_$n.err"
        }
    done < "$TMP/accepted_examples"
    [ $fails -eq $lower_before ] && pass "every emitted MLIR module lowers"
fi

# ------------------------------------------------------------- 6. execution --
# Emit, compile, link against the real runtime, RUN, check the answer.
printf '\n== execution ==\n'

cc -c -I runtime runtime/cell_rt.c -o "$TMP/rt.o" 2> "$TMP/rt.log"
if [ $? -ne 0 ]; then
    fail "compiling runtime/cell_rt.c"
    sed -n '1,10p' "$TMP/rt.log"
fi
printf 'extern void cell_main(void);\nint main(void){cell_main();return 0;}\n' > "$TMP/drv.c"

run_c() {
    ex=$1; want=$2
    $CELL emit "examples/$ex.cell" > "$TMP/$ex.c" 2>/dev/null || { fail "C emit $ex"; return; }
    cc -I runtime "$TMP/$ex.c" runtime/cell_rt.c -o "$TMP/${ex}_c" 2>/dev/null || { fail "C compile $ex"; return; }
    got=$("$TMP/${ex}_c")
    [ "$got" = "$want" ] && pass "C    $ex -> $got" || fail "C    $ex -> $got, want $want"
}

# Same as run_c, plus a hand-written C host for the example's bodyless
# declarations. examples/arc.cell needs one because its `observe` reads
# cell_arc_strong_count, which no Cell body can reach: without that the run
# would prove only that the program does not crash, not that the retains
# balance. The host file is a `.c`, so none of the `*.cell` loops above see it.
run_c_host() {
    ex=$1; want=$2; host=$3
    $CELL emit "examples/$ex.cell" > "$TMP/$ex.c" 2>/dev/null || { fail "C emit $ex"; return; }
    cc -I runtime "$TMP/$ex.c" "$host" runtime/cell_rt.c -o "$TMP/${ex}_c" 2>/dev/null \
        || { fail "C compile $ex"; return; }
    got=$("$TMP/${ex}_c")
    [ "$got" = "$want" ] && pass "C    $ex -> $got" || fail "C    $ex -> $got, want $want"
}

# `host` is optional, as in run_c_host: a hand-written C file for the
# example's bodyless declarations, compiled against the runtime header.
run_llvm() {
    ex=$1; want=$2; host=${3:-}
    $CELL emit --target=llvm "examples/$ex.cell" > "$TMP/$ex.ll" 2>/dev/null || { fail "llvm emit $ex"; return; }
    # cc, never `zig cc`: measured, `zig cc -x ir` fails outright.
    cc -Wno-override-module -x ir "$TMP/$ex.ll" -c -o "$TMP/$ex.o" 2>/dev/null || { fail "llvm compile $ex"; return; }
    # $host is deliberately unquoted: empty means no extra source.
    cc -I runtime "$TMP/$ex.o" $host "$TMP/rt.o" -o "$TMP/${ex}_l" 2>/dev/null || { fail "llvm link $ex"; return; }
    got=$("$TMP/${ex}_l")
    [ "$got" = "$want" ] && pass "LLVM $ex -> $got" || fail "LLVM $ex -> $got, want $want"
}

run_mlir() {
    ex=$1; want=$2; host=${3:-}
    if [ ! -x "$LLVM_BIN/mlir-opt" ] || [ ! -x "$LLVM_BIN/mlir-translate" ] || [ ! -x "$LLVM_BIN/llc" ]; then
        skip "MLIR $ex (mlir-opt/mlir-translate/llc not found in $LLVM_BIN)"
        return
    fi
    $CELL emit --target=mlir "examples/$ex.cell" > "$TMP/$ex.mlir" 2>/dev/null || { fail "mlir emit $ex"; return; }
    pipeline=$(mlir_pipeline "$TMP/$ex.mlir")
    [ -n "$pipeline" ] || { fail "mlir $ex: emitted MLIR carries no '// lower with:' line"; return; }
    # Unquoted on purpose: $pipeline is a list of flags and must split.
    "$LLVM_BIN/mlir-opt" "$TMP/$ex.mlir" $pipeline \
        -o "$TMP/${ex}_low.mlir" 2>/dev/null || { fail "mlir-opt $ex"; return; }
    "$LLVM_BIN/mlir-translate" --mlir-to-llvmir "$TMP/${ex}_low.mlir" -o "$TMP/${ex}_m.ll" 2>/dev/null \
        || { fail "mlir-translate $ex"; return; }
    "$LLVM_BIN/llc" -filetype=obj "$TMP/${ex}_m.ll" -o "$TMP/${ex}_m.o" 2>/dev/null || { fail "llc $ex"; return; }
    # $host is deliberately unquoted: empty means no extra source.
    cc -I runtime "$TMP/${ex}_m.o" "$TMP/drv.c" $host "$TMP/rt.o" -o "$TMP/${ex}_m" 2>/dev/null || { fail "mlir link $ex"; return; }
    got=$("$TMP/${ex}_m")
    [ "$got" = "$want" ] && pass "MLIR $ex -> $got" || fail "MLIR $ex -> $got, want $want"
}

mkdir -p "$TMP/modules"

# hello uses a struct; backends is scalar-only and is the cross-backend
# agreement case; loops covers while/break/continue.
for pair in "hello 42" "backends 24" "loops 55" "loop 21" "labels 227" "string_unicode 1414" "modules/main 43"; do
    set -- $pair
    run_c "$1" "$2"
    run_llvm "$1" "$2"
    run_mlir "$1" "$2"
done

# Linkage is measured by an independent C host, not inferred from emitted
# text. No Cell main is emitted, leaving the host as the sole entry point.
printf 'use geo\npub fn probe() -> Int { return geo.area(geo.Point { x: 21 }) }\n' > "$TMP/module_link.cell"
module_hosts=yes
for visibility in public private; do
    if ! cc -std=c11 -Wall -Wextra -Werror -c "examples/modules/${visibility}_link_host.c" -o "$TMP/module_${visibility}_host.o" > "$TMP/module_${visibility}_host.log" 2>&1; then
        fail "module $visibility linkage host did not compile"
        module_hosts=no
    fi
done
if [ "$module_hosts" = yes ]; then
    if "$CELL" emit --module-root examples/modules "$TMP/module_link.cell" > "$TMP/module_link.c" 2> "$TMP/module_link_c.err" \
        && cc -std=c11 -Wall -Wextra -Werror -I runtime -c "$TMP/module_link.c" -o "$TMP/module_link_c.o" > "$TMP/module_link_c.log" 2>&1; then
        module_private_link_verdict "$TMP/module_link_c.o" "$TMP/module_public_host.o" "$TMP/module_private_host.o" C
    else
        fail "C module linkage object did not emit/compile"
    fi
    if "$CELL" emit --target=llvm --module-root examples/modules "$TMP/module_link.cell" > "$TMP/module_link.ll" 2> "$TMP/module_link_llvm.err" \
        && cc -Wno-override-module -x ir -c "$TMP/module_link.ll" -o "$TMP/module_link_l.o" > "$TMP/module_link_l.log" 2>&1; then
        module_private_link_verdict "$TMP/module_link_l.o" "$TMP/module_public_host.o" "$TMP/module_private_host.o" LLVM
    else
        fail "LLVM module linkage object did not emit/compile"
    fi
    if [ -x "$LLVM_BIN/mlir-opt" ] && [ -x "$LLVM_BIN/mlir-translate" ] && [ -x "$LLVM_BIN/llc" ]; then
        if "$CELL" emit --target=mlir --module-root examples/modules "$TMP/module_link.cell" > "$TMP/module_link.mlir" 2> "$TMP/module_link_mlir.err"; then
            pipeline=$(mlir_pipeline "$TMP/module_link.mlir")
            if [ -n "$pipeline" ] \
                && mlir_to_llvm "$TMP/module_link.mlir" "$pipeline" "$TMP/module_link_low.mlir" "$TMP/module_link_m.ll" "$TMP/module_link_m" \
                && "$LLVM_BIN/llc" -filetype=obj "$TMP/module_link_m.ll" -o "$TMP/module_link_m.o" > "$TMP/module_link_m.log" 2>&1; then
                module_private_link_verdict "$TMP/module_link_m.o" "$TMP/module_public_host.o" "$TMP/module_private_host.o" MLIR
            else
                fail "MLIR module linkage object did not lower/translate/compile"
            fi
        else
            fail "MLIR module linkage object did not emit"
        fi
    else
        skip "MLIR module linkage (backend tools unavailable)"
    fi
fi

# arc is C only: the LLVM and MLIR backends refuse `arc` outright, which the
# agreement section above already checks. 13 is a refcount measurement, not
# arithmetic: `observe` returns the strong count it was handed (3 both times,
# the original plus the `alias` handle plus that call's own retain), and
# `inspect` returns the borrowed view's length, 7. A missing call-site retain
# reads 2 and prints 11; a retain wrongly inserted for the `shared` call
# would not change the number but would leak, so run this under `leaks` when
# changing the retain rules, not only under this equality.
run_c_host arc 13 examples/arc_host.c

# owned_string runs through ALL THREE backends since IR String step (a)
# (2026-09-17). Until then it was C only: the LLVM and MLIR backends refused
# every `str` -> owning-`String` conversion. hir.lower now inserts a call to
# cell_string_from_str (a real runtime symbol) at each position, so both IR
# backends make the same copy C does. They still free nothing, which stage 7
# pins; stage 10 compares the helper's declaration against C's.
#
# 44 is 2+3+4+5+6+7+8+9, the byte length of each of the EIGHT positions where
# a borrowed view meets a declared owning `String`. Six of those were the
# recorded defect; the seventh and eighth are a value-slot `match` arm at a
# `let` and at a `return`, which no list of positions predicted. A conversion
# that produced an empty or a mis-sized value moves this number rather than
# passing quietly, and the emitted code would still compile.
#
# Stage 9 is the other half for C: its host FREES the `owned` argument, so a
# caller that passed a borrowed view of a string literal frees a non-heap
# pointer and AddressSanitizer says so. Compiling was never the hard part for
# this defect. Stage 9 builds C only; the LLVM build was run under ASan by
# hand for step (a) and exited 0.
run_c_host owned_string 44 examples/owned_string_host.c
run_llvm owned_string 44 examples/owned_string_host.c
run_mlir owned_string 44 examples/owned_string_host.c

# ir_index runs through ALL THREE backends since IR step (b) (2026-09-22):
# an index is a call to the same bounds-checked runtime reader C calls, so
# every reader (String, [Byte], [Int], [Int32], [Float], [Bool]) and every
# base form measured in the step (b) spec answers identically. 1838 is
# computed by hand in the example; a reader bound with the wrong ABI or
# stride moves it. The host builds the four lists no Cell constructor can.
run_c_host ir_index 1838 examples/ir_index_host.c
run_llvm ir_index 1838 examples/ir_index_host.c
run_mlir ir_index 1838 examples/ir_index_host.c

# IR step (d): all five scalar list builders, indexed reads, a return,
# owned argument, reassignment and loop-local storage.
run_c index 1142125
run_llvm index 1142125
run_mlir index 1142125
run_c ir_list_literal 15157
run_llvm ir_list_literal 15157
run_mlir ir_list_literal 15157
run_c_host ir_list_order 246 examples/ir_list_order_host.c
run_llvm ir_list_order 246 examples/ir_list_order_host.c
run_mlir ir_list_order 246 examples/ir_list_order_host.c

# This C host compares signed returns directly. A round trip through narrow
# storage can mask a missing extension on Apple arm64.
run_c_host narrow_abi 42 examples/narrow_abi_host.c
run_llvm narrow_abi 42 examples/narrow_abi_host.c
run_mlir narrow_abi 42 examples/narrow_abi_host.c
run_c_host wide_literals 42 examples/wide_literals_host.c
run_llvm wide_literals 42 examples/wide_literals_host.c
run_mlir wide_literals 42 examples/wide_literals_host.c

# A compiler driver can supply the host layout and hide a missing i64
# alignment. Optimize the emitted module directly before native codegen.
check_optimized_literals() {
    label=$1
    input=$2
    shift 2
    dest="$TMP/optimized_$label"
    if [ ! -x "$LLVM_BIN/opt" ] || [ ! -x "$LLVM_BIN/llc" ]; then
        skip "optimized $label wide_literals (opt or llc missing in $LLVM_BIN)"
        return
    fi
    if ! "$LLVM_BIN/opt" -O2 "$input" -o "$dest.bc" ||
       ! "$LLVM_BIN/llc" -O2 -filetype=obj "$dest.bc" -o "$dest.o" ||
       ! cc -I runtime "$dest.o" "$@" examples/wide_literals_host.c "$TMP/rt.o" -o "$dest"; then
        fail "optimized $label wide_literals build"
        return
    fi
    if got=$("$dest") && [ "$got" = 42 ]; then
        pass "optimized $label wide_literals -> $got"
    else
        fail "optimized $label wide_literals returned '$got', want 42 with exit 0"
    fi
}
check_optimized_literals LLVM "$TMP/wide_literals.ll"
if [ -x "$LLVM_BIN/mlir-opt" ] && [ -x "$LLVM_BIN/mlir-translate" ]; then
    check_optimized_literals MLIR "$TMP/wide_literals_m.ll" "$TMP/drv.c"
fi

# String drop slice: answers across all backends before the leak assertions.
run_c ir_string_exits 8000
run_llvm ir_string_exits 8000
run_mlir ir_string_exits 8000
run_c ir_string_discard 1000
run_llvm ir_string_discard 1000
run_mlir ir_string_discard 1000
run_c ir_string_labels 4000
run_llvm ir_string_labels 4000
run_mlir ir_string_labels 4000

# -------------------------------------------------------------- 7. leaks --
# THESE FIXTURES ASSERT LEAKS THAT CURRENTLY EXIST. Read this script's header
# comment (stage 7) before touching anything below: a fixture failing because
# its count moved is reporting a real change in codegen, in either direction,
# and the fix belongs in src/ or in the pinned constant plus
# docs/OWNERSHIP.md, never in loosening this stage.
printf '\n== leaks (docs/OWNERSHIP.md R11 disclosed gaps) ==\n'
if ! command -v leaks > /dev/null 2>&1; then
    skip "leaks stage entirely (macOS 'leaks' tool not found; R11's disclosed gaps were NOT checked this run)"
else
    # Same shape as run_c_host: emit, compile, link against the real runtime
    # (plus an optional host for a bodyless declaration), except the fixture
    # is RUN under `leaks -atExit` and the verdict is a leak COUNT rather than
    # stdout. `host` may be empty; when it is not, the same "isolate the ABI
    # boundary in a hand-written C file" reasoning documented on run_c_host
    # applies (examples/leaks/unbound_shared_temp.cell reuses
    # examples/arc_host.c's existing `cell_inspect` rather than duplicating it).
    #
    # Two things differ from run_c_host, both forced by the header trap note
    # on `leaks -atExit` under-counting:
    #   * The emitted C is compiled as its OWN object with
    #     `-Dmain=cell_program_main`, and examples/leaks/leak_host.c supplies
    #     the real `main`, which runs the program and then clobbers the stack
    #     so the conservative scan cannot find a stale pointer to the last
    #     iteration's boxes. One `cc` line over every source would rename the
    #     host's `main` too and leave no entry point, hence the separate steps.
    #   * examples/leaks/malloc_counter.h is `-include`d into the emitted C,
    #     the runtime, and any host, and malloc_counter.c (compiled WITHOUT
    #     the header, see its comment) prints ALLOC/FREE/LIVE to stderr at
    #     exit. LIVE is a count of blocks never freed that owes nothing to a
    #     stack scan, and the fixture passes only when `leaks` AND LIVE both
    #     equal the pin, so a re-pin can never again rest on one witness.
    # The shared objects are built once, before the first fixture.
    LEAKCC="cc -I runtime -I examples/leaks"
    leak_shared_ok=1
    $LEAKCC -c examples/leaks/malloc_counter.c -o "$TMP/leak_counter.o" 2>/dev/null \
        || { fail "leaks: C compile examples/leaks/malloc_counter.c"; leak_shared_ok=0; }
    $LEAKCC -c examples/leaks/leak_host.c -o "$TMP/leak_host.o" 2>/dev/null \
        || { fail "leaks: C compile examples/leaks/leak_host.c"; leak_shared_ok=0; }
    $LEAKCC -include examples/leaks/malloc_counter.h -c runtime/cell_rt.c -o "$TMP/leak_rt.o" 2>/dev/null \
        || { fail "leaks: C compile runtime/cell_rt.c with the malloc counter"; leak_shared_ok=0; }
    # `src` is optional and defaults to the fixture of the same name, so a
    # corpus example (owned_string) can be measured without a copy here.
    run_c_leaks() {
        ex=$1; host=$2; want=$3; note=$4; src=${5:-examples/leaks/$ex.cell}
        [ "$leak_shared_ok" -eq 1 ] || { fail "leaks $ex: shared objects did not build"; return; }
        $CELL emit "$src" > "$TMP/leak_$ex.c" 2>/dev/null \
            || { fail "leaks: C emit $ex"; return; }
        $LEAKCC -include examples/leaks/malloc_counter.h -Dmain=cell_program_main \
            -c "$TMP/leak_$ex.c" -o "$TMP/leak_$ex.o" 2>/dev/null \
            || { fail "leaks: C compile $ex"; return; }
        host_obj=""
        if [ -n "$host" ]; then
            host_obj="$TMP/leak_${ex}_host.o"
            $LEAKCC -include examples/leaks/malloc_counter.h -c "$host" -o "$host_obj" 2>/dev/null \
                || { fail "leaks: C compile $host for $ex"; return; }
        fi
        # $host_obj is deliberately unquoted: empty means no extra object.
        cc "$TMP/leak_$ex.o" "$TMP/leak_host.o" "$TMP/leak_rt.o" "$TMP/leak_counter.o" $host_obj \
            -o "$TMP/leak_$ex" 2>/dev/null \
            || { fail "leaks: C link $ex"; return; }
        got=$(leaks -atExit -- "$TMP/leak_$ex" 2>"$TMP/leak_$ex.stderr" | read_leak_count)
        live=$(sed -n 's/^MALLOC_COUNTER ALLOC=[0-9]* FREE=[0-9]* LIVE=\([0-9][0-9]*\)$/\1/p' "$TMP/leak_$ex.stderr" | tail -1)
        if [ -z "$got" ]; then
            fail "leaks $ex: could not parse a leak count from 'leaks -atExit' output"
            return
        fi
        if [ -z "$live" ]; then
            fail "leaks $ex: the malloc counter printed no MALLOC_COUNTER line (was examples/leaks/malloc_counter.c linked and its atexit handler reached?)"
            return
        fi
        if [ "$got" -eq "$want" ] && [ "$live" -eq "$want" ]; then
            pass "leaks $ex -> $got leaks, counter LIVE=$live (pinned, $note)"
        elif [ "$got" -ne "$live" ]; then
            fail "leaks $ex -> leaks=$got but counter LIVE=$live, want $want for both (the two witnesses DISAGREE: that is a measurement problem in examples/leaks/leak_host.c or malloc_counter.c, not a codegen change; do not re-pin)"
        else
            fail "leaks $ex -> $got leaks, counter LIVE=$live, want $want (pinned $note; both witnesses agree, so this is real: a DROP means the R11 gap closed and the constant plus docs/OWNERSHIP.md need updating; a RISE, or any leak in a previously clean fixture, means codegen regressed)"
        fi
    }

    run_c_leaks param_never_released "" "$LEAK_PARAM_NEVER_RELEASED" "R11 row 1, CLOSED 2026-09-16"
    run_c_leaks struct_arc_field "" "$LEAK_STRUCT_ARC_FIELD" "R11 row 2, CLOSED 2026-09-15"
    run_c_leaks unbound_shared_temp examples/arc_host.c "$LEAK_UNBOUND_SHARED_TEMP" "R11 row 3, CLOSED @ 460b9a3"
    run_c_leaks block_scoped_local "" "$LEAK_BLOCK_SCOPED_LOCAL" "R11 row 4, CLOSED 2026-09-15"
    run_c_leaks reassigned_var "" "$LEAK_REASSIGNED_VAR" "R11 row 5, CLOSED 2026-09-15"
    run_c_leaks reassigned_owned_var "" "$LEAK_REASSIGNED_OWNED_VAR" "owned twin of row 5, CLOSED 2026-09-16"
    run_c_leaks owned_scalar_wrappers "" "$LEAK_OWNED_SCALAR_WRAPPERS" "scalar Result/optional own nothing, 2026-09-17"
    run_c_leaks revived_var "" "$LEAK_REVIVED_VAR" "R16 revival leak, CLOSED 2026-09-16"
    run_c_leaks value_block_local "" "$LEAK_VALUE_BLOCK_LOCAL" "R11 value-position block residual, CLOSED 2026-09-15"
    run_c_leaks partial_move_field "" "$LEAK_PARTIAL_MOVE_FIELD" "partial-move residual, CLOSED 2026-09-16"
    run_c_leaks arc_box_move "" "$LEAK_ARC_BOX_MOVE" "R10 move-into-arc at let, return, assignment, call argument and struct-literal field, implemented 2026-09-16"
    run_c_leaks branch_move "" "$LEAK_BRANCH_MOVE" "R16 residual 1, CLOSED 2026-09-16 by branch-end releases; 501 -> 0"
    run_c_leaks loop_jump_revival "" "$LEAK_LOOP_JUMP_REVIVAL" "R16 residual 2, CLOSED 2026-09-16 by jump releases; 1000 -> 0"
    run_c_leaks value_block_revival "" "$LEAK_VALUE_BLOCK_REVIVAL" "R16 residual 3, CLOSED 2026-09-16 by value-block-end releases; 1000 -> 0"
    run_c_leaks revived_record "" "$LEAK_REVIVED_RECORD" "R16 residual 4, CLOSED 2026-09-16 by record-revival admission; 1000 -> 0"
    run_c_leaks loop_cross "" "$LEAK_LOOP_CROSS" "R16 residual outer-while-var, CLOSED 2026-09-16 by after_loop releases; 1000 -> 0"
    run_c_leaks skip_revival_break "" "$LEAK_SKIP_REVIVAL_BREAK" "R16 residual skip-revival break, CLOSED 2026-09-17 by after_loop_skip releases; 500 -> 0"
    run_c_leaks return_in_loop "" "$LEAK_RETURN_IN_LOOP" "R16 residual return inside a loop, CLOSED 2026-09-17 by live return records in accepted loops; 500 -> 0"
    run_c_leaks ir_return_in_loop "" "$LEAK_IR_RETURN_IN_LOOP_C" "return after revival always leaves the loop, 2026-09-30"
    run_c_leaks ir_after_loop "" "$LEAK_IR_AFTER_LOOP_C" "revived owner declared before the loop, released after it, 2026-09-30"
    run_c_leaks ir_skip_revival "" "$LEAK_IR_SKIP_REVIVAL_C" "skip-revival break jumps past the after-loop release, 2026-09-30"
    run_c_leaks ir_unmoved_while "" "$LEAK_IR_UNMOVED_WHILE_C" "unmoved owner in a function whose body contains a while, 2026-09-30"
    run_c_leaks ir_branch_field "" "$LEAK_IR_BRANCH_FIELD_C" "kept String field at the branch end; sibling freed at scope end, 2026-09-30"
    run_c_leaks ir_nested_field "" "$LEAK_IR_NESTED_FIELD_C" "nested record sibling freed at scope end, 2026-09-30"
    run_c_leaks ir_block_record "" "$LEAK_IR_BLOCK_RECORD_C" "record declared inside a block freed at that block's end, 2026-09-30"
    run_c_leaks ir_param_record "" "$LEAK_IR_PARAM_RECORD_C" "owned record parameter freed at function end, 2026-09-30"
    run_c_leaks ir_branch_nested "" "$LEAK_IR_BRANCH_NESTED_C" "kept nested String field freed at the branch end, 2026-09-30"
    run_c_leaks owned_string_result "" "$LEAK_OWNED_STRING_RESULT" "owning String Ok, 2026-09-17"
    run_c_leaks owned_string_err "" "$LEAK_OWNED_STRING_ERR" "owning String Err and both sides, 2026-09-17"
    run_c_leaks owned_string_optional "" "$LEAK_OWNED_STRING_OPTIONAL" "owning String?, 2026-09-17"
    run_c_leaks frozen_owners "" "$LEAK_FROZEN_OWNERS" "owners made from compile-time values, 2026-12-23"
    run_c_leaks discarded_result "" "$LEAK_DISCARDED_RESULT" "discarded owned String results, CLOSED 2026-09-21; 2000 -> 0"
    run_c_leaks field_store_old "" "$LEAK_FIELD_STORE_OLD" "field store releases the old value, CLOSED 2026-09-21"
    run_c_leaks match_string_temp "" "$LEAK_MATCH_STRING_TEMP" "match on an owned String temporary, CLOSED 2026-09-17; 4997 -> 0"
    run_c_leaks early_return "" "$LEAK_EARLY_RETURN" "early exits keep moves out of the merge, 2026-09-17; regression pin"
    run_c_leaks partial_nested_field "" "$LEAK_PARTIAL_NESTED_FIELD" "R16 residual nested partial field, CLOSED 2026-09-16 by recursive emitPartialRecordDrop; 1000 -> 0"
    run_c_leaks branch_field "" "$LEAK_BRANCH_FIELD" "R16 residual 1 at field granularity, CLOSED 2026-09-16 by branch-end field releases; 1000 -> 0"
    run_c_leaks field_revival "" "$LEAK_FIELD_REVIVAL" "R16 residual field revival, CLOSED 2026-09-16 by retracting the revived path from fieldWasMoved; 1000 -> 0"

    # THE IR BACKENDS INSERT NO DROPS (found 2026-09-17). Stages 7 and 9 used
    # to build C only, so an owned String that LLVM or MLIR accepts and never
    # frees was invisible here while stage 8 reported agreement. These rows
    # pin that leak. ONE witness only: the malloc counter, linked into the IR
    # object beside the counted runtime. `leaks -atExit` needs leak_host.c's
    # renamed `main`, which an IR object cannot take (LLVM emits its own
    # `main`; MLIR emits `cell_main` for the driver). A DROP in an IR pin
    # means an IR drop pass landed: update the pin and docs/OWNERSHIP.md
    # together; a RISE is a regression. The C row keeps both witnesses.
    # `src` and `host` are optional, as in run_c_leaks. A host is compiled
    # with the malloc counter included, so its allocations and frees count.
    run_ir_leaks() {
        ex=$1; backend=$2; want=$3; note=$4; src=${5:-examples/leaks/$ex.cell}; host=${6:-}
        [ "$leak_shared_ok" -eq 1 ] || { fail "ir leaks $ex: shared objects did not build"; return; }
        host_obj=""
        if [ -n "$host" ]; then
            host_obj="$TMP/irleak_${ex}_host.o"
            $LEAKCC -include examples/leaks/malloc_counter.h -c "$host" -o "$host_obj" 2>/dev/null \
                || { fail "ir leaks: C compile $host for $ex"; return; }
        fi
        case "$backend" in
            llvm)
                $CELL emit --target=llvm "$src" > "$TMP/irleak_$ex.ll" 2>/dev/null \
                    || { fail "ir leaks: llvm emit $ex"; return; }
                cc -Wno-override-module -x ir "$TMP/irleak_$ex.ll" -c -o "$TMP/irleak_${ex}_l.o" 2>/dev/null \
                    || { fail "ir leaks: llvm compile $ex"; return; }
                # $host_obj is deliberately unquoted: empty means no extra object.
                cc "$TMP/irleak_${ex}_l.o" "$TMP/leak_rt.o" "$TMP/leak_counter.o" $host_obj -o "$TMP/irleak_${ex}_l" 2>/dev/null \
                    || { fail "ir leaks: llvm link $ex"; return; }
                bin="$TMP/irleak_${ex}_l" ;;
            mlir)
                if [ ! -x "$LLVM_BIN/mlir-opt" ]; then
                    skip "ir leaks $ex (mlir-opt not found in $LLVM_BIN)"; return
                fi
                $CELL emit --target=mlir "$src" > "$TMP/irleak_$ex.mlir" 2>/dev/null \
                    || { fail "ir leaks: mlir emit $ex"; return; }
                pipeline=$(mlir_pipeline "$TMP/irleak_$ex.mlir")
                [ -n "$pipeline" ] || { fail "ir leaks: mlir $ex carries no '// lower with:' line"; return; }
                # Unquoted on purpose: $pipeline is a list of flags and must split.
                "$LLVM_BIN/mlir-opt" "$TMP/irleak_$ex.mlir" $pipeline -o "$TMP/irleak_${ex}_low.mlir" 2>/dev/null \
                    || { fail "ir leaks: mlir-opt $ex"; return; }
                "$LLVM_BIN/mlir-translate" --mlir-to-llvmir "$TMP/irleak_${ex}_low.mlir" -o "$TMP/irleak_${ex}_m.ll" 2>/dev/null \
                    || { fail "ir leaks: mlir-translate $ex"; return; }
                "$LLVM_BIN/llc" -filetype=obj "$TMP/irleak_${ex}_m.ll" -o "$TMP/irleak_${ex}_m.o" 2>/dev/null \
                    || { fail "ir leaks: llc $ex"; return; }
                cc "$TMP/irleak_${ex}_m.o" "$TMP/drv.c" "$TMP/leak_rt.o" "$TMP/leak_counter.o" $host_obj -o "$TMP/irleak_${ex}_m" 2>/dev/null \
                    || { fail "ir leaks: mlir link $ex"; return; }
                bin="$TMP/irleak_${ex}_m" ;;
        esac
        "$bin" > /dev/null 2> "$TMP/irleak_${ex}_$backend.stderr" \
            || { fail "ir leaks $ex ($backend): program exited unsuccessfully"; return; }
        live=$(sed -n 's/^MALLOC_COUNTER ALLOC=[0-9]* FREE=[0-9]* LIVE=\([0-9][0-9]*\)$/\1/p' "$TMP/irleak_${ex}_$backend.stderr" | tail -1)
        if [ -z "$live" ]; then
            fail "ir leaks $ex ($backend): the malloc counter printed no MALLOC_COUNTER line"
        elif [ "$live" -eq "$want" ]; then
            pass "ir leaks $ex ($backend) -> counter LIVE=$live (pinned, one witness, $note)"
        else
            fail "ir leaks $ex ($backend) -> counter LIVE=$live, want $want (pinned $note; a DROP means an IR drop pass landed, a RISE is a regression)"
        fi
    }

    for borrow_fixture in unbound_list_temp borrow_list_temp; do
        case "$borrow_fixture" in
            unbound_list_temp) borrow_src=examples/leaks/unbound_list_temp.cell; allocated=2000 ;;
            borrow_list_temp) borrow_src=examples/borrow_list_temp.cell; allocated=15 ;;
        esac
        run_c_leaks "$borrow_fixture" "" "$LEAK_UNBOUND_LIST_TEMP" "temporary list borrows" "$borrow_src"
        run_ir_leaks "$borrow_fixture" llvm "$LEAK_UNBOUND_LIST_TEMP" "temporary list borrows" "$borrow_src"
        run_ir_leaks "$borrow_fixture" mlir "$LEAK_UNBOUND_LIST_TEMP" "temporary list borrows" "$borrow_src"
        for report in "$TMP/leak_$borrow_fixture.stderr" "$TMP/irleak_${borrow_fixture}_llvm.stderr" "$TMP/irleak_${borrow_fixture}_mlir.stderr"; do
            [ -f "$report" ] || continue  # Missing tools and failed runs report above.
            grep -Fxq "MALLOC_COUNTER ALLOC=$allocated FREE=$allocated LIVE=0" "$report" \
                || fail "leaks $(basename "$report"): expected $allocated balanced allocations"
        done
    done

    # New String witnesses; existing disclosed-leak constants are unchanged.
    for string_slice in ir_string_exits ir_string_discard ir_string_labels; do
        run_c_leaks "$string_slice" "" 0 "String exit slice, 2026-10-09" "examples/$string_slice.cell"
        run_ir_leaks "$string_slice" llvm 0 "String exit slice, 2026-10-09" "examples/$string_slice.cell"
        run_ir_leaks "$string_slice" mlir 0 "String exit slice, 2026-10-09" "examples/$string_slice.cell"
    done
    run_c_leaks ir_owned_string "" "$LEAK_IR_OWNED_STRING_C" "three direct String owners and a call replacement, 2026-09-24"
    run_ir_leaks ir_owned_string llvm "$LEAK_IR_OWNED_STRING_LLVM" "call replacement and terminal scalar-return cleanup, 2026-09-24"
    run_ir_leaks ir_owned_string mlir "$LEAK_IR_OWNED_STRING_MLIR" "call replacement and terminal scalar-return cleanup, 2026-09-24"
    run_c_leaks ir_string_conversion "" "$LEAK_IR_STRING_CONVERSION_C" "C frees every converted String, 2026-09-17"
    run_ir_leaks ir_string_conversion llvm "$LEAK_IR_STRING_CONVERSION_LLVM" "terminal scalar-return cleanup plus the record field at scope end, 2026-09-30"
    run_ir_leaks ir_string_conversion mlir "$LEAK_IR_STRING_CONVERSION_MLIR" "terminal scalar-return cleanup plus the record field at scope end, 2026-09-30"
    run_c_leaks owned_string examples/owned_string_host.c "$LEAK_OWNED_STRING_C" "owned String conversions and final call" examples/owned_string.cell
    run_ir_leaks owned_string llvm "$LEAK_OWNED_STRING_LLVM" "owned String conversions and final call" examples/owned_string.cell examples/owned_string_host.c
    run_ir_leaks owned_string mlir "$LEAK_OWNED_STRING_MLIR" "owned String conversions and final call" examples/owned_string.cell examples/owned_string_host.c
    for setter in exclusive_aggregates exclusive_replace exclusive_empty exclusive_spellings exclusive_conditional exclusive_guarded; do
        setter_src=examples/$setter.cell
        setter_host=""
        case "$setter" in
            exclusive_aggregates)
                setter_host=examples/exclusive_aggregates_host.c
                setter_live=$LEAK_EXCLUSIVE_AGGREGATES
                setter_alloc=4 ;;
            exclusive_replace)
                setter_live=$LEAK_EXCLUSIVE_REPLACE
                setter_alloc=6 ;;
            exclusive_empty)
                setter_live=$LEAK_EXCLUSIVE_EMPTY
                setter_alloc=5 ;;
            exclusive_spellings)
                setter_live=$LEAK_EXCLUSIVE_SPELLINGS
                setter_alloc=12 ;;
            exclusive_conditional)
                setter_src=examples/leaks/$setter.cell
                setter_live=$LEAK_EXCLUSIVE_CONDITIONAL
                setter_alloc=3 ;;
            exclusive_guarded)
                setter_live=$LEAK_EXCLUSIVE_GUARDED
                setter_alloc=7 ;;
        esac
        run_c_leaks "$setter" "$setter_host" "$setter_live" "exclusive replacement" "$setter_src"
        setter_answer=$("$TMP/leak_$setter" 2>"$TMP/leak_$setter.answer.err")
        setter_status=$?
        check_fixture_answer "$setter_src" "counter-instrumented C" "$setter_status" "$setter_answer"
        run_ir_leaks "$setter" llvm "$setter_live" "exclusive replacement" "$setter_src" "$setter_host"
        run_ir_leaks "$setter" mlir "$setter_live" "exclusive replacement" "$setter_src" "$setter_host"
        for report in "$TMP/leak_$setter.stderr" "$TMP/irleak_${setter}_llvm.stderr" "$TMP/irleak_${setter}_mlir.stderr"; do
            [ -f "$report" ] || continue  # Missing tools and failed runs report above.
            grep -Fxq "MALLOC_COUNTER ALLOC=$setter_alloc FREE=$((setter_alloc - setter_live)) LIVE=$setter_live" "$report" \
                || fail "leaks $(basename "$report"): expected $setter_alloc allocations, $setter_live live"
        done
    done
    run_c_leaks ir_list_index examples/ir_index_host.c "$LEAK_IR_LIST_INDEX_C" "two host lists and a String released at terminal return, 2026-09-24"
    run_ir_leaks ir_list_index llvm "$LEAK_IR_LIST_INDEX_LLVM" "terminal scalar-return cleanup releases two lists and a String, 2026-09-24" examples/leaks/ir_list_index.cell examples/ir_index_host.c
    run_ir_leaks ir_list_index mlir "$LEAK_IR_LIST_INDEX_MLIR" "terminal scalar-return cleanup releases two lists and a String, 2026-09-24" examples/leaks/ir_list_index.cell examples/ir_index_host.c
    run_c_leaks ir_list_literal "" "$LEAK_IR_LIST_LITERAL_C" "scalar list construction, scratch non-owner, 2026-09-24"
    run_ir_leaks ir_list_literal llvm "$LEAK_IR_LIST_LITERAL_LLVM" "five scalar lists released after a terminal scalar return, 2026-09-24"
    run_ir_leaks ir_list_literal mlir "$LEAK_IR_LIST_LITERAL_MLIR" "five scalar lists released after a terminal scalar return, 2026-09-24"
    run_c_leaks ir_fallthrough_string "" "$LEAK_IR_FALLTHROUGH_STRING_C" "simple fallthrough owned String cleanup, 2026-09-24"
    run_ir_leaks ir_fallthrough_string llvm "$LEAK_IR_FALLTHROUGH_STRING_LLVM" "shared HIR String drop at simple fallthrough, 2026-09-24"
    run_ir_leaks ir_fallthrough_string mlir "$LEAK_IR_FALLTHROUGH_STRING_MLIR" "shared HIR String drop at simple fallthrough, 2026-09-24"
    run_c_leaks ir_reassign_string "" "$LEAK_IR_REASSIGN_STRING_C" "straight-line owned String replacement, 2026-09-24"
    run_ir_leaks ir_reassign_string llvm "$LEAK_IR_REASSIGN_STRING_LLVM" "shared HIR String replacement cleanup, 2026-09-24"
    run_ir_leaks ir_reassign_string mlir "$LEAK_IR_REASSIGN_STRING_MLIR" "shared HIR String replacement cleanup, 2026-09-24"
    run_c_leaks ir_fallthrough_list "" "$LEAK_IR_FALLTHROUGH_LIST_C" "five scalar list owners at straight-line fallthrough, 2026-09-24"
    run_ir_leaks ir_fallthrough_list llvm "$LEAK_IR_FALLTHROUGH_LIST_LLVM" "shared HIR scalar-list release at straight-line fallthrough, 2026-09-24"
    run_ir_leaks ir_fallthrough_list mlir "$LEAK_IR_FALLTHROUGH_LIST_MLIR" "shared HIR scalar-list release at straight-line fallthrough, 2026-09-24"
    run_c_leaks labelled_break "" "$LEAK_LABELLED_BREAK_C" "FLOW-03 break :outer releases the outer and inner bodies' locals, 2026-09-22"
    run_ir_leaks ir_return_in_loop llvm "$LEAK_IR_RETURN_IN_LOOP_LLVM" "HIR releases owners live at a return inside a loop, 2026-09-30"
    run_ir_leaks ir_return_in_loop mlir "$LEAK_IR_RETURN_IN_LOOP_MLIR" "HIR releases owners live at a return inside a loop, 2026-09-30"
    run_ir_leaks ir_after_loop llvm "$LEAK_IR_AFTER_LOOP_LLVM" "HIR releases a revived owner once after the loop, 2026-09-30"
    run_ir_leaks ir_after_loop mlir "$LEAK_IR_AFTER_LOOP_MLIR" "HIR releases a revived owner once after the loop, 2026-09-30"
    run_ir_leaks ir_skip_revival llvm "$LEAK_IR_SKIP_REVIVAL_LLVM" "a skip-revival break jumps past the after-loop release, 2026-09-30"
    run_ir_leaks ir_skip_revival mlir "$LEAK_IR_SKIP_REVIVAL_MLIR" "a skip-revival break jumps past the after-loop release, 2026-09-30"
    run_ir_leaks ir_unmoved_while llvm "$LEAK_IR_UNMOVED_WHILE_LLVM" "HIR releases an unmoved owner at function end beside a while, 2026-09-30"
    run_ir_leaks ir_unmoved_while mlir "$LEAK_IR_UNMOVED_WHILE_MLIR" "HIR releases an unmoved owner at function end beside a while, 2026-09-30"
    run_ir_leaks ir_branch_field llvm "$LEAK_IR_BRANCH_FIELD_LLVM" "HIR releases the kept field at the branch end and the sibling at scope end, 2026-09-30"
    run_ir_leaks ir_branch_field mlir "$LEAK_IR_BRANCH_FIELD_MLIR" "HIR releases the kept field at the branch end and the sibling at scope end, 2026-09-30"
    run_ir_leaks ir_nested_field llvm "$LEAK_IR_NESTED_FIELD_LLVM" "HIR releases a nested record's remaining leaves at scope end, 2026-09-30"
    run_ir_leaks ir_nested_field mlir "$LEAK_IR_NESTED_FIELD_MLIR" "HIR releases a nested record's remaining leaves at scope end, 2026-09-30"
    run_ir_leaks ir_block_record llvm "$LEAK_IR_BLOCK_RECORD_LLVM" "HIR releases a block-local record's fields at the block end, 2026-09-30"
    run_ir_leaks ir_block_record mlir "$LEAK_IR_BLOCK_RECORD_MLIR" "HIR releases a block-local record's fields at the block end, 2026-09-30"
    run_ir_leaks ir_param_record llvm "$LEAK_IR_PARAM_RECORD_LLVM" "HIR releases an owned record parameter's fields at function end, 2026-09-30"
    run_ir_leaks ir_param_record mlir "$LEAK_IR_PARAM_RECORD_MLIR" "HIR releases an owned record parameter's fields at function end, 2026-09-30"
    run_ir_leaks ir_branch_nested llvm "$LEAK_IR_BRANCH_NESTED_LLVM" "HIR releases a kept nested String field at the branch end, 2026-09-30"
    run_ir_leaks ir_branch_nested mlir "$LEAK_IR_BRANCH_NESTED_MLIR" "HIR releases a kept nested String field at the branch end, 2026-09-30"
    run_ir_leaks labelled_break llvm "$LEAK_LABELLED_BREAK_LLVM" "FLOW-03 break :outer; HIR loop-exit releases, 2026-09-29"
    run_ir_leaks labelled_break mlir "$LEAK_LABELLED_BREAK_MLIR" "FLOW-03 break :outer; HIR loop-exit releases, 2026-09-29"
    run_c_leaks labelled_continue "" "$LEAK_LABELLED_CONTINUE_C" "FLOW-03 continue :outer releases the outer and inner bodies' locals, 2026-09-22"
    run_ir_leaks labelled_continue llvm "$LEAK_LABELLED_CONTINUE_LLVM" "FLOW-03 continue :outer; HIR loop-exit releases, 2026-09-29"
    run_ir_leaks labelled_continue mlir "$LEAK_LABELLED_CONTINUE_MLIR" "FLOW-03 continue :outer; HIR loop-exit releases, 2026-09-29"
fi

# ------------------------------------------- 8. cross-backend answer agreement --
# A VERDICT IS NOT AN ANSWER, and stage 4 only ever compared verdicts. It asks
# each backend whether it ACCEPTS a program; it never asks whether the accepted
# programs compute the same thing. So this gate could report "llvm and mlir
# agree on every example" while two of them printed different numbers, and it
# did: examples/write_through.cell prints 142 from the C and MLIR backends and
# printed 737 from the LLVM one, because the LLVM call site passed the address
# of a spilled COPY for every borrow and each write through an `exclusive`
# parameter was silently discarded. Both backends accepted it, so stage 4 was
# green; stage 6 runs a fixed list of four programs and none of them writes
# through a borrow; and the two examples that come closest, ownership.cell and
# borrows.cell, are SILENT by design and would have compared nothing even if
# they had been run. A silent program cannot catch a wrong answer.
#
# So this stage runs EVERY example that has a `main` with a body, through every
# backend that emits it, and compares stdout AND exit status across backends.
# Unlike stage 6 it keeps no hand-maintained list of expected numbers, so a new
# example is covered the day it lands rather than the day someone remembers to
# add a row to a loop up there.
#
# Agreement alone would still pass three identically-wrong backends, so an
# example may declare its own answer in a `// EXPECT-OUTPUT:` line and every
# backend is checked against that too. The declaration lives in the example,
# beside the program that produces it, for the same reason stage 5 reads the
# mlir pipeline out of the emitted file rather than keeping a copy here: a
# second copy drifts, and then the gate pins something nobody ships. The count
# of PINNED programs is reported below and zero is a FAILURE, for the same
# reason zero printing programs is: a stage that compared only unpinned
# programs has proved agreement and not correctness.
# `// EXPECT-OUTPUT-ESCAPED:` is the explicit multiline form, with only \n
# supported and malformed or conflicting declarations failing the stage.
#
# THIS STAGE STILL ONLY SEES THE SHAPES THE CORPUS CONTAINS, and that is not a
# limitation to be engineered away, it is a standing obligation on whoever
# lands a compiler change. Measured a second time, on the other backend and
# the other side of the same rule: the MLIR backend silently miscompiled a
# WHOLE-VALUE write through an `exclusive` borrow,
#
#     pub fn reset(exclusive b: Buffer) { b = Buffer { len: 42 } }
#
# printing 37 where C and LLVM printed 42, and every stage here was green.
# write_through.cell was already in this stage and could not catch it, because
# its mutator writes a FIELD and lives in C. So the shape, not the rule, is
# what a corpus entry covers: `examples/write_through_whole.cell` is the
# whole-value half and prints 42. When a fix closes a silent class, the corpus
# has to gain a PRINTING program of that exact shape, or the next regression
# is silent again.
#
# An example whose bodyless declarations need C definitions gets them from
# `examples/<stem>_host.c`, the convention arc_host.c and write_through_host.c
# already share, linked into all three legs.
#
# Two failure modes are told apart deliberately. An emit REFUSAL is designed
# behaviour that stage 4 already pins, so this stage simply skips that
# backend's leg. An emit that SUCCEEDS and then fails to compile or link is a
# FAILURE: that is stage 5's lesson carried to the other two backends, since
# accepted text that cannot be built is not an accepted program.
printf '\n== backend answers ==\n'
answers_before=$fails
answers_compared=0
answers_printing=0
answers_pinned=0

if [ ! -x "$LLVM_BIN/mlir-opt" ] || [ ! -x "$LLVM_BIN/mlir-translate" ] || [ ! -x "$LLVM_BIN/llc" ]; then
    skip "the MLIR leg of the answer comparison (mlir-opt/mlir-translate/llc not found in $LLVM_BIN)"
    answers_mlir=no
else
    answers_mlir=yes
fi

for f in examples/*.cell examples/modules/*.cell examples/leaks/exclusive_conditional.cell; do
    n=$(printf '%s' "${f#examples/}" | sed 's|/|_|g; s|\.cell$||')

    # Only a `main` WITH A BODY produces a program. The rest of the corpus
    # emits no C `main`, so its link stops at `_main`, and that is by design
    # rather than a codegen defect. Reading the source is deterministic;
    # grepping a linker error for `_main` instead would let a REAL link failure
    # hide behind the expected one.
    grep -q '^pub fn main() *{' "$f" || continue

    # A host is compiled ONCE, here, and the object linked into all three
    # legs. Handing the .c to each leg instead means three compiles, and two of
    # those link lines carry no `-I runtime`, so the host's own
    # `#include "cell_rt.h"` fails there and the example reads as an
    # LLVM/MLIR build failure that is really a missing include path. Measured,
    # not imagined: that is exactly what the first run of this stage reported.
    host=""
    if [ -f "${f%.cell}_host.c" ]; then
        if cc -c -I runtime "${f%.cell}_host.c" -o "$TMP/ans_${n}_host.o" 2>"$TMP/ans_${n}_host.log"; then
            host="$TMP/ans_${n}_host.o"
        else
            fail "answers $n: ${f%.cell}_host.c does not compile"
            sed -n '1,4p' "$TMP/ans_${n}_host.log"
            continue
        fi
    fi

    # The example's own declared answer, when it states one. Absent is allowed:
    # cross-backend agreement is still checked, and most of this corpus
    # predates the convention.
    if ! read_output_expectation "$f"; then
        fail "answers $n: malformed output expectation"
        continue
    fi

    ran=""
    out_c=""; st_c=""
    out_l=""; st_l=""
    out_m=""; st_m=""

    # -- C. Emits its own `main`, so it links without the driver.
    if $CELL emit "$f" > "$TMP/ans_$n.c" 2>/dev/null; then
        if cc -I runtime "$TMP/ans_$n.c" $host "$TMP/rt.o" -o "$TMP/ans_${n}_c" 2>"$TMP/ans_${n}_c.log"; then
            out_c=$("$TMP/ans_${n}_c"); st_c=$?
            ran="$ran C"
        else
            fail "answers $n: C emitted but did not build"
            sed -n '1,4p' "$TMP/ans_${n}_c.log"
        fi
    fi

    # -- LLVM. Also emits its own `main`.
    if $CELL emit --target=llvm "$f" > "$TMP/ans_$n.ll" 2>/dev/null; then
        if cc -Wno-override-module -x ir "$TMP/ans_$n.ll" -c -o "$TMP/ans_${n}_l.o" 2>"$TMP/ans_${n}_l.log" \
            && cc "$TMP/ans_${n}_l.o" $host "$TMP/rt.o" -o "$TMP/ans_${n}_l" 2>>"$TMP/ans_${n}_l.log"; then
            out_l=$("$TMP/ans_${n}_l"); st_l=$?
            ran="$ran LLVM"
        else
            fail "answers $n: LLVM emitted but did not build"
            sed -n '1,4p' "$TMP/ans_${n}_l.log"
        fi
    fi

    # -- MLIR. Emits cell_main only, so it needs the driver stage 6 wrote.
    if [ "$answers_mlir" = yes ] && $CELL emit --target=mlir "$f" > "$TMP/ans_$n.mlir" 2>/dev/null; then
        pipeline=$(mlir_pipeline "$TMP/ans_$n.mlir")
        if [ -z "$pipeline" ]; then
            fail "answers $n: emitted MLIR carries no '// lower with:' line"
            pipeline=""
        fi
        # Unquoted on purpose: $pipeline is a list of flags and must split.
        if "$LLVM_BIN/mlir-opt" "$TMP/ans_$n.mlir" $pipeline \
                -o "$TMP/ans_${n}_low.mlir" 2>"$TMP/ans_${n}_m.log" \
            && "$LLVM_BIN/mlir-translate" --mlir-to-llvmir "$TMP/ans_${n}_low.mlir" -o "$TMP/ans_${n}_m.ll" 2>>"$TMP/ans_${n}_m.log" \
            && "$LLVM_BIN/llc" -filetype=obj "$TMP/ans_${n}_m.ll" -o "$TMP/ans_${n}_m.o" 2>>"$TMP/ans_${n}_m.log" \
            && cc "$TMP/ans_${n}_m.o" "$TMP/drv.c" $host "$TMP/rt.o" -o "$TMP/ans_${n}_m" 2>>"$TMP/ans_${n}_m.log"; then
            out_m=$("$TMP/ans_${n}_m"); st_m=$?
            ran="$ran MLIR"
        else
            fail "answers $n: MLIR emitted but did not lower, translate or link"
            sed -n '1,4p' "$TMP/ans_${n}_m.log"
        fi
    fi

    if [ "$f" = examples/leaks/exclusive_conditional.cell ] || [ "$f" = examples/exclusive_guarded.cell ]; then
        check_fixture_answer "$f" "C" "$st_c" "$out_c"
    fi
    [ -z "$ran" ] && continue
    answers_compared=$((answers_compared + 1))

    # The reference is whichever backend ran first, C when it ran at all. The
    # C backend is the oldest and the one examples/README.md quotes numbers
    # from, so naming it in a disagreement reads the right way round.
    case "$ran" in
        *C*) ref_out=$out_c; ref_st=$st_c; ref=C ;;
        *LLVM*) ref_out=$out_l; ref_st=$st_l; ref=LLVM ;;
        *) ref_out=$out_m; ref_st=$st_m; ref=MLIR ;;
    esac

    # stdout AND exit status. A program that prints the right answer and then
    # dies is not a passing program: 9f19b39 exists because that once read as
    # green.
    for b in $ran; do
        case $b in
            C) this_out=$out_c; this_st=$st_c ;;
            LLVM) this_out=$out_l; this_st=$st_l ;;
            MLIR) this_out=$out_m; this_st=$st_m ;;
        esac
        if [ "$this_out" != "$ref_out" ] || [ "$this_st" != "$ref_st" ]; then
            fail "answers $n: $b printed '$this_out' (exit $this_st), $ref printed '$ref_out' (exit $ref_st)"
        fi
    done

    # The declared answer, when the example states one. Backends that are all
    # wrong in the same way still agree with each other, and this is the only
    # check in the stage that can tell that case apart.
    if [ "$EXPECT_OUTPUT_KIND" != none ]; then
        answers_pinned=$((answers_pinned + 1))
        for b in $ran; do
            case $b in
                C) this_out=$out_c ;;
                LLVM) this_out=$out_l ;;
                MLIR) this_out=$out_m ;;
            esac
            check_expected_output "$n" "$b" "$this_out"
        done
    fi

    [ -n "$ref_out" ] && answers_printing=$((answers_printing + 1))
    printf '  ....  %-22s %-14s -> %s\n' "$n" "$(echo $ran | tr ' ' '/')" "$ref_out"
done

# A stage that compared nothing must SAY so rather than reporting a green it
# did not earn, and one that compared only silent programs has proved exactly
# as much. That is the same silence this stage exists to end, one level up.
printf '  ....  %d program(s) compared, %d of them printing, %d pinned by EXPECT-OUTPUT\n' \
    "$answers_compared" "$answers_printing" "$answers_pinned"
if [ "$answers_compared" -eq 0 ]; then
    fail "the answer comparison ran against nothing at all"
elif [ "$answers_printing" -eq 0 ]; then
    fail "every program compared was silent, so nothing was actually compared"
elif [ "$answers_pinned" -eq 0 ]; then
    # Three backends wrong the same way agree with each other. Without at
    # least one declared answer this stage has compared them to nothing.
    fail "no program compared declares an EXPECT-OUTPUT, so agreement is all that was checked"
elif [ $fails -eq $answers_before ]; then
    pass "every backend that runs an example computes the same answer"
fi

# -------------------------------------------------- 9. sanitized execution --
# THE GATE HAD NO SANITIZER, AND THAT IS WHY IT CAUGHT NONE OF THE EIGHT
# USE-AFTER-FREES FOUND IN THIS REPOSITORY IN ONE EVENING. Every one of them
# passed `cell check`, compiled clean at `-Wall -Wextra -Werror`, ran to
# completion, printed a plausible answer, and surfaced only when a reviewer
# ran the program under AddressSanitizer BY HAND. Stages 6 and 8 run these
# programs and read what they print; a use-after-free that does not happen to
# corrupt the printed value is invisible to both.
#
# So the same programs are built again with -fsanitize=address and run, and an
# ASan report FAILS the gate. That last clause is the whole stage: a sanitizer
# whose output nobody checks is worse than no sanitizer, because it looks like
# coverage. Both signals are read, the report text and the exit status, since
# ASan exits non-zero on a report and a program can also die without printing
# one.
#
# A SANITIZER IS ONLY AS GOOD AS THE PROGRAMS IT RUNS, and this is the part
# that is easy to get wrong. Measured at `99d2971^`, the commit before a real
# heap-use-after-free in returned `arc` fields was fixed: EVERY runnable
# example in the corpus was ASan-clean. This stage, run against that compiler
# and that corpus, would have reported nothing at all. What was missing was not
# the sanitizer but a program that returned an `arc` field, so
# examples/arc_return_field.cell was written to be that program, and against
# `99d2971^` it exits 134 with "AddressSanitizer: heap-use-after-free". A
# sanitizer stage should be read as a claim about the corpus, not about the
# compiler: when a defect class has no example, this stage is silent about it.
#
# The build is `-std=c11 -Wall -Wextra -Werror`, which is stricter than stages
# 6 and 8 and deliberately so. Those two send compiler diagnostics to
# /dev/null, so a warning in emitted C is information this gate used to throw
# away; here a warning fails, and examples/README.md's claim that every
# emitted file compiles under those flags becomes a thing the gate checks
# rather than a thing a document asserts. Measured today: zero warnings across
# the corpus, so this starts green rather than pinning a backlog.
#
# `cc`, never `zig cc`: measured, `zig cc -fsanitize=address` does not link
# here, the same way `zig cc -x ir` does not work for stage 6.
#
# LeakSanitizer is OFF. Leaks are stage 7's subject, it measures them with
# macOS `leaks` against pinned counts, and several fixtures there leak ON
# PURPOSE because docs/OWNERSHIP.md R11 discloses those gaps. Turning leak
# detection on here would report those same disclosed gaps a second time, in a
# stage that cannot tell a disclosed one from a new one.
#
# Only the C backend is sanitized, and the limit is real rather than an
# oversight. ASan instruments at COMPILE time from source; the LLVM and MLIR
# legs hand `cc` an already-emitted .ll or object, so their emitted code would
# carry no instrumentation and a pass over them would report far less than it
# appears to. The C backend is also where all eight of those defects were, it
# being the only backend that implements `arc` at all.
#
# Include the conditional setter from examples/leaks/ in C execution as well
# as the IR runtime checks. The other leak fixtures use their stage 7 hosts.
printf '\n== sanitized execution (AddressSanitizer) ==\n'
asan_before=$fails
asan_ran=0

printf 'int main(void){return 0;}\n' > "$TMP/asan_probe.c"
if ! cc -fsanitize=address "$TMP/asan_probe.c" -o "$TMP/asan_probe" 2>/dev/null; then
    skip "sanitized execution of every runnable example (cc -fsanitize=address does not link here)"
else
    for f in examples/*.cell examples/modules/*.cell examples/leaks/exclusive_conditional.cell; do
        n=$(printf '%s' "${f#examples/}" | sed 's|/|_|g; s|\.cell$||')
        grep -q '^pub fn main() *{' "$f" || continue

        # An emit refusal is stage 4's subject, not this one.
        if ! $CELL emit "$f" > "$TMP/san_$n.c" 2>/dev/null; then
            [ "$f" != examples/leaks/exclusive_conditional.cell ] || fail "asan $n: C emission refused"
            continue
        fi

        host=""
        if [ -f "${f%.cell}_host.c" ]; then
            host="${f%.cell}_host.c"
        fi

        # -Werror on purpose, and the log is printed rather than discarded.
        if ! cc -std=c11 -Wall -Wextra -Werror -fsanitize=address -g -I runtime \
                "$TMP/san_$n.c" $host runtime/cell_rt.c -o "$TMP/san_$n" 2>"$TMP/san_$n.log"; then
            fail "asan $n: emitted C did not build at -Wall -Wextra -Werror -fsanitize=address"
            sed -n '1,6p' "$TMP/san_$n.log"
            continue
        fi

        # detect_leaks=0: see the header. The status is captured from the
        # program itself and never through a pipe.
        ASAN_OPTIONS=detect_leaks=0 "$TMP/san_$n" > "$TMP/san_$n.out" 2>"$TMP/san_$n.err"
        st=$?
        asan_ran=$((asan_ran + 1))

        if grep -q 'ERROR: AddressSanitizer' "$TMP/san_$n.err"; then
            fail "asan $n: $(grep -m1 -o 'AddressSanitizer: [a-z0-9-]*' "$TMP/san_$n.err") (exit $st)"
            sed -n '1,8p' "$TMP/san_$n.err"
        elif [ $st -ne 0 ]; then
            # No report, but it still died. Worth failing on its own: stages 6
            # and 8 compare what a program printed, and a program can print the
            # right thing and then abort.
            fail "asan $n: exited $st under AddressSanitizer with no report"
            sed -n '1,6p' "$TMP/san_$n.err"
        elif [ "$f" = examples/leaks/exclusive_conditional.cell ] || [ "$f" = examples/exclusive_guarded.cell ]; then
            check_fixture_answer "$f" "C ASan" "$st" "$(cat "$TMP/san_$n.out")"
        fi
    done

    # Straight-line HIR cleanup witnesses. Generated IR is not ASan-instrumented;
    # the runtime allocator and release called by that IR are. This catches
    # a duplicate/wrong release but is not whole-program IR instrumentation.
    if cc -fsanitize=address -g -c runtime/cell_rt.c -o "$TMP/san_drop_rt.o" 2>/dev/null; then
      for drop_src in examples/owned_string.cell examples/exclusive_aggregates.cell \
          examples/exclusive_replace.cell examples/exclusive_empty.cell examples/exclusive_spellings.cell \
          examples/leaks/exclusive_conditional.cell examples/exclusive_guarded.cell \
          examples/borrow_list_temp.cell examples/leaks/unbound_list_temp.cell \
          examples/ir_string_exits.cell examples/ir_string_discard.cell examples/ir_string_labels.cell examples/leaks/ir_fallthrough_string.cell examples/leaks/ir_reassign_string.cell examples/leaks/ir_fallthrough_list.cell examples/leaks/ir_list_literal.cell examples/leaks/ir_string_conversion.cell examples/leaks/ir_owned_string.cell examples/leaks/ir_return_in_loop.cell examples/leaks/ir_after_loop.cell examples/leaks/ir_skip_revival.cell examples/leaks/ir_unmoved_while.cell examples/leaks/ir_branch_field.cell examples/leaks/ir_nested_field.cell examples/leaks/ir_block_record.cell examples/leaks/ir_param_record.cell examples/leaks/ir_branch_nested.cell; do
        drop_name=$(basename "$drop_src" .cell)
        drop_expected=1000
        drop_host=""
        case "$drop_name" in
            owned_string) drop_expected=44; drop_host=examples/owned_string_host.c ;;
            exclusive_aggregates) drop_expected=7320; drop_host=examples/exclusive_aggregates_host.c ;;
            exclusive_replace) drop_expected=135 ;;
            exclusive_empty) drop_expected=705 ;;
            exclusive_spellings) drop_expected=42 ;;
            exclusive_conditional) drop_expected=104 ;;
            exclusive_guarded) drop_expected=4127 ;;
            borrow_list_temp) drop_expected=146 ;;
            unbound_list_temp) drop_expected=501500 ;;
            ir_string_exits) drop_expected=8000 ;;
            ir_string_labels) drop_expected=4000 ;;
            ir_list_literal) drop_expected=500500 ;;
            ir_string_conversion) drop_expected=44000 ;;
            ir_owned_string) drop_expected=4890 ;;
        esac
        if $CELL emit --target=llvm "$drop_src" > "$TMP/san_drop.ll" 2>/dev/null \
            && cc -Wno-override-module -x ir "$TMP/san_drop.ll" -c -o "$TMP/san_drop_l.o" 2>/dev/null \
            && cc -fsanitize=address -I runtime "$TMP/san_drop_l.o" "$TMP/san_drop_rt.o" $drop_host -o "$TMP/san_drop_l" 2>/dev/null; then
            ASAN_OPTIONS=detect_leaks=0 "$TMP/san_drop_l" > "$TMP/san_drop_l.out" 2> "$TMP/san_drop_l.err"
            st=$?
            asan_ran=$((asan_ran + 1))
            if [ "$st" -eq 0 ] && [ "$(cat "$TMP/san_drop_l.out")" = "$drop_expected" ] \
                && ! grep -q 'ERROR: AddressSanitizer' "$TMP/san_drop_l.err"; then
                pass "IR $drop_name cleanup (LLVM) is runtime-ASan clean"
            else
                fail "IR $drop_name cleanup (LLVM) failed runtime-ASan (exit $st)"
            fi
        else
            fail "IR $drop_name cleanup (LLVM) did not build for runtime-ASan"
        fi
        if [ -x "$LLVM_BIN/mlir-opt" ] && [ -x "$LLVM_BIN/mlir-translate" ] && [ -x "$LLVM_BIN/llc" ]; then
            if $CELL emit --target=mlir "$drop_src" > "$TMP/san_drop.mlir" 2>/dev/null; then
                pipeline=$(mlir_pipeline "$TMP/san_drop.mlir")
                if [ -n "$pipeline" ] \
                    && mlir_to_llvm "$TMP/san_drop.mlir" "$pipeline" "$TMP/san_drop_low.mlir" "$TMP/san_drop_m.ll" "$TMP/san_drop_m" \
                    && "$LLVM_BIN/llc" -filetype=obj "$TMP/san_drop_m.ll" -o "$TMP/san_drop_m.o" 2>/dev/null \
                    && cc -fsanitize=address -I runtime "$TMP/san_drop_m.o" "$TMP/drv.c" "$TMP/san_drop_rt.o" $drop_host -o "$TMP/san_drop_m" 2>/dev/null; then
                    ASAN_OPTIONS=detect_leaks=0 "$TMP/san_drop_m" > "$TMP/san_drop_m.out" 2> "$TMP/san_drop_m.err"
                    st=$?
                    asan_ran=$((asan_ran + 1))
                    if [ "$st" -eq 0 ] && [ "$(cat "$TMP/san_drop_m.out")" = "$drop_expected" ] \
                        && ! grep -q 'ERROR: AddressSanitizer' "$TMP/san_drop_m.err"; then
                        pass "IR $drop_name cleanup (MLIR) is runtime-ASan clean"
                    else
                        fail "IR $drop_name cleanup (MLIR) failed runtime-ASan (exit $st)"
                    fi
                else
                    fail "IR $drop_name cleanup (MLIR) did not lower for runtime-ASan"
                fi
            else
                fail "IR $drop_name cleanup (MLIR) did not emit for runtime-ASan"
            fi
        else
            skip "IR $drop_name cleanup (MLIR) runtime-ASan (MLIR tools unavailable)"
        fi
      done
    else
        fail "IR fallthrough cleanup: runtime did not compile with AddressSanitizer"
    fi

    # A stage that sanitized nothing has proved nothing, and must say so.
    printf '  ....  %d program(s) run under AddressSanitizer\n' "$asan_ran"
    if [ "$asan_ran" -eq 0 ]; then
        fail "the sanitizer stage ran against nothing at all"
    elif [ $fails -eq $asan_before ]; then
        pass "every runnable example is clean under AddressSanitizer"
    fi
fi

# ------------------------------------------------- 10. declared signatures --
# TWO PARTIES AGREEING IS NOT CORRECTNESS WHEN A THIRD DEFINES THE CONTRACT.
# Stage 4 compares the LLVM backend against the MLIR backend and nothing else,
# so it cannot see them being wrong together, and it cannot see either of them
# disagreeing with C. runtime/cell_rt.h section 7 is the contract every backend
# is supposed to honour and the C backend is its reference implementation, so
# the missing comparison is C against the other two. This stage is it.
#
# THE LIVE INSTANCE it was written for, measured rather than imagined:
#
#     pub fn make() -> String;
#     pub fn f() -> arc String { return make() }
#
# C declares `cell_arc_t cell_f(void)`, which clang lowers to
# `void @cell_f(ptr sret(%struct.cell_arc))`, a 24-byte {ptr, ptr, ptr}. Both
# other backends declare `void @cell_f(ptr sret(%cell_string))`, a 24-byte
# {ptr, i64, i64}. Same arity, same sret-ness, SAME SIZE, different type: a C
# host linked against either IR backend's object hands the callee a buffer the
# callee fills with the wrong struct. Every other stage was green on it. Stage
# 8 could not have caught it either, because the program has no `main`.
#
# HOW THE COMPARISON IS MADE, and why not textually. All three legs are
# reduced to LLVM IR first: the emitted C through `cc -S -emit-llvm`, the LLVM
# backend's output as it stands, the MLIR backend's through its own pipeline
# and mlir-translate. That matters, because clang is the thing that turns a C
# declaration into a calling convention. Comparing `cell_arc_t cell_f(void)`
# against `void @cell_f(ptr sret(...))` as TEXT reports a difference that is
# not one: for a 24-byte return the C ABI uses an sret pointer too, and clang
# says so where the header does not.
#
# WHAT IS COMPARED, per function, per backend, against C:
#
#   * the number of parameters after ABI lowering, so an sret pointer counts
#     as the parameter it is;
#   * for each parameter position, whether it is passed INDIRECTLY (`sret`,
#     `byval`) and, when it is, the FULL RESOLVED FIELD LAYOUT of the pointee.
#     clang does not coerce an indirect type, so field-exact is valid here,
#     and this is the half that catches the `arc` case above, which size alone
#     would miss;
#   * for each DIRECT parameter and for the return, a canonical form: scalars
#     by name (ptr, i64, i32, i8, i1, float, double), aggregates collapsed
#     single-element-wise and then reduced to `agg<bytes>`, with an `f` suffix
#     when every leaf is floating point so an HFA cannot canonicalize onto an
#     integer aggregate of the same size. Direct aggregates are reduced rather
#     than compared field by field because CLANG HAS ALREADY COERCED THEM: it
#     renders every 16-byte aggregate as `[2 x i64]`, so the field structure
#     is not recoverable from the C leg and comparing it would fail on
#     spelling. Measured on this corpus, that reduction is what makes
#     `[2 x i64]` vs `{ptr,i64}` vs `{i8,i64}` agree, correctly, while
#     `ptr` vs `{ptr,i64,i64}` still disagrees, correctly.
#
# Scalars carry their signext or zeroext attribute on parameters and returns.
# The narrow_abi C host also checks both directions at execution time.
#
# WHAT IS DELIBERATELY NOT COMPARED, because a stage that looked stronger than
# it is would be worse than the hole it replaces:
#
#   * the field structure of DIRECT aggregates, for the clang-coercion reason
#     above. Two 16-byte aggregates with different fields compare equal.
#   * the difference between "a pointer" and "a caller-allocated COPY behind a
#     pointer", which src/cell/abi.zig:194 already warns about in capitals:
#     `.direct = "ptr"` AND `.indirect` RENDER AS THE SAME FOUR CHARACTERS.
#     clang emits a bare `ptr` for an over-16-byte aggregate passed by value
#     too, so on the C leg `owned String`, `shared [T]` and `exclusive String`
#     all canonicalize to `ptr`, and an emitter that handed the callee a
#     pointer to the CALLER'S ORIGINAL where the ABI says a copy would agree
#     with C here perfectly. That is a real hole in this stage and it is named
#     rather than papered over; ownership of the pointee is abi.zig's subject
#     and its own tests', not this comparison's.
#   * hint attributes (noalias, noundef, dead_on_unwind, dead_on_return, writable, align, ...),
#     parameter names, and linkage. None of those are calling convention.
#   * functions that are not present in BOTH IRs. clang drops a declaration
#     nothing references, and the IR backends declare only what they use, so
#     the comparison is over the intersection and the size of it is reported.
#     The probe array below exists to shrink that gap: it takes the address of
#     every function the emitted C declares, which keeps clang from dropping
#     them and, measured, adds 15 comparisons on examples/primitives.cell
#     alone, the example where classification matters most.
#   * anything about what the functions DO. This stage reads declarations. A
#     backend can agree perfectly here and compute the wrong answer, which is
#     stage 8's subject, and it can agree here and mis-lower, which is stage
#     5's.
#   * any ABI but this machine's. The C leg is whatever `cc` targets, so these
#     are AArch64/Darwin facts. On another target the same source could
#     legitimately produce a different, still-consistent set.
#
# An unparseable or unresolved type FAILS rather than being skipped: a size
# this stage guessed wrong would make two different ABIs compare equal, which
# is the one outcome it exists to prevent.
#
# SKIPS. `cc -S -emit-llvm` is the reference leg, so if it does not work the
# whole stage skips loudly. mlir-opt/mlir-translate missing skips the MLIR leg
# only, the way stage 8 does. llc is not needed: nothing is run here. A skipped
# leg also suppresses the pin-rot check for ITS pins, and that clause was
# written after measuring the alternative: with LLVM_BIN=/nonexistent the three
# `:MLIR` pins below all reported themselves as never compared, and the gate
# blamed its own pin list for a missing tool.
printf '\n== declared signatures (C is the reference) ==\n'
sig_before=$fails
sig_compared=0
sig_disagree=0
sig_undisclosed=0
sig_examples=0
sig_conly=0
SIGTAB=$(printf '\t')

write_signature_canonicalizer "$TMP/sig.awk"


printf 'int cell__sig_probe_fn(void){return 0;}\n' > "$TMP/sig_probe.c"
if ! cc -std=c11 -S -emit-llvm -o "$TMP/sig_probe.ll" "$TMP/sig_probe.c" 2>/dev/null; then
    skip "the declared-signature comparison entirely (cc -S -emit-llvm does not work here, and the C leg is the reference every other leg is compared against)"
else
    if [ ! -x "$LLVM_BIN/mlir-opt" ] || [ ! -x "$LLVM_BIN/mlir-translate" ]; then
        skip "the MLIR leg of the declared-signature comparison (mlir-opt/mlir-translate not found in $LLVM_BIN)"
        sig_mlir=no
    else
        sig_mlir=yes
    fi

    for f in examples/*.cell examples/pairing/*.cell examples/signatures/*.cell examples/modules/*.cell; do
        # An unmatched glob stays literal in sh rather than vanishing, and a
        # literal path is not a file.
        [ -f "$f" ] || continue
        key=$(printf '%s' "$f" | sed 's|^examples/||; s|\.cell$||')
        tag=$(artifact_tag "$key")

        # The C leg is the reference. A refusal here is not designed behaviour
        # the way an LLVM/MLIR refusal is, so it fails rather than skipping.
        if ! $CELL emit "$f" > "$TMP/sig_$tag.c" 2>/dev/null; then
            fail "signatures $key: the C backend refused an example the corpus says it accepts"
            continue
        fi

        # clang drops a declaration nothing references, and most of this corpus
        # is bodyless declarations. Taking their addresses keeps them in the
        # IR. Anchored to the emitted file's own top-level `...cell_x(...);`
        # lines, so nothing from cell_rt.h and nothing from a function body
        # can match.
        {
            cat "$TMP/sig_$tag.c"
            printf '\nvoid *cell__sig_probe[] = {\n'
            sed -n 's/^[A-Za-z_].* \**\(cell_[A-Za-z0-9_]*\)(.*);$/  (void *)\&\1,/p' "$TMP/sig_$tag.c" \
                | LC_ALL=C sort -u
            printf '};\n'
        } > "$TMP/sig_${tag}_probe.c"

        if ! cc -std=c11 -S -emit-llvm -I runtime -o "$TMP/sig_$tag.cll" \
                "$TMP/sig_${tag}_probe.c" 2>"$TMP/sig_$tag.clog"; then
            fail "signatures $key: the emitted C did not lower to LLVM IR"
            sed -n '1,4p' "$TMP/sig_$tag.clog"
            continue
        fi
        awk -f "$TMP/sig.awk" "$TMP/sig_$tag.cll" | LC_ALL=C sort > "$TMP/sig_$tag.csig"

        legs=""

        # -- LLVM. Only exit 1 with a cannot-lower diagnostic is a refusal.
        backend_emit_verdict llvm "$f" "$TMP/sig_$tag.ll" "$TMP/sig_$tag.lemit"
        sig_llvm_verdict=$BACKEND_VERDICT
        if [ "$sig_llvm_verdict" = accept ]; then
            awk -f "$TMP/sig.awk" "$TMP/sig_$tag.ll" | LC_ALL=C sort > "$TMP/sig_$tag.lsig"
            sig_join "$key" LLVM "$TMP/sig_$tag.csig" "$TMP/sig_$tag.lsig"
            legs="$legs LLVM"
        elif [ "$sig_llvm_verdict" = error ]; then
            fail "signatures $key: LLVM emit failed unexpectedly (exit $BACKEND_STATUS)"
            sed -n '1,4p' "$TMP/sig_$tag.lemit"
        fi

        # -- MLIR. Lowered and translated, so the comparison is against the
        # same LLVM-level shape as the other two rather than against MLIR
        # types. A lowering failure is stage 5's subject, so it is skipped
        # here rather than failed twice.
        sig_mlir_verdict=unavailable
        sig_mlir_post=unavailable
        if [ "$sig_mlir" = yes ]; then
            backend_emit_verdict mlir "$f" "$TMP/sig_$tag.mlir" "$TMP/sig_$tag.memit"
            sig_mlir_verdict=$BACKEND_VERDICT
        fi
        if [ "$sig_mlir_verdict" = accept ]; then
            pipeline=$(mlir_pipeline "$TMP/sig_$tag.mlir")
            if [ -z "$pipeline" ]; then
                sig_mlir_post=missing-pipeline
                fail "signatures $key: emitted MLIR carries no '// lower with:' line"
            # Unquoted on purpose: $pipeline is a list of flags and must split.
            elif ! mlir_to_llvm "$TMP/sig_$tag.mlir" "$pipeline" \
                    "$TMP/sig_${tag}_low.mlir" "$TMP/sig_${tag}_m.ll" "$TMP/sig_$tag"; then
                if [ "$MLIR_LOWER_FAILURE" = opt ]; then
                    sig_mlir_post=opt-failed
                fail "signatures $key: emitted MLIR failed to lower"
                    sed -n '1,4p' "$TMP/sig_$tag.opt"
                else
                    sig_mlir_post=translate-failed
                    fail "signatures $key: lowered MLIR failed to translate to LLVM IR"
                    sed -n '1,4p' "$TMP/sig_$tag.translate"
                fi
            else
                sig_mlir_post=compared
                awk -f "$TMP/sig.awk" "$TMP/sig_${tag}_m.ll" | LC_ALL=C sort > "$TMP/sig_$tag.msig"
                sig_join "$key" MLIR "$TMP/sig_$tag.csig" "$TMP/sig_$tag.msig"
                legs="$legs MLIR"
            fi
        elif [ "$sig_mlir_verdict" = error ]; then
            fail "signatures $key: MLIR emit failed unexpectedly (exit $BACKEND_STATUS)"
            sed -n '1,4p' "$TMP/sig_$tag.memit"
        fi

        sig_examples=$((sig_examples + 1))
        signature_coverage_verdict "$sig_llvm_verdict" "$sig_mlir_verdict" "$sig_mlir_post"
        if [ -z "$legs" ] && [ "$SIG_C_ONLY" = yes ]; then
            # Both IR backends refused the whole program. Designed behaviour,
            # counted rather than passed over in silence, because an example
            # that leaves this list is coverage this stage gained.
            sig_conly=$((sig_conly + 1))
            printf '  ....  %-30s C only (both IR backends refuse it)\n' "$key"
        elif [ -n "$legs" ]; then
            printf '  ....  %-30s C vs%s\n' "$key" "$legs"
        fi
    done

    # A pin nobody reached is a pin that has rotted: the function was renamed,
    # the example moved, or the backend stopped emitting it. Failing here is
    # what keeps SIG_DISCLOSED from silently describing a world that is gone.
    for pin in $SIG_DISCLOSED; do
        # A LEG THAT DID NOT RUN IS NOT A ROTTED PIN. Measured with
        # LLVM_BIN=/nonexistent before this guard existed: a legitimately
        # skipped MLIR leg turned all three of its pins into FAILURES, so the
        # gate reported a defect in its own pin list when the only real fact
        # was a missing tool. That is the exact shape of dishonesty the SKIP
        # convention exists to prevent, arriving through the back door.
        case "$pin" in
            *:MLIR) [ "$sig_mlir" = yes ] || continue ;;
        esac
        [ -f "$TMP/sighit_$(printf '%s' "$pin" | tr '/:' '__')" ] || \
            fail "signatures: the pin '$pin' was never compared this run (renamed, moved, or no longer emitted). Delete it or fix the key."
    done

    printf '  ....  %d function signature(s) compared across %d example(s), %d C-only; %d disagreement(s), %d of them disclosed and %d NOT\n' \
        "$sig_compared" "$sig_examples" "$sig_conly" "$sig_disagree" \
        "$((sig_disagree - sig_undisclosed))" "$sig_undisclosed"

    # A stage that compared nothing has proved nothing and must say so, the
    # same way stages 8 and 9 do.
    if [ "$sig_compared" -eq 0 ]; then
        fail "the declared-signature comparison ran against nothing at all"
    elif [ $fails -eq $sig_before ]; then
        pass "every backend that declares a function declares C's calling convention for it"
    fi
fi

# ---------------------------------------------------- 11. rule lists --
# Exit 0 is agreement, 1 is drift, 2 is a setup problem (no borrowck.zig, or
# no rules parsed from its header). 2 is a FAIL and not a SKIP: the authority
# missing is a repository defect, not an absent tool.
printf '\n== rule lists (docs agree with borrowck.zig) ==\n'
sh tools/check-rule-lists.sh > "$TMP/rule_lists.log" 2>&1
rule_lists_status=$?
case "$rule_lists_status" in
    0) pass "every document mentions every rule borrowck.zig enforces" ;;
    1) fail "rule lists drifted from src/cell/borrowck.zig's header (fix the document, not the header, unless the header is wrong)"
       grep '^DRIFT' "$TMP/rule_lists.log" | sed 's/^/        /' ;;
    *) fail "tools/check-rule-lists.sh could not run (exit $rule_lists_status): $(tail -1 "$TMP/rule_lists.log")" ;;
esac

# ------------------------------------------------------------ 12. cli build/run --
# Stage 6 is the oracle: it emits, compiles against runtime/cell_rt.c and runs
# three programs by hand. This stage proves `cell run` and `cell build`
# reproduce that recipe on their own, from the runtime the binary EMBEDS
# rather than the checkout's copy, with the same three pinned answers. The
# negatives matter as much: a rejected program must exit 1 and leave no file
# at the output path, `build` must refuse the textual targets, and a second
# positional must be refused rather than dropped (the old arg loop dropped
# it silently, which is how `cell build a.cell b.cell` would have compiled
# a.cell and said nothing). A program's exit code must come back through
# `run` unchanged: that is what makes `cell run` usable from a script.
printf '\n== cli build/run (stage 6 through the CLI, embedded runtime) ==\n'
# Counted before and after rather than asserted zero: another session's
# concurrent `cell run`, or a directory a crashed one left behind, is not
# this commit's leak. Only a count that GREW across this stage is.
staging_before=$(/bin/ls -d "${TMPDIR:-/tmp}"/cell-build-* 2>/dev/null | wc -l | tr -d ' ')
for pair in hello:42 backends:24 loops:55 prelude:123; do
    ex=${pair%%:*}; want=${pair##*:}
    got=$("$CELL" run "examples/$ex.cell" 2> "$TMP/run_$ex.err"); rc=$?
    if [ $rc -eq 0 ] && [ "$got" = "$want" ]; then
        pass "cell run $ex -> $got"
    else
        fail "cell run $ex -> '$got' (exit $rc), want $want; stderr: $(head -3 "$TMP/run_$ex.err" | tr '\n' ' ')"
    fi
done
# Dependencies remain in the repo while the entry lives in scratch: this
# succeeds only when --module-root is actually forwarded into graph loading.
cp examples/modules/main.cell "$TMP/module_root_main.cell"
got=$("$CELL" run --module-root examples/modules "$TMP/module_root_main.cell" 2> "$TMP/run_module_root.err"); rc=$?
[ "$rc" -eq 0 ] && [ "$got" = 43 ] \
    && pass "cell run with explicit module root -> 43" \
    || fail "cell run --module-root -> '$got' (exit $rc), want 43; stderr: $(head -3 "$TMP/run_module_root.err" | tr '\n' ' ')"

# The two host-linked answers stage 6 pins through run_c_host: 13 is a
# refcount measurement only a C host can take, 44 exercises owned String at
# the boundary. A .c positional is handed to cc as given.
got=$("$CELL" run examples/arc.cell examples/arc_host.c 2> "$TMP/run_arc.err"); rc=$?
[ $rc -eq 0 ] && [ "$got" = "13" ] \
    && pass "cell run arc + arc_host.c -> 13" \
    || fail "cell run arc with its host -> '$got' (exit $rc), want 13; stderr: $(head -2 "$TMP/run_arc.err" | tr '\n' ' ')"
got=$("$CELL" run examples/owned_string_host.c examples/owned_string.cell 2> "$TMP/run_os.err"); rc=$?
[ $rc -eq 0 ] && [ "$got" = "44" ] \
    && pass "cell run owned_string + its host (host first) -> 44" \
    || fail "cell run owned_string with its host -> '$got' (exit $rc), want 44; stderr: $(head -2 "$TMP/run_os.err" | tr '\n' ' ')"
"$CELL" check examples/arc.cell examples/arc_host.c > /dev/null 2> "$TMP/check_host.err"; rc=$?
[ $rc -eq 1 ] && grep -q 'apply to build and run only' "$TMP/check_host.err" \
    && pass "a host .c is refused by check, never loaded as Cell source" \
    || fail "cell check with a .c positional: exit $rc, stderr: $(head -1 "$TMP/check_host.err")"
"$CELL" build examples/hello.cell -o "$TMP/hello_built" 2> "$TMP/build_hello.err"
if [ $? -eq 0 ] && [ -x "$TMP/hello_built" ] && [ "$("$TMP/hello_built")" = "42" ]; then
    pass "cell build -o writes a runnable executable (hello -> 42)"
else
    fail "cell build -o: $(head -3 "$TMP/build_hello.err" | tr '\n' ' ')"
fi
# Default output name: the stem. Built from a copy so the corpus stays clean.
cp examples/hello.cell "$TMP/stemtest.cell"
case "$CELL" in /*) cell_abs=$CELL ;; *) cell_abs=$PWD/$CELL ;; esac
( cd "$TMP" && "$cell_abs" build stemtest.cell > /dev/null 2>&1 ) && [ -x "$TMP/stemtest" ] && [ "$("$TMP/stemtest")" = "42" ] \
    && pass "cell build without -o writes the source stem (stemtest -> 42)" \
    || fail "cell build without -o did not produce a runnable $TMP/stemtest"
# Exit-status forwarding, measured on a program that asserts false: the
# runtime aborts (SIGABRT, 6), and the shell convention for a signal death
# is 128 + the number, so 134. Before this was pinned, `run` mapped every
# signal to 1, which is the compiler's own refusal code, so a script could
# not tell "the program died" from "the program did not compile".
if grep -q 'cell_assert' runtime/cell_rt.h; then
    printf 'pub fn assert(copy c: Bool);\npub fn main() {\n    assert(false)\n}\n' > "$TMP/dies.cell"
    "$CELL" run "$TMP/dies.cell" > /dev/null 2>&1; rc=$?
    [ $rc -eq 134 ] \
        && pass "cell run forwards a signal death as 128+signo (assert(false) -> 134)" \
        || fail "cell run of an aborting program returned $rc, want 134 (128 + SIGABRT)"
fi
# One step past a limit must abort with the runtime's message on every backend.
# A wrapped or undefined result exits normally, so the status is the check.
overflow_case() {
    _name=$1; _want=$2; _body=$3
    printf 'pub fn print_int(copy value: Int);\n%s\n' "$_body" > "$TMP/overflow.cell"
    for _target in c llvm mlir; do
        rm -f "$TMP/overflow_bin"
        case $_target in
        c)
            "$CELL" emit "$TMP/overflow.cell" > "$TMP/overflow.c" 2>/dev/null \
                && cc -O2 -I runtime "$TMP/overflow.c" runtime/cell_rt.c -o "$TMP/overflow_bin" 2>/dev/null ;;
        llvm)
            "$CELL" emit --target=llvm "$TMP/overflow.cell" > "$TMP/overflow.ll" 2>/dev/null \
                && cc -O2 -Wno-override-module -x ir "$TMP/overflow.ll" -c -o "$TMP/overflow.o" 2>/dev/null \
                && cc "$TMP/overflow.o" "$TMP/rt.o" -o "$TMP/overflow_bin" 2>/dev/null ;;
        mlir)
            if [ ! -x "$LLVM_BIN/mlir-opt" ] || [ ! -x "$LLVM_BIN/mlir-translate" ] || [ ! -x "$LLVM_BIN/llc" ]; then
                skip "overflow aborts: $_name (mlir) (LLVM tools not found in $LLVM_BIN)"
                continue
            fi
            # Unquoted pipeline: it is a list of flags and must split.
            "$CELL" emit --target=mlir "$TMP/overflow.cell" > "$TMP/overflow.mlir" 2>/dev/null \
                && "$LLVM_BIN/mlir-opt" "$TMP/overflow.mlir" $(mlir_pipeline "$TMP/overflow.mlir") -o "$TMP/overflow_low.mlir" 2>/dev/null \
                && "$LLVM_BIN/mlir-translate" --mlir-to-llvmir "$TMP/overflow_low.mlir" -o "$TMP/overflow_m.ll" 2>/dev/null \
                && "$LLVM_BIN/llc" -filetype=obj "$TMP/overflow_m.ll" -o "$TMP/overflow.o" 2>/dev/null \
                && cc "$TMP/overflow.o" "$TMP/drv.c" "$TMP/rt.o" -o "$TMP/overflow_bin" 2>/dev/null ;;
        esac
        if [ ! -x "$TMP/overflow_bin" ]; then
            fail "overflow aborts: $_name ($_target) did not build"
            continue
        fi
        CELL_NO_CRASH_REPORTER=1 "$TMP/overflow_bin" > "$TMP/overflow.log" 2>&1; rc=$?
        [ $rc -eq 134 ] && grep -q "^cell panic: $_want" "$TMP/overflow.log" \
            && pass "overflow aborts: $_name ($_target)" \
            || fail "overflow aborts: $_name ($_target) exited $rc: $(head -1 "$TMP/overflow.log")"
    done
}
overflow_case 'Int add' 'integer addition' \
    'fn f(copy a: Int, copy b: Int) -> Int { return a + b } pub fn main() { print_int(f(9223372036854775807, 1)) }'
overflow_case 'Int8 sub' 'integer subtraction' \
    'fn f(copy a: Int8, copy b: Int8) -> Bool { return a - b == a } pub fn main() { if f(-128, 1) { print_int(1) } }'
overflow_case 'UInt32 mul' 'integer multiplication' \
    'fn f(copy a: UInt32, copy b: UInt32) -> Bool { return a * b == a } pub fn main() { if f(65536, 65536) { print_int(1) } }'
overflow_case 'Int16 negation' 'integer subtraction' \
    'fn f(copy a: Int16) -> Bool { return -a == a } pub fn main() { if f(-32768) { print_int(1) } }'

# Output redirected into a file that already holds text must append to it.
# The driver's writers once started at file offset 0 whatever the descriptor's
# position, so `cell emit >> file` replaced the earlier contents and the
# driver's "terminated by signal" line erased the program's panic message. A
# pipe has no offsets, so every check through `$(...)` or `| cat` hid it.
printf 'pub fn assert(copy c: Bool);\npub fn main() { assert(false) }\n' > "$TMP/redirect_dies.cell"
redirect_bad=""
redirect_case() {
    _name=$1; _want=$2; shift 2
    printf 'KEEP-THIS-LINE\n' > "$TMP/redirect.txt"
    "$CELL" "$@" >> "$TMP/redirect.txt" 2>&1
    [ "$(head -1 "$TMP/redirect.txt")" = KEEP-THIS-LINE ] && grep -q "$_want" "$TMP/redirect.txt" \
        || redirect_bad="$redirect_bad $_name"
}
redirect_case help 'USAGE' help
redirect_case check 'error:' check examples/rejected/move_in_loop.cell
redirect_case dump 'main' dump examples/hello.cell
redirect_case emit 'Generated by cell' emit examples/hello.cell
redirect_case run 'cell panic: assertion failed' run "$TMP/redirect_dies.cell"
redirect_case test 'passed' test tests
[ -z "$redirect_bad" ] \
    && pass "redirected output appends for help, check, dump, emit, run and test" \
    || fail "redirected output overwrote earlier text or lost its own:$redirect_bad"
# Negatives.
rm -f "$TMP/must_not_exist"
"$CELL" build examples/rejected/move_in_loop.cell -o "$TMP/must_not_exist" > /dev/null 2> "$TMP/build_rej.err"; rc=$?
if [ $rc -eq 1 ] && [ ! -e "$TMP/must_not_exist" ] && grep -q 'error:' "$TMP/build_rej.err"; then
    pass "cell build of a rejected program exits 1 with the diagnostic and writes nothing"
else
    fail "cell build of examples/rejected/move_in_loop.cell: exit $rc, output present: $([ -e "$TMP/must_not_exist" ] && echo yes || echo no)"
fi
"$CELL" build examples/hello.cell --target=llvm > /dev/null 2> "$TMP/build_llvm.err"; rc=$?
[ $rc -eq 1 ] && grep -q 'cell emit --target=llvm' "$TMP/build_llvm.err" \
    && pass "cell build --target=llvm is refused and points at emit" \
    || fail "cell build --target=llvm: exit $rc, stderr: $(head -1 "$TMP/build_llvm.err")"
"$CELL" build examples/hello.cell examples/loops.cell > /dev/null 2> "$TMP/build_two.err"; rc=$?
[ $rc -eq 1 ] && grep -q 'unexpected argument' "$TMP/build_two.err" \
    && pass "a second source file is refused, not silently dropped" \
    || fail "cell build with two sources: exit $rc, stderr: $(head -1 "$TMP/build_two.err")"
# Nothing staged is left behind: every run above removes its own directory.
staging_after=$(/bin/ls -d "${TMPDIR:-/tmp}"/cell-build-* 2>/dev/null | wc -l | tr -d ' ')
[ "$staging_after" -le "$staging_before" ] \
    && pass "no cell-build-* staging directory added under \${TMPDIR:-/tmp} ($staging_before before, $staging_after after)" \
    || fail "cell-build-* staging directories under ${TMPDIR:-/tmp} grew from $staging_before to $staging_after during this stage"

# ------------------------------------------------------------ 13. prelude sigs --
printf '\n== prelude signatures (emitted prototypes are in cell_rt.h) ==\n'
if tools/prelude-signatures.sh "$CELL" > "$TMP/prelude_sigs.txt" 2> "$TMP/prelude_sigs.err"; then
    missing=0
    while IFS= read -r proto; do
        if grep -qF -- "$proto" runtime/cell_rt.h; then
            pass "$proto"
        else
            fail "not in runtime/cell_rt.h: $proto"
            missing=$((missing + 1))
        fi
    done < "$TMP/prelude_sigs.txt"
    [ "$(wc -l < "$TMP/prelude_sigs.txt" | tr -d ' ')" -gt 0 ] || fail "prelude-signatures.sh printed no prototypes (the grep in it matched nothing)"
else
    fail "tools/prelude-signatures.sh could not emit the prelude: $(head -1 "$TMP/prelude_sigs.err")"
fi

# ------------------------------------------------------------------ 14. cli test --
printf '\n== cli test (a directory of programs through the run recipe) ==\n'
"$CELL" test tests > "$TMP/cli_test.out" 2> "$TMP/cli_test.err"; rc=$?
if [ $rc -eq 0 ] && grep -qx '3 passed, 0 failed' "$TMP/cli_test.out"; then
    pass "cell test tests/ -> 3 passed, 0 failed"
else
    fail "cell test tests/: exit $rc, $(tail -1 "$TMP/cli_test.out"); stderr: $(head -2 "$TMP/cli_test.err" | tr '\n' ' ')"
fi
mkdir -p "$TMP/tests-red" && cp tests/*.cell tests/*_host.c "$TMP/tests-red/"
printf '// EXPECT-OUTPUT: 1\npub fn assert(copy c: Bool);\npub fn main() {\n    assert(false)\n}\n' > "$TMP/tests-red/dies.cell"
"$CELL" test "$TMP/tests-red" > "$TMP/cli_test_red.out" 2> /dev/null; rc=$?
if [ $rc -eq 1 ] && grep -qx '3 passed, 1 failed' "$TMP/cli_test_red.out" && grep -q '^FAIL  dies.cell' "$TMP/cli_test_red.out"; then
    pass "a failing program is reported and exits 1 (dies.cell)"
else
    fail "cell test on a red directory: exit $rc, $(tail -1 "$TMP/cli_test_red.out")"
fi
mkdir -p "$TMP/tests-empty"
"$CELL" test "$TMP/tests-empty" > /dev/null 2>&1; rc=$?
[ $rc -eq 2 ] && pass "an empty directory is exit 2, not green" || fail "cell test on an empty directory exited $rc, want 2"

# ---------------------------------------------------- 15. grok bots --
# Exit 0 is agreement, 1 is drift, 2 is a setup problem. 2 is a FAIL
# and not a SKIP: the overlay missing is a repository defect.
printf '\n== grok bots (project overlays name Cell'\''s gate) ==\n'
sh tools/check-grok-bots.sh > "$TMP/grok_bots.log" 2>&1
grok_bots_status=$?
case "$grok_bots_status" in
    0) pass "every project Grok bot names -Dswift=false, tools/check.sh, --test-filter, refAllDecls, and worktree" ;;
    1) fail "Grok bot definitions drifted from Cell's gate (fix .grok/, not this stage)"
       grep '^DRIFT' "$TMP/grok_bots.log" | sed 's/^/        /' ;;
    *) fail "tools/check-grok-bots.sh could not run (exit $grok_bots_status): $(tail -1 "$TMP/grok_bots.log")" ;;
esac

# ---------------------------------------------------------------- verdict --
printf '\n== verdict ==\n'
if [ $skips -gt 0 ]; then
    printf '  %d check(s) SKIPPED, so this run is weaker than a full one.\n' "$skips"
fi
if [ $fails -ne 0 ]; then
    printf '  %d FAILURE(S)\n\n' "$fails"
    exit 1
fi
printf '  clean\n\n'
exit 0
