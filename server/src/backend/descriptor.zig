//! Layer 0 (descriptor and discovery): product-specific data, load-time validation,
//! executable discovery (`exe_paths` then `PATH`), cached version probing through
//! `guard.run` (read-only profile, 5 s limit), and exact refusal formatting.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Clock = @import("../clock.zig").Clock;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Capabilities = guard_module.Capabilities;
const Profile = @import("../sandbox/profile.zig");

const IS_WINDOWS = builtin.os.tag == .windows;

/// Default per-product cap on concurrent live backend children in one server.
pub const DEFAULT_MAX_CHILDREN: u32 = 4;

/// Maximum time allowed for one version probe through `guard.run`.
pub const VERSION_PROBE_TIMEOUT_NS: u64 = 5 * std.time.ns_per_s;

const PATH_ENTRIES_MAX: u32 = 1024;
const ARGV_TOKENS_MAX: u32 = 256;
const FILES_MAX: u32 = 64;
const ENV_ENTRIES_MAX: u32 = 256;

/// Wire family spoken by a backend child over stdio.
pub const Wire = enum {
    stream_json,
    acp,
    codex_app_server,
};

/// Where Ymir's rules block is placed for a backend.
pub const RulesPlace = enum {
    system,
    every_prompt,
};

/// Layer 2 pre/post filters attached to a backend's codemode MCP server.
pub const CallFilter = enum {
    inline_python,
    lua_hint,
};

/// Template identifiers for session-folder files written before child start.
pub const TemplateId = enum {
    mcp_json,
    system_md,
    agy_agent_md,
    agy_mcp_config_json,
    agy_settings_json,
};

/// Closed set of argv template placeholders (`{name}`).
pub const Placeholder = enum {
    folder,
    folder_rel_home,
    app_data_dir,
    mcp_config,
    system_file,
    model,
    effort,
    @"resume",
    autocompact,
};

/// Values substituted into argv placeholders at launch.
pub const PlaceholderValues = struct {
    folder: []const u8 = "",
    folder_rel_home: []const u8 = "",
    app_data_dir: []const u8 = "",
    mcp_config: []const u8 = "",
    system_file: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    @"resume": []const u8 = "",
    autocompact: []const u8 = "",

    pub fn get(self: *const PlaceholderValues, placeholder: Placeholder) []const u8 {
        return switch (placeholder) {
            .folder => self.folder,
            .folder_rel_home => self.folder_rel_home,
            .app_data_dir => self.app_data_dir,
            .mcp_config => self.mcp_config,
            .system_file => self.system_file,
            .model => self.model,
            .effort => self.effort,
            .@"resume" => self.@"resume",
            .autocompact => self.autocompact,
        };
    }
};

/// Semantic version (`MAJOR.MINOR.PATCH`).
pub const Semver = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// Extracts the first `MAJOR.MINOR.PATCH` version found in `text` (such as CLI `--version`
    /// output `"2.1.332 (Claude Code)\n"` or `"agy 1.5.20\n"`).
    pub fn parse(text: []const u8) ?Semver {
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (!std.ascii.isDigit(text[i])) continue;
            // Require a non-digit, non-dot boundary before the major component so we do not
            // match a suffix inside an IP or dotted number like "1.2.3.4" at "2.3.4".
            if (i > 0 and (std.ascii.isDigit(text[i - 1]) or text[i - 1] == '.')) continue;
            const parsed = parse_at(text, i) orelse continue;
            return parsed;
        }
        return null;
    }

    fn parse_at(text: []const u8, start: usize) ?Semver {
        var pos = start;
        const major = parse_component(text, &pos) orelse return null;
        if (pos >= text.len or text[pos] != '.') return null;
        pos += 1;
        const minor = parse_component(text, &pos) orelse return null;
        if (pos >= text.len or text[pos] != '.') return null;
        pos += 1;
        const patch = parse_component(text, &pos) orelse return null;
        // Reject a fourth dot-separated digit component (not semver).
        if (pos < text.len and text[pos] == '.' and pos + 1 < text.len and
            std.ascii.isDigit(text[pos + 1])) return null;
        return .{ .major = major, .minor = minor, .patch = patch };
    }

    fn parse_component(text: []const u8, pos: *usize) ?u32 {
        const begin = pos.*;
        while (pos.* < text.len and std.ascii.isDigit(text[pos.*])) : (pos.* += 1) {}
        if (pos.* == begin) return null;
        return std.fmt.parseInt(u32, text[begin..pos.*], 10) catch null;
    }

    pub fn order(a: Semver, b: Semver) std.math.Order {
        if (a.major != b.major) return std.math.order(a.major, b.major);
        if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
        return std.math.order(a.patch, b.patch);
    }

    pub fn at_least(self: Semver, minimum: Semver) bool {
        return self.order(minimum) != .lt;
    }

    pub fn format_buf(self: Semver, buf: []u8) error{NoSpaceLeft}![]const u8 {
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ self.major, self.minor, self.patch });
    }
};

/// One session-folder file written by layer 1 before child start.
pub const FileSpec = struct {
    /// Relative path inside the session folder (must not escape it).
    path: []const u8,
    template: TemplateId,
};

/// One group of argv tokens; optional groups drop when any referenced placeholder is empty.
pub const ArgvPart = struct {
    tokens: []const []const u8,
    optional: bool = false,
};

/// One environment variable set on the backend child.
pub const EnvSet = struct {
    key: []const u8,
    value: []const u8,
};

/// Required safety and isolation levers a product must satisfy before it can run as a backend.
pub const Levers = struct {
    /// Product built-in write/shell tools are disabled.
    builtins_off: bool = false,
    /// Codemode MCP tool is exposed directly to the model.
    tools_direct: bool = false,
    /// Only Ymir's MCP server is loaded.
    mcp_only: bool = false,
    /// Product's default harness prompt is replaced by Ymir's system prompt.
    system_replaced: bool = false,
    /// User's project/global product config is excluded.
    user_config_excluded: bool = false,
    /// Product uses its own subscription login without Ymir reading or copying tokens.
    own_login: bool = false,

    pub const ALL: Levers = .{
        .builtins_off = true,
        .tools_direct = true,
        .mcp_only = true,
        .system_replaced = true,
        .user_config_excluded = true,
        .own_login = true,
    };
};

/// How the OS sandbox wraps a backend child.
pub const Confinement = enum {
    /// The `agent_backend` profile, while the session's process sandbox is on.
    session_switch,
    /// Strict MCP-only confinement: always its own OS sandbox profile, whatever the process
    /// sandbox setting says. The external runtime still owns its turn loop, while the project,
    /// ymir's state and the floor's secrets are hidden and the child starts in its session folder.
    /// Where no OS sandbox works, the child does not start.
    model_proxy,
};

/// Static data describing one external agent product.
pub const Descriptor = struct {
    /// Provider id of the route (`claude-code`, `antigravity`).
    id: []const u8,
    /// Human-readable product name used in refusal messages (`Claude Code`, `Antigravity`).
    product: []const u8,
    /// Executable names looked up on PATH.
    exe_names: []const []const u8 = &.{},
    /// Fixed paths tried in order before PATH (`$HOME/.local/bin/agy`).
    exe_paths: []const []const u8 = &.{},
    /// Arguments passed to the executable for the version probe.
    version_args: []const []const u8 = &.{},
    /// Lowest probed product version accepted by this backend.
    min_version: Semver,
    wire: Wire,
    /// Session-folder files written before child start.
    files: []const FileSpec = &.{},
    /// Argv template groups after argv[0].
    argv: []const ArgvPart = &.{},
    /// Inherited environment keys dropped from the child.
    env_drop: []const []const u8 = &.{},
    /// Inherited environment key prefixes dropped from the child.
    env_drop_prefix: []const []const u8 = &.{},
    /// Environment keys explicitly set on the child.
    env_set: []const EnvSet = &.{},
    /// Tool name the model sees for Ymir's codemode MCP tool.
    tool_name: []const u8,
    /// Non-destructive product tools that remain exposed and are ignored by conformance checks.
    inert_tools: []const []const u8 = &.{},
    /// Supported thinking / effort level words.
    levels: []const []const u8 = &.{},
    /// Config id or flag that sets thinking / effort level.
    level_config: []const u8 = "",
    /// Context window size assumed before the product reports one.
    window_default: u32 = 0,
    /// Product's own sign-in command shown in missing-installation errors.
    login_hint: []const u8,
    rules_place: RulesPlace,
    /// Layer 2 codemode call filters enabled for this product.
    call_filters: []const CallFilter = &.{},
    /// Maximum concurrent live children of this product in one server.
    max_children: u32 = DEFAULT_MAX_CHILDREN,
    /// Product's own writable trees for the sandbox profile.
    sandbox_trees: []const []const u8 = &.{},
    confinement: Confinement = .session_switch,
    /// Required isolation levers verified at descriptor load.
    levers: Levers = .{},
    /// Maximum duration in ms for one MCP `tools/call` before clamping waits (`0` = unlimited).
    mcp_call_budget_ms: u32 = 0,
    /// Transport hard ceiling for MCP tool result bytes before spilling (`0` = spill disabled).
    /// When `> 0`, the dynamic `ContextBudget` cap for the active model's `context_window` is
    /// clamped to `@min(dynamic_cap, mcp_max_response_bytes)`.
    mcp_max_response_bytes: u32 = 0,
    /// Transport ceiling in raw bytes per MCP `image` content block (`0` = unlimited).
    /// When `> 0`, `img{}` compresses (JPEG), tiles, or downscales attached images so every
    /// emitted block stays at or below this ceiling instead of being dropped by the client.
    mcp_max_image_bytes: u32 = 0,
    /// Transport ceiling in bytes for an MCP tool's `description` (`0` = unlimited).
    /// When `> 0` and the codemode description exceeds this limit, `render_files` embeds the
    /// full codemode contract inside `system.md` (which is not truncated) and MCP `tools/list`
    /// serves a compact pointer description under the ceiling.
    mcp_max_tool_description_bytes: u32 = 0,
};

pub const ValidateError = error{InvalidDescriptor};

/// Names the failing field and reason when `validate` rejects a descriptor.
pub const Validation = struct {
    field: []const u8 = "",
    reason: []const u8 = "",

    pub fn format_buf(
        self: Validation,
        buf: []u8,
        descriptor_id: []const u8,
    ) error{NoSpaceLeft}![]const u8 {
        const label = if (descriptor_id.len > 0) descriptor_id else "<unnamed>";
        return std.fmt.bufPrint(
            buf,
            "invalid backend descriptor '{s}': field '{s}' {s}",
            .{ label, self.field, self.reason },
        );
    }
};

fn fail(diag: *Validation, field: []const u8, reason: []const u8) ValidateError {
    diag.* = .{ .field = field, .reason = reason };
    return error.InvalidDescriptor;
}

/// Validates every load-time rule of a descriptor. Fails with `error.InvalidDescriptor` and
/// fills `diag` with the exact field name and cause.
pub fn validate(desc: *const Descriptor, diag: *Validation) ValidateError!void {
    diag.* = .{};
    if (!valid_id(desc.id)) return fail(diag, "id", "must be a non-empty safe identifier");
    if (desc.product.len == 0) return fail(diag, "product", "must not be empty");
    if (desc.exe_names.len == 0 and desc.exe_paths.len == 0)
        return fail(diag, "exe_names", "must provide at least one executable name or path");
    for (desc.exe_paths) |p| {
        if (p.len == 0 or std.mem.findScalar(u8, p, 0) != null)
            return fail(diag, "exe_paths", "must not contain an empty or NUL entry");
    }
    for (desc.exe_names) |name| {
        if (name.len == 0 or std.mem.findAny(u8, name, "/\\\x00") != null)
            return fail(diag, "exe_names", "must be plain executable names without separators");
    }
    if (desc.version_args.len == 0) return fail(diag, "version_args", "must not be empty");
    for (desc.version_args) |arg| {
        if (arg.len == 0 or std.mem.findScalar(u8, arg, 0) != null)
            return fail(diag, "version_args", "must not contain an empty or NUL entry");
    }
    if (desc.tool_name.len == 0) return fail(diag, "tool_name", "must not be empty");
    if (desc.login_hint.len == 0) return fail(diag, "login_hint", "must not be empty");
    if (desc.window_default == 0) return fail(diag, "window_default", "must be positive");
    if (desc.max_children == 0) return fail(diag, "max_children", "must be positive");

    // Required levers (every lever must be present before a product runs as a backend).
    if (!desc.levers.builtins_off)
        return fail(diag, "levers.builtins_off", "must disable built-in write/shell tools");
    if (!desc.levers.tools_direct)
        return fail(diag, "levers.tools_direct", "must expose codemode directly");
    if (!desc.levers.mcp_only)
        return fail(diag, "levers.mcp_only", "must load only Ymir's MCP server");
    if (!desc.levers.system_replaced)
        return fail(diag, "levers.system_replaced", "must replace the default harness prompt");
    if (!desc.levers.user_config_excluded)
        return fail(diag, "levers.user_config_excluded", "must exclude user product config");
    if (!desc.levers.own_login)
        return fail(diag, "levers.own_login", "must use the product's own subscription login");

    // Session-folder files: stay strictly inside the session folder, no duplicates.
    if (desc.files.len > FILES_MAX) return fail(diag, "files", "exceeds maximum entry count");
    for (desc.files, 0..) |file, idx| {
        if (!valid_relative_file(file.path))
            return fail(diag, "files", "path must stay relative inside the session folder");
        for (desc.files[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.path, file.path))
                return fail(diag, "files", "must not contain duplicate paths");
        }
    }

    // Argv template parts and closed-set placeholders.
    if (desc.argv.len == 0) return fail(diag, "argv", "must not be empty");
    var total_tokens: u32 = 0;
    for (desc.argv) |part| {
        if (part.tokens.len == 0) return fail(diag, "argv", "part must not be empty");
        var part_placeholders: u32 = 0;
        for (part.tokens) |tok| {
            total_tokens += 1;
            if (total_tokens > ARGV_TOKENS_MAX)
                return fail(diag, "argv", "exceeds maximum token count");
            if (std.mem.findScalar(u8, tok, 0) != null)
                return fail(diag, "argv", "token must not contain a NUL byte");
            part_placeholders += try validate_placeholders(tok, diag);
        }
        if (part.optional and part_placeholders == 0)
            return fail(diag, "argv", "optional part must reference at least one placeholder");
    }

    // Environment filter tables.
    if (desc.env_drop.len > ENV_ENTRIES_MAX)
        return fail(diag, "env_drop", "exceeds maximum entry count");
    for (desc.env_drop) |key| {
        if (!valid_env_key(key))
            return fail(diag, "env_drop", "key must be non-empty without '=' or NUL");
    }
    if (desc.env_drop_prefix.len > ENV_ENTRIES_MAX)
        return fail(diag, "env_drop_prefix", "exceeds maximum entry count");
    for (desc.env_drop_prefix) |prefix| {
        if (!valid_env_key(prefix))
            return fail(diag, "env_drop_prefix", "prefix must be non-empty without '=' or NUL");
    }
    if (desc.env_set.len > ENV_ENTRIES_MAX)
        return fail(diag, "env_set", "exceeds maximum entry count");
    for (desc.env_set) |entry| {
        if (!valid_env_key(entry.key))
            return fail(diag, "env_set", "key must be non-empty without '=' or NUL");
        if (std.mem.findScalar(u8, entry.value, 0) != null)
            return fail(diag, "env_set", "value must not contain a NUL byte");
    }
    for (desc.sandbox_trees) |tree| {
        if (tree.len == 0 or std.mem.findScalar(u8, tree, 0) != null)
            return fail(diag, "sandbox_trees", "entry must be non-empty without NUL");
    }
}

fn valid_id(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

fn valid_env_key(key: []const u8) bool {
    if (key.len == 0) return false;
    return std.mem.findAny(u8, key, "=\x00") == null;
}

/// True when `rel` is a normalized relative path staying strictly inside its parent folder:
/// no leading separator, no Windows drive prefix, no backslash, no NUL, no `.` or `..` segment,
/// and no empty segment (`a//b` or trailing `/`).
pub fn valid_relative_file(rel: []const u8) bool {
    if (rel.len == 0) return false;
    if (rel[0] == '/' or rel[0] == '\\') return false;
    if (rel.len >= 2 and rel[1] == ':') return false;
    if (std.mem.findAny(u8, rel, "\\\x00") != null) return false;
    var segs = std.mem.splitScalar(u8, rel, '/');
    while (segs.next()) |seg| {
        if (seg.len == 0) return false;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// Validates every `{...}` placeholder in `token` against `Placeholder` and returns how many
/// placeholders appear in `token`.
fn validate_placeholders(token: []const u8, diag: *Validation) ValidateError!u32 {
    var count: u32 = 0;
    var i: usize = 0;
    while (i < token.len) {
        if (token[i] == '}') return fail(diag, "argv", "contains unmatched '}'");
        if (token[i] != '{') {
            i += 1;
            continue;
        }
        const close = std.mem.findScalarPos(u8, token, i + 1, '}') orelse
            return fail(diag, "argv", "contains unclosed '{'");
        const name = token[i + 1 .. close];
        if (std.mem.findScalar(u8, name, '{') != null)
            return fail(diag, "argv", "contains nested '{'");
        if (std.meta.stringToEnum(Placeholder, name) == null)
            return fail(diag, "argv", "contains an unknown placeholder");
        count += 1;
        i = close + 1;
    }
    return count;
}

/// Resolves `desc.argv` with `exe` as argv[0] and `values` substituted into placeholders.
/// Optional parts are omitted when any placeholder they contain resolves to an empty string.
pub fn resolve_argv(
    arena: Allocator,
    exe: []const u8,
    desc: *const Descriptor,
    values: PlaceholderValues,
) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, try arena.dupe(u8, exe));
    for (desc.argv) |part| {
        if (part.optional and part_has_empty_placeholder(part.tokens, &values)) continue;
        for (part.tokens) |tok| {
            try out.append(arena, try expand_token(arena, tok, &values));
        }
    }
    return out.toOwnedSlice(arena);
}

fn part_has_empty_placeholder(tokens: []const []const u8, values: *const PlaceholderValues) bool {
    for (tokens) |tok| {
        var i: usize = 0;
        while (i < tok.len) {
            if (tok[i] != '{') {
                i += 1;
                continue;
            }
            const close = std.mem.findScalarPos(u8, tok, i + 1, '}') orelse break;
            const ph = std.meta.stringToEnum(Placeholder, tok[i + 1 .. close]) orelse break;
            if (values.get(ph).len == 0) return true;
            i = close + 1;
        }
    }
    return false;
}

fn expand_token(
    arena: Allocator,
    tok: []const u8,
    values: *const PlaceholderValues,
) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, tok, '{') == null) return arena.dupe(u8, tok);
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tok.len) {
        if (tok[i] != '{') {
            try buf.append(arena, tok[i]);
            i += 1;
            continue;
        }
        const close = std.mem.findScalarPos(u8, tok, i + 1, '}') orelse {
            try buf.appendSlice(arena, tok[i..]);
            break;
        };
        const ph = std.meta.stringToEnum(Placeholder, tok[i + 1 .. close]) orelse {
            try buf.appendSlice(arena, tok[i .. close + 1]);
            i = close + 1;
            continue;
        };
        try buf.appendSlice(arena, values.get(ph));
        i = close + 1;
    }
    return buf.toOwnedSlice(arena);
}

/// Formats the refusal shown when a backend executable is not installed.
pub fn format_not_found(gpa: Allocator, desc: *const Descriptor) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        gpa,
        "{s} is not installed; install it and sign in ({s})",
        .{ desc.product, desc.login_hint },
    );
}

/// Formats the refusal shown when the installed product version is below `min_version`.
pub fn format_too_old(
    gpa: Allocator,
    desc: *const Descriptor,
    found: Semver,
) Allocator.Error![]u8 {
    var found_buf: [48]u8 = undefined;
    var min_buf: [48]u8 = undefined;
    const found_s = found.format_buf(&found_buf) catch unreachable;
    const min_s = desc.min_version.format_buf(&min_buf) catch unreachable;
    return std.fmt.allocPrint(
        gpa,
        "{s} {s} is older than {s}; update it",
        .{ desc.product, found_s, min_s },
    );
}

/// Expands a leading `$HOME/` or `~/` using `home`. Returns null if expansion requires `HOME`
/// and `home` is empty.
pub fn expand_home_path(
    gpa: Allocator,
    raw: []const u8,
    home: []const u8,
) Allocator.Error!?[]u8 {
    if (std.mem.startsWith(u8, raw, "$HOME/")) {
        if (home.len == 0) return null;
        const trimmed = std.mem.trimEnd(u8, home, "/");
        return try std.fmt.allocPrint(gpa, "{s}/{s}", .{ trimmed, raw["$HOME/".len..] });
    }
    if (std.mem.startsWith(u8, raw, "~/")) {
        if (home.len == 0) return null;
        const trimmed = std.mem.trimEnd(u8, home, "/");
        return try std.fmt.allocPrint(gpa, "{s}/{s}", .{ trimmed, raw["~/".len..] });
    }
    return try gpa.dupe(u8, raw);
}

/// Checks whether `path` refers to an existing regular (non-directory) executable file.
fn is_executable_file(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind == .directory) return false;
    if (IS_WINDOWS) return true;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return false;
    const X_OK: c_int = 1;
    return std.c.access(path_z, X_OK) == 0;
}

/// Locates the backend executable: `override_path` (when non-empty), else `desc.exe_paths` in
/// order, else `desc.exe_names` searched along `PATH` from `environ`. Empty PATH entries are
/// skipped. Caller owns the returned slice.
pub fn find_executable(
    gpa: Allocator,
    io: std.Io,
    desc: *const Descriptor,
    environ: *const std.process.Environ.Map,
    override_path: ?[]const u8,
) Allocator.Error!?[]u8 {
    const home = environ.get("HOME") orelse "";
    if (override_path) |explicit| {
        if (explicit.len > 0) {
            const expanded = (try expand_home_path(gpa, explicit, home)) orelse return null;
            if (is_executable_file(io, expanded)) return expanded;
            gpa.free(expanded);
            return null;
        }
    }

    // Fixed paths first, in descriptor order.
    for (desc.exe_paths) |raw| {
        const expanded = (try expand_home_path(gpa, raw, home)) orelse continue;
        if (is_executable_file(io, expanded)) return expanded;
        gpa.free(expanded);
    }

    // Then exe_names across PATH.
    const path_env = environ.get("PATH") orelse return null;
    for (desc.exe_names) |name| {
        var dirs = std.mem.splitScalar(u8, path_env, if (IS_WINDOWS) ';' else ':');
        var count: u32 = 0;
        while (dirs.next()) |dir| : (count += 1) {
            if (count >= PATH_ENTRIES_MAX) break;
            if (dir.len == 0) continue;
            const trimmed = std.mem.trimEnd(u8, dir, "/\\");
            const candidate = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ trimmed, name });
            if (is_executable_file(io, candidate)) return candidate;
            gpa.free(candidate);
        }
    }
    return null;
}

/// Outcome of one version probe invocation.
pub const ProbeOutcome = union(enum) {
    ok: Semver,
    timed_out,
    failed: []u8,

    pub fn deinit(self: *ProbeOutcome, gpa: Allocator) void {
        switch (self.*) {
            .failed => |msg| gpa.free(msg),
            .ok, .timed_out => {},
        }
        self.* = undefined;
    }
};

/// Runs the descriptor's version probe through `guard.run` under a read-only, network-off
/// sandbox profile with `timeout_ns` (default `VERSION_PROBE_TIMEOUT_NS`).
pub fn probe_version(
    gpa: Allocator,
    io: std.Io,
    clock: Clock,
    guard: *const Guard,
    accepted: Capabilities,
    exe_path: []const u8,
    desc: *const Descriptor,
    environ: *const std.process.Environ.Map,
    timeout_ns: u64,
) Allocator.Error!ProbeOutcome {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try arena.alloc([]const u8, 1 + desc.version_args.len);
    argv[0] = exe_path;
    @memcpy(argv[1..], desc.version_args);

    var env_list: std.ArrayList([]const u8) = .empty;
    const probe_env_keys = [_][]const u8{
        "PATH",
        "HOME",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "MISE_CONFIG_DIR",
        "MISE_DATA_DIR",
        "MISE_SHIMS_DIR",
        "VOLTA_HOME",
        "AQUA_ROOT_DIR",
        "ASDF_DATA_DIR",
        "ASDF_DIR",
    };
    for (probe_env_keys) |key| {
        if (environ.get(key)) |val| {
            try env_list.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ key, val }));
        }
    }
    // Read-only, offline sandbox profile for the version probe.
    const profile: Profile = .{
        .write_roots = &.{},
        .own = &.{},
        .net = .{ .mode = .off },
    };

    _ = clock;
    var missing: Capabilities = .empty;
    const prepared = guard_module.prepare(
        arena,
        guard,
        .{
            .profile = &profile,
            .options = .{
                .argv = argv,
                .env = env_list.items,
                .capture_max = 64 * 1024,
            },
            .accepted = accepted,
        },
        &missing,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try std.fmt.allocPrint(
                gpa,
                "{s}: version probe could not run ({s})",
                .{ desc.product, @errorName(err) },
            );
            return .{ .failed = msg };
        },
    };

    var child_env: std.process.Environ.Map = .init(arena);
    for (prepared.env) |entry| {
        const key, const value = std.mem.cutScalar(u8, entry, '=') orelse continue;
        if (std.process.Environ.Map.validateKeyForPut(key)) try child_env.put(key, value);
    }
    const clamped_ns: i96 = @intCast(@min(timeout_ns, @as(u64, std.math.maxInt(i64))));
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromNanoseconds(clamped_ns), .clock = .awake },
    };
    const result = std.process.run(gpa, io, .{
        .argv = prepared.argv,
        .environ_map = &child_env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return .timed_out,
        else => {
            const msg = try std.fmt.allocPrint(
                gpa,
                "{s}: version probe could not run ({s})",
                .{ desc.product, @errorName(err) },
            );
            return .{ .failed = msg };
        },
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    if (!result.term.eql(.success)) {
        const msg = try std.fmt.allocPrint(
            gpa,
            "{s}: version probe exited without success",
            .{desc.product},
        );
        return .{ .failed = msg };
    }
    if (Semver.parse(result.stdout)) |ver| return .{ .ok = ver };
    if (Semver.parse(result.stderr)) |ver| return .{ .ok = ver };
    const msg = try std.fmt.allocPrint(
        gpa,
        "{s}: could not parse version output",
        .{desc.product},
    );
    return .{ .failed = msg };
}

/// Cached discovery outcome for one backend descriptor.
pub const DiscoveryResult = union(enum) {
    ready: struct {
        exe_path: []const u8,
        version: Semver,
    },
    not_found: struct {
        message: []const u8,
    },
    too_old: struct {
        exe_path: []const u8,
        found: Semver,
        min: Semver,
        message: []const u8,
    },
    probe_failed: struct {
        exe_path: []const u8,
        message: []const u8,
    },

    pub fn is_offered(self: DiscoveryResult) bool {
        return self == .ready;
    }

    pub fn error_message(self: DiscoveryResult) ?[]const u8 {
        return switch (self) {
            .ready => null,
            .not_found => |n| n.message,
            .too_old => |o| o.message,
            .probe_failed => |f| f.message,
        };
    }

    fn deinit_owned(self: *DiscoveryResult, gpa: Allocator) void {
        switch (self.*) {
            .ready => |r| gpa.free(r.exe_path),
            .not_found => |n| gpa.free(n.message),
            .too_old => |o| {
                gpa.free(o.exe_path);
                gpa.free(o.message);
            },
            .probe_failed => |f| {
                gpa.free(f.exe_path);
                gpa.free(f.message);
            },
        }
        self.* = undefined;
    }
};

/// How long a stored version probe or model list stays good. A new CLI that keeps the
/// file's size and time shows after this time.
pub const STORED_TTL_MS: i64 = 5 * std.time.ms_per_min;
const STORED_MAGIC = "ymir-discovery 1";
const STORED_MAX = 64 * 1024;
const STORED_MODELS = "discovery-antigravity-models";

/// The size and time of an executable: a stored result is good only for the same file.
const FileStamp = struct {
    size: u64,
    mtime_ns: i96,

    fn of(io: std.Io, path: []const u8) ?FileStamp {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        return .{ .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    }
};

/// Per-server cache of backend discovery and version probe results. The probe runs at most
/// once per descriptor id for the lifetime of the cache. With `store_dir`, a good probe and
/// the `agy models` text also go to disk, so the next runner does not run them again.
pub const DiscoveryCache = struct {
    gpa: Allocator,
    entries: std.hash_map.String(DiscoveryResult) = .empty,
    /// Number of version probes actually executed through `guard.run`.
    probes_run: u32 = 0,
    /// Timeout used for version probes (defaults to `VERSION_PROBE_TIMEOUT_NS`).
    probe_timeout_ns: u64 = VERSION_PROBE_TIMEOUT_NS,
    /// The output of `agy models`, read once per cache (empty: the read failed). Owned by `gpa`.
    antigravity_models: ?[]u8 = null,
    /// The folder of the stored results, shared by the runners of one state root; "": memory
    /// only. Borrowed.
    store_dir: []const u8 = "",
    /// How long a stored result stays good.
    stored_ttl_ms: i64 = STORED_TTL_MS,
    /// After `refresh`: the stored results are not read, only written again.
    stored_skip: bool = false,
    /// Set when a `.prefer_cached` lookup served a stale stored version probe.
    stale_probes: bool = false,
    /// Set when a non-blocking Antigravity lookup served a stale or seed list.
    antigravity_refresh_due: bool = false,

    pub const StoredState = union(enum) {
        fresh: []u8,
        stale: []u8,
        missing,

        pub fn deinit(self: StoredState, gpa: Allocator) void {
            switch (self) {
                .fresh, .stale => |bytes| gpa.free(bytes),
                .missing => {},
            }
        }
    };

    pub const StoredVersion = union(enum) {
        fresh: Semver,
        stale: Semver,
        missing,
    };

    pub const DiscoverPolicy = enum {
        blocking,
        prefer_cached,
    };

    pub fn init(gpa: Allocator) DiscoveryCache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *DiscoveryCache) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit_owned(self.gpa);
        }
        self.entries.deinit(self.gpa);
        if (self.antigravity_models) |text| self.gpa.free(text);
        self.* = undefined;
    }

    /// Forgets all results, so the next calls probe and read the models again and store the
    /// new results (an explicit "Refresh models").
    pub fn refresh(self: *DiscoveryCache) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit_owned(self.gpa);
        }
        self.entries.clearRetainingCapacity();
        if (self.antigravity_models) |text| self.gpa.free(text);
        self.antigravity_models = null;
        self.stored_skip = true;
        self.stale_probes = false;
        self.antigravity_refresh_due = false;
    }

    /// The stored `agy models` text of `exe_path` when it is still good; null else. Owned by
    /// `gpa`.
    pub fn stored_models(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        exe_path: []const u8,
    ) Allocator.Error!?[]u8 {
        return switch (try self.stored_models_state(io, clock, exe_path)) {
            .fresh => |bytes| bytes,
            .stale => |bytes| blk: {
                self.gpa.free(bytes);
                break :blk null;
            },
            .missing => null,
        };
    }

    /// The stored `agy models` text of `exe_path` with its freshness state. Owned by `gpa`.
    pub fn stored_models_state(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        exe_path: []const u8,
    ) Allocator.Error!StoredState {
        return self.read_stored_state(io, clock, STORED_MODELS, exe_path);
    }

    /// Stores the `agy models` text of `exe_path`. A failed write only logs.
    pub fn store_models(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        exe_path: []const u8,
        text: []const u8,
    ) void {
        self.write_stored(io, clock, STORED_MODELS, exe_path, text);
    }

    /// The body of the stored file `name` when it was written for `exe_path` with the same
    /// size and time, reporting whether it is within the TTL (`.fresh`) or expired (`.stale`).
    /// Owned by `gpa`.
    fn read_stored_state(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        name: []const u8,
        exe_path: []const u8,
    ) Allocator.Error!StoredState {
        if (self.store_dir.len == 0 or self.stored_skip) return .missing;
        const stamp = FileStamp.of(io, exe_path) orelse return .missing;
        const path = try std.fs.path.join(self.gpa, &.{ self.store_dir, name });
        defer self.gpa.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            self.gpa,
            .limited(STORED_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .missing,
        };
        defer self.gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        if (!std.mem.eql(u8, lines.next() orelse return .missing, STORED_MAGIC)) return .missing;
        const at_ms = std.fmt.parseInt(i64, lines.next() orelse return .missing, 10) catch
            return .missing;
        const size = std.fmt.parseInt(u64, lines.next() orelse return .missing, 10) catch
            return .missing;
        const mtime_ns = std.fmt.parseInt(i96, lines.next() orelse return .missing, 10) catch
            return .missing;
        if (!std.mem.eql(u8, lines.next() orelse return .missing, exe_path)) return .missing;
        if (size != stamp.size or mtime_ns != stamp.mtime_ns) return .missing;
        const age_ms = clock.wall_ms() - at_ms;
        const copy = try self.gpa.dupe(u8, lines.rest());
        if (age_ms < 0 or age_ms >= self.stored_ttl_ms) return .{ .stale = copy };
        return .{ .fresh = copy };
    }

    /// Stores `body` for `exe_path` as it is now. A failed write only logs: the next runner
    /// probes again.
    fn write_stored(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        name: []const u8,
        exe_path: []const u8,
        body: []const u8,
    ) void {
        if (self.store_dir.len == 0) return;
        self.write_stored_file(io, clock, name, exe_path, body) catch |err|
            std.log.debug("backend discovery: {s} was not stored: {t}", .{ name, err });
    }

    fn write_stored_file(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        name: []const u8,
        exe_path: []const u8,
        body: []const u8,
    ) !void {
        if (std.mem.findScalar(u8, exe_path, '\n') != null) return;
        const stamp = FileStamp.of(io, exe_path) orelse return;
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try out.writer.print("{s}\n{d}\n{d}\n{d}\n{s}\n", .{
            STORED_MAGIC,
            clock.wall_ms(),
            stamp.size,
            stamp.mtime_ns,
            exe_path,
        });
        try out.writer.writeAll(body);
        try std.Io.Dir.cwd().createDirPath(io, self.store_dir);
        var folder = try std.Io.Dir.cwd().openDir(io, self.store_dir, .{});
        defer folder.close(io);
        var atomic = try folder.createFileAtomic(io, name, .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, out.written());
        try atomic.replace(io);
    }

    /// The stored version of `desc` at `exe_path` with freshness state.
    fn stored_version_state(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        desc: *const Descriptor,
        exe_path: []const u8,
    ) Allocator.Error!StoredVersion {
        var name_buffer: [128]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "discovery-{s}", .{desc.id}) catch
            return .missing;
        const stored = try self.read_stored_state(io, clock, name, exe_path);
        defer stored.deinit(self.gpa);
        return switch (stored) {
            .fresh => |body| if (Semver.parse(body)) |v| .{ .fresh = v } else .missing,
            .stale => |body| if (Semver.parse(body)) |v| .{ .stale = v } else .missing,
            .missing => .missing,
        };
    }

    fn store_version(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        desc: *const Descriptor,
        exe_path: []const u8,
        version: Semver,
    ) void {
        var name_buffer: [128]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "discovery-{s}", .{desc.id}) catch return;
        var body_buffer: [48]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buffer, "{d}.{d}.{d}\n", .{
            version.major,
            version.minor,
            version.patch,
        }) catch return;
        self.write_stored(io, clock, name, exe_path, body);
    }

    /// Returns the cached discovery result for `desc.id`, running discovery and the sandboxed
    /// version probe only on the first call for that id.
    pub fn discover(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        guard: *const Guard,
        accepted: Capabilities,
        desc: *const Descriptor,
        environ: *const std.process.Environ.Map,
        override_path: ?[]const u8,
    ) Allocator.Error!DiscoveryResult {
        return self.discover_with_policy(
            io,
            clock,
            guard,
            accepted,
            desc,
            environ,
            override_path,
            .blocking,
        );
    }

    /// Like `discover`, with an explicit freshness policy: `.prefer_cached` serves a stale
    /// stored version for the exact same executable stamp immediately and sets `stale_probes`.
    pub fn discover_with_policy(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        guard: *const Guard,
        accepted: Capabilities,
        desc: *const Descriptor,
        environ: *const std.process.Environ.Map,
        override_path: ?[]const u8,
        policy: DiscoverPolicy,
    ) Allocator.Error!DiscoveryResult {
        if (self.entries.get(desc.id)) |cached| return cached;

        const exe_opt = try find_executable(self.gpa, io, desc, environ, override_path);
        const result: DiscoveryResult = if (exe_opt) |exe_path| blk: {
            errdefer self.gpa.free(exe_path);
            const cached_ver = try self.stored_version_state(io, clock, desc, exe_path);
            var probed: ProbeOutcome = switch (cached_ver) {
                .fresh => |v| .{ .ok = v },
                .stale => |v| switch (policy) {
                    .prefer_cached => stale: {
                        self.stale_probes = true;
                        break :stale .{ .ok = v };
                    },
                    .blocking => try self.run_version_probe(
                        io,
                        clock,
                        guard,
                        accepted,
                        desc,
                        exe_path,
                        environ,
                    ),
                },
                .missing => try self.run_version_probe(
                    io,
                    clock,
                    guard,
                    accepted,
                    desc,
                    exe_path,
                    environ,
                ),
            };
            switch (probed) {
                .ok => |found| {
                    if (!found.at_least(desc.min_version)) {
                        const msg = try format_too_old(self.gpa, desc, found);
                        break :blk .{ .too_old = .{
                            .exe_path = exe_path,
                            .found = found,
                            .min = desc.min_version,
                            .message = msg,
                        } };
                    }
                    break :blk .{ .ready = .{
                        .exe_path = exe_path,
                        .version = found,
                    } };
                },
                .timed_out => {
                    const msg = try std.fmt.allocPrint(
                        self.gpa,
                        "{s}: version probe timed out",
                        .{desc.product},
                    );
                    break :blk .{ .probe_failed = .{
                        .exe_path = exe_path,
                        .message = msg,
                    } };
                },
                .failed => |msg| {
                    // Ownership of `msg` transfers into `result`.
                    probed = undefined;
                    break :blk .{ .probe_failed = .{
                        .exe_path = exe_path,
                        .message = msg,
                    } };
                },
            }
        } else .{
            .not_found = .{
                .message = try format_not_found(self.gpa, desc),
            },
        };

        var owned = result;
        errdefer owned.deinit_owned(self.gpa);
        const key = try self.gpa.dupe(u8, desc.id);
        errdefer self.gpa.free(key);
        try self.entries.put(self.gpa, key, owned);
        return owned;
    }
    fn run_version_probe(
        self: *DiscoveryCache,
        io: std.Io,
        clock: Clock,
        guard: *const Guard,
        accepted: Capabilities,
        desc: *const Descriptor,
        exe_path: []const u8,
        environ: *const std.process.Environ.Map,
    ) Allocator.Error!ProbeOutcome {
        self.probes_run += 1;
        const outcome = try probe_version(
            self.gpa,
            io,
            clock,
            guard,
            accepted,
            exe_path,
            desc,
            environ,
            self.probe_timeout_ns,
        );
        switch (outcome) {
            .ok => |found| self.store_version(io, clock, desc, exe_path, found),
            .timed_out, .failed => {},
        }
        return outcome;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;
const FakeClock = @import("../clock.zig").FakeClock;

fn sample_descriptor() Descriptor {
    return .{
        .id = "sample-agent",
        .product = "Sample Agent",
        .exe_names = &.{"sample-agent"},
        .exe_paths = &.{"$HOME/.local/bin/sample-agent"},
        .version_args = &.{"--version"},
        .min_version = .{ .major = 1, .minor = 5, .patch = 20 },
        .wire = .acp,
        .files = &.{
            .{ .path = "config/agents/ymir.md", .template = .agy_agent_md },
            .{ .path = "config/mcp_config.json", .template = .agy_mcp_config_json },
        },
        .argv = &.{
            .{ .tokens = &.{ "acp", "--dir", "{folder_rel_home}" } },
            .{ .tokens = &.{ "--effort", "{effort}" }, .optional = true },
            .{ .tokens = &.{ "--resume", "{resume}" }, .optional = true },
        },
        .env_drop = &.{"TMPDIR"},
        .env_drop_prefix = &.{"SAMPLE_"},
        .env_set = &.{.{ .key = "DISABLE_TELEMETRY", .value = "1" }},
        .tool_name = "mcp_ymir_codemode",
        .inert_tools = &.{"manage_task"},
        .levels = &.{ "low", "high" },
        .level_config = "thought_level",
        .window_default = 200_000,
        .login_hint = "sample-agent login",
        .rules_place = .system,
        .call_filters = &.{ .inline_python, .lua_hint },
        .max_children = 4,
        .sandbox_trees = &.{"~/.sample"},
        .levers = Levers.ALL,
    };
}

/// Writes an executable fake binary script in `dir` at `name` and returns its absolute path.
/// Only used inside tests under a temporary directory; never added to the repository.
fn write_fake_exe(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    body: []const u8,
) ![:0]u8 {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var f = try dir.createFile(io, name, .{ .permissions = .fromMode(0o755) });
    defer f.close(io);
    try f.writeStreamingAll(io, body);
    const full = try dir.realPathFileAlloc(io, name, gpa);
    return full;
}

// no reference test: `git grep -n "backend_descriptor\|Semver" a0301b53d` finds nothing; layer 0
// descriptor validation is new for the general agent-backend library.
test "backend_descriptor: validation accepts valid rules and names bad fields" {
    var diag: Validation = .{};
    const valid = sample_descriptor();
    try validate(&valid, &diag);

    // Bad id
    {
        var d = valid;
        d.id = "../escape";
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("id", diag.field);
    }
    // Empty tool_name
    {
        var d = valid;
        d.tool_name = "";
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("tool_name", diag.field);
    }
    // Unknown placeholder
    {
        var d = valid;
        d.argv = &.{.{ .tokens = &.{ "--flag", "{not_a_placeholder}" } }};
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("argv", diag.field);
    }
    // Unclosed placeholder
    {
        var d = valid;
        d.argv = &.{.{ .tokens = &.{"{folder"} }};
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("argv", diag.field);
    }
    // Stray closing brace
    {
        var d = valid;
        d.argv = &.{.{ .tokens = &.{"folder}"} }};
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("argv", diag.field);
    }
    // Optional group with no placeholder
    {
        var d = valid;
        d.argv = &.{.{ .tokens = &.{"--flag"}, .optional = true }};
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("argv", diag.field);
    }
    // File path escapes session folder (.., absolute, duplicate)
    for ([_][]const u8{ "../secret", "/etc/passwd", "a/../b", "a//b", "C:foo", "a\\b", "" }) |bad| {
        var d = valid;
        d.files = &.{.{ .path = bad, .template = .mcp_json }};
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("files", diag.field);
    }
    {
        var d = valid;
        d.files = &.{
            .{ .path = "mcp.json", .template = .mcp_json },
            .{ .path = "mcp.json", .template = .system_md },
        };
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("files", diag.field);
    }
    // Missing each required lever names the lever field
    {
        var d = valid;
        d.levers.builtins_off = false;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("levers.builtins_off", diag.field);
        var buf: [256]u8 = undefined;
        const msg = try diag.format_buf(&buf, d.id);
        try testing.expect(std.mem.find(u8, msg, "levers.builtins_off") != null);
    }
    {
        var d = valid;
        d.levers.mcp_only = false;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("levers.mcp_only", diag.field);
    }
    {
        var d = valid;
        d.levers.system_replaced = false;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("levers.system_replaced", diag.field);
    }
    {
        var d = valid;
        d.levers.user_config_excluded = false;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("levers.user_config_excluded", diag.field);
    }
    {
        var d = valid;
        d.levers.tools_direct = false;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("levers.tools_direct", diag.field);
    }
    {
        var d = valid;
        d.levers.own_login = false;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("levers.own_login", diag.field);
    }
    // Empty login_hint, window_default, max_children, env_drop key with '='
    {
        var d = valid;
        d.login_hint = "";
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("login_hint", diag.field);
    }
    {
        var d = valid;
        d.window_default = 0;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("window_default", diag.field);
    }
    {
        var d = valid;
        d.max_children = 0;
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("max_children", diag.field);
    }
    {
        var d = valid;
        d.env_drop = &.{"BAD=KEY"};
        try testing.expectError(error.InvalidDescriptor, validate(&d, &diag));
        try testing.expectEqualStrings("env_drop", diag.field);
    }
}

// no reference test: `git grep -n "resolve_argv\|PlaceholderValues" a0301b53d` finds nothing;
// argv template resolution is new for layer 0 descriptors.
test "backend_descriptor: semver parsing, ordering and argv placeholder resolution" {
    try testing.expectEqual(
        Semver{ .major = 2, .minor = 1, .patch = 332 },
        Semver.parse("2.1.332 (Claude Code)\n").?,
    );
    try testing.expectEqual(
        Semver{ .major = 1, .minor = 5, .patch = 20 },
        Semver.parse("agy version v1.5.20-rc1\n").?,
    );
    try testing.expect(Semver.parse("no version here") == null);
    try testing.expect(Semver.parse("1.2") == null);
    try testing.expect(Semver.parse("1.2.3.4") == null);

    const v1520: Semver = .{ .major = 1, .minor = 5, .patch = 20 };
    const v1519: Semver = .{ .major = 1, .minor = 5, .patch = 19 };
    const v160: Semver = .{ .major = 1, .minor = 6, .patch = 0 };
    try testing.expect(v1520.at_least(v1520));
    try testing.expect(!v1519.at_least(v1520));
    try testing.expect(v160.at_least(v1520));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = sample_descriptor();
    const argv = try resolve_argv(arena_state.allocator(), "/usr/bin/agy", &d, .{
        .folder_rel_home = ".ymir/backends/antigravity/s1",
        .effort = "high",
        .@"resume" = "",
    });
    // `--effort high` kept; `--resume` dropped because its placeholder is empty.
    try testing.expectEqual(@as(usize, 6), argv.len);
    try testing.expectEqualStrings("/usr/bin/agy", argv[0]);
    try testing.expectEqualStrings("acp", argv[1]);
    try testing.expectEqualStrings("--dir", argv[2]);
    try testing.expectEqualStrings(".ymir/backends/antigravity/s1", argv[3]);
    try testing.expectEqualStrings("--effort", argv[4]);
    try testing.expectEqualStrings("high", argv[5]);
}

// no reference test: `git grep -n "DiscoveryCache\|find_executable" a0301b53d` finds nothing;
// executable discovery with exe_paths-then-PATH precedence is new for layer 0.
test "backend_descriptor: discovery prefers exe_paths over PATH and caches version probes" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.local/bin");
    try tmp.dir.createDirPath(io, "path_bin");
    const home_dir = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home_dir);
    const local_bin_dir = try tmp.dir.openDir(io, "home/.local/bin", .{});
    defer local_bin_dir.close(io);
    const path_bin_dir = try tmp.dir.openDir(io, "path_bin", .{});
    defer path_bin_dir.close(io);

    const fixed_exe = try write_fake_exe(
        gpa,
        io,
        local_bin_dir,
        "sample-agent",
        "#!/bin/sh\necho 'sample-agent 1.5.25'\n",
    );
    defer gpa.free(fixed_exe);
    const path_exe = try write_fake_exe(
        gpa,
        io,
        path_bin_dir,
        "sample-agent",
        "#!/bin/sh\necho 'sample-agent 1.5.20'\n",
    );
    defer gpa.free(path_exe);
    const path_bin_path = try tmp.dir.realPathFileAlloc(io, "path_bin", gpa);
    defer gpa.free(path_bin_path);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", home_dir);
    try env.put("PATH", path_bin_path);

    const desc = sample_descriptor();
    var clock: SystemClock = .init(io);
    const guard = guard_module.detect(gpa, io, guard_module.Kind.native());
    var cache: DiscoveryCache = .init(gpa);
    defer cache.deinit();

    // First call: exe_paths ($HOME/.local/bin/sample-agent) wins over PATH, version 1.5.25.
    const r1 = try cache.discover(io, clock.clock(), &guard, .full, &desc, &env, null);
    try testing.expect(r1.is_offered());
    try testing.expectEqualStrings(fixed_exe, r1.ready.exe_path);
    try testing.expectEqual(Semver{ .major = 1, .minor = 5, .patch = 25 }, r1.ready.version);
    try testing.expectEqual(@as(u32, 1), cache.probes_run);

    // Second call on the same cache: returns cached result without probing again.
    const r2 = try cache.discover(io, clock.clock(), &guard, .full, &desc, &env, null);
    try testing.expect(r2.is_offered());
    try testing.expectEqualStrings(fixed_exe, r2.ready.exe_path);
    try testing.expectEqual(@as(u32, 1), cache.probes_run);

    // When fixed exe is absent, PATH lookup finds path_bin/sample-agent (1.5.20).
    var desc_path_only = desc;
    desc_path_only.id = "sample-path-only";
    desc_path_only.exe_paths = &.{"$HOME/.local/bin/does-not-exist"};
    const r3 = try cache.discover(io, clock.clock(), &guard, .full, &desc_path_only, &env, null);
    try testing.expect(r3.is_offered());
    try testing.expectEqualStrings(path_exe, r3.ready.exe_path);
    try testing.expectEqual(Semver{ .major = 1, .minor = 5, .patch = 20 }, r3.ready.version);
    try testing.expectEqual(@as(u32, 2), cache.probes_run);
}

// no reference test: `git grep -n "is older than\|is not installed" a0301b53d` finds nothing;
// layer 0 below-minimum and missing refusal messages are new in P8.
test "backend_descriptor: below-minimum version, missing executable and probe timeout refusals" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const bin_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(bin_path);
    const old_exe = try write_fake_exe(
        gpa,
        io,
        tmp.dir,
        "old-agent",
        "#!/bin/sh\necho 'old-agent 1.4.1'\n",
    );
    defer gpa.free(old_exe);
    const slow_exe = try write_fake_exe(
        gpa,
        io,
        tmp.dir,
        "slow-agent",
        "#!/bin/sh\n/bin/sleep 5\necho '1.5.20'\n",
    );
    defer gpa.free(slow_exe);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", bin_path);

    var clock: SystemClock = .init(io);
    const guard = guard_module.detect(gpa, io, guard_module.Kind.native());
    var cache: DiscoveryCache = .init(gpa);
    defer cache.deinit();

    // Below minimum version: refused with exact message.
    var old_desc = sample_descriptor();
    old_desc.id = "old-agent";
    old_desc.product = "Antigravity";
    old_desc.exe_paths = &.{};
    old_desc.exe_names = &.{"old-agent"};
    const r_old = try cache.discover(io, clock.clock(), &guard, .full, &old_desc, &env, null);
    try testing.expect(!r_old.is_offered());
    try testing.expectEqualStrings(
        "Antigravity 1.4.1 is older than 1.5.20; update it",
        r_old.error_message().?,
    );

    // Missing executable: refused with exact message naming login_hint, no probe run.
    const probes_before = cache.probes_run;
    var missing_desc = sample_descriptor();
    missing_desc.id = "missing-agent";
    missing_desc.product = "Claude Code";
    missing_desc.login_hint = "claude auth login";
    missing_desc.exe_paths = &.{};
    missing_desc.exe_names = &.{"definitely-not-installed-xyz"};
    const r_miss = try cache.discover(io, clock.clock(), &guard, .full, &missing_desc, &env, null);
    try testing.expect(!r_miss.is_offered());
    try testing.expectEqual(probes_before, cache.probes_run);
    try testing.expectEqualStrings(
        "Claude Code is not installed; install it and sign in (claude auth login)",
        r_miss.error_message().?,
    );

    // Version probe timeout enforced.
    cache.probe_timeout_ns = 150 * std.time.ns_per_ms;
    var slow_desc = sample_descriptor();
    slow_desc.id = "slow-agent";
    slow_desc.exe_paths = &.{};
    slow_desc.exe_names = &.{"slow-agent"};
    const r_slow = try cache.discover(io, clock.clock(), &guard, .full, &slow_desc, &env, null);
    try testing.expect(!r_slow.is_offered());
    try testing.expectEqualStrings(
        "Sample Agent: version probe timed out",
        r_slow.error_message().?,
    );
}

// no reference test: `git grep -n "LoopExists" a0301b53d` finds nothing;
// Zig runner threads own a Loop, so version probing during session model/list must not create one.
test "backend_descriptor: discovery succeeds while current thread already owns a Loop" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const Loop = @import("../loop/loop.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const bin_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(bin_path);
    const exe = try write_fake_exe(
        gpa,
        io,
        tmp.dir,
        "loop-agent",
        "#!/bin/sh\necho 'loop-agent 1.5.21'\n",
    );
    defer gpa.free(exe);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", bin_path);

    var clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();

    const guard = guard_module.detect(gpa, io, guard_module.Kind.native());
    var cache: DiscoveryCache = .init(gpa);
    defer cache.deinit();

    var desc = sample_descriptor();
    desc.id = "loop-agent";
    desc.exe_paths = &.{};
    desc.exe_names = &.{"loop-agent"};
    const found = try cache.discover(io, clock.clock(), &guard, .full, &desc, &env, null);
    try testing.expect(found.is_offered());
    try testing.expectEqual(Semver{ .major = 1, .minor = 5, .patch = 21 }, found.ready.version);
}

test "backend_descriptor: stored discovery lasts until the TTL, a file change or a refresh" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "store");
    const bin_dir = try tmp.dir.openDir(io, "bin", .{});
    defer bin_dir.close(io);
    const exe = try write_fake_exe(gpa, io, bin_dir, "sample-agent", "#!/bin/sh\necho 1.5.25\n");
    defer gpa.free(exe);
    const store_dir = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store_dir);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const desc = sample_descriptor();
    const guard = guard_module.detect(gpa, io, guard_module.Kind.native());
    var fake: FakeClock = .{ .wall = 1_000_000 };
    const clock = fake.clock();

    const Probe = struct {
        fn run(
            store: []const u8,
            c: Clock,
            g: *const Guard,
            d: *const Descriptor,
            e: *const std.process.Environ.Map,
            path: []const u8,
            want: Semver,
        ) !u32 {
            var cache: DiscoveryCache = .init(testing.allocator);
            defer cache.deinit();
            cache.store_dir = store;
            const found = try cache.discover(testing.io, c, g, .full, d, e, path);
            try testing.expectEqual(want, found.ready.version);
            return cache.probes_run;
        }
    };
    const v1525: Semver = .{ .major = 1, .minor = 5, .patch = 25 };
    // The first cache probes and stores; a new cache reads the stored version.
    try testing.expectEqual(1, try Probe.run(store_dir, clock, &guard, &desc, &env, exe, v1525));
    try testing.expectEqual(0, try Probe.run(store_dir, clock, &guard, &desc, &env, exe, v1525));
    // After the TTL the stored version is old: the next cache probes again.
    fake.set_wall_ms(1_000_000 + STORED_TTL_MS);
    try testing.expectEqual(1, try Probe.run(store_dir, clock, &guard, &desc, &env, exe, v1525));
    try testing.expectEqual(0, try Probe.run(store_dir, clock, &guard, &desc, &env, exe, v1525));
    // A changed executable is probed again, within the TTL.
    var changed = try bin_dir.createFile(io, "sample-agent", .{ .permissions = .fromMode(0o755) });
    try changed.writeStreamingAll(io, "#!/bin/sh\necho 'sample-agent 1.5.30'\n");
    changed.close(io);
    const v1530: Semver = .{ .major = 1, .minor = 5, .patch = 30 };
    try testing.expectEqual(1, try Probe.run(store_dir, clock, &guard, &desc, &env, exe, v1530));
    // A refresh does not read the stored version and stores the new probe.
    {
        var cache: DiscoveryCache = .init(gpa);
        defer cache.deinit();
        cache.store_dir = store_dir;
        _ = try cache.discover(io, clock, &guard, .full, &desc, &env, exe);
        try testing.expectEqual(0, cache.probes_run);
        cache.refresh();
        const again = try cache.discover(io, clock, &guard, .full, &desc, &env, exe);
        try testing.expectEqual(v1530, again.ready.version);
        try testing.expectEqual(1, cache.probes_run);
    }
    // Memory only: no store folder, every new cache probes.
    {
        var cache: DiscoveryCache = .init(gpa);
        defer cache.deinit();
        _ = try cache.discover(io, clock, &guard, .full, &desc, &env, exe);
        try testing.expectEqual(1, cache.probes_run);
    }

    // The model list: stored for one executable, not for another, and old after the TTL.
    var cache: DiscoveryCache = .init(gpa);
    defer cache.deinit();
    cache.store_dir = store_dir;
    cache.store_models(io, clock, exe, "m1\tModel 1\n");
    const stored = (try cache.stored_models(io, clock, exe)).?;
    defer gpa.free(stored);
    try testing.expectEqualStrings("m1\tModel 1\n", stored);
    try testing.expect(try cache.stored_models(io, clock, "/usr/bin/true") == null);
    fake.set_wall_ms(1_000_000 + 2 * STORED_TTL_MS);
    try testing.expect(try cache.stored_models(io, clock, exe) == null);
}

test "backend_descriptor: prefer_cached serves stale probe and models without spawning" {
    // skip: POSIX fake shell executable script.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const guard = guard_module.detect(arena, io, guard_module.Kind.native());
    const desc = sample_descriptor();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const exe = try write_fake_exe(gpa, io, tmp.dir, "fake-cli", "#!/bin/sh\necho 1.5.30\n");
    defer gpa.free(exe);

    var fake: FakeClock = .{ .wall = 1_000_000 };
    const clock = fake.clock();
    {
        var seed: DiscoveryCache = .init(gpa);
        defer seed.deinit();
        seed.store_dir = store_dir;
        _ = try seed.discover(io, clock, &guard, .full, &desc, &env, exe);
        seed.store_models(io, clock, exe, "m1\tModel 1\n");
        try testing.expectEqual(@as(u32, 1), seed.probes_run);
    }

    // Advance past STORED_TTL_MS: prefer_cached serves stale probe & models with 0 spawns.
    fake.set_wall_ms(1_000_000 + 2 * STORED_TTL_MS);
    var cache: DiscoveryCache = .init(gpa);
    defer cache.deinit();
    cache.store_dir = store_dir;
    const res = try cache.discover_with_policy(
        io,
        clock,
        &guard,
        .full,
        &desc,
        &env,
        exe,
        .prefer_cached,
    );
    try testing.expectEqual(@as(u32, 0), cache.probes_run);
    try testing.expect(cache.stale_probes);
    try testing.expectEqual(Semver{ .major = 1, .minor = 5, .patch = 30 }, res.ready.version);
    const stored = try cache.stored_models_state(io, clock, exe);
    defer stored.deinit(gpa);
    try testing.expect(stored == .stale);
    try testing.expectEqualStrings("m1\tModel 1\n", stored.stale);
}
