# Cell Ownership Rules

Normative rules for the Cell borrow checker, written to be implemented directly
from this file.

**Snapshot: commit `9fb12af`, 2026-09-06, with corrections through `8dd5673`.** The compiler is under active
rewrite; `src/` moved twice while this was being written. Every "blocked on"
note below was re-verified against `9fb12af`, and several notes that an earlier
draft carried are now **unblocked**, because the parser gained field-access
nodes, structured patterns, and source spans. If a note here disagrees with the
source, believe the source.

**Implementation status.** `src/cell/borrowck.zig` is wired into `cell check`
and enforces R2 (use-after-move), R3 (move-out-of-borrow), R5 (shared XOR
exclusive), R8 (escaping borrow), R9 (`arc` grants shared access only: no
exclusive borrow of an `arc` place and no write through one), R14 (assignment
through an immutable place, including fields, and the second clause that
refuses reassigning a binding which already holds a borrow), and R15
(call-site annotation agreement). Diagnostics name
the place and land at the use site. That file's header comment is the
authoritative list and moves with the code; believe it over this paragraph.
Named-loan NLL slices 1 and 2 are enforced as described in section 0.3;
derived-loan propagation remains conservative. See [FEATURES.md](FEATURES.md)
for the current cross-backend matrix, rather than treating this historical
summary as an exhaustive rule inventory. **R11** retain-release insertion is implemented in the
C backend, with the gaps R11 itself names; **R10**'s move-into-`arc` is
implemented in the checker at `let`, at a direct `-> arc T` return, by
assignment into a whole `var arc` binding, as an argument to an `arc`
parameter and into a struct literal's `arc` field, for a whole `owned`
`String` or list binding (2026-09-16), and refused everywhere else. R10's other
direction, an `arc` value made UNIQUE, IS implemented, at six consumption
sites and with a total verdict that refuses a source it cannot classify. **R2.a**
(a move inside a loop) landed with `while`. **R18** (an `owned` binding may not
be initialized from a borrow) landed after a live double free that every borrow
SPELLING reached differently. **R2.b** (an `owned` position is
asked of the EXPRESSION, and a value that may yield a place on some paths is
refused rather than read) landed after four live double frees; it is the
general rule R10's first axis was a special case of. Stem pairing has
since landed (SPEC section 1.2).

---

## 0. Conventions

### 0.1 Diagnostic format

`src/cell/diag.zig` fixes the shape:

```
path:line:column: error: message
```

with the offending source line and a caret beneath it when the bag was
constructed with a source buffer. `Bag.err`, `Bag.warning`, and `Bag.note` each
take an `ast.Span`. Every diagnostic below is spelled as the `message` text and
should be pushed through one of those.

**Spans are available.** As of `262ee09` every `Expr`, `Stmt`, `Item`, and
`Pattern` is a `{ kind, span }` wrapper, and every token carries byte offsets
plus line and column. Rules that need two locations (a move and its later use)
have both, and should emit an `err` at the use and a `note` at the move. An
earlier draft listed span support as a prerequisite; it is done.

### 0.2 Terms

- **Place**: a binding, or a field path rooted at a binding (`buf`, `buf.len`).
  `ast.rootName` walks a field chain down to its base binding and returns null
  for anything that is not a place.
- **Move**: transfer of ownership away from a place. The source becomes
  **dead**.
- **Dead**: a place whose value has been moved out. Reading, borrowing, or
  passing a dead place is an error until it is reassigned.
- **Borrow**: a non-owning reference to a place, either `shared` (read) or
  `exclusive` (read and write).
- **Loan**: an active borrow, tracked from its creation to the end of its
  scope.
- **Live**: not dead, and not the source of an incompatible active loan.

### 0.3 Borrow scope: lexical, with a non-lexical end for named loans

**A loan lives from its creation to the end of the innermost enclosing block,
or until its holder can no longer be reached, whichever comes first.**

Three exceptions narrow the lexical bound, and the first two make the common
case work without analysis:

1. A borrow created as a call argument (`f(shared x)`, `f(&x)`) ends when that
   call statement completes. It does not survive to the end of the block.
2. A borrow created inside an `if` condition or a `match` scrutinee ends when
   that expression finishes.
3. **A NAMED loan ends as soon as its holder is provably never reached again.**
   This is the non-lexical rule, and it is enforced: `src/cell/borrowck/nll.zig`'s
   `loanStatusAt` decides it, and all four conflict sites (a new borrow, a
   read, a move, an assignment) skip a loan it calls dead.

```cell
pub fn main() {
    let owned buf = Buffer { len: 0 }
    let exclusive e = &mut buf
    grow(exclusive e, shared 1)
    let copy n = read(&buf)         // accepted: `e` is dead after the call
}
```

`examples/nll_dead_borrow.cell` is the corpus form of this, one function per
conflict site.

#### What "provably never reached again" means, exactly

Two conditions, both required. Neither can see what the other sees, and
together they cover a loan's whole live range:

- **Forward.** The holder is mentioned nowhere from the statement being checked
  to the end of the block that owns the loan. The current statement counts in
  FULL, and so does any statement containing an inner block, so a use nested
  anywhere inside the current statement, and a use only a second loop iteration
  reaches, both read as "used".
- **Window.** Between the loan's own `let` and the statement being checked, at
  the loan's own block level, the holder is mentioned only as a **direct
  argument of a call** (optionally under an ownership keyword or a `&`/`&mut`
  sigil). Every other mention -- a `let` initializer, either side of an
  assignment, a `match` scrutinee or guard, a struct-literal field, a list
  element, an `if`/`match`/block value position -- ends the analysis in
  `ineligible`, which rejects.

The whitelist is stated as the complement on purpose. It does not enumerate the
positions that propagate a reference and assume the rest are safe; it names the
one position that provably cannot, and rejects everything else. **Rejecting is
always safe here. Only acceptance needs proof.**

#### Why a direct call argument cannot propagate a reference

R8. A callee may not return a `shared` or `exclusive` borrow and may not store
one in a struct field. Cell has no lifetime parameters, no references inside
aggregates, and no closures, so a callee has nowhere to put what it is handed.
`src/cell/borrowck/tests_core.zig` carries a test named for this invariant; **if lifetime
parameters ever land, that test fails and this rule must be revisited with
it.**

#### Why this needs no control-flow graph

The same R8 argument. A loan value cannot escape the block that created it, so
its region is already bounded by the holder's lexical block, and the
non-lexical rule only shrinks that bound. "Is there a forward path from here
that still reaches this loan" is therefore answerable syntactically in this
language. An earlier revision of this document said revisiting 0.3 was gated on
a real control-flow graph; that was wrong, and the checker was not ported to
one.

`src/cell/liveness.zig` was measured against this and rejected: it is
SLOT-level where the borrow checker is PLACE-level (`buf` versus `buf.len`),
and its own doc comment records an unclosed allocation-order drift whose
failure direction is "a live slot reads as dead", which for a borrow checker
means accepting too much. It stays reserved for R16's drop pass.

#### What is deliberately NOT implemented

A **taint closure over derived bindings**. `let exclusive f = e` copies the loan
into a second holder, and the checker does not follow it: any such mention
makes the loan `ineligible`, so the program is rejected. That is conservative,
not unsound, and `examples/rejected/aliasing.cell` plus the last function of
`examples/nll_dead_borrow.cell` pin it.

Every program accepted under the older, purely lexical rule is still accepted,
so this relaxation cannot break source compatibility.

### 0.4 What the checker walks

**This prerequisite is now met.** As of commit `8dd5673` the checker has a
scope stack. Re-measured: a file where `a()` declares an immutable `x` and
`b()` assigns to an otherwise undeclared `x` now reports
`unknown identifier 'x'`, where before `8dd5673` it reported the immutability
error, which was the right diagnostic for the wrong reason.

Everything below was written against the older, module-wide symbol table, and
R13.4 named fixing it as the blocking prerequisite. It no longer blocks. Verify
the scope stack's shape against `src/cell/typecheck.zig` before building on it,
rather than against this paragraph.

---

## 1. Moves and use-after-move

### R1. Ownership defaults to `owned`

An omitted annotation means `owned`, in every position: parameters, struct
fields, `let`, and `var`. That is what the parser does
(`parseOwnership() orelse .owned`) and the checker must agree.

The consequence is the first thing to teach users: **a bare call argument
moves.**

```cell
pub fn take(owned b: Buffer) { }

pub fn main() {
    let owned buf = Buffer { data: [], len: 0 }
    take(buf)      // moves, because the parameter is owned
    take(buf)      // R2 violation
}
```

### R2. Using a place after it is moved is an error

A place is dead after it is:

- passed to an `owned` parameter,
- returned,
- bound to a new `owned` binding (`let owned b = a`),
- assigned to another place,
- moved into a `match` arm binding (R7).

```cell
pub fn main() {
    let owned buf = Buffer { data: [], len: 0 }
    take(owned buf)
    grow(exclusive buf, shared 16)
}
```

> `err: use of 'buf' after it was moved`
> `note: 'buf' was moved here by the call to 'take'`

Corpus: `examples/rejected/use_after_move.cell`, which passes `cell check`
today and must not once this rule exists.

**A branch that always leaves does not reach the code after its `if`
(2026-09-17).** When an `if` branch provably ends in `return`, `break` or
`continue` (its last statement, or a trailing `if`/`else` whose branches
both do), its moves stay out of the state after the `if`: a `break` already
saved its state for the code after the loop, a `continue` already met R2.a,
and a `return` left the function. `if c { return s }; return s` is accepted.
A branch that only sometimes leaves still merges. The same rule applies to
`match` arms, and a trailing `match` diverges when every arm does (sound
because every backend aborts on an unmatched value). Corpus:
`examples/early_return.cell` (1124 on all three backends), `examples/leaks/early_return.cell` (pinned at 0). Plan:
`docs/superpowers/plans/2026-09-17-early-return-divergence.md`.

**That list names the forms a PLACE takes, and reading it as a list of
initializers is what R2.b below exists to correct.** Every one of the five
positions asked `placeOf` first and READ anything else, so an `owned` slot
filled by a `match` double freed. R2.b is where the question is asked of the
expression instead.

**The fifth entry STILL OVERCLAIMS, and this was measured rather than assumed.**
"Moved into a `match` arm binding (R7)" is not enforced as a MOVE: the
scrutinee is not moved at all, and R7's consumption clause below refuses the
consumption instead of performing the move. Read the entry as "consuming an
arm binding is refused", not as "the scrutinee is dead after the match".
Before that refusal existed:

```cell
pub fn mk() -> String;
pub fn take(owned s: String);

pub fn main() {
    let owned s1 = mk()
    match s1 { x => take(owned x) }
}
```

emits `cell_string_t x = s1;`, then `cell_take(x)` frees the buffer, then
`cell_string_free(&s1)` frees it again: **AddressSanitizer double free, exit
134**, measured at `1dd0e6b`. It behaves identically whether the scrutinee is a
plain place or a value shape (`match (match c { 0 => s1, _ => s1 }) { ... }` is
also 134), which is what tells it apart from R2.b: R2.b is about a consumption
site asking the wrong question, and this is a consumption site that asks no
question. It was **not fixed there**, deliberately; it is fixed under R7 below,
and by a REFUSAL rather than by the move. Moving the scrutinee changes what
`wasMoved` reports for every arm binding, and `codegen.zig`'s `pendingDrops`
reads exactly that, so it remains a separate change with its own measurement.

### R3. Moving out of a borrow is an error

A `shared` or `exclusive` parameter is not owned, so it cannot be moved from,
and neither can a field of one.

```cell
pub fn steal(exclusive b: Buffer) -> Buffer {
    return b
}
```

> `err: cannot move out of 'b': it is an exclusive borrow, not an owner`

The same applies to `shared`, with `shared borrow` in the message. Returning a
field of a borrow (`return b.data`) is the same error, reported on the field
path. `ast.rootName(&expr)` gives the binding to name in the message.

R3 is the move direction. **R18 below is the same principle read the other
way**: a borrow cannot hand ownership to a binding either.

### R18. An `owned` binding may not be initialized from a borrow

An `owned` binding takes ownership and is destroyed at the end of its scope
(R16). A borrow does not confer ownership, so the two cannot be combined: the
lender is still live, still owns its value, and is still dropped, and the
binding is dropped as well.

```cell
pub fn fresh() -> [Int];

pub fn main() {
    var owned list = fresh()
    let owned xs = &list
}
```

> `err: cannot bind a borrow of 'list' to the 'owned' binding 'xs': a borrow does not confer ownership`
>
> `note: R18: an 'owned' binding is destroyed at the end of its scope (R16), so binding one to a borrow frees the lender's value twice; write 'let shared xs' or 'let exclusive xs' to hold the borrow`

**This was a live double free, and the numbering is late because the rule is.**
Measured at `b61a107`: `cell check` exit 0, the emitted C carrying
`cell_slice_free(&xs)` and `cell_slice_free(&list)` for one buffer,
`cc -fsanitize=address` exit 0, and running it
`AddressSanitizer: attempting double-free` at **exit 134**.

**Asked of the whole initializer, and of every spelling.** R13.0 says the sigil
and keyword borrows are spellings of one construct, and before this rule they
got three different answers:

| `let owned xs = ...` | drops emitted | result |
|---|---|---|
| `&list`, `&mut list`, `&var list`, `&exclusive list` | 2 | exit 134, double free |
| `shared &list`, `exclusive &list` | 2 | exit 134, double free |
| `let xs = &list` (R1 default) | 2 | exit 134, double free |
| `shared list`, `exclusive list` | 1 | exit 0, and the lender silently MOVED |

`&list` and `shared list` emitted byte-identical C, so the initializer lowering
was never the defect; the number of scheduled drops was. `checkLetInit` opened
with a branch matching `refKind` -- the sigils -- that created a loan without
reading the binding's ownership, and returned before the `owned` move could
run. The keyword spellings missed that branch, fell through, and moved the
lender out from under a written `shared` prefix, which is the same defect
wearing exit 0.

The last two rows are why the rule refuses **all** of them. A fix that left
them split would be wrong even where the split is safe-versus-safe: the
language says they are one construct.

**Enforced by one question, not a list.** `src/cell/borrowck.zig` asks
`borrowSource` -- the classifier R14's rebinding clause already uses -- once,
above every branch that could answer differently. Its switch is exhaustive with
no `else`, so a new expression kind fails to compile rather than falling
through permissively, and a new borrow spelling is refused without a second
edit at this site. It also reaches shapes no enumeration would have listed: a
borrow supplied by one arm of an `if` or a `match`, and a callee whose declared
return type is a borrow.

**Not covered, stated rather than left to be found.** `.unresolved` is not
refused at this position, because R2.b's `ownedMoveSource` is total at the same
site and already reports the useful half of that set. What is left is a callee
this checker cannot resolve, which typecheck reports as an unknown name; an
indirect call returning a borrow would slip through, and this grammar has no
function values to write one with. The rule is also scoped to `owned`: an `arc`
or `copy` binding initialized from a borrow is R10's and R12's question, and
neither is asked here.

`examples/rejected/owned_from_borrow.cell` is the corpus form and lists every
spelling. `examples/let_binding_modes.cell` holds the legal neighbours the rule
must not eat: `let shared s = &buf` and `let exclusive e = &mut buf`.

### R2.a. A move inside a loop is a use-after-move on the next iteration

Moving out of a place declared **outside** a loop body, from **inside** that
body, is an error unless the place is reassigned before the body ends.

```cell
var owned buf = make()
var i = 0
while i < 3 {
    take(owned buf)
    i = i + 1
}
```

> `err: 'buf' is moved inside a loop, so the next iteration would use it after the move`
> `note: 'buf' is declared outside this loop; assign to it before the end of the body to revive it`

**Why this rule has to exist.** Section 0.3 chose lexical loans on the stated
ground that they are decidable in one pass with a scope stack and need no
control-flow graph. A loop is a back edge, which breaks that assumption
directly: the single pass marks `buf` dead once and never revisits it, so
nothing catches the second iteration.

**How it is checked.** A place moved inside the body and still dead when the
body ends would be read dead on the next iteration. The dead list already
tracks exactly that, and R3a already REMOVES a place from it on assignment, so
"still dead at the end of the body" is precisely "moved and not revived".
Revival therefore works for free:

```cell
while i < 3 {
    take(owned buf)
    buf = make()        // R3a revives it; the loop is accepted
    i = i + 1
}
```

A place declared **inside** the body is fresh each iteration and is never
subject to this rule.

**Jumps, the condition, and every path out of the loop (2026-09-16).** Until
this date R2.a was checked at ONE point, the fall-through end of the body.
That enumerated one back-edge source and asserted a property of all of them,
and five shapes escaped it. Each was accepted by `cell check` (exit 0) and ran
as an AddressSanitizer double free (exit 134) at `05116dc`:

| Shape | What escaped |
|---|---|
| `take(v); if d { continue }; v = make()` | a `continue` between the move and the revival reaches the next iteration with `v` moved |
| `take(v); if d { break }; v = make()`, then `take(v)` after the loop | a `break` leaves the loop with `v` moved |
| `while consume(v) { v = make() }`, then `take(v)` | the final, failing condition moves `v` |
| `take(a)` before the loop, then `take(b); a = make()` in the body | reviving `a` removed its dead-list entry with `swapRemove`, which moved `b`'s entry below the index the body-end check started from |
| `take(v)` before the loop, `v = make()` in the body, then `take(v)` | a body may run zero times, so after the loop `v` is still moved |

The brief for this fix named the first three plus nested forms of the first
two, and a condition move with no revival. The last two rows were found by
measurement while fixing the first three. R2.a now asks the same question at
every point that reaches a next iteration or the code after the loop:

- **At a `continue`.** A place declared outside the loop, moved in its
  condition or body and not revived, is refused with R2.a's text and a note
  at the jump:

  > `err: 'v' is moved inside a loop, so the next iteration would use it after the move`
  > `note: this 'continue' is reached before 'v' is assigned again`

- **At the end of the body.** The same test applies, and a move already
  reported at a `continue` is not reported twice.
- **In the condition.** The condition is part of the loop. A move in it that
  the body does not revive is refused at the body end, because the next
  evaluation reads the moved place.
- **After the loop.** A place is dead when it is dead on ANY path out: the
  body end, any `break`, or a failing condition. The failing-condition state
  includes the state before the loop. A later use is then plain R2.
- **What "moved in the loop" means.** The place was not already dead when the
  loop was entered. The checker compares against a copy of the entry state,
  not an index, so a revival's reordering cannot hide a move. A place already
  moved before the loop and still moved at a `continue` restarts the body in
  the state the walk checked, so it is not reported.

Only the loop a jump TARGETS is consulted: the innermost `while` for a plain
jump, the loop it names for `break :outer` or `continue :outer` (SPEC 7.7,
2026-09-22). No loop in between is asked, because control on that path never
reaches its back edge or its after-loop point. So `continue :outer` after
moving a place declared inside the outer body is accepted (the next outer
iteration declares it afresh; `examples/labels.cell`, `moved_then_continue`),
and the same jump after moving a place declared before the outer loop is
refused (`examples/rejected/labelled_continue_move.cell`). A `break :outer`
taken while a place is moved leaves it dead after the OUTER loop, and not
after the inner one. An inner loop's plain `break` state reaches the outer
body through the inner loop's own union, so a skip-revival `break` in an inner
loop is refused at the outer body end. Corpus:
`examples/rejected/skip_revival_jump.cell`, which carries the measurements.

**This rejects some safe programs, by decision.** Take a place that is
assigned at the top of the body before any use, then moved before a
`continue`. That program is refused:

```cell
while c {
    v = make()
    if d { take(v); continue }
    v = make()
}
```

The program is safe, because the next iteration assigns `v` before reading
it. This rule does not track which statements a path reaches before its
first read. The same was already true of a body that moves at the end and
revives at the top. Donald ruled on 2026-09-16 to take the conservative fix
now and relax it later with a precise walk that knows a path ends at a jump.
That walk must not re-walk the body, because a second walk breaks the
binding-id lockstep with codegen (see R16).

### R2.b. An `owned` position is asked of the EXPRESSION, and an undecidable one is refused

R2's list above names the forms that move a **place**. Every consumption site
used to ask `placeOf` first: a place moved, and **anything else fell through to
an ordinary read**. That is an enumeration of place initializers standing in
for a claim about every initializer, and `placeOf` returns null for a `match`,
so this was accepted:

```cell
pub fn mk() -> String;
pub fn use_it(shared s: String) -> Int;

pub fn main() {
    var copy c = 0
    let owned s1 = mk()
    let owned s2: String = match c { 0 => s1, _ => s1 }
    print_int(use_it(shared s2))
}
```

`s1` was READ rather than moved, `wasMoved(s1)` stayed false, and codegen's
`pendingDrops` kept **both** `s1` and `s2`, because both are droppable,
`.owned`, have a drop call and are not moved. `emitValueInto`'s leaf emitted a
bitwise `_cell_t0 = s1;`, so the two headers held one buffer:

```
cell check                  exit 0
cc -fsanitize=address       exit 0
running it                  exit 134   AddressSanitizer: attempting double-free
```

Measured at `0e82266`. **There is no `arc` in this program.** It is ordinary
`owned String` code and it predates all of the `arc` ownership work; R10's axis
1 closed exactly this shape for `arc` sources and left it open for every other
source, which is what makes this the general rule and R10 a special case of it.

> `err: cannot bind the place 's1' reached through a branch to 'owned' binding 's2': which owned place it gives up cannot be resolved here`
> `note: R2 moves a place, not a value that may yield one on some paths and not others; bind the value to a name first, or produce a fresh value on every path`

**Why refusal and not a move.** A `match` yielding a place from two arms is two
potential moves of ONE value, and deciding which arm ran is the dataflow
question section 0.3 deliberately does not answer. Reading it, which is what
happened before, is the one answer that is definitely wrong. Refusing is the
same trade 0.3 already made and carries the same guarantee: a program accepted
under this rule stays accepted under a real control-flow analysis.

**The classifier is total.** `ownedMoveSource` returns `no_owned_place`,
`place`, or `unknown`, and `unknown` is REFUSED. It is not an optional whose
"none" means permit, because that is the permissive default all three of R10's
widenings escaped through. A place reached through a branch is never `place`:
`ownedMoveBranch` promotes it to `unknown`, so no recursive arm can hand a
movable place back up.

**Six consumption sites, and the count is the point.** The brief that opened
this rule named four and two of the ones it did not name were live:

| Position | At `0e82266` |
|---|---|
| `let owned s2: String = match ...` | ASan double free, exit 134 |
| `s2 = match ...`, writing into an `owned` place | ASan double free, exit 134 |
| a call argument to an `owned` parameter | ASan double free, exit 134 |
| a `return` whose declared return type is not `arc` | ASan double free, exit 134 |
| an `owned` struct field in a literal | ASan double free, exit 134 after the copied field is moved out; now refused for resource-bearing destination types |
| a list-literal ELEMENT | latent: slice elements are never released (R11) |

The struct-field position now classifies the declared destination type. A
resource-bearing owned field permits only a fresh value; a place, borrow,
match alias or unresolved source is refused because aggregate transfer is
absent: copying a place into the field would leave two owners of one buffer.
The scope-end release of a partially moved record's unmoved fields (closed
2026-09-16, below) does not change that, since it releases each field once
and cannot tell that another binding shares it. Scalar and recursively
resource-free fields
retain the existing behavior. List elements remain a separate transfer and
release gap.

**What still compiles**, since "refused" has to be scoped to mean something:

```cell
let owned s2: String = s1                                  // moves, R2 unchanged
let owned s2: String = match c { 0 => mk(), _ => mk() }     // fresh on every path
let owned n: Int = match c { 0 => 1, _ => 2 }               // scalar arms
let owned b: Box = Box { s: mk() }                          // fresh field value
```

**Resource-free places are exempt (ruled by Donald 2026-09-22).** A place
reached through a branch whose TYPE owns no resource is READ, not moved:
`ownedMoveBranch` asks `placeResourceShape`, the classifier R12 and the
struct-field site already use, and a `.no_resources` answer yields
`no_owned_place`. Reading such a place copies no buffer and nothing drops it,
so no path can free it twice. So this compiles again, as it did before
`0e82266`:

```cell
pub fn pick(copy c: Int, copy a: Int, copy b: Int) -> Int {
    return match c { 0 => a, _ => b }        // accepted
}
```

The exemption is asked of the type and never of the mode. An exemption for
every `copy` place was considered and rejected when this rule landed, and that
rejection stands: `copy String` is spellable, and a shallow header copy of one
frees a live buffer (R12 now refuses the `copy String` declaration itself). A
`String`, a list, an `arc` aggregate, or a record holding any of them is still
refused through a branch, and a place whose shape does not resolve falls to the
refusal too. One consequence to know: a resource-free place read through a
branch is not marked moved, so it stays usable afterwards, while the same place
moved directly (`let owned n = a`) is moved. Neither frees anything.
Tests: `R2.b exempts a place whose type owns no resource, and still refuses one
that does` in `src/cell/borrowck/tests_arc.zig`.

Corpus: `examples/rejected/owned_move_through_match.cell`, which carries the
measurements.

**Where R2.a is conservative, stated plainly.** A body that always `break`s
before reaching the move is rejected anyway, because R2.a does not track
which paths reach the end of the body, and neither does its `continue`
clause (see the `v = make()` example under R2.a). That is the same trade
section 0.3 already made, and it carries the same guarantee: every program
accepted under this rule is still accepted under a real control-flow
analysis, so tightening now and relaxing later never breaks source
compatibility. **Until 2026-09-16 this paragraph implied the rule was also
sound, and it was not:** a `break`, a `continue`, a condition move, a
revival's reordering of the dead list, or a zero-iteration body could carry
a move past the one point R2.a checked. See R2.a's jump clause.

### R3a. A moved-from place may be revived by assignment

Assigning a fresh value to a dead place makes it live again. This is the escape
hatch that keeps R2 usable.

```cell
pub fn main() {
    var owned buf = Buffer { data: [], len: 0 }
    take(owned buf)                       // buf is dead
    buf = Buffer { data: [], len: 0 }     // buf is live again
    take(owned buf)                       // fine
}
```

The target must be mutable, so R14 applies first: reviving a `let` binding is
an immutable-assignment error, not a revival.

### R4. Any number of `shared` borrows may coexist

Shared borrows do not conflict with each other:

```cell
pub fn main() {
    let owned buf = Buffer { data: [], len: 0 }
    read(shared buf)
    read(shared buf)
}
```

### R5. Shared XOR exclusive

**While an `exclusive` loan of a place is live, no other loan of that place,
shared or exclusive, may exist, and the place itself may not be read.** While
any `shared` loan is live, no `exclusive` loan may be created.

This is the core aliasing rule and the reason the model is worth having.

```cell
pub fn main() {
    let owned buf = Buffer { data: [], len: 0 }
    let exclusive e = &mut buf
    read(shared buf)
    use_it(e)
}
```

> `err: cannot borrow 'buf' as shared: it is already borrowed as exclusive`
> `note: the exclusive borrow starts here and lasts to the end of this block`

The reverse case:

> `err: cannot borrow 'buf' as exclusive: it is already borrowed as shared`

And reading the owner directly through an exclusive loan:

> `err: cannot use 'buf' while it is exclusively borrowed`

Under the call-argument exception in 0.3, `read(shared buf)` followed by
`grow(exclusive buf, shared 1)` on consecutive statements is fine, because the
first loan ended when its call finished. Only loans bound to a name persist to
the end of the block.

**CLOSED; the paragraph below is history.** Measured 2026-09-21: the example
above reports exactly the two diagnostics shown, because `borrowck.zig` records
`let exclusive e = &mut buf` as a named loan of `buf`, and R5 is in its
header's enforced list.

**Still blocked, but only halfway.** `let exclusive e = &mut buf` parses and
builds a `unary` node with `UnaryOp.ref_exclusive` over an `ident`, so the
provenance *is* recoverable from the AST: walk the initializer, and if it is a
reference unary, record the binding as a loan of `rootName(operand)`. What is
missing is the checker state to hold that, not information in the tree.

### R6. Field borrows are disjoint

Borrowing `buf.data` and `buf.len` at the same time is legal, because they are
different places. Borrowing `buf` while `buf.len` is borrowed is not.

```cell
pub fn main() {
    let owned buf = Buffer { data: [], len: 0 }
    let exclusive d = &mut buf.data
    take(owned buf)
}
```

> `err: cannot move 'buf': its field 'buf.len' is borrowed`

Conflict test: two places conflict if either is a prefix of the other.

**Unblocked.** An earlier draft called this blocked on the parser, and that is
no longer true: `Expr.field` carries a real `base` pointer and a field name, so
a place can be represented as the vector of names from `rootName` outward and
compared by prefix. Nothing in the tree is missing.

### R7. A pattern binding inherits the scrutinee's ownership

Matching on an `owned` place moves it into the arm's bindings. Matching on a
`shared` borrow binds `shared`. Matching on `exclusive` binds `exclusive`.

**Owning `Ok`, `Err` and `Some` payloads (implemented 2026-09-17, C backend;
the error side is sub-project 3, `String?` sub-project 4).** For a Result with an owning String side the
binding on that side says its mode (`Err(owned e)`/`Err(shared e)` mirror
the `Ok` forms below; falsified the same way, an ASan double free at exit 134
without the arm's move). `Ok(owned s)` MOVES
the scrutinee place on that arm only: the per-arm merge leaves it live on the
other arms (released there by the branch-end records) and maybe-dead after
the match, so a later use is an R2 error. `Ok(shared s)` creates a lexical
shared loan on the scrutinee for the arm (R4/R6 refuse moving it inside).
A bare binding, and any mode where it means nothing, is refused by the type
checker. Construction `Ok(x)` is an owned position: a place whose type owns
resources is moved (R2), an alias is refused (this rule), and an undecidable
value that may own one is refused (R2.b); a place the checker cannot type is
only read, and codegen copies its header into the Result
(`cell_string_clone`), so no buffer has two owners. Falsified: removing the
arm's scrutinee move makes `examples/results_string.cell` an AddressSanitizer
double free (exit 134).

```cell
pub fn main() {
    let owned c = classify()
    match c {
        other => consume(owned other),
        _ => 0,
    }
    use_it(shared c)
}
```

> `err: use of 'c' after it was moved`
> `note: 'c' was moved here by the match on it`

If any arm moves out of the scrutinee, the scrutinee is dead after the whole
`match`, not just in that arm.

**Unblocked for the patterns that exist.** `match` parses, and `Pattern.Kind`
has a real `binding` case, so a binding pattern can be given the scrutinee's
mode today. Two caveats stay: `Pattern` has no subpattern case, so this rule
cannot yet reach a payload binding (`Some(x)` does not parse, SPEC 8.3); and
the parser decides binding-versus-variant by whether the first letter is
uppercase, so a lowercase enum variant will be treated as a binding and
silently moved. That heuristic is the checker's problem to remove, and until it
is removed R7 inherits it.

#### R7's consumption clause: an arm binding may not be consumed while the scrutinee still owns the value

**Enforced.** `borrowck/`: `ArmOrigin` (`model.zig`) and `ownedMoveSource`'s
`.aliases_place` (`arc.zig`).

The scrutinee is READ, never moved, so an arm binding is an ALIAS of it and not
a second owner. Every `owned` consumption site asked `placeOf`, got a perfectly
good place rooted at the arm binding, and moved THAT, leaving the scrutinee
live and both headers holding one buffer.

```cell
pub fn main() {
    let owned s1 = mk()
    print_int(match s1 { x => take(owned x) })
}
```

> `err: cannot pass the match binding 'x' aliasing 's1' to 'owned' parameter 's': the scrutinee still owns the value`
> `note: R7 does not move the scrutinee yet, so a match binding is an alias and not a second owner; consuming it frees a buffer the scrutinee's own drop frees again`

Measured at `4698dbc`, that program was `cell check` exit 0, `cc
-fsanitize=address` exit 0, running it exit 134. **Eleven shapes were live**,
not the one the brief named: the call argument, a `return`, an assignment into
an `owned` place, a `var owned` scrutinee, an `[Int]` scrutinee, a `shared [T]`
parameter as scrutinee, an arm binding nested one `match` deep, a multi-arm
`match` where only the last arm consumes, the same inside a `while`, an
`arc [Int]` place whose arm binding launders R10 (`take_list(owned a)` was
already refused, `match a { x => take_list(owned x) }` was exit 134), and that
`arc` case nested one deep as well.

**The condition is "does anything else still own this", not "is this an arm
binding".** A scrutinee with no place behind it -- a call result, a literal, a
fresh aggregate -- has no other owner, so
`match make() { x => take(owned x) }` still lowers and still runs (measured
exit 0 before and after).

That answer does **not** propagate to a nested `match`, and the first version of
this rule was wrong to let it. It reasoned that a scrutinee which is itself a
whole temporary arm binding has no other owner either, so
`match fresh() { x => match x { y => take(owned y) } }` could stay accepted.
Sound about ONE consumer, false about two:

```cell
match fresh() { x => match x { y => take(owned y) } + take(owned x) }
```

was **exit 134** under that version. `x` and `y` are two different bindings
holding one buffer, so R2's use-after-move cannot see it, and nesting a `match`
is the ONLY construct in this grammar that makes two live handles on one value
(`let owned y = x` moves `x`, which is why the `let` spelling was already safe).
The single-consumer nesting is therefore a documented over-refusal, and closing
the class beats keeping one contrived program.

**It reads, and does not refuse, at the struct-field and list-element
positions**, exactly as a plain `.place` does there. `Tag { name: x }` with an
aliasing `x` and `Tag { name: s1 }` with the scrutinee itself are one latent
hazard, R11's record drop and element release, and neither is a double free
today.

**The designed follow-up: MOVE the scrutinee instead.** Moving is the better
semantics, it would make `take(owned s1)` after the match report use-after-move
for the right reason instead of being silently accepted, and it would let the
refusals above become moves. It is not done yet because it changes `wasMoved`
for every arm binding and `codegen.zig`'s `pendingDrops` reads exactly that, so
it reschedules drops: three separate fixes in this repository shipped a new
silent miscompile in the fixer's own first commit by changing what a binding
holds or when it is dropped without asking what reads that. It needs its own
measurement of the emitted C, not a rider on a refusal.

**Residual, disclosed rather than left to be rediscovered.** The `.temp` row is
accepted today only because nothing drops a call temporary. So
`match make() { x => take(owned x) }` and its `arc` spelling LEAK rather than
double free, which is the safe direction under the same asymmetry R11 uses, and
they become double frees the day precise drops land. Whoever lands those drops
must revisit `ArmOrigin.temp`.

**Resolved by conservative refusal.** R2.b formerly left a plain place as a
READ at the struct-literal field position. That was unsafe whenever the copied
field was later moved back out:

```cell
let owned s1 = make()
let owned t: Tag = Tag { name: s1 }
take(owned t.name)
```

was exit 134. `t.name` was a bitwise copy of `s1` at a different place, so R2
saw no use-after-move and both were freed. The checker now refuses the field
initializer without pretending to move `s1`; true transfer remains blocked on
aggregate transfer. Releasing a record's unmoved fields at scope end, closed
2026-09-16, is a different half and does not unblock it.

Corpus: `examples/rejected/owned_move_through_match_binding.cell`.

### R8. A borrow may not outlive its referent

A function may not return a `shared` or `exclusive` reference, and may not
store one in a struct field, because Cell has no lifetime parameters to relate
the reference to its source.

```cell
pub fn peek(shared b: Buffer) -> shared Buffer {
    return b
}
```

> `err: cannot return a shared borrow: Cell has no lifetime annotations, so the borrow cannot be proven to outlive the call`
> `note: return an 'owned' or 'arc' value instead`

This rule is a deliberate simplification for this revision; lifetime parameters
would replace it. Until then, a function that wants to hand back a reference
must hand back an `arc`. R11's "do not retain for a `shared` parameter"
optimization depends on this rule holding.

---

## 2. `arc`

### R9. `arc` grants shared access only

An `arc` value may be read and may be retained. It may **not** be mutated, and
it may not be borrowed as `exclusive`.

```cell
pub fn rename(arc n: String) {
    n = "other"
}
```

> `err: cannot assign through 'n': 'arc' grants shared access only`
> `note: mutation through 'arc' needs interior mutability, which Cell does not have yet`

**IMPLEMENTED in `borrowck.zig`.** The rule has two halves and they are
enforced at different places, because they ask different questions.

**The borrow half: an `arc` place may not be borrowed as `exclusive`.**
Enforced in `createLoan`, which is the ONE point every exclusive loan passes
through, so the keyword form (`grow(exclusive s, ...)`), both sigil forms
(`&mut s`, `&exclusive s`), and both `let` forms (`let exclusive e = &mut s`,
`let exclusive e = s`) are all covered by one check rather than by five copies
of it. A `shared` borrow of an `arc` place stays legal, which R10's table
requires: it borrows the pointee without retaining, and R8 keeps it inside the
block.

**The mutation half: an `arc` place may not be written through.** Enforced in
`checkAssign`, asked of the STRICT prefixes of the target's path. `b.n = 2`
where `b` is `arc` mutates the shared value and is refused; `b = other` where
`b` is a `var arc` REBINDS the handle, does not touch the shared value, and
stays legal (it is R11's leak of the previous box, not R9's rule).

**R9 prints its own message for a write through a MUTABLE `arc` holder only**,
which today means a `var arc` binding. `let arc b` then `b.n = 2`, and an
`arc n: Buffer` parameter then `n.len = 1`, are both refused too, but by R14's
immutability check, which runs first and reports `cannot assign to immutable
binding`. Measured, both of them. The program is refused either way and no
mutation escapes; what varies is which rule explains it. Stating it here rather
than letting "R9 owns writes through `arc`" be read as more than it is, since
an overclaimed guarantee is exactly what this rule's implementation was
answering.

**The classifier is total and walks the whole chain**, the binding plus every
field segment, and a step whose annotation cannot be read is REFUSED rather
than permitted. That is the same discipline R10's `arcUniqueSource` had to
adopt, for the same reason: every one of R10's three widenings escaped through
a permissive default, and silence is what an unenumerated form produces. One
consequence bounds the over-refusal: a one-segment write such as
`b.len = b.len + 1` through an `exclusive b: Buffer` asks only about the
binding, so no struct has to resolve and the unresolved case cannot reach it.

**The unresolved case is REAL and it has had to be closed twice already**, both
times by teaching a declaration the struct type it was dropping, never by
weakening the verdict. `let exclusive e = &mut buf` carried no struct name, so
`&mut e.data` was undecidable; `checkLet` now propagates the referent's type
across the borrow. A `match` arm binding carried none either, so
`match src { x => use_bytes(&mut x.data) }` was undecidable; `checkMatch` now
propagates the scrutinee's type to the binding (the TYPE only, not the
ownership, so this is not R7). **Residual, stated rather than left to be
rediscovered:** an `if` or a block yielding a struct into an UNANNOTATED `let`
still leaves the binding with no struct type, so an exclusive borrow of one of
its fields is refused with "cannot be resolved here". Write the type
(`let owned s: Session = ...`) and it resolves. If a valid program starts
failing that way, the fix is another propagation like these two, not a
permissive default.

**What was measured before this landed**, every one at `cell check` exit 0
against `zig-out/bin/cell` built at `b3698a7`, and every emitted C accepted at
`-Wall -Wextra -Werror` except the last:

| Program | Emitted C | Loud? |
|---|---|---|
| `let arc s = "x"` then `grow(exclusive s)` | `cell_grow(((cell_string_t *)s.ptr))` | no, a mutable pointer into the shared box |
| the same with `grow(&mut s)` | identical | no |
| `H { arc h: String }` then `grow(&mut b.h)` | `cell_grow(((cell_string_t *)&b.h.ptr))` | no, and it aims at the handle's own pointer field |
| `var arc b` then `b.n = 2` | `cell_arc_t b = ...; b.n = 2;` | yes, `cc` refuses it |
| `grow(&mut fresh())` with `fresh() -> arc String` | `cell_grow(((cell_string_t *)&cell_fresh().ptr))` | yes, `cc` refuses the address of an rvalue |

The last row is the PLACE-versus-VALUE axis, R10's axis 1 recurring in a new
rule: `createLoan` is the choke point for exclusive loans and a loan is only
created for a place, so a value never reached it. It is refused now, in
`refuseArcValueBorrow`, at BOTH sites that can reach it, because `checkCall`
peels the sigil itself and hands `checkExpr` the operand rather than the unary
node. Fixing only the unary arm left the measured program accepted, which is
this file's own failure mode caught inside its own fix.

**`docs/SPEC.md` 4.1.4 claimed this was already forbidden while all five
compiled.** These docs underclaim elsewhere, which costs confidence and nothing
else; here the claim was that a class of aliasing mutation could not be
written, and it could. That is the one direction of documentation error this
repository cannot afford, and it is why the rule was implemented rather than
the sentence softened. `examples/rejected/arc_exclusive_borrow.cell` is the
corpus form and carries the measurements.

**What is still NOT R9's message.** The example above, `arc n: String` with
`n = "other"`, has an EMPTY path, so it is a rebind of the parameter's own
handle and R9's mutation half does not ask about it. It is still refused, still
by R14's immutability derivation (`checkFn` makes a parameter mutable exactly
when it is `owned` or `exclusive`, so `arc` lands on the immutable side), and
still with R14's generic message. `examples/rejected/arc_mutation.cell` pins
that, unchanged. The explicit R9 wording for a parameter rebind remains
designed only; the diagnostic above is what R9 prints for the forms it does
own.

**Why refusal and not a copy-on-write or a retain.** `arc` shares ONE value
between holders and Cell has no interior mutability, so a unique reference into
the box is an aliasing violation and a data race at once, and the refcounts are
atomic (SPEC 4.1.4) precisely because holders may be on different threads.
Nothing can be inserted that makes the write correct: either it is visible to
every holder, which R9 forbids, or the value is silently forked, which is not
what the program asked for.

This is the conservative half of the Swift analogue. A Swift `class` reference
does permit mutation, and Cell will need either interior mutability or a
uniqueness check to allow it. Choosing conservatively now means a later
revision can relax the rule without invalidating existing programs.

### R10. `arc` and the other four modes

| Combination | Legal | Rule |
|---|---|---|
| `arc` place to an `arc` parameter | yes | retains; both holders live afterward |
| `arc` place to a `shared` parameter | yes | borrows the pointee for the call; no retain |
| `arc` place to an `exclusive` parameter | no | R9. **IMPLEMENTED** in `borrowck/loans.zig` as of the R9 work above, at `createLoan`, which covers every spelling of an exclusive borrow rather than this position alone |
| `arc` place to an `owned` parameter | no | see below. **IMPLEMENTED** in `borrowck.zig` (the header's "ONE clause of R10"), and enforced at six positions rather than just this one (below) |
| `owned` place to an `arc` parameter | **implemented for a whole `owned` `String` or list binding** | R10 designs this as a move into a fresh `arc` box with the source dead by R2. Refused with an explicit diagnostic at five positions from 2026-09-16, then implemented the same day for that one source shape at all five (`let arc`, a direct `-> arc T` return, assignment into a whole `var arc`, this parameter, a struct literal's `arc` field); every other source is still refused as not implemented. See below |
| `shared` or `exclusive` borrow to an `arc` parameter | no | see below |
| `copy` and `arc` on the same declaration | no | see below |

> `err: cannot pass 'arc' value 'n' to 'owned' parameter 'b': ownership is shared and cannot be made unique`
> `note: an 'owned' callee frees the value, and the 'arc' box would free it again`

That first row is enforced today, and the reason it is a REFUSAL rather than a
retain is worth stating, because "insert a `cell_arc_clone`" is the wrong
instinct here and was tried. `owned [T]` and `shared [T]` lower to the **same**
C type, `cell_slice_t` by value, so the C backend's unbox emitted
`take((*(const cell_slice_t *)xs.ptr))` and it compiled clean at
`-Wall -Wextra -Werror`. `runtime/cell_rt.h` section 7 makes an `owned` callee
responsible for the eventual free, and `cell_slice_drop_glue` frees the same
**buffer** again when the box dies. `cell_arc_clone` increments a refcount, and
the buffer is not what the refcount governs, so no retain can fix it.

**The refusal covers six positions, not one**, and the parameter row above is
only the first of them. An earlier revision refused the parameter alone and
said "only the conversion is refused", which was wrong twice over: the word
`parameter` was missing, and the other positions were reachable. A later one
said four, which was the same mistake with a bigger number. Enumerated and each
one measured:

| Position | Before the refusal |
|---|---|
| a call argument to an `owned` parameter | ASan double free, exit 134 |
| `let owned ys: [Int] = xs` | ASan double free, exit 134 |
| `ys = xs`, writing into an `owned` place | ASan double free, exit 134 |
| an `owned` struct field in a literal | a plain owned place was a live double free when the field was later extracted; resource-bearing destinations now require a fresh value |
| a list-literal ELEMENT, `let owned zss: [[Int]] = [xs, xs]` | **REFUSED since 2026-09-15.** It was accepted and clean at `-Werror`, disclosed here as "not a use-after-free **yet**, only because slice elements are never released". That disclosure named the wrong half of the mechanism and the program was already unsound: the defect is the SOURCE's release, not the element's. Measured under AddressSanitizer at `76128ba` one type down, `fn mks() -> [String] { let owned s = make(); return [s] }` read by its caller reports `heap-use-after-free`, freed by `cell_string_free` on `s`. See R2's list-element clause below |
| a `return` whose declared return type is not `arc` | a loud `cc` type error (`cell_slice_t x = cell_arc_clone(...)`), which is protection by a coincidence of two C types and is what this rule's own text objects to. `-> arc T` is untouched: it is the legal arc-to-arc case |

#### The other direction: `owned` into `arc`, refused as unimplemented (2026-09-16)

The table row above used to read "yes". `tools/sweep-backends.sh` reported four
rows, all `C UNCOMPILABLE: initializing 'cell_arc_t'`: `let arc String = param`,
`let arc [Int] = param`, `let arc Int? = param`, `assign arc <- owned String`.
That looks like a backend typing bug, and the tempting fix is to box the place
in codegen, where `emitArcConversion` already has the boxing and declines only
because `isPlace(arg)` is true.

**It was not a typing bug.** Measured before touching anything: `view(p)` after
`let arc a = p` is ACCEPTED, while the same use after `let owned q = p` is
refused as a move. The source is not consumed, so boxing hands the `arc` box a
buffer the source still frees. Proved by building it that way: with an owned
LOCAL rather than a parameter, `let owned s = make()` then
`let arc a = match 1 { _ => s }` emitted `cell_arc_from_string(...)` followed by
`cell_string_free(&s)` and died under AddressSanitizer, `exit 134`,
`attempting double-free ... in cell_string_free`. A parameter hid it, because
parameters were not released then (R11 row 1, closed 2026-09-16), which is why
the first probes looked clean; with row 1 closed a parameter source would fail
the same way, so the refusal below now guards parameters as well.

So the `cc` error was the only thing holding those programs back, exactly as it
was for the match-arm inference gap closed in `fc4c81d` the same night. This is
the second time in one session that a front-end gap was masked by a back-end
error; closing the back end first would have made the language less safe both
times.

Implementing the move means consuming the source when it is boxed. Who
releases the box was the other half, and R11 row 1 answered it on 2026-09-16
(the holder releases it, a callee included, exactly as `runtime/cell_rt.h`
section 7 already said). The same day the checker began consuming the source
at ONE position: a `let arc` binding whose source is a whole `owned` `String`
or list binding is moved into the box (see R11's emptied table below). A
direct `return` of the same source from a `-> arc T` function followed later
that day, an assignment into a whole `var arc` binding third, an argument
to an `arc` parameter fourth (the callee releases the box, per section 7's
callee-releases rule, so the caller's source is simply dead), and a struct
literal's `arc` field fifth (the record's drop glue releases it).
Everywhere else it refuses and says "not implemented", at the same five
positions for any other source, and at a field TARGET store (`r.s = p`),
which does not pre-drop the old box and so stays refused.
The last two are not in the sweep at all and were found by probing positions
instead of rows, which is the discipline this rule's own text asks for.

The refusal is narrow and each exemption was verified to compile and run, not
merely to pass the checker: a fresh value still boxes (`let arc a = make()`), an
`arc` source is the legal retain, a `shared` source is a view that
`cell_arc_from_string(cell_string_from_str(p))` copies rather than aliases, and
a branch whose arms are fresh values stays accepted. It asks `ownedMoveSource`
rather than `placeOf`, because `placeOf` returns null for a `match` and a first
version refused `let arc a = s` while accepting `let arc a = match 1 { _ => s }`
-- the same program wearing a branch, and the shape that measured exit 134.

Two implementation notes worth keeping. The caller peels the block tail, once
per path, and the refusal must NOT peel again: `openBlockTail` calls
`pushScope` and `checkStmt` over the block's statements, so a second peel
declares every block binding again and drifts `next_binding_id` away from the
ids codegen agreed to. A revision that peeled inside the helper crashed two
codegen tests with SIGABRT on exactly that assertion. And the refusal reports
and stops, so a returned place is no longer recorded as moved; the only visible
effect is the best-effort C this backend emits for a module the front end
rejects, which the codegen test for that position now reads and explains.

A list element is refused **context free**, since a list literal copies each
element by value into a buffer the list owns and no element-level annotation
exists to say otherwise. That over-refuses an `arc` element in a list bound as
`arc`, which is safe today; over-refusing is the direction this rule takes on
purpose.

**R2's list-element clause, added 2026-09-15, and the disclosure it replaced.**
The same position refuses an `owned` PLACE whose type carries resources, and
the reason is worth stating because this file argued the opposite for weeks. A
list literal copies the element's header into the list's buffer and leaves the
source binding live, so the source is released at its own scope end while the
list still points at the freed allocation. The site's own comment justified
reading instead of moving on the grounds that "it is not a use-after-free today
only because slice elements are never released". Slice-element release is a
real gap, but it is not this one, and the program was already broken without
it:

```
fn mks() -> [String] { let owned s = make(); return [s] }
```

emits `cell_string_free(&s)` BEFORE the `return`, so the returned list's
element points at freed memory. A caller that reads it reports
`heap-use-after-free` under AddressSanitizer, with `cell_string_free` as the
freeing frame; measured at `76128ba`. This was a live defect for `String`
independent of R11, and R11 row 2's per-record drop glue would have created the
identical shape for every record on the day it landed, which is why the refusal
is a precondition of that work rather than a follow-up to it.

Three answers, and the negative ones are what keep the rule usable. A place
whose type resolves to **no resources** still reads, so `[n]` over an `Int` and
`[b]` over a scalar-only record are unchanged. A place whose type cannot be
resolved still reads, because this predicate gates a refusal and an unresolved
answer must not invent one; that residual is stated rather than hidden. And a
BLOCK-LOCAL yielded as the element's tail is accepted, because
`emitValueBlockDrops` excludes the tail from the block's drops, so the element
is its only owner. The discriminator is a binding-id watermark read before the
block opens, not the block's presence: an OUTER place reached through a block
tail (`[{ s }]`) keeps its own header and is refused like any other.

The clause has an ALIAS half, and it was missed by the commit that added the
place half. A match-arm binding is a bitwise alias of the scrutinee (R7), the
scrutinee is released at its own scope end, and the element keeps the header:
`fn f() -> [String] { let owned s = make(); return match s { x => [x] } }`
read by its caller reported AddressSanitizer `heap-use-after-free`, freed by
`cell_string_free` on `s`, measured at `81e6709` the same night, on the same
retracted "slice elements are never released" justification. The list site now
applies R7's `refuseScrutineeAlias` to an alias, as every other consumption site
already did; a fresh value in every arm is still accepted.

**THE REFUSAL IS ASKED OF THE EXPRESSION, NOT OF A PLACE, AND IT WAS NOT
ALWAYS.** Each of the four positions above used to ask `placeOf` first and only
then whether that place was `arc`. A `match` is valued and is not a place, so
`placeOf` returned null and **all four positions let it straight through.**
Measured, on the same `arc` binding and the same semantic operation:

```
take(owned xs)                            refused, exit 1
take(owned match c { 0 => xs, _ => xs })  ACCEPTED, exit 0
```

and identically for `let owned ys: [Int] = match ...`, `ys = match ...`, and an
`owned` struct field. The emitted C unboxed the arc and handed the box's slice
by value to an `owned` parameter, which is precisely the shape this rule's own
text names as the double free it exists to prevent. It was masked, not absent:
the `cell_arc_clone` in the value temporary held the refcount off zero, so a
later change that releases that temporary would have turned the mask into a live
double free. Refused now by one shared `arcUniqueSource` that looks THROUGH the
value positions, used by all four sites rather than copied to a fifth.

**This is the same axis, place versus value, that produced `arc`
use-after-frees three and four**, where an earlier search covered
return-position PLACES and not VALUE positions. Enumerating four *positions* and
asserting a property of every *consumption* is that mistake one layer up.

`if` and a block tail are covered too. Until 2026-09-15 neither could reach a
typed `owned` position through `cell check`, because typecheck gave both the
type `()` and refused the argument first; that was an accident of the type
checker, not enforcement of this rule, and this document objects elsewhere to
a rule whose enforcement depends on a coincidence of two types. Typecheck now
types a block as its tail and an `if` with an `else` as its branches (SPEC
6.10), so both forms reach borrowck typed, and borrowck's own tests pin them
on their own merits: an `arc` place through an `if` is still refused here, and
an `arc` block-local tail is refused by name at every `owned` consumption site
(see the R11 row 4 closure below for how a block tail is resolved at all).

**THE SECOND AXIS, the arc SOURCE: a CALL RESULT whose return type is `arc`.
This one was a LIVE double free, not a masked one, and it is now CLOSED.**
`take(owned fresh())` with `fresh() -> arc [Int]` was accepted at exit 0. The
`arc`-ness comes from a signature's return type rather than from a binding's
annotation, so no place and no expression shape carries it, and the widening
above could not reach it. Measured end to end before the fix: `cell check` exit
0, `cc -Wall -Wextra -Werror -fsanitize=address` exit 0, running it **exit
134**, with frames `cell_slice_free` under `cell_slice_drop_glue` under
`cell_arc_drop` under `cell_main`. Closed by reading the callee's declared
return type; `examples/rejected/arc_call_to_owned.cell` is the corpus form.

**The ordering claim that covered it was false, and this is the reusable
part.** `23353e9`'s commit message says its fix "lands before any such change
and not after", meaning before the unbound-temporary release that would turn a
leak into a double free. Re-measured per program, because the answer is not the
same for both:

| Program | at `1aacf5d` | at `460b9a3` | at `23353e9^` |
|---|---|---|---|
| `take(owned fresh())`, the call result | no drop, a leak | `cell_arc_drop(_cell_t4)`, **live double free** | live double free |
| `take(owned match c { 0 => xs, _ => xs })`, the value position | not measured | not measured | cloned, never dropped, genuinely masked |

So the mask came off for the call-result form in `460b9a3`, **seven commits
before** the fix that claimed to be preempting it, and that program was a live
double free for the whole stretch. The claim was true of the program `23353e9`
actually fixed and false of the one it did not, which is why the two had to be
emitted and read separately rather than reasoned about together.

**THE THIRD AXIS, the consumption SITE, also closed.** Four positions were
enumerated and a property of every consumption asserted. A list-literal element
and a `return` are consumptions that were never asked; both are now. The rule is
asked at SIX sites (see the table below), and the classifier's verdict is
**total**: a source whose ownership cannot be resolved is `unknown` and REFUSED
rather than permitted. That is the structural point. The classifier used to
return an optional place, so any form it did not recognise fell out as "none"
and was accepted, which made silence mean safe, and silence is exactly what an
unenumerated form produces. All three axes escaped through that one permissive
default.

The `owned String` analogue of each was already a loud C type error, because
`owned String` and `shared String` do not share a C type, and `return xs` from
a `-> [Int]` function is loud for the same reason. They are refused here too on
purpose: one rule that holds for every type beats a rule whose enforcement
depends on which two C types happen to coincide.

**What stays legal**, since "the conversion is refused" has to be scoped to
mean something: every `arc`-to-`arc` use. `let arc xs = [1, 2, 3]` builds the
box, `let arc b = a` clones, an `arc` argument to an `arc` parameter clones,
and an `arc` argument to a `shared` parameter borrows without cloning. Only
making an `arc` place UNIQUE is refused. See
`examples/rejected/arc_to_owned.cell`.

The refusal is enforced by `cell check` and, **measured rather than assumed**,
by `cell emit` as well: `src/main.zig`'s `emit` branch calls `cell.check`
before `emitFor` (grep for `cell.check`, and do not trust a line number here:
this citation said `:164` and was already stale when written, because an
unrelated comment expansion in `98b2a01` had moved the call to `:170`), and `cell emit --target=c examples/rejected/arc_to_owned.cell`
exits 1 with this diagnostic and writes no C. An earlier revision of this
paragraph said `cell emit` does not run borrowck "true of every rule in this
file"; that is false for the CLI command. It is true of the LIBRARY entry point
`root.emitFor`, which takes an already-loaded module and runs no checker, so a
tool calling the library directly is on its own.

> `err: cannot create an 'arc' from a borrow: 'b' is a shared borrow and does not own its value`

> `err: 'copy' and 'arc' are mutually exclusive: an 'arc' value is shared by reference, not duplicated`

An `arc` place is **never** made dead by passing it. That is the whole point of
the mode, and the main practical difference from `owned`.

### R11. Retain and release insertion

HIR preserves a function's declared return ownership and copies it onto direct
call results. The LLVM and MLIR backends keep primitive returns in their
existing scalar representation, but refuse nonprimitive `arc`, `shared`, and
`exclusive` return contracts before choosing an ABI. This closes the former
`arc String` calling-convention mismatch by explicit refusal; it does not add
ARC retain/release support to either IR backend.

**Owning Result release (2026-09-17).** A Result with an owning String side
is released through per-module glue (`cell_drop_res_string_<err>` frees the
`Ok` payload when present, `cell_drop_res_<ok>_string` the `Err` payload, and
`cell_drop_res_string_string` whichever side is present, and
`cell_drop_opt_string` a present `String?` payload, pinned at 0 by
`examples/leaks/owned_string_optional.cell` and 5000 with it emptied;
`examples/leaks/owned_string_err.cell` pinned at 0, 4000 with the error
release emptied), wherever an owned local of that type is still live: scope end, a
branch end (every match arm now ends with those releases), an owned
reassignment, and, for a temporary scrutinee, the end of every arm that did
not bind `Ok(owned ..)`. `examples/leaks/owned_string_result.cell` is pinned
at 0 on both witnesses; with the temporary release removed it measured 2000.
An arm that leaves early releases the untaken temporary scrutinees it
leaves (2026-09-17): a `return` all of them, a `break`/`continue` those
created inside the loop it leaves; `examples/leaks/owned_string_optional.cell`
covers both (0, and 3000 with those releases disabled).

**CLOSED 2026-09-17: a `match` over an owned String temporary.** A plain
owned `String` scrutinee (`match str_from_int(i) { "1" => 1, _ => 2 }`) was
never released in C, because the temporary-scrutinee release above covered
only owning Results and `String?`. A call's owned String scrutinee now joins
the same stack and is released with `cell_string_free` at every arm end and
on every early exit from an arm. `examples/leaks/match_string_temp.cell`
(arm ends, a `return` and a loop `break` inside an arm) is pinned at 0 on
both witnesses, 4997 with the release emptied, and ASan clean by hand. Only a
CALL scrutinee is released: a `str` literal owns nothing, and a block or `if`
of type String may name an existing owner, so those keep the leak. A binding
arm (`x => ..`) over any tracked temporary is an alias borrowck lets the body
move while codegen binds an undropped bitwise copy, so an arm whose body
names the binding counts as having taken the temporary and releases nothing.
That closed a measured double free (`match lookup(i) { x => eat(x) }` over a
`String?` temporary, ASan exit 134 before) and leaves a disclosed leak when
the body only reads the binding.

**CLOSED 2026-09-21 in C: a discarded owned String call result** (`748df08`).
A call whose owned `String` result is thrown away in statement position
(`str_from_int(i)` on its own line) has exactly one owner, the statement, and
no backend freed it. C now binds it to a temporary and releases it on the
spot; only a CALL is admitted, by the same predicate as the match scrutinee
above. `examples/leaks/discarded_result.cell` is pinned at 0 on the C leg
(2000 before, and 2000 again with the two releases deleted from the emitted C).
LLVM and MLIR still leak it: they have no drop pass (below). Ruled by Donald
the same day as the drop-pass spec's open question 2.

**CLOSED 2026-09-21 in part: the old value on a store to an owned field**
(`673f996`). `r.name = ..` on an owned `String` or list field left the
previous value unreleased in C. The store now releases the old value first
when borrowck vouches for it through `field_assign_liveness`.
`examples/leaks/field_store_old.cell` is pinned at 0 (1000 before). Three
shapes keep the old behaviour and stay disclosed leaks: a store through an
`exclusive` root, a record, `T?` or `Result` field, and a store after a loop
has moved the root.

**Closed for direct calls and scalar list literals on 2026-12-19.**
In `examples/leaks/unbound_list_temp.cell` the calls `bytes_len(make())`
and `bytes_at(make(), 0)` borrow an owned list until the reader returns.
At `ad5984d` C, LLVM and MLIR each left 2000 allocations live across
1000 iterations. Each now frees all 2000 and still prints 501500.

The caller saves the temporary while evaluating that argument. It releases
the buffer after saving the reader's result, or before an early exit in a
later argument. Indexing uses the same lifetime. C tracks the owners with
its temporary scrutinees. HIR gives the capture a scratch slot outside
ordinary lexical drops and records the cleanup on the call. Named places
keep their own lifetime. An owned argument transfers its value to the
callee. This rule does not cover a branch or block that may yield an
existing place, or a list whose elements need their own drop glue.

**Before shared HIR cleanup, the IR backends inserted no releases (measured
2026-09-17).** Both
accept an owned `String` from a call (`let owned s = str_from_int(i)`, and an
owned `var` reassigned from a call) and never free it, while the C backend
frees every one. Stage 8 still reports agreement, because the printed answer is
the same. `examples/leaks/ir_owned_string.cell` pins it in stage 7: C 0 on both
witnesses, LLVM and MLIR 3000 on the malloc counter (one witness; an IR object
cannot take `leak_host.c`'s renamed `main`). The 2026-09-24 direct-call
replacement and terminal scalar-return slices bring all three to zero.
Donald's decision the same day:
build the IR String work (conversions, indexing, list literals) with these
leaks pinned, then port the C backend's drop decisions onto HIR so both IR
backends share them.

**The first narrow shared HIR release landed 2026-09-24.** A read-only
`DropFacts` interface confirms borrow-checker IDs and exit liveness; HIR
inserts `cell_string_free` for an unmoved owned String local or body parameter
at the end of an all-let fall-through function. The new
`ir_fallthrough_string` fixture measured LLVM LIVE=1000 before insertion and
LLVM/MLIR LIVE=0 afterward, with C still 0. No other control-flow or
resource family is covered by this slice, so the older nonzero fixtures stay
disclosed until their own releases are implemented and measured.

A second straight-line slice evaluates a literal or direct-call String replacement into a
nondroppable scratch slot, consults `assignReleasesOldValue` before releasing
the old owner, then transfers the replacement to the original slot. The final
slot is released at fallthrough or terminal scalar return. `ir_reassign_string`
and `ir_owned_string` pin zero live allocations on C, LLVM, and MLIR; other
reassignment expressions and structured exits remain outside this IR cleanup path.

**Loop exits joined the shared HIR release path on 2026-09-29.** Each loop
records the `scope` length when its body opens. Before a `break` or
`continue` (labelled or not), HIR releases, innermost first, every owned
String or scalar-list local declared since the TARGET loop's body opened and
still in scope at the jump; at a body's fall-through end it releases that
body's own direct locals before the back edge. Each release needs the same
evidence as the fall-through slice: a matched borrow-checker identity, an
initializer, `droppable`, never moved anywhere in the function (`wasMoved`),
and `liveAtExit` for that exit (`.jump` keyed by the AST statement, `.block_end`
keyed by the body slice). A body whose last statement already leaves gets no
body-end release. The jump key exposed a latent bug: `lowerStmts` iterated by
value, so `&s` named a stack copy that no borrow-checker record could match;
it now iterates by address. `labelled_break` and `labelled_continue` measured
LLVM/MLIR LIVE 3000/6000 before and 0 after. Branch-end whole-binding
releases joined this path on 2026-09-30. An owned String or scalar list
declared outside an `if` or `match` is released inside the branch that still
holds it when borrowck recorded a move somewhere, liveness at that branch
end, and no liveness after the merge. An `if` with no else gets a
synthesized else that contains only those releases, and the `if` stays
unit-typed. When the branch has a value, that value is bound to a
nondroppable scratch before the releases. Still outside the branch-end and loop-exit paths: a skip-revival
`break`, wholly moved records, and `arc` fields at
branch ends, an owner moved on every path when
the breaks do not agree, resource-valued returns, temporaries, and any
owner moved anywhere at a loop-body jump when revival is not vouched
(kept, so a leak, never a double free). A branch that always leaves by
`break` or `continue` is not given a release after that jump. An unmoved
owner in a function whose body contains a `while` is released by the
function-end slice (`ir_unmoved_while`).

**An owner declared before a loop joined the shared HIR release path on 2026-09-30, once, after the loop.** Borrowck's `after_loop` or `after_loop_skip` record is the admission: the owner was moved, and it holds a value on the exits that record vouches for. The two records are exclusive for one binding. HIR stores one `cell_string_free` or `cell_slice_free` on the `while`'s `after` list. A failing condition and a `break` that still holds the value run that release. A skip-revival `break` is marked and the LLVM and MLIR backends branch past it (`ir_skip_revival`). `continue` and the body's back edge do not, so they are not drop sites for this owner (freeing there is a use-after-free on the next iteration). An unmoved owner is not released after the loop, or it would double-free with a function-end drop. A later statement that reads the name keeps the leak, because the function-end record for a loop-moved owner is poisoned. Owners whose breaks do not agree (`mixed`, `nested`, `with_plain`) stay leaks. `ir_after_loop` is the every-path shape. LLVM on the compiler from earlier the same day measured LIVE=1000; the pin after that release is 0. LLVM on the post-after-loop compiler measured `ir_skip_revival` at ALLOC=4000 FREE=3000 LIVE=1000; the pin after the skip branch is 0.

**A direct owned field joined the branch-end release on 2026-09-30.** The whole record is not freed on that path. A direct owned String or scalar-list field is released when it is live at that branch end, not live after the merge, and dead at the enclosing block end. A field revived after the `if` is still live at the block end and is not released on the keeping branch. A wholly moved record is not walked. `ir_branch_field` measured LLVM and MLIR ALLOC=4000 FREE=1000 LIVE=3000 on the post-unmoved compiler. After the branch-end release the pin was 2000: `p.a` on the keeping path was freed, and `p.b` remained. C was already 0.

**The remaining direct fields of a top-level record joined the function-end release on 2026-09-30.** HIR walks a direct `let` record that was not moved as a whole and frees each owned String or scalar-list field that was not moved and is not dead at that exit, reverse declaration order. `p.a` in `ir_branch_field` is dead at the block end, so it is not freed again. `p.b` has no field record and is freed once on both paths. After this release LLVM and MLIR measure ALLOC=4000 FREE=4000 LIVE=0. The same walk frees `Tag.name` in `ir_string_conversion`, taking that pin from 1000 to 0. A wholly moved record and `arc` fields stay leaks.

**A nested record field of a top-level record joined that same function-end release on 2026-09-30.** IR still has no `cell_drop_*` glue, so an owned nested record is not freed whole. The walk continues into it and frees each remaining owned String or scalar-list leaf that was not moved and is not dead at that exit. `p.inner.a` in `ir_nested_field` is the moved leaf. `p.inner.b` is freed once, and `p.tag` stays the direct-field free. A wholly moved nested record is not walked. On the post-scope-end compiler LLVM and MLIR measured ALLOC=3000 FREE=2000 LIVE=1000. After this release both measure ALLOC=3000 FREE=3000 LIVE=0. C was already 0. `arc` fields stay leaks.

**A record declared inside a nested block joined that field walk on 2026-09-30, at the block's own end.** The function-end pass only sees a direct `let` of the function, so a `Pair` inside an `if` or a `while` body used to stay allocated. HIR now frees each remaining owned String or scalar-list leaf once when that block falls through, including a nested record's leaves. A moved leaf is not freed. A wholly moved record is not walked. The function-end pass does not free the same fields again. `ir_block_record` measured LLVM and MLIR ALLOC=2000 FREE=0 LIVE=2000 on the post-nested-field compiler. After this release both measure ALLOC=2000 FREE=2000 LIVE=0. C was already 0. `arc` fields stay leaks.

**An owned record parameter joined that same function-end walk on 2026-09-30.** The walk used to skip `is_param`, so a `Pair` parameter kept both Strings. HIR now frees each remaining owned String or scalar-list leaf once at function end, including a nested record's leaves. A moved leaf is not freed. A wholly moved parameter is not walked, so the destination's fields are the ones released. `ir_param_record` measured LLVM and MLIR ALLOC=2000 FREE=0 LIVE=2000 on the post-nested-block compiler. After this release both measure ALLOC=2000 FREE=2000 LIVE=0. C was already 0. `arc` fields stay leaks.

**A nested field joined the branch-end release on 2026-09-30.** The branch-end walk used to free only a direct String or scalar-list field, so `p.inner.a` stayed allocated on the path that kept it. HIR now frees that leaf when it is live at the branch end, not live after the merge, and dead at the enclosing block end. The nested record is not freed whole. `p.inner.b` and `p.tag` stay for the function-end walk. `ir_branch_nested` measured LLVM and MLIR ALLOC=6000 FREE=5000 LIVE=1000 on the post-parameter compiler. After this release both measure ALLOC=6000 FREE=6000 LIVE=0. C was already 0. `arc` fields stay leaks.

**An unmoved owner beside a `while` joined the function-end release on 2026-09-30.** The function-end slice used to return the body unchanged when it saw a `while`. It now keeps that statement and still releases a confirmed-live, unmoved owned String or scalar list once, after the loop, including before a terminal scalar return. A moved owner is not released there (`wasMoved`), so the after-loop drop is not repeated. `ir_unmoved_while` measured LLVM ALLOC=1000 FREE=0 LIVE=1000 on the post-skip compiler; the pin after this release is 0. C was already 0.

**A `return` inside a loop joined the shared HIR release path on 2026-09-30.**
The returned value is bound to a nondroppable scratch first. HIR then
releases, innermost first, every owned String or scalar list still in scope
whose borrow-checker identity is live at that `return`. A revived owner is
released. An owner still dead between the move and the revival is not, and
neither is the owner the `return` itself moved to the caller. A `return`
outside a loop is left to the function-end slice. `ir_return_in_loop`
measured LLVM/MLIR LIVE=1000 before this release and 0 after; C was already 0.

**IR scalar list step (d), construction, landed 2026-09-24 on those terms.**
HIR desugars `Byte`, `Int`, `Int32`, `Float`, and `Bool` literals to typed,
checked runtime pushes and marks the transfer scratch nondroppable. The
`ir_list_literal` fixture measures five list buffers per call over 1000 calls.
Before terminal scalar-return cleanup, C released all 5000 while LLVM and
MLIR each pinned LIVE=5000. All three now pin zero for this straight-line
return shape; the scratch remains a nondroppable transfer source.

**A narrow scalar-list fall-through slice landed 2026-09-24.** A function
body made of direct `let` bindings now releases confirmed, live, unmoved
owned `[Byte]`, `[Int]`, `[Int32]`, `[Float]`, and `[Bool]` locals and body
parameters on its fall-through path. `cell_slice_free` releases the buffer;
the list-literal scratch is nondroppable, so it cannot free the same buffer
again. `ir_fallthrough_list` pins five allocations per call over 1000 calls
at zero live allocations on C, LLVM, and MLIR.

**A terminal scalar-return slice landed 2026-09-24.** After direct bindings
and supported literal String replacement, HIR evaluates a final scalar
return into a nondroppable scratch, releases only owned String and scalar
list bindings the borrow checker records live at that return, and returns
the saved scalar. `ir_list_literal` and `ir_list_index` now pin zero on all
three backends. `ir_string_conversion` fell from 9000 to 1000 live IR
allocations over 1000 calls at that step. The remaining record-owned field
is released by the scope-end walk above, and the pin is now 0.
Structured returns, resource-valued returns, other reassignment forms, and
temporary ownership remain outside this slice.

**IR String step (a), the conversions, landed 2026-09-17 on those terms.**
Both IR backends call `cell_string_from_str` wherever C converts a borrowed
view into an owned `String`. At the initial step, none of these IR results
was released: `ir_string_conversion` measured 9000 live allocations over
1000 calls. Terminal scalar-return cleanup reduced that pin to 1000.
The scope-end field walk then released the record-owned field, and the
pin is 0. C was already zero.
In `examples/owned_string.cell` the final `print_int` call previously
prevented HIR from inserting any of the caller's releases. At `ad5984d`
LLVM and MLIR freed only the host's allocation. Direct call statements
returning a scalar or unit now preserve the ordinary exit cleanup and
String replacement releases. The caller still skips moved values.
All three backends print 44 and free all nine allocations.

**Whole-buffer replacement through an exclusive borrow.** Section 7 of
`cell_rt.h` permits mutation and forbids the callee from freeing its borrow.
For a proven replacement, the caller saves the old headers, passes the
original addresses and releases the saved buffers after the call. The
ordinary scope drops still release the new values. Comparing pointers after
an unknown call cannot establish this fact because `realloc` can already
have released the old buffer.

Borrow checking records this fact for a standalone call with a visible unit
body whose paths make at most one whole assignment per exclusive parameter.
Each parameter must have a possible assignment. The checker follows blocks
of `if` and `else`, ignoring returning paths when it merges possible prior
writes. Guards may combine scalar literals and direct shared `str_len` or
`bytes_len` queries. The only permitted exits are bare returns.
Each right-hand side must be a fresh String or scalar list literal, or a
zero-argument call returning the corresponding owned type. Each argument
must name a distinct mutable, explicitly typed owned local in the same block,
initialized the same way. Only a previously proven setter can have used that
local since initialization. This excludes forwarded borrows, aliases, moves,
fields, opaque predicates and in-place mutation from this proof.

For conditional setters the caller compares the saved and current data
pointers separately for each owner. The original allocation must still be
live by the proof above. A different pointer therefore means the old storage
can be freed, including when the new header is empty. An unchanged pointer
leaves the original buffer for its ordinary cleanup. A null saved pointer
needs no release. This comparison never runs after unproven calls.

The direct argument may be a bare name or use `exclusive`, `&mut`, `&var`,
`&exclusive` or `exclusive &`. R15 determines the effective mode. Saving the
header peels one sigil to reach the owner while the setter still receives its
address. The empty list `[]` writes a null header, so it also replaces a
previous allocation. Repeated clear and fill operations remain eligible.

At `1d7e388` the original String and list in `examples/exclusive_aggregates.cell`
leaked. C, LLVM and MLIR now print 7320 with four allocations and four frees.
`examples/exclusive_replace.cell` prints 135 with six allocations and six
frees after two calls, an early return and in-place list growth.
`examples/exclusive_empty.cell` prints 705 with five allocations and five
frees. `examples/exclusive_spellings.cell` prints 42 with twelve allocations
and twelve frees. All three backends agree on both programs.
`examples/leaks/exclusive_conditional.cell` preserves one value and replaces
another. All three backends print 104 and free all three allocations, up
from two before guarded release. `examples/exclusive_guarded.cell` clears
only the list before returning, then takes opposite branches on subsequent
calls. Each backend prints 4127 and frees all seven allocations, up from
three. Gate stage 7 requires zero live allocations for both programs.

**IR step (b), indexing, landed 2026-09-22 on the same terms.** An index is a
call to the bounds-checked runtime reader C calls, and allocates nothing, so
it adds no leak of its own: `examples/leaks/ir_list_index.cell` pins the owners
the program already had (two host lists and an owned `String` per call).
Before terminal scalar-return cleanup, C pinned zero and LLVM/MLIR pinned
3000 over 1000 calls. All three now pin zero for this fixture.

The checker decides where these go; codegen emits them. The runtime functions
exist and work: `cell_arc_new`, `cell_arc_clone` (increment), and
`cell_arc_drop` (decrement, and call the drop function at zero), all in
`runtime/cell_rt.c`. **The refcounts are atomic** as of `562f116`, with the
`_Atomic` confined to the `.c` file behind an opaque `struct cell_rc_box` so
the header still compiles as C++20. An earlier draft said the counts were
non-atomic and that `arc` was therefore single-threaded; that is no longer
true, and the retain/release scheme below is thread safe with respect to the
count itself. It says nothing about the pointee, which is not synchronized.

Insert a **retain** (`cell_arc_clone`):

1. When an `owned` value is passed to or bound as `arc`: emit `cell_arc_new`
   rather than a clone, since the box does not exist yet.
2. When an `arc` place is passed to an `arc` parameter, at the call site,
   before the call. The callee then owns its own reference.
3. When an `arc` place is bound to a new `arc` binding (`let arc b = a`), after
   which both `a` and `b` are live.
4. When an `arc` place is stored in a struct field.

Insert a **release** (`cell_arc_drop`):

1. At the end of the innermost block in which an `arc` binding was created, for
   each such binding, in reverse creation order.
2. At each `return`, for every `arc` binding live at that point, **except** the
   one being returned.
3. Never for an `arc` parameter that is returned: a returned `arc` is returned
   **already retained**, and the caller owns that reference and must release
   it. `runtime/cell_rt.h` section 7 states the same contract from the C side.

Do **not** retain when an `arc` place is passed to a `shared` parameter. The
call cannot outlive the caller's own reference, so the caller's retain already
covers it. This is the one optimization the rule set builds in, and it is safe
precisely because of R8.

**Retain is implemented in the C backend; release is the drop pass, and the
two do not yet meet everywhere.** An earlier draft of this paragraph said
`arc T` mapped to `void*` and that no value of the right shape existed to pass
to these functions. That is stale: `arc T` is `cell_arc_t` (SPEC 10.3), an
`arc` binding is a `cell_arc_t` whether or not it carries a type annotation,
and `src/cell/codegen.zig` emits all four retains and the scope releases.
`examples/arc.cell` compiles, links against `runtime/cell_rt.c`, runs, and
prints a strong count that this rule set predicts.

What holds today, in the C backend alone (`llvmemit.zig` and `mlirmit.zig`
refuse `arc` outright and emit no drops at all):

- Retain rule 1 boxes a literal, a call result, or a `shared` view with
  `cell_arc_from_string` / `cell_arc_from_slice`. It does **not** box an
  `owned` String or list PLACE, because those helpers move their argument
  while `borrowck/bindings.zig`'s `checkLet` moves an initializer place only for
  `.owned` and an `.arc` call argument only reads it. R10's "moved into a
  fresh `arc` box; the source is dead by R2" is therefore unimplemented in the
  front end, and until it lands the backend leaves a C type error rather than
  emitting a silent double free. (Superseded 2026-09-16: for a whole `owned`
  String or list binding it did land, at five positions, and
  `isMovedOwnedBinding` lets this rule box that place; see the emptied table
  under "Still broken" below. Every other owned source is still refused.)
- Retain rules 2, 3, and 4 emit `cell_arc_clone`, at the call site before the
  call, at the binding, and at the struct field store.
- The `shared`-parameter non-retain holds, and is asserted by an explicit
  absence test.
- Release rule 1 was function-scoped rather than block-scoped until
  2026-09-15; it is now block-scoped for every statement-position scope
  and, since the same evening, for value-position blocks too (see the CLOSED
  paragraph under "Still broken" for the one exclusion), and reverse creation
  order holds within each scope.
- Release rule 2's "except the one being returned" is paid for on the retain
  side instead: a returned `arc` local is cloned into the return temporary, so
  the drop that follows takes the count back to exactly the reference the
  caller now owns. This is because an `arc` place is never made dead by
  borrowck (`isDuplicable`, R10 by design), so the drop pass cannot recognize
  the exception itself.
- Release rule 3 holds for every returned `arc` place, and the rule codegen
  applies is stated as an exception rather than a list: **retain every
  returned `arc` place except a parameter returned directly.** A parameter is
  the one reference the frame received pre-retained and hands straight back.
  A local, a FIELD (`s.name`), and a match-arm binding all belong to something
  the caller does not own, so each is cloned.

### What still goes wrong, with the evidence for each

This section has been rewritten twice after review falsified it, and the
history is the most useful thing in it. Version one said the remaining gaps
were "leaks, never use-after-free"; review found two use-after-frees it
covered. Version two repeated the claim in softer words after a re-derivation
that searched **return-position places**; review found three more, all of them
on paths that are not places at all. So the claim is now stated together with
the shape of the search behind it, and the shape is the part that matters.

**Fixed, with tests, and named so the next reader knows what the tests are
for:**

1. **A returned `arc` field.** `return s.name` emitted a bare `return
   s->name;`, handing the caller the record's reference to release.
2. **A shadowed `arc` local.** Drops are spelled by name, so two visible
   bindings sharing one released the inner box twice and the outer never.
3. **An `arc` place flowing out of an `if`-expression branch.**
   `let arc r = if (c > 0) { a } else { b }` assigned into the statement
   expression's temporary without a retain, so `r` aliased `a`'s box and scope
   exit released both.
4. **An `arc` place flowing out of a `match` arm in return position.**
   `return match c { 0 => a, _ => a }`. A `match` IS valued in return position
   where an `if` is not, and it is not a place, so the return-position rule
   never saw it and `cell_arc_drop(a)` ran before the `return`.
5. **An `arc` place passed to an `owned` parameter**, now refused by R10 above
   rather than retained, because no retain can fix a double free of the
   buffer.

6. **An `arc` CALL RESULT passed to an `owned` parameter.** `take(owned
   fresh())` with `fresh() -> arc [Int]`. Refused by R10's second axis rather
   than retained, for the same reason as number 5. This is the one that was a
   live AddressSanitizer double free at exit 134 rather than a masked one; see
   R10 above for the per-commit measurement and
   `examples/rejected/arc_call_to_owned.cell` for the corpus form.

Numbers 3 and 4 had one root cause: a value slot is a position with a declared
type exactly as a parameter, a `let`, or a struct field is, and it was the only
such position not asking the conversion question. All six were silent at
`cell check` and clean under `-Wall -Wextra -Werror`; only running them showed
anything. This list is not the running total: `AGENTS.md`'s **Status honesty**
section carries that count and is the authority for it.

**Still broken, all of them leaks, each measured rather than asserted:**

| Gap | Evidence |
|---|---|

The table is empty since 2026-09-16. Its last row, **an `owned` String or list
PLACE bound as `arc`** (the reverse of R10's refused direction), was never a
leak once `c6ddda3` refused it at five positions, and it is now implemented at
the one position where it was measured: `let arc a = s` with `s` a whole
`owned` binding of `String` or list type MOVES `s` into the box.
`borrowck/arc.zig`'s `boxableOwnedBinding` records the move (a later use of `s` is
a use after move, and a move inside a loop is refused by R2.a), and
`codegen/conversion.zig`'s `isMovedOwnedBinding` lets `emitArcConversion` box that place
with `cell_arc_from_string`/`cell_arc_from_slice`, which take the header; the
moved source has no drop of its own, so the box's release is the only one.
Measured with both witnesses and under AddressSanitizer on a program that
boxes an owned parameter, an owned local (then retains the box), and an owned
list: 0 leaks, `ALLOC=900 FREE=900`, ASan clean, printed sum hand-derived.
Moving on only one branch (`if c > 0 { let arc a = s }`) leaks `s` when the
branch is not taken, one allocation over 100 calls, because a branch move is
recorded conservatively as a move: the leak direction, stated. Still refused
as not implemented: a field source (`let arc a = r.s`), a source reached
through a branch, an `Int?` or unresolved-type source, and a field TARGET
store (`r.s = p`); the assignment, call-argument and struct-literal-field
positions landed the same day for the same source shape.

**The assignment position, implemented the same day, third.** `a = p`,
with `a` a whole `var arc` binding and `p` a whole `owned` `String` or list
binding, is accepted; the move is the one every assignment already makes
of a place source, and the C backend's reassignment pre-drop (R11 row 5)
releases the old box before storing `cell_arc_from_string(p)`. Measured on
a program assigning a String and a list into boxes that already hold one:
0 leaks, `ALLOC=2100 FREE=2100`, ASan clean, printed answer hand-derived;
`examples/leaks/arc_box_move.cell` now covers this position too (0,
`ALLOC=24000 FREE=24000`). Still refused here: a field target (`r.s = p`,
the struct-field store), a block value, a branch value, an `Int?`. A store
on one branch only leaks `p` on the other path (50 over 50 calls), the
same conservative branch move as the other two positions.

**The return position, implemented the same day.** `fn f(owned p: String)
-> arc String { return p }`, the fifth position this rule's refusal found,
is accepted when the returned value is a whole `owned` `String` or list
binding, returned directly. The checker needed no new move: every `return`
already kills its returned place (R2), so it only stops refusing, and the C
backend's `isMovedOwnedBinding` then emits `return cell_arc_from_string(p);`
with no release of `p` and no retain (the place is a `String`, not an
`arc`). Pinned in the gate by `examples/leaks/arc_box_move.cell` (both
positions, 0 on both witnesses; `leaks` 0, `ALLOC=12000 FREE=12000`) and
AddressSanitizer clean outside it. Six more spellings were run end to end,
not reasoned about, because each became newly accepted: a parenthesized
source, `return owned p`, `return arc p`, `return shared p`, an unannotated
`let t = make()`, and a reassigned `var owned v`: all box and are ASan clean,
and all but the last measure 0. The `var` one leaks the value it was
reassigned away from, 100 over 100 calls, and the same program returning a
plain `-> String` on the tree before this change leaks the same 100: an
`owned` `var`'s reassignment had no pre-drop then (the `emitAssign`
pre-drop was `arc`-only), which is not this position's defect. The
never-moved case closed later the same day (R16 below). This program
still measured 100 after that first fix, because `v` is RETURNED and the
first pre-drop asked "moved anywhere in the function"; it measures 0 since
the pre-drop became a per-store decision (R16 below). A move on only one branch
(`if c > 0 { return p }`) leaks `p` on the path that did not return, 50 over
50 such calls, and again a plain `-> String` function leaks the same 50: the
conservative branch move R2 already makes. Still refused at this position: a
field (`return r.s`), an `Int?`, a block tail (`return { p }`, whose binding
is block-scoped and whose box path was not built), and a branch value
(`return match ...`, `return if ...`).

**CLOSED (row 1), and gone from the table above.** A Cell body never
released its own `arc` parameter, because no parameter was dropped, so every
call-site retain into one leaked a reference; `owned` parameters leaked the
same way. `examples/leaks/param_never_released.cell` pinned it at **3000 over
1000 iterations** on both witnesses. Closed 2026-09-16 in `codegen.zig`, and
the answer was already written down: `runtime/cell_rt.h` section 7 says an
`owned` argument is one the callee frees and an `arc` argument is one the
callee releases, so the fix is the callee doing it rather than a new ABI.
`emitFn` now admits every parameter to the drop pass, where the existing
filters decide (an `owned` or `arc` annotation, and `wasMoved`), so a
`shared` or `copy` parameter is still never released and a parameter moved
onward, returned, or rebound is left to its new holder. Every accepted route
by which an `owned` parameter can escape goes through `movePlace`: a direct
return, a block tail, a `let`, and a call argument were each checked, and a
struct-literal field, a list element, and a branch are refused outright. The
second half is `returnedArcNeedsRetain`, which lost its one exception: a
returned `arc` parameter is no longer the caller's reference handed back, so
it is retained and then released at scope end, 1 -> 2 -> 1, the same as a
local. `Local.is_param` existed only for that exception and went with it.

Measured with both witnesses and under AddressSanitizer, each against the
binary before the change: the fixture 3000 -> 0; a matrix of parameter shapes
(`arc` returned directly, passed onward, rebound then returned, used as a
`match` scrutinee; `owned` passed onward, returned directly, returned through a
block tail, rebound then returned, consumed; a struct with two owning fields
passed whole and with one field moved out) 900 -> 0, ASan clean, and its
printed sum fell from 2800 to 1800 because the strong counts `observe` reports
are no longer inflated by leaked references (1800 is the hand-derived answer);
R10's accepted neighbours from `c6ddda3` (`let arc a = p` over an `arc` and a
`shared` parameter, a fresh value, a branch of fresh values) 300 -> 0, ASan
clean; an `owned [Int]` parameter consumed, passed onward, and returned
(the fourth `needsDrop` shape, a slice) 300 -> 0, ASan clean. The struct moved
into an `owned` parameter that row 2 below records as
1/0/1 is inside that matrix and now measures 0. `examples/arc.cell` still
prints 13 and `examples/owned_string.cell` 44, both ASan clean.

**CLOSED (row 2), and gone from the table above.** A struct holding an `arc`
field was never dropped, so rule 4's retain leaked: `examples/leaks/struct_arc_field.cell`
pinned it at **3000 over 1000 iterations** on both witnesses. Closed
2026-09-15 (late night) by per-struct drop glue in `codegen.zig`: every struct
with an `owned` or `arc` field whose lowered type needs a drop gets a generated
`static inline __attribute__((unused)) void cell_drop_<Name>(cell_<Name> *r)`
after the typedefs, prototypes first and definitions second so a nested
record's glue resolves whatever order the structs were written in, releasing
its owning fields in reverse declaration order and recursing into nested
records. A droppable local of that type is released through it at scope end,
and a droppable `var` of that type declared without an initializer is
zero-initialized so the glue is a no-op before the first write. The predicate
is `needsDrop`, deliberately separate from `hasDropCall`, because that one
also keys the owning-header guard that makes a record COPY into a slot and a
test pins that behaviour. The attribute is measured, not cautious: clang's
`-Wunused-function` fires on an unused `static inline` in the defining file,
and a struct that is declared but never constructed (`examples/arc.cell`'s
`Session`) leaves its glue uncalled.

Measured under AddressSanitizer with the malloc counter, every program below
exits 0, and each has a control at the commit before the glue: the fixture
3000/3000/0 (control 3000/0/3000); `examples/arc_return_field.cell` 3/3/0
(control 3/0/3), so the label, the struct's clone and the two `peek` clones
now balance; an `owned String` field 1/1/0; a nested `Outer { owned inner:
Box, arc tag }` 4/4/0; a struct returned fresh 1/1/0; a struct returned as a
moved local 1/1/0; an uninitialized `var owned b: Box` 1/1/0. One shape
still leaked by design then: a struct moved into an `owned` parameter 1/0/1
(the callee never dropped a parameter, which was row 1's shape, closed
2026-09-16 above). A field
STORE still does not pre-drop the old value, as before. (Closed in part
2026-09-21 by `673f996`: a store to an owned `String` or list field that
borrowck vouches for pre-drops the old value; three shapes still leak, see the
`field_store_old` paragraph in R11 above.)

**The partial-move residual is CLOSED (2026-09-16).** It read: a struct with
one field moved out (`let owned m = p.a`) is skipped entirely, which leaks any
second owning field rather than freeing the moved one twice. The cause was a
granularity mismatch, not a missing rule: `movePlace` already recorded the
moved FIELD PATH in `dead`, but it also marked the whole binding in `moved`,
and `dead` is reset per function, so codegen could only ask the binding-level
`wasMoved` and skipped the record. Borrowck now keeps the same moves WITH their
paths in `moved_paths`, permanent like `moved`, and exposes `wasWhollyMoved`
and `fieldWasMoved`. Codegen admits a record whose only moves are field moves,
and `emitPartialRecordDrop` releases each owning field that was not moved, in
the glue's reverse declaration order; a wholly moved record is still skipped,
and an untouched one still goes through its glue. No rule was added and no
program's verdict changed.

Measured on `examples/leaks/partial_move_field.cell`, 1000 iterations, through
the leak host and malloc counter: `leaks` 1000 and ALLOC=2000 FREE=1000
LIVE=1000 on the tree before, `leaks` 0 and ALLOC=2000 FREE=2000 LIVE=0 after.
The gate pins it at 0. AddressSanitizer is clean on four shapes with an owned
LOCAL as the source (never a parameter, which is never released and would hide
a double free): the straight-line move, a record whose only owning field was
moved (still releases nothing of its own), a read of `p.b` after moving `p.a`
(released after the read), and a move on one branch of an `if` whose callee
really frees its argument.

**CLOSED 2026-09-16: a field moved on only one branch of an if.** The merge
still records `p.a` moved, so the scope-end partial drop skips it; codegen
now releases that field at the keeping branch's end when borrowck recorded
it live there and dead after the merge (`exit_field_liveness`, a sibling of
whole-binding `liveAtExit`). Missing either record keeps the leak. The whole
record is never freed on the else path (that double-frees `p.b` with the
later partial drop). Drop flags are not required.
`examples/leaks/branch_field.cell` measured 1000 before on both witnesses
and 0 after, pinned in the gate.

**CLOSED 2026-09-16: a field revived after it was moved.** It read: a field
written again after being moved out (`take(owned p.a)` then `p.a = "c"`)
kept its moved record, because `moved_paths` was permanent like `moved` and
never revived, so the NEW value leaked. R3a revival now retracts matching
field paths from drop queries (the same `pathPrefix` rule `revive` already
uses on `dead`). A whole-binding `path == ""` is not retracted when only a
field is assigned (that would drop a wholly moved record after
`let owned q = p`). A sibling `p.b` is not retracted. `fieldWasMoved`
then returns false for `a`, so `emitPartialRecordDrop` frees the revived
value; the moved-and-never-revived case still skips. An outer field whose
binding is `loop_moved` stays skipped, so a skip-revival `continue` does
not become a double free. Since 2026-09-16 R2.a refuses that program
outright (its jump clause), so the skip is defence in depth rather than the
only guard.
`examples/leaks/field_revival.cell` measured 1000 before on both witnesses
and 0 after, pinned in the gate. Falsified: retracting `path == ""` on a
field store then dropping the whole record after `let owned q = p`;
freeing `p.a` at scope end when it was moved and not revived; retracting
sibling `p.b` when reviving `p.a`. Each AddressSanitizer double free at
exit 134; restored.

**The partly-moved nested field is CLOSED (2026-09-16).** It read: a move of
part of a field (`p.inner.a`) left the whole top-level field `p.inner`
unreleased, so `p.inner.b` leaked, rather than releasing `p.inner` through
its glue and freeing the moved buffer a second time. `emitPartialRecordDrop`
now recurses. A path equal to `"inner"` still skips the field whole; a
proper `"inner."` prefix partial-drops the inner struct (skip `inner.a`,
free `inner.b`). Same fail-closed skip `fieldWasMoved` already uses. No new
liveness, no CFG, no drop flags. `examples/leaks/partial_nested_field.cell`
measured 1000 before on both witnesses (`leaks` 1000, counter ALLOC=3000
FREE=2000 LIVE=1000) and 0 after, pinned in the gate. Emitting
`cell_drop_Inner(&p.inner)` or `cell_string_free(&p.inner.a)` on that
program was an AddressSanitizer double free of `m` at exit 134; restored.
A field moved on only one branch is closed below, with `branch_field.cell`.

**What had to land first, and why it is part of this closure.** Dropping a
record turns every bitwise alias of its fields that outlives it from a leak
into a use-after-free or double free. Three such aliases were accepted by
borrowck: a `copy` binding of a resource-bearing record, direct or through an
exclusive borrow, and a `copy` parameter of one (R12's binding and parameter
clauses, `c314a0e`). A fourth, an `owned` place in a list-literal element, was
already a MEASURED heap-use-after-free for `String` (R2's list-element clause,
same commit). Both refusals are described under their own rules.

**The typedef-order gap is CLOSED.** It read: `struct A { owned b: B }`
followed by `struct B { ... }` passes `cell check`, and the emitted typedefs
come out in source order, so `cell_A` names `cell_B` before it exists and `cc`
refuses the file (`unknown type name 'cell_B'`). It predated the glue and the
glue could not worsen it, since its prototypes and definitions all follow
every typedef; it was its own gap in the C backend's declaration ordering.
Closed by emitting structs in dependency order instead of source order:
`emitStructsInDependencyOrder` walks each struct's field types depth-first and
emits a referenced struct before its referrer. The edge is taken from any type
name appearing anywhere in a field's type, so a `ref` field (`cell_B *`) takes
the same edge as a value field; `[B]` lowers to the opaque `cell_slice_t` and
needs no edge, but the conservative direction only constrains the order
further, and over-ordering costs nothing while a missed edge emits C that does
not compile. Enums are hoisted ahead of all structs, which is sound because a
struct field may name an enum and an enum can never name a struct. On a cycle
the back edge is dropped and both structs still emit, in post-order, so a
cycle IS reordered (`struct A { owned b: B }` with `struct B { owned a: A }`
emits B then A). Nothing is lost by that: a struct containing itself by value
has no size in C, so no permutation compiles and `cc` reports the cycle either
way; the cycle arm exists for termination, not ordering. An earlier version of
this paragraph said the cycle was "left in source order", which was a claim
about intent rather than about the code, and the cycle test could not catch it
because it asserted only that both typedefs were present. Five tests pin it (forward reference, `ref` field,
independent structs keeping source order, cycle termination, enum before
referring struct); the ordering assertions compare positions rather than
asserting presence, because a presence-only test passes in exactly the
arrangement `cc` rejects, which is how this gap survived in the first place.

**CLOSED (row 5), and gone from the table above.** Reassigning an `arc` `var`
(`var arc v = "one"` then `v = "two"`) leaked the previous box: `leaks` read 3
leaks / 64 bytes for one reassignment, and `examples/leaks/reassigned_var.cell`
pinned it at **3000 over 1000 iterations** on both witnesses. Closed
2026-09-15 (night): `emitAssign` evaluates the new value into a temporary,
drops the old box, then stores. The temporary is not optional, because `v = v`
and `v = mk(v)` read the old box while computing the new one. Scoped to a
whole-binding target naming a droppable `arc` local, and that scope is the
soundness argument: borrowck never marks an `arc` place moved, every alias of
the box that survives a statement is refcounted (a clone at `let arc b = v`, a
retain at a field store, a clone at `return`), a `shared` view holds it only
for the call, R4 refuses the assignment while a borrow of `v` is live
(pinned: "cannot assign to 'v' while it is borrowed as shared"; a borrow that
is dead by then under NLL is accepted and never read again), and R7's write
clause refuses it while a match-arm binding aliasing `v` is in scope. That
last clause was MISSING when this closed at `4c93571`, and the list above
read as exhaustive while it was not: an arm binding is an unretained copy of
the handle (R7 makes it an alias, not a loan, so R4 never saw it), and
`match v { x => { v = "two" \n print(x) } }` passed `cell check`, took the
old box to zero at the store and read freed memory at `print(x)`: AddressSanitizer
heap-use-after-free, exit 134, flat and inside a `while` body, found by the
advisor pass the same night and closed in borrowck beside R4 ("cannot assign
to 'v' while the match binding 'x' aliases it"), for every ownership, since
the `owned` form leaks today and would dangle the moment `owned`
reassignment gets its own pre-drop, which it now has (2026-09-16, below).
`owned` was deliberately NOT covered at first: `[s]` copied the header
without marking `s` moved, so a pre-drop at `s = make()` would have freed
under a list element. That reason is gone: borrowck refuses an `owned`
resource-bearing list element since `c314a0e`. A droppable var declared without an
initializer is now zero-initialized, which also fixes a latent defect: `var
arc v: String` never assigned ran its scope-end drop on garbage. Falsified
before re-pinning: the gate went red on the old constant with both witnesses
agreeing at 0, then `LEAK_REASSIGNED_VAR` moved to 0, where it stays.
Measured under ASan with the malloc counter, all `-Werror` clean, no report:
`v = "two"` then read 6/6/0, equal to two independent `let arc`s; `v = v`
3/3/0; `v = mk(v)` through an `arc`-returning callee 3/3/0; `let arc b = v
\n v = "two" \n inspect(b)` 6/6/0 (the clone keeps `b`'s box: 1 -> 2 -> 1,
no double free); an uninitialized var assigned twice 6/6/0 and never
assigned 0/0/0; a dead `shared` borrow before the reassignment 6/6/0; and
`var owned s = make() \n s = make()` still 2/1/1, pinning that `owned` is
untouched. Four of the six fixtures are now closed and pinned at 0.

**CLOSED, and the row is gone from the table above rather than left in it with
a strikethrough.** An `arc` value unboxed for a `shared` parameter without ever
being bound (`inspect(shared fresh())`) used to drop its handle on the floor,
measured at 2998 leaks over 1000 iterations. `460b9a3` fixed it: the emitted C
now hoists the handle into the statement expression and releases it before the
result is yielded. Measured at **0 leaks**, with `examples/arc.cell` still
printing 13 at 0 leaks, so nothing regressed to buy it.

**ALSO CLOSED, 2026-09-15, same convention.** An `arc` (or `owned`) local
declared inside a statement-position block, a `while` body, an `if` branch, or a
`match` arm body used to be never released, because release was
function-scoped and the binding was popped before the drop pass ran; in a
`while` body that was unbounded, measured at **3000 leaks / 80000 bytes** over
1000 iterations once `leaks -atExit`'s under-count was corrected. `emitStmts`
in `codegen/stmts.zig` is now a block-scope drop point, and `break`/`continue` drop
everything declared since the enclosing loop opened. Measured at **0** on both
the `leaks` count and the malloc counter's LIVE, with the other four fixtures
unchanged. Safe against a loop body that moves an OUTER place because R2.a
already refuses that program (the back edge would use it dead); an outer `arc`
place is cloned into the body's local and the per-iteration drop releases that
clone. **Residual, stated and MEASURED, then CLOSED the same evening:** a
local declared inside a VALUE-position block (`let arc r = { let arc a = ...;
a }`) was not released at that block's exit: `examples/leaks/value_block_local.cell`
read **3000 leaks over 1000 iterations** on both witnesses and the gate
pinned it. `emitValueBlockDrops` now releases a value block's own locals
after its tail is lowered into the destination, with ONE exclusion and ONE
exception. The exclusion: any local the tail can still REACH is left alone,
because the conversion into the declared type happens outside the statement
expression (`return { let owned t = make() \n &t }` copies the view with
`cell_string_from_str` around the braces; a read tail at a list element is
`_cell_t0 = t` with no copy), so freeing inside would hand the copy freed
memory. Reach is TRANSITIVE through the block's own `let`s and assignments,
to a fixpoint, and it has to be: the first version (`85570d6`) asked only
whether the tail NAMES the local, and `let shared s = { let owned t = make()
\n let shared v = &t \n v }` then freed `t` inside the braces and handed
`s` a dangling view (the emitted C showed the free before the value left;
the malloc counter read 1/1/0 and ASan stayed silent because the probe's
callee never touched the bytes, which is why the emitted C is the witness).
Caught and fixed the same night; a codegen test pins the alias shape and a
two-alias-plus-assignment shape. The over-approximation (a tail like
`f(&t)` returning a scalar keeps `t` alive for nothing) is stated rather
than optimised: its cost is a leak, the other direction's is a use-after-free.
At the `owned` sites a borrow alias as the tail is refused outright by
borrowck ("cannot move out of 'v': it is a shared borrow"), pinned. The exception, which is what closes this fixture: a
tail that is a bare identifier naming a block-local `arc` binding lowered
into an `arc` destination was CLONED (`_cell_t0 = cell_arc_clone(a)`), so
dropping `a` after it is 1 -> 2 -> 1; no other destination shape gets that,
in particular not one `emitValueExpr` lowered to `int64` for want of a type.
A moved local is already excluded by `wasMoved`, which is how an `owned` tail
moved out of the block needs no drop. Falsified before re-pinning: the gate
went red on the old constant with both witnesses agreeing at 0, then
`LEAK_VALUE_BLOCK_LOCAL` moved to 0, where it stays. Measured under ASan with
the malloc counter beside controls: the fixture shape and `let arc r = a`
both 3/3/0; `-> arc String { return { let arc a ... a } }` and `return a`
both 3/3/0; an `arc` parameter passed the block and passed `a` both 3/0/3
(row 1); `let owned r = { let owned junk = make() \n let owned t = make()
\n t }` 2/2/0 with `junk` freed and `t` not; the borrow tail 2/1/1 with no
report (the leak of `t` there is the exclusion, and the alternative is a
use-after-free); no ASan report anywhere.
That program became expressible on 2026-09-15 itself: until then the
typechecker typed every block as `()` (so the typed form was refused) and
codegen's inference could not see the block's own `let`, so the untyped form
emitted `int64_t r` and did not compile; both are fixed the same day and pinned
by tests in `codegen/tests_ownership.zig` and `typecheck.zig`. The `owned` form,
`let owned s = { let owned t = make() \n t }`, was refused until later on
2026-09-15 ("cannot bind the unresolved name 't'"), because the
ownership-source walks R10 and R2.b run over an initializer, `arcUniqueSource`
and `ownedMoveSource`, descend to a block's trailing expression without the
block's scope. **Resolved at the `let` position the same day**, and at the
consumption site rather than inside those walks (they run back to back over
one initializer, and `checkExpr` may walk it a third time, so declaring inside
them would advance the binding-id counter once per walk and break the id
lockstep with codegen): `openBlockTail` (first `checkOwnedLetFromBlock`, the
`let`-only form) checks the block's statements
in a scope it keeps open, then treats the tail as the `let`'s own initializer,
so a block-local tail resolves through `lookup`, `movePlace` records the move
in `moved` (which outlives the scope, for a future value-position drop pass),
an `&t` tail is R18, an `arc` tail is R10 naming it, and a nested block
recurses. A block is ONE path, which is why moving through it is sound where
moving through an `if` or `match` is not: `let owned s2 = { s1 }` now moves
`s1`, and a later use of `s1` is a use-after-move. One path with an early exit
inside it is still one path: `let owned s = { if c { return } \n x }` marks
`x` moved for the whole function, so on the `return` path nothing frees `x`
(`pendingDrops` skips a moved binding and `s` does not exist yet). Probed at
`b608d59`: accepted, compiles under `-Werror`, and the outcome on that path is
a LEAK of `x`, never a double free, which is the direction this document
chooses everywhere a drop is uncertain. A second consequence of acceptance:
`checkLet`'s struct-name inference, whose stated residual (a `match` or a block
yielding a struct in an UNANNOTATED `let` leaves `struct_name` null, so a later
`owned` consumption of `s.field` is refused) had no accepted program to apply
to while every block tail was refused, now has one; write the type and it
resolves, as that comment says. Measured: the emitted C
runs under AddressSanitizer with the malloc counter at ALLOC=1 FREE=1 LIVE=0,
so the move is balanced and `t` needs no drop of its own. **Extended to all six R2.b consumption sites later the same day.** The `let`
resolver became one function, `openBlockTail`, and the other five sites (an
assignment into an `owned` place, a call argument, a `return`, an `owned`
struct field, a list-literal element) call it before asking R10 or R2.b: the
block's statements are checked in a scope kept open, a nested block tail opens
again, an `owned` keyword in front of a block is peeled the way `placeOf`
peels it, and the site then consumes the tail as the expression written
there. So a block tail MOVES at the `let`, the assignment, the call argument
and the `return`, whether it names the block's own local or an outer place
(`s2 = { s1 }` and `eat(owned { s1 })` each report a later use of `s1` as a
use-after-move); the list element READS it, which is the same disclosed gap
as `[s1]` (elements are never released, so `t` leaks and `s1` is dropped
once); and the resource-bearing struct field resolves it and then applies its
own rule, refusing a PLACE by name ("cannot store t in owned field 's': moving
a place into an aggregate is not implemented") while a resource-free field
reads it. A block under an `if` or `match` arm is not the consumed expression
and is still refused, now saying so ("the block-local binding 't' reached
through a branch"). A block that yields no value is checked once and the
site stops; falling through to the generic walk would declare its `let`s
twice and break the binding-id lockstep with codegen. What pins that is a
SINGLE-WALK test at the assignment and the call site, not an id canary: a
move of an outer place inside the valueless block (`s2 = { eat(owned s1) }`)
is accepted, where a second walk would report `s1` used after its move
(borrowck's own ids stay self-consistent across a double walk, so a
later-binding canary cannot see one; `cf964b3` shipped exactly that weaker
test and claimed more for it, corrected the same night). A borrow as the
tail gets the bare answer too, and the bare answer at these three sites is
a COPY, not R18: `return { let owned t = make() \n &t }`, `eat(owned { ...
&t })` and `s2 = { ... &t }` are accepted exactly as `return &t`, `eat(owned
&t)` and `s2 = &t` are, and all lower a `str` view into a fresh owning
`String` through `cell_string_from_str`; the block forms then leave `t` to
the value-block residual (ASan + counter: ALLOC=2 FREE=1 LIVE=1, no report)
where the bare form frees it after the copy. No new route opened. Measured under AddressSanitizer with the malloc counter,
each shape beside its plain-place control: `return { let owned t = make() \n
t }` and `return { s1 }` both ALLOC=1 FREE=1 LIVE=0, equal to `return s1`;
`s2 = { ... t }` and `s2 = { s1 }` both ALLOC=2 FREE=1 LIVE=1, equal to
`s2 = s1` (the LIVE=1 is row 5, the old value of `s2`); `eat(owned { ... t
})` and `eat(owned { s1 })` both ALLOC=1 FREE=0 LIVE=1, equal to `eat(owned
s1)` (row 1, the parameter); no ASan report anywhere, all compiled under
`-Wall -Wextra -Werror`. **Residual, stated:** an unmoved local a value-position
block's tail can still reach is not released (the exclusion in the row 4
closure above; `[{ let owned t = make() \n t }]` leaks `t` rather than dangling the
element), and the list element and struct field keep the transfer gaps they
already had.

**A SIXTH gap existed and was never in this table. It is closed by REFUSAL, so
it gets no fixture and changes no constant in the gate.** `let owned ys: [Int] =
fresh()` and `ys = fresh()`, with `fresh() -> arc [Int]`, emitted
`(*(const cell_slice_t *)cell_fresh().ptr)` with **no drop at all**: ASan-clean,
and a leaked box every time. Only the call-ARGUMENT position was the double free
(see R10 above). All three forms are now refused by R10's second axis, so there
is no accepted program left that leaks this way and nothing for a
`examples/leaks/` fixture to measure. The `== leaks ==` stage is unchanged, and
that is the correct outcome rather than a missing test: a refusal removes the
program, it does not make the emission safe.

**Where these numbers now live.** Every count in the table above used to come
from an ad-hoc measurement that existed in no file, which made them
unreproducible and, in one case, quietly stale. They are now pinned by
`tools/check.sh`'s `== leaks ==` stage against fixtures under `examples/leaks/`,
as constants carrying the commit they were measured at. The closed row is
pinned at 0, so any nonzero reading re-opens it. **Read the gate, not this
table, for a current number**; the table is here to say what each gap IS.

**Two make-unique positions R10 did NOT enforce, now ENFORCED.** This section
used to describe a list ELEMENT and a `return` as positions kept safe only by a
C type error, and it recorded a correction to its own first draft: the `cc`
protection was measured on a `[String]`, where `cell_arc_t` and `cell_string_t`
differ, and it does not hold for a slice element type, where

    let arc xs: [Int] = [1, 2, 3]
    let owned zss: [[Int]] = [xs, xs]

passed `cell check` AND compiled clean at `-Wall -Wextra -Werror`, because the
unboxed `cell_slice_t` is exactly the element type the buffer wants. That was
one element type measured and a property of the position asserted, the same
failure the sentence was written to correct.

Both are now rows in R10's own table above and both are refused by `cell check`.
The `return` one still additionally produces a `cc` error if it ever reaches
codegen, which is fine; what changed is that the guard no longer depends on
which two C types happen to coincide. **A C type error is a real stop and it is
loud, which is the safe side, but it was never enforcement**, and a reader who
mistakes either for a defect to be "made to compile" will reintroduce the double
free R10 exists to prevent, because the buffer, not the refcount, is what gets
freed twice.

The list-element case additionally used to be SILENT rather than loud. The
element C type came from the first element rather than the declared element
type, so a `[String]` could hold `cell_arc_t` and a callee reading element 0 got
a refcount box pointer reinterpreted as a length. `a28b773` made it take the
declared type, which converted silent corruption into the loud `cc` error above.
That defect predated the `arc` work; the retain pass only added a reference leak
on top of it.

### What the search covered, which is the honest form of the claim

Not "every remaining gap is a leak", which has been falsified twice. What can
be said is which positions were examined and with what.

**Place positions**: a `let`/`var` initializer, a call argument, a struct
literal field, a list element, an assignment's right side, and a `return`,
each for a bare identifier, a field path including a nested one
(`o.inner.name`), a parameter, and a shadowed binding.

**Value positions**, the ones version two missed and version three added: an
`if`-expression branch, a `match` arm, a block's trailing expression, and each
of those in initializer, return, and call-argument position, plus a `match`
scrutinee. A program exercising five of them at once runs clean under
AddressSanitizer and UndefinedBehaviorSanitizer, and its `leaks` output
accounts for exactly the three disclosed leaks above and nothing else. (That
was measured when the "Still broken" table held three rows; it has been empty
since 2026-09-16. Current leak measurements live in `tools/check.sh`.
The `unbound_list_temp` case described above now pins zero.) Two
value paths cannot be reached at all today for an unrelated reason:
typecheck gives every `if`-expression the type `()`, so an if-derived value
cannot flow into a typed parameter or an annotated binding, and the
un-annotated `let` is the reachable form.

**FORMS OF A MATCH ARM BODY**, added in version four because asserting a
property of "an arm body" from two of its forms is what reopened a
use-after-free. All five were written as programs and run, not reasoned about:

| Form | Result |
|---|---|
| `b => b`, the binding as the arm's value | reaches `emitValueInto`, cloned |
| `b => return b` | **parse error**, `return` is not an expression |
| a trailing `match` as a function's value | **typecheck error**, missing return |
| `b => { return b }`, a BLOCK arm body | reaches `returnedArcNeedsRetain`, cloned. This is the form that was missed |
| `b => { if (c) { return b } else { return b } }` | both branches reach it, both cloned |
| `b => { let arc keep = b ... }` | reaches `emitArgLike`, cloned |

**POSITIONS THAT MAKE AN `arc` VALUE UNIQUE**, added in version four as an
enumeration of four (an `owned` parameter, an `owned` binding, an assignment
into an `owned` place, an `owned` struct field) and **corrected in version five,
because the enumeration was the defect.** Two more consumption sites existed
that no one had asked at, a list-literal element and a `return`, and a third
axis existed that no position could see, an `arc`-ness coming from a
signature's return type rather than a binding's annotation. R10 above now tables
six sites.

**The structural answer is not a longer list.** Version five replaced the
optional-place verdict, whose "none" meant permit, with a total verdict whose
undecidable case means REFUSE. That is what makes the next unenumerated form
fail closed instead of silently joining this section as version six. Every one
of the three widenings so far escaped through the same permissive default, and
enumerating harder was tried three times.

**What that is not.** It is not a proof. It is a list of positions that were
written as programs and run. A position not on that list has not been ruled
out, and the record of this section is that unexamined positions have twice
contained a dangling reference.

**The landmine that was here is now a scar, and the scar is more useful.**
An earlier revision of this paragraph said `returnedArcNeedsRetain` could
safely spell R11 rule 3's exception as "not droppable", because a match-arm
binding could not reach it: `return` is not an expression in this grammar, so
`b => return b` does not parse, and a trailing `match` is not an implicit
return. **Both of those facts are true and the conclusion was false.** An arm
body may be a BLOCK, and a block's contents are statements, so

```cell
match s { b => { return b } }
```

parses, passes `cell check`, and reaches that branch; a nested `if` inside such
a block is a second form. Removing the `Local.is_param` field on that
derivation reopened a use-after-free that had been fixed. The field is
restored, the exception is parameter-only again, and both forms have tests.

The general lesson, which is the reason this paragraph is kept rather than
deleted: **enumerate the forms of a construct before asserting a property of
all of them.** Two forms of an arm body were checked and a third existed. The
same failure produced every finding in this section's history.

One cost of the restored field, stated because it is a real trade and not a
free win: when the scrutinee is an `arc` PARAMETER, the arm binding copies a
reference the function never releases, so cloning it leaks one instead of
dangling. Codegen cannot tell that scrutinee apart from a local one here, and
the asymmetry says take the leak.

A hand-written C callee that honours `cell_rt.h` section 7 and releases its
`arc` parameter balances exactly; `examples/arc_host.c` is one.

---

## 3. `copy`

### R12. What `copy` exempts

A `copy` place is exempt from R2, R3, and R6. Passing it, returning it, or
binding it duplicates the value; the source stays live.

```cell
pub fn main() {
    let copy n = 42
    consume(copy n)
    consume(copy n)   // legal: n was duplicated, not moved
}
```

`copy` does **not** exempt a place from R14: a `copy` binding declared with
`let` is still immutable, and assigning to it is still an error. Copyability
and mutability are independent, and the current checker already treats them so.

**`copy` BINDINGS and PARAMETERS are refused on a resource-bearing type too,
since 2026-09-15, and until then only fields were.** A `copy` place is
bitwise-duplicated and never retained, so when its type owns resources the
duplicate is a second header over one allocation. Three routes reached it, all
measured accepted at `76128ba` and all emitting a plain `cell_Box snap = buf;`:

```cell
let copy snap = buf                 // 1. direct, over an owned record
let exclusive v = &mut buf          // 2. through a borrow, whose REFERENT
let copy snap = v                   //    is what the copy duplicates
pub fn f(copy b: Box) -> Box { ... } // 3. the parameter position
```

They were harmless only while a `record` was never dropped. R11 row 2's drop
glue drops both names, which is a double free of one `cell_string_t`, so this
refusal had to land before it and not after. Route 2 is the one a rule reading
the initializer's own type would miss, so the binding type is resolved through
the borrow to its referent. The parameter case is asked before the bodyless
early return, because the CALLER is what duplicates the header and that call
site exists whether or not this module carries the body.

The negative answers are pinned by their own tests: a scalar-only record is
still copyable although it has a struct name, every `copy` in `examples/` is
untouched, and an `arc` binding of the same resource-bearing type is still
accepted, because an `arc` place retains rather than duplicating. A binding
whose type resolves to nothing at all is PERMITTED rather than refused, and
that policy still stands; the example given here for it was wrong. `let copy c
= s` over a `String` binding with no annotation is **refused**, and was already
refused when this paragraph was written: `inferBindingType` resolves a call
initializer through the signature table and an ident through its source
binding. Measured 2026-09-16 across four shapes, every one refused: call
initializer, binding-to-binding with and without an annotation, `copy` of a
`shared` parameter, and a struct field.

**The route that really was open was a match, and it is CLOSED as of
2026-09-16.** `let copy c = match s { x => x }` over an owned `String` reached
no verdict, because `inferBindingType` had no `.match_expr` arm. The reason it
is worth writing down is what was underneath: codegen's own inference had the
identical hole, so the emitted temporary fell back to `int64_t` and `cc`
rejected the module with `assigning to 'int64_t' from incompatible type
'cell_string_t'`. That C type error was the only thing standing between the
program and two `cell_string_t` headers over one buffer, and it was invisible
as a safety property because it looked like an unrelated backend bug. Fixing
the backend alone would have made the language strictly less safe, so both
sides moved in one commit: codegen binds the arm's pattern name to the
scrutinee's type during inference, and `inferBindingType` resolves an arm body
that IS the arm's binding to the scrutinee's type. Both are narrow, by shape,
and a scalar match stays accepted. The lesson generalises past this rule: when
a front-end gap is masked by a back-end error, closing the back end first
removes the only guard.

One named over-refusal, in the safe direction. `let copy text = &mut name`
over a `String` is refused, because the binding's type resolves through the
borrow to its referent. For the three runtime shapes the C backend's
owning-header guard makes a `copy` of a borrow a POINTER (`cell_string_t *text
= &name;`), never a header copy, so that particular program was never a second
owner. It is refused anyway rather than special-cased, because the exemption
would be an enumeration of the shapes this backend happens to alias today,
asserted in the front end, which is the reasoning failure this file keeps
cataloguing; the codegen test that pins the guard keeps the program as a
rejected one and says so.

`copy` is an assertion by the programmer, not yet a derived property for every
position. Struct declarations now reject `copy` fields whose declared type is
resource-bearing or cannot be resolved, including nested structs and optional
or result wrappers:

> `err: 'copy' is not valid for 'Buffer': it owns a field of type '[Byte]'`

This declaration-time check fails closed and preserves scalar and recursively
resource-free copy fields.

**The classifier reads the keyword, not only the type**, and the first version
did not. `arc Point` and `Point` are different representations of the same
declared type: measured, the first emits `cell_arc_t point;` and the second two
`int64_t`s. A classifier that recursed on the type alone saw a scalar-only
record inside `arc`, called the enclosing struct resource-free, and let a `copy`
field shallow-copy a refcount header, producing a second owner that never
retained. Field annotations and the qualified `.ref` spelling (`copy point: arc
Point`) both now carry their keyword into the recursion.

The exemption is exact rather than convenient: `arc` over a **primitive** stays
by value, because the language contract says so and the emitter agrees --
`arc Int` emits `int64_t`, and an enum is a distinct integer type. So the rule
mirrors codegen's `applyOwnership`, whose first line returns the base type
unchanged when the shape is primitive. The two are one rule in two files; change
one and the other is wrong.

Other `copy` positions still rely on the annotation without deriving
copyability, so resource-owning copy bindings remain an unchecked correctness
hole, and list elements remain a separate transfer and release gap.

---

## 4. Annotation agreement

### R13. Annotations must be consistent

**R13.0 -- the borrow sigils are spellings, not annotations.** `&x` spells
`shared x`; `&mut x`, `&var x` and `&exclusive x` all spell `exclusive x`.
`refKind` normalizes every one of them to a `LoanKind` before any rule runs, so
none of R1-R18 has a case for them and R15 compares a sigil-derived mode
against a parameter exactly as it compares a written keyword. `&var` was
admitted from the CELL v2.0 surface and required no change to this checker.

**R18 is what this clause costs when a rule forgets it.** `checkLetInit`'s
first branch keyed on `refKind`, which is the sigil half only, so the two
spellings this clause calls identical got different answers -- one an exit-134
double free, the other a silent move. R18 keeps the clause true by asking
`borrowSource` rather than switching on `ref_shared`/`ref_exclusive` itself.


1. A parameter may be annotated before the name (`shared a: Int`) or on the
   type (`a: shared Int`), never both.

   > `err: parameter 'a' is annotated twice: 'owned' before the name and 'shared' on the type`

2. The canonical form is before the name for parameters and struct fields, and
   on the type for return types and nested positions. A non-canonical form is a
   warning, not an error.

   > `warning: write 'shared a: Int' rather than 'a: shared Int' for a parameter`

3. A body file's definition must match its declaration exactly on ownership
   (SPEC 1.2, rule 11).

   > `err: 'grow' body does not match its declaration: parameter 1 is declared 'exclusive Buffer' but defined 'owned Buffer'`

4. **Prerequisite: scope the symbol table. DONE as of `8dd5673`.** The checker
   must push a scope per function and per block, because a module-wide map
   produces false positives and false negatives across function boundaries.
   Measured as fixed in 0.4. This no longer blocks the rules below.

### R14. Assignment requires a mutable place

Enforced by `src/cell/borrowck.zig`, not by the typechecker. Typecheck still
rejects a type mismatch on assignment; it does not also report R14.

```cell
pub fn main() {
    let copy x = 1
    x = 2
}
```

> `err: cannot assign to immutable binding 'x'`
> `note: 'x' is declared immutable here`

Measured: this fires with a real path, line, and column, names the place, notes
the `let`, and exits 1. `cell check examples/rejected/immutable_assign.cell`
prints the error once.

What works, verified:

- The target is an expression, and `ast.rootName` finds the base binding, so
  **field assignment is checked**: `b.len = 1` where `b` is an immutable `let`
  is an error.
- Parameter mutability follows the ownership mode: `exclusive` and `owned` are
  mutable; `shared`, `arc`, and `copy` are not. Measured for all three
  immutable modes.
- Diagnostics go through `Bag.render`, so they carry the source line and caret.

**Second clause: a binding that already holds a borrow may not be reassigned.**
Enforced in `checkAssign`.

> `err: cannot assign a borrow of 'b' to 'e': it already holds a borrow, and rebinding one is not defined in this revision`
> `note: the C backend writes THROUGH the borrow rather than retargeting it, so the two readings of this statement differ; bind a new name instead`

R14's first clause already refused this for a `let`, by immutability, and there
is a test named for it. `var` reached a gap, and the gap was that the statement
has TWO meanings and the compiler implemented a different one in each half:

```cell
var exclusive e = &mut a
e = &mut b
```

- `borrowck.zig` read it as a RETARGET, and read it wrong. `placeOf` returns
  null for a unary, so `checkExpr` created a TEMPORARY loan on `b` that died
  with the statement, while `e`'s named loan still pointed at `a`. After the
  statement there was a loan on `a` and NONE on `b`, so a following
  `take(owned b)` was accepted.
- `codegen.zig` reads it as a WRITE THROUGH and emits `*e = *&b;`. It never
  retargets anything.

The second reading is the one that runs, and it is not a stale-loan nuisance.
Measured at `b3698a7` with `make() -> String`, `var owned a = make()`,
`var owned b = make()`, `var exclusive e = &mut a`, `e = &mut b`: the emit was
`*e = *&b;` followed by `cell_string_free(&b); cell_string_free(&a);` with `a`
and `b` holding the same buffer pointer. **AddressSanitizer: attempting
double-free, exit 134.** `a`'s original buffer leaks in the same statement.
`cell check` said `ok`; `cc` said nothing at `-Wall -Wextra -Werror`.

It is REFUSED rather than modelled. Modelling the retarget means killing `e`'s
old loan, and killing a loan is the unsafe direction under a holder keyed by
NAME rather than by binding id: a shadowed name would remove a loan that is not
this binding's, and a removed loan permits. Modelling the write-through means a
place for `*e`, which "places, not names" does not have, since a place is a
binding plus a field path and a referent is a different binding. Neither is
contained, and the language has not decided which meaning it wants.

The refusal is scoped to an EMPTY target path and to a value that is provably a
borrow, so the two legitimate neighbours survive: `buf.len = new_len` through
an `exclusive buf: Buffer` (a field write, which `examples/ownership.cell`
does) and `e = Buffer { len: 3 }` (a whole-value write through the borrow,
which `runtime/cell_rt.h` section 7 defines). `borrowSource` is what tells
those from a retarget, and it is total: a value it cannot prove is not a borrow
is refused too.

"Holds a borrow" is asked TWO ways, because neither alone is enough. The
declared annotation catches `var exclusive e = &mut a`. A scan for a named loan
whose holder is this binding's name catches a binding whose annotation is not a
borrow but which `checkLetInit` still turned into a named loan: it creates one
whenever the initializer is a `&` form, regardless of the annotation. The scan
is by name, so a shadowed name can match a loan that is not this binding's;
that direction only ever refuses an assignment, never permits one.
`examples/rejected/borrow_retarget.cell` is the corpus form.

The witness for the second way used to be `var owned e = &mut a`. **R18 now
refuses that at the `let` itself**, so no loan is created for it and the scan
cannot see one; `var copy c = &mut a` and `var arc c = &mut a` still reach the
loan branch, so the scan is still load-bearing and the test moved onto the
`copy` spelling.

There is still no check that the target is *assignable* at all. Assigning to a
literal or a call result is accepted and emits nonsense C:

> `err: cannot assign to this expression: only a binding or a field of one is assignable`

### R15. Call-site annotation must match the parameter

An explicit ownership prefix on a call argument must equal the callee's
parameter annotation. Omitting it is legal and infers from the signature.

```cell
pub fn take(owned b: Buffer) { }

pub fn main() {
    let owned buf = Buffer { data: [], len: 0 }
    take(shared buf)
}
```

> `err: 'take' expects parameter 'b' as 'owned', but the argument is passed as 'shared'`

`&x` is an alternative spelling of `shared x` and `&mut x` of `exclusive x`, so
the same check applies to those, and those two *do* survive into the AST as
`UnaryOp.ref_shared` and `UnaryOp.ref_exclusive`.

**Implemented as of `67529a9`.** This rule was blocked on the parser for most
of the project's life: `parsePrimary` consumed the ownership keyword and
returned the operand's kind with only the span widened, so the prefix never
reached the checker. Three commits closed it. `b39c158` keeps the prefix as an
`annotated` wrapper on the argument node, `9917ec7` teaches `refKind` to peel
that wrapper so a written prefix does not disturb loan provenance, and
`67529a9` compares the written mode against the parameter's and reports the
diagnostic above.

Codegen learned about the new node (both `b39c158` and `9917ec7` touch
`codegen.zig`) but the emitted C for a call is unchanged: it still takes its
mangling and its address-of from the callee's signature, so `exclusive` still
emits `cell_grow(&buf, 16)`. The codegen test `a call site is lowered against
the callee's parameter ownership` pins that. The prefix is a checked assertion
about the call, not a lowering instruction.

---

## 5. Drops

### R16. An `owned` place is destroyed at the end of its scope

**Partially implemented as of `codegen.zig`'s drop insertion (task 3).** The C
backend now emits `cell_string_free`, `cell_slice_free`, or `cell_arc_drop`
for an `owned` or `arc` `let`/`var` local that borrowck's move analysis never
marks moved, at the end of its function's body and before every `return`, in
reverse declaration order. This is **not** the rule as stated above, in three
ways, and each is a real, documented gap rather than an oversight:

- **Function-scoped, not block-scoped: CORRECTED 2026-09-15.** A local
  declared inside a nested `if`/`match`/`while` block used to be dropped only
  at a `return`; if its enclosing block ended normally, it leaked (it was
  popped before the function-end drop could see it). `emitStmts` now drops
  a statement-position block's own locals at its closing brace, and
  `break`/`continue` drop everything declared since the enclosing loop
  opened, so this row of the list is closed for statement position, and
  `emitValueBlockDrops` closes it for value position the same evening. What
  remains of it: a local a value block's TAIL can still reach (a borrowed
  view, also through an alias; a place read into a list element) is left
  unreleased, because the conversion into the destination type runs outside
  the braces.
- **Conservative on moves, in the leak-safe direction.** Borrowck's move
  tracking merges branches conservatively (a move in one arm of an `if`
  marks the place moved for everything after it, whether or not that arm
  ran, unless that arm always leaves by `return`/`break`/`continue`,
  2026-09-17), so a conditionally-moved value is never dropped on any path,
  including the paths where it was not actually moved. That is a real leak,
  and it is intentional: dropping a maybe-moved place risks a double free,
  and leaking is the strictly safer failure.
- **"Moved" means moved anywhere in the function, once, permanently.**
  (Superseded for the scope-end drop and for stores by the two CLOSED
  entries below; kept as the history they correct.) A
  `var` that is moved and later revived by a fresh assignment (R3a) is
  never dropped either, even though it holds a fresh, unmoved value at the
  function's end. The revived value leaks, and so does every value such a
  var is reassigned away from: `emitAssign` gives a MOVED `owned` var no
  pre-drop, because its old value may belong to whoever took it.
- **CLOSED 2026-09-16: the plain `owned` reassignment.** `var owned s =
  make() \n s = make()`, with no move of `s` anywhere in the function, leaked
  the old value on every store. It was left that way while `arc` vars got a
  pre-drop (R11 row 5, closed 2026-09-15), because a list literal `[s]`
  copied the header without marking `s` moved. borrowck refuses that
  element since `c314a0e`, and a match-arm alias, a live `shared` borrow, an
  `owned` struct field and a `shared` field were all probed and are refused
  before a reassignment, so `emitAssign` now releases the old value of a
  droppable `owned` `String` or list var (a parameter included: the callee
  owns it) exactly as it does an `arc` one, gated on borrowck's `wasMoved`
  answering no. `examples/leaks/reassigned_owned_var.cell` measured 2000 on
  both witnesses before and 0 after (`ALLOC=4000 FREE=4000`), pinned in the
  gate; ASan clean. An edge program (revival, a one-branch move, a
  parameter, a var with no initializer, `s = grow(s)`) measured 650 before
  and 350 after, the 350 being exactly the revival and one-branch leaks
  derived by hand, and ASan clean. Removing the `wasMoved` gate made the
  revival shape an AddressSanitizer double free (exit 134), so that gate is
  load-bearing, not tidiness. Records are not covered (a record var keeps
  the plain store).
- **CLOSED later the same day: the decision is per STORE, not per binding.**
  The first version asked `wasMoved`, which is not flow-sensitive, so a var
  moved only AFTER its reassignment (`v = "b" \n return v`, or a later
  `take(v)`) got no pre-drop and leaked (100 over 100 calls, measured).
  borrowck now records, at each whole-binding store, whether the target
  still holds a value once the right side is checked
  (`Checker.assign_liveness`, read by `assignReleasesOldValue`), so
  `v = pass(v)` counts as moved, and a revived var's NEXT store releases the
  revived value. `dead` is lexical, and a `while` back edge can bring a move
  made later in the body (including one followed by `continue`) to an
  earlier store in the next iteration, which the checker accepts; so every
  store recorded inside a `while` body is cleared when that body moves the
  same binding anywhere. Both guards were measured by removing them: without
  the loop clearing, the `continue` program was an ASan double free (exit
  134); recording every store as live made `v = pass(v)` followed by a read
  a heap-use-after-free. `examples/leaks/reassigned_owned_var.cell` gained
  two later-move helpers and reads 4000 before either change, 2000 at
  `2d95a51`, and 0 after. What still leaks, by design: a store whose target
  was already moved, any store inside a `while` body that also moves the
  target (even on an iteration where the value is live), and a revived var's
  final value at scope end (the scope-end drop still reads `wasMoved`).
- **CLOSED the same day: the revived var at scope end.** The scope-end
  drop is decided per EXIT as well. borrowck records, at every block end
  and every `return`, whether each visible binding still holds a value on
  the path it walked (`Checker.exit_liveness`, read by `liveAtExit`), and
  codegen releases a moved non-record var only at an exit recorded live.
  `dead` answers per path because `if` and `match` start each branch from
  the entry state and union the results, so a one-branch move or a
  one-branch revival stays dead after the merge. `while` needs two guards,
  because R2.a checks only the path that reaches the end of the body: a
  binding declared outside a loop and moved anywhere in it is never live at
  an exit recorded inside that loop, since a `continue` can bring the move
  to it, nor at any exit after it, since a `break` can skip the revival.
  Removing either guard was measured as an AddressSanitizer double free
  (exit 134). `examples/leaks/revived_var.cell` (body end, `return`, nested
  block, `owned` parameter, list) measured 5000 on both witnesses before
  and 0 after, pinned in the gate. **CLOSED 2026-09-16, the four residuals
  that sentence named:** a var kept on the non-moving branch (501 -> 0,
  `branch_move.cell`), a revival then `continue` (1000 -> 0,
  `loop_jump_revival.cell`), a revival inside a value-position block (1000
  -> 0, `value_block_revival.cell`), and a record revived after a whole
  move (1000 -> 0, `revived_record.cell`). **CLOSED 2026-09-16: a var
  moved inside a `while` it was declared outside of.** `loop_moved` still
  poisons in-loop exits and the function-end `block_end` (removing that
  was an AddressSanitizer double free at exit 134). borrowck now records
  `ExitKind.after_loop`, keyed by the `while` statement, live only when
  the walk saw no condition move, no dead entry at body end, and every
  `.jump` still holding a value. Codegen releases that binding after the
  closing `}`, moved-only. `examples/leaks/loop_cross.cell` measured 1000
  on both witnesses before and 0 after, pinned in the gate; ASan clean.
  **CLOSED 2026-09-17: a `return` inside the loop.** The loop's poison
  now skips `return` records: a `return` leaves the function, and in an
  accepted loop R2.a makes every iteration start with each carried outer
  binding holding a value, so the single walk's state at the `return` is
  the state on every iteration. A loop that reported any error keeps its
  `return` records poisoned, because codegen emits C for rejected modules
  (falsified: dropping that re-poison fails the `back_edge` codegen pin).
  A binding dead on loop entry and revived inside still leaks at a
  `return` before its revival (the walk sees it dead). `examples/leaks/return_in_loop.cell`
  measured 500 on both witnesses before and 0 after, pinned in the gate;
  a probe with returns before the move, between move and revival, and
  after the revival (1080 calls) measured 0 and ran ASan-clean.
  **FIXED 2026-09-17: the after-loop release freed a value read after the
  loop.** It held back only when the enclosing block end recorded the
  binding live, and a loop-moved binding's block end is always recorded
  dead, so a READ after the loop (`print(shared s)`, `return k +
  view_len(shared s)`) saw a zeroed header: a silent wrong answer, with
  AddressSanitizer and the malloc counter both quiet. Codegen now skips the
  after-loop release for a binding mentioned in anything that can run
  later (the rest of every enclosing block, and every enclosing loop body),
  so that value LEAKS instead until drops are precise.
  `examples/loop_revive_read.cell` prints 19 on all three backends; the
  pre-fix compiler prints 13.
  **CLOSED 2026-09-17: a skip-revival `break` whose place is never used
  after the loop.** borrowck records `ExitKind.after_loop_skip` when an
  outer binding of the current block is moved only as a whole, not by the
  condition, holds at body end, and is dead only at this loop's own
  `break`s, with every candidate dead at the same set of them (and no
  plain `after_loop` binding in the same loop). It lists those `break`s in
  `skip_breaks`. Codegen releases the binding after the loop and lowers
  each listed `break` as `goto cell_skip_N;` to a label placed after the
  release; a `break` that still holds the value stays a `break` and runs
  it. Anything else keeps the leak. `examples/leaks/skip_revival_break.cell`
  measured 500 on both witnesses before and 0 after, pinned in the gate;
  AddressSanitizer clean. Falsified: the same C with the `goto` put back
  to `break` is an AddressSanitizer double free (exit 134). **Corrected 2026-09-16: this
  sentence used to say a skip-revival `break`/`continue` only LEAKED.** The
  drop side was right, but the same programs were ACCEPTED when a later use
  made them double frees: a skip-revival `continue` of a place declared
  outside the loop, and a skip-revival `break` followed by a use after the
  loop, each ran as an AddressSanitizer double free (exit 134) with no
  `cell_string_free` of that place in the emitted C. The fault was
  borrowck's, and R2.a's jump clause now refuses both; see R2.a.
  **CLOSED 2026-09-16: a nested field whose sibling was moved.**
  `emitPartialRecordDrop` recurses into a partly moved record field
  (skip `inner.a`, free `inner.b`); `examples/leaks/partial_nested_field.cell`
  measured 1000 before and 0 after, pinned in the gate.
  **CLOSED 2026-09-16: a field moved on only one branch of an `if`.**
  Per-field exit liveness (`exit_field_liveness`) records whether each
  moved path still holds a value at a `branch_end` (pre-merge) and at the
  enclosing exit. Codegen frees an owning field that is live here and
  dead after the merge; missing either record keeps the leak. The whole
  record is never dropped on the keeping path. `examples/leaks/branch_field.cell`
  measured 1000 before and 0 after, pinned in the gate. Falsified: freeing
  `cell_drop_Pair(&p)` on the else path, freeing `p.a` at scope end as well
  as else, or freeing `p.a` on the then path, each AddressSanitizer double
  free at exit 134; restored.
  **FIXED 2026-09-17: a value moved only AFTER an `if` or `match` was
  freed inside it.** The branch-end release (whole values, records and
  fields alike) read "moved somewhere in the function" and "dead at the
  enclosing block's end", which a move later in the block satisfies, so
  every branch of an unrelated `if` (since 1eaed84) or `match` (since
  38e33a2) freed the value and the later move handed over a zeroed header.
  A wrong answer, not a crash: AddressSanitizer stays silent because
  `free(NULL)` is legal. borrowck now records `after_branch`, the liveness
  right after each `if`/`match` merge, and codegen skips a branch-end
  release for a binding still held there. `examples/move_after_branch.cell`
  prints 29 on all three backends; the pre-fix compiler prints 1.
  **CLOSED 2026-09-16: a field revived after it was moved.** R3a retracts
  matching field paths from `moved_paths` drop queries; `fieldWasMoved`
  is false for the revived field so the new value is released at scope
  end. `examples/leaks/field_revival.cell` measured 1000 before and 0
  after, pinned in the gate. A skip-revival `break` with no later use and
  a `return` inside an accepted loop are released since 2026-09-17 (see
  the after-loop entry above); a skip-revival `continue` of a place
  declared outside the loop is refused by R2.a since 2026-09-16.

Formerly out of scope and closed 2026-09-15: a `struct` with owning fields is now destroyed through generated per-struct drop glue (R11 row 2, above), so the paragraph that stood here is history. The partial-move case that stood here is closed as well (2026-09-16): a struct with one field moved out now has its remaining owning fields released, and a nested field whose sibling was moved is released by recursing that same partial drop. A field moved on only one branch is closed the same day (`branch_field.cell`): it is released on the keeping path from per-field exit liveness, not by drop flags. A field revived after it was moved is closed the same day (`field_revival.cell`): R3a retracts that path from `fieldWasMoved`.

### R17. Double free is prevented by R2, not by a runtime check

The model has no runtime ownership tracking, no sentinel value, and no
poisoning. Every double-free and use-after-free guarantee this document
describes rests entirely on the static rules above being implemented and
correct. R2 is not the only rule carrying that weight: R2.b, R10's unique
clause and **R18** each closed a measured double free of their own, and each
one was a rule R2 was assumed to cover and did not. **The checker exists and enforces only the rules `borrowck.zig`'s header
lists. Outside that list, and wherever a backend still carries a disclosed
gap, Cell provides no memory-safety guarantee of any kind**, and no document
in this repository should say otherwise. (Reworded 2026-09-21 from "Until the
checker exists", written before it did.)

---

## 6. Implementation order

Ordered so each step is testable and none depends on a later one. Steps marked
*(front end)* need a change under `src/cell/` outside the checker.

1. **Prerequisites.** Scoping (R13.4) is **done** as of `8dd5673`. What remains:
   fix R14's message, note, and rendering, and confirm parse errors reach the
   user (SPEC 11 and 0.5). None of these change the language.
2. **R1, R2, R3, R3a**: moves and use-after-move for whole bindings. Highest
   value, and needs only a per-place live/dead flag plus the spans that already
   exist. `examples/rejected/use_after_move.cell` is the first test.
3. *(front end)* **Keep the call-argument ownership annotation**, then **R15**
   and the explicit form of **R9**. The annotation and **R15** are **done** as
   of `67529a9`. **R9** is now **done** too, for the forms it owns: an
   exclusive borrow of an `arc` place (every spelling, through `createLoan`)
   and a write through one (the strict prefixes of an assignment target). The
   one form it still does not own is the parameter rebind its own example
   shows, `arc n: String` with `n = "other"`, which has an empty path and stays
   R14's, with R14's generic message. See R9.
4. **R4, R5**: shared XOR exclusive, with the lexical loan scopes of 0.3.
   Needs loan provenance recovered from `&`/`&mut` initializers.
5. **R6**: field-path disjointness, using `Expr.field` and `rootName`.
6. **R7**: pattern binding ownership, for the pattern forms that exist.
7. *(codegen)* **R10, R11**: `arc` semantics and retain/release insertion.
   Needs `arc T` to lower to `cell_arc_t` first.
8. **R12**: general `copy` checking. Struct fields now use a recursive,
   fail-closed resource classifier; bindings and other positions still need a
   complete type representation.
9. **R8, R17**: escape checking and the runtime side of the double-free
   guarantee. **R16 (drop insertion) is partially done** without a
   control-flow graph, by consuming borrowck's existing conservative move
   tracking directly (block-scoped for statement-position scopes since
   2026-09-15, `let`/`var` locals only, structs excluded); see R16 above for
   exactly what landed and what did not.
   **Revisiting 0.3 in favor of NLL is DONE for named loans, and it needed no
   control-flow graph.** An earlier version of this step claimed it was gated
   on one. R8 is what makes the claim decidable syntactically: a loan value
   cannot escape the block that created it, so its region is already bounded by
   the holder's lexical block and the non-lexical rule only shrinks it. See 0.3
   for the two conditions, the call-argument whitelist, and the taint closure
   over derived bindings that is deliberately still missing.

Steps 1 through 3 would give Cell a real move checker. Everything after that is
the harder half.

---

## 7. Related documents

- `docs/SPEC.md`: the language specification, section 4 on the five annotations
  and section 12's construct-by-construct status index.
- `examples/ownership.cell`: the annotations as they parse today.
- `examples/rejected/`: programs that pass `cell check` today and that a
  conforming implementation must reject. Each names the rule it violates, and
  together they are the checker's first test corpus.
