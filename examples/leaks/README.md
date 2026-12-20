# `examples/leaks/`

Thirty-four fixtures: twenty-nine measured on the C backend only, three IR
backend pins, and two FLOW-03 labelled-jump fixtures measured on all three
backends (both below). The C ones are: R11's measurable gaps and their CLOSED
pins (seven, including the value-block residual and the `owned` twin of row
5); R16's revival leak (`revived_var.cell`, closed 2026-09-16) and ten closed
residuals (`branch_move`, `loop_jump_revival`, `value_block_revival`,
`revived_record`, `loop_cross`, `partial_nested_field`, `branch_field`,
`field_revival`, `return_in_loop`, `skip_revival_break`); the partial-move
pin; the owned scalar wrappers and the three owning-payload pins
(`owned_string_result`, `owned_string_err`, `owned_string_optional`); and two
regression pins for implemented features (`arc_box_move.cell` and
`early_return.cell`, below); and four gaps disclosed on 2026-09-17
(`discarded_result`, `field_store_old`, `match_string_temp`,
`unbound_list_temp`), of which `match_string_temp` closed the same day and
`discarded_result` (C leg) and `field_store_old` closed on 2026-09-21.
`unbound_list_temp` closed on all three backends on 2026-12-19. Each isolates exactly one
disclosed retain/release shape and loops it many times so a leak is a
stable count, not noise.

**These programs assert leaks that currently exist.** That is deliberate:
pinning the count in `tools/check.sh` is what makes a later fix to one of
R11's gaps *visible* (the pinned number drops) instead of silent, and what
makes a regression that makes one worse, or opens a new one, *fail the gate*
instead of shipping quietly. A file here that starts "failing" because its
count moved is reporting real information about codegen; the fix is in
`src/`, or in updating the pinned constant plus `docs/OWNERSHIP.md`'s row
when a gap has genuinely closed, never in loosening the check.

This is a **separate directory**, not more files under `examples/*.cell`,
specifically so these fixtures are invisible to the top-level corpus,
backend-agreement, and MLIR-lowering loops in `tools/check.sh` and
`examples/README.md`: they exist to be measured by `leaks`, not to declare a
`cell check` or backend-agreement contract of their own (though every one of
them does pass `cell check`). They used to say LLVM/MLIR refuse all of them;
measured 2026-09-21 with `cell emit --target=llvm` and `--target=mlir`, 18 of
the 31 emit through both and 13 (the `arc` and owning-payload shapes) are
refused by both. Only the three IR pins below are measured on an IR backend.

| Fixture | R11 row |
|---|---|
| `param_never_released.cell` | 1: a Cell body never released its own `arc` parameter; **CLOSED 2026-09-16** by admitting `owned` and `arc` parameters to the drop pass, kept and pinned at 0 |
| `struct_arc_field.cell` | 2: a struct holding an `arc` field was never dropped. CLOSED 2026-09-15 by per-struct drop glue, pinned at 0 |
| `unbound_shared_temp.cell` | 3: an unbound `arc` temporary unboxed for a `shared` parameter; **CLOSED @ `460b9a3`**, kept and pinned at 0 (`LEAK_UNBOUND_SHARED_TEMP`) |
| `block_scoped_local.cell` | 4: a block-scoped `arc` local is never released; **CLOSED 2026-09-15**, kept and pinned at 0 |
| `reassigned_var.cell` | 5: reassigning an `arc` `var` leaked the previous box; **CLOSED 2026-09-15** by the reassignment pre-drop in `emitAssign` (`src/cell/codegen/stmts.zig`), kept and pinned at 0 |
| `reassigned_owned_var.cell` | not an R11 row: row 5's `owned` twin. Reassigning an `owned` String or list var leaked the old value (4000 before on both witnesses, including two stores whose var is moved only afterwards); **CLOSED 2026-09-16** by extending `emitAssign`'s (`src/cell/codegen/stmts.zig`) pre-drop, decided per store from borrowck's `assign_liveness`, pinned at 0. A store whose target was already moved (R3a revival), or that sits in a `while` body moving it, keeps its leak by design and is not measured here |
| `owned_string_optional.cell` | owning `String?` (sub-project 4, 2026-09-17): every shape of `optional_string.cell` plus untaken temporaries and a reassignment, 1000 times; 0 on both witnesses (8000 allocations), ASan clean by hand; the release measured 5000 when emptied |
| `owned_string_err.cell` | owning `String` in `Err` and in both sides (sub-project 3, 2026-09-17): every shape of `results_err_string.cell` plus untaken temporaries, 1000 times; 0 on both witnesses (8000 allocations), ASan clean by hand; the `Err` release measured 4000 when emptied |
| `owned_string_result.cell` | owning `String` in `Ok` (2026-09-17): every shape of `results_string.cell`, 1000 times; 0 on both witnesses (8798 allocations), ASan clean by hand; the temporary-scrutinee release measured 2000 when removed |
| `owned_scalar_wrappers.cell` | not an R11 row: owned scalar `Result<T, E>` and `T?` values built, passed `owned`, returned, reassigned and dropped 1000 times. They hold no heap memory (scalar `T` and `E`), so the count is 0 on both witnesses; **pinned at 0 2026-09-17** so a future resource-bearing payload surfaces here instead of leaking silently |
| `revived_var.cell` | not an R11 row: OWNERSHIP.md R16's revival leak. A var moved and then revived (R3a) was never released at scope end (5000 before on both witnesses, one per drop point: body end, `return`, nested block end, `owned` parameter, list); **CLOSED 2026-09-16** by borrowck's per-exit liveness (`exit_liveness`), pinned at 0 |
| `value_block_local.cell` | the residual of row 4's closure: an `arc` local declared in a VALUE-position block was not released at that block's exit (measurable since 2026-09-15, when a block began to type as its tail); **CLOSED 2026-09-15** the same evening by `emitValueBlockDrops`, kept and pinned at 0 |
| `arc_box_move.cell` | not a gap: R10 move-into-`arc` at `let`, at a direct `-> arc` return, by assignment into a whole `var arc`, as an argument to an `arc` parameter and into a struct literal's `arc` field, all IMPLEMENTED 2026-09-16; pinned at 0 as a regression guard (a drift between borrowck's move and codegen's box is a double free or a leak). A move on one branch only leaks by design and is not measured |
| `partial_move_field.cell` | not a numbered row: a record with one owning field moved out was skipped whole, leaking its other owning field; **CLOSED 2026-09-16** by field-path move records in borrowck and `emitPartialRecordDrop` in codegen, kept and pinned at 0 |
| `partial_nested_field.cell` | R16 residual: a nested field whose sibling was moved (`p.inner.a` moved, `p.inner.b` leaked because the whole `inner` field was skipped); **CLOSED 2026-09-16** by recursing `emitPartialRecordDrop`, 1000 -> 0 |
| `branch_move.cell` | R16 residual 1: a var moved on one branch; **CLOSED 2026-09-16** by branch-end releases, 501 -> 0 |
| `loop_jump_revival.cell` | R16 residual 2: a revived loop-local at continue; **CLOSED 2026-09-16** by jump releases, 1000 -> 0 |
| `value_block_revival.cell` | R16 residual 3: a revived var in a value block; **CLOSED 2026-09-16** by value-block-end releases, 1000 -> 0 |
| `revived_record.cell` | R16 residual 4: a record revived after a whole move; **CLOSED 2026-09-16** by record-revival admission, 1000 -> 0 |
| `loop_cross.cell` | R16 residual: a var moved inside a `while` it was declared outside of; **CLOSED 2026-09-16** by after_loop releases, 1000 -> 0 |
| `branch_field.cell` | R16 residual 1 at field granularity: a field moved on only one branch of an `if` leaked on the other; **CLOSED 2026-09-16** by branch-end field releases (live here, dead after the merge), 1000 -> 0 |
| `field_revival.cell` | R16 residual: a field revived after it was moved leaked the new value; **CLOSED 2026-09-16** by retracting the revived path from `fieldWasMoved` (`src/cell/borrowck/scope.zig`), 1000 -> 0 |
| `return_in_loop.cell` | R16 residual: a `return` taken inside a loop after the loop revived a moved var released nothing; **CLOSED 2026-09-17** by keeping an accepted loop's `return` records live, 500 -> 0 |
| `skip_revival_break.cell` | R16 residual: a `break` that can be taken while the var is dead made the post-loop release unsafe, so the condition-false path leaked its revived value; **CLOSED 2026-09-17** by `after_loop_skip` releases, 500 -> 0 |
| `early_return.cell` | not a gap: a branch that always leaves keeps its moves out of the code after the `if` (2026-09-17); these shapes were refused before, so this is a regression pin at 0 |
| `discarded_result.cell` | not a numbered row: an owned String call result discarded in statement position is freed by no backend; 2000 (1000 calls, two results), disclosed 2026-09-17. **CLOSED 2026-09-21 in C:** 0; a discarded owned String call result is bound to a temporary and released at once (question 2 of the drop-pass spec, ruled fix-now). LLVM/MLIR still leak it: they have no drop pass |
| `field_store_old.cell` | not a numbered row: a store to an owned String field kept the old value unreleased in C; 1000, disclosed 2026-09-17. **CLOSED 2026-09-21:** 0 (`ALLOC=2000 FREE=2000`), ASan clean. A field store now pre-drops the old owned `String`/list value when borrowck vouches for the store (`field_assign_liveness`); an `exclusive` root, a record/optional/Result field and any store behind a loop move of the root keep the leak |
| `match_string_temp.cell` | not a numbered row: a `match` with string patterns over an owned String temporary never released it in C (1000, disclosed 2026-09-17); **CLOSED 2026-09-17** by releasing a call's owned String scrutinee at every arm end and on a `return`, `break` or `continue` from inside an arm. With an early `return` and a loop `break` added, 0 on both witnesses (4997 allocations), 4997 with the release emptied, ASan clean by hand. A binding arm that names the value keeps its leak by design |
| `unbound_list_temp.cell` | C, LLVM and MLIR release both fresh lists after their shared calls. Measured live blocks fell from 2000 to 0 on each backend. `../borrow_list_temp.cell` also checks nested calls, indexing, literals, ownership transfers and early exits with 15 balanced allocations. |

## IR backend pins

The LLVM and MLIR backends now share narrow HIR fall-through and terminal
scalar-return cleanup for String and scalar lists. Other exit paths still
lack IR cleanup. These rows are measured with ONE witness, the malloc
counter, because an IR object cannot take `leak_host.c`'s renamed `main`; each
also has a C row on both witnesses. A drop in an IR pin means a cleanup slice
landed and must be checked against answer and sanitizer evidence.

| Fixture | What it pins |
|---|---|
| `ir_owned_string.cell` | three owned Strings per call, including a direct-call replacement; C, LLVM and MLIR now pin 0 over 1000 calls (LLVM/MLIR previously 3000) |
| `ir_string_conversion.cell` | nine owned String allocations per call. Terminal scalar-return cleanup reduced LLVM/MLIR LIVE from 9000 to 1000. The direct record-owned field is released at scope end (2026-09-30); LLVM and MLIR now pin 0. C pins 0 |
| `ir_list_index.cell` | indexing allocates nothing; terminal scalar-return cleanup releases two host lists and an owned String per call. C, LLVM and MLIR pin 0 (LLVM/MLIR previously 3000) |
| `ir_list_literal.cell` | five scalar list buffers per call, 1000 calls; terminal scalar-return cleanup releases all five after evaluating the result. C, LLVM and MLIR pin 0 (LLVM/MLIR previously 5000); HIR scratch is not a second owner |
| `ir_fallthrough_string.cell` | First shared HIR cleanup: one owned String in an all-let fall-through body, 1000 calls. C 0 on both witnesses; LLVM/MLIR fell from LIVE=1000 to 0 after HIR inserted `cell_string_free` (2026-09-24) |
| `ir_fallthrough_list.cell` | Five owned scalar lists in an all-let fall-through body, 1000 calls. C 0 on both witnesses; LLVM/MLIR release each confirmed owner through `cell_slice_free` and pin LIVE=0. The list-literal scratch is not an owner (2026-09-24) |
| `ir_reassign_string.cell` | Straight-line owned String replacement: evaluate into nondroppable scratch, release the vouched old owner, then release the final owner at fallthrough. C, LLVM, and MLIR pin LIVE=0 for 1000 calls (2026-09-24) |
| `labelled_break.cell` | FLOW-03: `break :outer` from a nested loop crossing an owning local in each body; C releases both on the jump, 0 on both witnesses (a requirement, spec invariant 13); LLVM and MLIR 3000 (2026-09-22), 0 since HIR loop-exit releases (2026-09-29) |
| `labelled_continue.cell` | FLOW-03: `continue :outer` from a nested loop, the same shape; C 0 on both witnesses; LLVM and MLIR 6000 (2026-09-22), 0 since HIR loop-exit releases (2026-09-29) |
| `ir_return_in_loop.cell` | A `return` on the first iteration after an outer String is moved and revived, 1000 calls. C was already 0. LLVM/MLIR were LIVE=1000 until 2026-09-30, when HIR began releasing owners live at a `return` inside a loop; both now pin 0 |
| `ir_after_loop.cell` | IR twin of `loop_cross`: one revived String declared before the loop, 1000 calls. C was already 0. LLVM on the compiler from earlier the same day measured LIVE=1000. HIR now releases that owner once after the loop; LLVM and MLIR pin 0. `continue` is not a drop site |
| `ir_skip_revival.cell` | The dead `break` runs while the outer String is still moved; the other exit holds the revived String. LLVM on the post-after-loop compiler measured ALLOC=4000 FREE=3000 LIVE=1000. The dead break now jumps past the release; LLVM and MLIR pin 0. `once(0)` is the dead break and `once(5)` runs the free |
| `ir_unmoved_while.cell` | An unmoved owned String in a function whose body contains a `while`, 1000 calls. C was already 0. LLVM on the post-skip compiler measured ALLOC=1000 FREE=0 LIVE=1000. The function-end slice now releases it; LLVM and MLIR pin 0. The after-loop list stays empty |
| `ir_branch_field.cell` | A String field moved on one side of an `if`, 1000 calls of both paths. C was already 0. LLVM and MLIR on the post-unmoved compiler measured ALLOC=4000 FREE=1000 LIVE=3000, then 2000 after the keeping branch freed `p.a`. The scope-end drop frees `p.b` once on both paths, so LLVM and MLIR pin 0 |
| `ir_nested_field.cell` | A nested String field moved out of a top-level record, 1000 calls. C was already 0. LLVM and MLIR on the post-scope-end compiler measured ALLOC=3000 FREE=2000 LIVE=1000. The scope-end walk frees `p.inner.b` once, so LLVM and MLIR pin 0 |
| `ir_block_record.cell` | A record declared inside an `if` block, 1000 calls. C was already 0. LLVM and MLIR on the post-nested-field compiler measured ALLOC=2000 FREE=0 LIVE=2000. The block-end walk frees both fields once, so LLVM and MLIR pin 0 |
| `ir_param_record.cell` | An owned record parameter, 1000 calls. C was already 0. LLVM and MLIR on the post-nested-block compiler measured ALLOC=2000 FREE=0 LIVE=2000. The function-end walk frees both fields once, so LLVM and MLIR pin 0 |
| `ir_branch_nested.cell` | A nested String field moved on one side of an `if`, 1000 calls of both paths. C was already 0. LLVM and MLIR on the post-parameter compiler measured ALLOC=6000 FREE=5000 LIVE=1000. The keeping branch frees `p.inner.a` once, so LLVM and MLIR pin 0 |

Every LLVM/MLIR pin here is part of the default-target flip criterion
(`docs/superpowers/specs/2026-09-21-mod02-flow03-ir-first-design.md`,
Rulings): `--target` flips from C to LLVM only when all of them read 0.

`tools/check.sh` also measures two programs with their C hosts. In
`examples/owned_string.cell` the host frees the argument to `take` and the
caller frees the other eight allocations. All three backends print 44
with zero live blocks. In `examples/exclusive_aggregates.cell` the caller now
releases both original buffers after the unconditional setters and both
final values at exit. All backends print 7320 with four balanced allocations.
`examples/exclusive_replace.cell` tests repeated paired setters, an early
return and list growth, printing 135 with six balanced allocations.
`examples/exclusive_empty.cell` measures repeated replacement with an empty
list and subsequent refills. All five allocations are freed. The five
paired borrow spellings in `examples/exclusive_spellings.cell` balance all
twelve allocations, including the mixed keyword and sigil form.

`exclusive_conditional.cell` calls the same setter on two owners, one
preserved and one overwritten. Releasing both originals would double-free
the preserved one. Before guarded cleanup each backend left one buffer
live. Stage 7 now checks three allocations and three frees. The program
must print 104 and exit successfully. `examples/exclusive_guarded.cell`
also exercises an early return after a list write and two opposite arms.
The measured result on each backend is 4127 with seven allocations and
seven frees. The earlier compiler released only three.

R11's sixth disclosed gap (an `owned` String or list place bound as `arc`) was
never a runtime leak: it was a C type error, then a borrowck refusal, and since
2026-09-16 it is implemented at `let`, at a direct `-> arc T` return, by
assignment into a whole `var arc`, as an argument to an `arc` parameter and
into a struct literal's `arc` field, for a whole binding. It has no gap
fixture, because there was never a leak to pin, but all five implemented
positions are pinned at 0 by `arc_box_move.cell`: the
move is correct only while borrowck records the source as moved and codegen
boxes it and skips its drop, and a drift on either side shows up there.

Run them all, with the pinned expected counts, via `tools/check.sh`'s `leaks`
stage. That stage SKIPS loudly (not silently) when the macOS `leaks` tool is
unavailable.

Three `.c` files sit beside the fixtures and are part of how they are
measured, not fixtures themselves. `leak_host.c` is the real `main` for every
fixture: the emitted C is compiled with `-Dmain=cell_program_main`, and the
host runs it and then overwrites the stack before returning, because
`leaks -atExit` is a conservative scanner and used to find the last
iteration's three boxes through a stale stack slot, reporting 2997 for a
program that leaks 3000. `malloc_counter.h` and `malloc_counter.c` are the
independent witness: `-include`d into the emitted C and the runtime (never
into `malloc_counter.c` itself), they count every block obtained and never
freed and print `MALLOC_COUNTER ALLOC= FREE= LIVE=` to stderr at exit. The
stage requires the `leaks` count and LIVE to both equal the pin, so a pin can
never again move on one witness. The trap note on the leaks stage in
`tools/check.sh` carries the measurements that proved the under-count.
