//! Checked results that outlive the checkers.
//!
//! `root.check` and `root.checkGraph` used to discard everything the checkers
//! worked out except the diagnostics. A `Snapshot` keeps the parts later
//! stages need, under identities that do not depend on a checker, an AST
//! address or an emitted C symbol:
//!
//! - `TypeId`: interned, so equal ids mean the same type. Unlike
//!   `types.compatible` there is no permissive case: `unknown` is a type of its
//!   own here and never equals another one.
//! - `DeclId`: one per function, struct and enum, over the whole graph. Two
//!   declarations with one name in two modules have different ids, and a type
//!   reached through two import aliases has one.
//! - `BindingId`: a unit plus the borrow checker's binding number.
//!
//! Everything reachable from a `Snapshot` lives in its own arena. Nothing in it
//! points into a checker, a module, a source buffer or a diagnostic bag, so all
//! of those may be freed first. A test in `root.zig` does exactly that.
//!
//! Only binding-wide ownership facts are kept. The exit, store and branch facts
//! in `dropfacts.zig` are keyed by AST address and stay with the checker: a
//! copied address would dangle, or worse, match an unrelated node.
//!
//! A snapshot exists only for a program that checked without errors.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");
const typecheck = @import("typecheck.zig");
const borrowck = @import("borrowck.zig");

pub const TypeId = enum(u32) { _ };
pub const DeclId = enum(u32) { _ };
pub const BindingId = struct { unit: u32, index: u32 };

pub const Scalar = enum { unknown, unit, int, int8, int16, int32, uint, uint8, uint16, uint32, float, float32, boolean, string, byte };

/// The structure of one interned type. Children are ids, so comparing two
/// descriptors never walks a tree.
pub const TypeInfo = union(enum) {
    scalar: Scalar,
    optional: TypeId,
    list: TypeId,
    result: struct { ok: TypeId, err: TypeId },
    /// A struct or an enum. The declaration is the identity.
    nominal: DeclId,
    func: struct { params: []const TypeId, ret: TypeId },
};

pub const Param = struct { name: []const u8, ownership: ast.Ownership, ty: TypeId };
pub const Field = struct { name: []const u8, ownership: ast.Ownership, ty: TypeId };
pub const Variant = struct { name: []const u8, value: i64 };

pub const Decl = struct {
    unit: u32,
    /// The name as written in its own module.
    name: []const u8,
    is_public: bool,
    /// Index into `Snapshot.files`, and the byte range there. A unit loaded
    /// from a `.cell` and `.body` pair has items from both files.
    file: u32,
    start: u32,
    end: u32,
    kind: Kind,

    pub const Kind = union(enum) {
        function: struct { params: []const Param, ret: TypeId, ret_ownership: ast.Ownership, has_body: bool },
        structure: []const Field,
        enumeration: []const Variant,
        constant: TypeId,
    };
};

pub const Binding = struct {
    name: []const u8,
    /// Something under the binding was moved, on some path.
    moved: bool,
    /// The binding itself was moved, not only one of its fields.
    wholly_moved: bool,
};

pub const Unit = struct {
    /// Null for the entry module, whose names are not qualified.
    name: ?[]const u8,
    path: []const u8,
    bindings: []const Binding,
};

pub const File = struct { path: []const u8, source: ?[]const u8 };

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    files: []const File,
    units: []const Unit,
    decls: []const Decl,
    types: []const TypeInfo,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }

    pub fn typeInfo(self: *const Snapshot, id: TypeId) TypeInfo {
        return self.types[@backingInt(id)];
    }

    pub fn decl(self: *const Snapshot, id: DeclId) *const Decl {
        return &self.decls[@backingInt(id)];
    }

    pub fn binding(self: *const Snapshot, id: BindingId) *const Binding {
        return &self.units[id.unit].bindings[id.index];
    }

    /// The declaration's own text, when its source was supplied.
    pub fn declText(self: *const Snapshot, id: DeclId) ?[]const u8 {
        const d = self.decl(id);
        const source = self.files[d.file].source orelse return null;
        return source[d.start..d.end];
    }

    /// Find a declaration by its unit and the name written there.
    pub fn findDecl(self: *const Snapshot, unit: u32, name: []const u8) ?DeclId {
        for (self.decls, 0..) |d, i| {
            if (d.unit == unit and std.mem.eql(u8, d.name, name)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }
};

pub const Error = std.mem.Allocator.Error;

/// Collects units in graph order, dependencies first, so every nominal type a
/// unit can name is already declared when its signatures are read.
pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    files: std.ArrayList(File) = .empty,
    units: std.ArrayList(Unit) = .empty,
    decls: std.ArrayList(Decl) = .empty,
    types: std.ArrayList(TypeInfo) = .empty,
    /// Canonical nominal name, as `typecheck` spells it, to declaration.
    nominals: std.hash_map.String(DeclId) = .empty,

    pub fn init(allocator: std.mem.Allocator) Builder {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Builder) void {
        self.arena.deinit();
    }

    /// Hand the collected results over. The builder is empty afterwards.
    pub fn finish(self: *Builder) Snapshot {
        const result: Snapshot = .{
            .arena = self.arena,
            .files = self.files.items,
            .units = self.units.items,
            .decls = self.decls.items,
            .types = self.types.items,
        };
        self.* = .init(self.arena.child_allocator);
        return result;
    }

    /// Record one unit that both checkers accepted.
    pub fn addUnit(
        self: *Builder,
        module: *const ast.Module,
        source: ?[]const u8,
        checker: *typecheck.Checker,
        borrow: *const borrowck.Checker,
    ) Error!void {
        const a = self.arena.allocator();
        const unit: u32 = @intCast(self.units.items.len);
        const first = self.decls.items.len;

        // Identities first: a field or a signature may name a later item.
        for (module.items) |item| {
            const name, const is_public = switch (item.kind) {
                .fn_def => |f| .{ f.name, f.is_public },
                .struct_def => |s| .{ s.name, s.is_public },
                .enum_def => |e| .{ e.name, e.is_public },
                .const_def => |c| .{ c.name, c.is_public },
                .use_decl => continue,
            };
            const id: DeclId = @fromBackingInt(@intCast(self.decls.items.len));
            try self.decls.append(a, .{
                .unit = unit,
                .name = try a.dupe(u8, name),
                .is_public = is_public,
                .file = try self.fileOf(item.span.path orelse module.path, item.span.source orelse source),
                .start = item.span.start,
                .end = item.span.end,
                .kind = .{ .structure = &.{} },
            });
            if (item.kind == .struct_def or item.kind == .enum_def) {
                const canonical = if (checker.unit_name) |prefix|
                    try std.fmt.allocPrint(a, "{s}.{s}", .{ prefix, name })
                else
                    try a.dupe(u8, name);
                try self.nominals.put(a, canonical, id);
            }
        }

        var index = first;
        for (module.items) |item| {
            const kind: Decl.Kind = switch (item.kind) {
                .use_decl => continue,
                .const_def => |c| .{ .constant = try self.internType(checker.constType(c.name)) },
                .fn_def => |f| blk: {
                    const params = try a.alloc(Param, f.params.len);
                    for (f.params, params) |p, *out| out.* = .{
                        .name = try a.dupe(u8, p.name),
                        .ownership = p.ownership,
                        .ty = try self.resolve(checker, &p.ty),
                    };
                    const ret = if (f.return_type) |*ty| try self.resolve(checker, ty) else try self.intern(.{ .scalar = .unit });
                    break :blk .{ .function = .{ .params = params, .ret = ret, .ret_ownership = returnOwnership(f.return_type), .has_body = f.body != null } };
                },
                .struct_def => |s| blk: {
                    const fields = try a.alloc(Field, s.fields.len);
                    for (s.fields, fields) |f, *out| out.* = .{
                        .name = try a.dupe(u8, f.name),
                        .ownership = f.ownership,
                        .ty = try self.resolve(checker, &f.ty),
                    };
                    break :blk .{ .structure = fields };
                },
                .enum_def => |e| blk: {
                    const variants = try a.alloc(Variant, e.variants.len);
                    for (e.variants, variants, 0..) |name, *out, i| out.* = .{
                        .name = try a.dupe(u8, name),
                        .value = e.variantValue(i),
                    };
                    break :blk .{ .enumeration = variants };
                },
            };
            self.decls.items[index].kind = kind;
            index += 1;
        }

        const bindings = try a.alloc(Binding, borrow.next_binding_id);
        for (bindings, 0..) |*out, i| {
            const id: u32 = @intCast(i);
            out.* = .{
                .name = try a.dupe(u8, borrow.bindingName(id) orelse ""),
                .moved = borrow.wasMoved(id),
                .wholly_moved = borrow.wasWhollyMoved(id),
            };
        }
        try self.units.append(a, .{
            .name = if (checker.unit_name) |name| try a.dupe(u8, name) else null,
            .path = try a.dupe(u8, module.path),
            .bindings = bindings,
        });
    }

    /// Paths can repeat with different text (an embedded module, a test), so a
    /// file is its path and its bytes.
    fn fileOf(self: *Builder, path: []const u8, source: ?[]const u8) Error!u32 {
        for (self.files.items, 0..) |file, i| {
            if (!std.mem.eql(u8, file.path, path)) continue;
            const same = if (file.source) |a| if (source) |b| std.mem.eql(u8, a, b) else false else source == null;
            if (same) return @intCast(i);
        }
        const a = self.arena.allocator();
        try self.files.append(a, .{
            .path = try a.dupe(u8, path),
            .source = if (source) |text| try a.dupe(u8, text) else null,
        });
        return @intCast(self.files.items.len - 1);
    }

    fn resolve(self: *Builder, checker: *typecheck.Checker, te: *const ast.TypeExpr) Error!TypeId {
        return self.internType(try checker.resolveTypeQuiet(te));
    }

    /// Convert a checker type, whose children live in the checker's arena.
    pub fn internType(self: *Builder, ty: types.Type) Error!TypeId {
        return self.intern(switch (ty) {
            .optional => |inner| .{ .optional = try self.internType(inner.*) },
            .list => |inner| .{ .list = try self.internType(inner.*) },
            .result => |r| .{ .result = .{ .ok = try self.internType(r.ok.*), .err = try self.internType(r.err.*) } },
            // A name with no declaration is recovery, not a type to rely on.
            .struct_type, .enum_type => |name| if (self.nominals.get(name)) |id| .{ .nominal = id } else .{ .scalar = .unknown },
            .func => |f| blk: {
                const params = try self.arena.allocator().alloc(TypeId, f.params.len);
                for (f.params, params) |p, *out| out.* = try self.internType(p);
                break :blk .{ .func = .{ .params = params, .ret = try self.internType(f.ret.*) } };
            },
            inline else => |_, tag| .{ .scalar = @field(Scalar, @tagName(tag)) },
        });
    }

    /// A program names few distinct types, so a scan beats a hash context over
    /// a union that holds slices.
    fn intern(self: *Builder, info: TypeInfo) Error!TypeId {
        for (self.types.items, 0..) |existing, i| {
            if (sameInfo(existing, info)) return @fromBackingInt(@intCast(i));
        }
        try self.types.append(self.arena.allocator(), info);
        return @fromBackingInt(@intCast(self.types.items.len - 1));
    }
};

/// `-> arc T` and `-> shared T` hand back something other than an owner.
fn returnOwnership(return_type: ?ast.TypeExpr) ast.Ownership {
    const ty = return_type orelse return .owned;
    return if (ty == .ref) ty.ref.ownership else .owned;
}

fn sameInfo(a: TypeInfo, b: TypeInfo) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .scalar => |s| s == b.scalar,
        .optional => |id| id == b.optional,
        .list => |id| id == b.list,
        .result => |r| r.ok == b.result.ok and r.err == b.result.err,
        .nominal => |id| id == b.nominal,
        .func => |f| f.ret == b.func.ret and std.mem.eql(TypeId, f.params, b.func.params),
    };
}

test "interned types are equal exactly when their structure is" {
    var b: Builder = .init(std.testing.allocator);
    defer b.deinit();
    const int = try b.internType(types.t_int);
    const list = try b.internType(.{ .list = &types.t_int });
    try std.testing.expectEqual(int, try b.internType(types.t_int));
    try std.testing.expectEqual(list, try b.internType(.{ .list = &types.t_int }));
    try std.testing.expect(list != try b.internType(.{ .list = &types.t_int32 }));
    try std.testing.expect(list != try b.internType(.{ .optional = &types.t_int }));
    try std.testing.expect(int != try b.internType(types.t_unknown));
    // UInt8 and Byte share a C type and are still two types.
    try std.testing.expect(try b.internType(types.t_uint8) != try b.internType(types.t_byte));
    const f: types.Type = .{ .func = .{ .params = &.{ types.t_int, types.t_bool }, .ret = &types.t_int } };
    const g: types.Type = .{ .func = .{ .params = &.{types.t_int}, .ret = &types.t_int } };
    try std.testing.expectEqual(try b.internType(f), try b.internType(f));
    try std.testing.expect(try b.internType(f) != try b.internType(g));
}
