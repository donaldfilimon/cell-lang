# Reject unsafe aliases entering owning struct fields

**Status (2026-12-23):** Landed 2026-09-08 (`6b6a8ee`, `71e51c2`).

Milestone 2 safety slice. This closes struct-field alias creation; list-element
type propagation and complete aggregate transfers/destruction are separate work.

## Confirmed defect

At compiler revision 584162a, `make() -> String { return "ab" }`, followed by
`let owned s1 = make(); let owned t: Tag = Tag { name: s1 }; take(owned t.name)`
passes checking and C compilation. A C host implementing `take` by freeing its
owned String produces an AddressSanitizer double free, process SIGABRT (-6).
Tag declares `owned name: String`. Both the field and original local hold one
buffer; the checker reads the initializer and the original local still drops.

Independent follow-up reproduced the same failure for a `copy String` field
and a `copy [Int]` field: checking, emission and ASan compilation succeeded,
then extraction/return of the field caused double-free exit 134. A copy field
annotation is trusted by later duplicability checks, so guarding owned field
initializers alone cannot close this structural field boundary. Shared and
exclusive field declarations already fail under R8.

## Bounded implementation

In borrowck, introduce a total recursive resource-shape classifier over declared
AST types: primitive numeric/Bool/Byte/unit and known enums have no resources;
String and lists have resources; optional/Result inherit payload resource
properties; structs recursively combine all field shapes. Unknown names and
unproved recursive cycles return unknown. Ownership keywords cannot make a
resource header trivially copyable. Use existing type definitions rather than
guessing from expression spelling.

At struct-field declaration checking, use that same classifier to reject a
`copy` field with resource or unknown shape. Preserve copy fields whose shape
is proven resource-free, including recursively scalar-only structs. This is
a conservative boundary pending complete structural copyability; ARC fields
retain their separate representation and retain/release semantics. Do not
rely on the initializer guard to protect later field extraction or return.

At the existing declared-owned struct-field initializer choke point, keep the
R10 check. A no-resource destination retains existing checking, including
scalar identifiers and scalar-only record identifiers. Unknown destination
shape fails closed. For a resource destination, first use the total borrowSource
classifier and reject borrow/unresolved results. Then use ownedMoveSource and
allow only a fresh no_owned_place result; reject places, aliasing arm places and
unknowns. This order matters: ownedMoveSource calls sigil borrows no_owned_place,
relying on checks that previously did not run at fields.

Keep existing scalar-return and fresh owning-call controls valid. Do not mark
sources moved without implementing aggregate drop/partial-move state. Do not
claim this implements transfers: diagnostic must explain this is an unsupported
transfer into an owning aggregate and identify source and destination.

## Tests and boundaries

Add named tests and a rejected corpus fixture for the confirmed String case;
cover field-path and annotated place sources, nested resource-bearing structs,
list-typed fields, optional resource fields, borrowed sigil/keyword/call sources,
and unknown/cyclic destination types. Exercise all enum variants of both total
classifiers. Preserve scalar field identifiers, scalar-only record identifiers,
fresh String literal/call fields and existing accepted corpus contracts.
Include copy-field String/list reproductions and nested resource-bearing copy
field declarations, plus scalar-only copy field controls. R8 shared/exclusive
field rejection must remain intact.

Recheck the exact retained ASan reproduction: it must now fail cell check before
emission. Run named regressions and full tools/check.sh with direct captured
exit and actual test count. Update current false 'not a double free today'
comments in the changed code and ownership rule discussion, explicitly leaving
list elements and fresh-aggregate cleanup outstanding. Request independent
review of the complete task commit range before marking the slice complete.

## Independent review follow-up: ARC representation

The first implementation at `6b6a8ee` ignores field ownership while recursively
classifying structs. Review measured a scalar-only `Point`, an `arc Point`
field inside `Holder`, and a `copy Holder` field inside `Bad`: checking and C
emission succeed, and the nested field is a `cell_arc_t` handle. Treating
`Holder` as resource-free permits an unretained duplicate. The canonical
ownership-qualified type spelling `copy point: arc Point` has the same gap.

Classification must preserve representation-changing ownership at both field
annotations and `.ref` types. ARC over a nonprimitive payload is a resource
even when the payload itself contains only scalars. Primitive ARC remains
by-value under the existing language contract: measured `arc Int` emits
`int64_t`, so rejecting every ARC annotation would impose the wrong boundary.
Use the compiler's canonical primitive classification and fail closed on
unknown representations. Include nested and qualified ARC-record tests,
primitive ARC controls, and the scalar identifier/scalar-record initializer
controls requested by specification review. Review and rerun the full gate
before closing this field-safety slice.
