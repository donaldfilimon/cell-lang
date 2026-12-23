const std = @import("std");
const Io = std.Io;

/// A half-open byte range in a single source buffer, plus the 1-based
/// line/column of its first byte so a diagnostic can be printed without
/// rescanning the file.
///
/// Every `Expr`, `Stmt`, `Item` and `Pattern` is a `{ kind, span }` wrapper
/// rather than a bare union. The alternative was a side table keyed by node
/// index, which is cheaper per node but requires an index-based arena AST;
/// this tree is pointer-based, so a side table would need a stable key that
/// does not exist. The wrapper carries source provenance and makes `node.span`
/// available everywhere without threading a table through every function.
pub const Span = struct {
    start: u32,
    end: u32,
    line: u32,
    column: u32,
    path: ?[]const u8 = null,
    source: ?[]const u8 = null,

    /// A span that points nowhere. Use only for synthesized nodes.
    pub const none: Span = .{ .start = 0, .end = 0, .line = 0, .column = 0 };

    /// Cover both spans, keeping the start position of `a`.
    pub fn merge(a: Span, b: Span) Span {
        return .{
            .start = a.start,
            .end = @max(a.end, b.end),
            .line = a.line,
            .column = a.column,
            .path = a.path,
            .source = a.source,
        };
    }
};

/// Ownership / lifetime annotation inspired by Rust + Swift.
pub const Ownership = enum {
    /// Unique mutable owner (Rust `T`, Zig owned)
    owned,
    /// Shared immutable borrow (Rust `&T`, Swift `borrowing`)
    shared,
    /// Unique mutable borrow (Rust `&mut T`, Swift `inout`)
    exclusive,
    /// Copyable value (Swift value types, Zig by-value)
    copy,
    /// Reference-counted shared (Swift class / Arc)
    arc,
};

pub const TypeExpr = union(enum) {
    name: []const u8,
    optional: *TypeExpr,
    list: *TypeExpr,
    result: struct { ok: *TypeExpr, err: *TypeExpr },
    ref: struct { ownership: Ownership, inner: *TypeExpr },
    unit,
};

pub const BinaryOp = enum { add, sub, mul, div, rem, eq, ne, lt, le, gt, ge, and_op, or_op, bit_and, bit_or, bit_xor, shl, shr };
pub const UnaryOp = enum { neg, not, bit_not, ref_shared, ref_exclusive };

/// One `name: value` initializer inside a struct literal.
pub const FieldInit = struct {
    name: []const u8,
    value: Expr,
    span: Span,
};

/// The four value constructors for `T?` and `Result<T, E>` (SPEC 3.2, 3.4).
pub const Ctor = enum { some, none, ok, err };

/// One sign bit plus every u64 token magnitude. This is a compiler value,
/// independent of the width and signedness of the emitted integer.
pub const IntegerLiteral = i65;

/// Whether `left op right` over two literals is exactly representable at
/// `width` bits. Only `+`, `-` and `*`; every backend asks this one question.
pub fn literalResultFits(op: BinaryOp, left: IntegerLiteral, right: IntegerLiteral, width: u7, signed: bool) bool {
    const a: i256 = left;
    const b: i256 = right;
    const exact = switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        else => unreachable,
    };
    const one: i256 = 1;
    const min: i256 = if (signed) -(one << (width - 1)) else 0;
    const max: i256 = (one << (if (signed) width - 1 else width)) - 1;
    return exact >= min and exact <= max;
}

pub const Expr = struct {
    kind: Kind,
    span: Span,

    /// Recover just a signed literal through ownership prefixes and unary
    /// minus. Do not evaluate arithmetic expressions or names as literals.
    pub fn integerLiteral(self: *const Expr) ?IntegerLiteral {
        var e = self;
        var negative = false;
        while (true) switch (e.kind) {
            .int => |v| return if (negative) std.math.negate(v) catch null else v,
            .annotated => |a| e = a.value,
            .unary => |u| {
                if (u.op != .neg) return null;
                negative = !negative;
                e = u.operand;
            },
            else => return null,
        };
    }

    pub const Kind = union(enum) {
        ident: []const u8,
        int: IntegerLiteral,
        float: f64,
        string: []const u8,
        bool: bool,
        call: struct { callee: *Expr, args: []Expr },
        binary: struct { op: BinaryOp, left: *Expr, right: *Expr },
        unary: struct { op: UnaryOp, operand: *Expr },
        /// Written ownership prefix: `shared buf`, `owned x`, `exclusive y`.
        annotated: struct { ownership: Ownership, value: *Expr },
        /// `base.name`
        field: struct { base: *Expr, name: []const u8 },
        /// `base[index]`. A value, not a place: indexed assignment is refused.
        index: struct { base: *Expr, index: *Expr },
        /// `Name { a: 1, b: 2 }`
        struct_lit: struct { name: []const u8, fields: []FieldInit },
        /// `[a, b, c]` or `[]`
        list_lit: []Expr,
        block: []Stmt,
        if_expr: struct { cond: *Expr, then_body: *Expr, else_body: ?*Expr },
        match_expr: struct { scrutinee: *Expr, arms: []MatchArm },
        /// `Some(e)`, `None`, `Ok(e)`, `Err(e)`. `operand` is null exactly
        /// for `None`.
        wrap: struct { ctor: Ctor, operand: ?*Expr },
        /// `comptime e`. `comptime.zig` replaces the node with a `constant`
        /// once the module checks, so no backend may meet one. `slot` is the
        /// type its destination asked for, recorded by typecheck: a literal
        /// inside takes its width from there, and `None` or `[]` its type.
        comptime_expr: struct { value: *Expr, slot: ?TypeExpr = null },
        /// A finished compile-time value. Never parsed.
        constant: Constant,
        /// A type passed as a compile-time argument. Never parsed; gone once
        /// the module is folded.
        type_value: TypeExpr,
    };
};

/// Unlike a literal, a constant already has its type and adopts no other.
pub const Constant = struct {
    /// A primitive's name, or an enum's canonical name.
    type_name: []const u8,
    value: union(enum) {
        int: IntegerLiteral,
        float: f64,
        bool: bool,
        variant: struct { name: []const u8, value: i64 },
    },
};

/// A structured match pattern. Enum variants carry no payload in this
/// grammar, so there are no subpatterns to nest. A wrap pattern carries at
/// most one binding; nested patterns are refused by the parser.
pub const Pattern = struct {
    kind: Kind,
    span: Span,

    pub const Kind = union(enum) {
        /// `_`
        wildcard,
        /// `name`, binds the scrutinee
        binding: []const u8,
        /// `Red` or `Color.Red`
        enum_variant: struct { enum_name: ?[]const u8, variant: []const u8 },
        int: IntegerLiteral,
        float: f64,
        string: []const u8,
        bool: bool,
        /// `Some(x)`, `Some(_)`, `None`, `Ok(x)`, `Err(x)`. `binding` is
        /// null for `_` and for `None`. `mode` is the ownership keyword
        /// written before the binding (`Ok(owned s)`, `Ok(shared s)`), null
        /// when none was written; typecheck decides which are meaningful.
        wrap_pattern: struct { ctor: Ctor, binding: ?[]const u8, mode: ?Ownership = null },
    };
};

pub const MatchArm = struct {
    pattern: Pattern,
    /// `pattern if cond => body`. An extra condition the arm must satisfy on
    /// top of matching the pattern. Null when no guard was written.
    ///
    /// A guard makes an arm conditional, so an arm that WOULD have been a
    /// catch-all stops being one: `_ if c => ...` can fail. Exhaustiveness has
    /// to account for that or a match with only guarded arms would lose its
    /// panic.
    guard: ?*Expr = null,
    body: *Expr,
    span: Span,
};

pub const Stmt = struct {
    kind: Kind,
    span: Span,

    pub const Kind = union(enum) {
        let: struct {
            name: []const u8,
            ownership: Ownership,
            mutable: bool,
            ty: ?TypeExpr,
            value: ?Expr,
            /// `comptime let`: names a compile-time value. `comptime.zig`
            /// removes the statement and puts the value where it is used.
            is_comptime: bool = false,
        },
        expr: Expr,
        return_stmt: ?Expr,
        /// `target = value`, where `target` is an ident or a field chain.
        assign: struct { target: Expr, value: Expr },
        /// `while cond { ... }`.
        ///
        /// A STATEMENT, not an expression, unlike `if`. An `if` is an
        /// expression because it produces a value from its branches; a loop
        /// produces nothing, and modelling it as an expression would force a
        /// unit value. `()` is a return type only (SPEC 3.5); unit values are
        /// not first-class.
        ///
        /// `label` is the `name` of `name: while c { }` or `name: loop { }`
        /// (SPEC 7.7), null when none was written. `loop { B }` is parsed as
        /// `while true { B }`, so there is no separate loop node and no later
        /// stage can treat the two differently.
        while_stmt: struct { cond: Expr, body: []Stmt, label: ?[]const u8 = null },
        break_stmt: Jump,
        continue_stmt: Jump,
    };
};

/// The payload of `break` and `continue`: the loop label a `break :name` or
/// `continue :name` names, or null for a plain jump, which targets the
/// innermost enclosing loop. Resolved against the enclosing loops by
/// typecheck (which refuses a name no enclosing loop carries) and again, to a
/// depth, by `hir.lower`; nothing downstream of HIR sees a name.
pub const Jump = struct {
    label: ?[]const u8 = null,
};

pub const Item = struct {
    kind: Kind,
    span: Span,

    pub const Kind = union(enum) {
        fn_def: FnDef,
        struct_def: StructDef,
        enum_def: EnumDef,
        const_def: ConstDef,
        use_decl: []const u8,
    };
};

/// The name of the binding an expression is rooted at, if any:
/// `buf` for `buf`, `buf` for `buf.len.bytes`, null for anything else.
/// Assignment checking needs the root binding, not the whole path.
pub fn rootName(expr: *const Expr) ?[]const u8 {
    return switch (expr.kind) {
        .ident => |n| n,
        .field => |f| rootName(f.base),
        .annotated => |a| rootName(a.value),
        else => null,
    };
}

/// Starts a type name that is canonical (`unit.Name`, or `Name` in the entry
/// module) and not looked up through imports. No source name can contain it.
pub const foreign_mark = '$';

pub const Linkage = enum { external, internal };

pub const FnDef = struct {
    name: []const u8,
    /// Graph-wide symbol decisions; null retains standalone mangling.
    symbol: ?[]const u8 = null,
    linkage: ?Linkage = null,
    params: []Param,
    return_type: ?TypeExpr,
    body: ?[]Stmt,
    is_public: bool,
    /// Set on a copy of a function made for one list of compile-time arguments.
    instance: ?Instance = null,
};

pub const Instance = struct {
    /// How a reader would write it: `max(Int, 3)`.
    label: []const u8,
    /// The first call that asked for it.
    call: Span,
};

/// `const NAME: T = value` at module scope. Folding replaces `value` with its
/// constant and every use with a copy, so a const has no symbol and no storage.
pub const ConstDef = struct {
    name: []const u8,
    ownership: Ownership,
    ty: ?TypeExpr,
    value: Expr,
    is_public: bool,
    /// `value` is finished: a `constant`, or a call of the function that
    /// builds it. Set by `comptime.zig`.
    folded: bool = false,
};

pub const Param = struct {
    name: []const u8,
    ownership: Ownership,
    ty: TypeExpr,
    /// Needs a compile-time argument and has no runtime form; see `generic.zig`.
    is_comptime: bool = false,
};

pub const StructDef = struct {
    name: []const u8,
    symbol: ?[]const u8 = null,
    fields: []Field,
    is_public: bool,
};

pub const Field = struct {
    name: []const u8,
    ty: TypeExpr,
    ownership: Ownership,
};

pub const EnumDef = struct {
    name: []const u8,
    symbol: ?[]const u8 = null,
    variants: [][]const u8,
    /// Explicit discriminants parallel to `variants`; null means previous + 1,
    /// starting from 0. Empty means every variant is implicit.
    explicit_values: []const ?i64 = &.{},
    is_public: bool,

    pub fn variantValue(self: *const EnumDef, index: usize) i64 {
        return enumVariantValue(self.explicit_values, index);
    }
};

/// Effective integer value of the enum variant at `index`: apply explicit
/// values in order and advance by one for each implicit variant. The result
/// may exceed Int32; `typecheck.zig` refuses such an enum.
pub fn enumVariantValue(explicit_values: []const ?i64, index: usize) i64 {
    var value: i64 = 0;
    for (0..index + 1) |i| {
        if (i < explicit_values.len) {
            if (explicit_values[i]) |explicit| value = explicit;
        }
        if (i == index) return value;
        value += 1;
    }
    unreachable;
}

pub const Module = struct {
    path: []const u8,
    items: []Item,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Module, allocator: std.mem.Allocator) void {
        _ = allocator;
        _ = self;
    }

    pub fn dump(self: *const Module, writer: *Io.Writer) !void {
        try writer.print("module {s}\n", .{self.path});
        for (self.items) |item| {
            try writer.print("  {d}:{d} ", .{ item.span.line, item.span.column });
            switch (item.kind) {
                .fn_def => |f| try writer.print("fn {s}({d} params) public={}\n", .{ f.name, f.params.len, f.is_public }),
                .struct_def => |s| try writer.print("struct {s} ({d} fields)\n", .{ s.name, s.fields.len }),
                .enum_def => |e| try writer.print("enum {s} ({d} variants)\n", .{ e.name, e.variants.len }),
                .const_def => |c| try writer.print("const {s} public={}\n", .{ c.name, c.is_public }),
                .use_decl => |u| try writer.print("use {s}\n", .{u}),
            }
        }
    }
};

test "Span.merge covers both operands and keeps the left start" {
    const a: Span = .{ .start = 4, .end = 8, .line = 2, .column = 3 };
    const b: Span = .{ .start = 11, .end = 20, .line = 3, .column = 1 };
    const m = Span.merge(a, b);
    try std.testing.expectEqual(@as(u32, 4), m.start);
    try std.testing.expectEqual(@as(u32, 20), m.end);
    try std.testing.expectEqual(@as(u32, 2), m.line);
    try std.testing.expectEqual(@as(u32, 3), m.column);
}

test "rootName walks a field chain down to its base binding" {
    var base: Expr = .{ .kind = .{ .ident = "buf" }, .span = .none };
    var mid: Expr = .{ .kind = .{ .field = .{ .base = &base, .name = "len" } }, .span = .none };
    const outer: Expr = .{ .kind = .{ .field = .{ .base = &mid, .name = "bytes" } }, .span = .none };

    try std.testing.expectEqualStrings("buf", rootName(&outer).?);
    try std.testing.expectEqualStrings("buf", rootName(&base).?);

    const lit: Expr = .{ .kind = .{ .int = 7 }, .span = .none };
    try std.testing.expect(rootName(&lit) == null);
}
