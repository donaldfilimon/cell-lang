const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const diag = @import("diag.zig");

const Token = lexer.Token;
const TokenKind = lexer.TokenKind;
const Span = ast.Span;

pub const ParseError = error{
    UnexpectedToken,
    OutOfMemory,
    InvalidLiteral,
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []const Token,
    index: usize = 0,
    pending_gt: ?Token = null,
    last_token: ?Token = null,
    path: []const u8,
    /// While true, a bare `Name {` is not a struct literal. Set while parsing
    /// an `if` condition or a `match` scrutinee, where the brace opens the
    /// body instead. Cleared inside parentheses and brackets.
    no_struct_lit: bool = false,
    /// A newline-leading `&` starts a borrow statement where statements can
    /// be adjacent. Delimited expressions may continue with bitwise `&`.
    allow_newline_bit_and: bool = true,
    /// Position and message of the failure that aborted the parse. Recorded
    /// here so a caller can render it; `root.zig` still returns only the bare
    /// error, so nothing surfaces this to the CLI yet.
    last_error: ?Failure = null,
    /// Monotonic counter for parser-synthesized names (`for` desugaring), so
    /// nested expansions never collide with each other or with source tokens.
    synthetic_name_counter: usize = 0,

    pub const Failure = struct {
        span: Span,
        message: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator, tokens: []const Token, path: []const u8) Parser {
        return .{ .allocator = allocator, .tokens = tokens, .path = path };
    }

    pub fn parseModule(self: *Parser) ParseError!ast.Module {
        var items: std.ArrayList(ast.Item) = .empty;
        errdefer items.deinit(self.allocator);

        while (!self.check(.eof)) {
            // A trailing `;` after an item is accepted and ignored, so
            // `pub struct Point { copy x: Float };` parses. SPEC 7.1 already
            // makes semicolons optional on statements; items were the one
            // place that was not true, and a `;` can never START an item
            // (parseItem dispatches only on pub/fn/struct/enum/use), so
            // skipping them here is unambiguous.
            if (self.match(.semicolon)) continue;
            const parsed = try self.parseItem();
            try items.append(self.allocator, parsed);
        }

        return .{
            .path = self.path,
            .items = try items.toOwnedSlice(self.allocator),
            .allocator = self.allocator,
        };
    }

    /// Push the recorded parse failure, if any, into a diagnostic bag.
    pub fn reportInto(self: *const Parser, bag: *diag.Bag, allocator: std.mem.Allocator) !void {
        if (self.last_error) |f| try bag.err(allocator, f.span, f.message);
    }

    fn parseItem(self: *Parser) ParseError!ast.Item {
        const start = self.current();
        const is_pub = self.match(.kw_pub);
        if (self.match(.kw_fn)) {
            return self.item(.{ .fn_def = try self.parseFn(is_pub) }, start);
        }
        if (self.match(.kw_struct)) {
            return self.item(.{ .struct_def = try self.parseStruct(is_pub) }, start);
        }
        if (self.match(.kw_enum)) {
            return self.item(.{ .enum_def = try self.parseEnum(is_pub) }, start);
        }
        if (self.match(.kw_use)) {
            if (is_pub) return self.failSpan(tokenSpan(start), "'pub use' is not supported");
            const name = try self.parsePath();
            _ = self.match(.semicolon);
            return self.item(.{ .use_decl = name }, start);
        }
        if (self.match(.kw_const)) {
            return self.item(.{ .const_def = try self.parseConst(is_pub) }, start);
        }
        return self.fail("expected item (fn/struct/enum/const/use)");
    }

    fn parseConst(self: *Parser, is_public: bool) ParseError!ast.ConstDef {
        const ownership = self.parseOwnership() orelse .owned;
        const name = try self.expectIdent();
        const ty: ?ast.TypeExpr = if (self.match(.colon)) try self.parseType() else null;
        if (!self.check(.eq)) return self.fail("a 'const' needs a value: 'const NAME = value'");
        try self.expect(.eq);
        const value = try self.parseDelimitedExpr();
        _ = self.match(.semicolon);
        return .{ .name = name, .ownership = ownership, .ty = ty, .value = value, .is_public = is_public };
    }

    fn parseFn(self: *Parser, is_public: bool) ParseError!ast.FnDef {
        const name = try self.expectIdent();
        try self.expect(.l_paren);
        var params: std.ArrayList(ast.Param) = .empty;
        errdefer params.deinit(self.allocator);
        if (!self.check(.r_paren)) {
            while (true) {
                const is_comptime = self.match(.kw_comptime);
                const ownership = self.parseOwnership() orelse .owned;
                const pname = try self.expectIdent();
                try self.expect(.colon);
                const ty = try self.parseType();
                try params.append(self.allocator, .{
                    .name = pname,
                    .ownership = ownership,
                    .ty = ty,
                    .is_comptime = is_comptime,
                });
                if (!self.match(.comma)) break;
            }
        }
        try self.expect(.r_paren);

        var return_type: ?ast.TypeExpr = null;
        if (self.match(.arrow)) {
            return_type = try self.parseType();
        }

        var body: ?[]ast.Stmt = null;
        if (self.match(.l_brace)) {
            body = try self.parseBlockBody();
        } else {
            _ = self.match(.semicolon);
        }

        return .{
            .name = name,
            .params = try params.toOwnedSlice(self.allocator),
            .return_type = return_type,
            .body = body,
            .is_public = is_public,
        };
    }

    fn parseStruct(self: *Parser, is_public: bool) ParseError!ast.StructDef {
        const name = try self.expectIdent();
        try self.expect(.l_brace);
        var fields: std.ArrayList(ast.Field) = .empty;
        errdefer fields.deinit(self.allocator);
        while (!self.check(.r_brace) and !self.check(.eof)) {
            const ownership = self.parseOwnership() orelse .owned;
            const fname = try self.expectIdent();
            try self.expect(.colon);
            const ty = try self.parseType();
            _ = self.match(.comma);
            _ = self.match(.semicolon);
            try fields.append(self.allocator, .{
                .name = fname,
                .ty = ty,
                .ownership = ownership,
            });
        }
        try self.expect(.r_brace);
        return .{
            .name = name,
            .fields = try fields.toOwnedSlice(self.allocator),
            .is_public = is_public,
        };
    }

    fn parseEnum(self: *Parser, is_public: bool) ParseError!ast.EnumDef {
        const name = try self.expectIdent();
        try self.expect(.l_brace);
        var variants: std.ArrayList([]const u8) = .empty;
        errdefer variants.deinit(self.allocator);
        var explicit_values: std.ArrayList(?i64) = .empty;
        defer explicit_values.deinit(self.allocator);
        var has_explicit = false;
        while (!self.check(.r_brace) and !self.check(.eof)) {
            const v = try self.expectIdent();
            try variants.append(self.allocator, v);
            var explicit: ?i64 = null;
            if (self.match(.eq)) {
                has_explicit = true;
                const neg = self.match(.minus);
                if (!self.match(.int)) return self.fail("expected integer enum discriminant");
                const magnitude = try self.intFromPrev();
                const signed: ast.IntegerLiteral = if (neg) -magnitude else magnitude;
                if (signed < std.math.minInt(i32) or signed > std.math.maxInt(i32)) {
                    return self.failSpan(tokenSpan(self.prev()), "enum value out of range");
                }
                explicit = @intCast(signed);
            }
            try explicit_values.append(self.allocator, explicit);
            _ = self.match(.comma);
        }
        try self.expect(.r_brace);
        const names = try variants.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(names);
        const values: []const ?i64 = if (has_explicit) try explicit_values.toOwnedSlice(self.allocator) else &.{};
        return .{
            .name = name,
            .variants = names,
            .explicit_values = values,
            .is_public = is_public,
        };
    }

    /// Parse statements up to and including the closing brace. The opening
    /// brace must already have been consumed.
    fn parseBlockBody(self: *Parser) ParseError![]ast.Stmt {
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        errdefer stmts.deinit(self.allocator);
        while (!self.check(.r_brace) and !self.check(.eof)) {
            try stmts.append(self.allocator, try self.parseStmt());
        }
        try self.expect(.r_brace);
        return try stmts.toOwnedSlice(self.allocator);
    }

    /// Parse `{ ... }` as a block expression. The opening brace must already
    /// have been consumed; `start` is that brace token.
    fn parseBlockExpr(self: *Parser, start: Token) ParseError!ast.Expr {
        const stmts = try self.parseBlockBody();
        return self.expr(.{ .block = stmts }, start);
    }

    /// `while cond { ... }`. The condition uses the no-struct-literal
    /// expression parser for the same reason `if` and `match` do: otherwise
    /// `while c { ... }` reads `c { ... }` as a struct literal and swallows
    /// the body. Both `while c { }` and `while (c) { }` fall out of this, the
    /// second because a parenthesized expression is already an expression, so
    /// the CELL v2.0 spelling costs nothing.
    ///
    /// `start` is the first token of the statement: the label when one was
    /// written, so the statement's span (and every diagnostic about the loop)
    /// covers `outer: while ...` from its first byte.
    fn parseWhile(self: *Parser, start: Token, label: ?[]const u8) ParseError!ast.Stmt {
        const cond = try self.parseNoStructLitExpr();
        // parseBlockBody does not consume the opening brace; every caller
        // does it, and forgetting silently swallows the enclosing function's
        // closing brace instead of failing here.
        try self.expect(.l_brace);
        const body = try self.parseBlockBody();
        return self.stmt(.{ .while_stmt = .{ .cond = cond, .body = body, .label = label } }, start);
    }

    /// `loop { ... }` (SPEC 7.6, D-F1): exactly `while true { ... }`, and a
    /// statement. The `loop` keyword has just been consumed. The condition is
    /// a synthesized `true` literal spanning that keyword, so every later
    /// stage sees an ordinary `while_stmt` and none of them has a case of its
    /// own for `loop`. There is no `break` with a value.
    fn parseLoop(self: *Parser, start: Token, label: ?[]const u8) ParseError!ast.Stmt {
        const cond: ast.Expr = .{ .kind = .{ .bool = true }, .span = tokenSpan(self.prev()) };
        try self.expect(.l_brace);
        const body = try self.parseBlockBody();
        return self.stmt(.{ .while_stmt = .{ .cond = cond, .body = body, .label = label } }, start);
    }

    /// Build a fresh synthetic identifier that does not collide with any
    /// source token lexeme. Used by `for` range desugaring so hidden counter
    /// and end bindings cannot shadow user names.
    fn freshForName(self: *Parser, prefix: []const u8) ParseError![]const u8 {
        while (true) {
            const n = self.synthetic_name_counter;
            self.synthetic_name_counter += 1;
            const candidate = try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ prefix, n });
            var clash = false;
            for (self.tokens) |t| {
                if (std.mem.eql(u8, t.lexeme, candidate)) {
                    clash = true;
                    break;
                }
            }
            if (!clash) return candidate;
        }
    }

    /// `for name in start..end { ... }`: Int range iteration, desugared into
    /// a scoped block with a hidden counter and end value, then an ordinary
    /// `while counter < end` (SPEC 7.6). The hidden counter is advanced after
    /// the loop variable copy and before the body, so `continue` reaches the
    /// condition with the next index already staged and `break`/labels reuse
    /// the existing loop lowering unchanged.
    fn parseForRange(self: *Parser, start: Token, label: ?[]const u8) ParseError!ast.Stmt {
        const name = try self.expectIdent();
        if (std.mem.eql(u8, name, "_")) return self.fail("expected a loop binding name, not '_'");
        if (!self.match(.kw_in)) return self.fail("expected 'in' after for binding");
        const start_expr = try self.parseExpr();
        try self.expect(.dot_dot);
        const end_expr = try self.parseNoStructLitExpr();
        try self.expect(.l_brace);
        const body = try self.parseBlockBody();

        const header_span = Span.merge(start_expr.span, end_expr.span);
        const idx_name = try self.freshForName("__cell_for_idx");
        const end_name = try self.freshForName("__cell_for_end");

        const idx_ident_for_init = ast.Expr{ .kind = .{ .ident = idx_name }, .span = header_span };
        const idx_let = ast.Stmt{
            .kind = .{ .let = .{
                .name = idx_name,
                .ownership = .owned,
                .mutable = true,
                .ty = null,
                .value = start_expr,
            } },
            .span = header_span,
        };
        const end_let = ast.Stmt{
            .kind = .{ .let = .{
                .name = end_name,
                .ownership = .copy,
                .mutable = false,
                .ty = null,
                .value = end_expr,
            } },
            .span = header_span,
        };

        const cond_left = try self.allocator.create(ast.Expr);
        cond_left.* = .{ .kind = .{ .ident = idx_name }, .span = header_span };
        const cond_right = try self.allocator.create(ast.Expr);
        cond_right.* = .{ .kind = .{ .ident = end_name }, .span = header_span };
        const cond = ast.Expr{
            .kind = .{ .binary = .{ .op = .lt, .left = cond_left, .right = cond_right } },
            .span = header_span,
        };

        var loop_body: std.ArrayList(ast.Stmt) = .empty;
        errdefer loop_body.deinit(self.allocator);
        try loop_body.append(self.allocator, .{
            .kind = .{ .let = .{
                .name = name,
                .ownership = .copy,
                .mutable = false,
                .ty = null,
                .value = idx_ident_for_init,
            } },
            .span = header_span,
        });
        {
            const incr_left = try self.allocator.create(ast.Expr);
            incr_left.* = .{ .kind = .{ .ident = idx_name }, .span = header_span };
            const incr_right = try self.allocator.create(ast.Expr);
            incr_right.* = .{ .kind = .{ .int = 1 }, .span = header_span };
            const incr_value = ast.Expr{
                .kind = .{ .binary = .{ .op = .add, .left = incr_left, .right = incr_right } },
                .span = header_span,
            };
            try loop_body.append(self.allocator, .{
                .kind = .{ .assign = .{
                    .target = .{ .kind = .{ .ident = idx_name }, .span = header_span },
                    .value = incr_value,
                } },
                .span = header_span,
            });
        }
        try loop_body.appendSlice(self.allocator, body);

        const while_stmt = ast.Stmt{
            .kind = .{ .while_stmt = .{ .cond = cond, .body = try loop_body.toOwnedSlice(self.allocator), .label = label } },
            .span = header_span,
        };
        var block_stmts: std.ArrayList(ast.Stmt) = .empty;
        errdefer block_stmts.deinit(self.allocator);
        try block_stmts.appendSlice(self.allocator, &.{ idx_let, end_let, while_stmt });
        const block_expr = ast.Expr{
            .kind = .{ .block = try block_stmts.toOwnedSlice(self.allocator) },
            .span = self.spanFrom(start),
        };
        return self.stmt(.{ .expr = block_expr }, start);
    }

    /// The optional `:name` after `break` or `continue` (SPEC 7.7).
    fn parseJumpLabel(self: *Parser) ParseError!?[]const u8 {
        if (!self.match(.colon)) return null;
        return try self.expectIdent();
    }

    fn parseStmt(self: *Parser) ParseError!ast.Stmt {
        const saved = self.allow_newline_bit_and;
        self.allow_newline_bit_and = false;
        defer self.allow_newline_bit_and = saved;
        const start = self.current();
        const is_comptime = self.check(.kw_comptime) and (self.peekIs(1, .kw_let) or self.peekIs(1, .kw_var));
        if (is_comptime) _ = self.advance();
        if (self.match(.kw_let) or self.match(.kw_var)) {
            const mutable = self.prev().kind == .kw_var or self.match(.kw_mut);
            if (is_comptime and mutable) return self.fail("a compile-time name cannot change; use a 'comptime { }' block with a 'var' inside");
            const ownership = self.parseOwnership() orelse .owned;
            const name = try self.expectIdent();
            var ty: ?ast.TypeExpr = null;
            if (self.match(.colon)) ty = try self.parseType();
            var value: ?ast.Expr = null;
            if (self.match(.eq)) value = try self.parseExpr();
            if (is_comptime) {
                const written = value orelse return self.fail("a 'comptime let' needs a value");
                if (written.kind != .comptime_expr) {
                    const inner = try self.allocator.create(ast.Expr);
                    inner.* = written;
                    value = .{ .kind = .{ .comptime_expr = .{ .value = inner } }, .span = written.span };
                }
            }
            _ = self.match(.semicolon);
            return self.stmt(.{ .let = .{
                .name = name,
                .ownership = ownership,
                .mutable = mutable,
                .ty = ty,
                .value = value,
                .is_comptime = is_comptime,
            } }, start);
        }
        if (self.match(.kw_return)) {
            var value: ?ast.Expr = null;
            if (!self.check(.semicolon) and !self.check(.r_brace)) {
                value = try self.parseExpr();
            }
            _ = self.match(.semicolon);
            return self.stmt(.{ .return_stmt = value }, start);
        }
        if (self.match(.kw_while)) return self.parseWhile(start, null);
        if (self.match(.kw_loop)) return self.parseLoop(start, null);
        if (self.match(.kw_for)) return self.parseForRange(start, null);
        // `name: while ...`, `name: loop ...` and `name: for ...` (SPEC 7.7).
        // Two tokens decide it, an identifier and then `:`, and no other
        // statement can begin that way: an expression never starts `ident :`
        // (a struct literal's `name: value` sits inside its braces), so this
        // takes nothing from the expression fallthrough below.
        if (self.check(.ident) and self.peekIs(1, .colon)) {
            const label = self.advance().lexeme;
            _ = self.advance(); // the `:`
            if (self.match(.kw_while)) return self.parseWhile(start, label);
            if (self.match(.kw_loop)) return self.parseLoop(start, label);
            if (self.match(.kw_for)) return self.parseForRange(start, label);
            return self.fail("a label must be followed by 'while', 'loop' or 'for'");
        }
        if (self.match(.kw_break)) {
            const label = try self.parseJumpLabel();
            _ = self.match(.semicolon);
            return self.stmt(.{ .break_stmt = .{ .label = label } }, start);
        }
        if (self.match(.kw_continue)) {
            const label = try self.parseJumpLabel();
            _ = self.match(.semicolon);
            return self.stmt(.{ .continue_stmt = .{ .label = label } }, start);
        }

        // Either an assignment or a bare expression statement. Parse the
        // expression first, then look for `=`. That keeps one code path for
        // `x = e`, `x.y = e` and `f(x)` with no backtracking.
        const lhs = try self.parseExpr();
        if (self.match(.eq)) {
            const value = try self.parseExpr();
            _ = self.match(.semicolon);
            return self.stmt(.{ .assign = .{ .target = lhs, .value = value } }, start);
        }
        if (compoundAssignOp(self.current().kind)) |op| {
            _ = self.advance();
            const rhs = try self.parseExpr();
            _ = self.match(.semicolon);
            const left_ptr = try self.allocator.create(ast.Expr);
            left_ptr.* = lhs;
            const right_ptr = try self.allocator.create(ast.Expr);
            right_ptr.* = rhs;
            const value = ast.Expr{
                .kind = .{ .binary = .{ .op = op, .left = left_ptr, .right = right_ptr } },
                .span = Span.merge(lhs.span, rhs.span),
            };
            return self.stmt(.{ .assign = .{ .target = lhs, .value = value } }, start);
        }
        _ = self.match(.semicolon);
        return self.stmt(.{ .expr = lhs }, start);
    }

    fn parseExpr(self: *Parser) ParseError!ast.Expr {
        return try self.parseBinary(0);
    }

    fn parseDelimitedExpr(self: *Parser) ParseError!ast.Expr {
        const saved = self.allow_newline_bit_and;
        self.allow_newline_bit_and = true;
        defer self.allow_newline_bit_and = saved;
        return try self.parseExpr();
    }

    fn parseBinary(self: *Parser, min_prec: u8) ParseError!ast.Expr {
        var left = try self.parseUnary();
        while (true) {
            const op_kind = self.current().kind;
            if (op_kind == .amp and !self.allow_newline_bit_and and
                self.current().line > self.prev().line) break;
            const prec = binaryPrec(op_kind) orelse break;
            if (prec < min_prec) break;
            const op = tokenToBinary(op_kind) orelse return self.fail("bad binary op");
            _ = self.advance();
            const right = try self.parseBinary(prec + 1);
            const left_ptr = try self.allocator.create(ast.Expr);
            left_ptr.* = left;
            const right_ptr = try self.allocator.create(ast.Expr);
            right_ptr.* = right;
            left = .{
                .kind = .{ .binary = .{ .op = op, .left = left_ptr, .right = right_ptr } },
                .span = Span.merge(left_ptr.span, right_ptr.span),
            };
        }
        return left;
    }

    fn parseUnary(self: *Parser) ParseError!ast.Expr {
        const start = self.current();
        if (self.match(.minus)) {
            return self.unary(.neg, try self.parseUnary(), start);
        }
        if (self.match(.tilde)) {
            return self.unary(.bit_not, try self.parseUnary(), start);
        }
        if (self.match(.bang)) {
            return self.unary(.not, try self.parseUnary(), start);
        }
        if (self.match(.amp)) {
            // Three spellings of one unique borrow: `&mut x` (Rust), `&var x`
            // (the CELL v2.0 surface), and `&exclusive x` (this language's own
            // keyword). They are the SAME node, so borrowck, typecheck and
            // codegen need no case for the new one -- `refKind` already
            // normalizes every sigil to a LoanKind, and R15 already compares
            // sigil-derived modes against the parameter's.
            const exclusive = self.match(.kw_mut) or
                self.match(.kw_exclusive) or
                self.match(.kw_var);
            const operand = try self.parseUnary();
            return self.unary(if (exclusive) .ref_exclusive else .ref_shared, operand, start);
        }
        return try self.parsePostfix();
    }

    fn unary(self: *Parser, op: ast.UnaryOp, operand: ast.Expr, start: Token) ParseError!ast.Expr {
        const p = try self.allocator.create(ast.Expr);
        p.* = operand;
        return self.expr(.{ .unary = .{ .op = op, .operand = p } }, start);
    }

    /// A primary expression followed by any number of `.field`, `(args)`, and
    /// `[index]` suffixes, so `a.b(c)[i].d` becomes a chain instead of a
    /// flattened name. `[` after a primary is indexing; a list literal is
    /// only a primary.
    fn parsePostfix(self: *Parser) ParseError!ast.Expr {
        const start = self.current();
        var e = try self.parsePrimary();
        while (true) {
            if (self.match(.dot)) {
                const name = try self.expectIdent();
                const base = try self.allocator.create(ast.Expr);
                base.* = e;
                e = self.expr(.{ .field = .{ .base = base, .name = name } }, start);
                continue;
            }
            if (self.match(.l_paren)) {
                const args = try self.parseCallArgs();
                const callee = try self.allocator.create(ast.Expr);
                callee.* = e;
                e = self.expr(.{ .call = .{ .callee = callee, .args = args } }, start);
                continue;
            }
            if (self.match(.l_bracket)) {
                const saved = self.no_struct_lit;
                self.no_struct_lit = false;
                const index = try self.parseDelimitedExpr();
                self.no_struct_lit = saved;
                try self.expect(.r_bracket);
                const base = try self.allocator.create(ast.Expr);
                base.* = e;
                const idx = try self.allocator.create(ast.Expr);
                idx.* = index;
                e = self.expr(.{ .index = .{ .base = base, .index = idx } }, start);
                continue;
            }
            break;
        }
        return e;
    }

    /// Parse `expr, expr, ...)`. The opening paren must already be consumed.
    fn parseCallArgs(self: *Parser) ParseError![]ast.Expr {
        var args: std.ArrayList(ast.Expr) = .empty;
        errdefer args.deinit(self.allocator);
        const saved = self.no_struct_lit;
        self.no_struct_lit = false;
        defer self.no_struct_lit = saved;
        if (!self.check(.r_paren)) {
            while (true) {
                try args.append(self.allocator, try self.parseDelimitedExpr());
                if (!self.match(.comma)) break;
            }
        }
        try self.expect(.r_paren);
        return try args.toOwnedSlice(self.allocator);
    }

    fn parsePrimary(self: *Parser) ParseError!ast.Expr {
        const start = self.current();
        // Ownership keywords are allowed as expression prefixes in call
        // arguments: `add(shared 40, shared 2)`. The written keyword is kept
        // on `.annotated` so later stages can recover it.
        if (self.parseOwnership()) |own| {
            const inner = try self.parseUnary();
            const p = try self.allocator.create(ast.Expr);
            p.* = inner;
            return self.expr(.{ .annotated = .{ .ownership = own, .value = p } }, start);
        }
        if (self.match(.kw_comptime)) {
            if (self.check(.kw_let) or self.check(.kw_var)) {
                return self.fail("'comptime let' is a statement and cannot be used as a value");
            }
            // `comptime { }` is just the block. Anything else runs to the end
            // of the expression, so `comptime a + b` forces the sum.
            const inner = if (self.check(.l_brace)) try self.parsePrimary() else try self.parseBinary(0);
            const p = try self.allocator.create(ast.Expr);
            p.* = inner;
            return self.expr(.{ .comptime_expr = .{ .value = p } }, start);
        }
        if (self.match(.int)) {
            return self.expr(.{ .int = try self.intFromPrev() }, start);
        }
        if (self.match(.float)) {
            return self.expr(.{ .float = try self.floatFromPrev() }, start);
        }
        if (self.match(.string)) {
            return self.expr(.{ .string = try self.stringValue(self.prev().lexeme) }, start);
        }
        if (self.check(.multiline_string)) {
            return self.expr(.{ .string = try self.multilineStringValue() }, start);
        }
        if (self.match(.kw_true)) return self.expr(.{ .bool = true }, start);
        if (self.match(.kw_false)) return self.expr(.{ .bool = false }, start);
        if (self.match(.kw_none)) {
            if (self.check(.l_paren)) return self.fail("'None' takes no operand");
            return self.expr(.{ .wrap = .{ .ctor = .none, .operand = null } }, start);
        }
        if (self.matchCtor()) |ctor| {
            try self.expect(.l_paren);
            const saved = self.no_struct_lit;
            self.no_struct_lit = false;
            const inner = try self.parseDelimitedExpr();
            self.no_struct_lit = saved;
            try self.expect(.r_paren);
            const p = try self.allocator.create(ast.Expr);
            p.* = inner;
            return self.expr(.{ .wrap = .{ .ctor = ctor, .operand = p } }, start);
        }
        if (self.match(.ident)) {
            const name = self.prev().lexeme;
            if (!self.no_struct_lit) {
                if (self.check(.l_brace)) return try self.parseStructLit(name, start);
                // Only consume the qualifier when a brace proves this is a
                // literal head. Ordinary field/call chains remain postfix ASTs.
                if (self.check(.dot) and self.peekIs(1, .ident) and self.peekIs(2, .l_brace)) {
                    _ = self.advance();
                    const part = self.advance().lexeme;
                    const qualified = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, part });
                    return try self.parseStructLit(qualified, start);
                }
            }
            return self.expr(.{ .ident = name }, start);
        }
        if (self.match(.l_paren)) {
            const saved = self.no_struct_lit;
            self.no_struct_lit = false;
            const e = try self.parseDelimitedExpr();
            self.no_struct_lit = saved;
            try self.expect(.r_paren);
            return .{ .kind = e.kind, .span = self.spanFrom(start) };
        }
        if (self.match(.l_bracket)) return try self.parseListLit(start);
        if (self.match(.l_brace)) return try self.parseBlockExpr(start);
        if (self.match(.kw_if)) return try self.parseIf(start);
        if (self.match(.kw_match)) return try self.parseMatch(start);
        if (self.check(.invalid)) return self.failInvalid();
        return self.fail("expected expression");
    }

    /// `Name { field: expr, ... }`. The name is consumed; the brace is not.
    fn parseStructLit(self: *Parser, name: []const u8, start: Token) ParseError!ast.Expr {
        try self.expect(.l_brace);
        const saved = self.no_struct_lit;
        self.no_struct_lit = false;
        defer self.no_struct_lit = saved;

        var fields: std.ArrayList(ast.FieldInit) = .empty;
        errdefer fields.deinit(self.allocator);
        while (!self.check(.r_brace) and !self.check(.eof)) {
            const fstart = self.current();
            const fname = try self.expectIdent();
            // `Name { x }` is shorthand for `Name { x: x }`.
            const value = if (self.match(.colon))
                try self.parseDelimitedExpr()
            else
                self.expr(.{ .ident = fname }, fstart);
            try fields.append(self.allocator, .{
                .name = fname,
                .value = value,
                .span = self.spanFrom(fstart),
            });
            if (!self.match(.comma)) break;
        }
        try self.expect(.r_brace);
        return self.expr(.{ .struct_lit = .{
            .name = name,
            .fields = try fields.toOwnedSlice(self.allocator),
        } }, start);
    }

    /// `[]` or `[a, b, c]`. The opening bracket is already consumed.
    fn parseListLit(self: *Parser, start: Token) ParseError!ast.Expr {
        const saved = self.no_struct_lit;
        self.no_struct_lit = false;
        defer self.no_struct_lit = saved;

        var items: std.ArrayList(ast.Expr) = .empty;
        errdefer items.deinit(self.allocator);
        while (!self.check(.r_bracket) and !self.check(.eof)) {
            try items.append(self.allocator, try self.parseDelimitedExpr());
            if (!self.match(.comma)) break;
        }
        try self.expect(.r_bracket);
        return self.expr(.{ .list_lit = try items.toOwnedSlice(self.allocator) }, start);
    }

    /// `if cond { ... } else { ... }`. The `if` keyword is already consumed.
    fn parseIf(self: *Parser, start: Token) ParseError!ast.Expr {
        const cond = try self.parseNoStructLitExpr();
        const then_start = self.current();
        try self.expect(.l_brace);
        const then_body = try self.parseBlockExpr(then_start);

        var else_body: ?*ast.Expr = null;
        if (self.match(.kw_else)) {
            const else_start = self.current();
            const e = if (self.match(.kw_if))
                try self.parseIf(else_start)
            else blk: {
                try self.expect(.l_brace);
                break :blk try self.parseBlockExpr(else_start);
            };
            const p = try self.allocator.create(ast.Expr);
            p.* = e;
            else_body = p;
        }

        const cond_ptr = try self.allocator.create(ast.Expr);
        cond_ptr.* = cond;
        const then_ptr = try self.allocator.create(ast.Expr);
        then_ptr.* = then_body;
        return self.expr(.{ .if_expr = .{
            .cond = cond_ptr,
            .then_body = then_ptr,
            .else_body = else_body,
        } }, start);
    }

    /// `match scrutinee { pattern => expr, ... }`. `match` is consumed.
    fn parseMatch(self: *Parser, start: Token) ParseError!ast.Expr {
        const scrutinee = try self.parseNoStructLitExpr();
        try self.expect(.l_brace);

        var arms: std.ArrayList(ast.MatchArm) = .empty;
        errdefer arms.deinit(self.allocator);
        while (!self.check(.r_brace) and !self.check(.eof)) {
            const arm_start = self.current();
            const arm_pattern = try self.parsePattern();
            // `pattern if cond => body`. Reuses kw_if and needs no new token.
            // The guard is a normal expression: a `{` after it would be a
            // struct literal, not a body, because the body is introduced by
            // `=>` rather than by a brace.
            var guard_ptr: ?*ast.Expr = null;
            if (self.match(.kw_if)) {
                const guard = try self.parseDelimitedExpr();
                const g = try self.allocator.create(ast.Expr);
                g.* = guard;
                guard_ptr = g;
            }
            try self.expect(.fat_arrow);
            const body = try self.parseDelimitedExpr();
            const body_ptr = try self.allocator.create(ast.Expr);
            body_ptr.* = body;
            try arms.append(self.allocator, .{
                .pattern = arm_pattern,
                .guard = guard_ptr,
                .body = body_ptr,
                .span = self.spanFrom(arm_start),
            });
            if (!self.match(.comma)) break;
        }
        try self.expect(.r_brace);

        const scrut_ptr = try self.allocator.create(ast.Expr);
        scrut_ptr.* = scrutinee;
        return self.expr(.{ .match_expr = .{
            .scrutinee = scrut_ptr,
            .arms = try arms.toOwnedSlice(self.allocator),
        } }, start);
    }

    /// Parse an expression in a position where a following `{` opens a body
    /// rather than a struct literal.
    fn parseNoStructLitExpr(self: *Parser) ParseError!ast.Expr {
        const saved = self.no_struct_lit;
        self.no_struct_lit = true;
        defer self.no_struct_lit = saved;
        return try self.parseDelimitedExpr();
    }

    fn parsePattern(self: *Parser) ParseError!ast.Pattern {
        const start = self.current();
        if (self.check(.invalid)) return self.failInvalid();
        if (self.match(.minus)) {
            if (self.match(.int)) {
                const v = try self.intFromPrev();
                return self.patternNode(.{ .int = -v }, start);
            }
            if (self.match(.float)) {
                const v = try self.floatFromPrev();
                return self.patternNode(.{ .float = -v }, start);
            }
            return self.fail("expected a number after '-' in pattern");
        }
        if (self.match(.int)) {
            return self.patternNode(.{ .int = try self.intFromPrev() }, start);
        }
        if (self.match(.float)) {
            return self.patternNode(.{ .float = try self.floatFromPrev() }, start);
        }
        if (self.match(.string)) {
            return self.patternNode(.{ .string = try self.stringValue(self.prev().lexeme) }, start);
        }
        if (self.check(.multiline_string)) {
            return self.patternNode(.{ .string = try self.multilineStringValue() }, start);
        }
        if (self.match(.kw_true)) return self.patternNode(.{ .bool = true }, start);
        if (self.match(.kw_false)) return self.patternNode(.{ .bool = false }, start);
        if (self.match(.kw_none)) {
            return self.patternNode(.{ .wrap_pattern = .{ .ctor = .none, .binding = null } }, start);
        }
        if (self.matchCtor()) |ctor| {
            try self.expect(.l_paren);
            const mode = self.parseOwnership();
            if (!self.match(.ident)) return self.fail("expected a binding or '_' inside the pattern");
            const name = self.prev().lexeme;
            const binding: ?[]const u8 = if (std.mem.eql(u8, name, "_")) null else name;
            try self.expect(.r_paren);
            return self.patternNode(.{ .wrap_pattern = .{ .ctor = ctor, .binding = binding, .mode = mode } }, start);
        }
        if (self.match(.ident)) {
            const name = self.prev().lexeme;
            // `_` lexes as an identifier, so the wildcard is a lexeme test.
            if (std.mem.eql(u8, name, "_")) return self.patternNode(.wildcard, start);
            if (self.match(.dot)) {
                var enum_name = name;
                var variant = try self.expectIdent();
                if (self.match(.dot)) {
                    enum_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, variant });
                    variant = try self.expectIdent();
                    if (self.check(.dot)) return self.fail("enum pattern permits only one module qualifier");
                }
                return self.patternNode(.{ .enum_variant = .{
                    .enum_name = enum_name,
                    .variant = variant,
                } }, start);
            }
            // A leading uppercase letter means a variant; anything else binds.
            if (std.ascii.isUpper(name[0])) {
                return self.patternNode(.{ .enum_variant = .{
                    .enum_name = null,
                    .variant = name,
                } }, start);
            }
            return self.patternNode(.{ .binding = name }, start);
        }
        return self.fail("expected pattern");
    }

    fn parsePath(self: *Parser) ParseError![]const u8 {
        const first = try self.expectIdent();
        if (!self.check(.dot)) return first;
        var path = first;
        while (self.match(.dot)) {
            const part = try self.expectIdent();
            path = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ path, part });
        }
        return path;
    }

    fn parseType(self: *Parser) ParseError!ast.TypeExpr {
        if (self.match(.l_bracket)) {
            const inner = try self.parseType();
            try self.expect(.r_bracket);
            const p = try self.allocator.create(ast.TypeExpr);
            p.* = inner;
            return .{ .list = p };
        }
        // ownership prefix on types: shared T, exclusive T, arc T
        if (self.parseOwnership()) |own| {
            const inner = try self.parseType();
            const p = try self.allocator.create(ast.TypeExpr);
            p.* = inner;
            return .{ .ref = .{ .ownership = own, .inner = p } };
        }
        var ty: ast.TypeExpr = blk: {
            // `()` is the unit type (SPEC 3.5). The lexer has already dropped
            // whitespace, so `( )` is the same tokens as `()`. Anything inside
            // the parens is a tuple, which this grammar does not have: fail
            // closed rather than taking the first element as a grouped type.
            if (self.match(.l_paren)) {
                if (!self.match(.r_paren)) {
                    return self.fail("tuples are not implemented; () is the unit type");
                }
                break :blk .unit;
            }
            var name = try self.expectIdent();
            if (self.match(.dot)) {
                const part = try self.expectIdent();
                name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, part });
                if (self.check(.dot)) return self.fail("type name permits only one module qualifier");
            }
            var named: ast.TypeExpr = .{ .name = name };
            if (self.check(.lt)) {
                // `Result<T, E>` is the one type that takes arguments (SPEC 3.4).
                // Any other `Name<` is refused here, at the `<`, rather than left
                // to fail as a stray token further on. The lexer has no `>>`
                // token, so a nested `Result<Int, Result<Int, Int>>` closes one
                // `>` at a time.
                if (!std.mem.eql(u8, name, "Result")) {
                    return self.fail("generic types are not implemented; only Result<T, E> takes type arguments");
                }
                _ = self.match(.lt);
                const ok = try self.allocator.create(ast.TypeExpr);
                ok.* = try self.parseType();
                if (!self.match(.comma)) return self.fail("Result takes exactly two type arguments, Result<T, E>");
                const err = try self.allocator.create(ast.TypeExpr);
                err.* = try self.parseType();
                if (!self.matchTypeClose()) return self.fail("Result takes exactly two type arguments, Result<T, E>");
                named = .{ .result = .{ .ok = ok, .err = err } };
            }
            break :blk named;
        };
        if (self.match(.question)) {
            const p = try self.allocator.create(ast.TypeExpr);
            p.* = ty;
            ty = .{ .optional = p };
        }
        return ty;
    }

    fn parseOwnership(self: *Parser) ?ast.Ownership {
        if (self.match(.kw_owned)) return .owned;
        if (self.match(.kw_shared)) return .shared;
        if (self.match(.kw_exclusive)) return .exclusive;
        if (self.match(.kw_arc)) return .arc;
        if (self.match(.kw_copy)) return .copy;
        return null;
    }

    /// `Some`, `Ok` or `Err` (the three constructors that take an operand).
    fn matchCtor(self: *Parser) ?ast.Ctor {
        if (self.match(.kw_some)) return .some;
        if (self.match(.kw_ok)) return .ok;
        if (self.match(.kw_err)) return .err;
        return null;
    }

    fn binaryPrec(kind: TokenKind) ?u8 {
        return switch (kind) {
            .pipe_pipe => 1,
            .amp_amp => 2,
            .pipe => 3,
            .caret => 4,
            .amp => 5,
            .eq_eq, .ne => 6,
            .lt, .le, .gt, .ge => 7,
            .shl, .shr => 8,
            .plus, .minus => 9,
            .star, .slash, .percent => 10,
            else => null,
        };
    }

    fn compoundAssignOp(kind: TokenKind) ?ast.BinaryOp {
        return switch (kind) {
            .plus_eq => .add,
            .minus_eq => .sub,
            .star_eq => .mul,
            .slash_eq => .div,
            .percent_eq => .rem,
            .amp_eq => .bit_and,
            .pipe_eq => .bit_or,
            .caret_eq => .bit_xor,
            .shl_eq => .shl,
            .shr_eq => .shr,
            else => null,
        };
    }

    fn tokenToBinary(kind: TokenKind) ?ast.BinaryOp {
        return switch (kind) {
            .plus => .add,
            .minus => .sub,
            .star => .mul,
            .slash => .div,
            .percent => .rem,
            .eq_eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            .amp_amp => .and_op,
            .pipe_pipe => .or_op,
            .amp => .bit_and,
            .pipe => .bit_or,
            .caret => .bit_xor,
            .shl => .shl,
            .shr => .shr,
            else => null,
        };
    }

    // ── span plumbing ───────────────────────────────────────────────────

    fn tokenSpan(t: Token) Span {
        return .{ .start = t.start, .end = t.end, .line = t.line, .column = t.column };
    }

    /// Span from `start` through the last token this parser consumed.
    fn spanFrom(self: *const Parser, start: Token) Span {
        const s = tokenSpan(start);
        if (self.index == 0) return s;
        const last = self.prev();
        return .{
            .start = s.start,
            .end = @max(s.end, last.end),
            .line = s.line,
            .column = s.column,
        };
    }

    fn expr(self: *const Parser, kind: ast.Expr.Kind, start: Token) ast.Expr {
        return .{ .kind = kind, .span = self.spanFrom(start) };
    }

    fn stmt(self: *const Parser, kind: ast.Stmt.Kind, start: Token) ast.Stmt {
        return .{ .kind = kind, .span = self.spanFrom(start) };
    }

    fn item(self: *const Parser, kind: ast.Item.Kind, start: Token) ast.Item {
        return .{ .kind = kind, .span = self.spanFrom(start) };
    }

    fn patternNode(self: *const Parser, kind: ast.Pattern.Kind, start: Token) ast.Pattern {
        return .{ .kind = kind, .span = self.spanFrom(start) };
    }

    // ── token cursor ────────────────────────────────────────────────────

    fn current(self: *const Parser) Token {
        if (self.pending_gt) |token| return token;
        if (self.index >= self.tokens.len) {
            // Past the end: report at the last real token so a truncated file
            // does not produce a 0:0 location.
            if (self.tokens.len == 0) {
                return .{ .kind = .eof, .lexeme = "", .start = 0, .end = 0, .line = 1, .column = 1 };
            }
            const last = self.tokens[self.tokens.len - 1];
            return .{
                .kind = .eof,
                .lexeme = "",
                .start = last.end,
                .end = last.end,
                .line = last.line,
                .column = last.column,
            };
        }
        return self.tokens[self.index];
    }

    fn prev(self: *const Parser) Token {
        return self.last_token orelse self.tokens[self.index - 1];
    }

    fn advance(self: *Parser) Token {
        const t = self.current();
        if (self.pending_gt != null) {
            self.pending_gt = null;
        } else if (self.index < self.tokens.len) {
            self.index += 1;
        }
        self.last_token = t;
        return t;
    }

    fn check(self: *const Parser, kind: TokenKind) bool {
        return self.current().kind == kind;
    }

    /// Whether the token `offset` places past the current one is `kind`.
    /// Bounded: a peek past the end is a mismatch, never an index out of
    /// range (a hand-built token slice in a test need not end in `eof`).
    fn peekIs(self: *const Parser, offset: usize, kind: TokenKind) bool {
        if (self.pending_gt != null and offset == 0) return self.check(kind);
        const i = self.index + offset - @as(usize, if (self.pending_gt != null) 1 else 0);
        if (i >= self.tokens.len) return false;
        return self.tokens[i].kind == kind;
    }

    fn match(self: *Parser, kind: TokenKind) bool {
        if (self.check(kind)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    /// A shift token closes two nested generic argument lists only in a
    /// type context. The lexer and expression parser still see `>>` as one
    /// operator; the original immutable token buffer is never rewritten.
    fn matchTypeClose(self: *Parser) bool {
        if (self.match(.gt)) return true;
        if (!self.check(.shr)) return false;
        const token = self.advance();
        var first = token;
        first.kind = .gt;
        first.lexeme = token.lexeme[0..1];
        first.end = first.start + 1;
        var second = first;
        second.start += 1;
        second.end += 1;
        second.column += 1;
        second.lexeme = token.lexeme[1..2];
        self.pending_gt = second;
        self.last_token = first;
        return true;
    }

    fn expect(self: *Parser, kind: TokenKind) ParseError!void {
        if (!self.match(kind)) return self.fail("unexpected token");
    }

    fn expectIdent(self: *Parser) ParseError![]const u8 {
        if (self.check(.kw_comptime)) return self.fail("'comptime' is a reserved word and cannot be a name");
        if (self.match(.ident)) return self.prev().lexeme;
        return self.fail("expected identifier");
    }

    /// Strip the surrounding quotes from a string token and decode SPEC 2.8
    /// escapes into the parser arena. Decode shrinks the byte count (`"\n"`
    /// is one byte, not two), so the result is never a slice of the lexeme.
    /// Supports simple Cell escapes, Zig byte escapes and Unicode scalars.
    /// Byte escapes remain bytes; Unicode scalars are encoded as UTF-8.
    fn stringValue(self: *Parser, raw: []const u8) ParseError![]const u8 {
        const inner = if (raw.len >= 2) raw[1 .. raw.len - 1] else raw[0..0];
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        var i: usize = 0;
        while (i < inner.len) {
            if (inner[i] != '\\') {
                try buf.append(self.allocator, inner[i]);
                i += 1;
                continue;
            }
            if (i + 1 >= inner.len) {
                return self.failSpan(tokenSpan(self.prev()), "unknown string escape");
            }
            if (inner[i + 1] == 'x' or inner[i + 1] == 'u') {
                const byte_escape = inner[i + 1] == 'x';
                const scalar = switch (std.zig.string_literal.parseEscapeSequence(inner, &i)) {
                    .success => |value| value,
                    .failure => |failure| return self.failSpan(tokenSpan(self.prev()), switch (failure) {
                        .expected_hex_digit => "byte escape requires two hexadecimal digits",
                        .expected_lbrace => "Unicode escape requires '{'",
                        .empty_unicode_escape_sequence => "Unicode escape requires hexadecimal digits",
                        .expected_hex_digit_or_rbrace, .expected_rbrace => "Unicode escape requires hexadecimal digits and '}'",
                        .invalid_unicode_codepoint => "Unicode escape is not a valid scalar value",
                        else => "unknown string escape",
                    }),
                };
                if (byte_escape) {
                    try buf.append(self.allocator, @intCast(scalar));
                } else {
                    var encoded: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(scalar, &encoded) catch
                        return self.failSpan(tokenSpan(self.prev()), "Unicode escape is not a valid scalar value");
                    try buf.appendSlice(self.allocator, encoded[0..len]);
                }
                continue;
            }
            const decoded: u8 = switch (inner[i + 1]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                '"' => '"',
                '0' => 0,
                else => return self.failSpan(tokenSpan(self.prev()), "unknown string escape"),
            };
            try buf.append(self.allocator, decoded);
            i += 2;
        }
        return try buf.toOwnedSlice(self.allocator);
    }

    /// Join consecutive `\\...` multiline string lines into one byte string.
    /// Each line's two leading backslashes are stripped; adjacent lines get a
    /// single newline between them, with none after the last. Lines contain
    /// no escapes (SPEC 2.8).
    fn multilineStringValue(self: *Parser) ParseError![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        var first = true;
        while (self.match(.multiline_string)) {
            const raw = self.prev().lexeme;
            if (!first) try buf.append(self.allocator, '\n');
            first = false;
            try buf.appendSlice(self.allocator, raw[2..]);
        }
        return try buf.toOwnedSlice(self.allocator);
    }

    /// Record where and why the parse failed, then return the error. Only the
    /// first failure is kept: later ones are consequences of it.
    fn failSpan(self: *Parser, span: Span, msg: []const u8) ParseError {
        if (self.last_error == null) {
            self.last_error = .{ .span = span, .message = msg };
        }
        return error.UnexpectedToken;
    }

    fn fail(self: *Parser, msg: []const u8) ParseError {
        return self.failSpan(tokenSpan(self.current()), msg);
    }

    fn failInvalid(self: *Parser) ParseError {
        return self.fail(invalidTokenMessage(self.current().lexeme));
    }

    /// Base 0 so `0x`/`0b`/`0o` prefixes select the radix. Underscores in a
    /// well-formed lexeme are ignored by `parseInt`.
    fn intFromPrev(self: *Parser) ParseError!ast.IntegerLiteral {
        return std.fmt.parseInt(u64, self.prev().lexeme, 0) catch {
            return self.failSpan(tokenSpan(self.prev()), "invalid integer literal");
        };
    }

    fn floatFromPrev(self: *Parser) ParseError!f64 {
        return std.fmt.parseFloat(f64, self.prev().lexeme) catch {
            return self.failSpan(tokenSpan(self.prev()), "invalid float literal");
        };
    }
};

fn hasHexPrefix(lexeme: []const u8) bool {
    return lexeme.len >= 2 and lexeme[0] == '0' and (lexeme[1] == 'x' or lexeme[1] == 'X');
}

fn looksLikeNumberLexeme(lexeme: []const u8) bool {
    if (lexeme.len == 0) return false;
    return std.ascii.isDigit(lexeme[0]);
}

fn invalidTokenMessage(lexeme: []const u8) []const u8 {
    if (lexeme.len > 0 and lexeme[0] == '"') return "unterminated string literal";
    if (hasHexPrefix(lexeme)) {
        // A malformed hex float keeps its prefix; valid forms are `.float`
        // tokens and never reach this diagnostic.
        if (std.mem.indexOfScalar(u8, lexeme, '.') != null or
            std.mem.indexOfScalar(u8, lexeme, 'p') != null or
            std.mem.indexOfScalar(u8, lexeme, 'P') != null)
            return "invalid hexadecimal float literal";
        return "invalid integer literal";
    }
    if (looksLikeNumberLexeme(lexeme)) {
        if (std.mem.indexOfScalar(u8, lexeme, '.') != null) return "invalid float literal";
        for (lexeme) |c| {
            if (c == 'e' or c == 'E') return "invalid float literal";
        }
        return "invalid integer literal";
    }
    return "unexpected token";
}

// ── tests ───────────────────────────────────────────────────────────────

const TestParse = struct {
    arena: std.heap.ArenaAllocator,
    module: ast.Module,

    fn deinit(self: *TestParse) void {
        self.arena.deinit();
    }
};

fn parseForTest(src: []const u8) !TestParse {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    var lex = lexer.Lexer.init(src, "t.cell");
    const toks = try lex.tokenizeAll(alloc);
    var p = Parser.init(alloc, toks.items, "t.cell");
    const module = try p.parseModule();
    return .{ .arena = arena, .module = module };
}

/// The parse error message for a source that must not parse.
fn parseErrorFor(src: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lex = lexer.Lexer.init(src, "t.cell");
    const toks = try lex.tokenizeAll(alloc);
    var p = Parser.init(alloc, toks.items, "t.cell");
    if (p.parseModule()) |_| return error.ParsedButShouldNot else |_| {}
    return (p.last_error orelse return error.NoErrorRecorded).message;
}

test "Result<T, E> parses as a result type, nested and optional" {
    var tp = try parseForTest(
        \\pub fn read(shared p: String) -> Result<Int, Result<[Int], String>>?;
    );
    defer tp.deinit();
    const f = tp.module.items[0].kind.fn_def;
    const ret = f.return_type.?;
    // `?` wraps the whole Result, as it wraps a whole `[Int]`.
    const inner = ret.optional.*;
    try std.testing.expectEqualStrings("Int", inner.result.ok.name);
    // The nested `>>` closes one `>` at a time: the lexer has no shift token.
    const nested = inner.result.err.result;
    try std.testing.expectEqualStrings("Int", nested.ok.list.name);
    try std.testing.expectEqualStrings("String", nested.err.name);
}

test "type arguments are refused on anything but Result, and Result takes two" {
    try std.testing.expectEqualStrings(
        "generic types are not implemented; only Result<T, E> takes type arguments",
        try parseErrorFor("pub fn f(owned v: Vec<Int>);"),
    );
    try std.testing.expectEqualStrings(
        "Result takes exactly two type arguments, Result<T, E>",
        try parseErrorFor("pub fn f() -> Result<Int>;"),
    );
    try std.testing.expectEqualStrings(
        "Result takes exactly two type arguments, Result<T, E>",
        try parseErrorFor("pub fn f() -> Result<Int, Int, Int>;"),
    );
}

/// The single statement of the single function in a parsed module.
fn onlyStmt(module: ast.Module) ast.Stmt {
    return module.items[0].kind.fn_def.body.?[0];
}

test "compound assignment desugars to the binary operation over the same target" {
    var parsed = try parseForTest(
        \\pub fn f() {
        \\  var x = 1
        \\  x += 2
        \\  x -= 3
        \\  x *= 4
        \\  x /= 5
        \\  x %= 6
        \\  x &= 7
        \\  x |= 8
        \\  x ^= 9
        \\  x <<= 10
        \\  x >>= 11
        \\}
    );
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    const expected = [_]ast.BinaryOp{ .add, .sub, .mul, .div, .rem, .bit_and, .bit_or, .bit_xor, .shl, .shr };
    try std.testing.expectEqual(@as(usize, 11), body.len);
    for (expected, 0..) |op, i| {
        const assignment = body[i + 1].kind.assign;
        try std.testing.expectEqualStrings("x", assignment.target.kind.ident);
        const binary = assignment.value.kind.binary;
        try std.testing.expectEqual(op, binary.op);
        try std.testing.expectEqualStrings("x", binary.left.kind.ident);
        try std.testing.expectEqual(@as(i64, @intCast(i + 2)), binary.right.kind.int);
    }
}

test "multiline string lines join with newlines between them and no escapes" {
    var parsed = try parseForTest("pub fn main() {\n    take(\n        \\\\alpha\n        \\\\beta\n        \\\\\n        \\\\gamma\n    )\n}");
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    const value = body[0].kind.expr.kind.call.args[0];
    try std.testing.expectEqualStrings("alpha\nbeta\n\ngamma", value.kind.string);
}

test "for range desugars to a scoped while with immutable loop binding" {
    var parsed = try parseForTest(
        \\pub fn f() {
        \\  outer: for i in 0..4 {
        \\    take(i)
        \\  }
        \\}
    );
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    const block = body[0].kind.expr.kind.block;
    try std.testing.expectEqual(@as(usize, 3), block.len);
    const idx_let = block[0].kind.let;
    try std.testing.expect(idx_let.mutable);
    try std.testing.expect(std.mem.startsWith(u8, idx_let.name, "__cell_for_idx_"));
    const end_let = block[1].kind.let;
    try std.testing.expect(!end_let.mutable);
    try std.testing.expect(std.mem.startsWith(u8, end_let.name, "__cell_for_end_"));
    const loop_stmt = block[2].kind.while_stmt;
    try std.testing.expectEqualStrings("outer", loop_stmt.label.?);
    try std.testing.expectEqual(ast.BinaryOp.lt, loop_stmt.cond.kind.binary.op);
    try std.testing.expectEqual(@as(usize, 3), loop_stmt.body.len);
    const user_binding = loop_stmt.body[0].kind.let;
    try std.testing.expectEqualStrings("i", user_binding.name);
    try std.testing.expectEqual(ast.Ownership.copy, user_binding.ownership);
    try std.testing.expectEqual(@as(i64, 0), block[0].kind.let.value.?.kind.int);
    try std.testing.expectEqual(ast.BinaryOp.add, loop_stmt.body[1].kind.assign.value.kind.binary.op);
    try std.testing.expectEqualStrings("take", loop_stmt.body[2].kind.expr.kind.call.callee.kind.ident);
}

test "enum explicit discriminants parse and compute following implicit values" {
    var tp = try parseForTest(
        \\pub enum Code { Zero = 0, Ten = 10, Eleven, Neg = -2, Next }
    );
    defer tp.deinit();
    const e = tp.module.items[0].kind.enum_def;
    try std.testing.expectEqual(@as(usize, 5), e.variants.len);
    try std.testing.expectEqual(@as(usize, 5), e.explicit_values.len);
    try std.testing.expectEqual(@as(?i64, 0), e.explicit_values[0]);
    try std.testing.expectEqual(@as(?i64, 10), e.explicit_values[1]);
    try std.testing.expectEqual(@as(?i64, null), e.explicit_values[2]);
    try std.testing.expectEqual(@as(?i64, -2), e.explicit_values[3]);
    try std.testing.expectEqual(@as(?i64, null), e.explicit_values[4]);
    try std.testing.expectEqual(@as(i64, 11), e.variantValue(2));
    try std.testing.expectEqual(@as(i64, -1), e.variantValue(4));

    try std.testing.expectEqualStrings(
        "expected integer enum discriminant",
        try parseErrorFor("pub enum Bad { A = x }"),
    );
    try std.testing.expectEqualStrings(
        "enum value out of range",
        try parseErrorFor("pub enum Bad { A = 3000000000 }"),
    );
}

fn parseEnumAndFree(allocator: std.mem.Allocator, tokens: []const lexer.Token) !void {
    var p = Parser.init(allocator, tokens, "t.cell");
    try p.expect(.kw_enum);
    const e = try p.parseEnum(false);
    allocator.free(e.variants);
    allocator.free(e.explicit_values);
}

test "enum parsing survives every allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "enum E { A, B, C }", "enum E { A = 1, B, C }" }) |src| {
        var lex = lexer.Lexer.init(src, "t.cell");
        const toks = try lex.tokenizeAll(arena.allocator());
        try std.testing.checkAllAllocationFailures(std.testing.allocator, parseEnumAndFree, .{toks.items});
    }
}

test "parse fn" {
    var tp = try parseForTest(
        \\pub fn add(shared a: Int, shared b: Int) -> Int {
        \\  return a + b
        \\}
    );
    defer tp.deinit();
    try std.testing.expectEqual(@as(usize, 1), tp.module.items.len);
    try std.testing.expectEqualStrings("add", tp.module.items[0].kind.fn_def.name);
}

test "-> () parses as the unit type" {
    var tp = try parseForTest(
        \\pub fn nothing() -> ();
        \\pub fn spaced() -> ( );
        \\pub fn local() {
        \\    let copy u: () = 1
        \\}
    );
    defer tp.deinit();
    try std.testing.expect(tp.module.items[0].kind.fn_def.return_type.? == .unit);
    try std.testing.expect(tp.module.items[1].kind.fn_def.return_type.? == .unit);
    const stmt = tp.module.items[2].kind.fn_def.body.?[0];
    try std.testing.expect(stmt.kind.let.ty.? == .unit);
}

test "(Int) is not the unit type" {
    try std.testing.expectEqualStrings(
        "tuples are not implemented; () is the unit type",
        try parseErrorFor("pub fn f() -> (Int);"),
    );
    try std.testing.expectEqualStrings(
        "tuples are not implemented; () is the unit type",
        try parseErrorFor("pub fn f(copy v: (Int));"),
    );
}

test "spans point at the right line and column" {
    const src =
        \\pub fn add(shared a: Int, shared b: Int) -> Int {
        \\  return a + b
        \\}
        \\
        \\pub struct Point {
        \\  copy x: Float64
        \\}
    ;
    var tp = try parseForTest(src);
    defer tp.deinit();

    // Item spans start at `pub`, which is column 1 on lines 1 and 5.
    const fn_item = tp.module.items[0];
    try std.testing.expectEqual(@as(u32, 1), fn_item.span.line);
    try std.testing.expectEqual(@as(u32, 1), fn_item.span.column);
    try std.testing.expectEqualStrings("pub", src[fn_item.span.start..][0..3]);

    const struct_item = tp.module.items[1];
    try std.testing.expectEqual(@as(u32, 5), struct_item.span.line);
    try std.testing.expectEqual(@as(u32, 1), struct_item.span.column);

    // The return statement starts at `return`: line 2, column 3.
    const ret = onlyStmt(tp.module);
    try std.testing.expectEqual(@as(u32, 2), ret.span.line);
    try std.testing.expectEqual(@as(u32, 3), ret.span.column);
    try std.testing.expectEqualStrings("return a + b", src[ret.span.start..ret.span.end]);

    // The `a + b` binary expression starts at `a`: line 2, column 10.
    const sum = ret.kind.return_stmt.?;
    try std.testing.expectEqual(@as(u32, 2), sum.span.line);
    try std.testing.expectEqual(@as(u32, 10), sum.span.column);
    try std.testing.expect(sum.span.start < sum.span.end);
    try std.testing.expectEqualStrings("a + b", src[sum.span.start..sum.span.end]);
}

test "struct literal keeps its field initializers" {
    const src =
        \\pub fn main() {
        \\  let owned p = Point { x: 1.0, y: 2.0 }
        \\}
    ;
    var tp = try parseForTest(src);
    defer tp.deinit();

    const value = onlyStmt(tp.module).kind.let.value.?;
    const lit = value.kind.struct_lit;
    try std.testing.expectEqualStrings("Point", lit.name);
    try std.testing.expectEqual(@as(usize, 2), lit.fields.len);
    try std.testing.expectEqualStrings("x", lit.fields[0].name);
    try std.testing.expectEqual(@as(f64, 1.0), lit.fields[0].value.kind.float);
    try std.testing.expectEqualStrings("y", lit.fields[1].name);
    try std.testing.expectEqual(@as(f64, 2.0), lit.fields[1].value.kind.float);
    // The literal's span starts at `Point`: line 2, column 17.
    try std.testing.expectEqual(@as(u32, 2), value.span.line);
    try std.testing.expectEqual(@as(u32, 17), value.span.column);
    try std.testing.expectEqualStrings("Point { x: 1.0, y: 2.0 }", src[value.span.start..value.span.end]);
}

test "struct literal with a list field parses" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let owned b = Buffer { data: [], len: 0 }
        \\}
    );
    defer tp.deinit();

    const lit = onlyStmt(tp.module).kind.let.value.?.kind.struct_lit;
    try std.testing.expectEqualStrings("Buffer", lit.name);
    try std.testing.expectEqual(@as(usize, 2), lit.fields.len);
    try std.testing.expectEqual(@as(usize, 0), lit.fields[0].value.kind.list_lit.len);
    try std.testing.expectEqual(@as(i64, 0), lit.fields[1].value.kind.int);
}

test "field access is an expression, not a flattened name" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let copy n = buf.len
        \\}
    );
    defer tp.deinit();

    const value = onlyStmt(tp.module).kind.let.value.?;
    try std.testing.expectEqualStrings("len", value.kind.field.name);
    try std.testing.expectEqualStrings("buf", value.kind.field.base.kind.ident);
    try std.testing.expectEqualStrings("buf", ast.rootName(&value).?);
}

test "field assignment targets a field expression" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  buf.len = 3
        \\}
    );
    defer tp.deinit();

    const a = onlyStmt(tp.module).kind.assign;
    try std.testing.expectEqualStrings("len", a.target.kind.field.name);
    try std.testing.expectEqualStrings("buf", ast.rootName(&a.target).?);
    try std.testing.expectEqual(@as(i64, 3), a.value.kind.int);
}

test "each match pattern form parses" {
    var tp = try parseForTest(
        \\pub fn describe(shared c: Color) -> Int {
        \\  return match c {
        \\    Color.Red => 1,
        \\    Green => 2,
        \\    other => 3,
        \\    4 => 4,
        \\    "s" => 5,
        \\    true => 6,
        \\    _ => 0,
        \\  }
        \\}
    );
    defer tp.deinit();

    const m = onlyStmt(tp.module).kind.return_stmt.?.kind.match_expr;
    try std.testing.expectEqualStrings("c", m.scrutinee.kind.ident);
    try std.testing.expectEqual(@as(usize, 7), m.arms.len);

    const qualified = m.arms[0].pattern.kind.enum_variant;
    try std.testing.expectEqualStrings("Color", qualified.enum_name.?);
    try std.testing.expectEqualStrings("Red", qualified.variant);

    const bare = m.arms[1].pattern.kind.enum_variant;
    try std.testing.expect(bare.enum_name == null);
    try std.testing.expectEqualStrings("Green", bare.variant);

    try std.testing.expectEqualStrings("other", m.arms[2].pattern.kind.binding);
    try std.testing.expectEqual(@as(i64, 4), m.arms[3].pattern.kind.int);
    try std.testing.expectEqualStrings("s", m.arms[4].pattern.kind.string);
    try std.testing.expectEqual(true, m.arms[5].pattern.kind.bool);
    try std.testing.expect(m.arms[6].pattern.kind == .wildcard);

    // Arm patterns carry their own spans: `Color.Red` is line 3, column 5.
    try std.testing.expectEqual(@as(u32, 3), m.arms[0].pattern.span.line);
    try std.testing.expectEqual(@as(u32, 5), m.arms[0].pattern.span.column);
}

test "Some/None/Ok/Err parse as wrap expressions" {
    var tp = try parseForTest(
        \\pub fn f() -> Int {
        \\  let a: Int? = Some(1)
        \\  let b: Int? = None
        \\  let c: Result<Int, Int32> = Ok(2)
        \\  let d: Result<Int, Int32> = Err(3)
        \\  return 0
        \\}
    );
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    const a = body[0].kind.let.value.?.kind.wrap;
    try std.testing.expectEqual(ast.Ctor.some, a.ctor);
    try std.testing.expectEqual(@as(i64, 1), a.operand.?.kind.int);
    const b = body[1].kind.let.value.?.kind.wrap;
    try std.testing.expectEqual(ast.Ctor.none, b.ctor);
    try std.testing.expect(b.operand == null);
    try std.testing.expectEqual(ast.Ctor.ok, body[2].kind.let.value.?.kind.wrap.ctor);
    try std.testing.expectEqual(ast.Ctor.err, body[3].kind.let.value.?.kind.wrap.ctor);
}

test "Some/None/Ok/Err parse as wrap patterns with a binding or a wildcard" {
    var tp = try parseForTest(
        \\pub fn f(copy o: Int?) -> Int {
        \\  return match o {
        \\    Some(x) => x,
        \\    Some(_) => 1,
        \\    None => 0,
        \\  }
        \\}
    );
    defer tp.deinit();
    const m = onlyStmt(tp.module).kind.return_stmt.?.kind.match_expr;
    const p0 = m.arms[0].pattern.kind.wrap_pattern;
    try std.testing.expectEqual(ast.Ctor.some, p0.ctor);
    try std.testing.expectEqualStrings("x", p0.binding.?);
    const p1 = m.arms[1].pattern.kind.wrap_pattern;
    try std.testing.expect(p1.binding == null);
    const p2 = m.arms[2].pattern.kind.wrap_pattern;
    try std.testing.expectEqual(ast.Ctor.none, p2.ctor);
    try std.testing.expect(p2.binding == null);
}

test "wrap patterns carry an optional ownership mode" {
    // Owning String in Ok (2026-09-17): the mode parses on every
    // constructor; typecheck refuses the combinations that mean nothing.
    var tp = try parseForTest(
        \\pub fn f(copy o: Int) -> Int {
        \\  return match o {
        \\    Ok(owned s) => 1,
        \\    Ok(shared t) => 2,
        \\    Err(e) => 3,
        \\    Some(copy x) => 4,
        \\    Ok(_) => 5,
        \\    Some(owned _) => 6,
        \\  }
        \\}
    );
    defer tp.deinit();
    const m = onlyStmt(tp.module).kind.return_stmt.?.kind.match_expr;
    const p0 = m.arms[0].pattern.kind.wrap_pattern;
    try std.testing.expectEqual(@as(?ast.Ownership, .owned), p0.mode);
    try std.testing.expectEqualStrings("s", p0.binding.?);
    try std.testing.expectEqual(@as(?ast.Ownership, .shared), m.arms[1].pattern.kind.wrap_pattern.mode);
    try std.testing.expectEqual(@as(?ast.Ownership, null), m.arms[2].pattern.kind.wrap_pattern.mode);
    try std.testing.expectEqual(@as(?ast.Ownership, .copy), m.arms[3].pattern.kind.wrap_pattern.mode);
    const p4 = m.arms[4].pattern.kind.wrap_pattern;
    try std.testing.expect(p4.binding == null and p4.mode == null);
    const p5 = m.arms[5].pattern.kind.wrap_pattern;
    try std.testing.expect(p5.binding == null);
    try std.testing.expectEqual(@as(?ast.Ownership, .owned), p5.mode);
}

test "malformed wrap forms are parse errors" {
    // `Some` needs parentheses; `Ok()` needs an operand; a nested
    // constructor inside a pattern is refused; `None(x)` is refused.
    const bad = [_][]const u8{
        "pub fn f() -> Int? { return Some }",
        "pub fn f() -> Result<Int, Int32> { return Ok() }",
        "pub fn f(copy o: Int?) -> Int { return match o { Some(Some(x)) => 1, _ => 0 } }",
        "pub fn f() -> Int? { return None(1) }",
    };
    for (bad) |src| {
        var lex = lexer.Lexer.init(src, "t.cell");
        var tokens = try lex.tokenizeAll(std.testing.allocator);
        defer tokens.deinit(std.testing.allocator);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var p = Parser.init(arena.allocator(), tokens.items, "t.cell");
        try std.testing.expectError(error.UnexpectedToken, p.parseModule());
    }
}

test "a brace after a bare match scrutinee opens the body, not a struct literal" {
    var tp = try parseForTest(
        \\pub fn f(shared c: Color) -> Int {
        \\  return match c { _ => 0 }
        \\}
    );
    defer tp.deinit();

    const m = onlyStmt(tp.module).kind.return_stmt.?.kind.match_expr;
    try std.testing.expectEqualStrings("c", m.scrutinee.kind.ident);
    try std.testing.expectEqual(@as(usize, 1), m.arms.len);
}

test "if keeps both bodies" {
    var tp = try parseForTest(
        \\pub fn f(shared flag: Bool) -> Int {
        \\  if flag { return 1 } else { return 2 }
        \\  return 0
        \\}
    );
    defer tp.deinit();

    const body = tp.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(usize, 2), body.len);
    const i = body[0].kind.expr.kind.if_expr;
    try std.testing.expectEqualStrings("flag", i.cond.kind.ident);
    try std.testing.expectEqual(@as(usize, 1), i.then_body.kind.block.len);
    try std.testing.expectEqual(@as(usize, 1), i.else_body.?.kind.block.len);
}

test "postfix indexing parses as an index expression" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let copy b = s[0]
        \\}
    );
    defer tp.deinit();

    const value = onlyStmt(tp.module).kind.let.value.?;
    try std.testing.expectEqualStrings("s", value.kind.index.base.kind.ident);
    try std.testing.expectEqual(@as(i64, 0), value.kind.index.index.kind.int);
}

test "postfix indexing chains after a field and a call" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let copy b = xs.data[i]
        \\}
    );
    defer tp.deinit();

    const value = onlyStmt(tp.module).kind.let.value.?;
    try std.testing.expectEqualStrings("data", value.kind.index.base.kind.field.name);
    try std.testing.expectEqualStrings("xs", value.kind.index.base.kind.field.base.kind.ident);
    try std.testing.expectEqualStrings("i", value.kind.index.index.kind.ident);
}

test "call on a field chain parses as a postfix chain" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  io.print(1)
        \\}
    );
    defer tp.deinit();

    const call = onlyStmt(tp.module).kind.expr.kind.call;
    try std.testing.expectEqual(@as(usize, 1), call.args.len);
    try std.testing.expectEqualStrings("print", call.callee.kind.field.name);
    try std.testing.expectEqualStrings("io", call.callee.kind.field.base.kind.ident);
}

test "call-argument ownership prefixes stay on the AST" {
    var shared_tp = try parseForTest(
        \\pub fn take(owned b: Buffer) {}
        \\pub fn main() {
        \\  take(shared buf)
        \\}
    );
    defer shared_tp.deinit();

    const shared_call = shared_tp.module.items[1].kind.fn_def.body.?[0].kind.expr.kind.call;
    try std.testing.expectEqual(@as(usize, 1), shared_call.args.len);
    const shared_arg = shared_call.args[0];
    try std.testing.expect(shared_arg.kind == .annotated);
    try std.testing.expectEqual(ast.Ownership.shared, shared_arg.kind.annotated.ownership);
    try std.testing.expectEqualStrings("buf", shared_arg.kind.annotated.value.kind.ident);

    var owned_tp = try parseForTest(
        \\pub fn take(owned b: Buffer) {}
        \\pub fn main() {
        \\  take(owned buf)
        \\}
    );
    defer owned_tp.deinit();

    const owned_arg = owned_tp.module.items[1].kind.fn_def.body.?[0].kind.expr.kind.call.args[0];
    try std.testing.expect(owned_arg.kind == .annotated);
    try std.testing.expectEqual(ast.Ownership.owned, owned_arg.kind.annotated.ownership);
    try std.testing.expectEqualStrings("buf", owned_arg.kind.annotated.value.kind.ident);
}

test "a parse failure records its position and message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\pub fn f() {
        \\  let owned x = *
        \\}
    ;
    var lex = lexer.Lexer.init(src, "t.cell");
    const toks = try lex.tokenizeAll(alloc);
    var p = Parser.init(alloc, toks.items, "t.cell");
    try std.testing.expectError(error.UnexpectedToken, p.parseModule());

    const f = p.last_error.?;
    try std.testing.expectEqualStrings("expected expression", f.message);
    try std.testing.expectEqual(@as(u32, 2), f.span.line);
    try std.testing.expectEqual(@as(u32, 17), f.span.column);
}

test "a recorded parse failure renders as a diagnostic with a caret" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\pub fn f() {
        \\  let owned x = *
        \\}
    ;
    var lex = lexer.Lexer.init(src, "t.cell");
    const toks = try lex.tokenizeAll(alloc);
    var p = Parser.init(alloc, toks.items, "t.cell");
    try std.testing.expectError(error.UnexpectedToken, p.parseModule());

    var bag: diag.Bag = .init("t.cell", src);
    defer bag.deinit(alloc);
    try p.reportInto(&bag, alloc);
    try std.testing.expectEqual(@as(usize, 1), bag.count(.err));

    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try bag.printAll(&w);
    try std.testing.expectEqualStrings(
        \\t.cell:2:17: error: expected expression
        \\      let owned x = *
        \\                    ^
        \\
    , w.buffered());
}

test "&var is a third spelling of &mut and &exclusive" {
    // The union admits CELL v2.0's `&var x`. All three must build the SAME
    // AST node, because every later stage keys off ref_exclusive and none of
    // them was taught about the new spelling.
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "&mut b", "&var b", "&exclusive b" }) |spelling| {
        const source = try std.fmt.allocPrint(gpa,
            \\pub fn f(exclusive b: Int) {{ g({s}) }}
        , .{spelling});
        defer gpa.free(source);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var lex = lexer.Lexer.init(source, "t.cell");
        const tokens = try lex.tokenizeAll(a);
        var p = Parser.init(a, tokens.items, "t.cell");
        const module = try p.parseModule();

        const body = module.items[0].kind.fn_def.body.?;
        const call = body[0].kind.expr.kind.call;
        try std.testing.expectEqual(ast.UnaryOp.ref_exclusive, call.args[0].kind.unary.op);
    }
}

test "a bare & is still a shared borrow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lex = lexer.Lexer.init("pub fn f(shared b: Int) { g(&b) }", "t.cell");
    const tokens = try lex.tokenizeAll(a);
    var p = Parser.init(a, tokens.items, "t.cell");
    const module = try p.parseModule();
    const call = module.items[0].kind.fn_def.body.?[0].kind.expr.kind.call;
    try std.testing.expectEqual(ast.UnaryOp.ref_shared, call.args[0].kind.unary.op);
}

test "a trailing semicolon after an item is accepted and ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lex = lexer.Lexer.init(
        \\pub struct Point { copy x: Float };
        \\pub enum Color { Red };
        \\pub fn f() { };
        \\;
        \\pub fn g() { }
    , "t.cell");
    const tokens = try lex.tokenizeAll(a);
    var p = Parser.init(a, tokens.items, "t.cell");
    const module = try p.parseModule();
    // Four items, and the lone stray `;` on its own line contributes none.
    try std.testing.expectEqual(@as(usize, 4), module.items.len);
}

test "string literals unescape supported escapes" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  print("\n\t\r\\\"\0")
        \\  print("a\"b")
        \\  print("hello")
        \\}
    );
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    const six = body[0].kind.expr.kind.call.args[0].kind.string;
    try std.testing.expectEqual(@as(usize, 6), six.len);
    try std.testing.expectEqual(@as(u8, '\n'), six[0]);
    try std.testing.expectEqual(@as(u8, '\t'), six[1]);
    try std.testing.expectEqual(@as(u8, '\r'), six[2]);
    try std.testing.expectEqual(@as(u8, '\\'), six[3]);
    try std.testing.expectEqual(@as(u8, '"'), six[4]);
    try std.testing.expectEqual(@as(u8, 0), six[5]);
    try std.testing.expectEqualStrings("a\"b", body[1].kind.expr.kind.call.args[0].kind.string);
    try std.testing.expectEqualStrings("hello", body[2].kind.expr.kind.call.args[0].kind.string);

    var pat = try parseForTest(
        \\pub fn f(shared s: String) -> Int {
        \\  return match s {
        \\    "\n" => 1,
        \\    _ => 0,
        \\  }
        \\}
    );
    defer pat.deinit();
    const m = onlyStmt(pat.module).kind.return_stmt.?.kind.match_expr;
    try std.testing.expectEqualStrings("\n", m.arms[0].pattern.kind.string);
}

test "an unknown string escape is a parse error" {
    try std.testing.expectEqualStrings(
        "unknown string escape",
        try parseErrorFor(
            \\pub fn main() { print("\q") }
        ),
    );
    try std.testing.expectEqualStrings(
        "unknown string escape",
        try parseErrorFor(
            \\pub fn main() { print("\v") }
        ),
    );
}

test "hex bin oct and separators parse as the integer value" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let copy a = 0x1F
        \\  let copy b = 0X1F
        \\  let copy c = 0b1010
        \\  let copy d = 0B1010
        \\  let copy e = 0o17
        \\  let copy f = 0O17
        \\  let copy g = 1_000
        \\  let copy h = 0xFF_FF
        \\}
    );
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(i64, 31), body[0].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 31), body[1].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 10), body[2].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 10), body[3].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 15), body[4].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 15), body[5].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 1000), body[6].kind.let.value.?.kind.int);
    try std.testing.expectEqual(@as(i64, 65535), body[7].kind.let.value.?.kind.int);
}

test "exponent floats parse as Float values" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let copy a = 1e9
        \\  let copy b = 1E9
        \\  let copy c = 1.5e-3
        \\  let copy d = 1.5e+3
        \\}
    );
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(f64, 1e9), body[0].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 1e9), body[1].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 1.5e-3), body[2].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 1.5e3), body[3].kind.let.value.?.kind.float);
}

test "unterminated string is a parse error" {
    try std.testing.expectEqualStrings(
        "unterminated string literal",
        try parseErrorFor(
            \\pub fn main() { let copy s = "hello
        ),
    );
}

test "hexadecimal float literals parse with exact binary values" {
    var tp = try parseForTest(
        \\pub fn main() {
        \\  let copy a = 0x1p1
        \\  let copy b = 0x1.8p+1
        \\  let copy c = 0x1_0p-1
        \\  let copy d = 0x103.70
        \\  let copy e = 0x1.8
        \\}
    );
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(f64, 2.0), body[0].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 3.0), body[1].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 8.0), body[2].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 259.4375), body[3].kind.let.value.?.kind.float);
    try std.testing.expectEqual(@as(f64, 1.5), body[4].kind.let.value.?.kind.float);
}

test "malformed hexadecimal floats are refused as one literal" {
    try std.testing.expectEqualStrings(
        "invalid hexadecimal float literal",
        try parseErrorFor("pub fn main() { let copy a = 0x1p }"),
    );
    try std.testing.expectEqualStrings(
        "invalid hexadecimal float literal",
        try parseErrorFor("pub fn main() { let copy a = 0x1p+ }"),
    );
    try std.testing.expectEqualStrings(
        "invalid integer literal",
        try parseErrorFor("pub fn main() { let copy a = 0x_1 }"),
    );
}

test "integer tokens stop at the full unsigned word before applying a sign" {
    for ([_][]const u8{
        "pub fn a() { 18446744073709551616 }",
        "pub fn a() { -0x1_0000_0000_0000_0000 }",
        "pub fn a(copy n: UInt) { match n { 18446744073709551616 => 1, _ => 0 } }",
    }) |source| try std.testing.expectEqualStrings("invalid integer literal", try parseErrorFor(source));
}

test "adjacent and trailing underscores are refused as literals" {
    try std.testing.expectEqualStrings(
        "invalid integer literal",
        try parseErrorFor("pub fn main() { let copy a = 1_ }"),
    );
    try std.testing.expectEqualStrings(
        "invalid integer literal",
        try parseErrorFor("pub fn main() { let copy a = 1__000 }"),
    );
}

test "loop parses as a while whose condition is a synthesized true" {
    var tp = try parseForTest(
        \\pub fn f() {
        \\  loop {
        \\    break
        \\  }
        \\}
    );
    defer tp.deinit();
    const w = onlyStmt(tp.module).kind.while_stmt;
    try std.testing.expect(w.cond.kind.bool);
    // The synthesized condition spans the `loop` keyword, so a diagnostic
    // about it points at source the user wrote.
    try std.testing.expectEqual(@as(u32, 2), w.cond.span.line);
    try std.testing.expectEqual(@as(u32, 3), w.cond.span.column);
    try std.testing.expectEqual(@as(u32, 4), w.cond.span.end - w.cond.span.start);
    try std.testing.expect(w.label == null);
    try std.testing.expectEqual(@as(usize, 1), w.body.len);
    try std.testing.expect(w.body[0].kind.break_stmt.label == null);
}

test "a label before while or loop is carried, and jumps carry the label they name" {
    var tp = try parseForTest(
        \\pub fn f(copy n: Int) {
        \\  outer: while n > 0 {
        \\    inner: loop {
        \\      break :outer
        \\      continue :inner
        \\      break
        \\    }
        \\  }
        \\}
    );
    defer tp.deinit();
    const outer_stmt = onlyStmt(tp.module);
    const outer = outer_stmt.kind.while_stmt;
    try std.testing.expectEqualStrings("outer", outer.label.?);
    // The statement's span starts at the label, not at `while`.
    try std.testing.expectEqual(@as(u32, 3), outer_stmt.span.column);
    const inner = outer.body[0].kind.while_stmt;
    try std.testing.expectEqualStrings("inner", inner.label.?);
    try std.testing.expect(inner.cond.kind.bool);
    try std.testing.expectEqualStrings("outer", inner.body[0].kind.break_stmt.label.?);
    try std.testing.expectEqualStrings("inner", inner.body[1].kind.continue_stmt.label.?);
    try std.testing.expect(inner.body[2].kind.break_stmt.label == null);
}

test "a label must be followed by while, loop or for, and a jump label must be a name" {
    try std.testing.expectEqualStrings(
        "a label must be followed by 'while', 'loop' or 'for'",
        try parseErrorFor("pub fn f() {\n  outer: let x = 1\n}"),
    );
    try std.testing.expectEqualStrings(
        "expected identifier",
        try parseErrorFor("pub fn f() {\n  loop {\n    break :\n  }\n}"),
    );
}

test "string byte and Unicode escapes decode exact bytes and scalar boundaries" {
    const cases = .{
        .{ "\\x00\\x7f\\x80\\xff\\xAf", "\x00\x7f\x80\xff\xaf" },
        .{ "\\x414", "A4" }, // Exactly two hex digits, as in Zig strings.
        .{ "\\u{0}\\u{7f}\\u{80}\\u{7ff}\\u{800}", "\x00\x7f\xc2\x80\xdf\xbf\xe0\xa0\x80" },
        .{ "\\u{d7ff}\\u{e000}\\u{ffff}", "\xed\x9f\xbf\xee\x80\x80\xef\xbf\xbf" },
        .{ "\\u{10000}\\u{10ffff}", "\xf0\x90\x80\x80\xf4\x8f\xbf\xbf" },
        .{ "\\u{000000000000000041}\\u{1F600}", "A\xf0\x9f\x98\x80" },
        .{ "a\\0b\\x00c\\u{0}d\\\"\\\\", "a\x00b\x00c\x00d\"\\" },
        .{ "é\\u{e9}", "\xc3\xa9\xc3\xa9" },
    };
    inline for (cases) |case| {
        const src = try std.fmt.allocPrint(std.testing.allocator, "pub fn f() {{ print(\"{s}\") }}", .{case[0]});
        defer std.testing.allocator.free(src);
        var tp = try parseForTest(src);
        defer tp.deinit();
        try std.testing.expectEqualStrings(case[1], onlyStmt(tp.module).kind.expr.kind.call.args[0].kind.string);
    }
    var tp = try parseForTest(
        \\pub fn f(shared s: String) -> Int {
        \\  return match s { "\u{e9}\x00" => 1, _ => 0 }
        \\}
    );
    defer tp.deinit();
    try std.testing.expectEqualStrings("\xc3\xa9\x00", onlyStmt(tp.module).kind.return_stmt.?.kind.match_expr.arms[0].pattern.kind.string);
}

test "string byte and Unicode escapes reject malformed sequences and non-scalars" {
    const cases = .{
        .{ "\\x", "byte escape requires two hexadecimal digits" },
        .{ "\\x0", "byte escape requires two hexadecimal digits" },
        .{ "\\xg0", "byte escape requires two hexadecimal digits" },
        .{ "\\x0g", "byte escape requires two hexadecimal digits" },
        .{ "\\u", "Unicode escape requires '{'" },
        .{ "\\u0041", "Unicode escape requires '{'" },
        .{ "\\u{}", "Unicode escape requires hexadecimal digits" },
        .{ "\\u{", "Unicode escape requires hexadecimal digits and '}'" },
        .{ "\\u{41", "Unicode escape requires hexadecimal digits and '}'" },
        .{ "\\u{4g}", "Unicode escape requires hexadecimal digits and '}'" },
        .{ "\\u{4_1}", "Unicode escape requires hexadecimal digits and '}'" },
        .{ "\\u{d800}", "Unicode escape is not a valid scalar value" },
        .{ "\\u{dfff}", "Unicode escape is not a valid scalar value" },
        .{ "\\u{110000}", "Unicode escape is not a valid scalar value" },
        .{ "\\u{ffffffffffffffff}", "Unicode escape is not a valid scalar value" },
    };
    inline for (cases) |case| {
        const src = try std.fmt.allocPrint(std.testing.allocator, "pub fn f() {{ print(\"{s}\") }}", .{case[0]});
        defer std.testing.allocator.free(src);
        try std.testing.expectEqualStrings(case[1], try parseErrorFor(src));
    }
}

test "pub use is refused instead of silently discarding visibility" {
    try std.testing.expectEqualStrings("'pub use' is not supported", try parseErrorFor("pub use math;"));
    var tp = try parseForTest("use math;");
    defer tp.deinit();
    try std.testing.expectEqualStrings("math", tp.module.items[0].kind.use_decl);
}

test "module qualified types compose with list optional Result and reference types" {
    var tp = try parseForTest(
        \\pub fn f(shared p: geo . Point, owned ps: [geo.Point],
        \\  copy maybe: geo.Point?, owned result: Result<geo.Point, err.Error>,
        \\  owned reference: shared geo.Point) -> geo.Point;
    );
    defer tp.deinit();
    const f = tp.module.items[0].kind.fn_def;
    try std.testing.expectEqualStrings("geo.Point", f.params[0].ty.name);
    try std.testing.expectEqualStrings("geo.Point", f.params[1].ty.list.name);
    try std.testing.expectEqualStrings("geo.Point", f.params[2].ty.optional.name);
    try std.testing.expectEqualStrings("geo.Point", f.params[3].ty.result.ok.name);
    try std.testing.expectEqualStrings("err.Error", f.params[3].ty.result.err.name);
    try std.testing.expectEqual(ast.Ownership.shared, f.params[4].ty.ref.ownership);
    try std.testing.expectEqualStrings("geo.Point", f.params[4].ty.ref.inner.name);
    try std.testing.expectEqualStrings("geo.Point", f.return_type.?.name);
    try std.testing.expectEqualStrings("type name permits only one module qualifier", try parseErrorFor("pub fn f(p: a.b.Point);"));
}

test "module qualified literals and enum patterns retain names and spans" {
    const src =
        \\pub fn f() {
        \\  let owned p: geo.Point = geo . Point { x: 1 }
        \\  let copy e = geo.Color.Red
        \\  let copy n = match e { geo . Color . Red => 1, _ => 0 }
        \\}
    ;
    var tp = try parseForTest(src);
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    const value = body[0].kind.let.value.?;
    try std.testing.expectEqualStrings("geo.Point", value.kind.struct_lit.name);
    try std.testing.expectEqualStrings("geo . Point { x: 1 }", src[value.span.start..value.span.end]);
    try std.testing.expectEqual(@as(i64, 1), value.kind.struct_lit.fields[0].value.kind.int);
    const variant = body[1].kind.let.value.?.kind.field;
    try std.testing.expectEqualStrings("Red", variant.name);
    try std.testing.expectEqualStrings("Color", variant.base.kind.field.name);
    try std.testing.expectEqualStrings("geo", variant.base.kind.field.base.kind.ident);
    const pattern = body[2].kind.let.value.?.kind.match_expr.arms[0].pattern.kind.enum_variant;
    try std.testing.expectEqualStrings("geo.Color", pattern.enum_name.?);
    try std.testing.expectEqualStrings("Red", pattern.variant);
    try std.testing.expectEqualStrings("enum pattern permits only one module qualifier", try parseErrorFor("pub fn f() { match e { a.b.Color.Red => 0 } }"));
}

test "module qualified literal heads preserve condition braces and postfix fields" {
    var tp = try parseForTest(
        \\pub fn f() {
        \\  if geo.enabled { ping() }
        \\  match geo.color { geo.Color.Red => 1, _ => 0 }
        \\  while geo.ready { break }
        \\  if test(geo.Point { x: 1 }) { ping() }
        \\  if (geo.Point { x: 2 }).x == 2 { ping() }
        \\  match (geo.Point { x: 3 }).x { _ => 0 }
        \\  match take(geo.Point { x: 4 }) { _ => 0 }
        \\  let copy a = geo.point.x
        \\  let copy b = geo.make(1).x
        \\}
    );
    defer tp.deinit();
    const body = tp.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqualStrings("enabled", body[0].kind.expr.kind.if_expr.cond.kind.field.name);
    try std.testing.expectEqualStrings("color", body[1].kind.expr.kind.match_expr.scrutinee.kind.field.name);
    try std.testing.expectEqualStrings("ready", body[2].kind.while_stmt.cond.kind.field.name);
    try std.testing.expectEqualStrings("geo.Point", body[3].kind.expr.kind.if_expr.cond.kind.call.args[0].kind.struct_lit.name);
    try std.testing.expectEqualStrings("geo.Point", body[4].kind.expr.kind.if_expr.cond.kind.binary.left.kind.field.base.kind.struct_lit.name);
    try std.testing.expectEqualStrings("geo.Point", body[5].kind.expr.kind.match_expr.scrutinee.kind.field.base.kind.struct_lit.name);
    try std.testing.expectEqualStrings("geo.Point", body[6].kind.expr.kind.match_expr.scrutinee.kind.call.args[0].kind.struct_lit.name);
    const field = body[7].kind.let.value.?.kind.field;
    try std.testing.expectEqualStrings("x", field.name);
    try std.testing.expectEqualStrings("point", field.base.kind.field.name);
    try std.testing.expectEqualStrings("geo", field.base.kind.field.base.kind.ident);
    const called = body[8].kind.let.value.?.kind.field.base.kind.call;
    try std.testing.expectEqualStrings("make", called.callee.kind.field.name);
    try std.testing.expectEqualStrings("geo", called.callee.kind.field.base.kind.ident);
}

test "bitwise precedence separates shifts arithmetic comparisons and borrow syntax" {
    var parsed = try parseForTest("pub fn f() { 1 | 2 ^ 3 & 4 == 5 < 6 << 7 + 8 * 9; ~1; &value; &mut value }");
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    const expr = body[0].kind.expr.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.bit_or, expr.op);
    const xor = expr.right.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.bit_xor, xor.op);
    const bit_and = xor.right.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.bit_and, bit_and.op);
    const equality = bit_and.right.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.eq, equality.op);
    const relation = equality.right.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.lt, relation.op);
    const shift = relation.right.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.shl, shift.op);
    const add = shift.right.kind.binary;
    try std.testing.expectEqual(ast.BinaryOp.add, add.op);
    try std.testing.expectEqual(ast.BinaryOp.mul, add.right.kind.binary.op);
    try std.testing.expectEqual(ast.UnaryOp.bit_not, body[1].kind.expr.kind.unary.op);
    try std.testing.expectEqual(ast.UnaryOp.ref_shared, body[2].kind.expr.kind.unary.op);
    try std.testing.expectEqual(ast.UnaryOp.ref_exclusive, body[3].kind.expr.kind.unary.op);
}

test "newline-leading borrows remain separate statements after statement expressions" {
    const statements = [_][]const u8{
        "let owned t = make()",
        "var owned t = make()",
        "t = make()",
        "make()",
        "return make()",
    };
    const borrows = [_][]const u8{ "&t", "&mut t" };
    for (statements) |statement| {
        for (borrows, 0..) |borrow, i| {
            const source = try std.fmt.allocPrint(std.testing.allocator, "pub fn f() {{ {s}\n {s}\n }}", .{ statement, borrow });
            defer std.testing.allocator.free(source);
            var parsed = try parseForTest(source);
            defer parsed.deinit();
            const body = parsed.module.items[0].kind.fn_def.body.?;
            try std.testing.expectEqual(@as(usize, 2), body.len);
            try std.testing.expectEqual(if (i == 0) ast.UnaryOp.ref_shared else ast.UnaryOp.ref_exclusive, body[1].kind.expr.kind.unary.op);
            const first = switch (body[0].kind) {
                .let => |binding| binding.value.?,
                .assign => |assignment| assignment.value,
                .expr => |value| value,
                .return_stmt => |value| value.?,
                else => unreachable,
            };
            try std.testing.expectEqualStrings("make", first.kind.call.callee.kind.ident);
        }
    }
}

test "same-line bitwise and and newline after its operator remain infix" {
    var parsed = try parseForTest(
        \\pub fn f() {
        \\  let copy a = 1 & 3
        \\  let copy b = 1 &
        \\    3
        \\}
    );
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(usize, 2), body.len);
    for (body) |statement| {
        const binary = statement.kind.let.value.?.kind.binary;
        try std.testing.expectEqual(ast.BinaryOp.bit_and, binary.op);
        try std.testing.expectEqual(@as(i64, 1), binary.left.kind.int);
        try std.testing.expectEqual(@as(i64, 3), binary.right.kind.int);
    }
}

test "delimited expressions allow newline-leading bitwise and" {
    var parsed = try parseForTest(
        \\pub fn f() {
        \\  let copy a = (1
        \\    & 3)
        \\  let copy b = take(1
        \\    & 3)
        \\  let copy c = [1
        \\    & 3]
        \\  let copy d = data[1
        \\    & 3]
        \\  let copy e = Some(1
        \\    & 3)
        \\  let copy f = Point { x: 1
        \\    & 3 }
        \\  let copy g = match 1 { _ => 1
        \\    & 3 }
        \\  if 1
        \\    & 3 { }
        \\}
    );
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(usize, 8), body.len);
    const values = [_]ast.Expr{
        body[0].kind.let.value.?,
        body[1].kind.let.value.?.kind.call.args[0],
        body[2].kind.let.value.?.kind.list_lit[0],
        body[3].kind.let.value.?.kind.index.index.*,
        body[4].kind.let.value.?.kind.wrap.operand.?.*,
        body[5].kind.let.value.?.kind.struct_lit.fields[0].value,
        body[6].kind.let.value.?.kind.match_expr.arms[0].body.*,
        body[7].kind.expr.kind.if_expr.cond.*,
    };
    for (values) |value| {
        try std.testing.expectEqual(ast.BinaryOp.bit_and, value.kind.binary.op);
        try std.testing.expectEqual(@as(i64, 3), value.kind.binary.right.kind.int);
    }
}

test "blocks inside delimiters restore newline-leading borrow statement boundaries" {
    var parsed = try parseForTest(
        \\pub fn f() {
        \\  take({
        \\    let owned t = make()
        \\    &t
        \\  }
        \\    & 3);
        \\  ({
        \\    var owned t = make()
        \\    &mut t
        \\  }
        \\    & 3)
        \\  let owned t = make()
        \\  &t
        \\}
    );
    defer parsed.deinit();
    const body = parsed.module.items[0].kind.fn_def.body.?;
    try std.testing.expectEqual(@as(usize, 4), body.len);
    const expressions = [_]ast.Expr{ body[0].kind.expr.kind.call.args[0], body[1].kind.expr };
    for (expressions, 0..) |expression, i| {
        const binary = expression.kind.binary;
        try std.testing.expectEqual(ast.BinaryOp.bit_and, binary.op);
        const block = binary.left.kind.block;
        try std.testing.expectEqual(@as(usize, 2), block.len);
        try std.testing.expectEqualStrings("make", block[0].kind.let.value.?.kind.call.callee.kind.ident);
        try std.testing.expectEqual(if (i == 0) ast.UnaryOp.ref_shared else ast.UnaryOp.ref_exclusive, block[1].kind.expr.kind.unary.op);
    }
    try std.testing.expectEqualStrings("make", body[2].kind.let.value.?.kind.call.callee.kind.ident);
    try std.testing.expectEqual(ast.UnaryOp.ref_shared, body[3].kind.expr.kind.unary.op);
}
