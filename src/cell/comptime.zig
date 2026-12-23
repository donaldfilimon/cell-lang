//! Compile-time evaluation: `comptime expr`, `comptime { }` and module `const`.
//!
//! `foldModule` runs once per module, after it type checks. It evaluates every
//! forced expression and replaces it in the AST with a `constant` node that
//! carries its value and its type. Borrow checking comes after, so it sees a
//! constant where one is used, and gets the forced expressions separately.
//! `program.compose` and all three backends therefore only ever see the finished
//! value. None of them evaluates anything, so none can disagree about the answer.
//!
//! It also makes the instances of functions with `comptime` parameters
//! (`generic.zig`) and points each call at its own.
//!
//! A forced expression that cannot be evaluated is an error at the operation
//! that failed. It is never left behind to run at run time.
//!
//! The evaluator reads checked source, so it does not check types again. Every
//! value carries its own type, and a literal takes its type by the rule
//! `typecheck.checkExprIn` uses: the destination's integer type, else `Int`.
//! Arithmetic matches the runtime helpers in `cell_rt.c`: a result outside the
//! operand's type is an error here where it is a panic there.
//!
//! A scalar result becomes a `constant` node. Any other becomes a generated
//! function that returns it as a literal, and the site calls that function: the
//! declared return type settles what `None`, `[]` and `Ok` are, and each call
//! makes a fresh owner, so two uses can never share memory. The checker asks for
//! `meta.instantiate` wherever such a call would create an owner.
//!
//! Aggregates are plain values here. A write copies what it changes, so a value
//! already read elsewhere never changes, and an `exclusive` argument is copied
//! back when the call returns. Borrow checking of the same source is what makes
//! that the same as writing through the pointer.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");
const typecheck = @import("typecheck.zig");
const generic = @import("generic.zig");

const Type = types.Type;
const Checker = typecheck.Checker;

/// Work one forced expression may do, nested calls included.
pub const Limits = struct {
    /// Loop iterations after the first, over every loop together.
    branches: u32 = 1000,
    operations: u32 = 1_000_000,
    /// Calls in progress at once.
    frames: u32 = 256,
    /// Expressions in progress at once, over every call. This guards the
    /// compiler's own stack, which each of them uses.
    nesting: u32 = 4096,
    memory: usize = 64 << 20,
    /// Copies of templates made while folding one module, and how many may
    /// each need the next.
    instances: u32 = 10_000,
    instance_depth: u32 = 256,
    value_depth: u32 = 64,
};

pub const Value = union(enum) {
    unit,
    int: struct { ty: Type, v: i128 },
    float: struct { ty: Type, v: f64 },
    boolean: bool,
    /// `enum_name` is the checker's canonical one.
    variant: Checker.Variant,
    string: []const u8,
    /// `name` is the checker's canonical one; fields are in declared order.
    structure: struct { name: []const u8, fields: []const FieldValue },
    optional: struct { ty: Type, payload: ?*const Value },
    result: struct { ty: Type, ok: bool, payload: *const Value },
    list: struct { ty: Type, items: []const Value },

    const FieldValue = struct { name: []const u8, value: Value };

    fn isScalar(self: Value) bool {
        return switch (self) {
            .unit, .int, .float, .boolean, .variant => true,
            .string, .structure, .optional, .result, .list => false,
        };
    }

    /// Copy everything but the types, which outlive the evaluation.
    fn persist(self: Value, arena: std.mem.Allocator) Error!Value {
        switch (self) {
            .unit, .int, .float, .boolean, .variant => return self,
            .string => |bytes| return .{ .string = try arena.dupe(u8, bytes) },
            .structure => |s| {
                const fields = try arena.dupe(FieldValue, s.fields);
                for (fields) |*f| f.value = try f.value.persist(arena);
                return .{ .structure = .{ .name = s.name, .fields = fields } };
            },
            .optional => |o| return .{ .optional = .{ .ty = o.ty, .payload = if (o.payload) |payload| try boxed(arena, try payload.persist(arena)) else null } },
            .result => |r| return .{ .result = .{ .ty = r.ty, .ok = r.ok, .payload = try boxed(arena, try r.payload.persist(arena)) } },
            .list => |l| {
                const items = try arena.dupe(Value, l.items);
                for (items) |*item| item.* = try item.persist(arena);
                return .{ .list = .{ .ty = l.ty, .items = items } };
            },
        }
    }

    fn typeOf(self: Value) Type {
        return switch (self) {
            .unit => types.t_unit,
            .int => |i| i.ty,
            .float => |f| f.ty,
            .boolean => types.t_bool,
            .variant => |v| .{ .enum_type = v.enum_name },
            .string => types.t_string,
            .structure => |s| .{ .struct_type = s.name },
            inline .optional, .result, .list => |v| v.ty,
        };
    }

    /// Scalars and strings only; `binary` refuses the rest.
    fn eql(a: Value, b: Value) bool {
        return switch (a) {
            .unit => true,
            .int => |i| i.v == b.int.v,
            .float => |f| f.v == b.float.v,
            .boolean => |v| v == b.boolean,
            .variant => |v| v.value == b.variant.value,
            .string => |v| std.mem.eql(u8, v, b.string),
            .structure, .optional, .result, .list => unreachable,
        };
    }
};

fn boxed(arena: std.mem.Allocator, v: Value) Error!*const Value {
    const out = try arena.create(Value);
    out.* = v;
    return out;
}

/// A name bound around a forced expression.
const Name = struct {
    name: []const u8,
    /// What a `comptime let` stands for; null for a run-time name.
    value: ?ast.Expr.Kind = null,
    /// Its value failed, which is reported.
    failed: bool = false,

    /// The innermost binding of `name`, which hides the others.
    fn find(names: []const Name, name: []const u8) ?Name {
        var i = names.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, names[i].name, name)) return names[i];
        }
        return null;
    }
};

const Local = struct { name: []const u8, value: Value };

const Frame = struct {
    /// The module whose names this frame resolves.
    context: *Checker,
    /// First local that belongs to this frame.
    base: usize,
    /// What this call or constant is, for the notes under an error.
    label: []const u8,
    call: ast.Span,
    /// The calling module, which `call` points into.
    caller: *Checker,
    ret: Type,
};

/// How a statement ended.
const Flow = union(enum) {
    next,
    ret: Value,
    /// Null for the innermost loop.
    brk: ?[]const u8,
    cont: ?[]const u8,
};

const Failed = error{EvaluationFailed};
pub const Error = std.mem.Allocator.Error;
const EvalError = Error || Failed;

const Evaluator = struct {
    /// Receives diagnostics; the module that contains the forced expression.
    home: *Checker,
    folder: *Folder,
    memory: *std.heap.ArenaAllocator,
    arena: std.mem.Allocator,
    limits: Limits,
    /// Names bound at run time around the forced expression.
    runtime: []const Name,
    site: ast.Span,
    locals: std.ArrayList(Local) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    /// Constants being evaluated, to refuse a cycle.
    pending: std.ArrayList(*const ast.ConstDef) = .empty,
    /// Constants already evaluated by this request.
    constants: std.hash_map.Auto(*const ast.ConstDef, Value) = .empty,
    /// Set by a jump inside an expression, picked up by the statement around it.
    flow: ?Flow = null,
    branches: u32 = 0,
    operations: u32 = 0,
    nesting: u32 = 0,

    /// A legal evaluation can nest deeper than the caller's stack allows. A
    /// debug build was measured at up to 14 KiB for each nested expression,
    /// so `Limits.nesting` needs about 57 MiB. Unused pages cost nothing.
    fn runOnOwnStack(self: *Evaluator, body: *const ast.Expr, want: ?Type, def: ?*const ast.ConstDef) EvalError!Value {
        var result: EvalError!Value = error.OutOfMemory;
        const Entry = struct {
            fn main(out: *EvalError!Value, evaluator: *Evaluator, b: *const ast.Expr, w: ?Type, d: ?*const ast.ConstDef) void {
                out.* = evaluator.run(b, w, d);
            }
        };
        const thread = std.Thread.spawn(.{ .stack_size = 128 << 20 }, Entry.main, .{ &result, self, body, want, def }) catch return error.OutOfMemory;
        thread.join();
        return result;
    }

    fn run(self: *Evaluator, body: *const ast.Expr, want: ?Type, def: ?*const ast.ConstDef) EvalError!Value {
        try self.frames.append(self.arena, .{
            .context = self.home,
            .base = 0,
            .label = "",
            .call = self.site,
            .caller = self.home,
            .ret = types.t_unknown,
        });
        if (def) |d| try self.pending.append(self.arena, d);
        return self.coerce(try self.value(body, want), want);
    }

    fn frame(self: *const Evaluator) *const Frame {
        return &self.frames.items[self.frames.items.len - 1];
    }

    /// A span in another module needs that module's path and text to print.
    fn locate(context: *const Checker, span: ast.Span) ast.Span {
        var result = span;
        if (result.path == null) result.path = context.diagnostics.path;
        if (result.source == null) result.source = context.diagnostics.source;
        return result;
    }

    fn fail(self: *Evaluator, span: ast.Span, comptime fmt: []const u8, args: anytype) EvalError {
        const bag = &self.home.diagnostics;
        const gpa = self.home.allocator;
        const keep = self.home.messageArena();
        try bag.err(gpa, locate(self.frame().context, span), try std.fmt.allocPrint(keep, fmt, args));
        // Innermost calls say what went wrong. The outermost is the site.
        const shown = 8;
        const calls = self.frames.items.len - 1;
        for (0..@min(calls, shown)) |i| {
            const f = self.frames.items[self.frames.items.len - 1 - i];
            try bag.note(gpa, locate(f.caller, f.call), try std.fmt.allocPrint(keep, "in {s}", .{f.label}));
        }
        if (calls > shown) {
            try bag.note(gpa, locate(self.home, self.site), try std.fmt.allocPrint(keep, "{d} more calls are not shown", .{calls - shown}));
        }
        if (calls > 0 or span.start != self.site.start) {
            try bag.note(gpa, locate(self.home, self.site), "evaluation at compile time starts here");
        }
        return error.EvaluationFailed;
    }

    fn step(self: *Evaluator, span: ast.Span) EvalError!void {
        if (self.operations == self.limits.operations) {
            return self.fail(span, "compile-time evaluation exceeded {d} operations", .{self.limits.operations});
        }
        self.operations += 1;
        // Growth is bounded by the operations between checks.
        if (self.operations % 256 == 0 and self.memory.queryCapacity() > self.limits.memory) {
            return self.fail(span, "compile-time evaluation exceeded {d} bytes of memory", .{self.limits.memory});
        }
    }

    fn typeName(self: *Evaluator, ty: Type) Error![]const u8 {
        return types.name(self.arena, ty);
    }

    // -- names --------------------------------------------------------------

    fn local(self: *Evaluator, name: []const u8) ?*Local {
        var i = self.locals.items.len;
        while (i > self.frame().base) {
            i -= 1;
            if (std.mem.eql(u8, self.locals.items[i].name, name)) return &self.locals.items[i];
        }
        return null;
    }

    fn bind(self: *Evaluator, name: []const u8, v: Value) Error!void {
        try self.locals.append(self.arena, .{ .name = name, .value = v });
    }

    fn isRuntimeName(self: *const Evaluator, name: []const u8) bool {
        if (self.frames.items.len != 1) return false;
        return Name.find(self.runtime, name) != null;
    }

    fn constant(self: *Evaluator, context: *Checker, def: *const ast.ConstDef, span: ast.Span) EvalError!Value {
        if (def.value.kind == .constant) return fromConstant(def.value.kind.constant);
        for (self.pending.items) |p| {
            if (p == def) return self.fail(span, "constant '{s}' depends on itself", .{def.name});
        }
        if (self.constants.get(def)) |v| return v;
        const label = try std.fmt.allocPrint(self.home.messageArena(), "constant '{s}'", .{def.name});
        const expected: ?Type = if (def.ty) |*ty| try context.resolveTypeQuiet(ty) else null;
        try self.pending.append(self.arena, def);
        defer _ = self.pending.pop();
        try self.enter(context, label, span, types.t_unknown);
        defer self.leave();
        const v = try self.coerce(try self.value(&def.value, expected), expected);
        try self.constants.put(self.arena, def, v);
        return v;
    }

    fn enter(self: *Evaluator, context: *Checker, label: []const u8, at: ast.Span, ret: Type) EvalError!void {
        if (self.frames.items.len > self.limits.frames) {
            return self.fail(at, "compile-time evaluation exceeded {d} calls in progress", .{self.limits.frames});
        }
        try self.frames.append(self.arena, .{
            .context = context,
            .base = self.locals.items.len,
            .label = label,
            .call = at,
            .caller = self.frame().context,
            .ret = ret,
        });
    }

    fn leave(self: *Evaluator) void {
        const f = self.frames.pop().?;
        self.locals.shrinkRetainingCapacity(f.base);
    }

    // -- expressions --------------------------------------------------------

    /// Evaluate where only a value makes sense. A jump out of an operand
    /// (`1 + { return 2 }`) is refused rather than half-applied.
    fn value(self: *Evaluator, e: *const ast.Expr, expected: ?Type) EvalError!Value {
        const v = try self.expr(e, expected);
        if (self.flow != null) return self.fail(e.span, "a jump inside a value cannot be evaluated at compile time", .{});
        return v;
    }

    /// Null when evaluating `e` jumped away, as in `let x = if c { return 1 } else { 2 }`.
    fn valueOrJump(self: *Evaluator, e: *const ast.Expr, expected: ?Type) EvalError!?Value {
        const v = try self.expr(e, expected);
        return if (self.flow == null) v else null;
    }

    fn takeJump(self: *Evaluator) Flow {
        defer self.flow = null;
        return self.flow.?;
    }

    /// The result is meaningless while `flow` is set; the caller must check.
    fn expr(self: *Evaluator, e: *const ast.Expr, expected: ?Type) EvalError!Value {
        try self.step(e.span);
        if (self.nesting == self.limits.nesting) {
            return self.fail(e.span, "compile-time evaluation exceeded {d} nested expressions", .{self.limits.nesting});
        }
        self.nesting += 1;
        defer self.nesting -= 1;
        if (e.integerLiteral()) |n| {
            const want = expected orelse types.t_int;
            return .{ .int = .{ .ty = if (want.integerBits() != null) want else types.t_int, .v = n } };
        }
        switch (e.kind) {
            .int => unreachable, // integerLiteral covers it
            .float => |v| return .{ .float = .{ .ty = types.t_float, .v = v } },
            .bool => |v| return .{ .boolean = v },
            .constant => |c| return fromConstant(c),
            .comptime_expr => |c| return self.expr(c.value, expected),
            .annotated => |a| {
                const v = try self.expr(a.value, expected);
                if (a.ownership == .exclusive and !v.isScalar()) return self.fail(e.span, no_exclusive, .{});
                return v;
            },
            .ident => |name| {
                if (self.local(name)) |l| return l.value;
                if (self.isRuntimeName(name)) {
                    return self.fail(e.span, "'{s}' is a runtime value and cannot be used at compile time", .{name});
                }
                const context = self.frame().context;
                if (context.findConst(name)) |def| return self.constant(context, def, e.span);
                return self.fail(e.span, "'{s}' has no value at compile time", .{name});
            },
            .field => |f| return self.field(e, f.base, f.name),
            .call => |c| return self.call(e, c.callee, c.args),
            .binary => |b| return self.binary(e.span, b.op, b.left, b.right),
            .unary => |u| return self.unary(e.span, u.op, u.operand),
            .block => |stmts| {
                const mark = self.locals.items.len;
                defer self.locals.shrinkRetainingCapacity(mark);
                if (stmts.len == 0) return .unit;
                for (stmts[0 .. stmts.len - 1]) |*s| {
                    const flow = try self.stmt(s);
                    if (flow != .next) {
                        self.flow = flow;
                        return .unit;
                    }
                }
                const last = &stmts[stmts.len - 1];
                if (last.kind == .expr) return self.expr(&last.kind.expr, null);
                const flow = try self.stmt(last);
                if (flow != .next) self.flow = flow;
                return .unit;
            },
            .if_expr => |i| {
                const taken = (try self.value(i.cond, null)).boolean;
                if (taken) {
                    const v = try self.expr(i.then_body, null);
                    // Without an else the checker types the whole as unit.
                    return if (i.else_body == null) .unit else v;
                }
                return if (i.else_body) |other| self.expr(other, null) else .unit;
            },
            .match_expr => |m| {
                const subject = try self.value(m.scrutinee, null);
                for (m.arms) |*arm| {
                    const mark = self.locals.items.len;
                    defer self.locals.shrinkRetainingCapacity(mark);
                    if (!try self.matches(&arm.pattern, subject)) continue;
                    if (arm.guard) |g| if (!(try self.value(g, null)).boolean) continue;
                    return self.expr(arm.body, null);
                }
                return self.fail(e.span, "no match arm accepts this value", .{});
            },
            .type_value => return self.fail(e.span, "a type is not a value", .{}),
            .string => |bytes| return .{ .string = bytes },
            .index => |ix| return self.index(ix.base, ix.index),
            .struct_lit => |sl| return self.structure(e.span, sl.name, sl.fields),
            .list_lit => |items| return self.list(items),
            .wrap => |w| return self.wrap(w.ctor, w.operand, expected),
        }
    }

    // -- aggregates ---------------------------------------------------------

    const no_exclusive = "an exclusive borrow of this value can only be a call argument at compile time";

    /// Types must outlive the evaluation, because its result carries them.
    fn typePtr(self: *Evaluator, ty: Type) Error!*const Type {
        const out = try self.folder.arena.create(Type);
        out.* = ty;
        return out;
    }

    fn structure(self: *Evaluator, span: ast.Span, name: []const u8, inits: []const ast.FieldInit) EvalError!Value {
        const context = self.frame().context;
        const ty = try context.resolveTypeQuiet(&.{ .name = name });
        const owner = context.structContext(ty.struct_type).?;
        const def = owner.structs.get(ty.struct_type).?;
        const values = try self.arena.alloc(?Value, def.fields.len);
        @memset(values, null);
        // Written order decides evaluation, declared order the layout.
        for (inits) |*init| for (def.fields, values) |*declared, *out| {
            if (!std.mem.eql(u8, declared.name, init.name)) continue;
            if (Checker.isArcField(declared)) return self.fail(init.span, "an 'arc' field has no compile-time value", .{});
            const want = try owner.resolveTypeQuiet(&declared.ty);
            out.* = try self.coerce(try self.value(&init.value, want), want);
        };
        const fields = try self.arena.alloc(Value.FieldValue, def.fields.len);
        for (def.fields, values, fields) |declared, v, *out| {
            out.* = .{ .name = declared.name, .value = v orelse return self.fail(span, "field '{s}' has no value", .{declared.name}) };
        }
        return .{ .structure = .{ .name = ty.struct_type, .fields = fields } };
    }

    fn list(self: *Evaluator, inits: []const ast.Expr) EvalError!Value {
        const items = try self.arena.alloc(Value, inits.len);
        var elem = types.t_unknown;
        for (inits, items) |*init, *out| {
            out.* = try self.value(init, null);
            if (!isComplete(elem)) elem = out.typeOf();
        }
        for (items) |*item| item.* = try self.coerce(item.*, elem);
        return .{ .list = .{ .ty = .{ .list = try self.typePtr(elem) }, .items = items } };
    }

    /// Read like the runtime helpers do: `None` past either end.
    fn index(self: *Evaluator, base: *const ast.Expr, at: *const ast.Expr) EvalError!Value {
        const from = try self.value(base, null);
        const position = std.math.cast(usize, (try self.value(at, null)).int.v);
        const found: ?Value, const elem: *const Type = switch (from) {
            .string => |bytes| .{
                if (position) |i| (if (i < bytes.len) .{ .int = .{ .ty = types.t_byte, .v = bytes[i] } } else null) else null,
                &types.t_byte,
            },
            .list => |l| .{ if (position) |i| (if (i < l.items.len) l.items[i] else null) else null, l.ty.list },
            else => unreachable, // the checker indexes nothing else
        };
        return .{ .optional = .{ .ty = .{ .optional = elem }, .payload = if (found) |v| try boxed(self.arena, v) else null } };
    }

    /// The payload takes its type from the destination, as in the checker.
    fn wrap(self: *Evaluator, ctor: ast.Ctor, operand: ?*const ast.Expr, expected: ?Type) EvalError!Value {
        const want = expected orelse types.t_unknown;
        const inner: ?Type = switch (ctor) {
            .some => if (want == .optional) want.optional.* else null,
            .ok => if (want == .result) want.result.ok.* else null,
            .err => if (want == .result) want.result.err.* else null,
            .none => null,
        };
        const payload = if (operand) |o| try self.coerce(try self.value(o, inner), inner) else null;
        switch (ctor) {
            .some, .none => {
                const elem = if (payload) |v| v.typeOf() else types.t_unknown;
                const v: Value = .{ .optional = .{
                    .ty = .{ .optional = try self.typePtr(elem) },
                    .payload = if (payload) |p| try boxed(self.arena, p) else null,
                } };
                return self.coerce(v, expected);
            },
            .ok, .err => {
                const known = try self.typePtr(payload.?.typeOf());
                const v: Value = .{ .result = .{
                    .ty = .{ .result = if (ctor == .ok) .{ .ok = known, .err = &types.t_unknown } else .{ .ok = &types.t_unknown, .err = known } },
                    .ok = ctor == .ok,
                    .payload = try boxed(self.arena, payload.?),
                } };
                return self.coerce(v, expected);
            },
        }
    }

    /// Give a value the type of where it goes: round an accepted `Float`
    /// literal to a `Float32` slot, and complete `None`, `[]`, `Ok` and `Err`.
    fn coerce(self: *Evaluator, v: Value, want: ?Type) Error!Value {
        const ty = want orelse return v;
        switch (v) {
            .float => |f| if (ty == .float32 and f.ty == .float) {
                return .{ .float = .{ .ty = ty, .v = @as(f32, @floatCast(f.v)) } };
            },
            .optional => |o| if (ty == .optional and isComplete(ty)) {
                const payload = if (o.payload) |p| try boxed(self.arena, try self.coerce(p.*, ty.optional.*)) else null;
                return .{ .optional = .{ .ty = ty, .payload = payload } };
            },
            .result => |r| if (ty == .result and isComplete(ty)) {
                const side = if (r.ok) ty.result.ok else ty.result.err;
                return .{ .result = .{ .ty = ty, .ok = r.ok, .payload = try boxed(self.arena, try self.coerce(r.payload.*, side.*)) } };
            },
            // A complete list already has complete items.
            .list => |l| if (ty == .list and isComplete(ty) and !isComplete(l.ty)) {
                const items = try self.arena.alloc(Value, l.items.len);
                for (l.items, items) |item, *out| out.* = try self.coerce(item, ty.list.*);
                return .{ .list = .{ .ty = ty, .items = items } };
            },
            else => {},
        }
        return v;
    }

    // -- places -------------------------------------------------------------

    /// The place an `exclusive` argument names: a local or a field of one.
    fn placeOf(self: *Evaluator, arg: *const ast.Expr) ?*const ast.Expr {
        var e = arg;
        while (true) switch (e.kind) {
            .annotated => |a| e = a.value,
            .unary => |u| if (u.op == .ref_exclusive or u.op == .ref_shared) {
                e = u.operand;
            } else return null,
            else => break,
        };
        return if (self.local(ast.rootName(e) orelse return null) != null) e else null;
    }

    fn read(self: *Evaluator, place: *const ast.Expr) Value {
        return switch (place.kind) {
            .ident => |name| self.local(name).?.value,
            .annotated => |a| self.read(a.value),
            .field => |f| fieldOf(self.read(f.base), f.name),
            else => unreachable, // `ast.rootName` accepts no other shape
        };
    }

    /// Write to a local or a field of one. Copies the fields it goes through.
    fn write(self: *Evaluator, place: *const ast.Expr, v: Value) Error!void {
        switch (place.kind) {
            .ident => |name| self.local(name).?.value = v,
            .annotated => |a| try self.write(a.value, v),
            .field => |f| {
                const base = self.read(f.base).structure;
                const fields = try self.arena.dupe(Value.FieldValue, base.fields);
                for (fields) |*part| if (std.mem.eql(u8, part.name, f.name)) {
                    part.value = v;
                };
                try self.write(f.base, .{ .structure = .{ .name = base.name, .fields = fields } });
            },
            else => unreachable,
        }
    }

    fn fieldOf(v: Value, name: []const u8) Value {
        for (v.structure.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        unreachable; // the checker knows every field
    }

    fn matches(self: *Evaluator, p: *const ast.Pattern, subject: Value) EvalError!bool {
        return switch (p.kind) {
            .wildcard => true,
            .binding => |name| blk: {
                try self.bind(name, subject);
                break :blk true;
            },
            .enum_variant => |v| std.mem.eql(u8, v.variant, subject.variant.name),
            .int => |n| subject.int.v == n,
            .float => |v| subject.float.v == v,
            .bool => |v| subject.boolean == v,
            .string => |bytes| std.mem.eql(u8, subject.string, bytes),
            .wrap_pattern => |w| blk: {
                const payload: ?*const Value = switch (w.ctor) {
                    .some, .none => subject.optional.payload,
                    .ok, .err => subject.result.payload,
                };
                const hit = switch (w.ctor) {
                    .some => payload != null,
                    .none => payload == null,
                    .ok => subject.result.ok,
                    .err => !subject.result.ok,
                };
                if (hit) if (w.binding) |name| try self.bind(name, payload.?.*);
                break :blk hit;
            },
        };
    }

    fn field(self: *Evaluator, e: *const ast.Expr, base: *const ast.Expr, name: []const u8) EvalError!Value {
        const context = self.frame().context;
        const root = ast.rootName(base) orelse return fieldOf(try self.value(base, null), name);
        if (self.local(root) == null and !self.isRuntimeName(root)) {
            // Same order as `typecheck.checkField`: `module.item`,
            // `module.Enum.Variant`, then `Enum.Variant`.
            if (base.kind == .ident) {
                if (context.importedContext(root)) |other| {
                    const def = other.findConst(name) orelse
                        return self.fail(e.span, "'{s}.{s}' has no value at compile time", .{ root, name });
                    return self.constant(other, def, e.span);
                }
                if (try context.enumVariant(root, name)) |v| return .{ .variant = v };
            } else if (base.kind == .field and base.kind.field.base.kind == .ident) {
                if (context.importedContext(root)) |other| {
                    if (try other.enumVariant(base.kind.field.name, name)) |v| return .{ .variant = v };
                }
            }
        }
        if (self.local(root) == null and self.isRuntimeName(root)) {
            return self.fail(e.span, "'{s}' is a runtime value and cannot be used at compile time", .{root});
        }
        return fieldOf(try self.value(base, null), name);
    }

    /// An `exclusive` argument to copy back: which parameter, and to where.
    const Loan = struct { param: usize, place: *const ast.Expr };

    fn argument(self: *Evaluator, arg: *const ast.Expr, param: ast.Param, number: usize, want: Type, loans: *std.ArrayList(Loan)) EvalError!Value {
        const exclusive = param.ownership == .exclusive or (param.ty == .ref and param.ty.ref.ownership == .exclusive);
        if (exclusive) if (self.placeOf(arg)) |place| {
            const v = self.read(place);
            // A scalar goes by value on every backend.
            if (v.isScalar()) return v;
            if (v != .structure and v != .string) {
                return self.fail(arg.span, "an 'exclusive' argument of type {s} cannot be passed at compile time", .{try self.typeName(want)});
            }
            try loans.append(self.arena, .{ .param = number, .place = place });
            return v;
        };
        return self.coerce(try self.value(arg, want), want);
    }

    fn call(self: *Evaluator, e: *const ast.Expr, callee: *const ast.Expr, args: []const ast.Expr) EvalError!Value {
        const here = self.frame().context;
        var target = callee;
        while (target.kind == .annotated) target = target.kind.annotated.value;
        const context: *Checker, const name: []const u8 = switch (target.kind) {
            .ident => |n| .{ here, n },
            .field => |f| if (f.base.kind == .ident and here.importedContext(f.base.kind.ident) != null)
                .{ here.importedContext(f.base.kind.ident).?, f.name }
            else
                return self.fail(e.span, "this call cannot be evaluated at compile time", .{}),
            else => return self.fail(e.span, "this call cannot be evaluated at compile time", .{}),
        };
        const def = context.findFunction(name) orelse
            return self.fail(e.span, "'{s}' cannot be called at compile time", .{name});
        if (context.is_compiler) return self.intrinsic(e.span, name, args);
        if (generic.isTemplate(def)) return self.templateCall(e.span, .{ .owner = context, .def = def }, args);
        // Arguments belong to the caller, left to right, before the new frame.
        const values = try self.arena.alloc(Value, args.len);
        var loans: std.ArrayList(Loan) = .empty;
        for (args, def.params, values, 0..) |*arg, param, *out, i| {
            out.* = try self.argument(arg, param, i, try context.resolveTypeQuiet(&param.ty), &loans);
        }
        return self.invoke(e.span, context, def, name, values, loans.items);
    }

    /// Compile-time arguments are evaluated in place among the others, then
    /// the instance runs with what is left.
    fn templateCall(self: *Evaluator, span: ast.Span, template: Checker.Template, args: []const ast.Expr) EvalError!Value {
        const here = self.frame().context;
        const keep = template.owner.module.?.allocator;
        var bindings: std.ArrayList(generic.Binding) = .empty;
        var values: std.ArrayList(Value) = .empty;
        var loans: std.ArrayList(Loan) = .empty;
        for (template.def.params, args) |p, *arg| {
            if (arg.kind == .type_value) {
                try bindings.append(self.arena, .{ .name = p.name, .value = .{ .type = try here.translate(template.owner, arg.kind.type_value) } });
                continue;
            }
            const substitution: generic.Substitution = .{ .arena = self.arena, .bindings = bindings.items };
            const written = try substitution.typeExpr(p.ty);
            const want = try template.owner.resolveTypeQuiet(&written);
            const v = try self.argument(arg, p, values.items.len, want, &loans);
            if (p.is_comptime) {
                try bindings.append(self.arena, .{ .name = p.name, .value = .{ .constant = try toConstant(keep, v) } });
            } else try values.append(self.arena, v);
        }
        const caller = self.folder.checker;
        self.folder.checker = here;
        defer self.folder.checker = caller;
        const before = self.folder.failures;
        const def = try self.folder.instantiate(template, bindings.items, span) orelse {
            // Already reported; `evaluate` counts this failure once.
            self.folder.failures = before;
            return error.EvaluationFailed;
        };
        return self.invoke(span, template.owner, def, template.def.name, values.items, loans.items);
    }

    fn invoke(self: *Evaluator, span: ast.Span, context: *Checker, def: *const ast.FnDef, name: []const u8, values: []const Value, loans: []const Loan) EvalError!Value {
        const body = def.body orelse
            return self.fail(span, "'{s}' is an external function and cannot run at compile time", .{name});
        const label = try std.fmt.allocPrint(self.arena, "this call to '{s}'", .{name});
        const ret = if (def.return_type) |*ty| try context.resolveTypeQuiet(ty) else types.t_unit;
        try self.enter(context, label, span, ret);
        for (def.params, values) |param, v| try self.bind(param.name, v);
        const result: Value = for (body) |*s| {
            switch (try self.stmt(s)) {
                .next => {},
                .ret => |v| break v,
                .brk, .cont => unreachable, // the checker refuses a jump outside a loop
            }
        } else .unit;
        const base = self.frame().base;
        const changed = try self.arena.alloc(Value, loans.len);
        for (loans, changed) |loan, *out| out.* = self.locals.items[base + loan.param].value;
        // Places belong to the caller's frame.
        self.leave();
        for (loans, changed) |loan, v| try self.write(loan.place, v);
        return result;
    }

    /// The functions `stdlib/meta.cell` declares.
    fn intrinsic(self: *Evaluator, span: ast.Span, name: []const u8, args: []const ast.Expr) EvalError!Value {
        if (std.mem.eql(u8, name, "set_eval_branch_quota")) {
            const count = (try self.value(&args[0], types.t_int)).int.v;
            const quota = std.math.cast(u32, count) orelse
                return self.fail(args[0].span, "a branch quota must be in 0..{d}, found {d}", .{ std.math.maxInt(u32), count });
            self.limits.branches = @max(self.limits.branches, quota);
            return .unit;
        }
        // The checker made sure of what it is given.
        if (std.mem.eql(u8, name, "instantiate")) return self.value(&args[0], null);
        return self.fail(span, "the compiler has no intrinsic 'meta.{s}'", .{name});
    }

    fn unary(self: *Evaluator, span: ast.Span, op: ast.UnaryOp, operand: *const ast.Expr) EvalError!Value {
        const v = try self.value(operand, null);
        return switch (op) {
            .ref_shared => v,
            .ref_exclusive => if (v.isScalar()) v else self.fail(span, no_exclusive, .{}),
            .not => .{ .boolean = !v.boolean },
            .bit_not => .{ .int = .{ .ty = v.int.ty, .v = fromBits(v.int.ty, ~toBits(v.int)) } },
            .neg => switch (v) {
                .float => |f| .{ .float = .{ .ty = f.ty, .v = canonical(-f.v) } },
                .int => |i| self.checked(span, i.ty, -i.v, "subtraction"),
                else => unreachable,
            },
        };
    }

    fn binary(self: *Evaluator, span: ast.Span, op: ast.BinaryOp, left: *const ast.Expr, right: *const ast.Expr) EvalError!Value {
        if (op == .and_op or op == .or_op) {
            const a = (try self.value(left, null)).boolean;
            if (a == (op == .or_op)) return .{ .boolean = a };
            return .{ .boolean = (try self.value(right, null)).boolean };
        }
        // A literal takes its peer's type for bitwise operators only.
        const bitwise = op == .bit_and or op == .bit_or or op == .bit_xor;
        const right_first = bitwise and left.integerLiteral() != null and right.integerLiteral() == null;
        const peer: ?Value = if (right_first) try self.value(right, null) else null;
        const a = try self.value(left, if (peer) |p| p.typeOf() else null);
        const b = peer orelse try self.value(right, if (bitwise) a.typeOf() else null);

        if (!a.isScalar() and a != .string) {
            return self.fail(span, "values of type {s} cannot be compared at compile time", .{try self.typeName(a.typeOf())});
        }
        switch (op) {
            .eq => return .{ .boolean = a.eql(b) },
            .ne => return .{ .boolean = !a.eql(b) },
            else => {},
        }
        if (a == .float) return floatBinary(op, a.float.ty, a.float.v, b.float.v);

        const ty = a.int.ty;
        const x = a.int.v;
        const y = b.int.v;
        return switch (op) {
            .lt => .{ .boolean = x < y },
            .le => .{ .boolean = x <= y },
            .gt => .{ .boolean = x > y },
            .ge => .{ .boolean = x >= y },
            .add => self.checked(span, ty, x + y, "addition"),
            .sub => self.checked(span, ty, x - y, "subtraction"),
            // Both magnitudes are at most 2^64, so only u64 * u64 can pass i128.
            .mul => self.checked(span, ty, std.math.mul(i128, x, y) catch std.math.maxInt(i128), "multiplication"),
            .div => if (y == 0) self.fail(span, "integer division by zero", .{}) else self.checked(span, ty, @divTrunc(x, y), "division"),
            .rem => if (y == 0) self.fail(span, "integer division by zero", .{}) else .{ .int = .{ .ty = ty, .v = @rem(x, y) } },
            .bit_and => .{ .int = .{ .ty = ty, .v = fromBits(ty, toBits(a.int) & toBits(b.int)) } },
            .bit_or => .{ .int = .{ .ty = ty, .v = fromBits(ty, toBits(a.int) | toBits(b.int)) } },
            .bit_xor => .{ .int = .{ .ty = ty, .v = fromBits(ty, toBits(a.int) ^ toBits(b.int)) } },
            .shl, .shr => blk: {
                const width = ty.integerBits().?;
                if (y < 0 or y >= width) break :blk self.fail(span, "shift count must be in 0..{d}, found {d}", .{ width - 1, y });
                const count: u6 = @intCast(y);
                // `x` holds the value, so `>>` is arithmetic exactly for signed types.
                break :blk .{ .int = .{ .ty = ty, .v = if (op == .shl) fromBits(ty, toBits(a.int) << count) else x >> count } };
            },
            .eq, .ne, .and_op, .or_op => unreachable,
        };
    }

    fn checked(self: *Evaluator, span: ast.Span, ty: Type, v: i128, operation: []const u8) EvalError!Value {
        if (!fits(ty, v)) {
            return self.fail(span, "integer {s}: result out of range for {s}", .{ operation, try self.typeName(ty) });
        }
        return .{ .int = .{ .ty = ty, .v = v } };
    }

    // -- statements ---------------------------------------------------------

    fn stmt(self: *Evaluator, s: *const ast.Stmt) EvalError!Flow {
        try self.step(s.span);
        switch (s.kind) {
            .let => |*l| {
                const annotated: ?Type = if (l.ty) |*ty| try self.frame().context.resolveTypeQuiet(ty) else null;
                const init = if (l.value) |*v| v else return self.fail(s.span, "'{s}' has no value at compile time", .{l.name});
                const v = try self.coerce(try self.valueOrJump(init, annotated) orelse return self.takeJump(), annotated);
                // A write through the new name would have to reach the old one.
                if (l.ownership == .exclusive and !v.isScalar()) return self.fail(s.span, no_exclusive, .{});
                try self.bind(l.name, v);
                return .next;
            },
            .expr => |*e| {
                _ = try self.expr(e, null);
                defer self.flow = null;
                return self.flow orelse .next;
            },
            .return_stmt => |*opt| {
                const e = if (opt.*) |*e| e else return .{ .ret = .unit };
                const ret = self.frame().ret;
                return .{ .ret = try self.coerce(try self.valueOrJump(e, ret) orelse return self.takeJump(), ret) };
            },
            .break_stmt => |j| return .{ .brk = j.label },
            .continue_stmt => |j| return .{ .cont = j.label },
            .assign => |*a| {
                const root = ast.rootName(&a.target) orelse
                    return self.fail(a.target.span, "this is not a place that can be changed at compile time", .{});
                if (self.local(root) == null) {
                    return self.fail(a.target.span, "'{s}' is a runtime value and cannot be changed at compile time", .{root});
                }
                const ty = self.read(&a.target).typeOf();
                const v = try self.coerce(try self.valueOrJump(&a.value, ty) orelse return self.takeJump(), ty);
                try self.write(&a.target, v);
                return .next;
            },
            .while_stmt => |*w| {
                var first = true;
                while (true) {
                    if (!first) {
                        if (self.branches == self.limits.branches) {
                            return self.fail(s.span, "compile-time evaluation exceeded {d} backward branches", .{self.limits.branches});
                        }
                        self.branches += 1;
                    }
                    first = false;
                    if (!(try self.value(&w.cond, null)).boolean) return .next;
                    const mark = self.locals.items.len;
                    defer self.locals.shrinkRetainingCapacity(mark);
                    for (w.body) |*inner| {
                        const flow = try self.stmt(inner);
                        switch (flow) {
                            .next => continue,
                            .ret => return flow,
                            .brk => |label| return if (targets(label, w.label)) .next else flow,
                            .cont => |label| if (targets(label, w.label)) break else return flow,
                        }
                    }
                }
            },
        }
    }
};

fn targets(label: ?[]const u8, loop: ?[]const u8) bool {
    const wanted = label orelse return true;
    return std.mem.eql(u8, wanted, loop orelse return false);
}

fn fits(ty: Type, v: i128) bool {
    const width = ty.integerBits().?;
    const one: i128 = 1;
    if (ty.isUnsigned()) return v >= 0 and v < (one << width);
    return v >= -(one << (width - 1)) and v < (one << (width - 1));
}

/// The two's complement pattern of a value at its own width.
fn toBits(i: @FieldType(Value, "int")) u64 {
    return @truncate(@as(u128, @bitCast(i.v)));
}

/// Read the low bits back as a value of `ty`, dropping the rest.
fn fromBits(ty: Type, bits: u64) i128 {
    const unused: u6 = @intCast(64 - @as(u7, ty.integerBits().?));
    const shifted = bits << unused;
    return if (ty.isUnsigned()) shifted >> unused else @as(i64, @bitCast(shifted)) >> unused;
}

/// Every NaN an operation makes is the same positive quiet one.
fn canonical(v: f64) f64 {
    return if (std.math.isNan(v)) std.math.nan(f64) else v;
}

fn floatBinary(op: ast.BinaryOp, ty: Type, a: f64, b: f64) Value {
    const result = switch (op) {
        .lt => return .{ .boolean = a < b },
        .le => return .{ .boolean = a <= b },
        .gt => return .{ .boolean = a > b },
        .ge => return .{ .boolean = a >= b },
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        else => unreachable, // the checker refuses the rest on floats
    };
    // One f64 operation then one rounding is exact for f32: 53 >= 2 * 24 + 2.
    return .{ .float = .{ .ty = ty, .v = canonical(if (ty == .float32) @as(f32, @floatCast(result)) else result) } };
}

/// Is every part of `ty` known? The type of `None` or `[]` alone is not.
fn isComplete(ty: Type) bool {
    return switch (ty) {
        .unknown => false,
        .optional, .list => |inner| isComplete(inner.*),
        .result => |r| isComplete(r.ok.*) and isComplete(r.err.*),
        else => true,
    };
}

fn toConstant(keep: std.mem.Allocator, v: Value) Error!ast.Constant {
    return switch (v) {
        .unit, .string, .structure, .optional, .result, .list => unreachable, // callers keep these out
        .int => |i| .{ .type_name = primitiveName(i.ty), .value = .{ .int = @intCast(i.v) } },
        .float => |f| .{ .type_name = primitiveName(f.ty), .value = .{ .float = f.v } },
        .boolean => |b| .{ .type_name = "Bool", .value = .{ .bool = b } },
        .variant => |e| .{ .type_name = try keep.dupe(u8, e.enum_name), .value = .{ .variant = .{ .name = e.name, .value = e.value } } },
    };
}

fn fromConstant(c: ast.Constant) Value {
    return switch (c.value) {
        .int => |v| .{ .int = .{ .ty = types.fromPrimitiveName(c.type_name).?, .v = v } },
        .float => |v| .{ .float = .{ .ty = types.fromPrimitiveName(c.type_name).?, .v = v } },
        .bool => |v| .{ .boolean = v },
        .variant => |v| .{ .variant = .{ .enum_name = c.type_name, .name = v.name, .value = v.value } },
    };
}

// -- folding ----------------------------------------------------------------

/// Does this module still hold anything `foldModule` or `finish` would replace?
pub fn needsFolding(checker: *Checker, module: *ast.Module) Error!bool {
    var scratch: std.heap.ArenaAllocator = .init(checker.allocator);
    defer scratch.deinit();
    var folder: Folder = .{ .checker = checker, .arena = scratch.allocator(), .limits = .{}, .scan = true };
    for (module.items) |*item| {
        if (item.kind == .const_def) return true;
        if (item.kind != .fn_def) continue;
        if (generic.isTemplate(&item.kind.fn_def)) return true;
        try folder.function(&item.kind.fn_def);
    }
    return folder.found;
}

/// Evaluate every const and every `comptime` in a checked module, in place,
/// and make the instances its calls need, in whichever module owns each
/// template. Imported modules must be folded already. False when something
/// failed; the errors are in the bags of the modules involved, and then
/// nothing may be emitted.
pub fn foldModule(checker: *Checker, module: *ast.Module, limits: Limits) Error!bool {
    var scratch: std.heap.ArenaAllocator = .init(checker.allocator);
    defer scratch.deinit();
    var folder: Folder = .{ .checker = checker, .arena = scratch.allocator(), .limits = limits };

    for (module.items) |*item| {
        if (item.kind != .const_def) continue;
        try folder.finishConst(&item.kind.const_def);
    }
    // Every use of a failed const would only repeat its error.
    if (folder.failures != 0) return false;
    for (module.items) |*item| {
        if (item.kind == .fn_def and !generic.isTemplate(&item.kind.fn_def)) try folder.function(&item.kind.fn_def);
    }
    var next: usize = 0;
    while (next < folder.work.items.len) : (next += 1) {
        const work = folder.work.items[next];
        folder.checker = work.owner;
        folder.depth = work.depth;
        try folder.function(work.def);
    }
    return folder.failures == 0;
}

/// Swap a module's templates for their instances, once no other module can
/// ask for more. Everything after this sees plain functions only.
pub fn finish(checker: *Checker, module: *ast.Module) Error!void {
    var items: std.ArrayList(ast.Item) = .empty;
    for (module.items) |item| {
        if (item.kind != .fn_def or !generic.isTemplate(&item.kind.fn_def)) try items.append(module.allocator, item);
    }
    for (checker.instances.items) |item| try items.append(module.allocator, item.*);
    module.items = try items.toOwnedSlice(module.allocator);
}

const Folder = struct {
    /// The module being folded.
    checker: *Checker,
    arena: std.mem.Allocator,
    limits: Limits,
    /// Names in scope, innermost last. Any of them hides a const.
    names: std.ArrayList(Name) = .empty,
    /// Constants being finished, to refuse a cycle.
    pending: std.ArrayList(*const ast.ConstDef) = .empty,
    /// Instances whose bodies still have to be folded.
    work: std.ArrayList(Work) = .empty,
    instances: u32 = 0,
    /// How many instances led to the one being folded.
    depth: u32 = 0,
    failures: u32 = 0,
    /// Inside how many forced expressions the walk is.
    forcing: u32 = 0,
    /// Only look for something to fold, and change nothing.
    scan: bool = false,
    found: bool = false,

    const Work = struct { owner: *Checker, def: *ast.FnDef, depth: u32 };

    /// Outlives every checker, like the tree it goes into.
    fn keep(self: *const Folder) std.mem.Allocator {
        return self.checker.module.?.allocator;
    }

    fn report(self: *Folder, span: ast.Span, comptime fmt: []const u8, args: anytype) Error!void {
        self.failures += 1;
        const message = try std.fmt.allocPrint(self.checker.messageArena(), fmt, args);
        try self.checker.diagnostics.err(self.checker.allocator, span, message);
    }

    // -- instances ----------------------------------------------------------

    /// The instance of `template` for `bindings`, made on first use. Null when
    /// it does not compile, which is reported.
    fn instantiate(self: *Folder, template: Checker.Template, bindings: []const generic.Binding, call: ast.Span) Error!?*const ast.FnDef {
        const owner = template.owner;
        const label = try self.instanceLabel(template, bindings);
        for (owner.instances.items) |item| {
            const def = &item.kind.fn_def;
            // The label spells every argument, canonically.
            if (std.mem.eql(u8, def.instance.?.label, label)) return def;
        }
        if (self.depth == self.limits.instance_depth) {
            try self.report(call, "'{s}' needs more than {d} nested instances", .{ label, self.limits.instance_depth });
            return null;
        }
        if (self.instances == self.limits.instances) {
            try self.report(call, "this module needs more than {d} instances", .{self.limits.instances});
            return null;
        }
        self.instances += 1;

        const tree = owner.module.?.allocator;
        var number = owner.instances.items.len;
        const name = while (true) : (number += 1) {
            const candidate = try std.fmt.allocPrint(tree, "{s}__{d}", .{ template.def.name, number });
            if (!owner.isDeclared(candidate)) break candidate;
        };
        const item = try tree.create(ast.Item);
        for (owner.module.?.items) |*source| {
            if (source.kind == .fn_def and &source.kind.fn_def == template.def) item.span = source.span;
        }
        var substitution: generic.Substitution = .{ .arena = tree, .bindings = bindings };
        item.kind = .{ .fn_def = try substitution.function(template.def, name) };
        const def = &item.kind.fn_def;
        def.instance = .{ .label = try tree.dupe(u8, label), .call = Evaluator.locate(self.checker, call) };

        const before = self.failures;
        try self.select(owner, def);
        if (self.failures == before and try owner.addInstance(item)) {
            try self.work.append(self.arena, .{ .owner = owner, .def = def, .depth = self.depth + 1 });
            return def;
        }
        if (self.failures == before) self.failures += 1;
        try owner.diagnostics.note(owner.allocator, def.instance.?.call, try std.fmt.allocPrint(owner.messageArena(), "in '{s}', first used here", .{label}));
        return null;
    }

    fn instanceLabel(self: *Folder, template: Checker.Template, bindings: []const generic.Binding) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        const w = &out.writer;
        writeLabel(w, self.arena, template, bindings) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeLabel(w: *std.Io.Writer, arena: std.mem.Allocator, template: Checker.Template, bindings: []const generic.Binding) !void {
        try w.print("{s}(", .{template.def.name});
        for (bindings, 0..) |b, i| {
            if (i != 0) try w.writeAll(", ");
            switch (b.value) {
                .type => |te| try w.writeAll(try types.name(arena, try template.owner.resolveTypeQuiet(&te))),
                .constant => |c| switch (c.value) {
                    .int => |v| try w.print("{d}", .{v}),
                    .bool => |v| try w.print("{}", .{v}),
                    .variant => |v| try w.print("{s}.{s}", .{ c.type_name, v.name }),
                    // The bits tell -0.0 from 0.0.
                    .float => |v| try w.print("{d} [0x{x}]", .{ v, @as(u64, @bitCast(v)) }),
                },
            }
        }
        try w.writeByte(')');
    }

    /// Settle what the arguments decide, before the instance is checked: type
    /// comparisons, and each `if` and `match` that depends only on constants.
    /// The branch not taken goes away unchecked, so it may use operations the
    /// chosen type does not have.
    fn select(self: *Folder, owner: *Checker, def: *ast.FnDef) Error!void {
        const saved = .{ self.checker, self.names };
        defer self.checker, self.names = saved;
        self.checker = owner;
        self.names = .empty;
        for (def.params) |p| try self.names.append(self.arena, .{ .name = p.name });
        try self.selectStmts(&def.body.?);
    }

    fn selectStmts(self: *Folder, body: *[]ast.Stmt) Error!void {
        const mark = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(mark);
        for (body.*, 1..) |*s, count| switch (s.kind) {
            .let => |*l| {
                if (l.value) |*v| try self.selectExpr(v);
                try self.names.append(self.arena, .{ .name = l.name });
            },
            .expr => |*e| {
                const conditional = e.kind == .if_expr or e.kind == .match_expr;
                try self.selectExpr(e);
                // The rest cannot run, and it may recurse without end.
                if (conditional and e.kind == .block and Checker.alwaysReturns(e.kind.block)) {
                    body.* = body.*[0..count];
                    return;
                }
            },
            .return_stmt => |*opt| if (opt.*) |*e| try self.selectExpr(e),
            .assign => |*a| {
                try self.selectExpr(&a.target);
                try self.selectExpr(&a.value);
            },
            .while_stmt => |*w| {
                try self.selectExpr(&w.cond);
                try self.selectStmts(&w.body);
            },
            .break_stmt, .continue_stmt => {},
        };
    }

    fn selectExpr(self: *Folder, e: *ast.Expr) Error!void {
        switch (e.kind) {
            .int, .float, .string, .bool, .constant, .type_value, .ident => {},
            .if_expr => |i| {
                try self.selectExpr(i.cond);
                const taken = try self.decide(i.cond) orelse {
                    try self.selectExpr(i.then_body);
                    if (i.else_body) |other| try self.selectExpr(other);
                    return;
                };
                if (taken) e.* = i.then_body.* else if (i.else_body) |other| e.* = other.* else e.kind = .{ .block = &.{} };
                try self.selectExpr(e);
            },
            .match_expr => |m| {
                try self.selectExpr(m.scrutinee);
                if (try self.chooseArm(m.scrutinee, m.arms)) |body| {
                    // A block, so that a `return` in it is seen above.
                    e.* = body.*;
                    return self.selectExpr(e);
                }
                for (m.arms) |*arm| {
                    const mark = self.names.items.len;
                    defer self.names.shrinkRetainingCapacity(mark);
                    try self.bindPattern(&arm.pattern);
                    if (arm.guard) |g| try self.selectExpr(g);
                    try self.selectExpr(arm.body);
                }
            },
            .binary => |b| {
                if ((b.op == .eq or b.op == .ne) and (b.left.kind == .type_value or b.right.kind == .type_value)) {
                    const left = try self.checker.typeArgument(b.left);
                    const right = try self.checker.typeArgument(b.right);
                    if (left == null or right == null) {
                        self.failures += 1;
                        return;
                    }
                    const a = try types.name(self.arena, try self.checker.resolveTypeQuiet(&left.?));
                    const z = try types.name(self.arena, try self.checker.resolveTypeQuiet(&right.?));
                    e.kind = .{ .bool = std.mem.eql(u8, a, z) == (b.op == .eq) };
                    return;
                }
                try self.selectExpr(b.left);
                try self.selectExpr(b.right);
            },
            .unary => |u| try self.selectExpr(u.operand),
            inline .annotated, .comptime_expr => |a| try self.selectExpr(a.value),
            .field => |f| try self.selectExpr(f.base),
            .index => |ix| {
                try self.selectExpr(ix.base);
                try self.selectExpr(ix.index);
            },
            .call => |c| {
                try self.selectExpr(c.callee);
                for (c.args) |*a| try self.selectExpr(a);
            },
            .struct_lit => |sl| for (sl.fields) |*f| try self.selectExpr(&f.value),
            .list_lit => |items| for (items) |*item| try self.selectExpr(item),
            .block => |*body| try self.selectStmts(body),
            .wrap => |w| if (w.operand) |operand| try self.selectExpr(operand),
        }
    }

    /// The value of a condition that only constants decide, else null.
    fn decide(self: *Folder, cond: *ast.Expr) Error!?bool {
        switch (cond.kind) {
            .annotated => |a| return self.decide(a.value),
            .unary => |u| if (u.op == .not) return !(try self.decide(u.operand) orelse return null),
            .binary => |b| if (b.op == .and_op or b.op == .or_op) {
                const left = try self.decide(b.left) orelse return null;
                if (left == (b.op == .or_op)) return left;
                return self.decide(b.right);
            },
            else => {},
        }
        const v = try self.known(cond) orelse return null;
        // Anything but a Bool stays for the checker to refuse.
        return if (v == .boolean) v.boolean else null;
    }

    fn chooseArm(self: *Folder, scrutinee: *ast.Expr, arms: []ast.MatchArm) Error!?*ast.Expr {
        const subject = try self.known(scrutinee) orelse return null;
        for (arms) |*arm| {
            const hit = switch (arm.pattern.kind) {
                .wildcard => true,
                .enum_variant => |v| subject == .variant and std.mem.eql(u8, v.variant, subject.variant.name),
                .int => |v| subject == .int and subject.int.v == v,
                .float => |v| subject == .float and subject.float.v == v,
                .bool => |v| subject == .boolean and subject.boolean == v,
                .binding, .string, .wrap_pattern => return null,
            };
            if (hit) return if (arm.guard == null) arm.body else null;
        }
        return null;
    }

    /// Evaluate an expression made only of constants. Null for any other.
    fn known(self: *Folder, e: *ast.Expr) Error!?Value {
        if (!self.isKnown(e)) return null;
        const before = self.failures;
        if (try self.checker.checkClosed(e) == null) {
            self.failures += 1;
            return null;
        }
        self.forcing += 1;
        defer self.forcing -= 1;
        try self.expr(e);
        if (self.failures != before) return null;
        return self.evaluate(e, e.span, null, null);
    }

    fn isKnown(self: *const Folder, e: *const ast.Expr) bool {
        return switch (e.kind) {
            .int, .float, .bool, .constant, .comptime_expr => true,
            .annotated => |a| self.isKnown(a.value),
            .unary => |u| self.isKnown(u.operand),
            .binary => |b| self.isKnown(b.left) and self.isKnown(b.right),
            .ident, .index => self.isRecipe(e),
            .field => |f| {
                if (self.isRecipe(e)) return true;
                const root = ast.rootName(f.base) orelse return false;
                if (self.hidden(root)) return false;
                if (self.checker.importedContext(root)) |context| {
                    return if (f.base.kind == .ident) context.findConst(f.name) != null else true;
                }
                return f.base.kind == .ident and self.checker.isEnumName(root);
            },
            else => false,
        };
    }

    /// The checker's question of the same name, asked of the names in scope here.
    fn isRecipe(self: *const Folder, e: *const ast.Expr) bool {
        return switch (e.kind) {
            .comptime_expr => true,
            .annotated => |a| self.isRecipe(a.value),
            .ident => |name| if (Name.find(self.names.items, name)) |n| n.value != null or n.failed else self.checker.findConst(name) != null,
            .field => |f| self.importedConst(e) != null or self.isRecipe(f.base),
            .index => |ix| self.isRecipe(ix.base) and self.isKnown(ix.index),
            else => false,
        };
    }

    fn importedConst(self: *const Folder, e: *const ast.Expr) ?*const ast.ConstDef {
        const f = e.kind.field;
        if (f.base.kind != .ident or self.hidden(f.base.kind.ident)) return null;
        const context = self.checker.importedContext(f.base.kind.ident) orelse return null;
        return context.findConst(f.name);
    }

    fn bindPattern(self: *Folder, p: *const ast.Pattern) Error!void {
        switch (p.kind) {
            .binding => |name| try self.names.append(self.arena, .{ .name = name }),
            .wrap_pattern => |w| if (w.binding) |name| try self.names.append(self.arena, .{ .name = name }),
            else => {},
        }
    }

    /// Point a template call at its instance and drop the arguments that are
    /// now part of it.
    fn templateCall(self: *Folder, e: *ast.Expr, template: Checker.Template) Error!void {
        const before = self.failures;
        const args = e.kind.call.args;
        var bindings: std.ArrayList(generic.Binding) = .empty;
        var rest: std.ArrayList(ast.Expr) = .empty;
        for (template.def.params, args) |p, *arg| {
            try self.expr(arg);
            if (!p.is_comptime) {
                try rest.append(self.keep(), arg.*);
                continue;
            }
            if (self.failures != before) continue;
            try bindings.append(self.arena, .{
                .name = p.name,
                .value = switch (arg.kind) {
                    .type_value => |te| .{ .type = try self.checker.translate(template.owner, te) },
                    .constant => |c| .{ .constant = c },
                    else => unreachable, // folding leaves nothing else here
                },
            });
        }
        if (self.failures != before) return;
        const def = try self.instantiate(template, bindings.items, e.span) orelse return;
        var callee = e.kind.call.callee;
        while (callee.kind == .annotated) callee = callee.kind.annotated.value;
        if (callee.kind == .field) callee.kind.field.name = def.name else callee.kind = .{ .ident = def.name };
        e.kind.call.args = rest.items;
    }

    // -- values -------------------------------------------------------------

    fn function(self: *Folder, f: *ast.FnDef) Error!void {
        const body = f.body orelse return;
        self.names.clearRetainingCapacity();
        for (f.params) |p| try self.names.append(self.arena, .{ .name = p.name });
        try self.stmts(body);
    }

    /// Evaluate a const of the module being folded, once.
    fn finishConst(self: *Folder, def: *ast.ConstDef) Error!void {
        if (def.folded) return;
        const saved = .{ self.names, self.forcing };
        defer self.names, self.forcing = saved;
        self.names = .empty;
        self.forcing = 0;
        try self.pending.append(self.arena, def);
        defer _ = self.pending.pop();
        const want: ?Type = if (def.ty) |*ty| try self.checker.resolveTypeQuiet(ty) else null;
        def.folded = try self.force(&def.value, &def.value, want, def);
    }

    /// Replace `site` with the value of `body`. False when it has none, which
    /// is reported.
    fn force(self: *Folder, site: *ast.Expr, body: *ast.Expr, want: ?Type, def: ?*const ast.ConstDef) Error!bool {
        // Fold what is inside first: finished constants and nested `comptime`.
        const before = self.failures;
        self.forcing += 1;
        try self.expr(body);
        self.forcing -= 1;
        if (self.failures != before) return false;
        const v = try self.evaluate(body, site.span, want, def) orelse return false;
        // Before the site changes: for a const, `body` is the site.
        try self.checker.forced.append(self.checker.allocator, body.*);
        site.kind = try self.finished(v, site.span, if (def) |d| d.is_public else false) orelse return false;
        return true;
    }

    /// What stands for `v` in the program. Null when nothing can, reported.
    fn finished(self: *Folder, v: Value, span: ast.Span, is_public: bool) Error!?ast.Expr.Kind {
        if (v == .unit) return .{ .block = &.{} };
        if (v.isScalar()) return .{ .constant = try toConstant(self.keep(), v) };

        const owner = self.checker;
        const tree = self.keep();
        // The literal is checked and emitted by walks that recurse once per
        // level, so an unbounded one would overflow the stack.
        if (nesting(v) > self.limits.value_depth) {
            try self.report(span, "this compile-time value is nested more than {d} levels", .{self.limits.value_depth});
            return null;
        }
        const ret = try owner.spell(v.typeOf()) orelse {
            try self.report(span, "the type of this compile-time value is not known here; give it a declared type", .{});
            return null;
        };
        var number = owner.instances.items.len;
        const name = while (true) : (number += 1) {
            const candidate = try std.fmt.allocPrint(tree, "frozen__{d}", .{number});
            if (!owner.isDeclared(candidate)) break candidate;
        };
        const body = try tree.alloc(ast.Stmt, 1);
        body[0] = .{ .kind = .{ .return_stmt = try self.literal(v, span) }, .span = span };
        const item = try tree.create(ast.Item);
        item.* = .{ .span = span, .kind = .{ .fn_def = .{
            .name = name,
            .params = &.{},
            .return_type = ret,
            .body = body,
            // A const is read through this from wherever the const is visible.
            .is_public = is_public,
            .instance = .{ .label = "a compile-time value", .call = Evaluator.locate(owner, span) },
        } } };
        if (!try owner.addInstance(item)) {
            self.failures += 1;
            return null;
        }
        const callee = try tree.create(ast.Expr);
        callee.* = .{ .kind = .{ .ident = name }, .span = span };
        return .{ .call = .{ .callee = callee, .args = &.{} } };
    }

    /// How many structs, lists and wrappers deep the value goes.
    fn nesting(v: Value) u32 {
        var deepest: u32 = 0;
        switch (v) {
            .unit, .int, .float, .boolean, .variant, .string => return 0,
            .structure => |s| for (s.fields) |f| {
                deepest = @max(deepest, nesting(f.value));
            },
            .optional => |o| if (o.payload) |payload| {
                deepest = nesting(payload.*);
            },
            .result => |r| deepest = nesting(r.payload.*),
            .list => |l| for (l.items) |item| {
                deepest = @max(deepest, nesting(item));
            },
        }
        return deepest + 1;
    }

    /// Source for `v`, with every name as the module being folded writes it.
    fn literal(self: *Folder, v: Value, span: ast.Span) Error!ast.Expr {
        const tree = self.keep();
        const kind: ast.Expr.Kind = switch (v) {
            .unit => .{ .block = &.{} },
            .int, .float, .boolean, .variant => .{ .constant = try toConstant(tree, v) },
            .string => |bytes| .{ .string = try tree.dupe(u8, bytes) },
            .structure => |s| blk: {
                const fields = try tree.alloc(ast.FieldInit, s.fields.len);
                for (s.fields, fields) |f, *out| out.* = .{ .name = f.name, .value = try self.literal(f.value, span), .span = span };
                const context = self.checker.structContext(s.name).?;
                break :blk .{ .struct_lit = .{ .name = try self.checker.spellNominal(s.name, context), .fields = fields } };
            },
            .optional => |o| .{ .wrap = .{
                .ctor = if (o.payload == null) .none else .some,
                .operand = if (o.payload) |payload| try self.literalPtr(payload.*, span) else null,
            } },
            .result => |r| .{ .wrap = .{ .ctor = if (r.ok) .ok else .err, .operand = try self.literalPtr(r.payload.*, span) } },
            .list => |l| blk: {
                const items = try tree.alloc(ast.Expr, l.items.len);
                for (l.items, items) |item, *out| out.* = try self.literal(item, span);
                break :blk .{ .list_lit = items };
            },
        };
        return .{ .kind = kind, .span = span };
    }

    fn literalPtr(self: *Folder, v: Value, span: ast.Span) Error!*ast.Expr {
        const out = try self.keep().create(ast.Expr);
        out.* = try self.literal(v, span);
        return out;
    }

    fn evaluate(self: *Folder, body: *const ast.Expr, site: ast.Span, want: ?Type, def: ?*const ast.ConstDef) Error!?Value {
        var memory: std.heap.ArenaAllocator = .init(self.checker.allocator);
        defer memory.deinit();
        var evaluator: Evaluator = .{
            .home = self.checker,
            .folder = self,
            .memory = &memory,
            .arena = memory.allocator(),
            .limits = self.limits,
            .runtime = self.names.items,
            .site = site,
        };
        const v = evaluator.runOnOwnStack(body, want, def) catch |err| switch (err) {
            error.EvaluationFailed => {
                self.failures += 1;
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return try v.persist(self.arena);
    }

    fn hidden(self: *const Folder, name: []const u8) bool {
        return Name.find(self.names.items, name) != null;
    }

    /// Put a const's value where it is used. A scalar that is not finished yet
    /// is left to the evaluator, which knows the order they depend on each other
    /// in. Any other is finished now: borrow checking reads the forced source
    /// and has to see the call that makes the value.
    fn use(self: *Folder, e: *ast.Expr, def: *const ast.ConstDef) Error!void {
        self.found = true;
        if (self.scan) return;
        if (!def.folded and self.checker.findConst(def.name) == def and !Checker.isConstant(self.checker.constType(def.name))) {
            for (self.pending.items) |p| {
                if (p == def) return self.report(e.span, "constant '{s}' depends on itself", .{def.name});
            }
            const before = self.failures;
            try self.finishConst(@constCast(def));
            // Every use of a failed const has to fail with it.
            if (!def.folded and self.failures == before) self.failures += 1;
        }
        if (def.folded) try self.replace(e, def.value.kind);
    }

    /// Give `e` its own copy of a finished value. A const of another module is
    /// reached through the same qualifier.
    fn replace(self: *Folder, e: *ast.Expr, value: ast.Expr.Kind) Error!void {
        if (value != .call) {
            e.kind = value;
            return;
        }
        const name = value.call.callee.kind.ident;
        const callee = try self.keep().create(ast.Expr);
        callee.* = e.*;
        if (e.kind == .field) callee.kind.field.name = name else callee.kind = .{ .ident = name };
        e.kind = .{ .call = .{ .callee = callee, .args = &.{} } };
    }

    /// Read a field or an element of a compile-time value as a whole, so that
    /// only the part read reaches the program.
    fn project(self: *Folder, e: *ast.Expr) Error!void {
        self.found = true;
        if (self.scan) return;
        const before = self.failures;
        try self.prepare(e);
        if (self.failures != before) return;
        const v = try self.evaluate(e, e.span, null, null) orelse return;
        e.kind = try self.finished(v, e.span, false) orelse return;
    }

    /// Fold what a projection is made of, but not the parts it goes through.
    fn prepare(self: *Folder, e: *ast.Expr) Error!void {
        switch (e.kind) {
            .annotated => |a| try self.prepare(a.value),
            .field => |f| if (self.importedConst(e)) |def| try self.use(e, def) else try self.prepare(f.base),
            .index => |ix| {
                try self.prepare(ix.base);
                self.forcing += 1;
                defer self.forcing -= 1;
                try self.expr(ix.index);
            },
            .comptime_expr => |c| {
                self.forcing += 1;
                defer self.forcing -= 1;
                try self.expr(c.value);
                try self.checker.forced.append(self.checker.allocator, c.value.*);
            },
            else => try self.expr(e),
        }
    }

    fn stmts(self: *Folder, body: []ast.Stmt) Error!void {
        const mark = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(mark);
        for (body) |*s| switch (s.kind) {
            .let => |*l| {
                const before = self.failures;
                if (l.value) |*v| try self.expr(v);
                var name: Name = .{ .name = l.name };
                if (l.is_comptime) {
                    self.found = true;
                    if (!self.scan) {
                        name.failed = self.failures != before;
                        if (!name.failed) name.value = l.value.?.kind;
                        s.kind = .{ .expr = .{ .kind = .{ .block = &.{} }, .span = s.span } };
                    }
                }
                try self.names.append(self.arena, name);
            },
            .expr => |*e| try self.expr(e),
            .return_stmt => |*opt| if (opt.*) |*e| try self.expr(e),
            .assign => |*a| {
                try self.expr(&a.target);
                try self.expr(&a.value);
            },
            .while_stmt => |*w| {
                try self.expr(&w.cond);
                try self.stmts(w.body);
            },
            .break_stmt, .continue_stmt => {},
        };
    }

    fn expr(self: *Folder, e: *ast.Expr) Error!void {
        switch (e.kind) {
            .int, .float, .string, .bool, .constant, .type_value => {},
            .comptime_expr => |c| {
                self.found = true;
                if (self.scan) return;
                const want: ?Type = if (c.slot) |*slot| try self.checker.resolveTypeQuiet(slot) else null;
                _ = try self.force(e, c.value, want, null);
            },
            .ident => |name| if (Name.find(self.names.items, name)) |n| {
                if (n.failed) self.failures += 1;
                if (n.value) |v| try self.replace(e, v);
            } else if (self.checker.findConst(name)) |def| try self.use(e, def),
            .field => |f| {
                // In a forced expression too: the borrow checker must see the
                // part, not a field of the temporary that holds the whole.
                if (self.isRecipe(f.base)) return self.project(e);
                if (f.base.kind == .ident and !self.hidden(f.base.kind.ident)) {
                    if (self.checker.importedContext(f.base.kind.ident)) |context| {
                        if (context.findConst(f.name)) |def| {
                            try self.use(e, def);
                        } else if (context.is_compiler and self.forcing == 0 and !self.scan) {
                            try self.report(e.span, "'{s}.{s}' runs only at compile time; call it inside 'comptime'", .{ f.base.kind.ident, f.name });
                        }
                        return;
                    }
                }
                try self.expr(f.base);
            },
            .call => |c| {
                if (ast.rootName(c.callee)) |root| if (!self.hidden(root)) {
                    if (self.checker.isInstantiate(c.callee)) {
                        self.found = true;
                        if (self.scan) return;
                        try self.expr(&c.args[0]);
                        var made = &c.args[0];
                        while (made.kind == .annotated) made = made.kind.annotated.value;
                        e.kind = made.kind;
                        return;
                    }
                    if (self.checker.templateNamed(c.callee)) |template| {
                        self.found = true;
                        if (!self.scan) return self.templateCall(e, template);
                    }
                };
                try self.expr(c.callee);
                for (c.args) |*a| try self.expr(a);
            },
            .binary => |b| {
                try self.expr(b.left);
                try self.expr(b.right);
            },
            .unary => |u| try self.expr(u.operand),
            .annotated => |a| try self.expr(a.value),
            .index => |ix| {
                if (self.forcing == 0 and self.isRecipe(e)) return self.project(e);
                try self.expr(ix.base);
                try self.expr(ix.index);
            },
            .struct_lit => |sl| for (sl.fields) |*f| try self.expr(&f.value),
            .list_lit => |items| for (items) |*item| try self.expr(item),
            .block => |body| try self.stmts(body),
            .if_expr => |i| {
                try self.expr(i.cond);
                try self.expr(i.then_body);
                if (i.else_body) |other| try self.expr(other);
            },
            .match_expr => |m| {
                try self.expr(m.scrutinee);
                for (m.arms) |*arm| {
                    const mark = self.names.items.len;
                    defer self.names.shrinkRetainingCapacity(mark);
                    try self.bindPattern(&arm.pattern);
                    if (arm.guard) |g| try self.expr(g);
                    try self.expr(arm.body);
                }
            },
            .wrap => |w| if (w.operand) |operand| try self.expr(operand),
        }
    }
};

/// Static text, so a constant never points into a checker's memory.
fn primitiveName(ty: Type) []const u8 {
    return switch (ty) {
        .int => "Int",
        .int8 => "Int8",
        .int16 => "Int16",
        .int32 => "Int32",
        .uint => "UInt",
        .uint8 => "UInt8",
        .uint16 => "UInt16",
        .uint32 => "UInt32",
        .byte => "Byte",
        .float => "Float",
        .float32 => "Float32",
        else => unreachable,
    };
}

// -- tests ------------------------------------------------------------------

const lexer = @import("lexer.zig");
const parser = @import("parser.zig");

/// Check and fold one module under `limits`. Returns the first error, or null.
fn foldForTest(arena: std.mem.Allocator, source: []const u8, limits: Limits, module: *ast.Module) !?[]const u8 {
    var lex = lexer.Lexer.init(source, "t.cell");
    const tokens = try lex.tokenizeAll(arena);
    var p = parser.Parser.init(arena, tokens.items, "t.cell");
    module.* = try p.parseModule();
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try checker.checkModule(module);
    if (!checker.diagnostics.hasErrors() and try foldModule(&checker, module, limits)) try finish(&checker, module);
    for (checker.diagnostics.list.items) |d| if (d.level == .err) return try arena.dupe(u8, d.message);
    return null;
}

fn expectFold(source: []const u8, limits: Limits, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var module: ast.Module = undefined;
    const actual = try foldForTest(arena.allocator(), source, limits, &module);
    if (expected) |text| try std.testing.expectEqualStrings(text, actual orelse "no error") else if (actual) |message| {
        std.debug.print("unexpected: {s}\n", .{message});
        return error.TestUnexpectedDiagnostic;
    }
}

test "each evaluation limit accepts N and refuses N + 1" {
    // `n` iterations take n backward branches: the last one leaves the loop.
    const loop = "fn f() -> Int { var i = 0 while i < 10 { i = i + 1 } return i } const A = f()";
    try expectFold(loop, .{ .branches = 10 }, null);
    try expectFold(loop, .{ .branches = 9 }, "compile-time evaluation exceeded 9 backward branches");

    // f(9) down to f(0) is ten calls in progress.
    const calls = "fn f(copy n: Int) -> Int { if n == 0 { return 0 } return f(n - 1) } const A = f(9)";
    try expectFold(calls, .{ .frames = 10 }, null);
    try expectFold(calls, .{ .frames = 9 }, "compile-time evaluation exceeded 9 calls in progress");

    // One operation for each expression: the sum and its two operands.
    try expectFold("const A = 1 + 2", .{ .operations = 3 }, null);
    try expectFold("const A = 1 + 2", .{ .operations = 2 }, "compile-time evaluation exceeded 2 operations");

    try expectFold("const A = 1 + 2", .{ .nesting = 2 }, null);
    try expectFold("const A = 1 + 2", .{ .nesting = 1 }, "compile-time evaluation exceeded 1 nested expressions");

    const long = "fn f() -> Int { var i = 0 while i < 200 { i = i + 1 } return i } const A = f()";
    try expectFold(long, .{}, null);
    try expectFold(long, .{ .memory = 1 }, "compile-time evaluation exceeded 1 bytes of memory");
}

test "nested calls and constants share the budget of the request that forced them" {
    const source = "const B: Int = f() fn f() -> Int { var i = 0 while i < 6 { i = i + 1 } return i } const A: Int = f() + f()";
    try expectFold(source, .{ .branches = 12 }, null);
    try expectFold(source, .{ .branches = 11 }, "compile-time evaluation exceeded 11 backward branches");
}

test "folding leaves only constants behind" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var module: ast.Module = undefined;
    const source = "const A: Int8 = -128 fn f(copy A: Int) -> Int { return A } fn g() -> Int8 { return A }";
    try std.testing.expectEqual(null, try foldForTest(arena.allocator(), source, .{}, &module));
    // The parameter hides the constant in `f`.
    try std.testing.expectEqualStrings("A", module.items[1].kind.fn_def.body.?[0].kind.return_stmt.?.kind.ident);
    const folded = module.items[2].kind.fn_def.body.?[0].kind.return_stmt.?.kind.constant;
    try std.testing.expectEqualStrings("Int8", folded.type_name);
    try std.testing.expectEqual(-128, folded.value.int);
}

test "a jump cannot leave a forced block" {
    try expectFold("fn f() -> Int { let copy x: Int = comptime { if true { return 3 } 4 } return x }", .{}, "a jump inside a value cannot be evaluated at compile time");
    try expectFold("fn f() { while true { comptime { break } } }", .{}, "a jump inside a value cannot be evaluated at compile time");
}

test "integers wrap only where the runtime does" {
    try expectFold("fn f(copy a: UInt, copy b: UInt) -> UInt { return a * b } const A = f(18446744073709551615, 18446744073709551615)", .{}, "integer multiplication: result out of range for UInt");
    try expectFold("fn f(copy a: Int8) -> Int8 { return -a } const A = f(-128)", .{}, "integer subtraction: result out of range for Int8");
    try expectFold("fn f(copy a: Int8, copy b: Int8) -> Int8 { return a / b } const A = f(-128, -1)", .{}, "integer division: result out of range for Int8");
    try expectFold("fn f(copy a: Int8, copy b: Int) -> Int8 { return a << b } const A = f(127, 7)", .{}, null);
    try expectFold("fn f(copy a: Int8, copy b: Int) -> Int8 { return a << b } const A = f(1, 8)", .{}, "shift count must be in 0..7, found 8");
}

test "equal compile-time arguments share one instance" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var module: ast.Module = undefined;
    const source =
        \\fn id(comptime copy T: Type, copy v: T) -> T { return v }
        \\fn add(comptime copy n: Int, copy v: Int) -> Int { return v + n }
        \\fn main() -> Int { return id(Int, 1) + id(Int, 2) + add(3, 4) + add(1 + 2, 5) + add(4, 6) }
    ;
    try std.testing.expectEqual(null, try foldForTest(arena.allocator(), source, .{}, &module));
    // `main`, `id(Int)`, `add(3)` and `add(4)`; both templates are gone.
    try std.testing.expectEqual(4, module.items.len);
    for (module.items) |item| {
        const def = item.kind.fn_def;
        try std.testing.expect(!generic.isTemplate(&def));
        if (def.instance != null) try std.testing.expectEqual(1, def.params.len);
    }
    try std.testing.expectEqualStrings("id(Int)", module.items[1].kind.fn_def.instance.?.label);
}

test "zeros of different sign get different instances" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var module: ast.Module = undefined;
    const source =
        \\fn f(comptime copy z: Float) -> Float { return 1.0 / z }
        \\fn main() -> Bool { return f(0.0) == f(-0.0) }
    ;
    try std.testing.expectEqual(null, try foldForTest(arena.allocator(), source, .{}, &module));
    try std.testing.expectEqual(3, module.items.len);
}

test "instance limits accept N and refuse N + 1" {
    const chain =
        \\fn down(comptime copy n: Int) -> Int {
        \\    if n == 0 { return 0 }
        \\    return down(n - 1)
        \\}
        \\fn main() -> Int { return down(3) }
    ;
    // Four instances, down(3) to down(0), each asking for the next.
    const cases = [_]struct { limits: Limits, message: ?[]const u8 }{
        .{ .limits = .{ .instance_depth = 4 }, .message = null },
        .{ .limits = .{ .instance_depth = 3 }, .message = "'down(0)' needs more than 3 nested instances" },
        .{ .limits = .{ .instances = 4 }, .message = null },
        .{ .limits = .{ .instances = 3 }, .message = "this module needs more than 3 instances" },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var module: ast.Module = undefined;
        const message = try foldForTest(arena.allocator(), chain, case.limits, &module);
        if (case.message) |want| {
            try std.testing.expectEqualStrings(want, message orelse return error.TestExpectedAnError);
        } else try std.testing.expectEqual(null, message);
    }
}

test "only the branch an instance selects is checked" {
    const template =
        \\struct P { x: Int }
        \\fn get(comptime copy T: Type, copy v: T) -> Int { return if T == P { v.x } else { 0 } }
    ;
    const cases = [_]struct { main: []const u8, message: ?[]const u8 }{
        .{ .main = "fn main() -> Int { return get(P, P { x: 1 }) + get(Bool, true) }", .message = null },
        // The same body without the comparison to select on is refused.
        .{ .main = "fn bad(comptime copy T: Type, copy v: T) -> Int { return v.x } fn main() -> Int { return bad(Bool, true) }", .message = "" },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var module: ast.Module = undefined;
        const source = try std.mem.concat(arena.allocator(), u8, &.{ template, "\n", case.main });
        const message = try foldForTest(arena.allocator(), source, .{}, &module);
        try std.testing.expectEqual(case.message == null, message == null);
    }
}

test "aggregates are values: a write changes one and never its copies" {
    const types_used = "struct P { x: Int, y: Int } struct L { a: P, b: P } ";
    try expectFold(types_used ++ "fn f() -> Int { return comptime { var l = L { a: P { x: 1, y: 2 }, b: P { x: 3, y: 4 } } let k = P { x: l.a.x, y: 0 } l.a.x = 9 / k.x - 9 l.a.x } } const N: Int = 1 / (f2() + 1) fn f2() -> Int { return comptime { var p = P { x: 0, y: 0 } g(exclusive p) p.x } } fn g(exclusive p: P) { p.x = 5 }", .{}, null);
    // An `exclusive` struct is written back; a scalar goes by value.
    try expectFold(types_used ++ "fn g(exclusive p: P) { p.x = 0 } fn f() -> Int { return comptime { var p = P { x: 1, y: 1 } g(exclusive p) 1 / p.x } }", .{}, "integer division by zero");
    try expectFold(types_used ++ "fn g(exclusive p: P) { p.x = 0 } fn f() -> Int { return comptime { var l = L { a: P { x: 1, y: 1 }, b: P { x: 1, y: 1 } } g(exclusive l.b) 1 / l.a.x + 1 / l.b.x } }", .{}, "integer division by zero");
}

test "an element past either end is None" {
    try expectFold("const XS = [4, 0] fn f() -> Int { return comptime { let i = 0 - 1 match XS[i] { Some(n) => 1 / (n - n), None => match XS[2] { Some(m) => m, None => 7 } } } }", .{}, null);
    try expectFold("const XS = [4, 0] fn f() -> Int { return comptime 1 / match XS[1] { Some(n) => n, None => 1 } }", .{}, "integer division by zero");
}

test "a compile-time value becomes a call that makes it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var module: ast.Module = undefined;
    const source = "struct P { x: Int } const ONE = P { x: 1 } fn f() -> Int { let p = ONE return p.x + ONE.x }";
    try std.testing.expectEqual(null, try foldForTest(arena.allocator(), source, .{}, &module));
    const body = for (module.items) |item| {
        if (item.kind == .fn_def and std.mem.eql(u8, item.kind.fn_def.name, "f")) break item.kind.fn_def.body.?;
    } else unreachable;
    try std.testing.expect(body[0].kind.let.value.?.kind == .call);
    // A scalar part needs no call.
    try std.testing.expect(body[1].kind.return_stmt.?.kind.binary.right.kind == .constant);
}
