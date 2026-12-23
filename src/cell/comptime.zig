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
//! Only scalars and payload-free enums have values so far. Anything that owns
//! memory is refused by name.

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
};

pub const Value = union(enum) {
    unit,
    int: struct { ty: Type, v: i128 },
    float: struct { ty: Type, v: f64 },
    boolean: bool,
    /// `enum_name` is the checker's canonical one.
    variant: Checker.Variant,

    fn typeOf(self: Value) Type {
        return switch (self) {
            .unit => types.t_unit,
            .int => |i| i.ty,
            .float => |f| f.ty,
            .boolean => types.t_bool,
            .variant => |v| .{ .enum_type = v.enum_name },
        };
    }

    fn eql(a: Value, b: Value) bool {
        return switch (a) {
            .unit => true,
            .int => |i| i.v == b.int.v,
            .float => |f| f.v == b.float.v,
            .boolean => |v| v == b.boolean,
            .variant => |v| v.value == b.variant.value,
        };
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
    runtime: []const []const u8,
    site: ast.Span,
    locals: std.ArrayList(Local) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    /// Constants being evaluated, to refuse a cycle.
    pending: std.ArrayList(*const ast.ConstDef) = .empty,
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
        return coerce(try self.value(body, want), want);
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
        for (self.runtime) |r| if (std.mem.eql(u8, r, name)) return true;
        return false;
    }

    fn constant(self: *Evaluator, context: *Checker, def: *const ast.ConstDef, span: ast.Span) EvalError!Value {
        if (def.value.kind == .constant) return fromConstant(def.value.kind.constant);
        for (self.pending.items) |p| {
            if (p == def) return self.fail(span, "constant '{s}' depends on itself", .{def.name});
        }
        const label = try std.fmt.allocPrint(self.home.messageArena(), "constant '{s}'", .{def.name});
        const expected: ?Type = if (def.ty) |*ty| try context.resolveTypeQuiet(ty) else null;
        try self.pending.append(self.arena, def);
        defer _ = self.pending.pop();
        try self.enter(context, label, span, types.t_unknown);
        defer self.leave();
        return coerce(try self.value(&def.value, expected), expected);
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
            .annotated => |a| return self.expr(a.value, expected),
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
            .string, .index, .struct_lit, .list_lit, .wrap => {
                return self.fail(e.span, "{s} cannot be evaluated at compile time yet", .{switch (e.kind) {
                    .string => "a String",
                    .index => "an index",
                    .struct_lit => "a struct",
                    .list_lit => "a list",
                    else => "an optional or Result",
                }});
            },
        }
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
            .string, .wrap_pattern => self.fail(p.span, "this pattern cannot be evaluated at compile time yet", .{}),
        };
    }

    fn field(self: *Evaluator, e: *const ast.Expr, base: *const ast.Expr, name: []const u8) EvalError!Value {
        const context = self.frame().context;
        const root = ast.rootName(base) orelse
            return self.fail(e.span, "a field cannot be evaluated at compile time yet", .{});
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
        if (self.isRuntimeName(root)) {
            return self.fail(e.span, "'{s}' is a runtime value and cannot be used at compile time", .{root});
        }
        return self.fail(e.span, "a field cannot be evaluated at compile time yet", .{});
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
        for (args, def.params, values) |*arg, *param, *out| {
            const want = try context.resolveTypeQuiet(&param.ty);
            out.* = coerce(try self.value(arg, want), want);
        }
        return self.invoke(e.span, context, def, name, values);
    }

    /// Compile-time arguments are evaluated in place among the others, then
    /// the instance runs with what is left.
    fn templateCall(self: *Evaluator, span: ast.Span, template: Checker.Template, args: []const ast.Expr) EvalError!Value {
        const here = self.frame().context;
        const keep = template.owner.module.?.allocator;
        var bindings: std.ArrayList(generic.Binding) = .empty;
        var values: std.ArrayList(Value) = .empty;
        for (template.def.params, args) |p, *arg| {
            if (arg.kind == .type_value) {
                try bindings.append(self.arena, .{ .name = p.name, .value = .{ .type = try here.translate(template.owner, arg.kind.type_value) } });
                continue;
            }
            const substitution: generic.Substitution = .{ .arena = self.arena, .bindings = bindings.items };
            const written = try substitution.typeExpr(p.ty);
            const want = try template.owner.resolveTypeQuiet(&written);
            const v = coerce(try self.value(arg, want), want);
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
        return self.invoke(span, template.owner, def, template.def.name, values.items);
    }

    fn invoke(self: *Evaluator, span: ast.Span, context: *Checker, def: *const ast.FnDef, name: []const u8, values: []const Value) EvalError!Value {
        const body = def.body orelse
            return self.fail(span, "'{s}' is an external function and cannot run at compile time", .{name});
        const label = try std.fmt.allocPrint(self.arena, "this call to '{s}'", .{name});
        const ret = if (def.return_type) |*ty| try context.resolveTypeQuiet(ty) else types.t_unit;
        try self.enter(context, label, span, ret);
        defer self.leave();
        for (def.params, values) |param, v| try self.bind(param.name, v);
        for (body) |*s| {
            switch (try self.stmt(s)) {
                .next => {},
                .ret => |v| return v,
                .brk, .cont => unreachable, // the checker refuses a jump outside a loop
            }
        }
        return .unit;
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
        return self.fail(span, "the compiler has no intrinsic 'meta.{s}'", .{name});
    }

    fn unary(self: *Evaluator, span: ast.Span, op: ast.UnaryOp, operand: *const ast.Expr) EvalError!Value {
        const v = try self.value(operand, null);
        return switch (op) {
            .ref_shared, .ref_exclusive => v,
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
                try self.bind(l.name, coerce(try self.valueOrJump(init, annotated) orelse return self.takeJump(), annotated));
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
                return .{ .ret = coerce(try self.valueOrJump(e, ret) orelse return self.takeJump(), ret) };
            },
            .break_stmt => |j| return .{ .brk = j.label },
            .continue_stmt => |j| return .{ .cont = j.label },
            .assign => |*a| {
                const root = ast.rootName(&a.target);
                if (a.target.kind != .ident) return self.fail(a.target.span, "this assignment cannot be evaluated at compile time yet", .{});
                const target = self.local(root.?) orelse
                    return self.fail(a.target.span, "'{s}' is a runtime value and cannot be changed at compile time", .{root.?});
                const ty = target.value.typeOf();
                const v = coerce(try self.valueOrJump(&a.value, ty) orelse return self.takeJump(), ty);
                // Evaluating the value may have grown the list `target` is in.
                self.local(root.?).?.value = v;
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

/// Round an accepted `Float` literal to a `Float32` slot.
fn coerce(v: Value, want: ?Type) Value {
    const ty = want orelse return v;
    if (ty != .float32 or v != .float or v.float.ty != .float) return v;
    return .{ .float = .{ .ty = ty, .v = @as(f32, @floatCast(v.float.v)) } };
}

fn toConstant(keep: std.mem.Allocator, v: Value) Error!ast.Constant {
    return switch (v) {
        .unit => unreachable, // a caller has no constant to store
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
        const def = &item.kind.const_def;
        if (def.value.kind == .constant) continue;
        const want: ?Type = if (def.ty) |*ty| try checker.resolveTypeQuiet(ty) else null;
        try folder.force(&def.value, &def.value, want, def);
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
    /// Runtime names in scope, innermost last. One of them hides a const.
    names: std.ArrayList([]const u8) = .empty,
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
        for (def.params) |p| try self.names.append(self.arena, p.name);
        try self.selectStmts(&def.body.?);
    }

    fn selectStmts(self: *Folder, body: *[]ast.Stmt) Error!void {
        const mark = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(mark);
        for (body.*, 1..) |*s, count| switch (s.kind) {
            .let => |*l| {
                if (l.value) |*v| try self.selectExpr(v);
                try self.names.append(self.arena, l.name);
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
            .ident => |name| !self.hidden(name) and self.checker.findConst(name) != null,
            .field => |f| {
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

    fn bindPattern(self: *Folder, p: *const ast.Pattern) Error!void {
        switch (p.kind) {
            .binding => |name| try self.names.append(self.arena, name),
            .wrap_pattern => |w| if (w.binding) |name| try self.names.append(self.arena, name),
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
        for (f.params) |p| try self.names.append(self.arena, p.name);
        try self.stmts(body);
    }

    /// Replace `site` with the value of `body`, or report why it has none.
    fn force(self: *Folder, site: *ast.Expr, body: *ast.Expr, want: ?Type, def: ?*const ast.ConstDef) Error!void {
        // Fold what is inside first: finished constants and nested `comptime`.
        const before = self.failures;
        self.forcing += 1;
        try self.expr(body);
        self.forcing -= 1;
        if (self.failures != before) return;
        const v = try self.evaluate(body, site.span, want, def) orelse return;
        // Before the site changes: for a const, `body` is the site.
        try self.checker.forced.append(self.checker.allocator, body.*);
        site.kind = if (v == .unit) .{ .block = &.{} } else .{ .constant = try toConstant(self.keep(), v) };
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
        return evaluator.runOnOwnStack(body, want, def) catch |err| switch (err) {
            error.EvaluationFailed => {
                self.failures += 1;
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn hidden(self: *const Folder, name: []const u8) bool {
        for (self.names.items) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    /// A const that is not finished yet is left to the evaluator, which knows
    /// the order they depend on each other in.
    fn use(self: *Folder, e: *ast.Expr, def: *const ast.ConstDef) void {
        self.found = true;
        if (!self.scan and def.value.kind == .constant) e.kind = def.value.kind;
    }

    fn stmts(self: *Folder, body: []ast.Stmt) Error!void {
        const mark = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(mark);
        for (body) |*s| switch (s.kind) {
            .let => |*l| {
                if (l.value) |*v| try self.expr(v);
                try self.names.append(self.arena, l.name);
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
                const want: ?Type = if (c.slot) |name| types.fromPrimitiveName(name) else null;
                try self.force(e, c.value, want, null);
            },
            .ident => |name| if (!self.hidden(name)) {
                if (self.checker.findConst(name)) |def| self.use(e, def);
            },
            .field => |f| {
                if (f.base.kind == .ident and !self.hidden(f.base.kind.ident)) {
                    if (self.checker.importedContext(f.base.kind.ident)) |context| {
                        if (context.findConst(f.name)) |def| {
                            self.use(e, def);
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
