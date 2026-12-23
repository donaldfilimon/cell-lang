//! Functions with `comptime` parameters.
//!
//! Such a function is a template. It is parsed, but it has no types of its own
//! to check and no runtime form. Every distinct list of compile-time arguments
//! gets one instance: a plain function with those parameters gone and their
//! values written into its signature and body. An instance is then checked,
//! borrow-checked, composed and emitted like a function somebody wrote, so no
//! later stage knows that templates exist.
//!
//! This file holds the part that needs no checker: copying a definition with
//! its parameters replaced. `comptime.zig` decides which instances exist.

const std = @import("std");
const ast = @import("ast.zig");

const Error = std.mem.Allocator.Error;

/// What one compile-time parameter stands for.
pub const Binding = struct {
    name: []const u8,
    value: union(enum) {
        /// Written so that it resolves in the template's own module.
        type: ast.TypeExpr,
        constant: ast.Constant,
    },
};

pub fn isTemplate(def: *const ast.FnDef) bool {
    for (def.params) |p| if (p.is_comptime) return true;
    return false;
}

/// Copies a tree and replaces bound names. A local declared inside the copy
/// hides a parameter from there on, exactly as it hides any other name.
pub const Substitution = struct {
    arena: std.mem.Allocator,
    bindings: []const Binding,
    hidden: std.ArrayList([]const u8) = .empty,

    fn find(self: *const Substitution, name: []const u8) ?*const Binding {
        for (self.bindings) |*b| if (std.mem.eql(u8, b.name, name)) return b;
        return null;
    }

    fn findValue(self: *const Substitution, name: []const u8) ?*const Binding {
        for (self.hidden.items) |h| if (std.mem.eql(u8, h, name)) return null;
        return self.find(name);
    }

    /// `name { }` and `name.Variant` need a name, not a whole type.
    fn typeName(self: *const Substitution, name: []const u8) []const u8 {
        const b = self.find(name) orelse return name;
        return if (b.value == .type and b.value.type == .name) b.value.type.name else name;
    }

    pub fn typeExpr(self: *const Substitution, te: ast.TypeExpr) Error!ast.TypeExpr {
        return switch (te) {
            .name => |name| if (self.find(name)) |b| (if (b.value == .type) b.value.type else te) else te,
            .unit => te,
            .optional => |inner| .{ .optional = try self.typePtr(inner) },
            .list => |inner| .{ .list = try self.typePtr(inner) },
            .result => |r| .{ .result = .{ .ok = try self.typePtr(r.ok), .err = try self.typePtr(r.err) } },
            .ref => |r| .{ .ref = .{ .ownership = r.ownership, .inner = try self.typePtr(r.inner) } },
        };
    }

    fn typePtr(self: *const Substitution, te: *const ast.TypeExpr) Error!*ast.TypeExpr {
        const out = try self.arena.create(ast.TypeExpr);
        out.* = try self.typeExpr(te.*);
        return out;
    }

    /// The instance of `def` called `name`, without its compile-time parameters.
    pub fn function(self: *Substitution, def: *const ast.FnDef, name: []const u8) Error!ast.FnDef {
        var out = def.*;
        out.name = name;
        var params: std.ArrayList(ast.Param) = .empty;
        for (def.params) |p| {
            if (p.is_comptime) continue;
            try params.append(self.arena, .{ .name = p.name, .ownership = p.ownership, .ty = try self.typeExpr(p.ty) });
        }
        out.params = params.items;
        if (def.return_type) |ty| out.return_type = try self.typeExpr(ty);
        if (def.body) |body| out.body = try self.stmts(body);
        return out;
    }

    fn stmts(self: *Substitution, body: []const ast.Stmt) Error![]ast.Stmt {
        const mark = self.hidden.items.len;
        defer self.hidden.shrinkRetainingCapacity(mark);
        const out = try self.arena.dupe(ast.Stmt, body);
        for (out) |*s| switch (s.kind) {
            .let => |*l| {
                if (l.ty) |ty| l.ty = try self.typeExpr(ty);
                if (l.value) |v| l.value = try self.expr(v);
                try self.hidden.append(self.arena, l.name);
            },
            .expr => |*e| e.* = try self.expr(e.*),
            .return_stmt => |*opt| if (opt.*) |e| {
                opt.* = try self.expr(e);
            },
            .assign => |*a| {
                a.target = try self.expr(a.target);
                a.value = try self.expr(a.value);
            },
            .while_stmt => |*w| {
                w.cond = try self.expr(w.cond);
                w.body = try self.stmts(w.body);
            },
            .break_stmt, .continue_stmt => {},
        };
        return out;
    }

    fn exprPtr(self: *Substitution, e: *const ast.Expr) Error!*ast.Expr {
        const out = try self.arena.create(ast.Expr);
        out.* = try self.expr(e.*);
        return out;
    }

    fn exprs(self: *Substitution, list: []const ast.Expr) Error![]ast.Expr {
        const out = try self.arena.dupe(ast.Expr, list);
        for (out) |*e| e.* = try self.expr(e.*);
        return out;
    }

    pub fn expr(self: *Substitution, source: ast.Expr) Error!ast.Expr {
        var out = source;
        switch (out.kind) {
            .int, .float, .string, .bool, .constant => {},
            .type_value => |*ty| ty.* = try self.typeExpr(ty.*),
            .ident => |name| if (self.findValue(name)) |b| {
                out.kind = switch (b.value) {
                    .type => |ty| .{ .type_value = ty },
                    .constant => |c| .{ .constant = c },
                };
            },
            .call => |*c| {
                c.callee = try self.exprPtr(c.callee);
                c.args = try self.exprs(c.args);
            },
            .binary => |*b| {
                b.left = try self.exprPtr(b.left);
                b.right = try self.exprPtr(b.right);
            },
            .unary => |*u| u.operand = try self.exprPtr(u.operand),
            inline .annotated, .comptime_expr => |*a| a.value = try self.exprPtr(a.value),
            .field => |*f| f.base = try self.exprPtr(f.base),
            .index => |*ix| {
                ix.base = try self.exprPtr(ix.base);
                ix.index = try self.exprPtr(ix.index);
            },
            .struct_lit => |*sl| {
                sl.name = self.typeName(sl.name);
                sl.fields = try self.arena.dupe(ast.FieldInit, sl.fields);
                for (sl.fields) |*f| f.value = try self.expr(f.value);
            },
            .list_lit => |*items| items.* = try self.exprs(items.*),
            .block => |*body| body.* = try self.stmts(body.*),
            .if_expr => |*i| {
                i.cond = try self.exprPtr(i.cond);
                i.then_body = try self.exprPtr(i.then_body);
                if (i.else_body) |other| i.else_body = try self.exprPtr(other);
            },
            .match_expr => |*m| {
                m.scrutinee = try self.exprPtr(m.scrutinee);
                m.arms = try self.arena.dupe(ast.MatchArm, m.arms);
                for (m.arms) |*arm| {
                    const mark = self.hidden.items.len;
                    defer self.hidden.shrinkRetainingCapacity(mark);
                    switch (arm.pattern.kind) {
                        .binding => |name| try self.hidden.append(self.arena, name),
                        .wrap_pattern => |p| if (p.binding) |name| try self.hidden.append(self.arena, name),
                        .enum_variant => |*p| if (p.enum_name) |name| {
                            p.enum_name = self.typeName(name);
                        },
                        else => {},
                    }
                    if (arm.guard) |g| arm.guard = try self.exprPtr(g);
                    arm.body = try self.exprPtr(arm.body);
                }
            },
            .wrap => |*w| if (w.operand) |operand| {
                w.operand = try self.exprPtr(operand);
            },
        }
        return out;
    }
};
