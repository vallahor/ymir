//! Schema-driven import resolution config loaded from `imports.zon`.
//!
//! Embedded default (`imports.zon`) is merged with optional runtime overrides from:
//!   1. `~/.ymir/syntax/imports.zon` (user tier)
//!   2. `<repo>/.ymir/syntax/imports.zon` (project tier)
//! Entries merge by `lang` key so users and projects can customize or add languages
//! without recompiling.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("../platform/paths.zig");
const Tree = @import("../scout/tree.zig").Tree;
const TestBlocks = @import("test_blocks.zig");

pub const DEFAULT_ZON: [:0]const u8 = @embedFile("imports.zon");
pub const DEFAULT_CONFIG: ConfigFile = @import("imports.zon");
pub const OVERRIDE_REL_DIR = ".ymir/syntax";
pub const OVERRIDE_FILE_NAME = "imports.zon";
pub const OVERRIDE_REL_PATH = OVERRIDE_REL_DIR ++ "/" ++ OVERRIDE_FILE_NAME;
pub const FILE_BYTES_MAX: u32 = 256 * 1024;

pub const PathStyle = enum {
    /// Relative to importer dir when target matches `relative_prefixes`/`relative_suffixes`.
    relative_path,
    /// Relative to importer's directory directly (e.g. `util.zig`, `local.h`).
    base_dir_path,
    /// Leading dots walk up directories (e.g. `.utils`, `..core.helpers`).
    leading_dots,
    /// Split by `separator` / `alt_separator` and searched under `search_roots`.
    rooted_path,
    /// Strip `root_prefixes`, `self_prefixes`, or repeatable `parent_prefixes`.
    prefixed_module,
    /// Consult configured `manifests` in order.
    manifest,
    pub fn is_relative(style: PathStyle) bool {
        return switch (style) {
            .relative_path, .base_dir_path, .leading_dots, .prefixed_module => true,
            .rooted_path, .manifest => false,
        };
    }
};

pub const ManifestKind = enum {
    zig_build,
    go_mod,
    tsconfig,
    package_json,
    cargo_toml,
    composer_json,
};

/// The form of a row in `imports`: a stable public value that only `.zon` data selects.
pub const ImportKind = enum {
    zig_import,
    import,
    export_from,
    require,
    /// `import("x")` of JS and TS, where the file is loaded when the call runs.
    dynamic,
    use,
    include,
    using,
};

/// Where an import rule reads the module target.
pub const TargetFrom = enum {
    /// The first string literal under the node, without its quotes.
    first_string,
    /// The child in `target_field`: trimmed with `trim`, unquoted when `unquote` is set.
    field,
    /// The text of the whole node: trimmed with `trim`, unquoted when `unquote` is set.
    node_text,
};

/// Where an import rule reads the module alias.
pub const AliasFrom = enum {
    none,
    /// The text of the child in `alias_field`.
    field,
    /// The first `alias_name_nodes` child of the nearest `alias_binding_nodes` ancestor.
    enclosing_binding,
};

/// A callee text of an import call and the row kind that it gives (null: no row).
pub const CalleeKind = struct {
    callee: []const u8,
    kind: ?ImportKind = null,
};

/// One import form of a language: a node kind and the roles of its children.
pub const ImportRule = struct {
    /// Tree-sitter node kind of the import.
    node: []const u8,
    /// Row kind; a `callee_in` entry replaces it for import calls.
    kind: ImportKind = .import,
    /// The node text must start with it.
    text_prefix: []const u8 = "",
    /// Import calls: the callee texts that import a module. Empty: any node of `node` kind.
    callee_in: []const CalleeKind = &.{},
    target: TargetFrom = .first_string,
    target_field: []const u8 = "",
    /// With `target = .field`: read the whole node when the field is missing.
    target_fallback_node: bool = false,
    unquote: bool = false,
    /// Bytes to trim from the target of `.field` and `.node_text`.
    trim: []const u8 = " \t\r\n",
    alias: AliasFrom = .none,
    alias_field: []const u8 = "",
    alias_binding_nodes: []const []const u8 = &.{},
    /// Ancestor kinds that end the `enclosing_binding` search with no alias.
    alias_stop_nodes: []const []const u8 = &.{},
    alias_name_nodes: []const []const u8 = &.{"identifier"},
    /// Ancestors that the `enclosing_binding` search reads.
    alias_depth_max: u8 = 4,
};

/// A member or scoped access node and the fields of its object and its property.
pub const MemberRule = struct {
    node: []const u8,
    object_fields: []const []const u8 = &.{"object"},
    property_fields: []const []const u8 = &.{"property"},
};

/// A declaration node that gives a name a type.
pub const TypedRule = struct {
    node: []const u8,
    name_field: []const u8 = "name",
    type_field: []const u8 = "type",
};

/// Text markers for the approximate reader when no grammar is installed (#1584).
pub const ApproxRule = struct {
    line_comments: []const []const u8 = &.{},
    block_comment_open: []const u8 = "",
    block_comment_close: []const u8 = "",
    string_quotes: []const u8 = "",
};

/// Lowering rules of a language. `ConfigFile.defaults` gives each field that a language
/// leaves at its default value (see `merge_rule`).
pub const LowerRule = struct {
    /// Node kinds that are calls.
    call_nodes: []const []const u8 = &.{},
    /// Node kinds that are calls of a constructor: their callee is never the first child.
    new_nodes: []const []const u8 = &.{},
    member_nodes: []const MemberRule = &.{},
    /// Import forms; the first rule whose `node` and `text_prefix` match gives the row.
    import_rules: []const ImportRule = &.{},
    typed_rules: []const TypedRule = &.{},
    approx: ApproxRule = .{},
    /// A constant or a variable of the outline takes the kind of its value (TOML, CSS).
    value_kinds: bool = false,
    /// Value nodes that define a type: a constant or a variable that holds one after its `=` is
    /// a type (an error set, an opaque type, a type alias).
    type_value_nodes: []const []const u8 = &.{},
    /// What the tree calls a test inside a source file. Null: a glob selects the tests.
    tests: ?TestBlocks.Form = null,
};

pub const LangRule = struct {
    lang: []const u8,
    styles: []const PathStyle = &.{},
    manifests: []const ManifestKind = &.{},
    separator: []const u8 = "/",
    alt_separator: []const u8 = "",
    extensions: []const []const u8 = &.{},
    index_files: []const []const u8 = &.{},
    search_roots: []const []const u8 = &.{""},
    relative_prefixes: []const []const u8 = &.{},
    relative_suffixes: []const []const u8 = &.{},
    strip_prefixes: []const []const u8 = &.{},
    root_prefixes: []const []const u8 = &.{},
    self_prefixes: []const []const u8 = &.{},
    parent_prefixes: []const []const u8 = &.{},
    builtins: []const []const u8 = &.{},
    allow_dir: bool = false,
    drop_last_segment: bool = false,
    strip_trailing_group: bool = false,
    /// AST field names on an import node or its descendants that hold a module alias.
    alias_fields: []const []const u8 = &.{},
    /// AST node kinds whose first named child is a module alias (e.g. namespace imports).
    alias_nodes: []const []const u8 = &.{},
    /// AST node kinds to skip when searching for a module alias (e.g. member import lists).
    alias_stop_nodes: []const []const u8 = &.{},
    /// AST field names on an aliased node that hold the underlying module target.
    target_fields: []const []const u8 = &.{},
    /// When true and an alias field matches, unwrap via `target_fields` or first named child.
    unwrap_alias_target: bool = false,
    /// AST node kinds that represent an import statement for schema-driven extraction.
    import_nodes: []const []const u8 = &.{},
    /// Fast byte-level prefilter tokens for `import_nodes` (empty means always parse).
    prefilter_tokens: []const []const u8 = &.{},
    /// Extra leaf AST node kinds treated as identifier references for this language.
    ref_ident_nodes: []const []const u8 = &.{},
    /// Parent AST node kinds whose leaf named child is treated as an identifier reference.
    ref_ident_parents: []const []const u8 = &.{},
    /// Declaration AST node kinds whose first binding identifier classifies as `.definition`.
    def_decl_nodes: []const []const u8 = &.{},
    /// Lowering rules; each field at its default value takes the value of `defaults`.
    lower: LowerRule = .{},

    pub fn has_imports(rule: *const LangRule) bool {
        return rule.import_nodes.len > 0 or rule.lower.import_rules.len > 0 or
            rule.styles.len > 0 or rule.strip_prefixes.len > 0;
    }

    pub fn is_relative_target(rule: *const LangRule, target: []const u8) bool {
        for (rule.relative_prefixes) |prefix| {
            if (prefix.len > 0 and std.mem.startsWith(u8, target, prefix)) return true;
        }
        for (rule.relative_suffixes) |suffix| {
            if (suffix.len > 0 and std.mem.endsWith(u8, target, suffix)) return true;
        }
        return false;
    }

    pub fn is_builtin(rule: *const LangRule, target: []const u8) bool {
        for (rule.builtins) |name| {
            if (name.len == 0) continue;
            if (std.mem.eql(u8, target, name)) return true;
            if (rule.separator.len > 0 and
                std.mem.startsWith(u8, target, name) and
                std.mem.startsWith(u8, target[name.len..], rule.separator))
            {
                return true;
            }
            if (name[name.len - 1] == ':' and std.mem.startsWith(u8, target, name)) {
                return true;
            }
        }
        return false;
    }

    pub fn is_index_file(rule: *const LangRule, basename: []const u8) bool {
        for (rule.index_files) |idx| {
            if (std.mem.eql(u8, basename, idx)) return true;
        }
        return false;
    }

    pub fn has_import_node(rule: *const LangRule, kind: []const u8) bool {
        for (rule.import_nodes) |name| {
            if (std.mem.eql(u8, name, kind)) return true;
        }
        return false;
    }
};

pub const AliasRules = struct {
    /// Extra AST node kinds (beyond standard call nodes) that represent import calls.
    import_call_nodes: []const []const u8 = &.{},
    /// Call target names that import a module from a string literal argument (e.g. `require`).
    import_calls: []const []const u8 = &.{},
    /// Import call names whose string literal resolves relative to file dir (e.g. `@import`).
    relative_import_calls: []const []const u8 = &.{},
    /// Substrings of AST node kinds that never represent an alias binding.
    non_alias_node_substrings: []const []const u8 = &.{},
    /// Substrings of parent AST node kinds whose child binding is never an alias.
    non_alias_parent_substrings: []const []const u8 = &.{},
};

pub const ConfigFile = struct {
    alias_rules: AliasRules = .{},
    /// Lowering rules of each language that does not set the field in its own `lower`.
    defaults: LowerRule = .{},
    languages: []const LangRule = &.{},
};

pub const Fault = struct {
    path: []const u8,
    message: []const u8,
};

pub const ImportConfig = struct {
    alias_rules: AliasRules = DEFAULT_CONFIG.alias_rules,
    defaults: LowerRule = DEFAULT_CONFIG.defaults,
    rules: std.hash_map.String(LangRule) = .empty,
    faults: []const Fault = &.{},

    /// The rule of `lang_id` with its `lower` merged over `defaults`.
    pub fn get(config: *const ImportConfig, lang_id: []const u8) ?LangRule {
        var rule = config.rules.get(lang_id) orelse return null;
        rule.lower = merge_rule(LowerRule, config.defaults, rule.lower);
        return rule;
    }

    /// Zero-allocation lookup in the embedded comptime default config.
    pub fn default_rule(lang_id: []const u8) ?LangRule {
        for (DEFAULT_CONFIG.languages) |rule| {
            if (std.mem.eql(u8, rule.lang, lang_id)) {
                var merged = rule;
                merged.lower = merge_rule(LowerRule, DEFAULT_CONFIG.defaults, rule.lower);
                return merged;
            }
        }
        return null;
    }

    pub fn fault_note(config: *const ImportConfig, arena: Allocator) Allocator.Error![]const u8 {
        if (config.faults.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        for (config.faults, 0..) |fault, i| {
            if (i > 0) try out.append(arena, '\n');
            try out.print(
                arena,
                "imports.zon: ignored invalid override {s}: {s}",
                .{ fault.path, fault.message },
            );
        }
        return out.items;
    }

    /// Loads only the embedded default config (no filesystem I/O).
    pub fn load_default(arena: Allocator) Allocator.Error!ImportConfig {
        var config: ImportConfig = .{};
        var faults: std.ArrayList(Fault) = .empty;
        try config.merge_zon(arena, "imports.zon", DEFAULT_ZON, &faults);
        config.faults = faults.items;
        return config;
    }

    /// Loads embedded default, then merges optional user (`~/.ymir/syntax/imports.zon`)
    /// and project (`<repo>/.ymir/syntax/imports.zon`) overrides.
    pub fn load(
        io: Io,
        arena: Allocator,
        tree: Tree,
        user_home_override: ?[]const u8,
    ) Allocator.Error!ImportConfig {
        var config: ImportConfig = .{};
        var faults: std.ArrayList(Fault) = .empty;
        for (DEFAULT_CONFIG.languages) |rule| {
            if (rule.lang.len == 0) continue;
            try config.rules.put(arena, rule.lang, rule);
        }

        const home: ?[]const u8 = user_home_override orelse if (!builtin.is_test)
            paths.account_home(arena) catch null
        else
            null;
        if (home) |home_dir| {
            if (try read_confined_override(io, arena, home_dir)) |user_bytes| {
                const user_path = try std.fs.path.join(arena, &.{ home_dir, OVERRIDE_REL_PATH });
                const user_z = try arena.dupeSentinel(u8, user_bytes, 0);
                try config.merge_zon(arena, user_path, user_z, &faults);
            }
        }

        const proj_read = try tree.read_text(arena, OVERRIDE_REL_PATH, FILE_BYTES_MAX);
        if (proj_read.too_big) {
            try faults.append(arena, .{
                .path = OVERRIDE_REL_PATH,
                .message = try std.fmt.allocPrint(
                    arena,
                    "override file exceeds {d} bytes",
                    .{FILE_BYTES_MAX},
                ),
            });
        } else if (!proj_read.missing and !proj_read.refused and
            !proj_read.binary and proj_read.data.len > 0)
        {
            const proj_z = try arena.dupeSentinel(u8, proj_read.data, 0);
            try config.merge_zon(arena, OVERRIDE_REL_PATH, proj_z, &faults);
        }

        config.faults = faults.items;
        return config;
    }

    /// Merges one `imports.zon` text over `config`; an invalid text adds a fault and changes
    /// nothing. A language rule merges field by field over the rule of the same `lang`.
    pub fn merge_zon(
        config: *ImportConfig,
        arena: Allocator,
        source_path: []const u8,
        source_z: [:0]const u8,
        faults: *std.ArrayList(Fault),
    ) Allocator.Error!void {
        var diag: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(OverrideFile, .{
            .gpa = arena,
            .arena = arena,
            .source = source_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                try faults.append(arena, .{
                    .path = source_path,
                    .message = try std.fmt.allocPrint(arena, "{f}", .{diag.fmt(source_path)}),
                });
                return;
            },
        };
        config.alias_rules = merge_rule(AliasRules, config.alias_rules, parsed.alias_rules);
        config.defaults = apply_patch(LowerRule, config.defaults, parsed.defaults);
        for (parsed.languages) |patch| {
            const lang = patch.lang orelse "";
            if (lang.len == 0) {
                try faults.append(arena, .{
                    .path = source_path,
                    .message = "a language entry has no .lang: the entry is skipped",
                });
                continue;
            }
            const base: LangRule = config.rules.get(lang) orelse .{ .lang = lang };
            try config.rules.put(arena, lang, apply_patch(LangRule, base, patch));
        }
    }
};

/// The form of an `imports.zon` override: a language entry and `defaults` give only the
/// fields that the file sets, so a field set to its default value (`.alias_nodes = .{}`)
/// replaces the base value and every field that the file does not name keeps it.
const OverrideFile = struct {
    alias_rules: AliasRules = .{},
    defaults: Patch(LowerRule) = .{},
    languages: []const Patch(LangRule) = &.{},
};

/// `T` with each field optional and null by default; a struct field is a `Patch` too. An
/// optional field stays one level optional (ZON has no `??T`): null leaves the base value.
pub fn Patch(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    var types: [info.field_names.len]type = undefined;
    var attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_types, &types, &attrs) |Field, *Optional, *attr| {
        const Inner = if (@typeInfo(Field) == .@"struct") Patch(Field) else Field;
        const Slot = if (@typeInfo(Inner) == .optional) Inner else ?Inner;
        Optional.* = Slot;
        attr.* = .{ .default_value_ptr = &@as(Slot, null) };
    }
    return @Struct(.auto, null, info.field_names, &types, &attrs);
}

/// `base` with each field that `patch` sets; a struct field merges field by field.
pub fn apply_patch(comptime T: type, base: T, patch: Patch(T)) T {
    var out = base;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@field(patch, name)) |value| {
            const Field = @FieldType(T, name);
            @field(out, name) = if (@typeInfo(Field) == .@"struct")
                apply_patch(Field, @field(base, name), value)
            else
                value;
        }
    }
    return out;
}

/// `base` with each field of `over` that differs from the default value of the field.
/// A field with no default (`LangRule.lang`) comes from `over`; a nested struct field merges
/// field by field. A language `lower` takes `defaults` this way: each field that the
/// language leaves at its default value keeps the value of `defaults`.
pub fn merge_rule(comptime T: type, base: T, over: T) T {
    const info = @typeInfo(T).@"struct";
    var out = base;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (comptime attrs.defaultValue(Field)) |default| {
            if (@typeInfo(Field) == .@"struct") {
                @field(out, name) = merge_rule(Field, @field(base, name), @field(over, name));
            } else if (!values_equal(Field, @field(over, name), default)) {
                @field(out, name) = @field(over, name);
            }
        } else {
            @field(out, name) = @field(over, name);
        }
    }
    return out;
}

/// Deep equality of rule values. The recursion follows the type, so its depth is fixed at
/// compile time.
fn values_equal(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => return a == b,
        .optional => |info| {
            const a_value = a orelse return b == null;
            const b_value = b orelse return false;
            return values_equal(info.child, a_value, b_value);
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("no equality for " ++ @typeName(T));
            if (a.len != b.len) return false;
            for (a, b) |a_item, b_item| {
                if (!values_equal(info.child, a_item, b_item)) return false;
            }
            return true;
        },
        .@"struct" => {
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                const Field = @FieldType(T, name);
                if (!values_equal(Field, @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        else => @compileError("no equality for " ++ @typeName(T)),
    }
}

fn read_confined_override(io: Io, arena: Allocator, root: []const u8) Allocator.Error!?[]const u8 {
    if (root.len == 0) return null;
    const base_path = try std.fs.path.join(arena, &.{ root, OVERRIDE_REL_DIR });
    var base_dir = Io.Dir.cwd().openDir(io, base_path, .{}) catch return null;
    defer base_dir.close(io);

    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = base_dir.realPath(io, &base_buf) catch return null;
    const base_real = base_buf[0..base_len];

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = base_dir.realPathFile(io, OVERRIDE_FILE_NAME, &target_buf) catch return null;
    if (!is_confined_under(target_buf[0..target_len], base_real)) return null;

    const bytes = base_dir.readFileAlloc(
        io,
        OVERRIDE_FILE_NAME,
        arena,
        .limited(@as(usize, FILE_BYTES_MAX) + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (bytes.len > FILE_BYTES_MAX) return null;
    return bytes;
}

fn is_confined_under(candidate: []const u8, root: []const u8) bool {
    if (candidate.len <= root.len) return false;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    return candidate[root.len] == '/' or candidate[root.len] == '\\';
}
/// Returns true only for a single path component or extension with no separators or traversal.
pub fn is_safe_path_token(token: []const u8) bool {
    if (token.len == 0) return false;
    if (std.mem.eql(u8, token, ".") or std.mem.eql(u8, token, "..")) return false;
    for (token) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return std.mem.find(u8, token, "..") == null;
}
