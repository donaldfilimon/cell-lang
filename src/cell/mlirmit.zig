//! Textual MLIR emission from `hir.Module`.
//!
//! DIALECTS, AND WHY THESE ONES.
//!
//! `func`, `arith`, `memref`, `cf`. All four are upstream, registered
//! dialects, so `mlir-opt` parses and verifies this output with
//! `allow_unregistered_dialects` off. Nothing here is a custom dialect and
//! nothing here is a placeholder operation.
//!
//! `cf` RATHER THAN `scf`, AND THIS WAS MEASURED THE HARD WAY. The first
//! version of this backend used `scf.if`, which reads better and is what a
//! structured source language suggests. It does not work here: Cell has early
//! `return`, and a `return` inside an `scf.if` region is invalid, because the
//! default dialect inside that region is not `func`. `mlir-opt` rejects it
//! with "Dialect `' not found for custom op 'return'", which is an obscure
//! message for a real structural mistake. Unstructured `cf` blocks are what a
//! front end with early exit actually wants, and they mirror the LLVM
//! backend's basic blocks one for one.
//!
//! The pipeline below is MEASURED on this machine, not quoted from
//! documentation. `mlir-opt` and `mlir-translate` are Homebrew LLVM 23.1.0 at
//! `/opt/homebrew/opt/llvm/bin`, which is not on PATH by default:
//!
//!   mlir-opt out.mlir --verify-each                        # parse + verify
//!   mlir-opt out.mlir --convert-scf-to-cf \
//!                     --expand-strided-metadata \
//!                     --finalize-memref-to-llvm \
//!                     --convert-cf-to-llvm \
//!                     --convert-func-to-llvm \
//!                     --convert-arith-to-llvm \
//!                     --reconcile-unrealized-casts -o low.mlir
//!   mlir-translate --mlir-to-llvmir low.mlir -o out.ll
//!   llc -filetype=obj out.ll -o out.o
//!   cc out.o cell_rt.o -o prog                             # prints 42
//!
//! That whole chain was run end to end before this file was written, so the
//! backend targets something known to lower rather than something that merely
//! parses.
//!
//! A NOTE ON THE REFERENCE IMPLEMENTATION. The CELL v2.0 tree emits MLIR too,
//! and its `PARITY.md` claims its semantic stage preserves the ownership
//! analysis. Its own import graph contradicts that: its `mlir.zig` imports only
//! its `hir.zig`, which holds no ownership state, and it emits `cell.alloc_local`
//! and `cell.drop` for every local unconditionally with the kind chosen by a
//! pure type-shape test. Its MLIR verification is three `grep -q` calls,
//! because `mlir-opt` was unavailable in the environment that wrote it.
//!
//! This backend therefore does NOT claim to carry ownership into MLIR. It
//! lowers values. When a `cell` dialect exists that a pass actually consumes,
//! that will be a different and larger claim, and it will need its own
//! evidence.
//!
//! SCOPE, and it is per-OPERATION rather than per-TYPE. This paragraph used
//! to read "Structs, String, `[T]`, `T?`, `Result` and `arc` emit a
//! `cannot lower` diagnostic", which was a blanket claim about types and was
//! measurably false: `examples/hello.cell` declares a struct and prints 42
//! through this backend.
//!
//! Measured 2026-09-08 rather than remembered. ACCEPTED: struct parameters,
//! struct literals and field reads, `owned String` parameters, and, since
//! `a6c41e8`, `exclusive String`/`[T]`/`T?` parameters and whole-value writes
//! through them. Since IR String step (a) (2026-09-17), also the
//! borrowed-view to owning-`String` conversion (a `cell_string_from_str` call
//! hir.lower inserts), owned String places read as themselves, borrowed views
//! of them, and String-valued `if`/`match` (on an `llvm.alloca` slot). The
//! shared HIR cleanup frees checked String owners at supported scope, branch,
//! loop and return exits, plus fresh discarded call results. Complex function
//! fallthrough and tail-reachable block owners retain their existing leak pins.
//! STILL REFUSED with `cannot lower to MLIR`: resource-bearing list literals
//! and `arc` over an aggregate. Scalar list literals and indexing lower
//! through HIR runtime calls. (Assignment through a field path
//! lowers since the `into_field` destination; this line listed it until
//! 2026-09-22.)
//!
//! So the boundary is a list of operations that shrinks, not a property of
//! the types. Probe the emitter rather than trusting this paragraph, and
//! WHEN YOU PROBE, READ THE DIAGNOSTIC, NOT THE EXIT CODE. Writing this
//! comment, a probe of `f(shared b: B) -> Int { return b.n }` came back
//! non-zero and was nearly recorded here as "structs are refused"; the error
//! was borrowck's `cannot move out of 'b.n'`, which fires for every backend
//! and says nothing about this one. Grep for `cannot lower to MLIR`.
//!
//! Refusals still never emit plausible-looking wrong IR: that part held.

const std = @import("std");
const Io = std.Io;
const ast = @import("ast.zig");
const hir = @import("hir.zig");
const abi = @import("abi.zig");
const types = @import("types.zig");
const diag = @import("diag.zig");

pub const EmitError = Io.Writer.Error || std.mem.Allocator.Error;

/// The verified lowering pipeline, exposed so a test and a CLI help text
/// cannot drift from the comment above.
pub const lowering_passes = [_][]const u8{
    "--expand-strided-metadata",
    "--finalize-memref-to-llvm",
    "--convert-cf-to-llvm",
    "--convert-func-to-llvm",
    "--convert-arith-to-llvm",
    "--reconcile-unrealized-casts",
};

/// abi.ResultPayload speaks LLVM IR; MLIR's builtin floats are f32/f64.
fn mlirScalar(llvm_ty: []const u8) []const u8 {
    if (std.mem.eql(u8, llvm_ty, "double")) return "f64";
    if (std.mem.eql(u8, llvm_ty, "float")) return "f32";
    return llvm_ty;
}

const Value = struct {
    text: []const u8,
    ty: []const u8,
    /// When set, `text` is the ADDRESS of an aggregate of this type rather
    /// than the aggregate itself. A borrowed struct arrives as a pointer, the
    /// way the C backend spells `const cell_Buffer *`.
    ptr_to: ?[]const u8 = null,

    const none: Value = .{ .text = "", .ty = "" };

    fn isNone(self: Value) bool {
        return self.text.len == 0;
    }
};

pub fn emitModule(
    allocator: std.mem.Allocator,
    module: *const hir.Module,
    writer: *Io.Writer,
    diagnostics: *diag.Bag,
) EmitError!void {
    var e: Emitter = .{
        .arena = allocator,
        .out = writer,
        .module = module,
        .diagnostics = diagnostics,
    };
    try e.run();
}

/// A loop's jump targets: `brk` is its end block, `cont` its condition,
/// `skip` the block after the after-loop release when a break must pass it.
const LoopTarget = struct { brk: []const u8, cont: []const u8, skip: ?[]const u8 = null };

const Emitter = struct {
    arena: std.mem.Allocator,
    out: *Io.Writer,
    module: *const hir.Module,
    diagnostics: *diag.Bag,

    ssa: u32 = 0,
    indent: usize = 2,
    slots: std.ArrayList([]const u8) = .empty,
    current_fn: []const u8 = "",
    /// Set once the current block has a terminator. MLIR, like LLVM, requires
    /// exactly one per block.
    returned: bool = false,
    block: u32 = 0,
    /// Where a `break` and a `continue` jump, for every loop enclosing the
    /// statement being emitted, innermost last. A jump with HIR depth `n`
    /// takes entry `len - 1 - n`. Empty outside a loop, which the
    /// typechecker already rejects.
    loop_targets: std.ArrayList(LoopTarget) = .empty,
    /// Slot -> true when the slot is an `llvm.alloca` rather than a
    /// `memref.alloca`. A memref cannot hold an `!llvm.struct`: mlir-opt
    /// rejects it outright with "invalid memref element type", so aggregates
    /// use the llvm dialect's own allocation and access ops.
    slot_is_llvm: std.ArrayList(bool) = .empty,
    /// Slot -> pointee type, when the slot holds an ADDRESS. Every binding the
    /// ABI passes BY POINTER, parameters and locals alike, and whatever its
    /// type: an `exclusive` borrow has to write through to the caller's
    /// object, and a `let exclusive e = &mut buf` that stored the object
    /// instead of its address handed every subsequent call a copy.
    ///
    /// The pointee is the OWNERSHIP-AWARE type. For `String` the two disagree:
    /// the bare spelling is the 16-byte borrowed view and an `exclusive
    /// String` points at the 24-byte owning `cell_string_t`, so taking the
    /// bare one would size every write through the borrow at 16 bytes.
    slot_ptr_to: std.ArrayList(?[]const u8) = .empty,
    /// Slot -> the type of a whole value written into the slot's STORAGE:
    /// `!llvm.ptr` for a borrow slot, the binding's ownership-aware type
    /// otherwise. Empty when the binding's type was already refused.
    ///
    /// Recorded where the alloca is written rather than re-derived at each
    /// store. `storeSlot` used to write with the VALUE's type and never
    /// consulted the slot at all, so `let owned s: String = "ab"` emitted a
    /// 16-byte `llvm.store` into a 24-byte alloca and nothing in the module
    /// contradicted anything.
    slot_ty: std.ArrayList([]const u8) = .empty,
    /// The return type the BODY must produce, which for an sret function is
    /// the pointee of the caller's buffer rather than a func result.
    ret_natural: []const u8 = "",
    /// What a direct `return` hands back: `ret_natural`, or the coerced
    /// integer/array spelling `abi.classifyReturn` gives a small aggregate.
    ret_abi: []const u8 = "",
    /// String literals become llvm.mlir.global constants, emitted at module
    /// scope once the bodies that reference them are known.
    strings: std.ArrayList(StringGlobal) = .empty,

    /// Set when a string pattern needed memcmp, so its declaration is emitted.
    uses_memcmp: bool = false,
    /// The sret pointer's name while emitting a function that returns an
    /// aggregate indirectly, or null.
    sret: ?[]const u8 = null,

    const StringGlobal = struct { name: []const u8, bytes: []const u8 };

    fn run(self: *Emitter) EmitError!void {
        try self.out.print("// MLIR generated by the Cell compiler\n", .{});
        try self.out.print("// module: {s}\n", .{self.module.path});
        try self.out.print("// lower with: mlir-opt", .{});
        for (lowering_passes) |p| try self.out.print(" {s}", .{p});
        try self.out.print("\nmodule attributes {{llvm.data_layout = \"{s}\"}} {{\n", .{abi.llvm_data_layout});

        // Validate every DECLARED struct, not only the ones a signature
        // happens to mention.
        //
        // MLIR renders `!llvm.struct` structurally at each use, so an unused
        // struct is otherwise never examined and a module carrying an
        // unrepresentable field would be accepted here while the LLVM backend,
        // which emits type definitions up front, refuses it. Two backends
        // reaching different verdicts on one program is exactly the drift a
        // shared IR is supposed to prevent, so this checks eagerly.
        for (self.module.structs) |st| {
            if (self.structType(st.name) == null) {
                try self.unsupported(.none, try std.fmt.allocPrint(
                    self.arena,
                    "struct '{s}' has a field this backend cannot represent",
                    .{st.name},
                ));
            }
        }

        // Bodyless declarations become private func declarations, which is how
        // an external C ABI symbol is spelled in the func dialect.
        for (self.module.fns) |*f| {
            if (f.body != null) continue;
            if (unsupportedReturnOwnership(f.ret, f.ret_ownership)) |what| {
                try self.unsupported(f.span, what);
                continue;
            }
            const ret = self.returnAbiType(f.ret);
            if (ret == null and f.ret.tag() != .unit) {
                try self.unsupported(f.span, "declared return type");
                continue;
            }
            const sret_decl = abi.classifyReturn(self.module, f.ret) == .indirect;
            try self.out.print("  func.func private @{s}(", .{f.symbol});
            if (sret_decl) {
                // An aggregate too large for registers comes back through a
                // caller-allocated buffer passed as a hidden FIRST parameter.
                // Returning it by value here is not merely inconsistent with
                // the LLVM backend, it is WRONG at a C boundary: measured, a
                // 24-byte struct came back as 21248159473 instead of 21.
                const nat = self.mlirTypeOwned(f.ret, .owned) orelse "!llvm.struct<()>";
                try self.out.print("!llvm.ptr {{llvm.sret = {s}}}", .{nat});
                if (f.param_count != 0) try self.out.writeAll(", ");
            }
            var ok = true;
            for (f.params(), 0..) |p, i| {
                if (i != 0) try self.out.writeAll(", ");
                const t = self.paramType(p.ty, p.ownership) orelse {
                    ok = false;
                    break;
                };
                try self.out.writeAll(t);
                try self.emitParameterExtension(p.ty);
            }
            if (!ok) {
                try self.unsupported(f.span, "declared parameter type");
                try self.out.writeAll(")\n");
                continue;
            }
            try self.out.writeAll(")");
            if (!sret_decl) {
                if (ret) |r| try self.emitSignatureResult(r, f.ret);
            }
            try self.out.writeAll("\n");
        }

        // Bodies into a scratch buffer first, so the string globals they
        // reference are known before anything is printed. Same reason the LLVM
        // backend buffers.
        var body_buf: std.ArrayList(u8) = .empty;
        defer body_buf.deinit(self.arena);
        var body_writer = Io.Writer.Allocating.fromArrayList(self.arena, &body_buf);
        const saved = self.out;
        self.out = &body_writer.writer;
        for (self.module.fns) |*f| {
            if (f.body != null) try self.emitFn(f);
        }
        body_buf = body_writer.toArrayList();
        self.out = saved;

        // memcmp is real libc. `cell_str_eq` is ALSO a real symbol
        // (runtime/cell_rt.c); the comparison stays inline with memcmp.
        if (self.uses_memcmp) {
            try self.out.writeAll("  func.func private @memcmp(!llvm.ptr, !llvm.ptr, i64) -> i32\n");
        }
        for (self.strings.items) |g| {
            try self.out.print("  llvm.mlir.global private constant @{s}(\"", .{g.name});
            for (g.bytes) |b| {
                if (b >= 0x20 and b < 0x7f and b != '"' and b != '\\') {
                    try self.out.writeByte(b);
                } else {
                    try self.out.print("\\{X:0>2}", .{b});
                }
            }
            try self.out.writeAll("\") {addr_space = 0 : i32}\n");
        }

        try self.out.writeAll(body_buf.items);
        try self.out.writeAll("}\n");
    }

    fn extension(ty: hir.Ty) ?[]const u8 {
        return switch (abi.scalarExt(ty)) {
            .none => null,
            .zero => "{llvm.zeroext}",
            .sign => "{llvm.signext}",
        };
    }

    fn emitParameterExtension(self: *Emitter, ty: hir.Ty) EmitError!void {
        if (extension(ty)) |attr| try self.out.print(" {s}", .{attr});
    }

    fn emitSignatureResult(self: *Emitter, spelling: []const u8, ty: hir.Ty) EmitError!void {
        if (extension(ty)) |attr| {
            try self.out.print(" -> ({s} {s})", .{ spelling, attr });
        } else {
            try self.out.print(" -> {s}", .{spelling});
        }
    }

    fn emitFn(self: *Emitter, f: *const hir.Fn) EmitError!void {
        const body = f.body orelse return;
        if (unsupportedReturnOwnership(f.ret, f.ret_ownership)) |what| {
            try self.unsupported(f.span, what);
            return;
        }
        const ret = self.returnAbiType(f.ret);
        if (ret == null and f.ret.tag() != .unit) {
            try self.unsupported(f.span, "return type");
            return;
        }

        self.ssa = 0;
        self.block = 0;
        self.indent = 2;
        self.returned = false;
        self.current_fn = f.name;
        self.slots.clearRetainingCapacity();
        try self.slots.resize(self.arena, f.bindings.len);
        self.slot_is_llvm.clearRetainingCapacity();
        try self.slot_is_llvm.resize(self.arena, f.bindings.len);
        for (self.slot_is_llvm.items) |*v| v.* = false;
        self.slot_ptr_to.clearRetainingCapacity();
        try self.slot_ptr_to.resize(self.arena, f.bindings.len);
        for (self.slot_ptr_to.items) |*v| v.* = null;
        self.slot_ty.clearRetainingCapacity();
        try self.slot_ty.resize(self.arena, f.bindings.len);
        for (self.slot_ty.items) |*v| v.* = "";

        const uses_sret = abi.classifyReturn(self.module, f.ret) == .indirect;
        self.sret = if (uses_sret) "%sret" else null;
        // What a `return` must produce. An sret function writes the OWNING
        // pointee of the caller's buffer, which for a String return is the
        // 24-byte `(ptr, i64, i64)` and not the borrowed view `mlirType`
        // spells; a direct return produces the declared result. Empty for a
        // unit return, where there is no value to compare.
        //
        // HIR carries the declared return ownership. The guard above refuses
        // nonprimitive shared representations before this owning ABI path, so
        // the `.owned` spelling here is deliberate for the remaining modes.
        self.ret_natural = if (uses_sret)
            (self.mlirTypeOwned(f.ret, .owned) orelse "")
        else
            (self.mlirType(f.ret) orelse "");
        self.ret_abi = if (uses_sret) "" else (ret orelse "");
        try self.out.print("  func.func {s}@{s}(", .{ if (f.linkage == .internal) "private " else "", f.symbol });
        if (uses_sret) {
            const nat = self.mlirTypeOwned(f.ret, .owned) orelse "!llvm.struct<()>";
            try self.out.print("%sret: !llvm.ptr {{llvm.sret = {s}}}", .{nat});
            if (f.param_count != 0) try self.out.writeAll(", ");
        }
        for (f.params(), 0..) |p, i| {
            if (i != 0) try self.out.writeAll(", ");
            const t = self.paramType(p.ty, p.ownership) orelse {
                try self.unsupported(f.span, "parameter type");
                return;
            };
            try self.out.print("%arg{d}: {s}", .{ i, t });
            try self.emitParameterExtension(p.ty);
        }
        try self.out.writeAll(")");
        if (!uses_sret) {
            if (ret) |r| try self.emitSignatureResult(r, f.ret);
        }
        if (f.linkage == .internal) try self.out.writeAll(" attributes {llvm.linkage = #llvm.linkage<internal>}");
        try self.out.writeAll(" {\n");
        self.indent = 4;

        for (f.bindings, 0..) |b, i| {
            // A BORROW, whatever binds it. The `i < f.param_count` this once
            // carried made the claim about parameters and applied it to every
            // binding, and a `let exclusive e = &mut buf` local therefore got
            // a struct-shaped slot, was initialized with a LOADED COPY of
            // `buf`, and handed that copy's address to every call. The write
            // then landed in the copy: 37 where the C backend, which spells
            // the same binding `cell_Buffer *e = &buf`, printed 38. Nothing
            // refused and nothing crashed. `examples/nll_dead_borrow.cell` has
            // used this shape since 41abc3b and could not catch it, because
            // its `grow` has an empty body and writes nothing.
            //
            // THE `b.ty.tag() == .struct_type` GATE THAT USED TO OPEN THIS IS
            // GONE, and it was a rule written TYPE-FIRST where the ABI's own
            // rule is MODE-FIRST. `codegen.applyOwnership` makes EVERY
            // non-primitive `exclusive` parameter a pointer, `String`, `[T]`
            // and `T?` included, so asking about structs answered for one
            // aggregate and asserted the answer for all of them: the other
            // three passed by value here while the C they must link against
            // passed `cell_string_t *`, `cell_slice_t *` and
            // `cell_opt_i64_t *`. The question belongs entirely to
            // `abi.classifyParam`, which is the module that mirrors
            // `applyOwnership`, so an aggregate nobody enumerated gets the
            // ABI's answer rather than this file's guess.
            const nat = self.mlirTypeOwned(b.ty, b.ownership) orelse {
                // A binding this backend cannot type is reported once, here,
                // rather than at each use.
                try self.unsupported(f.span, "type of a local binding");
                self.slots.items[i] = "%unsupported";
                continue;
            };
            const is_ref = self.borrowsByPointer(b.ty, b.ownership);
            const t = if (is_ref) "!llvm.ptr" else nat;
            const name = try self.nextSsa();
            self.slots.items[i] = name;
            // What the slot's STORAGE holds: the lender's address for a
            // borrow, the object otherwise. Recorded beside the alloca so the
            // store side cannot drift from the allocation side.
            self.slot_ty.items[i] = if (is_ref) "!llvm.ptr" else t;
            if (is_ref) {
                // Keep the LENDER's ADDRESS: an `exclusive` borrow must write
                // through to the borrowed object, and copying would drop every
                // mutation. For a parameter the address arrives in `%argN`;
                // for a local `emitLet` stores the address of the place the
                // initializer names.
                self.slot_is_llvm.items[i] = true;
                // The pointee is `nat`, the OWNERSHIP-AWARE type, not
                // `mlirType(b.ty)`: the two disagree for `String`, where the
                // bare spelling is the 16-byte borrowed view and an
                // `exclusive String` points at the 24-byte owning value. The
                // bare one would size every write through the borrow at 16
                // bytes and never copy `cap`.
                self.slot_ptr_to.items[i] = nat;
                const one = try self.nextSsa();
                try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
                try self.line("{s} = llvm.alloca {s} x !llvm.ptr : (i64) -> !llvm.ptr", .{ name, one });
            } else if (isAggregate(b.ty)) {
                // A memref cannot hold an !llvm.struct, so aggregates get an
                // llvm.alloca. Measured: mlir-opt rejects
                // memref<!llvm.struct<...>> with "invalid memref element type".
                self.slot_is_llvm.items[i] = true;
                const one = try self.nextSsa();
                try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
                try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ name, one, t });
            } else {
                try self.line("{s} = memref.alloca() : memref<{s}>", .{ name, t });
            }
        }
        // The parameter prologue goes through the guard here, unlike its
        // counterpart in `llvmemit.zig`. Since 2026-09-17 this backend places
        // parameters by `abi.classifyParam` too, so a coerced or indirect
        // `%argN` is first read back into its NATURAL type (`paramPlacement`
        // below) and only that natural value reaches the guard, where the
        // comparison is free. If it ever fails, `paramType` and the binding
        // loop have disagreed about one parameter, which is a defect worth a
        // diagnostic rather than a silent store.
        for (f.params(), 0..) |p, i| {
            const t = self.paramType(p.ty, p.ownership) orelse continue;
            switch (self.paramPlacement(p.ty, p.ownership).?) {
                .natural, .borrow_ptr => {},
                .copy_ptr => |nat| {
                    // The caller's copy arrives by address; take our own.
                    const copied = try self.nextSsa();
                    try self.line("{s} = llvm.load %arg{d} : !llvm.ptr -> {s}", .{ copied, i, nat });
                    try self.storeSlot(f.span, @intCast(i), .{ .text = copied, .ty = nat }, "a parameter's incoming value");
                    continue;
                },
                .coerced => |c| {
                    // Registers carry the coerced words; read the struct back
                    // out of a slot sized by the (never smaller) coerced type.
                    const one = try self.nextSsa();
                    try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
                    const tmp = try self.nextSsa();
                    try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ tmp, one, c.abi });
                    try self.line("llvm.store %arg{d}, {s} : {s}, !llvm.ptr", .{ i, tmp, c.abi });
                    const back = try self.nextSsa();
                    try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ back, tmp, c.natural });
                    try self.storeSlot(f.span, @intCast(i), .{ .text = back, .ty = c.natural }, "a parameter's incoming value");
                    continue;
                },
            }
            try self.storeSlot(
                f.span,
                @intCast(i),
                .{ .text = try std.fmt.allocPrint(self.arena, "%arg{d}", .{i}), .ty = t },
                "a parameter's incoming value",
            );
        }

        for (body) |stmt| try self.emitStmt(&stmt);

        // func.func requires a terminator on every block.
        if (!self.returned) {
            if (uses_sret) {
                try self.line("return", .{});
            } else if (ret) |r| {
                const zero = try self.nextSsa();
                if (std.mem.startsWith(u8, r, "!llvm.")) {
                    try self.line("{s} = llvm.mlir.zero : {s}", .{ zero, r });
                } else {
                    try self.line("{s} = arith.constant 0 : {s}", .{ zero, r });
                }
                try self.line("return {s} : {s}", .{ zero, r });
            } else {
                try self.line("return", .{});
            }
        }

        self.indent = 2;
        try self.out.writeAll("  }\n");
    }

    /// THE GUARD. A computed value may be placed only where a value of its own
    /// rendered type is expected; anything else is refused at the span.
    ///
    /// The same predicate, for the same reason, as `llvmemit.fits`, and it is
    /// in both files in one change on purpose. `str` and `String` are two
    /// runtime types, a borrowed 16-byte `(ptr, i64)` view and an owning
    /// 24-byte `(ptr, i64, i64)` value, and converting the first into the
    /// second is a call to `cell_string_from_str` that copies the characters.
    /// hir.lower inserts that call wherever a destination declares one, so a
    /// mismatch reaching this guard is a position the funnel did not convert,
    /// and both backends must refuse it on the SAME programs:
    /// `tools/check.sh`'s agreement stage exists because two backends
    /// splitting accept-versus-refuse on one program is worse than a shared
    /// limitation.
    ///
    /// One predicate rather than a check per construct. Six positional checks
    /// would close six holes and leave the seventh open, which is the reasoning
    /// failure `AGENTS.md` records sixteen times: enumerate some forms of a
    /// construct, assert the property of all of them.
    fn fits(
        self: *Emitter,
        span: hir.Span,
        val_ty: []const u8,
        dest_ty: []const u8,
        what: []const u8,
    ) EmitError!bool {
        if (std.mem.eql(u8, val_ty, dest_ty)) return true;
        // Appended only for the pairing it is true of, as in `llvmemit.fits`.
        const string_pair = std.mem.eql(u8, val_ty, "!llvm.struct<(ptr, i64)>") and
            std.mem.eql(u8, dest_ty, "!llvm.struct<(ptr, i64, i64)>");
        const why: []const u8 = if (string_pair)
            " (hir.lower inserted no conversion here: a borrowed view becomes an owning" ++
                " value only through the cell_string_from_str call it inserts at a declared destination)"
        else
            "";
        try self.unsupported(span, try std.fmt.allocPrint(
            self.arena,
            "a value of type {s} where {s} is expected, in {s}{s}",
            .{ val_ty, dest_ty, what, why },
        ));
        return false;
    }

    /// Store `value` into slot `i`, using whichever dialect owns that slot.
    ///
    /// The DESTINATION type comes from `slot_ty` now, not from the caller. It
    /// used to be the caller's, which meant the store simply asserted whatever
    /// the value happened to be and no store in this file could ever disagree
    /// with its own slot. Every write of a language-level value into a binding
    /// goes through here, so the guard is not something a new position can
    /// forget to call.
    fn storeSlot(self: *Emitter, span: hir.Span, i: u32, val: Value, what: []const u8) EmitError!void {
        if (i >= self.slot_ty.items.len) return;
        const ty = self.slot_ty.items[i];
        // Empty means the BINDING was already refused, in `emitFn`. A second
        // diagnostic at every write to it would bury the first.
        if (ty.len == 0) return;
        if (!try self.fits(span, val.ty, ty, what)) return;
        if (i < self.slot_is_llvm.items.len and self.slot_is_llvm.items[i]) {
            try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ val.text, self.slots.items[i], ty });
        } else {
            try self.line("memref.store {s}, {s}[] : memref<{s}>", .{ val.text, self.slots.items[i], ty });
        }
    }

    fn loadSlot(self: *Emitter, i: u32, ty: []const u8) EmitError![]const u8 {
        const out = try self.nextSsa();
        if (i < self.slot_is_llvm.items.len and self.slot_is_llvm.items[i]) {
            try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ out, self.slots.items[i], ty });
        } else {
            try self.line("{s} = memref.load {s}[] : memref<{s}>", .{ out, self.slots.items[i], ty });
        }
        return out;
    }

    fn emitStmt(self: *Emitter, stmt: *const hir.Stmt) EmitError!void {
        switch (stmt.kind) {
            .let => |l| try self.emitLet(l.slot, l.value),
            .assign => |a| try self.emitAssign(stmt, a.place, &a.value),
            .expr => |e| _ = try self.emitExpr(&e),
            .while_loop => |w| {
                const cond_b = self.nextBlock();
                const body_b = self.nextBlock();
                const end_b = self.nextBlock();
                const skip_b: ?[]const u8 = if (hir.loopHasSkipBreak(w.body, 0)) self.nextBlock() else null;

                try self.line("cf.br {s}", .{cond_b});
                try self.block_label(cond_b);
                const cond = try self.emitExpr(&w.cond);
                if (cond.isNone()) return;
                try self.line("cf.cond_br {s}, {s}, {s}", .{ cond.text, body_b, end_b });

                try self.block_label(body_b);
                try self.loop_targets.append(self.arena, .{ .brk = end_b, .cont = cond_b, .skip = skip_b });
                for (w.body) |s2| try self.emitStmt(&s2);
                _ = self.loop_targets.pop();
                if (!self.returned) try self.line("cf.br {s}", .{cond_b});

                try self.block_label(end_b);
                for (w.after) |s2| try self.emitStmt(&s2);
                if (skip_b) |skip| {
                    if (!self.returned) try self.line("cf.br {s}", .{skip});
                    try self.block_label(skip);
                }
            },
            .brk => |j| {
                const target = self.loopTarget(j.depth) orelse return;
                const label = if (j.skip) target.skip orelse target.brk else target.brk;
                try self.line("cf.br {s}", .{label});
                self.returned = true;
            },
            .cont => |depth| {
                const target = self.loopTarget(depth) orelse return;
                try self.line("cf.br {s}", .{target.cont});
                self.returned = true;
            },
            .ret => |maybe| {
                if (maybe) |e| {
                    const val = try self.emitExpr(&e);
                    if (val.isNone()) {
                        try self.line("return", .{});
                    } else if (!try self.fits(e.span, val.ty, self.ret_natural, "a return value")) {
                        // ONE check for both return conventions, asked before
                        // the branch rather than inside it. The sret arm is
                        // where `return "ab"` from a `-> String` wrote a
                        // 16-byte borrowed view into the caller's 24-byte
                        // owning buffer, and it had no comparison at all: it
                        // stored with `val.ty`, so the store agreed with
                        // whatever it was given.
                        //
                        // A terminator is still written. A diagnostic should
                        // not also leave a block without one, even in a module
                        // nobody will lower.
                        try self.line("return", .{});
                    } else if (self.sret) |dest| {
                        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ val.text, dest, self.ret_natural });
                        try self.line("return", .{});
                    } else if (!std.mem.eql(u8, self.ret_abi, self.ret_natural)) {
                        // A coerced return: reinterpret through memory, the
                        // way clang and llvmemit.zig do. The coerced type is
                        // never smaller than the struct, so it sizes the slot.
                        const one = try self.nextSsa();
                        try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
                        const slot = try self.nextSsa();
                        try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ slot, one, self.ret_abi });
                        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ val.text, slot, self.ret_natural });
                        const out = try self.nextSsa();
                        try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ out, slot, self.ret_abi });
                        try self.line("return {s} : {s}", .{ out, self.ret_abi });
                    } else {
                        try self.line("return {s} : {s}", .{ val.text, self.ret_natural });
                    }
                } else {
                    try self.line("return", .{});
                }
                self.returned = true;
            },
        }
    }

    /// Where a write to a slot LANDS.
    ///
    /// A TOTAL verdict, deliberately, and the shape matters more than the
    /// three cases. The predicate this replaces was "does the place have a
    /// field path", an enumeration of the one form that was known to be
    /// unlowerable, and everything it did not enumerate fell through to a
    /// plain store into the slot. A borrowed slot holds the lender's ADDRESS,
    /// so that store overwrote the pointer instead of the object and the
    /// caller never saw the write. `AGENTS.md` records seven instances of
    /// exactly that reasoning failure in this repository: a derivation that
    /// enumerated some forms of a construct and asserted a property of all of
    /// them. So the undecidable case here is `refuse`, not `into_slot`, and a
    /// shape nobody anticipated fails closed with a `cannot lower` diagnostic
    /// rather than silently writing somewhere plausible.
    const AssignDest = union(enum) {
        /// Write the value into the slot itself. An owned or `copy` binding,
        /// or a borrowed PRIMITIVE, which `cell_rt.h` section 1 passes by
        /// value in every ownership mode and which the C backend also writes
        /// locally, so the two backends agree.
        into_slot,
        /// Write through the ADDRESS the slot holds, to the lender's object.
        /// Carries the pointee type; the value must match it exactly.
        through_slot: []const u8,
        /// Write one FIELD of the aggregate the slot holds (or, for a
        /// borrow, points at), walked with `llvm.getelementptr` the way
        /// `llvmemit.placeAddress` walks it. Carries the root struct type
        /// and the selected field's ownership-aware type.
        into_field: struct { root: []const u8, field: []const u8 },
        /// This backend cannot say where the write would land. Refuse at the
        /// span. Carries the text for the diagnostic.
        refuse: []const u8,
    };

    fn assignDest(self: *Emitter, place: hir.Place) AssignDest {
        if (place.slot >= self.slots.items.len) {
            return .{ .refuse = "assignment to a binding with no slot" };
        }
        if (place.path.len != 0) {
            // The root must have an ADDRESS: a borrow's slot holds one, and an
            // aggregate local lives in an llvm.alloca. A memref slot holds a
            // scalar, which has no fields, so anything else fails closed.
            const root = if (place.slot < self.slot_ptr_to.items.len and self.slot_ptr_to.items[place.slot] != null)
                self.slot_ptr_to.items[place.slot].?
            else if (place.slot < self.slot_is_llvm.items.len and self.slot_is_llvm.items[place.slot])
                self.slot_ty.items[place.slot]
            else
                return .{ .refuse = "assignment through a field path of a slot with no address" };
            if (root.len == 0) return .{ .refuse = "assignment through a field path of a refused binding" };
            for (place.path) |sel| {
                if (self.structType(sel.struct_name) == null) {
                    return .{ .refuse = "assignment through a field path of an unlowered struct" };
                }
            }
            const last = place.path[place.path.len - 1];
            const field = self.mlirTypeOwned(last.ty, last.ownership) orelse
                return .{ .refuse = "assignment to a field of an unlowered type" };
            return .{ .into_field = .{ .root = root, .field = field } };
        }
        if (self.slot_ptr_to.items[place.slot]) |pointee| return .{ .through_slot = pointee };
        // THE `exclusive String`/`[T]`/`T?` REFUSAL THAT SAT HERE IS GONE, and
        // it was never a limitation of the write. It was a limitation of the
        // PARAMETER: those three passed by value, so the slot held a copy the
        // lender could not see, and storing into it would have been a silent
        // lost write. They arrive by pointer now, exactly as the C backend
        // passes them, so they take the `through_slot` arm above with every
        // other borrow and nothing here has to know their names. That is the
        // point of asking the mode rather than the type: an aggregate nobody
        // listed is handled by the branch above rather than by a list.
        return .into_slot;
    }

    fn emitAssign(
        self: *Emitter,
        stmt: *const hir.Stmt,
        place: hir.Place,
        value: *const hir.Expr,
    ) EmitError!void {
        // Classify BEFORE emitting the value: a refusal that first emits the
        // right-hand side leaves dead ops in a module nobody will lower.
        const dest = self.assignDest(place);
        if (dest == .refuse) {
            try self.unsupported(stmt.span, dest.refuse);
            return;
        }

        const val = try self.emitExpr(value);
        if (val.isNone()) return;

        switch (dest) {
            .into_slot => try self.storeSlot(value.span, place.slot, val, "an assignment"),
            .through_slot => |pointee| {
                // The same predicate the slot write uses, rather than the one
                // hand-written comparison this arm alone used to carry.
                if (!try self.fits(value.span, val.ty, pointee, "a write through a borrow")) return;
                // The slot holds the lender's address, so LOAD it and store
                // through that. Storing into the slot would overwrite the
                // pointer, which is what `reset(exclusive b) { b = Buffer {
                // len: 42 } }` did: the C backend printed 42 and this one
                // printed 37, with no diagnostic from either.
                const addr = try self.loadSlot(place.slot, "!llvm.ptr");
                try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ val.text, addr, val.ty });
            },
            .into_field => |f| {
                if (!try self.fits(value.span, val.ty, f.field, "a field write")) return;
                var addr = if (self.slot_ptr_to.items[place.slot] != null)
                    try self.loadSlot(place.slot, "!llvm.ptr")
                else
                    self.slots.items[place.slot];
                for (place.path) |sel| {
                    const st = self.structType(sel.struct_name).?; // checked in assignDest
                    const next = try self.nextSsa();
                    try self.line(
                        "{s} = llvm.getelementptr inbounds {s}[0, {d}] : (!llvm.ptr) -> !llvm.ptr, {s}",
                        .{ next, addr, sel.index, st },
                    );
                    addr = next;
                }
                try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ val.text, addr, val.ty });
            },
            .refuse => unreachable, // handled above
        }
    }

    fn emitLet(self: *Emitter, slot: u32, value: ?hir.Expr) EmitError!void {
        const v = value orelse return;

        // A `let shared`/`let exclusive` of a struct binds an ADDRESS, the way
        // the C backend emits `cell_Buffer *e = &buf;`. Storing the loaded
        // struct here made the binding a COPY, and every call that then passed
        // `e` handed the callee that copy: a write through the borrow was lost
        // with no diagnostic.
        if (slot < self.slot_ptr_to.items.len and self.slot_ptr_to.items[slot] != null) {
            const addr = (try self.borrowAddress(&v)) orelse return;
            try self.storeSlot(
                v.span,
                slot,
                .{ .text = addr, .ty = "!llvm.ptr" },
                "a borrow binding",
            );
            return;
        }

        var val = try self.emitExpr(&v);
        if (val.isNone()) return;
        // A borrow bound where a VALUE belongs: `let copy c = s`. Storing
        // `val.text` would put the address in a struct-shaped slot and every
        // later read of `c` would see pointer bits. Load through it instead,
        // which is what this backend did before borrows in locals started
        // holding addresses, and what llvmemit.zig still emits.
        if (val.ptr_to) |pointee| val = try self.derefValue(val, pointee);
        try self.storeSlot(v.span, slot, val, "a binding's initializer");
    }

    /// Read the object a borrow points AT, as a value.
    ///
    /// The inverse of `borrowAddress`, and it exists because a borrow is a
    /// legal source for a value: `read(copy s)` where `s` is a borrow is what
    /// the C backend spells `cell_read(*s)`. Handing over `v.text` unloaded
    /// would put an ADDRESS where an aggregate belongs, in a slot or an
    /// operand typed for the aggregate, and mlir-opt accepts that happily
    /// because both are pointer sized. That is the same defect this file was
    /// opened to fix, one level over.
    fn derefValue(self: *Emitter, v: Value, pointee: []const u8) EmitError!Value {
        const loaded = try self.nextSsa();
        try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ loaded, v.text, pointee });
        return .{ .text = loaded, .ty = pointee };
    }

    /// The address a borrow initializer names, or null having already refused.
    ///
    /// Total by construction, and it does NOT reuse `emitArg`'s pointer path
    /// on purpose. That one spills a temporary to a fresh `llvm.alloca` and
    /// hands over its address, which is correct for a call argument, where
    /// nothing outlives the call and can observe a write back. It is exactly
    /// wrong for a binding: `let exclusive e = make()` would bind a copy that
    /// the initializer's own value cannot see written, which is the defect
    /// this function exists to remove. So a temporary is REFUSED here.
    fn borrowAddress(self: *Emitter, e: *const hir.Expr) EmitError!?[]const u8 {
        // A place with a slot of its own: its slot IS the object's address.
        // `placeSlot` unwraps the `.unary` borrow spellings, so `&mut buf`,
        // `&var buf`, `&exclusive buf` and `&buf` reach the same answer as the
        // bare `buf` that `hir.lower` produces for the keyword form.
        if (self.placeSlot(e)) |s| return self.slots.items[s];

        const v = try self.emitExpr(e);
        if (v.isNone()) return null;
        // Already an address: re-borrowing a borrow, `let exclusive f = e`.
        if (v.ptr_to != null) return v.text;

        try self.unsupported(e.span, "a borrow of a value that has no address");
        return null;
    }

    fn emitExpr(self: *Emitter, e: *const hir.Expr) EmitError!Value {
        switch (e.kind) {
            .int_const => |v| {
                const t = self.mlirType(e.ty) orelse "i64";
                const s = try self.nextSsa();
                try self.line("{s} = arith.constant {d} : {s}", .{ s, v, t });
                return .{ .text = s, .ty = t };
            },
            .bool_const => |v| {
                const s = try self.nextSsa();
                try self.line("{s} = arith.constant {d} : i1", .{ s, @intFromBool(v) });
                return .{ .text = s, .ty = "i1" };
            },
            .float_const => |v| {
                const t = self.mlirType(e.ty) orelse "f64";
                const s = try self.nextSsa();
                if (hir.decimalFloat(self.arena, v)) |text| {
                    try self.line("{s} = arith.constant {s} : {s}", .{ s, text, t });
                } else if (std.mem.eql(u8, t, "f32")) {
                    // MLIR wants the bits at the constant's own width.
                    try self.line("{s} = arith.constant 0x{X:0>8} : f32", .{ s, @as(u32, @bitCast(@as(f32, @floatCast(v)))) });
                } else {
                    try self.line("{s} = arith.constant 0x{X:0>16} : {s}", .{ s, @as(u64, @bitCast(v)), t });
                }
                return .{ .text = s, .ty = t };
            },
            .enum_const => |ec| {
                const s = try self.nextSsa();
                try self.line("{s} = arith.constant {d} : i32", .{ s, ec.value });
                return .{ .text = s, .ty = "i32" };
            },
            .string_const => |bytes| {
                // A literal is a borrowed view: a pointer to static bytes plus
                // a length, which is cell_str_t. Built here rather than by
                // calling cell_str_from_parts, which is `static inline` and
                // has no symbol.
                const g = try self.internString(bytes);
                const p = try self.nextSsa();
                try self.line("{s} = llvm.mlir.addressof @{s} : !llvm.ptr", .{ p, g });
                const n = try self.nextSsa();
                try self.line("{s} = llvm.mlir.constant({d} : i64) : i64", .{ n, bytes.len });
                const u = try self.nextSsa();
                try self.line("{s} = llvm.mlir.undef : !llvm.struct<(ptr, i64)>", .{u});
                const v0 = try self.nextSsa();
                try self.line("{s} = llvm.insertvalue {s}, {s}[0] : !llvm.struct<(ptr, i64)>", .{ v0, p, u });
                const v1 = try self.nextSsa();
                try self.line("{s} = llvm.insertvalue {s}, {s}[1] : !llvm.struct<(ptr, i64)>", .{ v1, n, v0 });
                return .{ .text = v1, .ty = "!llvm.struct<(ptr, i64)>" };
            },
            .unresolved_ref => |name| {
                try self.unsupported(e.span, try std.fmt.allocPrint(
                    self.arena,
                    "unresolved identifier '{s}'",
                    .{name},
                ));
                return Value.none;
            },
            .ref => |slot| {
                if (slot < self.slot_ptr_to.items.len) {
                    if (self.slot_ptr_to.items[slot]) |pointee| {
                        const addr = try self.loadSlot(slot, "!llvm.ptr");
                        return .{ .text = addr, .ty = "!llvm.ptr", .ptr_to = pointee };
                    }
                }
                // THE SLOT'S REAL TYPE, the twin of the correction at
                // `llvmemit.zig`'s `.ref` arm. `mlirType(.string)` is the
                // borrowed view whatever the slot holds, so an owning
                // `(ptr, i64, i64)` binding used to be read 16 bytes wide and
                // `peek(shared s)` worked only as a layout-prefix read. A read
                // yields what the slot holds now, and a view is a
                // `string_view` node that hir.lower inserts.
                //
                // Empty means the binding was already refused in `emitFn`.
                const t = if (slot < self.slot_ty.items.len) self.slot_ty.items[slot] else "";
                if (t.len == 0) return Value.none;
                return .{ .text = try self.loadSlot(slot, t), .ty = t };
            },
            .binary => |b| return self.emitBinary(e, b.op, b.left, b.right),
            .unary => |u| return self.emitUnary(u.op, u.operand),
            .call => |c| {
                if (unsupportedReturnOwnership(e.ty, c.ret_ownership)) |what| {
                    try self.unsupported(e.span, what);
                    return Value.none;
                }
                for (c.before) |*capture| try self.emitStmt(capture);
                const result = try self.emitCall(e, c.symbol, c.args);
                for (c.after) |*release| try self.emitStmt(release);
                return result;
            },
            .block => |b| {
                for (b.stmts) |s| try self.emitStmt(&s);
                if (b.tail) |t| return self.emitExpr(t);
                return Value.none;
            },
            .if_expr => |ie| return self.emitIf(e, ie.cond, ie.then_body, ie.else_body),
            .match_expr => |me| return self.emitMatch(e, me.scrutinee, me.arms),
            .result_ctor => |rc| return self.emitResultCtor(e, rc.is_ok, rc.operand),
            .option_ctor => |oc| return self.emitOptionCtor(e, oc.is_some, oc.operand),
            .string_view => |operand| return self.emitStringView(e, operand),
            .struct_lit => |sl| {
                const t = self.structType(sl.name) orelse {
                    try self.unsupported(e.span, "struct literal for an unrepresentable type");
                    return Value.none;
                };
                // llvm.mlir.undef then one insertvalue per field, which is the
                // same shape the LLVM backend emits.
                const decl = self.module.findStruct(sl.name) orelse {
                    try self.unsupported(e.span, "struct literal for an undeclared type");
                    return Value.none;
                };
                var acc = try self.nextSsa();
                try self.line("{s} = llvm.mlir.undef : {s}", .{ acc, t });
                for (sl.fields, 0..) |fe, i| {
                    const v = try self.emitExpr(&fe);
                    if (v.isNone()) return Value.none;
                    // A FIELD IS A DESTINATION TOO. The insertvalue names only
                    // the STRUCT's type, so the operand's own type was never
                    // stated and never checked: `B { name: "ab" }` for
                    // `owned name: String` inserted a 16-byte borrowed view
                    // where `structType` above renders 24 owning bytes.
                    if (i >= decl.fields.len) {
                        try self.unsupported(fe.span, "more initializers than the struct declares fields");
                        return Value.none;
                    }
                    const field = decl.fields[i];
                    const want = self.mlirTypeOwned(field.ty, field.ownership) orelse {
                        try self.unsupported(fe.span, "struct field type");
                        return Value.none;
                    };
                    if (!try self.fits(fe.span, v.ty, want, "a struct literal field")) return Value.none;
                    const next = try self.nextSsa();
                    try self.line("{s} = llvm.insertvalue {s}, {s}[{d}] : {s}", .{ next, v.text, acc, i, t });
                    acc = next;
                }
                return .{ .text = acc, .ty = t };
            },
            .field => |fe| {
                const base = try self.emitExpr(fe.base);
                if (base.isNone()) return base;
                // The field's DECLARED ownership decides its width, as
                // `structType` renders it. `sel.ty` alone read an `owned`
                // String field as the 16-byte view.
                const t = self.mlirTypeOwned(fe.sel.ty, fe.sel.ownership) orelse {
                    try self.unsupported(e.span, "field type");
                    return Value.none;
                };
                if (base.ptr_to) |pointee| {
                    // Reading a field of a BORROWED aggregate goes through its
                    // address, the way the C backend writes `b->len`.
                    const gep = try self.nextSsa();
                    try self.line(
                        "{s} = llvm.getelementptr {s}[0, {d}] : (!llvm.ptr) -> !llvm.ptr, {s}",
                        .{ gep, base.text, fe.sel.index, pointee },
                    );
                    const loaded = try self.nextSsa();
                    try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ loaded, gep, t });
                    return .{ .text = loaded, .ty = t };
                }
                const out = try self.nextSsa();
                try self.line("{s} = llvm.extractvalue {s}[{d}] : {s}", .{ out, base.text, fe.sel.index, base.ty });
                return .{ .text = out, .ty = t };
            },
            .list_lit => |elems| {
                if (elems.len != 0) {
                    try self.unsupported(e.span, "a non-empty list literal is not lowered to MLIR yet");
                    return Value.none;
                }
                // cell_slice_empty() is `static inline` and has no symbol, so
                // the empty header is materialized here: null, 0, 0.
                const t = "!llvm.struct<(ptr, i64, i64)>";
                const nul = try self.nextSsa();
                try self.line("{s} = llvm.mlir.zero : !llvm.ptr", .{nul});
                const zero = try self.nextSsa();
                try self.line("{s} = llvm.mlir.constant(0 : i64) : i64", .{zero});
                const u = try self.nextSsa();
                try self.line("{s} = llvm.mlir.undef : {s}", .{ u, t });
                const v0 = try self.nextSsa();
                try self.line("{s} = llvm.insertvalue {s}, {s}[0] : {s}", .{ v0, nul, u, t });
                const v1 = try self.nextSsa();
                try self.line("{s} = llvm.insertvalue {s}, {s}[1] : {s}", .{ v1, zero, v0, t });
                const v2 = try self.nextSsa();
                try self.line("{s} = llvm.insertvalue {s}, {s}[2] : {s}", .{ v2, zero, v1, t });
                return .{ .text = v2, .ty = t };
            },
        }
    }

    fn emitBinary(
        self: *Emitter,
        e: *const hir.Expr,
        op: ast.BinaryOp,
        left_e: *const hir.Expr,
        right_e: *const hir.Expr,
    ) EmitError!Value {
        // arith has no short-circuit form, so `and`/`or` become an scf.if that
        // evaluates the right operand only on the branch that needs it.
        if (op == .and_op or op == .or_op) return self.emitShortCircuit(op, left_e, right_e);

        const left = try self.emitExpr(left_e);
        if (left.isNone()) return left;
        const right = try self.emitExpr(right_e);
        if (right.isNone()) return right;
        if (op == .shl or op == .shr) return self.emitCheckedShift(op, left_e, right_e, left, right);
        if (hir.checkedArithmetic(op, left_e, right_e)) |runtime| return self.emitCheckedInteger(runtime, left_e.ty, right_e.span, left, right);

        const float = isFloat(left.ty);
        const unsigned = left_e.ty.isUnsigned();

        const s = try self.nextSsa();
        switch (op) {
            .add, .sub, .mul, .div, .rem, .bit_and, .bit_or, .bit_xor => {
                const mnemonic: []const u8 = switch (op) {
                    .add => if (float) "arith.addf" else "arith.addi",
                    .sub => if (float) "arith.subf" else "arith.subi",
                    .mul => if (float) "arith.mulf" else "arith.muli",
                    .div => if (float) "arith.divf" else if (unsigned) "arith.divui" else "arith.divsi",
                    .rem => if (unsigned) "arith.remui" else "arith.remsi",
                    .bit_and => "arith.andi",
                    .bit_or => "arith.ori",
                    .bit_xor => "arith.xori",
                    else => unreachable,
                };
                try self.line("{s} = {s} {s}, {s} : {s}", .{ s, mnemonic, left.text, right.text, left.ty });
                return .{ .text = s, .ty = self.mlirType(e.ty) orelse left.ty };
            },
            .eq, .ne, .lt, .le, .gt, .ge => {
                if (float) {
                    // A NaN operand compares false, except under `!=`: NaN is
                    // unequal to everything, so that one is unordered.
                    const pred: []const u8 = switch (op) {
                        .eq => "oeq",
                        .ne => "une",
                        .lt => "olt",
                        .le => "ole",
                        .gt => "ogt",
                        .ge => "oge",
                        else => unreachable,
                    };
                    try self.line("{s} = arith.cmpf {s}, {s}, {s} : {s}", .{ s, pred, left.text, right.text, left.ty });
                } else {
                    const pred: []const u8 = switch (op) {
                        .eq => "eq",
                        .ne => "ne",
                        .lt => if (unsigned) "ult" else "slt",
                        .le => if (unsigned) "ule" else "sle",
                        .gt => if (unsigned) "ugt" else "sgt",
                        .ge => if (unsigned) "uge" else "sge",
                        else => unreachable,
                    };
                    try self.line("{s} = arith.cmpi {s}, {s}, {s} : {s}", .{ s, pred, left.text, right.text, left.ty });
                }
                return .{ .text = s, .ty = "i1" };
            },
            .and_op, .or_op, .shl, .shr => unreachable,
        }
    }

    fn widenShiftInteger(self: *Emitter, value: Value, signed: bool) EmitError![]const u8 {
        if (std.mem.eql(u8, value.ty, "i64")) return value.text;
        const wide = try self.nextSsa();
        try self.line("{s} = {s} {s} : {s} to i64", .{ wide, if (signed) "arith.extsi" else "arith.extui", value.text, value.ty });
        return wide;
    }

    fn emitCheckedShift(self: *Emitter, op: ast.BinaryOp, left_e: *const hir.Expr, right_e: *const hir.Expr, left: Value, right: Value) EmitError!Value {
        const width = hir.integerBitWidth(left_e.ty) orelse {
            try self.unsupported(left_e.span, "noninteger shift operand");
            return Value.none;
        };
        if (hir.integerBitWidth(right_e.ty) == null) {
            try self.unsupported(right_e.span, "noninteger shift count");
            return Value.none;
        }
        const bits = try self.widenShiftInteger(left, false);
        const count = try self.widenShiftInteger(right, !right_e.ty.isUnsigned());
        const width_value = try self.nextSsa();
        try self.line("{s} = arith.constant {d} : i32", .{ width_value, width });
        const shifted = try self.nextSsa();
        if (op == .shl) {
            try self.line("{s} = func.call @cell_bits_shl({s}, {s}, {s}) : (i64, i64, i32) -> i64", .{ shifted, bits, count, width_value });
        } else {
            const signed = try self.nextSsa();
            try self.line("{s} = arith.constant {d} : i1", .{ signed, @intFromBool(!left_e.ty.isUnsigned()) });
            try self.line("{s} = func.call @cell_bits_shr({s}, {s}, {s}, {s})" ++ runtime_flag_signature, .{ shifted, bits, count, width_value, signed });
        }
        if (width == 64) return .{ .text = shifted, .ty = left.ty };
        const narrowed = try self.nextSsa();
        try self.line("{s} = arith.trunci {s} : i64 to {s}", .{ narrowed, shifted, left.ty });
        return .{ .text = narrowed, .ty = left.ty };
    }

    // The shift, division and remainder helpers all take a trailing C bool.
    const runtime_flag_signature = " {{arg_attrs = [{{}}, {{}}, {{}}, {{llvm.zeroext}}]}} : (i64, i64, i32, i1) -> i64";

    /// `arith.divsi`/`remsi` by zero and MIN / -1 are undefined, so the
    /// runtime divides and panics instead.
    fn emitCheckedInteger(self: *Emitter, runtime: hir.Runtime, ty: hir.Ty, right_span: ast.Span, left: Value, right: Value) EmitError!Value {
        if (!try self.fits(right_span, right.ty, left.ty, "an integer operand")) return Value.none;
        const width = hir.integerBitWidth(ty).?;
        const signed = !ty.isUnsigned();
        const lhs = try self.widenShiftInteger(left, signed);
        const rhs = try self.widenShiftInteger(right, signed);
        const width_value = try self.nextSsa();
        try self.line("{s} = arith.constant {d} : i32", .{ width_value, width });
        const signed_value = try self.nextSsa();
        try self.line("{s} = arith.constant {d} : i1", .{ signed_value, @intFromBool(signed) });
        const wide = try self.nextSsa();
        try self.line("{s} = func.call @{s}({s}, {s}, {s}, {s})" ++ runtime_flag_signature, .{
            wide, runtime.callee().symbol, lhs, rhs, width_value, signed_value,
        });
        if (width == 64) return .{ .text = wide, .ty = left.ty };
        const narrowed = try self.nextSsa();
        try self.line("{s} = arith.trunci {s} : i64 to {s}", .{ narrowed, wide, left.ty });
        return .{ .text = narrowed, .ty = left.ty };
    }

    fn emitShortCircuit(
        self: *Emitter,
        op: ast.BinaryOp,
        left_e: *const hir.Expr,
        right_e: *const hir.Expr,
    ) EmitError!Value {
        const slot = try self.nextSsa();
        try self.line("{s} = memref.alloca() : memref<i1>", .{slot});

        const left = try self.emitExpr(left_e);
        if (left.isNone()) return left;
        if (!try self.fits(left_e.span, left.ty, "i1", "a short-circuit operand")) return Value.none;
        try self.line("memref.store {s}, {s}[] : memref<i1>", .{ left.text, slot });

        const rhs_b = self.nextBlock();
        const end_b = self.nextBlock();
        // `a and b` evaluates b only when a is true; `a or b` only when false.
        if (op == .and_op) {
            try self.line("cf.cond_br {s}, {s}, {s}", .{ left.text, rhs_b, end_b });
        } else {
            try self.line("cf.cond_br {s}, {s}, {s}", .{ left.text, end_b, rhs_b });
        }

        try self.block_label(rhs_b);
        const right = try self.emitExpr(right_e);
        if (!right.isNone()) {
            if (try self.fits(right_e.span, right.ty, "i1", "a short-circuit operand")) {
                try self.line("memref.store {s}, {s}[] : memref<i1>", .{ right.text, slot });
            }
        }
        if (!self.returned) try self.line("cf.br {s}", .{end_b});

        try self.block_label(end_b);
        const out = try self.nextSsa();
        try self.line("{s} = memref.load {s}[] : memref<i1>", .{ out, slot });
        return .{ .text = out, .ty = "i1" };
    }

    fn emitUnary(self: *Emitter, op: ast.UnaryOp, operand_e: *const hir.Expr) EmitError!Value {
        if (op == .ref_shared or op == .ref_exclusive) return self.emitExpr(operand_e);

        const operand = try self.emitExpr(operand_e);
        if (operand.isNone()) return operand;
        if (op == .neg and !isFloat(operand.ty)) {
            const zero = try self.nextSsa();
            try self.line("{s} = arith.constant 0 : {s}", .{ zero, operand.ty });
            return self.emitCheckedInteger(.int_sub, operand_e.ty, operand_e.span, .{ .text = zero, .ty = operand.ty }, operand);
        }
        const s = try self.nextSsa();
        switch (op) {
            .neg => {
                try self.line("{s} = arith.negf {s} : {s}", .{ s, operand.text, operand.ty });
                return .{ .text = s, .ty = operand.ty };
            },
            .not => {
                const one = try self.nextSsa();
                try self.line("{s} = arith.constant 1 : i1", .{one});
                try self.line("{s} = arith.xori {s}, {s} : i1", .{ s, operand.text, one });
                return .{ .text = s, .ty = "i1" };
            },
            .bit_not => {
                const mask = try self.nextSsa();
                try self.line("{s} = arith.constant -1 : {s}", .{ mask, operand.ty });
                try self.line("{s} = arith.xori {s}, {s} : {s}", .{ s, operand.text, mask, operand.ty });
                return .{ .text = s, .ty = operand.ty };
            },
            .ref_shared, .ref_exclusive => unreachable,
        }
    }

    /// The slot an argument expression names, when it names one.
    ///
    /// `.unary` with `ref_shared` or `ref_exclusive` is transparent here, the
    /// same way `emitUnary` forwards those two ops straight to their operand
    /// and the same way `llvmemit.zig` unwraps them. That is not tidiness: the
    /// five borrow spellings this language defines as identical do NOT reach
    /// codegen as one shape. `look(shared buf)` arrives as `.ref` because
    /// `hir.lower` consumes the written prefix, while `look(&buf)`,
    /// `grow(&mut buf)`, `grow(&var buf)` and `grow(&exclusive buf)` arrive
    /// wrapped. A caller that matched only the bare `.ref` would pass the
    /// caller's object for one spelling and a copy for the other four, which is
    /// exactly the divergence `examples/borrows.cell` exists to forbid.
    fn placeSlot(self: *Emitter, e: *const hir.Expr) ?u32 {
        var current = e;
        while (true) {
            switch (current.kind) {
                .unary => |u| {
                    if (u.op != .ref_shared and u.op != .ref_exclusive) return null;
                    current = u.operand;
                },
                .ref => |slot| {
                    if (slot >= self.slots.items.len) return null;
                    // A borrowed parameter's slot holds the caller's ADDRESS,
                    // not the object, so its slot name is not the address of an
                    // aggregate. `emitExpr` already returns that pointer with
                    // `ptr_to` set, and the caller handles it before asking.
                    if (self.slot_ptr_to.items[slot] != null) return null;
                    // A scalar lives in a memref.alloca, whose name is a memref
                    // value rather than an !llvm.ptr.
                    if (!self.slot_is_llvm.items[slot]) return null;
                    return slot;
                },
                else => return null,
            }
        }
    }

    /// The address of a field path rooted at a place with an address (an
    /// aggregate local's llvm.alloca, or a borrow's loaded pointer), walked
    /// with llvm.getelementptr. Null, having emitted nothing, for any other
    /// shape or when the field's type is not the pointee the callee reads.
    fn fieldAddress(self: *Emitter, e: *const hir.Expr, pointee: ?[]const u8) EmitError!?[]const u8 {
        var current = e;
        while (current.kind == .unary) {
            const u = current.kind.unary;
            if (u.op != .ref_shared and u.op != .ref_exclusive) return null;
            current = u.operand;
        }
        if (current.kind != .field) return null;
        const last = current.kind.field.sel;
        const want = pointee orelse return null;
        const field_ty = self.mlirTypeOwned(last.ty, last.ownership) orelse return null;
        if (!std.mem.eql(u8, field_ty, want)) return null;
        var path: std.ArrayList(hir.FieldSel) = .empty;
        var base = current;
        while (base.kind == .field) {
            const fe = base.kind.field;
            if (self.structType(fe.sel.struct_name) == null) return null;
            try path.append(self.arena, fe.sel);
            base = fe.base;
        }
        if (base.kind != .ref) return null;
        const slot = base.kind.ref;
        if (slot >= self.slots.items.len) return null;
        const borrowed = slot < self.slot_ptr_to.items.len and self.slot_ptr_to.items[slot] != null;
        const local = slot < self.slot_is_llvm.items.len and self.slot_is_llvm.items[slot];
        if (!borrowed and !local) return null;
        var addr = if (borrowed) try self.loadSlot(slot, "!llvm.ptr") else self.slots.items[slot];
        var i = path.items.len;
        while (i > 0) {
            i -= 1;
            const sel = path.items[i];
            const next = try self.nextSsa();
            try self.line(
                "{s} = llvm.getelementptr inbounds {s}[0, {d}] : (!llvm.ptr) -> !llvm.ptr, {s}",
                .{ next, addr, sel.index, self.structType(sel.struct_name).? },
            );
            addr = next;
        }
        return addr;
    }

    /// Emit one call argument, already shaped for the parameter it will fill.
    /// `want` is null for a callee with no signature, where there is nothing to
    /// shape it to and the natural value is all there is.
    fn emitArg(self: *Emitter, arg: *const hir.Expr, want: ?[]const u8, spill_ty: ?[]const u8) EmitError!Value {
        // A place passed to a pointer parameter is answered BEFORE the value is
        // emitted, because emitting it would `llvm.load` an aggregate nothing
        // then reads. Its slot IS the object's address, an `llvm.alloca`, which
        // is what the C backend spells `&buf`, and passing it is what keeps an
        // `exclusive` borrow writing through to the caller's object rather than
        // to a copy the callee's mutations die with.
        if (want) |w| {
            if (std.mem.eql(u8, w, "!llvm.ptr")) {
                if (self.placeSlot(arg)) |slot| {
                    return .{ .text = self.slots.items[slot], .ty = "!llvm.ptr" };
                }
                // A FIELD of a place has an address too. Extracting it and
                // spilling the copy lost the callee's write (2026-09-17: C and
                // LLVM printed 42, this backend 7).
                if (try self.fieldAddress(arg, spill_ty)) |addr| {
                    return .{ .text = addr, .ty = "!llvm.ptr" };
                }
            }
        }

        const v = try self.emitExpr(arg);
        if (v.isNone()) return v;
        const w = want orelse return v;
        if (std.mem.eql(u8, v.ty, w)) return v;

        if (std.mem.eql(u8, w, "!llvm.ptr")) {
            // Already an address: a borrowed aggregate forwarded onwards.
            if (v.ptr_to != null) return .{ .text = v.text, .ty = "!llvm.ptr", .ptr_to = v.ptr_to };

            // A temporary with no home of its own. Give it one and hand over
            // its address. Nothing can observe a write back through it, so the
            // copy costs no correctness the way it would for a place.
            //
            // It must be the POINTEE's type, `spill_ty`, though: the callee
            // reads one through the address. Unguarded, `g(exclusive "ab")`
            // spilled a 16-byte view where a 24-byte `cell_string_t` is read,
            // an accept llvmemit.zig's natural-type guard refused.
            if (spill_ty) |pt| {
                if (!try self.fits(arg.span, v.ty, pt, "a call argument")) return Value.none;
            }
            const one = try self.nextSsa();
            try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
            const tmp = try self.nextSsa();
            try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ tmp, one, v.ty });
            try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ v.text, tmp, v.ty });
            return .{ .text = tmp, .ty = "!llvm.ptr" };
        }

        // A borrow consumed BY VALUE, `read(copy s)`. The C backend spells this
        // `cell_read(*s)`, so load through the borrow rather than passing the
        // address, which the mismatch refusal below would otherwise reject
        // outright for a shape all three backends agree on.
        if (v.ptr_to) |pointee| {
            if (std.mem.eql(u8, pointee, w)) return self.derefValue(v, w);
        }

        // Any other mismatch, through the same predicate every other position
        // uses. This arm is why MLIR already refused `g(owned "ab")` at
        // `2298fa9` while the LLVM backend accepted it: `paramType` renders an
        // `owned String` as the 24-byte owning struct and the argument is a
        // 16-byte view, so the comparison had something to catch. The other
        // five positions in this file had no comparison at all, which is what
        // the rest of this change fixes.
        _ = try self.fits(arg.span, v.ty, w, "a call argument");
        return Value.none;
    }

    /// Conversion to llvm.call does not copy attributes from the callee.
    /// A present arg_attrs list has one dictionary per ABI argument, even
    /// for a hidden sret pointer or an argument with no extension.
    fn emitCallExtensions(self: *Emitter, result_ty: hir.Ty, args: []const hir.Expr, via_sret: bool) EmitError!void {
        const result = extension(result_ty);
        const have_args = for (args) |arg| {
            if (extension(arg.ty) != null) break true;
        } else false;
        if (!have_args and result == null) return;
        try self.out.writeAll(" {");
        if (have_args) {
            try self.out.writeAll("arg_attrs = [");
            if (via_sret) try self.out.writeAll("{}, ");
            for (args, 0..) |arg, i| {
                if (i != 0) try self.out.writeAll(", ");
                try self.out.writeAll(extension(arg.ty) orelse "{}");
            }
            try self.out.writeAll("]");
        }
        if (result) |attr| {
            if (have_args) try self.out.writeAll(", ");
            try self.out.print("res_attrs = [{s}]", .{attr});
        }
        try self.out.writeAll("}");
    }

    fn emitCall(
        self: *Emitter,
        e: *const hir.Expr,
        symbol: ?[]const u8,
        args: []const hir.Expr,
    ) EmitError!Value {
        const sym = symbol orelse {
            try self.unsupported(e.span, "a computed callee is not lowered to MLIR yet");
            return Value.none;
        };

        var vals = try self.arena.alloc(Value, args.len);
        const modes = switch (e.kind) {
            .call => |c| c.modes,
            else => &[_]hir.ArgMode{},
        };
        for (args, 0..) |a, i| {
            // Place the argument the way the CALLEE's parameter is DECLARED,
            // not the way the value happened to be computed. `paramType` is the
            // same function that printed the declaration, so the two can no
            // longer disagree; when this did not exist, a `shared Buffer`
            // parameter was declared `!llvm.ptr` and then called with an
            // `!llvm.struct<(i64)>`, and mlir-opt refused the module.
            var want: ?[]const u8 = null;
            if (i < modes.len) {
                // A null `want` means "the callee has no signature" inside
                // `emitArg`, so letting `paramType`'s null fall through would
                // silently reuse the no-signature path for a parameter type
                // this backend has REFUSED. Two different facts, one spelling.
                want = self.paramType(a.ty, modes[i].param) orelse {
                    try self.unsupported(a.span, "an argument whose parameter type this backend cannot render");
                    return Value.none;
                };
                switch (self.paramPlacement(a.ty, modes[i].param).?) {
                    .natural, .borrow_ptr => {},
                    .copy_ptr => |nat| {
                        // Always a fresh copy, never the caller's own slot.
                        // emitArg yields the natural value, loading through a
                        // borrow consumed by value (`read(copy s)`).
                        const v = try self.emitArg(&a, nat, null);
                        if (v.isNone()) return Value.none;
                        const one = try self.nextSsa();
                        try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
                        const tmp = try self.nextSsa();
                        try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ tmp, one, nat });
                        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ v.text, tmp, nat });
                        vals[i] = .{ .text = tmp, .ty = "!llvm.ptr" };
                        continue;
                    },
                    .coerced => |c| {
                        const v = try self.emitArg(&a, c.natural, null);
                        if (v.isNone()) return Value.none;
                        const one = try self.nextSsa();
                        try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
                        const tmp = try self.nextSsa();
                        try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ tmp, one, c.abi });
                        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ v.text, tmp, c.natural });
                        const words = try self.nextSsa();
                        try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ words, tmp, c.abi });
                        vals[i] = .{ .text = words, .ty = c.abi };
                        continue;
                    },
                }
            }
            const spill_ty: ?[]const u8 = if (i < modes.len) self.mlirTypeOwned(a.ty, modes[i].param) else null;
            vals[i] = try self.emitArg(&a, want, spill_ty);
            if (vals[i].isNone()) return Value.none;
        }

        const via_sret = abi.classifyReturn(self.module, e.ty) == .indirect;
        var sret_slot: []const u8 = "";
        if (via_sret) {
            // The callee writes into a buffer WE allocate and returns nothing,
            // so the result exists before the call rather than after it.
            const nat = self.mlirTypeOwned(e.ty, .owned) orelse "!llvm.struct<()>";
            const one = try self.nextSsa();
            try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
            sret_slot = try self.nextSsa();
            try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ sret_slot, one, nat });
        }
        const ret = if (via_sret) null else self.returnAbiType(e.ty);
        var result: []const u8 = "";
        if (ret != null) {
            result = try self.nextSsa();
            try self.linePrefix();
            try self.out.print("{s} = ", .{result});
        } else {
            try self.linePrefix();
        }
        try self.out.print("call @{s}(", .{sym});
        if (via_sret) {
            try self.out.writeAll(sret_slot);
            if (vals.len != 0) try self.out.writeAll(", ");
        }
        for (vals, 0..) |v, i| {
            if (i != 0) try self.out.writeAll(", ");
            try self.out.writeAll(v.text);
        }
        try self.out.writeAll(")");
        try self.emitCallExtensions(e.ty, args, via_sret);
        try self.out.writeAll(" : (");
        if (via_sret) {
            try self.out.writeAll("!llvm.ptr");
            if (vals.len != 0) try self.out.writeAll(", ");
        }
        for (vals, 0..) |v, i| {
            if (i != 0) try self.out.writeAll(", ");
            try self.out.writeAll(v.ty);
        }
        try self.out.writeAll(") -> ");
        if (ret) |r| try self.out.writeAll(r) else try self.out.writeAll("()");
        try self.out.writeAll("\n");

        if (via_sret) {
            const nat = self.mlirTypeOwned(e.ty, .owned) orelse "!llvm.struct<()>";
            const loaded = try self.nextSsa();
            try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ loaded, sret_slot, nat });
            return .{ .text = loaded, .ty = nat };
        }
        if (ret) |r| {
            const natural = self.mlirType(e.ty) orelse r;
            if (std.mem.eql(u8, r, natural)) return .{ .text = result, .ty = r };
            // A coerced return: the words go into a slot the coerced type
            // sizes, and the struct is read back out of it.
            const one = try self.nextSsa();
            try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
            const slot = try self.nextSsa();
            try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ slot, one, r });
            try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ result, slot, r });
            const back = try self.nextSsa();
            try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ back, slot, natural });
            return .{ .text = back, .ty = natural };
        }
        return Value.none;
    }

    fn emitIf(
        self: *Emitter,
        e: *const hir.Expr,
        cond_e: *const hir.Expr,
        then_e: *const hir.Expr,
        else_e: ?*const hir.Expr,
    ) EmitError!Value {
        const produces = else_e != null and e.ty.tag() != .unit;
        var slot: ValueSlot = .{};
        if (produces) slot = try self.allocValueSlot(e);

        const cond = try self.emitExpr(cond_e);
        if (cond.isNone()) return Value.none;

        const then_b = self.nextBlock();
        const else_b = self.nextBlock();
        const end_b = self.nextBlock();

        try self.line("cf.cond_br {s}, {s}, {s}", .{
            cond.text,
            then_b,
            if (else_e != null) else_b else end_b,
        });

        try self.block_label(then_b);
        const then_val = try self.emitExpr(then_e);
        if (produces and !then_val.isNone()) {
            try self.storeValueSlot(then_e.span, slot, then_val, "an if branch's value");
        }
        if (!self.returned) try self.line("cf.br {s}", .{end_b});

        if (else_e) |eb| {
            try self.block_label(else_b);
            const else_val = try self.emitExpr(eb);
            if (produces and !else_val.isNone()) {
                try self.storeValueSlot(eb.span, slot, else_val, "an else branch's value");
            }
            if (!self.returned) try self.line("cf.br {s}", .{end_b});
        }

        try self.block_label(end_b);

        if (!produces) return Value.none;
        return self.loadValueSlot(slot);
    }

    /// The slot an `if` or `match` writes its value into.
    const ValueSlot = struct {
        name: []const u8 = "",
        ty: []const u8 = "",
        /// An `llvm.alloca` rather than a `memref.alloca`. A memref cannot
        /// hold an `!llvm.struct` (mlir-opt: "invalid memref element type"),
        /// so an aggregate value slot uses the llvm dialect, as a binding's
        /// slot already does.
        is_llvm: bool = false,
    };

    /// Allocate `e`'s value slot, typed by the representation `e.own`
    /// records (hir.lower stamps it from the destination or the first arm),
    /// never by the bare `mlirType`, which calls every String a view. The
    /// `i64` fallback is the old behaviour and harmless: every store goes
    /// through the guard.
    fn allocValueSlot(self: *Emitter, e: *const hir.Expr) EmitError!ValueSlot {
        const ty = self.mlirTypeOwned(e.ty, e.own orelse .shared) orelse "i64";
        const name = try self.nextSsa();
        if (isAggregate(e.ty)) {
            const one = try self.nextSsa();
            try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
            try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ name, one, ty });
            return .{ .name = name, .ty = ty, .is_llvm = true };
        }
        try self.line("{s} = memref.alloca() : memref<{s}>", .{ name, ty });
        return .{ .name = name, .ty = ty };
    }

    fn storeValueSlot(self: *Emitter, span: hir.Span, slot: ValueSlot, val: Value, what: []const u8) EmitError!void {
        if (!try self.fits(span, val.ty, slot.ty, what)) return;
        if (slot.is_llvm) {
            try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ val.text, slot.name, slot.ty });
        } else {
            try self.line("memref.store {s}, {s}[] : memref<{s}>", .{ val.text, slot.name, slot.ty });
        }
    }

    fn loadValueSlot(self: *Emitter, slot: ValueSlot) EmitError!Value {
        const out = try self.nextSsa();
        if (slot.is_llvm) {
            try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ out, slot.name, slot.ty });
        } else {
            try self.line("{s} = memref.load {s}[] : memref<{s}>", .{ out, slot.name, slot.ty });
        }
        return .{ .text = out, .ty = slot.ty };
    }

    /// A borrowed view of an owning String place, the twin of
    /// `llvmemit.emitStringView`: fields 0 and 1 of the `(ptr, i64, i64)`
    /// rebuilt as a `(ptr, i64)`. An `exclusive` String arrives as its
    /// ADDRESS (`ptr_to`), so it is dereferenced first.
    fn emitStringView(self: *Emitter, e: *const hir.Expr, operand: *const hir.Expr) EmitError!Value {
        var v = try self.emitExpr(operand);
        if (v.isNone()) return v;
        if (v.ptr_to) |pointee| v = try self.derefValue(v, pointee);
        const owning = "!llvm.struct<(ptr, i64, i64)>";
        const view = "!llvm.struct<(ptr, i64)>";
        if (!try self.fits(e.span, v.ty, owning, "a borrowed view of an owned String")) return Value.none;
        const ptr = try self.nextSsa();
        try self.line("{s} = llvm.extractvalue {s}[0] : {s}", .{ ptr, v.text, owning });
        const len = try self.nextSsa();
        try self.line("{s} = llvm.extractvalue {s}[1] : {s}", .{ len, v.text, owning });
        const u = try self.nextSsa();
        try self.line("{s} = llvm.mlir.undef : {s}", .{ u, view });
        const v0 = try self.nextSsa();
        try self.line("{s} = llvm.insertvalue {s}, {s}[0] : {s}", .{ v0, ptr, u, view });
        const v1 = try self.nextSsa();
        try self.line("{s} = llvm.insertvalue {s}, {s}[1] : {s}", .{ v1, len, v0, view });
        return .{ .text = v1, .ty = view };
    }

    /// `match` becomes a chain of compare-and-branch blocks, one per arm,
    /// which is the same shape the LLVM backend emits and the same shape the C
    /// backend's if/else chain compiles to.
    /// Compare a string against a literal, producing an i1.
    ///
    /// Faithful to `cell_str_eq` (runtime/cell_rt.h:184), which is `static
    /// inline` and has no symbol. The order matters and is preserved: lengths,
    /// then the empty case, then the null guard, then memcmp. Calling memcmp
    /// on a null pointer or a mismatched length is undefined behaviour.
    fn emitStringEq(self: *Emitter, span: hir.Span, scrutinee: Value, literal: []const u8) EmitError!Value {
        const st = "!llvm.struct<(ptr, i64)>";
        // The comparison reads a view; see `llvmemit.emitStringEq`.
        if (!try self.fits(span, scrutinee.ty, st, "a string pattern's scrutinee")) return Value.none;
        const len = try self.nextSsa();
        try self.line("{s} = llvm.extractvalue {s}[1] : {s}", .{ len, scrutinee.text, st });
        const want = try self.nextSsa();
        try self.line("{s} = arith.constant {d} : i64", .{ want, literal.len });
        const len_eq = try self.nextSsa();
        try self.line("{s} = arith.cmpi eq, {s}, {s} : i64", .{ len_eq, len, want });

        if (literal.len == 0) return .{ .text = len_eq, .ty = "i1" };

        self.uses_memcmp = true;
        const g = try self.internString(literal);

        const res = try self.nextSsa();
        try self.line("{s} = memref.alloca() : memref<i1>", .{res});
        const false_v = try self.nextSsa();
        try self.line("{s} = arith.constant 0 : i1", .{false_v});
        try self.line("memref.store {s}, {s}[] : memref<i1>", .{ false_v, res });

        const cmp_b = self.nextBlock();
        const mem_b = self.nextBlock();
        const end_b = self.nextBlock();
        try self.line("cf.cond_br {s}, {s}, {s}", .{ len_eq, cmp_b, end_b });

        try self.block_label(cmp_b);
        const ptr = try self.nextSsa();
        try self.line("{s} = llvm.extractvalue {s}[0] : {s}", .{ ptr, scrutinee.text, st });
        const nul = try self.nextSsa();
        try self.line("{s} = llvm.mlir.zero : !llvm.ptr", .{nul});
        const is_null = try self.nextSsa();
        try self.line("{s} = llvm.icmp \"eq\" {s}, {s} : !llvm.ptr", .{ is_null, ptr, nul });
        try self.line("cf.cond_br {s}, {s}, {s}", .{ is_null, end_b, mem_b });

        try self.block_label(mem_b);
        const lit = try self.nextSsa();
        try self.line("{s} = llvm.mlir.addressof @{s} : !llvm.ptr", .{ lit, g });
        const n = try self.nextSsa();
        try self.line("{s} = arith.constant {d} : i64", .{ n, literal.len });
        const r = try self.nextSsa();
        try self.line("{s} = call @memcmp({s}, {s}, {s}) : (!llvm.ptr, !llvm.ptr, i64) -> i32", .{ r, ptr, lit, n });
        const zero = try self.nextSsa();
        try self.line("{s} = arith.constant 0 : i32", .{zero});
        const eq = try self.nextSsa();
        try self.line("{s} = arith.cmpi eq, {s}, {s} : i32", .{ eq, r, zero });
        try self.line("memref.store {s}, {s}[] : memref<i1>", .{ eq, res });
        try self.line("cf.br {s}", .{end_b});

        try self.block_label(end_b);
        const out = try self.nextSsa();
        try self.line("{s} = memref.load {s}[] : memref<i1>", .{ out, res });
        return .{ .text = out, .ty = "i1" };
    }

    /// `Some(x)`/`None`: a zeroed `!llvm.struct<(i8, T)>`, then `has_value`
    /// and the payload, as CELL_DEFINE_OPTIONAL's constructors build it.
    fn emitOptionCtor(self: *Emitter, e: *const hir.Expr, is_some: bool, operand_e: ?*const hir.Expr) EmitError!Value {
        const opt_ty = self.mlirType(e.ty) orelse {
            try self.unsupported(e.span, "optional type");
            return Value.none;
        };
        const zero = try self.nextSsa();
        try self.line("{s} = llvm.mlir.zero : {s}", .{ zero, opt_ty });
        if (!is_some) return .{ .text = zero, .ty = opt_ty };
        const inner = self.mlirType(e.ty.optional.*) orelse "i8";
        const v = try self.emitExpr(operand_e.?);
        if (v.isNone()) return Value.none;
        if (!try self.fits(operand_e.?.span, v.ty, inner, "a Some payload")) return Value.none;
        const one = try self.nextSsa();
        try self.line("{s} = llvm.mlir.constant(1 : i8) : i8", .{one});
        const tagged = try self.nextSsa();
        try self.line("{s} = llvm.insertvalue {s}, {s}[0] : {s}", .{ tagged, one, zero, opt_ty });
        const out = try self.nextSsa();
        try self.line("{s} = llvm.insertvalue {s}, {s}[1] : {s}", .{ out, v.text, tagged, opt_ty });
        return .{ .text = out, .ty = opt_ty };
    }

    /// `Ok(x)`/`Err(e)`, built the way llvmemit.zig builds it: a zeroed
    /// per-pair struct, the `ok` byte, then the payload at field 1 in its own
    /// member type.
    fn emitResultCtor(self: *Emitter, e: *const hir.Expr, is_ok: bool, operand_e: *const hir.Expr) EmitError!Value {
        const s = abi.resultShape(e.ty.result).?;
        const ty = try abi.resultMlirType(self.arena, s);
        const v = try self.emitExpr(operand_e);
        if (v.isNone()) return Value.none;
        const m = if (is_ok) s.ok.? else s.err;
        const natural = mlirScalar(m.natural);
        const mem = mlirScalar(m.mem);
        if (!try self.fits(operand_e.span, v.ty, natural, if (is_ok) "an Ok payload" else "an Err payload")) return Value.none;
        const one = try self.nextSsa();
        try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
        const buf = try self.nextSsa();
        try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ buf, one, ty });
        const zero = try self.nextSsa();
        try self.line("{s} = llvm.mlir.zero : {s}", .{ zero, ty });
        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ zero, buf, ty });
        if (is_ok) {
            const tag = try self.nextSsa();
            try self.line("{s} = llvm.mlir.constant(1 : i8) : i8", .{tag});
            try self.line("llvm.store {s}, {s} : i8, !llvm.ptr", .{ tag, buf });
        }
        var stored = v.text;
        if (!std.mem.eql(u8, natural, mem)) {
            const w = try self.nextSsa();
            try self.line("{s} = arith.extui {s} : {s} to {s}", .{ w, v.text, natural, mem });
            stored = w;
        }
        const at = try self.nextSsa();
        try self.line("{s} = llvm.getelementptr inbounds {s}[0, 1] : (!llvm.ptr) -> !llvm.ptr, {s}", .{ at, buf, ty });
        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ stored, at, mem });
        const out = try self.nextSsa();
        try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ out, buf, ty });
        return .{ .text = out, .ty = ty };
    }

    /// The payload a matched `Ok(v)`/`Err(e)` binds, read from field 1.
    fn readResultPayload(self: *Emitter, scrutinee: Value, ty: hir.Ty, is_ok: bool) EmitError!Value {
        const s = abi.resultShape(ty.result).?;
        const st = try abi.resultMlirType(self.arena, s);
        const m = if (is_ok) s.ok.? else s.err;
        const natural = mlirScalar(m.natural);
        const mem = mlirScalar(m.mem);
        const one = try self.nextSsa();
        try self.line("{s} = llvm.mlir.constant(1 : i64) : i64", .{one});
        const buf = try self.nextSsa();
        try self.line("{s} = llvm.alloca {s} x {s} : (i64) -> !llvm.ptr", .{ buf, one, st });
        try self.line("llvm.store {s}, {s} : {s}, !llvm.ptr", .{ scrutinee.text, buf, st });
        const at = try self.nextSsa();
        try self.line("{s} = llvm.getelementptr inbounds {s}[0, 1] : (!llvm.ptr) -> !llvm.ptr, {s}", .{ at, buf, st });
        const raw = try self.nextSsa();
        try self.line("{s} = llvm.load {s} : !llvm.ptr -> {s}", .{ raw, at, mem });
        if (std.mem.eql(u8, natural, mem)) return .{ .text = raw, .ty = natural };
        const n = try self.nextSsa();
        try self.line("{s} = arith.trunci {s} : {s} to {s}", .{ n, raw, mem, natural });
        return .{ .text = n, .ty = natural };
    }

    fn emitMatch(
        self: *Emitter,
        e: *const hir.Expr,
        scrutinee_e: *const hir.Expr,
        arms: []const hir.Arm,
    ) EmitError!Value {
        const produces = e.ty.tag() != .unit;
        var slot: ValueSlot = .{};
        if (produces) slot = try self.allocValueSlot(e);

        const scrutinee = try self.emitExpr(scrutinee_e);
        if (scrutinee.isNone()) return Value.none;

        const end_b = self.nextBlock();

        for (arms) |arm| {
            const body_b = self.nextBlock();
            const next_b = self.nextBlock();

            // A guarded arm is never a catch-all: `_ if c` can fail.
            const catch_all = arm.guard == null and switch (arm.pattern.kind) {
                .wildcard, .binding => true,
                else => false,
            };
            const pattern_matches_all = switch (arm.pattern.kind) {
                .wildcard, .binding => true,
                else => false,
            };

            if (catch_all) {
                try self.line("cf.br {s}", .{body_b});
            } else if (pattern_matches_all) {
                const g = try self.emitExpr(arm.guard.?);
                if (g.isNone()) return Value.none;
                try self.line("cf.cond_br {s}, {s}, {s}", .{ g.text, body_b, next_b });
            } else {
                // A string pattern is not a single comparison, so it is
                // computed first and the arm chain branches on the result.
                var cmp: []const u8 = undefined;
                if (arm.pattern.kind == .string) {
                    const eq = try self.emitStringEq(scrutinee_e.span, scrutinee, arm.pattern.kind.string);
                    if (eq.isNone()) return Value.none;
                    cmp = eq.text;
                } else if (arm.pattern.kind == .option_ctor) {
                    const tag = try self.nextSsa();
                    try self.line("{s} = llvm.extractvalue {s}[0] : {s}", .{ tag, scrutinee.text, scrutinee.ty });
                    const zero = try self.nextSsa();
                    try self.line("{s} = arith.constant 0 : i8", .{zero});
                    const c = try self.nextSsa();
                    try self.line("{s} = arith.cmpi {s}, {s}, {s} : i8", .{
                        c,
                        if (arm.pattern.kind.option_ctor.is_some) "ne" else "eq",
                        tag,
                        zero,
                    });
                    cmp = c;
                } else if (arm.pattern.kind == .result_ctor) {
                    // `ok` is the per-pair struct's first field, a C bool byte.
                    const tag = try self.nextSsa();
                    try self.line("{s} = llvm.extractvalue {s}[0] : {s}", .{ tag, scrutinee.text, scrutinee.ty });
                    const zero = try self.nextSsa();
                    try self.line("{s} = arith.constant 0 : i8", .{zero});
                    const c = try self.nextSsa();
                    try self.line("{s} = arith.cmpi {s}, {s}, {s} : i8", .{
                        c,
                        if (arm.pattern.kind.result_ctor.is_ok) "ne" else "eq",
                        tag,
                        zero,
                    });
                    cmp = c;
                } else {
                    const test_text: ?[]const u8 = switch (arm.pattern.kind) {
                        .int => |v| try std.fmt.allocPrint(self.arena, "{d}", .{v}),
                        .bool => |v| try std.fmt.allocPrint(self.arena, "{d}", .{@intFromBool(v)}),
                        .enum_variant => |ev| try std.fmt.allocPrint(self.arena, "{d}", .{ev.value}),
                        .float, .string => null,
                        .wildcard, .binding, .result_ctor, .option_ctor => unreachable,
                    };
                    const tt = test_text orelse {
                        try self.unsupported(arm.span, "this match pattern is not lowered to MLIR yet");
                        return Value.none;
                    };
                    const konst = try self.nextSsa();
                    try self.line("{s} = arith.constant {s} : {s}", .{ konst, tt, scrutinee.ty });
                    const c = try self.nextSsa();
                    try self.line("{s} = arith.cmpi eq, {s}, {s} : {s}", .{
                        c, scrutinee.text, konst, scrutinee.ty,
                    });
                    cmp = c;
                }
                if (arm.guard) |g_expr| {
                    // Its own block, so the guard runs only when the pattern
                    // matched. A guard may call a function.
                    const guard_b = self.nextBlock();
                    try self.line("cf.cond_br {s}, {s}, {s}", .{ cmp, guard_b, next_b });
                    try self.block_label(guard_b);
                    const g = try self.emitExpr(g_expr);
                    if (g.isNone()) return Value.none;
                    try self.line("cf.cond_br {s}, {s}, {s}", .{ g.text, body_b, next_b });
                } else {
                    try self.line("cf.cond_br {s}, {s}, {s}", .{ cmp, body_b, next_b });
                }
            }

            try self.block_label(body_b);
            if (arm.pattern.kind == .binding) {
                const bslot = arm.pattern.kind.binding;
                try self.storeSlot(arm.span, bslot, scrutinee, "a match binding pattern");
            }
            if (arm.pattern.kind == .option_ctor) {
                if (arm.pattern.kind.option_ctor.binding) |bslot| {
                    const inner_ty = self.mlirType(scrutinee_e.ty.optional.*) orelse "i8";
                    const raw = try self.nextSsa();
                    try self.line("{s} = llvm.extractvalue {s}[1] : {s}", .{ raw, scrutinee.text, scrutinee.ty });
                    try self.storeSlot(arm.span, bslot, .{ .text = raw, .ty = inner_ty }, "an optional payload binding");
                }
            }
            if (arm.pattern.kind == .result_ctor) {
                const rc = arm.pattern.kind.result_ctor;
                if (rc.binding) |bslot| {
                    const payload = try self.readResultPayload(scrutinee, scrutinee_e.ty, rc.is_ok);
                    try self.storeSlot(arm.span, bslot, payload, "a Result payload binding");
                }
            }
            const body_val = try self.emitExpr(arm.body);
            if (produces and !body_val.isNone()) {
                try self.storeValueSlot(arm.body.span, slot, body_val, "a match arm's value");
            }
            if (!self.returned) try self.line("cf.br {s}", .{end_b});

            try self.block_label(next_b);
            if (catch_all) break;
        }

        // Falling out of every arm means nothing matched. The C and LLVM
        // backends panic here, so this one does too: three backends that
        // disagree about a runtime trap are three different languages.
        // `cf.assert` rather than a call to `cell_panic`. Calling the runtime
        // would need a global string and an `llvm.mlir.global`, which drags the
        // llvm dialect into what is otherwise a clean func/arith/memref/cf
        // module.
        //
        // BE PRECISE ABOUT WHAT THIS BUYS. `cf.assert` is a registered op and
        // it lowers to an abort, so the trap is real and all three backends do
        // abort on a non-exhaustive match. But the message is an MLIR
        // attribute: it survives into the emitted MLIR, where it is readable,
        // and it does NOT reach the running program the way the C and LLVM
        // backends' `cell_panic` message does. That asymmetry is recorded here
        // rather than glossed, because a reader comparing the three backends
        // would otherwise assume the diagnostics match at runtime.
        const never = try self.nextSsa();
        try self.line("{s} = arith.constant 0 : i1", .{never});
        try self.line("cf.assert {s}, \"non-exhaustive match in {s}\"", .{ never, self.current_fn });
        try self.line("cf.br {s}", .{end_b});

        try self.block_label(end_b);

        if (!produces) return Value.none;
        return self.loadValueSlot(slot);
    }

    // -- helpers ------------------------------------------------------------

    /// True when a type is carried as an `!llvm.struct`, which changes how it
    /// is allocated, stored, loaded and projected.
    fn isAggregate(ty: hir.Ty) bool {
        return switch (ty.tag()) {
            .struct_type, .string, .optional, .list, .result => true,
            else => false,
        };
    }

    /// The type a parameter is written as. A borrow the ABI passes BY POINTER
    /// is `!llvm.ptr`, matching what the C backend declares. Passing one by
    /// value is a real defect: linking that against the C signature reads the
    /// pointer as the aggregate's first field.
    ///
    /// THE RULE IS THE MODE, NOT THE TYPE, and the sentence that used to sit
    /// here was the defect written down. It said "a borrowed String is NOT a
    /// pointer: cell_str_t is already a borrowed view and passes by value",
    /// which is true of `shared` and false of `exclusive`, and the code under
    /// it collapsed the two into one `struct_type` test. Three of the eight
    /// cells in `cell_rt.h` section 7's table were therefore wrong at once:
    /// `exclusive String` is `cell_string_t *`, `exclusive [T]` is
    /// `cell_slice_t *` and `exclusive T?` is `cell_opt_*_t *`, while MLIR
    /// declared all three by value. `borrowsByPointer` asks
    /// `abi.classifyParam`, so a type nobody enumerated gets the ABI's answer.
    fn paramType(self: *Emitter, ty: hir.Ty, own: hir.Ownership) ?[]const u8 {
        const p = self.paramPlacement(ty, own) orelse return null;
        return switch (p) {
            .natural => |t| t,
            .borrow_ptr, .copy_ptr => "!llvm.ptr",
            .coerced => |c| c.abi,
        };
    }

    /// How a parameter of `(ty, own)` crosses a call, by `abi.classifyParam`,
    /// the same classification llvmemit.zig follows. Null when refused.
    const Placement = union(enum) {
        /// Passed as its own type: scalars.
        natural: []const u8,
        /// A borrow: the lender's address.
        borrow_ptr,
        /// An aggregate over 16 bytes: a pointer to a caller-owned copy,
        /// carrying the natural pointee type.
        copy_ptr: []const u8,
        /// An aggregate of at most 16 bytes: `[n x i64]`, or an HFA's
        /// `[n x f64]`, reinterpreted through memory at both ends.
        coerced: struct { abi: []const u8, natural: []const u8 },
    };

    fn paramPlacement(self: *Emitter, ty: hir.Ty, own: hir.Ownership) ?Placement {
        if (self.borrowsByPointer(ty, own)) return .borrow_ptr;
        const nat = self.mlirTypeOwned(ty, own) orelse return null;
        return switch (abi.classifyParam(self.module, ty, own)) {
            .direct => .{ .natural = nat },
            .coerce_int => |n| .{ .coerced = .{
                .abi = std.fmt.allocPrint(self.arena, "!llvm.array<{d} x i64>", .{n}) catch return null,
                .natural = nat,
            } },
            .coerce_float => |f| .{ .coerced = .{
                .abi = std.fmt.allocPrint(self.arena, "!llvm.array<{d} x {s}>", .{ f.count, mlirScalar(f.elem) }) catch return null,
                .natural = nat,
            } },
            .indirect => .{ .copy_ptr = nat },
            .unclassified => null,
        };
    }

    /// The type a DIRECT return is declared with: the natural type, or the
    /// coerced spelling clang uses for a small integer-class aggregate
    /// (`iN` for at most 8 bytes, `[2 x i64]` above that). Null for unit or
    /// a refused type. An sret return never reaches this.
    fn returnAbiType(self: *Emitter, ty: hir.Ty) ?[]const u8 {
        const nat = self.mlirType(ty) orelse return null;
        return switch (abi.classifyReturn(self.module, ty)) {
            .coerce_int => |n| blk: {
                const l = abi.layoutOf(self.module, ty, .owned) orelse break :blk null;
                if (l.size <= 8) break :blk std.fmt.allocPrint(self.arena, "i{d}", .{l.size * 8}) catch null;
                break :blk std.fmt.allocPrint(self.arena, "!llvm.array<{d} x i64>", .{n}) catch null;
            },
            .unclassified => null,
            .direct, .coerce_float, .indirect => nat,
        };
    }

    /// Whether `(ty, own)` is a BORROW PASSED BY POINTER: the one parameter
    /// class whose pointer spelling means "the lender's own object" rather
    /// than "a copy the callee may do as it likes with".
    ///
    /// `abi.renderParam` cannot answer this and must not be asked. It renders
    /// a borrow's `.direct = "ptr"` and `.indirect` (an aggregate over 16
    /// bytes in EVERY ownership mode) identically, and the two have opposite
    /// call-site rules: an indirect argument is a copy the CALLER allocates
    /// and the callee may scribble on, so handing it the caller's own storage
    /// would trade a lost write for an unwanted one. Only the classification
    /// tells them apart. `llvmemit.borrowsByPointer` is the same function for
    /// the same reason, and the two backends must keep agreeing here or
    /// `tools/check.sh`'s agreement stage splits.
    fn borrowsByPointer(self: *Emitter, ty: hir.Ty, own: hir.Ownership) bool {
        return switch (abi.classifyParam(self.module, ty, own)) {
            .direct => |spelling| std.mem.eql(u8, spelling, "ptr"),
            else => false,
        };
    }

    /// The in-memory type of a value of `(ty, own)`. `String` is the type
    /// whose SIZE depends on ownership, and this mirrors `abi.stringStruct`
    /// one arm for one arm rather than restating it: `shared` is the 16-byte
    /// borrowed view, and `exclusive`, `owned` and `copy` all name the 24-byte
    /// owning value. For `exclusive` that is the POINTEE, since the parameter
    /// itself is a pointer, which is exactly the pair of facts
    /// `abi.stringStruct` warns has to be read together.
    ///
    /// `exclusive` used to be grouped with `shared` here, and that was the
    /// second half of the same divergence: the write through an `exclusive
    /// String` borrow was sized at 16 bytes and never copied `cap`.
    fn mlirTypeOwned(self: *Emitter, ty: hir.Ty, own: hir.Ownership) ?[]const u8 {
        if (ty.tag() == .string) {
            return switch (own) {
                .shared => "!llvm.struct<(ptr, i64)>",
                .exclusive, .owned, .copy => "!llvm.struct<(ptr, i64, i64)>",
                .arc => null,
            };
        }
        return self.mlirType(ty);
    }

    fn mlirType(self: *Emitter, ty: hir.Ty) ?[]const u8 {
        if (ty.tag() == .struct_type) return self.structType(ty.struct_type);
        return switch (ty) {
            .int, .uint => "i64",
            .int8, .uint8, .byte => "i8",
            .int16, .uint16 => "i16",
            .int32, .uint32 => "i32",
            .float => "f64",
            .float32 => "f32",
            .boolean => "i1",
            .enum_type => "i32",
            // `unit` has no MLIR type: a func with no result simply omits it,
            // which the callers handle by testing for null.
            .unit => null,
            .struct_type => unreachable, // handled above
            // A String in expression position is a borrowed view, matching
            // llvmemit. A BINDING's String may be owning, which is why slots
            // and parameters go through mlirTypeOwned.
            .string => "!llvm.struct<(ptr, i64)>",
            .optional => |inner| blk: {
                // `String?` carries the OWNING String, as cell_opt_string_t
                // does; the bare `.string` answer above is the borrowed view.
                const it = if (inner.tag() == .string)
                    "!llvm.struct<(ptr, i64, i64)>"
                else
                    self.mlirType(inner.*) orelse break :blk null;
                break :blk std.fmt.allocPrint(self.arena, "!llvm.struct<(i8, {s})>", .{it}) catch null;
            },
            // One type-erased header for every element type, per cell_rt.h
            // section 3: elem_size travels at the call site, not in the type.
            .list => "!llvm.struct<(ptr, i64, i64)>",
            // The per-pair struct (abi.resultShape), structural like
            // llvmemit.zig's. Any other pair is refused.
            .result => |r| blk: {
                const s = abi.resultShape(r) orelse break :blk null;
                break :blk abi.resultMlirType(self.arena, s) catch null;
            },
            .func, .unknown => null,
        };
    }

    /// `!llvm.struct<(i64, f64)>`. The llvm dialect's struct type is
    /// STRUCTURAL, with no name, so the whole field list is rendered at every
    /// use rather than declared once.
    fn structType(self: *Emitter, name: []const u8) ?[]const u8 {
        const decl = self.module.findStruct(name) orelse return null;
        var buf: std.ArrayList(u8) = .empty;
        buf.appendSlice(self.arena, "!llvm.struct<(") catch return null;
        for (decl.fields, 0..) |f, i| {
            if (i != 0) buf.appendSlice(self.arena, ", ") catch return null;
            // Per-field OWNERSHIP, not just the field's type. abi.structLayout
            // already sizes a struct this way, and rendering it without
            // ownership let a struct with an `arc String` field be emitted
            // here while abi called the same struct unclassified.
            const t = self.mlirTypeOwned(f.ty, f.ownership) orelse return null;
            buf.appendSlice(self.arena, t) catch return null;
        }
        buf.appendSlice(self.arena, ")>") catch return null;
        return buf.items;
    }

    fn internString(self: *Emitter, bytes: []const u8) EmitError![]const u8 {
        for (self.strings.items) |g| {
            if (std.mem.eql(u8, g.bytes, bytes)) return g.name;
        }
        const name = try std.fmt.allocPrint(self.arena, "cellstr{d}", .{self.strings.items.len});
        try self.strings.append(self.arena, .{ .name = name, .bytes = bytes });
        return name;
    }

    /// The loop a jump of HIR depth `depth` targets, or null when fewer
    /// loops enclose it (unreachable after typecheck).
    fn loopTarget(self: *const Emitter, depth: u32) ?LoopTarget {
        const n = self.loop_targets.items.len;
        if (depth >= n) return null;
        return self.loop_targets.items[n - 1 - depth];
    }

    fn nextBlock(self: *Emitter) []const u8 {
        const b = std.fmt.allocPrint(self.arena, "^bb{d}", .{self.block}) catch "^bb0";
        self.block += 1;
        return b;
    }

    /// Open a new basic block. A label is written at the function's own indent
    /// rather than the statement indent, which is the conventional MLIR shape
    /// and makes the block structure readable.
    fn block_label(self: *Emitter, name: []const u8) EmitError!void {
        try self.out.splatByteAll(' ', self.indent - 2);
        try self.out.print("{s}:\n", .{name});
        self.returned = false;
    }

    fn nextSsa(self: *Emitter) EmitError![]const u8 {
        const s = try std.fmt.allocPrint(self.arena, "%{d}", .{self.ssa});
        self.ssa += 1;
        return s;
    }

    fn linePrefix(self: *Emitter) EmitError!void {
        try self.out.splatByteAll(' ', self.indent);
    }

    fn line(self: *Emitter, comptime fmt: []const u8, args: anytype) EmitError!void {
        try self.linePrefix();
        try self.out.print(fmt, args);
        try self.out.writeAll("\n");
    }

    fn unsupported(self: *Emitter, span: hir.Span, what: []const u8) EmitError!void {
        try self.diagnostics.err(
            self.arena,
            span,
            try std.fmt.allocPrint(self.arena, "cannot lower to MLIR: {s}", .{what}),
        );
    }

    fn unsupportedReturnOwnership(ty: hir.Ty, ownership: hir.Ownership) ?[]const u8 {
        const nonprimitive = switch (ty) {
            .unit, .int, .int8, .int16, .int32, .uint, .uint8, .uint16, .uint32, .float, .float32, .boolean, .byte, .enum_type => false,
            .unknown, .string, .optional, .list, .result, .struct_type, .func => true,
        };
        if (!nonprimitive) return null;
        return switch (ownership) {
            .owned, .copy => null,
            .arc => "arc return type",
            .shared => "shared return type",
            .exclusive => "exclusive return type",
        };
    }
};

fn isFloat(t: []const u8) bool {
    return std.mem.eql(u8, t, "f64") or std.mem.eql(u8, t, "f32");
}

// ---------------------------------------------------------------------------
// Tests
//
// The execution test below needs `mlir-opt`, `mlir-translate` and `llc`, which
// are NOT on PATH on this machine: they live in the Homebrew LLVM keg. When
// they are missing the test SKIPS rather than passes, because a test that
// silently succeeds when its subject is absent is worse than no test. The
// reference implementation's MLIR verification was three `grep -q` calls for
// exactly this reason, and it is the gap this file exists to close.
// ---------------------------------------------------------------------------

const lexer = @import("lexer.zig");
const parser = @import("parser.zig");

const tool_dirs = [_][]const u8{
    "/opt/homebrew/opt/llvm/bin",
    "/usr/local/opt/llvm/bin",
    "/usr/lib/llvm/bin",
};

/// Absolute path to an LLVM/MLIR tool, or null when it is not installed.
fn findTool(gpa: std.mem.Allocator, name: []const u8) !?[]const u8 {
    for (tool_dirs) |dir| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
        const f = std.Io.Dir.cwd().openFile(std.testing.io, path, .{}) catch {
            gpa.free(path);
            continue;
        };
        f.close(std.testing.io);
        return path;
    }
    return null;
}

const Emitted = struct {
    arena: std.heap.ArenaAllocator,
    buf: []u8,
    text: []const u8,
    bag: diag.Bag,

    fn deinit(self: *Emitted) void {
        std.testing.allocator.free(self.buf);
        self.bag.deinit(self.arena.allocator());
        self.arena.deinit();
    }
};

fn emitSource(source: []const u8) !Emitted {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var lex = lexer.Lexer.init(source, "t.cell");
    const tokens = try lex.tokenizeAll(a);
    var p = parser.Parser.init(a, tokens.items, "t.cell");
    var module = try p.parseModule();

    const buf = try std.testing.allocator.alloc(u8, 64 * 1024);
    errdefer std.testing.allocator.free(buf);
    var w = Io.Writer.fixed(buf);

    var bag: diag.Bag = .init("t.cell", source);
    var lowered = try hir.lower(a, &module, &bag);
    try emitModule(a, &lowered, &w, &bag);

    return .{ .arena = arena, .buf = buf, .text = w.buffered(), .bag = bag };
}

fn expectContains(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("wanted:\n{s}\nin:\n{s}\n", .{ needle, text });
        return error.MissingText;
    }
}

/// Lower, translate, assemble, link and RUN emitted MLIR; returns what the
/// program printed, which the caller frees.
///
/// One copy of the pipeline rather than one per test. There were two before
/// this, and a third and a fourth were about to land: a run test is the ONLY
/// assertion that catches a backend which emits a module that verifies,
/// lowers, links, runs and computes the wrong number, which is precisely the
/// defect class this file keeps producing. Duplicating a hundred lines per
/// such test is how they stop being written.
///
/// Skips rather than passes when `mlir-opt`, `mlir-translate` or `llc` is
/// absent: they live in the Homebrew LLVM keg and are not on PATH here, and a
/// test that quietly succeeds when its subject is missing is worse than none.
fn runThroughMlir(gpa: std.mem.Allocator, mlir_text: []const u8) ![]u8 {
    return runThroughMlirHost(gpa, mlir_text, null);
}

/// `runThroughMlir` with an optional hand-written C host, a path relative to
/// the repository root (IR step (b) Q5).
fn runThroughMlirHost(gpa: std.mem.Allocator, mlir_text: []const u8, host: ?[]const u8) ![]u8 {
    return runThroughMlirHostExit(gpa, mlir_text, host, 0, "");
}

fn runThroughMlirHostExit(gpa: std.mem.Allocator, mlir_text: []const u8, host: ?[]const u8, expected_exit: u8, expected_panic: []const u8) ![]u8 {
    const io = std.testing.io;

    const mlir_opt = (try findTool(gpa, "mlir-opt")) orelse return error.SkipZigTest;
    defer gpa.free(mlir_opt);
    const mlir_translate = (try findTool(gpa, "mlir-translate")) orelse return error.SkipZigTest;
    defer gpa.free(mlir_translate);
    const llc = (try findTool(gpa, "llc")) orelse return error.SkipZigTest;
    defer gpa.free(llc);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "m.mlir", .data = mlir_text });
    // The MLIR path emits no C entry point of its own, so the driver supplies
    // one. That asymmetry with the LLVM backend is deliberate: `main` is a C
    // ABI concept and the func dialect has no reason to know about it.
    try tmp.dir.writeFile(io, .{
        .sub_path = "drv.c",
        .data = "extern void cell_main(void);\nint main(void){cell_main();return 0;}\n",
    });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, mlir_opt);
    try argv.append(gpa, "m.mlir");
    for (lowering_passes) |p| try argv.append(gpa, p);
    try argv.append(gpa, "-o");
    try argv.append(gpa, "low.mlir");

    const lowered = try std.process.run(gpa, io, .{ .argv = argv.items, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(lowered.stdout);
    defer gpa.free(lowered.stderr);
    if (!lowered.term.eql(.success)) {
        std.debug.print("mlir-opt rejected emitted MLIR:\n{s}\n--- mlir ---\n{s}\n", .{ lowered.stderr, mlir_text });
        return error.MlirOptRejectedOutput;
    }

    const translated = try std.process.run(gpa, io, .{
        .argv = &.{ mlir_translate, "--mlir-to-llvmir", "low.mlir", "-o", "m.ll" },
        .cwd = .{ .dir = tmp.dir },
    });
    defer gpa.free(translated.stdout);
    defer gpa.free(translated.stderr);
    if (!translated.term.eql(.success)) {
        std.debug.print("mlir-translate failed:\n{s}\n", .{translated.stderr});
        return error.MlirTranslateFailed;
    }

    const compiled = try std.process.run(gpa, io, .{
        .argv = &.{ llc, "-filetype=obj", "m.ll", "-o", "m.o" },
        .cwd = .{ .dir = tmp.dir },
    });
    defer gpa.free(compiled.stdout);
    defer gpa.free(compiled.stderr);
    if (!compiled.term.eql(.success)) return error.LlcFailed;

    var cwd_buf: [4096]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const rt_c = try std.fmt.allocPrint(gpa, "{s}/runtime/cell_rt.c", .{cwd_buf[0..cwd_len]});
    defer gpa.free(rt_c);
    const include = try std.fmt.allocPrint(gpa, "{s}/runtime", .{cwd_buf[0..cwd_len]});
    defer gpa.free(include);

    const host_path: ?[]u8 = if (host) |h| try std.fmt.allocPrint(gpa, "{s}/{s}", .{ cwd_buf[0..cwd_len], h }) else null;
    defer if (host_path) |h| gpa.free(h);
    var link_argv: std.ArrayList([]const u8) = .empty;
    defer link_argv.deinit(gpa);
    try link_argv.appendSlice(gpa, &.{ "cc", "m.o", "drv.c" });
    if (host_path) |h| try link_argv.append(gpa, h);
    try link_argv.appendSlice(gpa, &.{ rt_c, "-I", include, "-o", "prog" });
    const linked = try std.process.run(gpa, io, .{
        .argv = link_argv.items,
        .cwd = .{ .dir = tmp.dir },
    });
    defer gpa.free(linked.stdout);
    defer gpa.free(linked.stderr);
    if (!linked.term.eql(.success)) {
        std.debug.print("link failed:\n{s}\n", .{linked.stderr});
        return error.LinkFailed;
    }

    const run = try std.process.run(gpa, io, .{ .argv = &.{"./prog"}, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(run.stderr);
    errdefer gpa.free(run.stdout);
    // BOTH signals. A program that prints the right answer and then dies is
    // not a passing program.
    const expected = switch (run.term) {
        .exited => |status| status == expected_exit,
        .signal => |signal| expected_exit == 134 and signal == .ABRT,
        else => false,
    };
    if (!expected) return error.ProgramFailed;
    if (expected_exit == 134) try std.testing.expect(std.mem.indexOf(u8, run.stderr, expected_panic) != null);
    return run.stdout;
}

test "a function becomes a func.func with memref slots" {
    var e = try emitSource(
        \\pub fn add(shared a: Int, shared b: Int) -> Int {
        \\  return a + b
        \\}
    );
    defer e.deinit();
    try expectContains(e.text, "func.func @cell_add(%arg0: i64, %arg1: i64) -> i64");
    try expectContains(e.text, "memref.alloca() : memref<i64>");
    try expectContains(e.text, "call @cell_int_add(");
    try expectContains(e.text, "return");
}

test "a bodyless declaration becomes a private func.func" {
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
    );
    defer e.deinit();
    try expectContains(e.text, "func.func private @cell_print_int(i64)");
}

test "a UInt32 parameter lowers to i32" {
    var e = try emitSource(
        \\pub fn take(copy v: UInt32) -> UInt32;
        \\pub fn take8(copy v: Int8) -> Int8;
    );
    defer e.deinit();
    try expectContains(e.text, "func.func private @cell_take(i32) -> i32");
    try expectContains(e.text, "func.func private @cell_take8(i8 {llvm.signext}) -> (i8 {llvm.signext})");
}

test "narrow C ABI: definitions, call dictionaries and the hidden return slot" {
    var e = try emitSource(
        \\pub fn host(copy x: Int8, copy y: Int, copy b: Bool) -> UInt16;
        \\pub fn relay(copy x: Int8) -> UInt16 { return host(copy x, copy 3, copy true) }
        \\pub fn tiny() -> UInt8?;
        \\pub fn pass() -> UInt8? { return tiny() }
        \\pub fn message(copy x: Byte) -> String;
        \\pub fn forward() -> String { return message(copy 3) }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "func.func @cell_relay(%arg0: i8 {llvm.signext}) -> (i16 {llvm.zeroext})");
    try expectContains(e.text, "{arg_attrs = [{llvm.signext}, {}, {llvm.zeroext}], res_attrs = [{llvm.zeroext}]}");
    try expectContains(e.text, "func.func @cell_pass() -> i16");
    try expectContains(e.text, "call @cell_tiny() : () -> i16");
    try expectContains(e.text, "{arg_attrs = [{}, {llvm.zeroext}]} : (!llvm.ptr, i8) -> ()");
}

test "narrow integer parameters of a declaration carry the C caller extension" {
    var e = try emitSource(
        \\pub fn is7(copy b: Byte) -> Bool;
        \\pub fn narrow(copy a: UInt8, copy b: Int8, copy c: UInt16, copy d: Int16, copy e: Int32);
        \\pub fn assert(copy cond: Bool);
    );
    defer e.deinit();
    try expectContains(e.text, "(i8 {llvm.zeroext})");
    try expectContains(e.text, "(i8 {llvm.zeroext}, i8 {llvm.signext}, i16 {llvm.zeroext}, i16 {llvm.signext}, i32)");
    try expectContains(e.text, "(i1 {llvm.zeroext})");
}

test "an untyped integer literal in an Int8 slot lowers as i8" {
    var e = try emitSource(
        \\pub fn f() {
        \\    let copy a: Int8 = 3
        \\    let copy b: UInt32 = 7
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "arith.constant 3 : i8");
    try expectContains(e.text, "arith.constant 7 : i32");
}

test "an untyped integer literal as a UInt32 argument lowers as i32" {
    var e = try emitSource(
        \\pub fn take(copy v: UInt32) -> UInt32;
        \\pub fn take8(copy v: Int8) -> Int8;
        \\pub fn f() -> UInt32 {
        \\    let copy a: Int8 = take8(copy 1)
        \\    return take(copy 7)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "arith.constant 1 : i8");
    try expectContains(e.text, "arith.constant 7 : i32");
}

test "control flow uses the cf dialect, not scf" {
    // scf.if cannot contain a `return`, and Cell has early return. This test
    // pins the choice so nobody "tidies" it back to scf.
    var e = try emitSource(
        \\pub fn choose(shared n: Int) -> Int {
        \\  if n < 10 { return n + 1 } else { return n * 2 }
        \\}
    );
    defer e.deinit();
    try expectContains(e.text, "cf.cond_br");
    try expectContains(e.text, "^bb");
    try std.testing.expect(std.mem.indexOf(u8, e.text, "scf.") == null);
}

test "a non-exhaustive match asserts rather than inventing a runtime symbol" {
    var e = try emitSource(
        \\pub enum Color { Red, Green }
        \\pub fn f(copy c: Color) -> Int {
        \\  return match c { Color.Red => 1, }
        \\}
    );
    defer e.deinit();
    try expectContains(e.text, "cf.assert");
    try expectContains(e.text, "non-exhaustive match in f");
}

test "a struct lowers to an llvm.struct with llvm.alloca for its slot" {
    // Structs used to be refused here. A memref CANNOT hold an !llvm.struct:
    // mlir-opt rejects memref<!llvm.struct<...>> with "invalid memref element
    // type", measured. So aggregates use the llvm dialect's own allocation and
    // access ops while scalars keep using memref.
    var e = try emitSource(
        \\pub struct Point { copy x: Float, copy y: Float }
        \\pub fn main() { let owned p = Point { x: 1.0, y: 2.0 } }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "!llvm.struct<(f64, f64)>");
    try expectContains(e.text, "llvm.alloca");
    try expectContains(e.text, "llvm.insertvalue");
}

test "a field read uses llvm.extractvalue" {
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn read(copy b: Buffer) -> Int { return b.len }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "llvm.extractvalue");
}

test "arc is still refused, because R11 is not implemented" {
    // [T] used to be the example here and now lowers. `arc` is the durable
    // one: retain and release are not inserted, so placing a cell_arc_t would
    // be half a feature.
    var e = try emitSource(
        \\pub fn g(arc s: String) -> Int;
    );
    defer e.deinit();
    try std.testing.expect(e.bag.hasErrors());
    var found = false;
    for (e.bag.list.items) |d| {
        if (std.mem.indexOf(u8, d.message, "cannot lower to MLIR") != null) found = true;
    }
    try std.testing.expect(found);
}

test "arc return declarations definitions and calls are refused from HIR ownership" {
    var declaration = try emitSource(
        \\pub fn external() -> arc String;
    );
    defer declaration.deinit();
    try expectDiagnosticContains(&declaration.bag, "cannot lower to MLIR: arc return type");

    var definition = try emitSource(
        \\pub fn values() -> arc [Int] { return [] }
    );
    defer definition.deinit();
    try expectDiagnosticContains(&definition.bag, "cannot lower to MLIR: arc return type");

    var callee = hir.Expr{ .ty = .unit, .span = .none, .kind = .{ .int_const = 0 } };
    var statements = [_]hir.Stmt{.{
        .span = .none,
        .kind = .{ .ret = .{
            .ty = .{ .struct_type = "Box" },
            .span = .none,
            .kind = .{ .call = .{
                .symbol = "cell_external",
                .callee = &callee,
                .args = &.{},
                .modes = &.{},
                .ret_ownership = .arc,
            } },
        } },
    }};
    var functions = [_]hir.Fn{.{
        .name = "caller",
        .symbol = "cell_caller",
        .param_count = 0,
        .bindings = &.{},
        .ret = .{ .struct_type = "Box" },
        .ret_ownership = .owned,
        .body = &statements,
        .is_public = true,
        .span = .none,
    }};
    var structs = [_]hir.Struct{.{ .name = "Box", .fields = &.{}, .is_public = true }};
    var module = hir.Module{ .path = "direct.hir", .structs = &structs, .enums = &.{}, .fns = &functions };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var buf: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    var bag: diag.Bag = .init("direct.hir", "");
    defer bag.deinit(allocator);
    try emitModule(allocator, &module, &writer, &bag);
    try expectDiagnosticContains(&bag, "cannot lower to MLIR: arc return type");
}

test "return ownership guard preserves primitives and refuses nonprimitive borrows" {
    var primitive = try emitSource(
        \\pub fn ai() -> arc Int { return 1 }
        \\pub fn sb() -> shared Bool;
        \\pub fn ef() -> exclusive Float;
        \\pub fn os() -> String;
        \\pub fn cs() -> copy String;
    );
    defer primitive.deinit();
    try std.testing.expect(!primitive.bag.hasErrors());

    var borrowed = try emitSource(
        \\pub fn shared_string() -> shared String;
        \\pub fn exclusive_list() -> exclusive [Int];
    );
    defer borrowed.deinit();
    try expectDiagnosticContains(&borrowed.bag, "shared return type");
    try expectDiagnosticContains(&borrowed.bag, "exclusive return type");
}

fn expectDiagnosticContains(bag: *const diag.Bag, needle: []const u8) !void {
    for (bag.list.items) |d| {
        if (std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    return error.MissingDiagnostic;
}

test "emitted MLIR verifies, lowers, translates, links and prints the right answer" {
    const gpa = std.testing.allocator;

    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub enum Color { Red, Green, Blue }
        \\pub fn classify(copy c: Color) -> Int {
        \\  return match c { Color.Red => 10, Color.Green => 20, _ => 30, }
        \\}
        \\pub fn choose(shared n: Int) -> Int {
        \\  if n < 10 { return n + 1 } else { return n * 2 }
        \\}
        \\pub fn main() {
        \\  let copy a = choose(shared 3)
        \\  let copy b = classify(copy Color.Green)
        \\  print_int(a + b)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    // The C backend prints 24 for this same source. Three backends, one answer.
    try std.testing.expectEqualStrings("24\n", out);
}

test "a String lowers, and a literal builds its borrowed view" {
    var e = try emitSource(
        \\pub fn println(shared msg: String);
        \\pub fn main() { println(shared "hi") }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "llvm.mlir.global private constant @cellstr0(\"hi\")");
    try expectContains(e.text, "llvm.mlir.addressof @cellstr0");
    try expectContains(e.text, "!llvm.struct<(ptr, i64)>");
}

test "a borrowed struct is a pointer here too, matching the C backend" {
    // MLIR had the same defect the LLVM backend had: it passed a borrowed
    // aggregate by value while the C backend declares `const cell_Buffer *`.
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn read(shared b: Buffer) -> Int { return b.len }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "func.func @cell_read(%arg0: !llvm.ptr)");
    try expectContains(e.text, "llvm.getelementptr");
}

test "a borrowed struct is a pointer at the CALL SITE too, in all five spellings" {
    // The test above pinned the DECLARATION and stopped there, so the call site
    // went on loading the pointee and passing it by value. Every emitted call
    // contradicted its own callee, mlir-opt refused the module outright with
    // "'func.call' op operand type mismatch", and examples/borrows.cell shipped
    // that way behind a green gate: tools/check.sh compared emit VERDICTS, and
    // an accepted module that cannot lower is still an accepted module. The
    // LLVM backend got the same program right, which is how the divergence was
    // found, because the two backends share hir.
    //
    // All five spellings are asserted, not one. `look(shared buf)` reaches
    // emitCall as .ref, while `look(&buf)` and the three unique-borrow sigils
    // reach it wrapped in .unary{ref_shared|ref_exclusive}, which emitUnary
    // forwards straight through. A fix that matched only the bare .ref would
    // pass the address for the keyword and a lost-mutation COPY for the sigils,
    // and examples/borrows.cell exists precisely to prove the five identical.
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn look(shared b: Buffer) { }
        \\pub fn grow(exclusive b: Buffer) { }
        \\pub fn main() {
        \\  var owned buf = Buffer { len: 0 }
        \\  look(shared buf)
        \\  look(&buf)
        \\  grow(exclusive buf)
        \\  grow(&mut buf)
        \\  grow(&var buf)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "func.func @cell_look(%arg0: !llvm.ptr)");
    try expectContains(e.text, "func.func @cell_grow(%arg0: !llvm.ptr)");

    // The exact text the defect produced, pinned so it cannot come back.
    try std.testing.expect(std.mem.indexOf(u8, e.text, "(!llvm.struct<(i64)>) -> ()") == null);

    // Every call passes the SAME operand: the one slot `buf` lives in. This is
    // the assertion that catches a fix which handles some spellings and not
    // others, which a bare "mlir-opt stopped complaining" never would.
    const slot = "%0";
    var calls: usize = 0;
    var it = std.mem.splitScalar(u8, e.text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (!std.mem.startsWith(u8, trimmed, "call @cell_")) continue;
        calls += 1;
        const want = try std.fmt.allocPrint(
            e.arena.allocator(),
            "({s}) : (!llvm.ptr) -> ()",
            .{slot},
        );
        if (std.mem.indexOf(u8, trimmed, want) == null) {
            std.debug.print("call does not pass {s} as !llvm.ptr:\n{s}\nin:\n{s}\n", .{ slot, trimmed, e.text });
            return error.BorrowArgumentNotAPointer;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), calls);
}

test "a whole-value write through an exclusive borrow stores through the slot" {
    // THE SHAPE of the fix, pinned so a later "simplification" back to a plain
    // storeSlot is loud. A borrowed parameter's slot holds the CALLER's
    // address, so `b = Buffer { ... }` has to load that address and store
    // through it. Storing into the slot overwrote the pointer instead, and the
    // caller's object never changed: silent, verified by mlir-opt, linked, ran.
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn reset(exclusive b: Buffer) { b = Buffer { len: 42 } }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    // The slot is loaded as a pointer, and the struct goes through THAT.
    try expectContains(e.text, "%5 = llvm.load %0 : !llvm.ptr -> !llvm.ptr");
    try expectContains(e.text, "llvm.store %4, %5 : !llvm.struct<(i64)>, !llvm.ptr");
    // The exact text the defect produced: the struct written into the slot.
    try std.testing.expect(std.mem.indexOf(
        u8,
        e.text,
        "llvm.store %4, %0 : !llvm.struct<(i64)>, !llvm.ptr",
    ) == null);
}

test "an owned local's assignment still writes the slot itself" {
    // The neighbour, pinned by exact text so the dereference above cannot
    // spread to a binding that owns its value. codegen.zig's af4134f made the
    // same pairing for the C backend and for the same reason.
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn f() {
        \\  var owned b = Buffer { len: 1 }
        \\  b = Buffer { len: 2 }
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    // No dereference: the slot IS the object, so nothing loads an address.
    try std.testing.expect(std.mem.indexOf(u8, e.text, "llvm.load %0 : !llvm.ptr -> !llvm.ptr") == null);
    try expectContains(e.text, "llvm.store %7, %0 : !llvm.struct<(i64)>, !llvm.ptr");
}

test "a whole-value write through an exclusive borrow reaches the CALLER" {
    // THE ANSWER, which is the assertion that matters: the shape test above
    // would pass against a backend that emitted the right ops for the wrong
    // object. Pre-fix this program printed 1, not 37, because the whole-value
    // store of a 16-byte struct into an 8-byte pointer slot also overflowed
    // it; the one-field version printed 37. Both are wrong and neither said
    // so. `examples/write_through_whole.cell` is the corpus form and runs the
    // same arithmetic through all three backends.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int, copy step: Int }
        \\pub fn print_int(copy value: Int);
        \\pub fn bump(exclusive b: Buffer) {
        \\  b = Buffer { len: b.len + b.step, step: b.step }
        \\}
        \\pub fn main() {
        \\  var owned buf = Buffer { len: 37, step: 1 }
        \\  bump(exclusive buf)
        \\  bump(&mut buf)
        \\  bump(&var buf)
        \\  bump(&exclusive buf)
        \\  bump(exclusive &buf)
        \\  print_int(buf.len)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    // 37 plus one per spelling. All five, because the five are one group:
    // 41 would mean exactly one of them lost its write.
    try std.testing.expectEqualStrings("42\n", out);
}

test "a borrow held in a LOCAL binds the lender's address, not a copy" {
    // THE OTHER SIDE OF THE CALL, and a second bug rather than a consequence
    // of the first. `let exclusive e = &mut buf` stored a LOADED COPY of `buf`
    // into a struct-shaped slot, so `bump(exclusive e)` handed the callee that
    // copy's address and the write landed in it. Measured: the C backend, which
    // spells this binding `cell_Buffer *e = &buf;`, printed 38 while this one
    // printed 37, and the write-through fix above alone still printed 37.
    //
    // examples/nll_dead_borrow.cell has used this shape since 41abc3b and could
    // never have caught it: its `grow` has an empty body and writes nothing.
    // The shape does NOT go into examples/, because llvmemit.zig has the
    // identical caller-side hole and still prints 37, and a corpus entry would
    // fail the gate's answer stage on a backend outside this file.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn print_int(copy value: Int);
        \\pub fn bump(exclusive b: Buffer) { b = Buffer { len: b.len + 1 } }
        \\pub fn main() {
        \\  var owned buf = Buffer { len: 37 }
        \\  let exclusive e = &mut buf
        \\  bump(exclusive e)
        \\  print_int(buf.len)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());

    // The binding's slot holds a pointer and is initialized with an ADDRESS.
    try expectContains(e.text, "llvm.alloca %3 x !llvm.ptr : (i64) -> !llvm.ptr");
    try expectContains(e.text, "llvm.store %0, %2 : !llvm.ptr, !llvm.ptr");

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("38\n", out);
}

test "a borrow consumed BY VALUE is loaded through, not passed as an address" {
    // The other direction of the same slot change, and it went WRONG first.
    // Once a borrow in a local held an address, `read(copy s)` reached
    // emitArg with an `!llvm.ptr` where a struct was wanted and hit the
    // mismatch refusal, an accept-to-refuse flip on a shape all three
    // backends agree on: the C backend spells it `cell_read(*s)`. And
    // `let copy c = s` was worse than a refusal, storing the ADDRESS into a
    // struct-shaped slot, which mlir-opt accepts because both are pointer
    // sized and which makes every later read of `c` see pointer bits.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn print_int(copy value: Int);
        \\pub fn read(copy b: Buffer) -> Int { return b.len }
        \\pub fn main() {
        \\  var owned buf = Buffer { len: 20 }
        \\  let shared s = &buf
        \\  let copy c = s
        \\  print_int(read(copy s) + c.len + 2)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    // Two loads, not one: the slot yields the address, the address the value.
    try expectContains(e.text, "%9 = llvm.load %2 : !llvm.ptr -> !llvm.ptr");
    try expectContains(e.text, "%10 = llvm.load %9 : !llvm.ptr -> !llvm.struct<(i64)>");

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    // 20 read through the borrow, 20 through the copy of it, plus 2.
    try std.testing.expectEqualStrings("42\n", out);
}

test "MLIR places aggregates by the ABI classification, and a Byte? round-trips" {
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub fn take(shared xs: [Byte]) -> Int;
        \\pub fn mk(copy v: Int) -> Byte? { if v > 0 { return Some(7) } return None }
        \\pub fn get(copy o: Byte?) -> Int { return match o { Some(x) => 5, None => 1 } }
        \\pub fn main() { print_int(get(mk(1)) + get(mk(0))) }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    // A 24-byte view is an indirect copy: its address, as clang passes it.
    try expectContains(e.text, "func.func private @cell_take(!llvm.ptr)");
    // A 2-byte optional returns as i16 and is passed as one word.
    try expectContains(e.text, "func.func @cell_mk(%arg0: i64) -> i16");
    try expectContains(e.text, "func.func @cell_get(%arg0: !llvm.array<1 x i64>) -> i64");

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    // Some -> 5, None -> 1. The by-value placement this replaced read the
    // tag and payload out of the wrong registers.
    try std.testing.expectEqualStrings("6\n", out);
}

test "Some/None lower to a zeroed tagged struct in the llvm dialect" {
    var e = try emitSource(
        \\pub fn pick(copy a: Int) -> Int? { if a > 0 { return Some(a) } return None }
        \\pub fn get(copy o: Int?, copy d: Int) -> Int { return match o { Some(v) => v, None => d } }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "llvm.mlir.zero : !llvm.struct<(i8, i64)>");
    try expectContains(e.text, "llvm.insertvalue");
    try expectContains(e.text, "[0] : !llvm.struct<(i8, i64)>");
    try expectContains(e.text, "[1] : !llvm.struct<(i8, i64)>");
    try expectContains(e.text, "arith.cmpi ne,");
}

test "a scalar Result lowers to its per-pair struct in the llvm dialect" {
    var e = try emitSource(
        \\pub enum ParseError { Empty, TooLong }
        \\pub fn parse_len(copy n: Int) -> Result<Int, ParseError> {
        \\    if n == 0 { return Err(ParseError.Empty) }
        \\    return Ok(n * 2)
        \\}
        \\pub fn score(copy r: Result<Int8, ParseError>, copy d: Int8) -> Int8 {
        \\    return match r { Ok(v) => v, Err(_) => d }
        \\}
        \\pub fn wide() -> Result<Float, Int> { return Err(5000000000) }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, e.text, "!llvm.struct<(i8, i32, ") == null);
    try expectContains(e.text, "llvm.mlir.zero : !llvm.struct<(i8, !llvm.struct<(i64)>)>");
    try expectContains(e.text, "llvm.alloca");
    try expectContains(e.text, "[0, 1] : (!llvm.ptr) -> !llvm.ptr, !llvm.struct<(i8, !llvm.struct<(i64)>)>");
    try expectContains(e.text, "arith.cmpi ne,");
    try std.testing.expect(std.mem.indexOf(u8, e.text, "arith.trunci") == null);
    // Result<Int8, ParseError> is 8 bytes: one word, as in C.
    try expectContains(e.text, "@cell_score(%arg0: !llvm.array<1 x i64>, %arg1: i8 {llvm.signext}) -> (i8 {llvm.signext})");
    try expectContains(e.text, "!llvm.struct<(i8, !llvm.struct<(f64)>)>");
    // A Result slot is an llvm.alloca: memref cannot hold an !llvm.struct.
    try std.testing.expect(std.mem.indexOf(u8, e.text, "memref<!llvm.struct<(i8, ") == null);
}

test "an exclusive String, list and optional are POINTERS, and writes through them LAND" {
    // THE DEFECT THIS TEST NOW PINS, and it used to pin its opposite.
    //
    // `cell_rt.h` section 7 gives the borrow table four aggregate rows and
    // `paramType` implemented it with one question, `is the type a struct`. It
    // therefore got the record row right and the other three `exclusive` cells
    // wrong at once: `exclusive String` is `cell_string_t *`, `exclusive [T]`
    // is `cell_slice_t *`, `exclusive T?` is `cell_opt_*_t *`, and all three
    // were declared BY VALUE here. The write through them was refused rather
    // than lowered, which was the right verdict reached from the wrong fact:
    // the slot was a copy the lender could not see, so the store had nowhere
    // correct to go.
    //
    // Both halves are fixed together, so the expectation flips from
    // `hasErrors()` to a lowered two-step write. `borrowsByPointer` asks
    // `abi.classifyParam`, which mirrors `codegen.applyOwnership`, so the rule
    // is the ownership MODE and an aggregate nobody enumerated is answered by
    // the ABI rather than by a list in this file.
    var e = try emitSource(
        \\pub fn make() -> String;
        \\pub fn setit(exclusive s: String) { s = make() }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "func.func @cell_setit(%arg0: !llvm.ptr)");
    // The pointee is the 24-byte OWNING value, not the 16-byte borrowed view,
    // which is the second half of the same divergence: a view-sized write
    // would never copy `cap`.
    try expectContains(e.text, "llvm.store %4, %5 : !llvm.struct<(ptr, i64, i64)>, !llvm.ptr");

    // The other two rows of the table, which a struct-shaped question missed
    // for the same reason. Both are checked rather than one, because
    // enumerating some forms and asserting the property of all of them is the
    // failure this whole change is about.
    var l = try emitSource(
        \\pub fn mk() -> [Int];
        \\pub fn setl(exclusive xs: [Int]) { xs = mk() }
    );
    defer l.deinit();
    try std.testing.expect(!l.bag.hasErrors());
    try expectContains(l.text, "func.func @cell_setl(%arg0: !llvm.ptr)");

    var o = try emitSource(
        \\pub fn mo() -> Int?;
        \\pub fn seto(exclusive v: Int?) { v = mo() }
    );
    defer o.deinit();
    try std.testing.expect(!o.bag.hasErrors());
    try expectContains(o.text, "func.func @cell_seto(%arg0: !llvm.ptr)");

    // And the two `shared` rows do NOT become pointers. `cell_str_t` and
    // `cell_opt_i64_t` really are passed by value in C, so making every
    // aggregate a pointer would be the same mistake with the sign reversed.
    // By value means AS CLANG PLACES IT: a 16-byte integer aggregate is
    // `[2 x i64]`, which is what llvmemit.zig declares too.
    var sh = try emitSource(
        \\pub fn look(shared s: String);
        \\pub fn peek(shared v: Int?);
    );
    defer sh.deinit();
    try std.testing.expect(!sh.bag.hasErrors());
    try expectContains(sh.text, "func.func private @cell_look(!llvm.array<2 x i64>)");
    try expectContains(sh.text, "func.func private @cell_peek(!llvm.array<2 x i64>)");
}

test "a borrowed PRIMITIVE parameter still writes its own slot, matching C" {
    // The neighbour of the refusal above. cell_rt.h section 1 passes every
    // primitive by value in every ownership mode, and codegen.applyOwnership
    // returns the base type unchanged for one, so `n = 5` writes the callee's
    // own copy in BOTH backends. Refusing it here would break agreement with a
    // backend that is right.
    var e = try emitSource(
        \\pub fn bump(exclusive n: Int) { n = 5 }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "memref.store");
}

test "assignment through a field path writes the field, through a borrow too" {
    // Was refused ("assignment through a field path") while llvmemit.zig
    // lowered it with getelementptr, a split between the two IR backends
    // that no gate stage read (examples/leaks/field_revival.cell carried it).
    // Each of the five borrow spellings adds 1 through the callee's field
    // write, the owned local's field write adds 100, and the nested write
    // sets the inner field: 37 + 5 + 100 = 142, then 7.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int, copy step: Int }
        \\pub struct Outer { copy tag: Int, copy inner: Buffer }
        \\pub fn print_int(copy value: Int);
        \\pub fn bump(exclusive b: Buffer) { b.len = b.len + b.step }
        \\pub fn main() {
        \\  var owned buf = Buffer { len: 37, step: 1 }
        \\  bump(exclusive buf)
        \\  bump(&mut buf)
        \\  bump(&var buf)
        \\  bump(&exclusive buf)
        \\  bump(exclusive &buf)
        \\  buf.len = buf.len + 100
        \\  print_int(buf.len)
        \\  var owned o = Outer { tag: 1, inner: Buffer { len: 0, step: 0 } }
        \\  o.inner.step = 7
        \\  print_int(o.inner.step + o.tag - 1)
        \\}
    );
    defer e.deinit();
    for (e.bag.list.items) |d| std.debug.print("diag: {s}\n", .{d.message});
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "llvm.getelementptr");

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("142\n7\n", out);
}

test "an exclusive FIELD argument passes the field's address, so the write lands" {
    // Found 2026-09-17 while grounding IR String step (c): `put(exclusive
    // t.name)` extracted the field, spilled it to a fresh alloca and passed
    // that, so the callee's write was lost (C and LLVM printed 42, MLIR 7).
    // The same shape with a nested struct field and a borrowed root.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub struct In { copy a: Int, copy b: Int }
        \\pub struct Out { copy tag: Int, copy inner: In }
        \\pub fn print_int(copy value: Int);
        \\pub fn bump(exclusive v: In) { v.b = v.b + 1 }
        \\pub fn relay(exclusive o: Out) { bump(exclusive o.inner) }
        \\pub fn main() {
        \\  var owned o = Out { tag: 5, inner: In { a: 1, b: 40 } }
        \\  bump(exclusive o.inner)
        \\  relay(exclusive o)
        \\  print_int(o.inner.b)
        \\}
    );
    defer e.deinit();
    for (e.bag.list.items) |d| std.debug.print("diag: {s}\n", .{d.message});
    try std.testing.expect(!e.bag.hasErrors());
    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("42\n", out);
}

test "an owned String field write converts and runs, the field_revival shape" {
    // examples/leaks/field_revival.cell: LLVM accepted it, this backend
    // refused it. The literal is converted through cell_string_from_str at
    // the field's declared ownership (hir.lower, FieldSel.ownership), and the
    // stored value is the 24-byte owning String.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub struct Pair { owned a: String, owned b: String }
        \\pub fn print_int(copy value: Int);
        \\pub fn take(owned s: String) { }
        \\pub fn size(shared s: String) -> Int;
        \\pub fn main() {
        \\  var owned p: Pair = Pair { a: "aaaaaaaa", b: "bb" }
        \\  take(p.a)
        \\  p.a = "ccc"
        \\  print_int(3)
        \\}
    );
    defer e.deinit();
    for (e.bag.list.items) |d| std.debug.print("diag: {s}\n", .{d.message});
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "cell_string_from_str");
    try expectNoViewStoredIntoOwningSlot(e.text);
    _ = gpa;
}

test "a let-bound borrow of a temporary is refused rather than bound to a copy" {
    // borrowck accepts `let exclusive e = mk()` today, and emitArg's pointer
    // path would happily spill the call result to a fresh alloca and hand back
    // its address. That is correct for an ARGUMENT, where nothing outlives the
    // call to observe a write back, and wrong for a BINDING. borrowAddress
    // therefore refuses instead of reusing emitArg: the undecidable case fails
    // closed.
    var e = try emitSource(
        \\pub struct Buffer { copy len: Int }
        \\pub fn mk() -> Buffer;
        \\pub fn f() { let exclusive e = mk() }
    );
    defer e.deinit();
    try std.testing.expect(e.bag.hasErrors());
    var found = false;
    for (e.bag.list.items) |d| {
        if (std.mem.indexOf(u8, d.message, "no address") != null) found = true;
    }
    try std.testing.expect(found);
}

test "an unused struct with an unrepresentable field is still refused" {
    // MLIR renders !llvm.struct structurally at each USE, so an unused struct
    // was never examined and this module was accepted here while the LLVM
    // backend refused it. Two backends disagreeing about one program is the
    // drift a shared IR exists to prevent, so declared structs are validated
    // eagerly. The unrepresentable field was [Byte] until lists landed; it is
    // an arc field now, which lasts until OWNERSHIP R11.
    var e = try emitSource(
        \\pub struct Holder { arc name: String }
        \\pub fn unrelated() -> Int { return 1 }
    );
    defer e.deinit();
    try std.testing.expect(e.bag.hasErrors());
    var found = false;
    for (e.bag.list.items) |d| {
        if (std.mem.indexOf(u8, d.message, "cannot represent") != null) found = true;
    }
    try std.testing.expect(found);
}

test "a string pattern guards before calling memcmp here too" {
    var e = try emitSource(
        \\pub fn f(shared s: String) -> Int { return match s { "yes" => 1, _ => 0, } }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "func.func private @memcmp");
    try expectContains(e.text, "llvm.icmp \"eq\"");
    try expectContains(e.text, "call @memcmp(");
}

test "[T] lowers as the runtime's type-erased slice header" {
    var e = try emitSource(
        \\pub struct Buffer { owned data: [Byte], copy len: Int }
        \\pub fn main() { let owned b = Buffer { data: [], len: 9 } }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "!llvm.struct<(ptr, i64, i64)>");
    try expectContains(e.text, "llvm.mlir.zero : !llvm.ptr");
}

test "a struct return over 16 bytes uses sret, because by value is WRONG" {
    // This was not a consistency gap, it was a miscompile, and the plan said
    // otherwise until it was measured. Returning a 24-byte struct by value
    // from MLIR and calling it from C gave 21248159473 where the answer is 21.
    // The LLVM backend already used sret and was already correct.
    var e = try emitSource(
        \\pub struct Big { copy a: Int, copy b: Int, copy c: Int }
        \\pub fn make(copy n: Int) -> Big { return Big { a: n, b: n, c: n } }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "llvm.sret = !llvm.struct<(i64, i64, i64)>");
    try expectContains(e.text, "llvm.store");
}

test "an sret round trip computes the right answer through the whole pipeline" {
    const gpa = std.testing.allocator;

    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub struct Big { copy a: Int, copy b: Int, copy c: Int }
        \\pub fn make(copy n: Int) -> Big { return Big { a: n, b: n, c: n } }
        \\pub fn sum(copy v: Big) -> Int { return v.a + v.b + v.c }
        \\pub fn main() { print_int(sum(copy make(copy 7))) }
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());

    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    // 7 * 3. By value this came back as 21248159473.
    try std.testing.expectEqualStrings("21\n", out);
}

/// A failure if a 16-byte view reaches 24 bytes of owning storage: an
/// `llvm.store` typed as the view into an `llvm.alloca` of an owning String,
/// or one typed as the owning String whose value this function defined as a
/// view. The twin of llvmemit.zig's helper, one ordered pass reset at each
/// `func.func`.
fn expectNoViewStoredIntoOwningSlot(text: []const u8) !void {
    const gpa = std.testing.allocator;
    const view = "!llvm.struct<(ptr, i64)>";
    const owning_ty = "!llvm.struct<(ptr, i64, i64)>";
    var owning: std.ArrayList([]const u8) = .empty;
    defer owning.deinit(gpa);
    var views: std.ArrayList([]const u8) = .empty;
    defer views.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " ");
        if (std.mem.startsWith(u8, t, "func.func ")) {
            owning.clearRetainingCapacity();
            views.clearRetainingCapacity();
        }
        if (std.mem.indexOf(u8, t, " = ")) |eq| {
            const rhs = t[eq + 3 ..];
            if (std.mem.startsWith(u8, rhs, "llvm.alloca ") and
                std.mem.endsWith(u8, rhs, " x " ++ owning_ty ++ " : (i64) -> !llvm.ptr")) try owning.append(gpa, t[0..eq]);
            if ((std.mem.startsWith(u8, rhs, "llvm.insertvalue ") or std.mem.startsWith(u8, rhs, "llvm.load ")) and
                std.mem.endsWith(u8, rhs, " " ++ view)) try views.append(gpa, t[0..eq]);
            continue;
        }
        if (!std.mem.startsWith(u8, t, "llvm.store ")) continue;
        const comma = std.mem.indexOf(u8, t, ", ") orelse continue;
        const colon = std.mem.indexOf(u8, t, " : ") orelse continue;
        const value = t["llvm.store ".len..comma];
        const dest = t[comma + 2 .. colon];
        const bad = blk: {
            if (std.mem.endsWith(u8, t, " : " ++ view ++ ", !llvm.ptr")) {
                for (owning.items) |slot| if (std.mem.eql(u8, slot, dest)) break :blk true;
            }
            if (std.mem.endsWith(u8, t, " : " ++ owning_ty ++ ", !llvm.ptr")) {
                for (views.items) |v| if (std.mem.eql(u8, v, value)) break :blk true;
            }
            break :blk false;
        };
        if (bad) {
            std.debug.print("a view is stored into owning storage:\n{s}\nin:\n{s}\n", .{ t, text });
            return error.ViewStoredIntoOwningSlot;
        }
    }
}

test "the borrowed-view to owning-String conversion is CONVERTED at every position" {
    // The twin of `llvmemit.zig`'s table, flipped in the same commit, because
    // `tools/check.sh`'s agreement stage compares the two backends' verdicts.
    // Each position calls `cell_string_from_str` exactly once, through one
    // declaration that carries the sret buffer and the coerced view.
    const cases = [_]struct { src: []const u8, calls: usize }{
        .{ .src = "pub fn f() -> String { return \"ab\" }", .calls = 1 },
        .{ .src = "pub fn f() { let owned s: String = \"ab\" }", .calls = 1 },
        .{ .src = "pub fn f() { var owned s: String = \"ab\" }", .calls = 1 },
        .{ .src = "pub fn g(owned s: String);\npub fn f() { g(owned \"ab\") }", .calls = 1 },
        .{ .src = "pub struct B { owned name: String }\npub fn f() { let owned b = B { name: \"ab\" } }", .calls = 1 },
        .{ .src = "pub fn make() -> String;\npub fn f() { var owned s: String = make() s = \"cd\" }", .calls = 1 },
        .{ .src = "pub fn f(exclusive s: String) { s = \"cd\" }", .calls = 1 },
        .{ .src = "pub fn f(copy n: Int) { let owned s: String = match n { 0 => \"a\", _ => \"b\", } }", .calls = 2 },
    };
    for (cases, 0..) |c, i| {
        var e = try emitSource(c.src);
        defer e.deinit();
        if (e.bag.hasErrors()) {
            std.debug.print("case {d} was REFUSED:\n{s}\n", .{ i + 1, c.src });
            for (e.bag.list.items) |d| std.debug.print("  {s}\n", .{d.message});
            return error.ConversionRefused;
        }
        try expectContains(e.text, "func.func private @cell_string_from_str(!llvm.ptr {llvm.sret = !llvm.struct<(ptr, i64, i64)>}, !llvm.array<2 x i64>)\n");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, e.text, "@cell_string_from_str(!llvm.ptr"));
        try std.testing.expectEqual(c.calls, std.mem.count(u8, e.text, "call @cell_string_from_str("));
        try expectNoViewStoredIntoOwningSlot(e.text);
    }

    var arc = try emitSource("pub fn f() -> arc String { return \"ab\" }");
    defer arc.deinit();
    try expectDiagnosticContains(&arc.bag, "arc return type");
}

test "a view that reaches an owning slot unconverted is still refused, and says why" {
    const cases = [_][]const u8{
        "pub fn f() { let owned s = \"ab\" }",
        "pub fn f() -> Int { return match \"x\" { y => 1, } }",
    };
    for (cases) |src| {
        var e = try emitSource(src);
        defer e.deinit();
        try expectDiagnosticContains(&e.bag, "!llvm.struct<(ptr, i64)> where !llvm.struct<(ptr, i64, i64)> is expected");
        try expectDiagnosticContains(&e.bag, "hir.lower inserted no conversion here");
    }
}

test "an exclusive String destination is a pointer, and a literal there is refused" {
    // This backend used to ACCEPT it: `emitArg` spilled the 16-byte view to
    // an alloca and passed its address to a callee that reads a 24-byte
    // `cell_string_t` through it, while llvmemit.zig refused. The spill is
    // now guarded against the pointee, so the two backends agree.
    var e = try emitSource(
        \\pub fn g(exclusive s: String);
        \\pub fn f() { g(exclusive "ab") }
    );
    defer e.deinit();
    try expectDiagnosticContains(&e.bag, "!llvm.struct<(ptr, i64)> where !llvm.struct<(ptr, i64, i64)> is expected, in a call argument");
    try std.testing.expect(std.mem.indexOf(u8, e.text, "cell_string_from_str") == null);
}

test "every conversion position runs and computes the owned lengths" {
    // The same program and answer as llvmemit.zig's twin: 44.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub fn str_len(shared s: String) -> Int;
        \\pub fn str_from_int(copy v: Int) -> String;
        \\pub struct Tag { name: String }
        \\pub fn take(owned s: String) -> Int { return str_len(shared s) }
        \\pub fn make() -> String { return str_from_int(0) }
        \\pub fn label() -> String { return "ab" }
        \\pub fn pick(copy n: Int) -> String { return match n { 0 => make(), _ => "abcdefghi", } }
        \\pub fn main() {
        \\  let owned a: String = label()
        \\  let owned b: String = "abc"
        \\  var owned c: String = "abcd"
        \\  let owned t: Tag = Tag { name: "abcdef" }
        \\  var owned d: String = make()
        \\  d = "abcdefg"
        \\  let copy n = 1
        \\  let owned g: String = match n { 0 => make(), _ => "abcdefgh", }
        \\  let owned h: String = pick(copy n)
        \\  print_int(str_len(shared a) + str_len(shared b) + str_len(shared c) + take(owned "abcde")
        \\    + str_len(shared t.name) + str_len(shared d) + str_len(shared g) + str_len(shared h))
        \\}
    );
    defer e.deinit();
    if (e.bag.hasErrors()) {
        for (e.bag.list.items) |d| std.debug.print("  {s}\n", .{d.message});
        return error.Refused;
    }
    try expectNoViewStoredIntoOwningSlot(e.text);
    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("44\n", out);
}

test "the guard does not refuse a matching String or a borrowed aggregate" {
    // The other half. This backend's coercion happens after the guard has seen
    // the NATURAL value (see `paramPlacement`), and there is the borrow path:
    // `paramType` renders a borrow the ABI passes by pointer as `!llvm.ptr`
    // and `emitArg` hands over the slot. That is a deliberate ABI spelling,
    // not a conversion, and it must stay invisible to the guard.
    const cases = [_][]const u8{
        \\pub fn slen(shared s: String) -> Int;
        \\pub fn f() -> Int { return slen(shared "hi") }
        ,
        \\pub fn f() { let shared s: String = "ab" }
        ,
        \\pub fn make() -> String;
        \\pub fn f() { let owned s: String = make() }
        ,
        \\pub struct Buffer { copy len: Int }
        \\pub fn look(shared b: Buffer) { }
        \\pub fn f() { var owned buf = Buffer { len: 0 } look(shared buf) look(&buf) }
        ,
        \\pub struct Big { copy a: Int, copy b: Int, copy c: Int }
        \\pub fn make(copy n: Int) -> Big { return Big { a: n, b: n, c: n } }
        \\pub fn sum(copy v: Big) -> Int { return v.a + v.b + v.c }
        \\pub fn f() -> Int { return sum(copy make(copy 7)) }
        ,
    };
    for (cases, 0..) |src, i| {
        var e = try emitSource(src);
        defer e.deinit();
        if (e.bag.hasErrors()) {
            std.debug.print("case {d} was REFUSED:\n{s}\n", .{ i + 1, src });
            for (e.bag.list.items) |d| std.debug.print("  {s}\n", .{d.message});
            return error.LegitimateProgramRefused;
        }
    }
}

test "an owned String is read as the owning value it is, and viewed where a view is wanted" {
    // The twin of llvmemit.zig's test: `.ref` loads the slot's real type and
    // the view is a `string_view` node, never a prefix read.
    var e = try emitSource(
        \\pub fn make() -> String;
        \\pub fn peek(shared v: String) -> Int;
        \\pub fn f() -> Int {
        \\  let owned s: String = make()
        \\  return peek(shared s)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "llvm.load %0 : !llvm.ptr -> !llvm.struct<(ptr, i64, i64)>");
    try expectContains(e.text, "[0] : !llvm.struct<(ptr, i64, i64)>");
    try std.testing.expect(std.mem.indexOf(u8, e.text, "llvm.load %0 : !llvm.ptr -> !llvm.struct<(ptr, i64)>\n") == null);
}

test "a string pattern on an owned TEMPORARY is refused, never viewed" {
    var e = try emitSource(
        \\pub fn make() -> String;
        \\pub fn f() -> Int { return match make() { "a" => 1, _ => 0, } }
    );
    defer e.deinit();
    try expectDiagnosticContains(&e.bag, "!llvm.struct<(ptr, i64, i64)> where !llvm.struct<(ptr, i64)> is expected, in a string pattern's scrutinee");
}

test "owned String places, fields and exclusive borrows are viewed and matched correctly" {
    // The same program and answer as llvmemit.zig's twin. The exclusive
    // parameter arrives as an address, so its view dereferences first.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub fn str_from_int(copy v: Int) -> String;
        \\pub fn str_len(shared s: String) -> Int;
        \\pub struct Tag { owned name: String }
        \\pub fn classify(exclusive s: String) -> Int { return match s { "42" => 10, _ => 0, } }
        \\pub fn name_of(owned t: Tag) -> String { return t.name }
        \\pub fn main() {
        \\  var owned s: String = str_from_int(42)
        \\  let owned t: Tag = Tag { name: str_from_int(12345) }
        \\  let copy a = match s { "42" => 1, _ => 100, }
        \\  let owned n: String = name_of(Tag { name: str_from_int(678) })
        \\  print_int(a + classify(exclusive s) + str_len(shared s) + str_len(&s) + str_len(shared t.name) + str_len(shared n))
        \\}
    );
    defer e.deinit();
    if (e.bag.hasErrors()) {
        for (e.bag.list.items) |d| std.debug.print("  {s}\n", .{d.message});
        return error.Refused;
    }
    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("23\n", out);
}

test "String-valued matches and ifs get llvm.alloca slots and compute the right lengths" {
    // A memref cannot hold an !llvm.struct, so a String-valued match used to
    // emit `memref<!llvm.struct<...>>`, which mlir-opt rejects, and its slot
    // was the view whatever the arms produced. Both are fixed together: the
    // slot takes `e.own`'s representation and an aggregate slot is an
    // `llvm.alloca`. Same program and answer as llvmemit.zig's twin.
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub fn str_from_int(copy v: Int) -> String;
        \\pub fn str_len(shared s: String) -> Int;
        \\pub fn pick(copy n: Int) -> String {
        \\  return match n { 0 => str_from_int(7), _ => str_from_int(12345), }
        \\}
        \\pub fn main() {
        \\  let copy n = 1
        \\  let owned a: String = match n { 0 => str_from_int(1), _ => str_from_int(1234), }
        \\  let owned b: String = if n == 0 { str_from_int(1) } else { str_from_int(123) }
        \\  let owned c: String = pick(copy n)
        \\  let shared v: String = match n { 0 => "ab", _ => "abc", }
        \\  print_int(str_len(shared a) + str_len(shared b) + str_len(shared c) + str_len(shared v))
        \\}
    );
    defer e.deinit();
    if (e.bag.hasErrors()) {
        for (e.bag.list.items) |d| std.debug.print("  {s}\n", .{d.message});
        return error.Refused;
    }
    try std.testing.expect(std.mem.indexOf(u8, e.text, "memref<!llvm.struct") == null);
    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("15\n", out);
}

test "a declared String? is the owning 32-byte optional C declares" {
    // Twin of the llvmemit test: the sret pointee is the owning String
    // struct inside the optional, not the 16-byte view.
    var e = try emitSource(
        \\fn find() -> String?
        \\fn take(v: String?) -> Int
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    try expectContains(e.text, "func.func private @cell_find(!llvm.ptr {llvm.sret = !llvm.struct<(i8, !llvm.struct<(ptr, i64, i64)>)>})");
    try expectContains(e.text, "func.func private @cell_take(!llvm.ptr) -> i64");
}

test "an arc aggregate parameter is refused, never passed as the raw value" {
    const shapes = [_][]const u8{
        "pub fn h(arc v: [Int]) -> Int;",
        "pub fn h(arc v: Int?) -> Int;",
        "pub struct P { copy x: Int }\npub fn h(arc v: P) -> Int;",
        "pub fn h(arc v: Result<Int, Int32>) -> Int;",
        "pub fn g(arc v: [Int]) -> Int { return 1 }",
    };
    for (shapes) |src| {
        var e = try emitSource(src);
        defer e.deinit();
        if (!e.bag.hasErrors()) {
            std.debug.print("accepted:\n{s}\n", .{src});
            return error.TestUnexpectedResult;
        }
    }
}

test "labelled jumps lower through MLIR to the same answer the C backend prints" {
    // Same program as llvmemit's labelled-jump test: find(12) is 206 and
    // rows(4) is 12. A labelled jump that branched to the INNER loop's
    // blocks would print something else (find would keep scanning; rows
    // would add the 1000s).
    const gpa = std.testing.allocator;
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub fn find(copy target: Int) -> Int {
        \\  var found = 0
        \\  var i = 0
        \\  outer: while i < 10 {
        \\    i = i + 1
        \\    var j = 0
        \\    while j < 10 {
        \\      j = j + 1
        \\      if i * j == target {
        \\        found = i * 100 + j
        \\        break :outer
        \\      }
        \\    }
        \\  }
        \\  return found
        \\}
        \\pub fn rows(copy n: Int) -> Int {
        \\  var r = 0
        \\  var i = 0
        \\  outer: while i < n {
        \\    i = i + 1
        \\    var j = 0
        \\    while j < n {
        \\      j = j + 1
        \\      r = r + j
        \\      if j == 2 {
        \\        continue :outer
        \\      }
        \\    }
        \\    r = r + 1000
        \\  }
        \\  return r
        \\}
        \\pub fn main() {
        \\  print_int(find(copy 12) + rows(copy 4))
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    const out = try runThroughMlir(gpa, e.text);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("218\n", out);
}

test "each index reader is declared once as a private func" {
    var e = try emitSource(
        \\pub fn f(shared s: String, shared b: [Byte], shared n: [Int], shared w: [Int32], shared x: [Float], shared y: [Bool]) -> Int {
        \\  let copy a = s[0]
        \\  let copy c = b[0]
        \\  let copy d = n[0]
        \\  let copy g = w[0]
        \\  let copy h = x[0]
        \\  let copy k = y[0]
        \\  let copy m = n[1]
        \\  return 0
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    const decls = [_][]const u8{
        "func.func private @cell_str_byte_at(!llvm.array<2 x i64>, i64) -> i16\n",
        "func.func private @cell_bytes_at(!llvm.ptr, i64) -> i16\n",
        "func.func private @cell_list_i64_at(!llvm.ptr, i64) -> !llvm.array<2 x i64>\n",
        "func.func private @cell_list_i32_at(!llvm.ptr, i64) -> i64\n",
        "func.func private @cell_list_f64_at(!llvm.ptr, i64) -> !llvm.array<2 x i64>\n",
        "func.func private @cell_list_bool_at(!llvm.ptr, i64) -> i16\n",
    };
    for (decls) |d| {
        try expectContains(e.text, d);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, e.text, d));
    }
}

test "all six index readers run through mlir-opt, the runtime and a host" {
    var e = try emitSource(
        \\pub fn print_int(copy value: Int);
        \\pub fn host_ints() -> [Int];
        \\pub fn host_i32s() -> [Int32];
        \\pub fn host_floats() -> [Float];
        \\pub fn host_bools() -> [Bool];
        \\pub fn bytes_empty() -> owned [Byte];
        \\pub fn bytes_push(exclusive xs: [Byte], copy value: Byte);
        \\pub fn z(copy o: Int?) -> Int { return match o { Some(v) => v, None => 0, } }
        \\pub fn main() {
        \\  let owned ns = host_ints()
        \\  let owned ws = host_i32s()
        \\  let owned fs = host_floats()
        \\  let owned bs = host_bools()
        \\  var owned by = bytes_empty()
        \\  bytes_push(exclusive by, 72)
        \\  let owned s: String = "Hi"
        \\  let copy big: Int32 = 700
        \\  let copy a = z(ns[1]) + z(ns[3]) + z(ns[-1])
        \\  let copy b = match ws[1] { Some(v) => if v == big { 100 } else { 0 }, None => 0, }
        \\  let copy c = match fs[1] { Some(v) => if v == 0.25 { 200 } else { 0 }, None => 0, }
        \\  let copy d = match bs[1] { Some(v) => if v { 400 } else { 0 }, None => 0, }
        \\  let copy e = match by[0] { Some(_) => 1000, None => 0, }
        \\  let copy f = match s[1] { Some(_) => 3000, None => 0, }
        \\  let copy g = match "x"[1] { Some(_) => 0, None => 5000, }
        \\  print_int(a + b + c + d + e + f + g)
        \\}
    );
    defer e.deinit();
    try std.testing.expect(!e.bag.hasErrors());
    const out = try runThroughMlirHost(std.testing.allocator, e.text, "examples/ir_index_host.c");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("9740\n", out);
}

test "an owned String temporary and an arc list are refused as index bases in MLIR" {
    {
        var e = try emitSource(
            \\pub fn mk() -> String;
            \\pub fn f() -> Int { return match mk()[0] { Some(_) => 1, None => 0, } }
        );
        defer e.deinit();
        try std.testing.expect(e.bag.hasErrors());
    }
    {
        var e = try emitSource(
            \\pub fn f(arc xs: [Int]) -> Int { return match xs[0] { Some(v) => v, None => 0, } }
        );
        defer e.deinit();
        try std.testing.expect(e.bag.hasErrors());
    }
}

test "graph symbol metadata and internal linkage survive MLIR lowering and execution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "pub fn print_int(copy n: Int); fn hidden() -> Int { return 7 } fn main() { print_int(hidden()) }";
    var lex = lexer.Lexer.init(source, "graph.cell");
    const tokens = try lex.tokenizeAll(a);
    var p = parser.Parser.init(a, tokens.items, "graph.cell");
    var module = try p.parseModule();
    module.items[0].kind.fn_def.symbol = "cell_print_int";
    module.items[0].kind.fn_def.linkage = .internal;
    module.items[1].kind.fn_def.symbol = "cell_geo_hidden";
    module.items[1].kind.fn_def.linkage = .internal;
    module.items[2].kind.fn_def.linkage = .external;
    var bag: diag.Bag = .init(module.path, source);
    var lowered = try hir.lower(a, &module, &bag);
    var out: Io.Writer.Allocating = .init(a);
    try emitModule(a, &lowered, &out.writer, &bag);
    try std.testing.expect(!bag.hasErrors());
    try expectContains(out.written(), "func.func private @cell_geo_hidden(");
    try expectContains(out.written(), "attributes {llvm.linkage = #llvm.linkage<internal>}");
    try expectContains(out.written(), "call @cell_geo_hidden(");
    const output = try runThroughMlir(std.testing.allocator, out.written());
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("7\n", output);
}

test "MLIR integer bitwise and checked shifts execute every width and evaluate once" {
    var e = try emitSource(
        \\pub fn assert(copy value: Bool);
        \\pub fn println(shared value: String);
        \\pub fn count() -> Int { println("once") return 1 }
        \\pub fn main() {
        \\    let copy a: Int8 = -2
        \\    let copy b: UInt8 = 255
        \\    let copy c: Int16 = -2
        \\    let copy d: UInt16 = 65535
        \\    let copy e: Int32 = -2
        \\    let copy f: UInt32 = 4294967295
        \\    let copy g: Int = -2
        \\    let copy zero: UInt = 0
        \\    let copy h: UInt = ~zero
        \\    let copy byte: Byte = 255
        \\    let copy a_expected: Int8 = -1
        \\    assert((a >> 1) == a_expected)
        \\    let copy expect0: UInt8 = 127
        \\    assert((b >> 1) == expect0)
        \\    let copy c_expected: Int16 = -1
        \\    assert((c >> 1) == c_expected)
        \\    let copy expect1: UInt16 = 32767
        \\    assert((d >> 1) == expect1)
        \\    let copy e_expected: Int32 = -1
        \\    assert((e >> 1) == e_expected)
        \\    let copy expect2: UInt32 = 2147483647
        \\    assert((f >> 1) == expect2)
        \\    assert((g >> 1) == -1)
        \\    let copy expect3: UInt = 9223372036854775807
        \\    assert((h >> 1) == expect3)
        \\    let copy expect4: Byte = 1
        \\    assert((byte >> 7) == expect4)
        \\    let copy expect5: UInt8 = 254
        \\    assert((b << 1) == expect5)
        \\    let copy expect6: UInt16 = 65534
        \\    assert((d << 1) == expect6)
        \\    let copy expect7: UInt32 = 4294967294
        \\    assert((f << 1) == expect7)
        \\    assert((h << 1) == (h ^ 1))
        \\    let copy expect8: Int8 = 0
        \\    assert((a << 7) == expect8)
        \\    let copy expect9: Int16 = 0
        \\    assert((c << 15) == expect9)
        \\    let copy expect10: Int32 = 0
        \\    assert((e << 31) == expect10)
        \\    let copy expect11: Int = 0
        \\    assert((g << 63) == expect11)
        \\    let copy complement_a: Int8 = 1
        \\    assert((~a) == complement_a)
        \\    let copy complement_b: UInt8 = 0
        \\    assert((~b) == complement_b)
        \\    assert((b & b) == b)
        \\    assert((b | b) == b)
        \\    let copy expect12: UInt8 = 0
        \\    assert((b ^ b) == expect12)
        \\    let copy shifted: UInt8 = b << count()
        \\    let copy expect13: UInt8 = 254
        \\    assert(shifted == expect13)
        \\}
    );
    defer e.deinit();
    for (e.bag.list.items) |d| std.debug.print("diag line {d}: {s}\n", .{ d.span.start, d.message });
    try std.testing.expect(!e.bag.hasErrors());
    const output = try runThroughMlir(std.testing.allocator, e.text);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("once\n", output);
}

test "MLIR integer bitwise shifts reject dynamic negative and oversized counts" {
    const cases = [_][]const u8{
        \\pub fn main() { let copy value: UInt8 = 255 let copy count: Int8 = -1 let copy result = value << count }
        ,
        \\pub fn main() { let copy value: Int16 = -2 let copy count: UInt16 = 16 let copy result = value >> count }
        ,
        \\pub fn main() { let copy value: UInt = 1 let copy count: UInt = 64 let copy result = value << count }
        ,
        \\pub fn main() { let copy value: Int = -2 let copy count: Int = -1 let copy result = value >> count }
        ,
    };
    for (cases) |source| {
        var e = try emitSource(source);
        defer e.deinit();
        try std.testing.expect(!e.bag.hasErrors());
        const output = try runThroughMlirHostExit(std.testing.allocator, e.text, null, 134, "integer shift: count out of range");
        defer std.testing.allocator.free(output);
        try std.testing.expectEqualStrings("", output);
    }
}

test "MLIR integer division panics on a zero divisor and an unrepresentable quotient" {
    const cases = [_]struct { op: []const u8, left: []const u8, right: []const u8, ty: []const u8, panic: []const u8 }{
        .{ .op = "/", .left = "7", .right = "0", .ty = "Int", .panic = "integer division by zero" },
        .{ .op = "%", .left = "7", .right = "0", .ty = "UInt8", .panic = "integer division by zero" },
        .{ .op = "/", .left = "-128", .right = "-1", .ty = "Int8", .panic = "integer division: result out of range" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "pub fn main() {{ let copy a: {s} = {s} let copy b: {s} = {s} let copy c = a {s} b }}", .{ case.ty, case.left, case.ty, case.right, case.op });
        defer std.testing.allocator.free(source);
        var e = try emitSource(source);
        defer e.deinit();
        try std.testing.expect(!e.bag.hasErrors());
        const output = try runThroughMlirHostExit(std.testing.allocator, e.text, null, 134, case.panic);
        defer std.testing.allocator.free(output);
        try std.testing.expectEqualStrings("", output);
    }
}
