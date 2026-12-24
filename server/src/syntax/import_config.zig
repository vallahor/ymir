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

    pub fn has_imports(rule: *const LangRule) bool {
        return rule.import_nodes.len > 0 or rule.styles.len > 0 or rule.strip_prefixes.len > 0;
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
            if (std.mem.eql(u8, target, name)) return true;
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
    languages: []const LangRule = &.{},
};

pub const Fault = struct {
    path: []const u8,
    message: []const u8,
};

pub const ImportConfig = struct {
    alias_rules: AliasRules = DEFAULT_CONFIG.alias_rules,
    rules: std.hash_map.String(LangRule) = .empty,
    faults: []const Fault = &.{},
    pub fn get(config: *const ImportConfig, lang_id: []const u8) ?LangRule {
        return config.rules.get(lang_id);
    }

    /// Zero-allocation lookup in the embedded comptime default config.
    pub fn default_rule(lang_id: []const u8) ?LangRule {
        for (DEFAULT_CONFIG.languages) |rule| {
            if (std.mem.eql(u8, rule.lang, lang_id)) return rule;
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

    fn merge_zon(
        config: *ImportConfig,
        arena: Allocator,
        source_path: []const u8,
        source_z: [:0]const u8,
        faults: *std.ArrayList(Fault),
    ) Allocator.Error!void {
        var diag: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(ConfigFile, .{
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
        const ar = parsed.alias_rules;
        if (ar.import_call_nodes.len > 0) {
            config.alias_rules.import_call_nodes = ar.import_call_nodes;
        }
        if (ar.import_calls.len > 0) config.alias_rules.import_calls = ar.import_calls;
        if (ar.relative_import_calls.len > 0) {
            config.alias_rules.relative_import_calls = ar.relative_import_calls;
        }
        if (ar.non_alias_node_substrings.len > 0) {
            config.alias_rules.non_alias_node_substrings = ar.non_alias_node_substrings;
        }
        if (ar.non_alias_parent_substrings.len > 0) {
            config.alias_rules.non_alias_parent_substrings = ar.non_alias_parent_substrings;
        }
        for (parsed.languages) |rule| {
            if (rule.lang.len == 0) continue;
            try config.rules.put(arena, rule.lang, rule);
        }
    }
};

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
