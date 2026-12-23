//! The Cell typechecker.
//!
//! Two passes over a module. `collectItems` registers every struct, enum, and
//! function signature at module scope, so a function may call one declared
//! later in the file. `checkItem` then walks bodies with those signatures
//! already visible.
//!
//! Types live in `types.zig` and are allocated from an arena owned by the
//! `Checker`, together with every formatted diagnostic message. One
//! `arena.deinit()` in `Checker.deinit` releases both, which is why a message
//! may be built with `allocPrint` and handed to the bag as a plain slice.
//!
//! Diagnostics are NOT printed here. `checkModule` fills `self.diagnostics` and
//! returns; the caller renders the bag through `diag.Bag.printAll`, which is
//! what produces the source line and caret. `root.check` does that.

const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const generic = @import("generic.zig");

const Type = types.Type;

/// The anonymous payload structs inside `ast.Expr.Kind` have no name to import,
/// so they are named here for the helpers that take one.
const CallExpr = @FieldType(ast.Expr.Kind, "call");
const BinaryExpr = @FieldType(ast.Expr.Kind, "binary");
const FieldExpr = @FieldType(ast.Expr.Kind, "field");
const IndexExpr = @FieldType(ast.Expr.Kind, "index");
const StructLitExpr = @FieldType(ast.Expr.Kind, "struct_lit");

pub const ModuleImport = struct {
    name: []const u8,
    module: *const ast.Module,
    unit_name: ?[]const u8 = null,
    /// Already checked declaring context, including its direct imports.
    context: ?*const Checker = null,
};

pub const Checker = struct {
    allocator: std.mem.Allocator,
    unit_name: ?[]const u8 = null,
    /// This is the compiler's own `std.meta`, whose functions are intrinsics.
    is_compiler: bool = false,
    module: ?*const ast.Module = null,
    imports: []const ModuleImport = &.{},
    import_contexts: std.ArrayList(*Checker) = .empty,
    owned_contexts: std.ArrayList(*Checker) = .empty,
    /// Backs every constructed type and every formatted message.
    arena_state: std.heap.ArenaAllocator,
    diagnostics: diag.Bag = .{},

    /// Value bindings, innermost last. A flat stack searched backward rather
    /// than one map per scope: a scope here holds a handful of names, so the
    /// linear scan is cheaper than a hash map and cannot get the shadowing
    /// order wrong.
    scopes: std.ArrayList(Entry) = .empty,
    /// 0 is module scope, a function body is 1, each block nests deeper.
    depth: u32 = 0,

    /// Named types are module-wide. Cell has no local type declarations, so
    /// these do not belong on the scope stack.
    structs: std.hash_map.String(ast.StructDef),
    enums: std.hash_map.String(ast.EnumDef),
    /// Unannotated consts whose type is known, and those being inferred.
    consts_done: std.hash_map.Auto(*const ast.ConstDef, void) = .empty,
    consts_pending: std.hash_map.Auto(*const ast.ConstDef, void) = .empty,

    /// Instances of this module's templates, and expressions that ran at
    /// compile time in it. `comptime.zig` fills both.
    instances: std.ArrayList(*ast.Item) = .empty,
    forced: std.ArrayList(ast.Expr) = .empty,
    /// Types named by an instance that this module does not import, by
    /// canonical name, with the checker that owns each.
    foreign: std.hash_map.String(*Checker) = .empty,

    /// The next expression checked may be a compile-time value that owns
    /// memory. `checkExprIn` reads and clears it, so it never reaches further
    /// than the one expression it was set for.
    accept_frozen: bool = false,
    /// Inside how many expressions that run at compile time the check is.
    comptime_depth: u32 = 0,

    /// Declared return type of the function whose body is being checked.
    fn_return: Type = types.t_unit,
    /// The `while` bodies enclosing the statement being checked, innermost
    /// last, each with its label (null when none was written) and the span of
    /// its statement. `break` and `continue` outside a loop have nothing to
    /// jump to and would emit C that does not compile, and a label no
    /// enclosing loop carries names nothing, so both are rejected here rather
    /// than downstream. A loop's condition is checked before its entry is
    /// pushed, so a jump in the condition belongs to the enclosing loop, the
    /// same rule `hir.lower`, borrowck and codegen follow.
    loop_labels: std.ArrayList(LoopLabel) = .empty,

    const LoopLabel = struct { name: ?[]const u8, span: ast.Span };

    pub const Symbol = struct {
        ownership: ast.Ownership,
        mutable: bool,
        ty: Type,
        /// Bound by `comptime let`.
        is_comptime: bool = false,
    };

    const Entry = struct {
        name: []const u8,
        depth: u32,
        sym: Symbol,
    };

    pub fn init(allocator: std.mem.Allocator) Checker {
        return .{
            .allocator = allocator,
            .arena_state = .init(allocator),
            .structs = .empty,
            .enums = .empty,
        };
    }

    pub fn deinit(self: *Checker) void {
        for (self.owned_contexts.items) |context| {
            context.deinit();
            self.allocator.destroy(context);
        }
        self.owned_contexts.deinit(self.allocator);
        self.import_contexts.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
        self.loop_labels.deinit(self.allocator);
        self.structs.deinit(self.allocator);
        self.enums.deinit(self.allocator);
        self.consts_done.deinit(self.allocator);
        self.consts_pending.deinit(self.allocator);
        self.instances.deinit(self.allocator);
        self.forced.deinit(self.allocator);
        self.foreign.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.arena_state.deinit();
    }

    fn arena(self: *Checker) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    // -- entry point --------------------------------------------------------

    /// Check a module. Problems land in `self.diagnostics`; the only error this
    /// returns is allocation failure. The caller decides what to do with a bag
    /// that `hasErrors()`.
    pub fn checkModule(self: *Checker, module: *ast.Module) CheckError!void {
        try self.checkModuleWithImports(module, null, &.{});
    }

    pub fn checkModuleWithImports(self: *Checker, module: *ast.Module, unit_name: ?[]const u8, imports: []const ModuleImport) CheckError!void {
        self.diagnostics.path = module.path;
        self.unit_name = unit_name;
        self.module = module;
        self.imports = try self.arena().dupe(ModuleImport, imports);
        for (imports, 0..) |import, i| {
            for (imports[0..i]) |previous| {
                if (std.mem.eql(u8, previous.name, import.name)) try self.duplicate(ast.Span.none, import.name);
            }
            if (import.context) |context| {
                try self.import_contexts.append(self.allocator, @constCast(context));
            } else {
                const context = try self.allocator.create(Checker);
                context.* = Checker.init(self.allocator);
                self.owned_contexts.append(self.allocator, context) catch |err| {
                    context.deinit();
                    self.allocator.destroy(context);
                    return err;
                };
                context.unit_name = import.unit_name orelse import.name;
                context.module = import.module;
                try context.collectItems(import.module.items);
                try self.import_contexts.append(self.allocator, context);
            }
        }
        try self.collectItems(module.items);
        for (module.items) |*item| {
            try self.checkItem(item);
        }
    }

    fn nominalName(self: *Checker, name: []const u8) CheckError![]const u8 {
        return if (self.unit_name) |unit| try std.fmt.allocPrint(self.arena(), "{s}.{s}", .{ unit, name }) else name;
    }

    fn importIndex(self: *const Checker, name: []const u8) ?usize {
        for (self.imports, 0..) |import, i| if (std.mem.eql(u8, import.name, name)) return i;
        return null;
    }

    fn itemName(item: ast.Item) []const u8 {
        return switch (item.kind) {
            .fn_def => |f| f.name,
            .struct_def => |v| v.name,
            .enum_def => |v| v.name,
            .const_def => |v| v.name,
            .use_decl => "",
        };
    }

    fn itemPublic(item: ast.Item) bool {
        return switch (item.kind) {
            .fn_def => |f| f.is_public,
            .struct_def => |v| v.is_public,
            .enum_def => |v| v.is_public,
            .const_def => |v| v.is_public,
            .use_decl => false,
        };
    }

    /// Functions and constants share the value namespace; the rest are types.
    fn isValue(item: ast.Item) bool {
        return item.kind == .fn_def or item.kind == .const_def;
    }

    // -- what the compile-time evaluator reads --------------------------------

    pub fn findConst(self: *const Checker, name: []const u8) ?*const ast.ConstDef {
        const module = self.module orelse return null;
        for (module.items) |*item| {
            if (item.kind == .const_def and std.mem.eql(u8, item.kind.const_def.name, name)) return &item.kind.const_def;
        }
        return null;
    }

    pub fn findFunction(self: *const Checker, name: []const u8) ?*const ast.FnDef {
        const module = self.module orelse return null;
        for (module.items) |*item| {
            if (item.kind == .fn_def and std.mem.eql(u8, item.kind.fn_def.name, name)) return &item.kind.fn_def;
        }
        for (self.instances.items) |item| if (std.mem.eql(u8, item.kind.fn_def.name, name)) return &item.kind.fn_def;
        return null;
    }

    pub fn importedContext(self: *const Checker, qualifier: []const u8) ?*Checker {
        return self.import_contexts.items[self.importIndex(qualifier) orelse return null];
    }

    pub const Variant = struct { enum_name: []const u8, name: []const u8, value: i64 };

    pub fn enumVariant(self: *Checker, enum_name: []const u8, name: []const u8) CheckError!?Variant {
        const def = self.enums.get(enum_name) orelse return null;
        for (def.variants, 0..) |variant, i| {
            if (std.mem.eql(u8, variant, name)) return .{ .enum_name = try self.nominalName(def.name), .name = variant, .value = def.variantValue(i) };
        }
        return null;
    }

    /// The checked type of a module constant, `unknown` if it has none.
    pub fn constType(self: *const Checker, name: []const u8) Type {
        for (self.scopes.items) |entry| {
            if (entry.depth == 0 and std.mem.eql(u8, entry.name, name)) return entry.sym.ty;
        }
        return types.t_unknown;
    }

    /// Is `name` taken by any item, so that a new function cannot have it?
    pub fn isDeclared(self: *const Checker, name: []const u8) bool {
        for (self.module.?.items) |item| if (std.mem.eql(u8, itemName(item), name)) return true;
        if (self.findFunction(name) != null) return true;
        // A local spelled like a generated function would shadow it, so a
        // name the source mentions anywhere is taken too.
        const source = self.diagnostics.source orelse return false;
        return std.mem.indexOf(u8, source, name) != null;
    }

    pub fn isEnumName(self: *const Checker, name: []const u8) bool {
        return self.enums.contains(name);
    }

    /// Memory that lives as long as the diagnostics do.
    pub fn messageArena(self: *Checker) std.mem.Allocator {
        return self.arena();
    }

    fn importedItem(self: *const Checker, qualifier: []const u8, name: []const u8) ?ast.Item {
        const index = self.importIndex(qualifier) orelse return null;
        for (self.imports[index].module.items) |item| {
            if (std.mem.eql(u8, itemName(item), name)) return item;
        }
        return null;
    }

    /// Canonical exported AST signatures preserve ownership for borrow checking.
    fn normalizedType(self: *Checker, te: ast.TypeExpr) CheckError!ast.TypeExpr {
        return switch (te) {
            .name => |name| blk: {
                const semantic = try self.resolveTypeQuiet(&te);
                break :blk .{ .name = switch (semantic) {
                    .struct_type, .enum_type => |identity| identity,
                    else => name,
                } };
            },
            .list, .optional => |inner| blk: {
                const normalized = try self.arena().create(ast.TypeExpr);
                normalized.* = try self.normalizedType(inner.*);
                break :blk if (te == .list) .{ .list = normalized } else .{ .optional = normalized };
            },
            .ref => |r| blk: {
                const normalized = try self.arena().create(ast.TypeExpr);
                normalized.* = try self.normalizedType(r.inner.*);
                break :blk .{ .ref = .{ .ownership = r.ownership, .inner = normalized } };
            },
            .result => |r| blk: {
                const ok = try self.arena().create(ast.TypeExpr);
                const err = try self.arena().create(ast.TypeExpr);
                ok.* = try self.normalizedType(r.ok.*);
                err.* = try self.normalizedType(r.err.*);
                break :blk .{ .result = .{ .ok = ok, .err = err } };
            },
            .unit => .unit,
        };
    }

    pub fn exportedFunction(self: *Checker, name: []const u8) CheckError!?ast.FnDef {
        const module = self.module orelse return null;
        for (module.items) |*item| {
            if (item.kind != .fn_def or generic.isTemplate(&item.kind.fn_def) or !item.kind.fn_def.is_public or !std.mem.eql(u8, item.kind.fn_def.name, name)) continue;
            var def = item.kind.fn_def;
            def.name = try self.nominalName(name);
            def.params = try self.arena().dupe(ast.Param, def.params);
            for (def.params) |*param| param.ty = try self.normalizedType(param.ty);
            if (def.return_type) |ty| def.return_type = try self.normalizedType(ty);
            def.body = null;
            return def;
        }
        return null;
    }

    pub fn exportedStruct(self: *Checker, name: []const u8) CheckError!?ast.StructDef {
        const def = self.structs.get(name) orelse return null;
        return if (def.is_public) try self.canonicalStruct(def) else null;
    }

    fn canonicalStruct(self: *Checker, def: ast.StructDef) CheckError!ast.StructDef {
        var result = def;
        result.name = try self.nominalName(def.name);
        result.fields = try self.arena().dupe(ast.Field, def.fields);
        for (result.fields) |*field| field.ty = try self.normalizedType(field.ty);
        return result;
    }

    pub const Nominal = struct { name: []const u8, def: union(enum) { structure: ast.StructDef, enumeration: ast.EnumDef } };

    /// Every type in `foreign`, spelled as instances spell it.
    pub fn foreignTypes(self: *Checker) CheckError![]const Nominal {
        var out: std.ArrayList(Nominal) = .empty;
        var it = self.foreign.iterator();
        while (it.next()) |entry| {
            const context = entry.value_ptr.*;
            const identity = entry.key_ptr.*;
            const name = try std.fmt.allocPrint(self.arena(), "{c}{s}", .{ ast.foreign_mark, identity });
            if (context.structs.get(identity)) |def| {
                try out.append(self.arena(), .{ .name = name, .def = .{ .structure = try context.canonicalStruct(def) } });
            } else if (context.enums.get(identity)) |def| {
                var named = def;
                named.name = identity;
                try out.append(self.arena(), .{ .name = name, .def = .{ .enumeration = named } });
            }
        }
        return out.items;
    }

    pub fn exportedEnum(self: *Checker, name: []const u8) CheckError!?ast.EnumDef {
        var def = self.enums.get(name) orelse return null;
        if (!def.is_public) return null;
        def.name = try self.nominalName(def.name);
        return def;
    }

    pub fn importedFunction(self: *Checker, name: []const u8) CheckError!?ast.FnDef {
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
        const index = self.importIndex(name[0..dot]) orelse return null;
        return self.import_contexts.items[index].exportedFunction(name[dot + 1 ..]);
    }

    fn importedType(self: *Checker, name: []const u8, span: ast.Span, report: bool) CheckError!?Type {
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
        const index = self.importIndex(name[0..dot]) orelse return null;
        const item = self.importedItem(name[0..dot], name[dot + 1 ..]) orelse return null;
        if (!itemPublic(item)) {
            if (report) try self.errf(span, "item '{s}' is private", .{name});
            return types.t_unknown;
        }
        const context = self.import_contexts.items[index];
        return switch (item.kind) {
            .struct_def => |def| Type{ .struct_type = try context.nominalName(def.name) },
            .enum_def => |def| Type{ .enum_type = try context.nominalName(def.name) },
            else => null,
        };
    }

    fn privateType(self: *Checker, te: ast.TypeExpr) ?[]const u8 {
        return switch (te) {
            .name => |name| blk: {
                const module = self.module orelse break :blk null;
                for (module.items) |item| {
                    if ((item.kind == .struct_def or item.kind == .enum_def) and std.mem.eql(u8, itemName(item), name) and !itemPublic(item)) break :blk name;
                }
                break :blk null;
            },
            .list, .optional => |inner| self.privateType(inner.*),
            .ref => |r| self.privateType(r.inner.*),
            .result => |r| self.privateType(r.ok.*) orelse self.privateType(r.err.*),
            .unit => null,
        };
    }

    fn publicType(self: *Checker, te: ast.TypeExpr, span: ast.Span) CheckError!void {
        if (self.privateType(te)) |name| try self.errf(span, "public signature exposes private type '{s}'", .{name});
    }

    /// Pass one: every item name and signature, before any body is walked.
    fn collectItems(self: *Checker, items: []ast.Item) CheckError!void {
        for (items, 0..) |item, i| {
            if (item.kind == .use_decl) continue;
            const name = itemName(item);
            if (self.importIndex(name) != null) try self.duplicate(item.span, name);
            for (items[0..i]) |previous| {
                // Existing type and value tables diagnose duplicates within
                // their own namespaces; this closes the cross-kind gap.
                if (previous.kind != .use_decl and isValue(previous) != isValue(item) and std.mem.eql(u8, itemName(previous), name)) {
                    try self.duplicate(item.span, name);
                    break;
                }
            }
        }
        for (items) |*item| {
            switch (item.kind) {
                .struct_def => |s| {
                    if (self.structs.contains(s.name) or self.enums.contains(s.name)) {
                        try self.duplicate(item.span, s.name);
                        continue;
                    }
                    try self.structs.put(self.allocator, s.name, s);
                    try self.structs.put(self.allocator, try self.nominalName(s.name), s);
                },
                .enum_def => |e| {
                    if (self.structs.contains(e.name) or self.enums.contains(e.name)) {
                        try self.duplicate(item.span, e.name);
                        continue;
                    }
                    try self.enums.put(self.allocator, e.name, e);
                    try self.enums.put(self.allocator, try self.nominalName(e.name), e);
                    try self.checkEnumValues(item.span, &e);
                },
                .fn_def, .const_def, .use_decl => {},
            }
        }

        // Signatures and field types are resolved only after every named type
        // is registered, so a function may take a struct declared below it and
        // `struct A { b: B }` may mention `B` before `B` is written.
        for (items) |*item| {
            switch (item.kind) {
                .fn_def => |*f| try self.declareFunction(item.span, f),
                .struct_def => |s| {
                    for (s.fields) |field| {
                        if (s.is_public) try self.publicType(field.ty, item.span);
                        const field_ty = try self.resolveType(&field.ty, item.span);
                        try self.refuseUnitValue(item.span, field_ty);
                    }
                },
                .const_def => |c| {
                    if (c.is_public) if (c.ty) |ty| try self.publicType(ty, item.span);
                    if (c.ownership != .owned and c.ownership != .copy) {
                        try self.errf(item.span, "a 'const' is 'copy' or 'owned', not '{s}'", .{@tagName(c.ownership)});
                    }
                    try self.declare(item.span, c.name, .{
                        .ownership = .copy,
                        .mutable = false,
                        .ty = if (c.ty) |ty| try self.resolveType(&ty, item.span) else types.t_unknown,
                    });
                },
                else => {},
            }
        }
        // A const with no written type takes its value's. Every signature and
        // written type is known by now; other consts are inferred on demand.
        for (items) |*item| {
            if (item.kind == .const_def and item.kind.const_def.ty == null) try self.inferConst(&item.kind.const_def);
        }
    }

    fn declareFunction(self: *Checker, span: ast.Span, f: *const ast.FnDef) CheckError!void {
        if (f.is_public and f.instance == null) {
            for (f.params) |p| try self.publicType(p.ty, span);
            if (f.return_type) |rt| try self.publicType(rt, span);
        }
        const ty: Type = if (generic.isTemplate(f)) blk: {
            // Its types depend on arguments nobody has given yet.
            for (f.params, 0..) |p, i| {
                for (f.params[0..i]) |previous| if (std.mem.eql(u8, previous.name, p.name)) try self.duplicate(span, p.name);
            }
            if (std.mem.eql(u8, f.name, "main")) try self.errf(span, "'main' cannot have 'comptime' parameters", .{});
            break :blk types.t_unknown;
        } else blk: {
            const params = try self.arena().alloc(Type, f.params.len);
            for (f.params, params) |p, *param| {
                if (isTypeType(p.ty) and !self.structs.contains("Type") and !self.enums.contains("Type")) {
                    try self.errf(span, "'Type' exists only at compile time; write 'comptime copy {s}: Type'", .{p.name});
                    param.* = types.t_unknown;
                    continue;
                }
                param.* = try self.resolveType(&p.ty, span);
                try self.refuseUnitValue(span, param.*);
            }
            const ret = try self.arena().create(Type);
            ret.* = if (f.return_type) |rt| try self.resolveType(&rt, span) else types.t_unit;
            break :blk .{ .func = .{ .params = params, .ret = ret } };
        };
        try self.declare(span, f.name, .{ .ownership = .copy, .mutable = false, .ty = ty });
    }

    // -- templates ------------------------------------------------------------

    pub const Template = struct { owner: *Checker, def: *const ast.FnDef };

    pub fn isTypeType(te: ast.TypeExpr) bool {
        return te == .name and std.mem.eql(u8, te.name, "Type");
    }

    /// The template that calling `callee` would use. The caller must know that
    /// no local hides the name.
    pub fn templateNamed(self: *const Checker, callee: *const ast.Expr) ?Template {
        var e = callee;
        while (e.kind == .annotated) e = e.kind.annotated.value;
        const owner: *Checker, const name = switch (e.kind) {
            .ident => |name| .{ @constCast(self), name },
            .field => |f| if (f.base.kind == .ident) .{ self.importedContext(f.base.kind.ident) orelse return null, f.name } else return null,
            else => return null,
        };
        const def = owner.findFunction(name) orelse return null;
        if (!generic.isTemplate(def) or (owner != self and !def.is_public)) return null;
        return .{ .owner = owner, .def = def };
    }

    fn templateCallee(self: *const Checker, callee: *const ast.Expr) ?Template {
        const root = ast.rootName(callee) orelse return null;
        const found = self.templateNamed(callee) orelse return null;
        return if (self.isLocal(root)) null else found;
    }

    /// A template call checks its arguments against the signature that the
    /// type arguments give it. Values come later: no type depends on one yet.
    fn checkTemplateCall(self: *Checker, span: ast.Span, c: *const CallExpr, template: Template) CheckError!Type {
        const def = template.def;
        const owner = template.owner;
        if (def.params.len != c.args.len) {
            try self.errf(span, "expected {d} arguments, found {d}", .{ def.params.len, c.args.len });
            return types.t_unknown;
        }
        if (def.body == null) {
            try self.errf(span, "'{s}' has no body to compile for these arguments", .{def.name});
            return types.t_unknown;
        }
        const keep = self.module.?.allocator;
        var bindings: std.ArrayList(generic.Binding) = .empty;
        var known = true;
        for (def.params, c.args, 1..) |p, *arg, number| {
            if (p.is_comptime and isTypeType(p.ty)) {
                const te = try self.typeArgument(arg) orelse {
                    known = false;
                    continue;
                };
                arg.kind = .{ .type_value = te };
                try bindings.append(self.arena(), .{ .name = p.name, .value = .{ .type = try self.translate(owner, te) } });
                continue;
            }
            const substitution: generic.Substitution = .{ .arena = keep, .bindings = bindings.items };
            const written = try substitution.typeExpr(p.ty);
            const want = try owner.resolveTypeQuiet(&written);
            if (want.isUnknown() and known) {
                try self.errf(arg.span, "parameter '{s}' of '{s}' has an unknown type", .{ p.name, def.name });
                known = false;
            }
            if (p.is_comptime) {
                if (!isConstant(want)) {
                    try self.errf(arg.span, "a 'comptime' parameter of type {s} is not implemented", .{try self.typeName(want)});
                    known = false;
                }
                if (arg.kind != .comptime_expr and arg.kind != .constant) {
                    const inner = try keep.create(ast.Expr);
                    inner.* = arg.*;
                    arg.kind = .{ .comptime_expr = .{ .value = inner } };
                }
            }
            const actual = try self.checkExprIn(arg, want);
            if (needsTypeError(want, actual, arg)) {
                try self.errf(arg.span, "argument {d} has type {s}, expected {s}", .{ number, try self.typeName(actual), try self.typeName(want) });
            }
        }
        if (!known) return types.t_unknown;
        const rt = def.return_type orelse return types.t_unit;
        const substitution: generic.Substitution = .{ .arena = keep, .bindings = bindings.items };
        const written = try substitution.typeExpr(rt);
        const ret = try owner.resolveTypeQuiet(&written);
        if (ret.isUnknown()) try self.errf(span, "'{s}' returns an unknown type", .{def.name});
        return ret;
    }

    /// Types that a compile-time value can have today.
    pub fn isConstant(ty: Type) bool {
        return ty.isUnknown() or ty.isNumeric() or ty == .boolean or ty == .enum_type;
    }

    const Question = enum {
        /// Does a value of this type own memory?
        owns,
        /// Has this type no compile-time form?
        refused,
    };

    fn ownsMemory(self: *Checker, ty: Type) CheckError!bool {
        var seen: std.ArrayList([]const u8) = .empty;
        return self.anyPart(ty, .owns, &seen);
    }

    /// Ask `question` of every part of `ty`. `seen` ends recursive structs.
    fn anyPart(self: *Checker, ty: Type, question: Question, seen: *std.ArrayList([]const u8)) CheckError!bool {
        return switch (ty) {
            .string => question == .owns,
            .list => |elem| question == .owns or try self.anyPart(elem.*, question, seen),
            .optional => |inner| self.anyPart(inner.*, question, seen),
            .result => |r| try self.anyPart(r.ok.*, question, seen) or try self.anyPart(r.err.*, question, seen),
            .unit, .func => question == .refused,
            .struct_type => |name| {
                for (seen.items) |s| if (std.mem.eql(u8, s, name)) return false;
                try seen.append(self.arena(), name);
                const context = self.structContext(name) orelse return true;
                for (context.structs.get(name).?.fields) |*field| {
                    if (isArcField(field)) return true;
                    if (try context.anyPart(try context.resolveTypeQuiet(&field.ty), question, seen)) return true;
                }
                return false;
            },
            else => false,
        };
    }

    pub fn isArcField(field: *const ast.Field) bool {
        return field.ownership == .arc or (field.ty == .ref and field.ty.ref.ownership == .arc);
    }

    /// Is `e` a compile-time value by itself: a const, a `comptime let` name,
    /// a `comptime` expression, or a field or settled index of one?
    fn isRecipe(self: *const Checker, e: *const ast.Expr) bool {
        return switch (e.kind) {
            .comptime_expr => true,
            .annotated => |a| self.isRecipe(a.value),
            .ident => |name| if (self.lookup(name)) |sym| sym.is_comptime or self.isConstName(name) else false,
            .field => |f| self.isImportedConst(e) or self.isRecipe(f.base),
            .index => |ix| self.isRecipe(ix.base) and (self.comptime_depth > 0 or self.isSettled(ix.index)),
            else => false,
        };
    }

    fn isImportedConst(self: *const Checker, e: *const ast.Expr) bool {
        if (e.kind != .field or e.kind.field.base.kind != .ident) return false;
        const qualifier = e.kind.field.base.kind.ident;
        if (self.lookup(qualifier) != null) return false;
        const item = self.importedItem(qualifier, e.kind.field.name) orelse return false;
        return item.kind == .const_def;
    }

    /// Does `e` use only literals and compile-time values?
    fn isSettled(self: *const Checker, e: *const ast.Expr) bool {
        return switch (e.kind) {
            .int, .float, .bool, .constant => true,
            .annotated => |a| self.isSettled(a.value),
            .unary => |u| self.isSettled(u.operand),
            .binary => |b| self.isSettled(b.left) and self.isSettled(b.right),
            else => self.isRecipe(e),
        };
    }

    /// `meta.instantiate`, the one intrinsic with a run-time result.
    pub fn isInstantiate(self: *const Checker, callee: *const ast.Expr) bool {
        var e = callee;
        while (e.kind == .annotated) e = e.kind.annotated.value;
        if (e.kind != .field or e.kind.field.base.kind != .ident) return false;
        const context = self.importedContext(e.kind.field.base.kind.ident) orelse return false;
        return context.is_compiler and std.mem.eql(u8, e.kind.field.name, "instantiate");
    }

    fn checkInstantiate(self: *Checker, span: ast.Span, args: []ast.Expr, expected: ?Type) CheckError!Type {
        if (args.len != 1) {
            for (args) |*arg| _ = try self.checkExpr(arg);
            try self.errf(span, "expected 1 argument, found {d}", .{args.len});
            return types.t_unknown;
        }
        self.accept_frozen = true;
        const ty = try self.checkExprIn(&args[0], expected);
        if (!ty.isUnknown() and !self.isRecipe(&args[0])) {
            try self.errf(args[0].span, "'meta.instantiate' takes a compile-time value: a 'const', a 'comptime let' or a 'comptime' expression", .{});
        }
        return ty;
    }

    /// Write `ty` so that this module can resolve it. Null when some part of
    /// it is unknown or has no spelling.
    pub fn spell(self: *Checker, ty: Type) CheckError!?ast.TypeExpr {
        const keep = self.module.?.allocator;
        switch (ty) {
            .unknown, .func => return null,
            .unit => return .unit,
            .struct_type => |name| return .{ .name = try self.spellNominal(name, self.structContext(name) orelse return null) },
            .enum_type => |name| return .{ .name = try self.spellNominal(name, self.enumContext(name) orelse return null) },
            .optional, .list => |inner| {
                const out = try keep.create(ast.TypeExpr);
                out.* = try self.spell(inner.*) orelse return null;
                return if (ty == .list) .{ .list = out } else .{ .optional = out };
            },
            .result => |r| {
                const ok = try keep.create(ast.TypeExpr);
                const err = try keep.create(ast.TypeExpr);
                ok.* = try self.spell(r.ok.*) orelse return null;
                err.* = try self.spell(r.err.*) orelse return null;
                return .{ .result = .{ .ok = ok, .err = err } };
            },
            else => return .{ .name = try types.name(keep, ty) },
        }
    }

    /// The name here of a struct or enum that `context` owns.
    pub fn spellNominal(self: *Checker, identity: []const u8, context: *Checker) CheckError![]const u8 {
        const keep = self.module.?.allocator;
        if (context == self) {
            // Its own names may be written with or without the module's.
            const start = if (self.unit_name) |unit|
                (if (std.mem.startsWith(u8, identity, unit) and identity.len > unit.len and identity[unit.len] == '.') unit.len + 1 else 0)
            else
                0;
            return keep.dupe(u8, identity[start..]);
        }
        try self.foreign.put(self.allocator, try self.arena().dupe(u8, identity), context);
        return std.fmt.allocPrint(keep, "{c}{s}", .{ ast.foreign_mark, identity });
    }

    /// Read an argument as a type: `Int`, `Point`, `geo.Point` or `[Int]`.
    /// Null when it is not one, which is reported.
    pub fn typeArgument(self: *Checker, e: *const ast.Expr) CheckError!?ast.TypeExpr {
        const te = try self.writtenType(e) orelse return null;
        const ty = try self.resolveType(&te, e.span);
        return if (ty.isUnknown()) null else te;
    }

    fn writtenType(self: *Checker, e: *const ast.Expr) CheckError!?ast.TypeExpr {
        const keep = self.module.?.allocator;
        switch (e.kind) {
            .type_value => |te| return te,
            .ident => |name| {
                if (self.lookup(name) == null) return .{ .name = name };
                try self.errf(e.span, "'{s}' is a value, not a type", .{name});
                return null;
            },
            .field => |f| if (f.base.kind == .ident and self.lookup(f.base.kind.ident) == null) {
                return .{ .name = try std.fmt.allocPrint(keep, "{s}.{s}", .{ f.base.kind.ident, f.name }) };
            },
            .list_lit => |items| if (items.len == 1) {
                const inner = try keep.create(ast.TypeExpr);
                inner.* = try self.writtenType(&items[0]) orelse return null;
                return .{ .list = inner };
            },
            else => {},
        }
        try self.errf(e.span, "expected a type here", .{});
        return null;
    }

    /// Rewrite a type this module names so that `owner` can resolve it.
    pub fn translate(self: *Checker, owner: *Checker, te: ast.TypeExpr) CheckError!ast.TypeExpr {
        if (owner == self) return te;
        const keep = owner.module.?.allocator;
        switch (te) {
            .unit => return te,
            .name => {
                const identity = switch (try self.resolveTypeQuiet(&te)) {
                    .struct_type, .enum_type => |name| name,
                    else => return te,
                };
                const context = self.structContext(identity) orelse self.enumContext(identity) orelse return te;
                return .{ .name = try owner.spellNominal(identity, context) };
            },
            .optional, .list => |inner| {
                const out = try keep.create(ast.TypeExpr);
                out.* = try self.translate(owner, inner.*);
                return if (te == .list) .{ .list = out } else .{ .optional = out };
            },
            .ref => |r| {
                const out = try keep.create(ast.TypeExpr);
                out.* = try self.translate(owner, r.inner.*);
                return .{ .ref = .{ .ownership = r.ownership, .inner = out } };
            },
            .result => |r| {
                const ok = try keep.create(ast.TypeExpr);
                const err = try keep.create(ast.TypeExpr);
                ok.* = try self.translate(owner, r.ok.*);
                err.* = try self.translate(owner, r.err.*);
                return .{ .result = .{ .ok = ok, .err = err } };
            },
        }
    }

    /// Declare and check an instance. False when it has errors, all reported.
    pub fn addInstance(self: *Checker, item: *ast.Item) CheckError!bool {
        const before = self.diagnostics.count(.err);
        try self.instances.append(self.allocator, item);
        try self.declareFunction(item.span, &item.kind.fn_def);
        if (self.diagnostics.count(.err) == before) try self.checkFn(item.span, &item.kind.fn_def);
        return self.diagnostics.count(.err) == before;
    }

    /// Check an expression that uses only module-level names, after the module.
    pub fn checkClosed(self: *Checker, e: *ast.Expr) CheckError!?Type {
        const before = self.diagnostics.count(.err);
        const ty = try self.checkExpr(e);
        return if (self.diagnostics.count(.err) == before) ty else null;
    }

    /// Give an unannotated const its type. Safe to call from inside another
    /// const's value, whose local names must not be visible here.
    fn inferConst(self: *Checker, def: *ast.ConstDef) CheckError!void {
        const index = for (self.scopes.items, 0..) |entry, i| {
            if (entry.depth == 0 and std.mem.eql(u8, entry.name, def.name)) break i;
        } else return;
        if (self.consts_done.contains(def)) return;
        if (self.consts_pending.contains(def)) {
            return self.errf(def.value.span, "constant '{s}' depends on itself", .{def.name});
        }
        try self.consts_pending.put(self.allocator, def, {});
        defer _ = self.consts_pending.remove(def);

        const module_len = for (self.scopes.items, 0..) |entry, i| {
            if (entry.depth != 0) break i;
        } else self.scopes.items.len;
        const inner = try self.arena().dupe(Entry, self.scopes.items[module_len..]);
        const depth = self.depth;
        const outer = self.comptime_depth;
        self.scopes.shrinkRetainingCapacity(module_len);
        self.depth = 0;
        self.comptime_depth = 1;
        self.accept_frozen = true;
        const ty = try self.checkExpr(&def.value);
        self.comptime_depth = outer;
        self.depth = depth;
        try self.scopes.appendSlice(self.allocator, inner);

        try self.checkConstType(def.value.span, ty);
        if (def.is_public) if (try self.spell(ty)) |written| try self.publicType(written, def.value.span);
        self.scopes.items[index].sym.ty = ty;
        try self.consts_done.put(self.allocator, def, {});
    }

    fn checkConstType(self: *Checker, span: ast.Span, ty: Type) CheckError!void {
        var seen: std.ArrayList([]const u8) = .empty;
        if (isConstant(ty) or !try self.anyPart(ty, .refused, &seen)) return;
        try self.errf(span, "a 'const' of type {s} is not implemented", .{try self.typeName(ty)});
    }

    fn checkConst(self: *Checker, def: *ast.ConstDef) CheckError!void {
        const written = def.ty orelse return; // `inferConst` checked the value
        const want = try self.resolveTypeQuiet(&written);
        self.comptime_depth += 1;
        self.accept_frozen = true;
        const actual = try self.checkExprIn(&def.value, want);
        self.comptime_depth -= 1;
        if (needsTypeError(want, actual, &def.value)) {
            try self.errf(def.value.span, "cannot initialize a binding of type {s} with a value of type {s}", .{ try self.typeName(want), try self.typeName(actual) });
        } else try self.checkConstType(def.value.span, want);
    }

    /// A compile-time value has no storage, so a callee cannot write to it. A
    /// scalar goes by value on every backend.
    fn refuseExclusiveRecipe(self: *Checker, c: *const CallExpr) CheckError!void {
        var target = c.callee;
        while (target.kind == .annotated) target = target.kind.annotated.value;
        const def = switch (target.kind) {
            .ident => |name| if (self.isLocal(name)) null else self.findFunction(name),
            .field => |f| if (f.base.kind == .ident and !self.isLocal(f.base.kind.ident))
                (if (self.importedContext(f.base.kind.ident)) |context| context.findFunction(f.name) else null)
            else
                null,
            else => null,
        } orelse return;
        for (c.args, 0..) |*arg, i| {
            if (i >= def.params.len) return;
            const p = def.params[i];
            if (p.ownership != .exclusive and !(p.ty == .ref and p.ty.ref.ownership == .exclusive)) continue;
            // `exclusive X` and `&mut X` are refused where they are written.
            if (arg.kind == .annotated or arg.kind == .unary or !self.isRecipe(arg)) continue;
            const ty = if (arg.kind == .ident) (if (self.lookup(arg.kind.ident)) |sym| sym.ty else types.t_unknown) else types.t_unknown;
            if (!ty.isUnknown() and isConstant(ty)) continue;
            try self.errf(arg.span, "a compile-time value cannot be passed as 'exclusive'", .{});
        }
    }

    /// A const has no storage to write to or to lend for writing.
    fn refuseConstWrite(self: *Checker, target: *const ast.Expr) CheckError!void {
        const name = ast.rootName(target) orelse return;
        if (self.isConstName(name)) return self.errf(target.span, "cannot change constant '{s}'", .{name});
        if (self.lookup(name)) |sym| if (sym.is_comptime) return self.errf(target.span, "cannot change compile-time name '{s}'", .{name});
        // `module.NAME`
        var e = target;
        while (e.kind == .annotated) e = e.kind.annotated.value;
        if (e.kind != .field or e.kind.field.base.kind != .ident or self.lookup(name) != null) return;
        const item = self.importedItem(name, e.kind.field.name) orelse return;
        if (item.kind == .const_def) try self.errf(target.span, "cannot change constant '{s}.{s}'", .{ name, e.kind.field.name });
    }

    fn isConstName(self: *const Checker, name: []const u8) bool {
        return !self.isLocal(name) and self.findConst(name) != null;
    }

    fn isLocal(self: *const Checker, name: []const u8) bool {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.scopes.items[i];
            if (std.mem.eql(u8, entry.name, name)) return entry.depth != 0;
        }
        return false;
    }

    /// Every variant needs its own Int32 value, or `match` cannot tell two of
    /// them apart. Implicit values are checked too, not only written ones.
    fn checkEnumValues(self: *Checker, span: ast.Span, e: *const ast.EnumDef) CheckError!void {
        for (e.variants, 0..) |name, i| {
            const value = e.variantValue(i);
            if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                try self.errf(span, "enum '{s}' variant '{s}' has value {d}, outside Int32", .{ e.name, name, value });
                return;
            }
            for (e.variants[0..i], 0..) |previous, j| {
                if (e.variantValue(j) == value) {
                    try self.errf(span, "enum '{s}' variants '{s}' and '{s}' have the same value {d}", .{ e.name, previous, name, value });
                    break;
                }
            }
        }
    }

    fn checkItem(self: *Checker, item: *ast.Item) CheckError!void {
        switch (item.kind) {
            // A template has no types to check; each instance is checked whole.
            .fn_def => |*f| if (!generic.isTemplate(f)) try self.checkFn(item.span, f),
            .const_def => |*c| try self.checkConst(c),
            .struct_def, .enum_def, .use_decl => {},
        }
    }

    fn checkFn(self: *Checker, span: ast.Span, f: *const ast.FnDef) CheckError!void {
        const saved_return = self.fn_return;
        defer self.fn_return = saved_return;

        // Signatures were resolved in collectItems. Reuse them so an unknown
        // parameter or return type is reported once, not once per pass.
        const fn_ty = if (self.lookup(f.name)) |sym| sym.ty else types.t_unknown;
        const param_tys: []const Type = switch (fn_ty) {
            .func => |func| func.params,
            else => &.{},
        };
        self.fn_return = switch (fn_ty) {
            .func => |func| func.ret.*,
            else => if (f.return_type) |rt| try self.resolveType(&rt, span) else types.t_unit,
        };

        self.pushScope();
        defer self.popScope();

        // Parameters share the function scope with the body's own bindings, so
        // a `let` reusing a parameter name is a duplicate rather than a shadow.
        // A signature and its body are one lexical region here.
        for (f.params, 0..) |p, i| {
            const ty = if (i < param_tys.len) param_tys[i] else try self.resolveType(&p.ty, span);
            try self.declare(span, p.name, .{
                .ownership = p.ownership,
                .mutable = p.ownership == .exclusive or p.ownership == .owned,
                .ty = ty,
            });
        }

        const body = f.body orelse return; // a bodyless declaration
        for (body) |*stmt| try self.checkStmt(stmt);

        if (self.fn_return.tag() != .unit and !alwaysReturns(body)) {
            try self.errf(span, "missing return in function '{s}' declared to return {s}", .{
                f.name,
                try self.typeName(self.fn_return),
            });
        }
    }

    // -- statements ---------------------------------------------------------

    fn checkStmt(self: *Checker, stmt: *ast.Stmt) CheckError!void {
        switch (stmt.kind) {
            .while_stmt => |*w| {
                const cond = try self.checkExpr(@constCast(&w.cond));
                if (!cond.isUnknown() and cond.tag() != .boolean) {
                    try self.errf(
                        w.cond.span,
                        "a while condition must be Bool, found {s}",
                        .{try self.typeName(cond)},
                    );
                }
                // A label may not repeat one already enclosing it: `break
                // :outer` would then name two loops. Sibling loops may reuse
                // a name, because neither encloses the other.
                if (w.label) |name| {
                    if (self.loopLabelIndex(name)) |i| {
                        try self.errf(stmt.span, "label '{s}' is already used by an enclosing loop", .{name});
                        try self.diagnostics.note(
                            self.allocator,
                            self.loop_labels.items[i].span,
                            try std.fmt.allocPrint(self.arena(), "the enclosing loop labelled '{s}' is here", .{name}),
                        );
                    }
                }
                // The body is a scope of its own, so a binding declared in it
                // does not leak past the loop.
                self.pushScope();
                defer self.popScope();
                try self.loop_labels.append(self.allocator, .{ .name = w.label, .span = stmt.span });
                defer _ = self.loop_labels.pop();
                for (w.body) |*s2| try self.checkStmt(@constCast(s2));
            },
            .break_stmt, .continue_stmt => |j| {
                const word = if (stmt.kind == .break_stmt) "break" else "continue";
                if (self.loop_labels.items.len == 0) {
                    try self.errf(stmt.span, "'{s}' is only valid inside a loop", .{word});
                } else if (j.label) |name| {
                    if (self.loopLabelIndex(name) == null) {
                        try self.errf(stmt.span, "no enclosing loop is labelled '{s}'", .{name});
                    }
                }
            },
            .let => |*l| {
                const annotated: ?Type = if (l.ty) |t| try self.resolveType(&t, stmt.span) else null;
                var bound: Type = annotated orelse types.t_unknown;
                if (l.is_comptime and l.ownership != .owned and l.ownership != .copy) {
                    try self.errf(stmt.span, "a 'comptime let' is 'copy' or 'owned', not '{s}'", .{@tagName(l.ownership)});
                }
                const annotated_unit = annotated != null and annotated.?.tag() == .unit;
                if (annotated_unit) try self.refuseUnitValue(stmt.span, types.t_unit);
                if (annotated == null) {
                    if (l.value) |*v| {
                        if (v.kind == .wrap and v.kind.wrap.ctor != .some) {
                            const word = switch (v.kind.wrap.ctor) {
                                .none => "'None' needs a declared optional type here",
                                .ok => "'Ok' needs a declared Result type here",
                                .err => "'Err' needs a declared Result type here",
                                .some => unreachable,
                            };
                            try self.errf(v.span, "{s}", .{word});
                        }
                    }
                }
                if (l.value) |*v| {
                    self.accept_frozen = l.is_comptime;
                    const actual = try self.checkExprIn(v, annotated);
                    if (annotated) |want| {
                        // A `let` of `()` is already refused above. Skip the
                        // mismatch so a unit initializer does not cascade.
                        if (!annotated_unit and needsTypeError(want, actual, v)) {
                            try self.errf(
                                v.span,
                                "cannot initialize a binding of type {s} with a value of type {s}",
                                .{ try self.typeName(want), try self.typeName(actual) },
                            );
                        }
                    } else {
                        bound = actual;
                        try self.refuseUnitValue(stmt.span, actual);
                    }
                }
                try self.declare(stmt.span, l.name, .{
                    .ownership = l.ownership,
                    .mutable = l.mutable,
                    .ty = bound,
                    .is_comptime = l.is_comptime,
                });
            },

            .expr => |*e| _ = try self.checkExpr(e),

            .return_stmt => |*opt| {
                if (opt.*) |*e| {
                    const actual = try self.checkExprIn(e, self.fn_return);
                    if (needsTypeError(self.fn_return, actual, e)) {
                        try self.errf(e.span, "return type mismatch: expected {s}, found {s}", .{
                            try self.typeName(self.fn_return),
                            try self.typeName(actual),
                        });
                    }
                } else if (self.fn_return.tag() != .unit) {
                    try self.errf(stmt.span, "return type mismatch: expected {s}, found {s}", .{
                        try self.typeName(self.fn_return),
                        try self.typeName(types.t_unit),
                    });
                }
            },

            .assign => |*a| {
                // Indexed assignment `a[i] = x` parses (the target is an
                // expression) and is refused here. The runtime helpers return
                // a Byte?; they do not write.
                if (isIndexExpr(&a.target)) {
                    try self.errf(a.target.span, "indexed assignment is not implemented", .{});
                    _ = try self.checkExpr(&a.target);
                    _ = try self.checkExpr(&a.value);
                    return;
                }
                // R14 (immutable assignment) is borrowck's rule. Typecheck only
                // checks that the value's type matches the target.
                const target = try self.checkExpr(&a.target);
                try self.refuseConstWrite(&a.target);
                const value = try self.checkExprIn(&a.value, target);
                if (needsTypeError(target, value, &a.value)) {
                    try self.errf(
                        a.value.span,
                        "cannot assign a value of type {s} to a target of type {s}",
                        .{ try self.typeName(value), try self.typeName(target) },
                    );
                }
            },
        }
    }

    /// Conservative: does this statement list definitely reach a `return`?
    /// Only a `return` at this level, or an `if` whose two arms both always
    /// return, counts. Anything subtler is reported as missing, which errs
    /// toward a diagnostic on correct code rather than silence on incorrect
    /// code.
    pub fn alwaysReturns(stmts: []const ast.Stmt) bool {
        for (stmts) |s| {
            switch (s.kind) {
                .return_stmt => return true,
                .expr => |e| if (exprAlwaysReturns(&e)) return true,
                else => {},
            }
        }
        return false;
    }

    fn exprAlwaysReturns(e: *const ast.Expr) bool {
        return switch (e.kind) {
            .block => |stmts| alwaysReturns(stmts),
            .if_expr => |i| blk: {
                const els = i.else_body orelse break :blk false;
                break :blk exprAlwaysReturns(i.then_body) and exprAlwaysReturns(els);
            },
            .annotated => |a| exprAlwaysReturns(a.value),
            else => false,
        };
    }

    // -- expressions --------------------------------------------------------

    fn checkExpr(self: *Checker, expr: *ast.Expr) CheckError!Type {
        return self.checkExprIn(expr, null);
    }

    /// Only direct literals take a width from their destination. Check the
    /// entire signed expression once, before visiting its unsigned token.
    fn checkExprIn(self: *Checker, expr: *ast.Expr, expected: ?Type) CheckError!Type {
        const accepted = self.accept_frozen;
        self.accept_frozen = false;
        const ty = try self.checkExprKind(expr, expected);
        // A compile-time value that owns memory has no owner at run time until
        // one is made, and making one is never implicit.
        if (!accepted and self.isRecipe(expr) and try self.ownsMemory(ty)) {
            try self.errf(expr.span, "this compile-time value of type {s} owns memory; 'meta.instantiate' makes a run-time value from it", .{try self.typeName(ty)});
            return types.t_unknown;
        }
        return ty;
    }

    fn checkExprKind(self: *Checker, expr: *ast.Expr, expected: ?Type) CheckError!Type {
        if (expr.integerLiteral()) |n| {
            const want = expected orelse types.t_int;
            const target = if (want.integerBits() != null) want else types.t_int;
            try checkIntegerRange(self, expr.span, target, n);
            return target;
        }
        switch (expr.kind) {
            .ident => |name| {
                if (self.lookup(name)) |sym| {
                    if (sym.ty.isUnknown() and self.templateCallee(expr) != null) {
                        try self.errf(expr.span, "'{s}' has 'comptime' parameters, so it can only be called", .{name});
                    } else if (sym.ty.isUnknown() and self.isConstName(name)) {
                        const def = @constCast(self.findConst(name).?);
                        if (def.ty == null) {
                            try self.inferConst(def);
                            return self.constType(name);
                        }
                    }
                    return sym.ty;
                }
                try self.errf(expr.span, "unknown identifier '{s}'", .{name});
                return types.t_unknown;
            },
            .int => unreachable,
            .float => return types.t_float,
            .string => return types.t_string,
            .bool => return types.t_bool,
            // The type is part of the constant; nothing here can change it.
            .constant => |c| return types.fromPrimitiveName(c.type_name) orelse .{ .enum_type = c.type_name },
            .type_value => {
                try self.errf(expr.span, "a type is not a value", .{});
                return types.t_unknown;
            },
            .comptime_expr => |*c| {
                c.slot = if (expected) |want| try self.spell(want) else null;
                self.comptime_depth += 1;
                defer self.comptime_depth -= 1;
                self.accept_frozen = true;
                return try self.checkExprIn(c.value, expected);
            },

            .call => |*c| {
                if (self.isInstantiate(c.callee) and !self.isLocal(ast.rootName(c.callee).?)) return try self.checkInstantiate(expr.span, c.args, expected);
                return try self.checkCall(expr.span, c);
            },
            .binary => |*b| return try self.checkBinary(expr.span, b),
            .field => |*f| return try self.checkField(expr.span, f),
            .index => |*ix| return try self.checkIndex(expr.span, ix),
            .struct_lit => |*sl| return try self.checkStructLit(expr.span, sl),

            .unary => |*u| {
                const operand = try self.checkExpr(u.operand);
                switch (u.op) {
                    // `&x` and `&mut x` borrow a place. Ownership is not part
                    // of a type here, so a borrow has its operand's type.
                    .ref_shared, .ref_exclusive => {
                        if (u.op == .ref_exclusive) try self.refuseConstWrite(u.operand);
                        if (!isConstant(operand) and self.isRecipe(u.operand)) try self.errf(expr.span, "a compile-time value has no address", .{});
                        return operand;
                    },
                    .not => {
                        if (!operand.isUnknown() and operand.tag() != .boolean) {
                            try self.errf(
                                expr.span,
                                "operator '!' requires a Bool operand, found {s}",
                                .{try self.typeName(operand)},
                            );
                        }
                        return types.t_bool;
                    },
                    .bit_not => {
                        if (!operand.isUnknown() and operand.integerBits() == null) {
                            try self.errf(expr.span, "operator '~' requires an integer operand, found {s}", .{try self.typeName(operand)});
                            return types.t_unknown;
                        }
                        return operand;
                    },
                    .neg => {
                        if (!operand.isUnknown() and !operand.isNumeric()) {
                            try self.errf(
                                expr.span,
                                "operator '-' requires a numeric operand, found {s}",
                                .{try self.typeName(operand)},
                            );
                            return types.t_unknown;
                        }
                        return operand;
                    },
                }
            },

            .list_lit => |items| {
                if (items.len == 0) {
                    // `[]` has no element type to infer, and `[unknown]` is
                    // compatible with any list, which is what an empty literal
                    // should be.
                    return try self.listOf(types.t_unknown);
                }
                var elem = try self.checkExpr(&items[0]);
                for (items[1..]) |*e| {
                    const other = try self.checkExpr(e);
                    if (!types.compatible(elem, other)) {
                        try self.errf(e.span, "list element has type {s}, expected {s}", .{
                            try self.typeName(other),
                            try self.typeName(elem),
                        });
                        elem = types.t_unknown;
                    }
                }
                return try self.listOf(elem);
            },

            .block => |stmts| {
                self.pushScope();
                defer self.popScope();
                // CORRECTED 2026-09-15. This used to return unit with the
                // comment "a block has no trailing expression in this
                // grammar", which was false when written: SPEC.md 6.10 makes
                // a block a primary expression, and codegen's `emitValueInto`
                // yields the last statement's expression as the block's
                // value. Typing every block as unit let `let arc r = { let arc
                // a = "x" \n a }` through `cell check` and into C that did not
                // compile. A block's type is its last statement's expression
                // type when that statement is an expression, else unit.
                if (stmts.len == 0) return types.t_unit;
                for (stmts[0 .. stmts.len - 1]) |*s| try self.checkStmt(s);
                const last = &stmts[stmts.len - 1];
                switch (last.kind) {
                    .expr => |*e| return try self.checkExpr(e),
                    else => {
                        try self.checkStmt(last);
                        return types.t_unit;
                    },
                }
            },

            .if_expr => |*i| {
                const cond = try self.checkExpr(i.cond);
                if (!cond.isUnknown() and cond.tag() != .boolean) {
                    try self.errf(i.cond.span, "if condition must be Bool, found {s}", .{
                        try self.typeName(cond),
                    });
                }
                // Both branches are blocks, and since 2026-09-15 a block
                // types as its tail expression, so an `if` with an `else`
                // types as its branches do, following `match`'s precedent
                // for arms: disagreement is an error here rather than a C
                // error downstream. Without an `else` the value is unit.
                const then_ty = try self.checkExpr(i.then_body);
                if (i.else_body) |e| {
                    const else_ty = try self.checkExpr(e);
                    if (!types.compatible(then_ty, else_ty)) {
                        try self.errf(e.span, "if branches have types {s} and {s}", .{
                            try self.typeName(then_ty),
                            try self.typeName(else_ty),
                        });
                        return types.t_unknown;
                    }
                    return then_ty;
                }
                return types.t_unit;
            },

            .match_expr => |*m| {
                const scrutinee = try self.checkExpr(m.scrutinee);
                var result: ?Type = null;
                for (m.arms) |arm| {
                    self.pushScope();
                    defer self.popScope();
                    switch (arm.pattern.kind) {
                        // Patterns already carry the signed value. Reject a lossy
                        // comparison before an IR constant can alias another arm.
                        .int => |n| if (scrutinee.integerBits() != null) {
                            try checkIntegerRange(self, arm.pattern.span, scrutinee, n);
                        } else try self.literalPattern(arm.pattern.span, "an integer", scrutinee, false),
                        .float => try self.literalPattern(arm.pattern.span, "a float", scrutinee, scrutinee == .float or scrutinee == .float32),
                        .bool => try self.literalPattern(arm.pattern.span, "a Bool", scrutinee, scrutinee == .boolean),
                        .string => try self.literalPattern(arm.pattern.span, "a String", scrutinee, scrutinee == .string),
                        .enum_variant => |variant| try self.checkEnumPattern(arm.pattern.span, variant, scrutinee),
                        .binding => |name| try self.declare(arm.pattern.span, name, .{
                            .ownership = .copy,
                            .mutable = false,
                            .ty = scrutinee,
                        }),
                        .wrap_pattern => |wp| {
                            const payload: ?Type = switch (wp.ctor) {
                                .some, .none => switch (scrutinee) {
                                    .optional => |inner| inner.*,
                                    .unknown => types.t_unknown,
                                    else => blk: {
                                        try self.errf(arm.pattern.span, "pattern '{s}' needs an optional scrutinee, found {s}", .{
                                            if (wp.ctor == .some) "Some" else "None",
                                            try self.typeName(scrutinee),
                                        });
                                        break :blk null;
                                    },
                                },
                                .ok, .err => switch (scrutinee) {
                                    .result => |r| if (wp.ctor == .ok) r.ok.* else r.err.*,
                                    .unknown => types.t_unknown,
                                    else => blk: {
                                        try self.errf(arm.pattern.span, "pattern '{s}' needs a Result scrutinee, found {s}", .{
                                            if (wp.ctor == .ok) "Ok" else "Err",
                                            try self.typeName(scrutinee),
                                        });
                                        break :blk null;
                                    },
                                },
                            };
                            // Owning String in Ok (2026-09-17): an owning
                            // payload is bound `owned` (moved out) or
                            // `shared` (borrowed); every other mode, and any
                            // mode where the payload is a scalar copy, is
                            // refused.
                            const known = payload != null and !payload.?.isUnknown();
                            // Sub-projects 2-4 (2026-09-17): an owning String
                            // payload in Ok, Err, or Some.
                            const owning = wp.ctor != .none and known and payload.?.tag() == .string;
                            var ownership: ast.Ownership = .copy;
                            var mode_ok = true;
                            if (wp.mode) |mode| {
                                if (wp.binding == null) {
                                    try self.errf(arm.pattern.span, "a wildcard binds nothing; remove '{s}'", .{@tagName(mode)});
                                    mode_ok = false;
                                } else if (known and !owning) {
                                    try self.errf(arm.pattern.span, "a scalar payload is copied; remove '{s}'", .{@tagName(mode)});
                                    mode_ok = false;
                                } else if (owning and mode != .owned and mode != .shared) {
                                    try self.errf(arm.pattern.span, "only 'owned' or 'shared' can bind an owning payload", .{});
                                    mode_ok = false;
                                } else if (owning) {
                                    ownership = mode;
                                }
                            } else if (owning) {
                                if (wp.binding) |name| {
                                    const ctor_name: []const u8 = switch (wp.ctor) {
                                        .ok => "Ok",
                                        .err => "Err",
                                        .some, .none => "Some",
                                    };
                                    try self.errf(arm.pattern.span, "'{s}({s})' on an owning payload must say 'owned' or 'shared'", .{ ctor_name, name });
                                    mode_ok = false;
                                }
                            }
                            if (wp.binding) |name| {
                                try self.declare(arm.pattern.span, name, .{
                                    .ownership = if (mode_ok) ownership else .copy,
                                    .mutable = false,
                                    .ty = payload orelse types.t_unknown,
                                });
                            }
                        },
                        .wildcard => {},
                    }
                    if (arm.guard) |g| {
                        // A guard on a BINDING pattern would have to reference
                        // a name the arm body declares, and the C backend
                        // declares that name inside the arm rather than before
                        // the if-chain, so the guard could not see it. Rejected
                        // explicitly rather than emitted wrongly.
                        const binds = arm.pattern.kind == .binding or
                            (arm.pattern.kind == .wrap_pattern and arm.pattern.kind.wrap_pattern.binding != null);
                        if (binds) {
                            try self.errf(
                                g.span,
                                "a guard on a binding pattern is not implemented yet",
                                .{},
                            );
                        }
                        const gt = try self.checkExpr(g);
                        if (!gt.isUnknown() and gt.tag() != .boolean) {
                            try self.errf(
                                g.span,
                                "a match guard must be Bool, found {s}",
                                .{try self.typeName(gt)},
                            );
                        }
                    }
                    const body = try self.checkExpr(arm.body);
                    if (result) |want| {
                        if (!types.compatible(want, body)) {
                            try self.errf(arm.span, "match arm has type {s}, expected {s}", .{
                                try self.typeName(body),
                                try self.typeName(want),
                            });
                            result = types.t_unknown;
                        }
                    } else {
                        result = body;
                    }
                }
                return result orelse types.t_unit;
            },

            .annotated => |a| {
                if (a.ownership == .exclusive) try self.refuseConstWrite(a.value);
                self.accept_frozen = true; // the whole prefixed value answers for it
                return try self.checkExprIn(a.value, expected);
            },

            .wrap => |w| {
                const want = expected orelse types.t_unknown;
                const inner: ?Type = switch (w.ctor) {
                    .some => if (want == .optional) want.optional.* else null,
                    .ok => if (want == .result) want.result.ok.* else null,
                    .err => if (want == .result) want.result.err.* else null,
                    .none => null,
                };
                const payload: Type = if (w.operand) |o| try self.checkExprIn(o, inner) else types.t_unknown;
                switch (w.ctor) {
                    .some => {
                        // An owning String is admitted (sub-project 4).
                        if (!isScalarPayload(payload) and payload.tag() != .string) {
                            try self.errf(expr.span, "optional/Result payloads other than scalar primitives are not implemented", .{});
                            return try self.optionalOf(types.t_unknown);
                        }
                        return try self.optionalOf(payload);
                    },
                    .none => return try self.optionalOf(types.t_unknown),
                    .ok => {
                        // An owning String is admitted in Ok only
                        // (2026-09-17); Some and Err stay scalar.
                        if (!isScalarPayload(payload) and payload.tag() != .string) {
                            try self.errf(expr.span, "optional/Result payloads other than scalar primitives are not implemented", .{});
                            return try self.resultOf(types.t_unknown, types.t_unknown);
                        }
                        return try self.resultOf(payload, types.t_unknown);
                    },
                    .err => {
                        // E is carried at its own width (cell_rt.h ABI 2), so
                        // it must be a scalar, a payload-free enum, or an
                        // owning String (sub-project 3, 2026-09-17).
                        if (!isScalarPayload(payload) and payload.tag() != .enum_type and payload.tag() != .string) {
                            try self.errf(expr.span, "optional/Result payloads other than scalar primitives are not implemented", .{});
                            return try self.resultOf(types.t_unknown, types.t_unknown);
                        }
                        return try self.resultOf(types.t_unknown, payload);
                    },
                }
            },
        }
    }

    fn checkCall(self: *Checker, span: ast.Span, c: *const CallExpr) CheckError!Type {
        if (self.templateCallee(c.callee)) |template| return self.checkTemplateCall(span, c, template);
        const callee = try self.checkExpr(c.callee);
        try self.refuseExclusiveRecipe(c);

        // Each argument is walked exactly once and its type kept. Recomputing
        // it later from the node would have to reimplement `checkExpr` without
        // its diagnostics, and every shape that reimplementation missed would
        // silently become `unknown`, which is compatible with any parameter.
        const arg_types = try self.arena().alloc(Type, c.args.len);
        for (c.args, 0..) |*a, i| {
            const target = if (callee == .func and i < callee.func.params.len) callee.func.params[i] else null;
            arg_types[i] = try self.checkExprIn(a, target);
        }

        if (callee.isUnknown()) return types.t_unknown;
        const f = switch (callee) {
            .func => |f| f,
            else => {
                try self.errf(c.callee.span, "cannot call a value of type {s}", .{
                    try self.typeName(callee),
                });
                return types.t_unknown;
            },
        };

        if (f.params.len != c.args.len) {
            try self.errf(span, "expected {d} arguments, found {d}", .{ f.params.len, c.args.len });
            return f.ret.*;
        }

        for (f.params, c.args, arg_types, 0..) |want, *arg, actual, i| {
            if (needsTypeError(want, actual, arg)) {
                try self.errf(arg.span, "argument {d} has type {s}, expected {s}", .{
                    i + 1,
                    try self.typeName(actual),
                    try self.typeName(want),
                });
            }
        }
        return f.ret.*;
    }

    fn checkBinary(self: *Checker, span: ast.Span, b: *const BinaryExpr) CheckError!Type {
        const op = b.op;
        const bitwise = op == .bit_and or op == .bit_or or op == .bit_xor;
        // A literal on the left can need the full width of its peer. Check
        // the other operand first only when the left is a pure literal.
        const peer = if (bitwise and b.left.integerLiteral() != null and b.right.integerLiteral() == null)
            try self.checkExpr(b.right)
        else
            null;
        const left = try self.checkExprIn(b.left, peer);
        // A literal shift count gets one diagnostic against the left width.
        const shift_count = (op == .shl or op == .shr) and left.integerBits() != null and b.right.integerLiteral() != null;
        const right = peer orelse if (shift_count) types.t_int else try self.checkExprIn(b.right, if (bitwise) left else null);

        const yields_bool = switch (op) {
            .eq, .ne, .lt, .le, .gt, .ge, .and_op, .or_op => true,
            .add, .sub, .mul, .div, .rem, .bit_and, .bit_or, .bit_xor, .shl, .shr => false,
        };
        if (left.isUnknown() or right.isUnknown()) {
            return if (yields_bool) types.t_bool else types.t_unknown;
        }

        switch (op) {
            .and_op, .or_op => {
                if (left.tag() != .boolean or right.tag() != .boolean) {
                    try self.errf(
                        span,
                        "operator '{s}' requires Bool operands, found {s} and {s}",
                        .{ opText(op), try self.typeName(left), try self.typeName(right) },
                    );
                }
                return types.t_bool;
            },
            .eq, .ne => {
                if (!types.compatible(left, right)) try self.opMismatch(span, op, left, right);
                return types.t_bool;
            },
            .lt, .le, .gt, .ge => {
                if (!types.compatible(left, right)) {
                    try self.opMismatch(span, op, left, right);
                } else if (!left.isNumeric()) {
                    try self.errf(
                        span,
                        "operator '{s}' requires numeric operands, found {s} and {s}",
                        .{ opText(op), try self.typeName(left), try self.typeName(right) },
                    );
                }
                return types.t_bool;
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                if (left.integerBits() == null or right.integerBits() == null) {
                    try self.errf(span, "operator '{s}' requires integer operands, found {s} and {s}", .{ opText(op), try self.typeName(left), try self.typeName(right) });
                    return types.t_unknown;
                }
                if (op == .shl or op == .shr) {
                    const width = left.integerBits().?;
                    if (b.right.integerLiteral()) |count| {
                        if (count < 0 or count >= width) try self.errf(b.right.span, "shift count must be in 0..{d}, found {d}", .{ width - 1, count });
                    }
                } else if (!types.compatible(left, right)) {
                    try self.opMismatch(span, op, left, right);
                    return types.t_unknown;
                }
                return left;
            },
            .add, .sub, .mul, .div, .rem => {
                if (!types.compatible(left, right)) {
                    try self.opMismatch(span, op, left, right);
                    return types.t_unknown;
                }
                if (!left.isNumeric()) {
                    try self.errf(
                        span,
                        "operator '{s}' requires numeric operands, found {s} and {s}",
                        .{ opText(op), try self.typeName(left), try self.typeName(right) },
                    );
                    return types.t_unknown;
                }
                if (op == .rem and left.integerBits() == null) {
                    try self.errf(span, "operator '%' requires integer operands, found {s} and {s}", .{ try self.typeName(left), try self.typeName(right) });
                    return types.t_unknown;
                }
                if ((op == .div or op == .rem) and left.integerBits() != null and isZeroLiteral(b.right)) {
                    try self.errf(b.right.span, "integer division by zero", .{});
                }
                return left;
            },
        }
    }

    fn opMismatch(
        self: *Checker,
        span: ast.Span,
        op: ast.BinaryOp,
        left: Type,
        right: Type,
    ) CheckError!void {
        try self.errf(span, "operator '{s}' cannot be applied to {s} and {s}", .{
            opText(op),
            try self.typeName(left),
            try self.typeName(right),
        });
    }

    pub fn enumContext(self: *Checker, name: []const u8) ?*Checker {
        if (self.foreign.get(name)) |context| if (context.enums.contains(name)) return context;
        if (self.enums.contains(name)) return self;
        for (self.import_contexts.items) |context| if (context.enumContext(name)) |found| return found;
        return null;
    }

    fn literalPattern(self: *Checker, span: ast.Span, what: []const u8, scrutinee: Type, fits: bool) CheckError!void {
        if (fits or scrutinee.isUnknown()) return;
        try self.errf(span, "{s} pattern cannot match a value of type {s}", .{ what, try self.typeName(scrutinee) });
    }

    fn checkEnumPattern(self: *Checker, span: ast.Span, pattern: @FieldType(ast.Pattern.Kind, "enum_variant"), scrutinee: Type) CheckError!void {
        const pattern_type = if (pattern.enum_name) |name|
            try self.resolveType(&.{ .name = name }, span)
        else
            scrutinee;
        if (pattern_type.isUnknown()) return;
        const identity = switch (pattern_type) {
            .enum_type => |name| name,
            else => {
                try self.errf(span, "enum variant pattern needs an enum type, found {s}", .{try self.typeName(pattern_type)});
                return;
            },
        };
        if (!scrutinee.isUnknown() and !types.compatible(pattern_type, scrutinee)) {
            try self.errf(span, "enum pattern type mismatch: expected {s}, found {s}", .{ try self.typeName(scrutinee), identity });
        }
        const context = self.enumContext(identity) orelse {
            try self.errf(span, "unknown enum type '{s}'", .{identity});
            return;
        };
        const definition = context.enums.get(identity).?;
        for (definition.variants) |variant| if (std.mem.eql(u8, variant, pattern.variant)) return;
        try self.errf(span, "enum '{s}' has no variant '{s}'", .{ identity, pattern.variant });
    }

    pub fn structContext(self: *Checker, name: []const u8) ?*Checker {
        if (self.foreign.get(name)) |context| if (context.structs.contains(name)) return context;
        if (self.structs.contains(name)) return self;
        for (self.import_contexts.items) |context| if (context.structContext(name)) |found| return found;
        return null;
    }

    fn checkField(self: *Checker, span: ast.Span, f: *const FieldExpr) CheckError!Type {
        if (f.base.kind == .ident) {
            const qualifier = f.base.kind.ident;
            if (self.lookup(qualifier) == null) {
                if (self.importIndex(qualifier)) |index| {
                    const item = self.importedItem(qualifier, f.name) orelse {
                        try self.errf(span, "module '{s}' has no item '{s}'", .{ qualifier, f.name });
                        return types.t_unknown;
                    };
                    if (!itemPublic(item)) {
                        try self.errf(span, "item '{s}.{s}' is private", .{ qualifier, f.name });
                        return types.t_unknown;
                    }
                    const context = self.import_contexts.items[index];
                    return switch (item.kind) {
                        .fn_def => |*def| blk: {
                            if (generic.isTemplate(def)) {
                                try self.errf(span, "'{s}.{s}' has 'comptime' parameters, so it can only be called", .{ qualifier, f.name });
                            }
                            break :blk if (context.lookup(def.name)) |sym| sym.ty else types.t_unknown;
                        },
                        .enum_def, .struct_def => blk: {
                            try self.errf(span, "type '{s}.{s}' cannot be used as a value", .{ qualifier, f.name });
                            break :blk types.t_unknown;
                        },
                        .const_def => |def| context.constType(def.name),
                        .use_decl => types.t_unknown,
                    };
                }
            }
        }
        // A module-qualified enum is a two-field expression, not a value field.
        if (f.base.kind == .field and f.base.kind.field.base.kind == .ident) {
            const head = f.base.kind.field;
            const qualifier = head.base.kind.ident;
            if (self.lookup(qualifier) == null and self.importIndex(qualifier) != null) {
                if (self.importedItem(qualifier, head.name)) |item| {
                    if (item.kind == .enum_def and itemPublic(item)) {
                        const context = self.import_contexts.items[self.importIndex(qualifier).?];
                        const identity = try context.nominalName(item.kind.enum_def.name);
                        for (item.kind.enum_def.variants) |variant| if (std.mem.eql(u8, variant, f.name)) return .{ .enum_type = identity };
                        try self.errf(span, "enum '{s}' has no variant '{s}'", .{ identity, f.name });
                        return .{ .enum_type = identity };
                    }
                }
            }
        }
        // `Color.Red` is a field expression whose base names an enum rather
        // than a value, so enum access is resolved before the base is checked
        // as an expression. A local binding of the same name wins, which is why
        // the scope lookup is tried first.
        if (ast.rootName(f.base)) |base_name| {
            if (self.lookup(base_name) == null) {
                if (self.enums.get(base_name)) |e| {
                    for (e.variants) |v| {
                        if (std.mem.eql(u8, v, f.name)) return .{ .enum_type = try self.nominalName(e.name) };
                    }
                    try self.errf(span, "enum '{s}' has no variant '{s}'", .{ e.name, f.name });
                    return .{ .enum_type = try self.nominalName(e.name) };
                }
            }
        }

        self.accept_frozen = true; // reading a field makes no owner
        const base = try self.checkExpr(f.base);
        if (base.isUnknown()) return types.t_unknown;
        const struct_name = switch (base) {
            .struct_type => |n| n,
            else => {
                try self.errf(span, "type {s} has no field '{s}'", .{
                    try self.typeName(base),
                    f.name,
                });
                return types.t_unknown;
            },
        };
        const context = self.structContext(struct_name) orelse return types.t_unknown;
        const def = context.structs.get(struct_name).?;
        for (def.fields) |field| {
            if (std.mem.eql(u8, field.name, f.name)) return try context.resolveTypeQuiet(&field.ty);
        }
        try self.errf(span, "struct '{s}' has no field '{s}'", .{ struct_name, f.name });
        return types.t_unknown;
    }

    /// `a[i]` in expression position. `String` and `[Byte]` type as `Byte?`
    /// (the runtime helpers return `cell_opt_byte_t`: absent on OOB, never a
    /// panic). The index is `Int`; other integer widths are refused rather
    /// than truncated. Anything else names the base type and stays unknown.
    fn checkIndex(self: *Checker, span: ast.Span, ix: *const IndexExpr) CheckError!Type {
        self.accept_frozen = true;
        const base = try self.checkExpr(ix.base);
        const index = try self.checkExpr(ix.index);
        if (self.comptime_depth == 0 and self.isRecipe(ix.base) and !self.isSettled(ix.index)) {
            try self.errf(ix.index.span, "a run-time index cannot read a compile-time value; make a run-time one with 'meta.instantiate'", .{});
            return types.t_unknown;
        }
        if (!index.isUnknown() and index.tag() != .int) {
            try self.errf(ix.index.span, "index must be Int, found {s}", .{
                try self.typeName(index),
            });
        }
        if (base.isUnknown()) return try self.optionalOf(types.t_byte);
        // `String` yields a Byte. A list yields its element for the scalar
        // elements the C runtime has a bounds-checked reader for
        // (2026-09-17). `[String][i]` and other owning elements stay
        // refused: what the result owns is an open design question.
        const element: ?Type = switch (base) {
            .string => types.t_byte,
            .list => |elem| switch (elem.tag()) {
                .byte, .int, .int32, .float, .boolean => elem.*,
                else => null,
            },
            else => null,
        };
        if (element == null) {
            try self.errf(span, "cannot index a value of type {s}", .{
                try self.typeName(base),
            });
            return types.t_unknown;
        }
        return try self.optionalOf(element.?);
    }

    fn checkStructLit(self: *Checker, span: ast.Span, sl: *const StructLitExpr) CheckError!Type {
        if (std.mem.indexOfScalar(u8, sl.name, '.') == null and sl.name[0] != ast.foreign_mark and !self.structs.contains(sl.name)) {
            for (sl.fields) |*fi| _ = try self.checkExpr(&fi.value);
            try self.errf(span, "unknown struct type '{s}'", .{sl.name});
            return types.t_unknown;
        }
        const resolved = try self.resolveType(&.{ .name = sl.name }, span);
        const identity = switch (resolved) {
            .struct_type => |name| name,
            else => {
                for (sl.fields) |*fi| _ = try self.checkExpr(&fi.value);
                return types.t_unknown;
            },
        };
        const context = self.structContext(identity) orelse {
            for (sl.fields) |*fi| _ = try self.checkExpr(&fi.value);
            return types.t_unknown;
        };
        const def = context.structs.get(identity) orelse {
            for (sl.fields) |*fi| _ = try self.checkExpr(&fi.value);
            try self.errf(span, "unknown struct type '{s}'", .{sl.name});
            return types.t_unknown;
        };

        for (sl.fields, 0..) |*fi, i| {
            // The backends disagree on which of two values wins.
            for (sl.fields[0..i]) |earlier| {
                if (!std.mem.eql(u8, earlier.name, fi.name)) continue;
                try self.errf(fi.span, "field '{s}' is set twice", .{fi.name});
                break;
            }
            var found = false;
            for (def.fields) |field| {
                if (!std.mem.eql(u8, field.name, fi.name)) continue;
                found = true;
                const want = try context.resolveTypeQuiet(&field.ty);
                const actual = try self.checkExprIn(&fi.value, want);
                if (needsTypeError(want, actual, &fi.value)) {
                    try self.errf(fi.span, "field '{s}' has type {s}, expected {s}", .{
                        fi.name,
                        try self.typeName(actual),
                        try self.typeName(want),
                    });
                }
                break;
            }
            if (!found) {
                _ = try self.checkExpr(&fi.value);
                try self.errf(fi.span, "struct '{s}' has no field '{s}'", .{ sl.name, fi.name });
            }
        }
        return .{ .struct_type = identity };
    }

    fn listOf(self: *Checker, elem: Type) CheckError!Type {
        const p = try self.arena().create(Type);
        p.* = elem;
        return .{ .list = p };
    }

    fn optionalOf(self: *Checker, inner: Type) CheckError!Type {
        const p = try self.arena().create(Type);
        p.* = inner;
        return .{ .optional = p };
    }

    fn resultOf(self: *Checker, ok: Type, err: Type) CheckError!Type {
        const o = try self.arena().create(Type);
        o.* = ok;
        const e = try self.arena().create(Type);
        e.* = err;
        return .{ .result = .{ .ok = o, .err = e } };
    }

    /// The payloads this slice admits (spec B.2): the scalar primitives.
    fn isScalarPayload(t: Type) bool {
        return switch (t) {
            .unknown, .int, .int8, .int16, .int32, .uint, .uint8, .uint16, .uint32, .float, .float32, .boolean, .byte => true,
            else => false,
        };
    }

    // -- scopes -------------------------------------------------------------

    fn pushScope(self: *Checker) void {
        self.depth += 1;
    }

    fn popScope(self: *Checker) void {
        while (self.scopes.items.len > 0 and
            self.scopes.items[self.scopes.items.len - 1].depth >= self.depth)
        {
            _ = self.scopes.pop();
        }
        self.depth -= 1;
    }

    fn lookup(self: *const Checker, name: []const u8) ?Symbol {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.scopes.items[i];
            if (std.mem.eql(u8, e.name, name)) return e.sym;
        }
        return null;
    }

    /// Bind a name in the current scope.
    ///
    /// The same name at the same depth is a duplicate declaration and an error.
    /// The same name at a shallower depth is shadowing, which is allowed with a
    /// warning: Cell's `let` follows Rust, where an inner binding may shadow an
    /// outer one, and rejecting that would break an inner block whenever an
    /// unrelated outer name is introduced. The warning keeps it visible without
    /// failing the build, and keeping the two cases apart is what lets
    /// "duplicate declaration" stay a real error.
    fn declare(self: *Checker, span: ast.Span, name: []const u8, sym: Symbol) CheckError!void {
        var shadows = false;
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.scopes.items[i];
            if (!std.mem.eql(u8, e.name, name)) continue;
            if (e.depth == self.depth) {
                try self.duplicate(span, name);
                return;
            }
            shadows = true;
            break;
        }
        if (shadows) {
            const msg = try std.fmt.allocPrint(
                self.arena(),
                "'{s}' shadows an outer binding",
                .{name},
            );
            try self.diagnostics.warning(self.allocator, span, msg);
        }
        try self.scopes.append(self.allocator, .{ .name = name, .depth = self.depth, .sym = sym });
    }

    fn duplicate(self: *Checker, span: ast.Span, name: []const u8) CheckError!void {
        try self.errf(span, "duplicate declaration of '{s}'", .{name});
    }

    // -- types --------------------------------------------------------------

    /// `()` is a return type, not a value. A parameter, field, or `let` of
    /// unit has no runtime representation, and C `void` is not a valid type
    /// for any of those positions.
    fn refuseUnitValue(self: *Checker, span: ast.Span, ty: Type) CheckError!void {
        if (ty.tag() == .unit) {
            try self.errf(span, "() is not a first-class value; only a function return type may be ()", .{});
        }
    }

    /// Lower a syntactic type to a semantic one. A name is a type iff it is a
    /// primitive, a declared struct, a declared enum, or a constructed type
    /// already implemented (`T?`, `Result<T, E>`, `[T]`). Unit is not a name;
    /// it is `()`. Anything else is refused at `span` and becomes `unknown`,
    /// so later uses of the value do not cascade a second diagnostic.
    fn resolveType(self: *Checker, te: *const ast.TypeExpr, span: ast.Span) CheckError!Type {
        return self.resolveTypeInner(te, span, true);
    }

    /// Same lowering as `resolveType`, without a diagnostic. Field types are
    /// already walked in `collectItems`; a use of the field only needs the
    /// semantic type.
    pub fn resolveTypeQuiet(self: *Checker, te: *const ast.TypeExpr) CheckError!Type {
        return self.resolveTypeInner(te, ast.Span.none, false);
    }

    fn resolveTypeInner(
        self: *Checker,
        te: *const ast.TypeExpr,
        span: ast.Span,
        report: bool,
    ) CheckError!Type {
        return switch (te.*) {
            .name => |n| blk: {
                if (types.fromPrimitiveName(n)) |p| break :blk p;
                if (n[0] == ast.foreign_mark) {
                    const context = self.foreign.get(n[1..]) orelse break :blk types.t_unknown;
                    break :blk if (context.structs.contains(n[1..])) .{ .struct_type = n[1..] } else .{ .enum_type = n[1..] };
                }
                if (try self.importedType(n, span, report)) |ty| break :blk ty;
                if (self.structs.get(n)) |def| break :blk Type{ .struct_type = try self.nominalName(def.name) };
                if (self.enums.get(n)) |def| break :blk Type{ .enum_type = try self.nominalName(def.name) };
                if (report) try self.errf(span, "unknown type '{s}'", .{n});
                break :blk types.t_unknown;
            },
            .optional => |inner| blk: {
                const p = try self.arena().create(Type);
                p.* = try self.resolveTypeInner(inner, span, report);
                break :blk Type{ .optional = p };
            },
            .list => |inner| blk: {
                const p = try self.arena().create(Type);
                p.* = try self.resolveTypeInner(inner, span, report);
                break :blk Type{ .list = p };
            },
            .result => |r| blk: {
                const ok = try self.arena().create(Type);
                ok.* = try self.resolveTypeInner(r.ok, span, report);
                const e = try self.arena().create(Type);
                e.* = try self.resolveTypeInner(r.err, span, report);
                break :blk Type{ .result = .{ .ok = ok, .err = e } };
            },
            // Ownership is orthogonal to the type: `shared T` is a T.
            .ref => |r| try self.resolveTypeInner(r.inner, span, report),
            .unit => types.t_unit,
        };
    }

    fn typeName(self: *Checker, ty: Type) CheckError![]const u8 {
        return try types.name(self.arena(), ty);
    }

    /// The innermost enclosing loop labelled `name`, as an index into
    /// `loop_labels`, or null when no enclosing loop carries it.
    fn loopLabelIndex(self: *const Checker, name: []const u8) ?usize {
        var i = self.loop_labels.items.len;
        while (i > 0) {
            i -= 1;
            const l = self.loop_labels.items[i].name orelse continue;
            if (std.mem.eql(u8, l, name)) return i;
        }
        return null;
    }

    fn errf(
        self: *Checker,
        span: ast.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) CheckError!void {
        const msg = try std.fmt.allocPrint(self.arena(), fmt, args);
        try self.diagnostics.err(self.allocator, span, msg);
    }

    fn isZeroLiteral(e: *const ast.Expr) bool {
        return switch (e.kind) {
            .int => |value| value == 0,
            .annotated => |a| isZeroLiteral(a.value),
            .unary => |u| u.op == .neg and isZeroLiteral(u.operand),
            else => false,
        };
    }

    fn opText(op: ast.BinaryOp) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .rem => "%",
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .and_op => "&&",
            .or_op => "||",
            .bit_and => "&",
            .bit_or => "|",
            .bit_xor => "^",
            .shl => "<<",
            .shr => ">>",
        };
    }
};

/// Integer literals already have their checked destination type here.
/// A float literal may still adopt the width of a compatible float slot.
fn needsTypeError(expected: Type, actual: Type, value: *const ast.Expr) bool {
    if (types.compatible(expected, actual)) return false;
    var target = expected;
    var e = value;
    while (true) switch (e.kind) {
        inline .annotated, .comptime_expr => |a| e = a.value,
        .wrap => |w| {
            target = switch (w.ctor) {
                .some => if (target == .optional) target.optional.* else return true,
                .ok => if (target == .result) target.result.ok.* else return true,
                .err => if (target == .result) target.result.err.* else return true,
                .none => return true,
            };
            e = w.operand orelse return true;
        },
        else => break,
    };
    if (target != .float and target != .float32) return true;
    while (true) switch (e.kind) {
        inline .annotated, .comptime_expr => |a| e = a.value,
        .unary => |u| if (u.op == .neg) {
            e = u.operand;
        } else return true,
        else => return e.kind != .float,
    };
}

fn checkIntegerRange(self: *Checker, span: ast.Span, target: Type, n: ast.IntegerLiteral) CheckError!void {
    if (!target.fitsInteger(n)) {
        try self.errf(span, "integer literal {d} does not fit {s}", .{ n, try self.typeName(target) });
    }
}

fn isIndexExpr(e: *const ast.Expr) bool {
    var cur = e;
    while (cur.kind == .annotated) cur = cur.kind.annotated.value;
    return cur.kind == .index;
}

pub const TypeError = error{TypeError};
pub const CheckError = error{OutOfMemory};

// -- tests ------------------------------------------------------------------

const lexer = @import("lexer.zig");
const parser = @import("parser.zig");

/// Lex, parse, and check one source buffer.
///
/// The AST arena is separate from the checker's, and the checker itself runs on
/// `std.testing.allocator` so its own allocations are leak-checked. The parser
/// allocates nodes it never frees, which is the module's own lifetime story,
/// so those go to the arena instead of the leak detector.
const TestModule = struct {
    arena_state: std.heap.ArenaAllocator,
    checker: Checker,

    fn init() TestModule {
        return .{
            .arena_state = .init(std.testing.allocator),
            .checker = Checker.init(std.testing.allocator),
        };
    }

    fn deinit(self: *TestModule) void {
        self.checker.deinit();
        self.arena_state.deinit();
    }

    fn check(self: *TestModule, source: []const u8) !void {
        const alloc = self.arena_state.allocator();
        var lex = lexer.Lexer.init(source, "t.cell");
        const tokens = try lex.tokenizeAll(alloc);
        var p = parser.Parser.init(alloc, tokens.items, "t.cell");
        var module = try p.parseModule();
        self.checker.diagnostics.source = source;
        try self.checker.checkModule(&module);
    }

    fn dump(self: *const TestModule) void {
        for (self.checker.diagnostics.list.items) |d| {
            std.debug.print("  {d}:{d}: {s}: {s}\n", .{
                d.span.line,
                d.span.column,
                d.level.text(),
                d.message,
            });
        }
    }

    fn expectDiag(
        self: *const TestModule,
        index: usize,
        level: diag.Level,
        line: u32,
        column: u32,
        message: []const u8,
    ) !void {
        const list = self.checker.diagnostics.list.items;
        if (index >= list.len) {
            std.debug.print("wanted diagnostic {d}, got {d}:\n", .{ index, list.len });
            self.dump();
            return error.TestExpectedDiagnostic;
        }
        const d = list[index];
        std.testing.expectEqualStrings(message, d.message) catch |e| {
            self.dump();
            return e;
        };
        try std.testing.expectEqual(level, d.level);
        try std.testing.expectEqual(line, d.span.line);
        try std.testing.expectEqual(column, d.span.column);
    }

    fn expectCount(self: *const TestModule, n: usize) !void {
        const list = self.checker.diagnostics.list.items;
        if (list.len != n) {
            std.debug.print("wanted {d} diagnostics, got {d}:\n", .{ n, list.len });
            self.dump();
            return error.TestUnexpectedDiagnosticCount;
        }
    }

    fn expectClean(self: *const TestModule) !void {
        try self.expectCount(0);
    }
};

fn expectOnlyMessage(source: []const u8, message: []const u8) !void {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(source);
    try t.expectCount(1);
    const d = t.checker.diagnostics.list.items[0];
    std.testing.expectEqualStrings(message, d.message) catch |e| {
        t.dump();
        return e;
    };
}

const owning_prelude =
    \\pub fn take(owned s: String);
    \\pub fn read() -> Result<String, Int32>;
    \\
;

test "an owning String payload is built by Ok and bound with owned or shared" {
    // Owning String in Ok (2026-09-17).
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(owning_prelude ++
        \\pub fn mk(owned s: String) -> Result<String, Int32> {
        \\    let r: Result<String, Int32> = Ok(s)
        \\    return r
        \\}
        \\pub fn a(owned r: Result<String, Int32>) -> Int {
        \\    return match r { Ok(owned s) => 1, Err(e) => 2 }
        \\}
        \\pub fn b(owned r: Result<String, Int32>) -> Int {
        \\    return match r { Ok(shared s) => 1, Err(_) => 2 }
        \\}
        \\pub fn c(owned r: Result<String, Int32>) -> Int {
        \\    return match r { Ok(_) => 1, Err(_) => 2 }
        \\}
    );
    try t.expectClean();
}

test "an owning payload binding must say owned or shared" {
    try expectOnlyMessage(owning_prelude ++
        \\pub fn f(owned r: Result<String, Int32>) -> Int {
        \\    return match r { Ok(s) => 1, Err(_) => 2 }
        \\}
    , "'Ok(s)' on an owning payload must say 'owned' or 'shared'");
    for ([_][]const u8{ "exclusive", "arc", "copy" }) |mode| {
        var buf: [256]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "pub fn f(owned r: Result<String, Int32>) -> Int {{\n    return match r {{ Ok({s} s) => 1, Err(_) => 2 }}\n}}\n", .{mode});
        try expectOnlyMessage(src, "only 'owned' or 'shared' can bind an owning payload");
    }
}

test "an owning String error is built by Err and bound with owned or shared" {
    // Owning String in Err (sub-project 3, 2026-09-17).
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn mk(owned s: String) -> Result<Int, String> {
        \\    return Err(s)
        \\}
        \\pub fn a(owned r: Result<Int, String>) -> Int {
        \\    return match r { Ok(v) => v, Err(owned e) => 1 }
        \\}
        \\pub fn b(owned r: Result<Int, String>) -> Int {
        \\    return match r { Ok(_) => 0, Err(shared e) => 2 }
        \\}
        \\pub fn c(owned r: Result<String, String>) -> Int {
        \\    return match r { Ok(owned x) => 1, Err(shared e) => 2 }
        \\}
    );
    try t.expectClean();
    try expectOnlyMessage(
        \\pub fn f(owned r: Result<Int, String>) -> Int {
        \\    return match r { Ok(v) => v, Err(e) => 2 }
        \\}
    , "'Err(e)' on an owning payload must say 'owned' or 'shared'");
    try expectOnlyMessage(
        \\pub fn f(owned r: Result<String, String>) -> Int {
        \\    return match r { Ok(x) => 1, Err(owned e) => 2 }
        \\}
    , "'Ok(x)' on an owning payload must say 'owned' or 'shared'");
}

test "an owning String? is built by Some and bound with owned or shared" {
    // Sub-project 4 (2026-09-17).
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn mk(owned s: String) -> String? {
        \\    return Some(s)
        \\}
        \\pub fn a(owned o: String?) -> Int {
        \\    return match o { Some(owned x) => 1, None => 0 }
        \\}
        \\pub fn b(owned o: String?) -> Int {
        \\    return match o { Some(shared x) => 1, None => 0 }
        \\}
        \\pub fn c(owned o: String?) -> Int {
        \\    return match o { Some(_) => 1, None => 0 }
        \\}
    );
    try t.expectClean();
    try expectOnlyMessage(
        \\pub fn f(owned o: String?) -> Int {
        \\    return match o { Some(s) => 1, None => 0 }
        \\}
    , "'Some(s)' on an owning payload must say 'owned' or 'shared'");
}

test "a mode is refused where it means nothing" {
    try expectOnlyMessage(
        \\pub fn f(copy r: Result<Int, Int32>) -> Int {
        \\    return match r { Ok(owned v) => v, Err(_) => 2 }
        \\}
    , "a scalar payload is copied; remove 'owned'");
    try expectOnlyMessage(
        \\pub fn f(copy o: Int?) -> Int {
        \\    return match o { Some(owned v) => v, None => 2 }
        \\}
    , "a scalar payload is copied; remove 'owned'");
    try expectOnlyMessage(
        \\pub fn f(copy r: Result<Int, Int32>) -> Int {
        \\    return match r { Ok(v) => v, Err(shared e) => 2 }
        \\}
    , "a scalar payload is copied; remove 'shared'");
    try expectOnlyMessage(owning_prelude ++
        \\pub fn f(owned r: Result<String, Int32>) -> Int {
        \\    return match r { Ok(owned _) => 1, Err(_) => 2 }
        \\}
    , "a wildcard binds nothing; remove 'owned'");
}

test "Some carries its operand's type and None needs a declared slot" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() -> Int? {
        \\    let a: Int? = Some(1)
        \\    let b: Int? = None
        \\    let c = None
        \\    return a
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 4, 13, "'None' needs a declared optional type here");
}

test "Ok and Err are checked against the declared Result" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub enum IoError { Missing, Denied }
        \\pub fn f() -> Result<Int, IoError> {
        \\    let r: Result<Int, IoError> = Ok(1)
        \\    let e: Result<Int, IoError> = Err(IoError.Denied)
        \\    let bad: Result<Int, Int32> = Err("x")
        \\    let untyped = Ok(1)
        \\    return r
        \\}
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 5, 35, "cannot initialize a binding of type Result<Int, Int32> with a value of type Result<<unknown>, String>");
    try t.expectDiag(1, .err, 6, 19, "'Ok' needs a declared Result type here");
}

test "scalar payloads only" {
    // `Some` of a String is admitted since sub-project 4 (2026-09-17); a
    // struct payload is still refused.
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct P { copy a: Int }
        \\pub fn f(copy p: P) -> P? {
        \\    return Some(p)
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 12, "optional/Result payloads other than scalar primitives are not implemented");
}

test "wrap patterns bind the payload and need the matching scrutinee" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(copy o: Int?, copy r: Result<Int, Int32>, copy n: Int) -> Int {
        \\    let a = match o { Some(x) => x, None => 0 }
        \\    let b = match r { Ok(v) => v, Err(code) => 0 }
        \\    let c = match n { Some(x) => x, _ => 0 }
        \\    return a + b + c
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 4, 23, "pattern 'Some' needs an optional scrutinee, found Int");
}

test "an unresolved name is reported at its own span" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn main() {
        \\    print(1)
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 5, "unknown identifier 'print'");
    try std.testing.expect(t.checker.diagnostics.hasErrors());
}

test "calling a non-function reports the callee's type at the callee's span" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn main() {
        \\    let copy x = 1
        \\    x(2)
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 5, "cannot call a value of type Int");
}

test "a call with the wrong number of arguments reports both counts" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn add(copy a: Int, copy b: Int) -> Int {
        \\    return a + b
        \\}
        \\pub fn main() -> Int {
        \\    return add(1)
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 5, 12, "expected 2 arguments, found 1");
}

test "an argument of the wrong type is reported by position at the argument" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn takes(copy a: Int, copy b: Int) -> Int {
        \\    return a
        \\}
        \\pub fn main() -> Int {
        \\    return takes(1, true)
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 5, 21, "argument 2 has type Bool, expected Int");
}

test "a returned value that does not match the declared return type is reported" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() -> Int {
        \\    return true
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 12, "return type mismatch: expected Int, found Bool");
}

test "a bare return in a function that declares a return type is reported" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() -> Int {
        \\    return
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 5, "return type mismatch: expected Int, found ()");
}

test "a non-unit function whose body never returns is reported at the function" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() -> Int {
        \\    let copy x = 1
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 1, 1, "missing return in function 'f' declared to return Int");
}

test "an if whose two branches both return counts as returning" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared c: Bool) -> Int {
        \\    if (c) { return 1 } else { return 2 }
        \\}
    );
    try t.expectClean();
}

test "a bodyless declaration needs no return" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared s: String) -> Int;
    );
    try t.expectClean();
}

test "a non-Bool if condition is reported at the condition" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    if 1 { }
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 8, "if condition must be Bool, found Int");
}

test "a binary operator over incompatible operands names both types" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() -> Bool {
        \\    return 1 == true
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 12, "operator '==' cannot be applied to Int and Bool");
}

test "arithmetic over non-numeric operands of the same type is still rejected" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared a: String, shared b: String) -> String {
        \\    return a + b
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 12, "operator '+' requires numeric operands, found String and String");
}

test "a logical operator over non-Bool operands is rejected" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared a: Int, shared b: Int) -> Bool {
        \\    return a && b
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 12, "operator '&&' requires Bool operands, found Int and Int");
}

test "unary ! wants a Bool and unary - wants a number" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared n: Int, shared s: String) {
        \\    let copy a = !n
        \\    let copy b = -s
        \\}
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 2, 18, "operator '!' requires a Bool operand, found Int");
    try t.expectDiag(1, .err, 3, 18, "operator '-' requires a numeric operand, found String");
}

test "an assignment whose value does not match the target is reported" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let mut copy x: Int = 1
        \\    x = true
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 9, "cannot assign a value of type Bool to a target of type Int");
}

test "assignment of a matching type is typecheck-clean on an immutable binding" {
    // R14 lives in borrowck; a same-type write to `let` is not a type error.
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let copy x: Int = 1
        \\    x = 2
        \\}
    );
    try t.expectCount(0);
}

test "a type mismatch on assignment is reported even when the binding is immutable" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let copy x: Int = 1
        \\    x = true
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 9, "cannot assign a value of type Bool to a target of type Int");
}

test "an initializer that does not match its annotation is reported" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let copy x: Int = true
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 23, "cannot initialize a binding of type Int with a value of type Bool");
}

test "reading a field a struct does not have is reported" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct Point {
        \\    copy x: Int
        \\}
        \\pub fn f(shared p: Point) -> Int {
        \\    return p.y
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 5, 12, "struct 'Point' has no field 'y'");
}

test "String and [Byte] index as Byte?" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared s: String, shared xs: [Byte], copy i: Int) -> Byte? {
        \\    let copy a: Byte? = s[i]
        \\    let copy b: Byte? = xs[0]
        \\    return a
        \\}
    );
    try t.expectClean();
}

test "indexing a list of scalars yields the element's optional" {
    // 2026-09-17: [Int], [Int32], [Float] and [Bool] join [Byte].
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared xs: [Int]) -> Int? {
        \\    return xs[0]
        \\}
        \\pub fn g(shared xs: [Float]) -> Float? {
        \\    return xs[1]
        \\}
        \\pub fn h(shared xs: [Bool]) -> Bool? {
        \\    return xs[2]
        \\}
        \\pub fn k(shared xs: [Int32]) -> Int32? {
        \\    return xs[3]
        \\}
    );
    try t.expectClean();
}

test "indexing [String] names the base type" {
    // What an indexed owning element would own is an open design question.
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared xs: [String]) -> Byte? {
        \\    return xs[0]
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 12, "cannot index a value of type [String]");
}

test "indexing a struct names the base type" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct Point { copy x: Int }
        \\pub fn f(shared p: Point) -> Byte? {
        \\    return p[0]
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 12, "cannot index a value of type Point");
}

test "an index that is not Int is refused rather than truncated" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(shared s: String, copy i: UInt32) -> Byte? {
        \\    return s[i]
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 14, "index must be Int, found UInt32");
}

test "indexed assignment is not implemented" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(exclusive xs: [Byte], copy i: Int, copy v: Byte) {
        \\    xs[i] = v
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 5, "indexed assignment is not implemented");
}

test "a struct literal checks each field's name and type" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct Point {
        \\    copy x: Int
        \\}
        \\pub fn f() {
        \\    let owned p = Point { x: true, z: 1 }
        \\}
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 5, 27, "field 'x' has type Bool, expected Int");
    try t.expectDiag(1, .err, 5, 36, "struct 'Point' has no field 'z'");
}

test "an empty list literal initializes a typed list field" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct Buffer {
        \\    owned data: [Byte]
        \\    copy len: Int
        \\}
        \\pub fn f() {
        \\    let owned b = Buffer { data: [], len: 0 }
        \\}
    );
    try t.expectClean();
}

test "a list literal whose elements disagree is reported at the odd element" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let owned xs = [1, 2, true]
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 27, "list element has type Bool, expected Int");
}

test "a name declared twice in one scope is a duplicate declaration" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let copy x = 1
        \\    let copy x = 2
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 5, "duplicate declaration of 'x'");
}

test "two items with the same name are a duplicate declaration" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\}
        \\pub fn f() {
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 1, "duplicate declaration of 'f'");
}

test "an implicit enum value past Int32 is refused" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub enum E { A = 2147483647, B }
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 1, 1, "enum 'E' variant 'B' has value 2147483648, outside Int32");
}

test "two enum variants with one value are refused" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub enum E { A = 1, B = 1 }
        \\pub enum F { A = 1, B = 0, C }
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 1, 1, "enum 'E' variants 'A' and 'B' have the same value 1");
    try t.expectDiag(1, .err, 2, 1, "enum 'F' variants 'A' and 'C' have the same value 1");
}

test "a binding that shadows an outer one warns rather than failing" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(copy x: Int) -> Int {
        \\    if true { let copy x = 2 }
        \\    return x
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .warning, 2, 15, "'x' shadows an outer binding");
    try std.testing.expect(!t.checker.diagnostics.hasErrors());
}

test "a parameter is not visible inside the next function" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn a(copy x: Int) -> Int {
        \\    return x
        \\}
        \\pub fn b() -> Int {
        \\    return x
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 5, 12, "unknown identifier 'x'");
}

test "a binding declared in a block is not visible after it" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    if true { let copy inner = 1 }
        \\    let copy outer = inner
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 22, "unknown identifier 'inner'");
}

test "a block types as its tail expression, so it can initialize a typed binding" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn mk() -> String;
        \\pub fn f() {
        \\    let owned x: String = { mk() }
        \\    let owned y: String = { let owned inner = mk()
        \\        inner }
        \\}
    );
    try t.expectClean();
}

test "a block whose tail does not match the annotation is reported, not typed as unit" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn mk() -> String;
        \\pub fn f() {
        \\    let copy x: Int = { mk() }
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 23, "cannot initialize a binding of type Int with a value of type String");
}

test "a block whose last statement is not an expression is unit" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let copy x: Int = { let copy y = 1 }
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 23, "cannot initialize a binding of type Int with a value of type ()");
}

test "an if whose branches disagree is reported at the else branch" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(copy c: Bool) {
        \\    let copy x: Int = if c { 1 } else { "s" }
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 39, "if branches have types Int and String");
}

test "a function may call one declared later in the file" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn a() -> Int {
        \\    return b()
        \\}
        \\pub fn b() -> Int {
        \\    return 1
        \\}
    );
    try t.expectClean();
}

test "a function may take a struct declared later in the file" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn area(shared p: Point) -> Int {
        \\    return p.x
        \\}
        \\pub struct Point {
        \\    copy x: Int
        \\}
    );
    try t.expectClean();
}

test "an unknown enum variant is reported and the enum type survives" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub enum Color {
        \\    Red,
        \\    Green,
        \\}
        \\pub fn f() {
        \\    let copy c = Color.Purple
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 6, 18, "enum 'Color' has no variant 'Purple'");
}

test "a known enum variant types as its enum" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub enum Color {
        \\    Red,
        \\}
        \\pub fn pick() -> Color {
        \\    return Color.Red
        \\}
    );
    try t.expectClean();
}

test "Int and Int64 are the same type, and Float32 is not Float" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn takes64(copy v: Int64) -> Int64 {
        \\    return v
        \\}
        \\pub fn f(copy n: Int) -> Int {
        \\    return takes64(n)
        \\}
        \\pub fn g(copy a: Float32, copy b: Float64) -> Float {
        \\    return a + b
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 8, 12, "operator '+' cannot be applied to Float32 and Float");
}

test "a borrow has the type of the place it borrows" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn takes(shared a: Int) -> Int {
        \\    return a
        \\}
        \\pub fn f() -> Int {
        \\    let copy x = 1
        \\    return takes(&x)
        \\}
    );
    try t.expectClean();
}

test "an untyped integer literal takes the width it is assigned to" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    let copy b: Byte = 7
        \\    let copy small: Int32 = -3
        \\    let copy f32: Float32 = 1.5
        \\    let copy i8: Int8 = -1
        \\    let copy u32: UInt32 = 7
        \\}
    );
    try t.expectClean();
}

test "integer literal endpoints in bindings, arguments and patterns use the signed value" {
    const Case = struct { ty: []const u8, min: i64, max: i64 };
    for ([_]Case{
        .{ .ty = "Int8", .min = -128, .max = 127 },
        .{ .ty = "Int16", .min = -32768, .max = 32767 },
        .{ .ty = "Int32", .min = -2147483648, .max = 2147483647 },
        .{ .ty = "Byte", .min = 0, .max = 255 },
        .{ .ty = "UInt8", .min = 0, .max = 255 },
        .{ .ty = "UInt16", .min = 0, .max = 65535 },
        .{ .ty = "UInt32", .min = 0, .max = 4294967295 },
    }) |c| {
        for ([_]i64{ c.min - 1, c.min, c.max, c.max + 1 }) |n| {
            var t = TestModule.init();
            defer t.deinit();
            const alloc = t.arena_state.allocator();
            try t.check(try std.fmt.allocPrint(alloc,
                \\pub fn take(copy n: {s});
                \\pub fn f(copy input: {s}) {{
                \\    let copy v: {s} = {d}
                \\    take(copy {d})
                \\    match input {{ {d} => 1, _ => 0 }}
                \\}}
            , .{ c.ty, c.ty, c.ty, n, n, n }));
            if (n < c.min or n > c.max) {
                try t.expectCount(3);
                const expected = try std.fmt.allocPrint(alloc, "integer literal {d} does not fit {s}", .{ n, c.ty });
                for (t.checker.diagnostics.list.items, 0..) |d, i| {
                    try std.testing.expectEqualStrings(expected, d.message);
                    try std.testing.expectEqual(.err, d.level);
                    try std.testing.expectEqual(i + 3, d.span.line);
                }
            } else try t.expectClean();
        }
    }
}

test "full word literals adopt only their direct destination or bitwise peer" {
    var t = TestModule.init();
    defer t.deinit();
    try t.check(
        \\pub fn take(copy value: UInt);
        \\pub fn limits(copy mask: UInt64) -> Int64 {
        \\    let copy low = -9223372036854775808
        \\    let copy x: UInt = -(-9223372036854775808)
        \\    let copy y: UInt64 = 18_446_744_073_709_551_615
        \\    let copy a: UInt64? = Some(0xffff_ffff_ffff_ffff)
        \\    let copy b: Result<Int, UInt> = Err(18446744073709551615)
        \\    take(copy 0x8000_0000_0000_0000)
        \\    take(copy (0xffff_ffff_ffff_ffff & mask))
        \\    take(copy (mask ^ 18446744073709551615))
        \\    match mask { 18446744073709551615 => 1, _ => 0 }
        \\    return -0x8000_0000_0000_0000
        \\}
    );
    try t.expectClean();
}

test "a wide token never silently becomes a negative Int or changes an operator width" {
    const over = "integer literal 9223372036854775808 does not fit Int";
    for ([_][]const u8{
        "pub fn f() { let copy a = 9223372036854775808 }",
        "pub fn f() -> Int64 { return -(-9223372036854775808) }",
        "pub fn f() { let copy a: Int? = Some(9223372036854775808) }",
        "pub fn f() { let copy a: Result<Int, Int> = Ok(9223372036854775808) }",
        "pub fn f() { let copy a: Result<Int, Int> = Err(9223372036854775808) }",
        "pub fn f() { 9223372036854775808 & 1 }",
        "pub fn f() { 0 + 9223372036854775808 }",
        "pub fn f() { ~9223372036854775808 }",
        "pub fn f() { 9223372036854775808 << 1 }",
        "pub fn f(copy n: Int) { match n { 9223372036854775808 if false => 1, _ => 0 } }",
    }) |source| try expectOnlyMessage(source, over);
    try expectOnlyMessage("pub fn f() -> Int { return -9223372036854775809 }", "integer literal -9223372036854775809 does not fit Int");
    try expectOnlyMessage("pub fn f() -> UInt64 { return -18446744073709551615 }", "integer literal -18446744073709551615 does not fit UInt");
    try expectOnlyMessage("pub fn f(copy n: UInt) { n >> 18446744073709551615 }", "shift count must be in 0..63, found 18446744073709551615");
}

test "integer patterns check guarded arms at the pattern span and accept signed zero" {
    var t = TestModule.init();
    defer t.deinit();
    try t.check(
        \\pub fn f(copy x: UInt64) -> Int {
        \\    return match x {
        \\        -1 if false => 1,
        \\        -0 => 2,
        \\        9223372036854775807 => 3,
        \\        _ => 4,
        \\    }
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 9, "integer literal -1 does not fit UInt");
}

test "integer literal range checks reach fields, assignments, returns and constructor payloads" {
    try expectOnlyMessage("pub fn f() -> Int8 { return -(129) }", "integer literal -129 does not fit Int8");
    try expectOnlyMessage("pub fn f() { var copy v: UInt16 = 3\n v = -1 }", "integer literal -1 does not fit UInt16");
    try expectOnlyMessage("pub struct S { copy x: UInt8 } pub fn f() { let v = S { x: 0x1_00 } }", "integer literal 256 does not fit UInt8");
    try expectOnlyMessage("pub fn f() { let copy v: Byte? = Some(256) }", "integer literal 256 does not fit Byte");
    try expectOnlyMessage("pub fn f() { let copy v: Result<Int8, UInt8> = Ok(-(-128)) }", "integer literal 128 does not fit Int8");
    try expectOnlyMessage("pub fn f() { let copy v: Result<Int8, UInt8> = Err(-1) }", "integer literal -1 does not fit UInt8");
    try expectOnlyMessage("pub fn f() { let copy v: UInt64 = -1 }", "integer literal -1 does not fit UInt");
    try expectOnlyMessage("pub fn f() { let copy v: UInt = -9 }", "integer literal -9 does not fit UInt");
}

test "integer literal checks preserve inferred Int, signed zero, valid floats and null payloads" {
    var good = TestModule.init();
    defer good.deinit();
    try good.check(
        \\pub fn f() -> Int8 {
        \\    let copy inferred = 128
        \\    let copy signed: Int64 = -9223372036854775807
        \\    let copy u: UInt64 = 9223372036854775807
        \\    let copy zero: Byte = -0
        \\    let copy max: Int8 = -(-127)
        \\    let copy none: Int8? = None
        \\    let copy x: Float32 = -1.5
        \\    return 7
        \\}
    );
    try good.expectClean();
}

test "UInt32 typechecks and UInt8 is not Byte" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn take_u32(copy v: UInt32) -> UInt32 {
        \\    return v
        \\}
        \\pub fn take_u8(copy v: UInt8) -> UInt8 {
        \\    return v
        \\}
        \\pub fn take_byte(copy v: Byte) -> Byte {
        \\    return v
        \\}
        \\pub fn mix(copy a: UInt8) -> Byte {
        \\    return a
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 11, 12, "return type mismatch: expected Byte, found UInt8");
}

test "one unresolved name does not cascade into its uses" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() -> Int {
        \\    return missing + 1
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 2, 12, "unknown identifier 'missing'");
}

test "a compound argument expression is type checked, not skipped" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn takes(copy a: Int) -> Int {
        \\    return a
        \\}
        \\pub fn f(copy x: Float, copy y: Float) -> Int {
        \\    return takes(x + y)
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 5, 18, "argument 1 has type Float, expected Int");
}

test "a list literal argument is type checked against the parameter" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn takes(shared xs: [Byte]) -> Int;
        \\pub fn f() -> Int {
        \\    return takes([true])
        \\}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 18, "argument 1 has type [Bool], expected [Byte]");
}

test "-> () is the same unit as an omitted arrow" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn nothing() -> () {
        \\    return
        \\}
        \\pub fn also() {
        \\    return
        \\}
        \\pub fn declared() -> ();
    );
    try t.expectClean();
}

test "a let of () is refused" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn nothing() -> () {
        \\    return
        \\}
        \\pub fn f() {
        \\    let copy u: () = nothing()
        \\}
        \\pub fn g() {
        \\    let copy v = nothing()
        \\}
        \\pub fn takes(copy u: ());
    );
    try t.expectCount(3);
    try t.expectDiag(0, .err, 10, 1, "() is not a first-class value; only a function return type may be ()");
    try t.expectDiag(1, .err, 5, 5, "() is not a first-class value; only a function return type may be ()");
    try t.expectDiag(2, .err, 8, 5, "() is not a first-class value; only a function return type may be ()");
}

test "unknown type names are still refused" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn ok() -> () {
        \\    return
        \\}
        \\pub fn misspelled(shared s: Strng) -> ();
        \\pub fn no_such_width(shared v: Int128) -> Int;
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 4, 1, "unknown type 'Strng'");
    try t.expectDiag(1, .err, 5, 1, "unknown type 'Int128'");
}

test "unknown type names are refused and a declared struct name is accepted" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn misspelled(shared s: Strng) -> Int;
        \\pub fn no_such_width(shared v: Int128) -> Int;
        \\pub fn entirely_invented(shared v: Widget) -> Int;
        \\pub struct Point {
        \\    copy x: Int
        \\}
        \\pub fn takes_point(shared p: Point) -> Int;
        \\pub fn takes_enum(copy c: Color) -> Int;
        \\pub enum Color { Red }
    );
    try t.expectCount(3);
    try t.expectDiag(0, .err, 1, 1, "unknown type 'Strng'");
    try t.expectDiag(1, .err, 2, 1, "unknown type 'Int128'");
    try t.expectDiag(2, .err, 3, 1, "unknown type 'Widget'");
    try std.testing.expect(t.checker.diagnostics.hasErrors());
}

test "an unknown name is refused inside T?, Result, a list, and a let" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn opt(copy v: Strng?) -> Int;
        \\pub fn res(copy v: Result<Int128, Int>) -> Int;
        \\pub fn list(shared v: [Widget]) -> Int;
        \\pub fn local() {
        \\    let copy x: Missing = 1
        \\}
    );
    try t.expectCount(4);
    try t.expectDiag(0, .err, 1, 1, "unknown type 'Strng'");
    try t.expectDiag(1, .err, 2, 1, "unknown type 'Int128'");
    try t.expectDiag(2, .err, 3, 1, "unknown type 'Widget'");
    try t.expectDiag(3, .err, 5, 5, "unknown type 'Missing'");
}

test "an unknown field type is refused even when the field is unused" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct Box {
        \\    copy x: Widget
        \\}
        \\pub fn f() {}
    );
    try t.expectCount(1);
    try t.expectDiag(0, .err, 1, 1, "unknown type 'Widget'");
}

test "a struct field may name a struct declared later in the file" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub struct A {
        \\    copy b: B
        \\}
        \\pub struct B {
        \\    copy x: Int
        \\}
        \\pub fn f(shared a: A) -> Int {
        \\    return a.b.x
        \\}
    );
    try t.expectClean();
}

test "loop is a loop: break and continue inside it are accepted" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    loop {
        \\        continue
        \\        break
        \\    }
        \\}
    );
    try t.expectClean();
}

test "a labelled jump names an enclosing loop, from any depth" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f(copy n: Int) {
        \\    outer: while n > 0 {
        \\        inner: loop {
        \\            if n > 1 {
        \\                break :outer
        \\            }
        \\            continue :inner
        \\        }
        \\    }
        \\    again: loop {
        \\        break :again
        \\    }
        \\}
    );
    try t.expectClean();
}

test "a jump naming no enclosing loop is reported at the jump" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    outer: loop {
        \\        break :outr
        \\    }
        \\    inner: loop {
        \\        break
        \\    }
        \\    loop {
        \\        continue :inner
        \\    }
        \\}
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 3, 9, "no enclosing loop is labelled 'outr'");
    // `inner` labels a SIBLING loop that has already ended, not an enclosing one.
    try t.expectDiag(1, .err, 9, 9, "no enclosing loop is labelled 'inner'");
}

test "a label repeating an enclosing loop's is reported, and siblings may share one" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    outer: loop {
        \\        outer: loop {
        \\            break
        \\        }
        \\        break
        \\    }
        \\    outer: loop {
        \\        break :outer
        \\    }
        \\}
    );
    try t.expectCount(2);
    try t.expectDiag(0, .err, 3, 9, "label 'outer' is already used by an enclosing loop");
    try t.expectDiag(1, .note, 2, 5, "the enclosing loop labelled 'outer' is here");
}

test "a jump in a loop's condition belongs to the enclosing loop" {
    var t: TestModule = .init();
    defer t.deinit();
    try t.check(
        \\pub fn f() {
        \\    loop {
        \\        outer: while { break :outer
        \\            true } {
        \\            break
        \\        }
        \\    }
        \\}
    );
    // The `break :outer` runs before `outer`'s body is entered, so `outer`
    // does not enclose it yet; the unlabelled `loop` around it does.
    try t.expectCount(1);
    try t.expectDiag(0, .err, 3, 24, "no enclosing loop is labelled 'outer'");
}

test {
    _ = @import("typecheck_imports_tests.zig");
}

test "integer bitwise typing preserves widths and accepts independently typed shift counts" {
    inline for (.{ "Int", "Int8", "Int16", "Int32", "UInt", "UInt8", "UInt16", "UInt32", "Byte" }) |name| {
        var module = TestModule.init();
        defer module.deinit();
        try module.check("pub fn f(copy a: " ++ name ++ ", copy b: " ++ name ++ ", copy n: Int32) -> " ++ name ++ " { return (~a & b) ^ ((a | b) << n) >> n }");
        try module.expectClean();
    }
}

test "integer operators reject nonintegers mismatched widths and known invalid shift counts" {
    inline for (.{
        "pub fn f() { true & false }",
        "pub fn f() { 1.5 | 2.0 }",
        "pub fn f() { ~true }",
        "pub fn f(copy a: UInt8, copy b: Int8) { a ^ b }",
        "pub fn f(copy a: Int) { a << true }",
        "pub fn f(copy a: Byte) { a << 8 }",
        "pub fn f(copy a: Int32) { a >> -1 }",
        "pub fn f(copy a: Int) { a << 64 }",
    }) |source| {
        var module = TestModule.init();
        defer module.deinit();
        try module.check(source);
        try std.testing.expect(module.checker.diagnostics.hasErrors());
    }
}

test "bitwise literals adopt peer integer width without implicit narrowing" {
    var good = TestModule.init();
    defer good.deinit();
    try good.check("pub fn f(copy value: UInt8) -> UInt8 { return (value & 255) | (1 ^ value) } pub fn g(copy value: Int8) -> Int8 { return -128 & value }");
    try good.expectClean();
    inline for (.{
        "pub fn f(copy value: Byte) { value | 256 }",
        "pub fn f(copy value: Byte) { -1 & value }",
        "pub fn f(copy value: Int8) { value ^ 128 }",
        "pub fn f(copy value: Int8) { -129 | value }",
    }) |source| {
        var bad = TestModule.init();
        defer bad.deinit();
        try bad.check(source);
        try std.testing.expect(bad.checker.diagnostics.hasErrors());
    }
}

test "integer division and remainder refuse a literal zero and noninteger remainders" {
    var good = TestModule.init();
    defer good.deinit();
    try good.check("pub fn f(copy a: Int, copy b: Int) -> Int { return a % b + a / 2 } pub fn g(copy x: Float) -> Float { return x / 0.0 }");
    try good.expectClean();
    inline for (.{
        .{ "pub fn f(copy a: Int) { a / 0 }", "integer division by zero" },
        .{ "pub fn f(copy a: Int) { a % -0 }", "integer division by zero" },
        .{ "pub fn f(copy x: Float) { x % 2.0 }", "operator '%' requires integer operands, found Float and Float" },
        .{ "pub fn f(copy a: Int, copy b: UInt8) { a % b }", "operator '%' cannot be applied to Int and UInt8" },
    }) |case| {
        var module = TestModule.init();
        defer module.deinit();
        try module.check(case[0]);
        try module.expectCount(1);
        try std.testing.expectEqualStrings(case[1], module.checker.diagnostics.list.items[0].message);
    }
}
