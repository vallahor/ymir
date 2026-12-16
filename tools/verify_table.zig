//! The verification table: what a lane runs to prove a change, by area of the tree.
//!
//!   verify_table               every area
//!   verify_table BASE          the areas that `git diff BASE...HEAD` touches
//!   verify_table --json [BASE] one JSON object with areas, filters, contracts, steps and review
//!
//! Each row comes from the tree, so it cannot go stale: the test steps are what
//! tools/test_impact.zig selects for the area's folder, and the filters are the name prefixes of
//! the tests in its files. A contract is a test that compares model-visible bytes with a stored
//! text; a change to a server area can break it from another folder, so the area lists it.
//! Exit 0; 1 when a contract filter matches no test (a renamed test left a dead filter); 2 on a
//! usage error.
const std = @import("std");
const impact = @import("test_impact.zig");
const text_detect = @import("text_detect.zig");
const doc_check = @import("gate/doc_check.zig");
const gate_common = @import("gate/common.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const DOC_CHECK_STEP = "zig build doc_check";
const DOCS_FOLDER = "docs";

const Contract = enum { model_request, codemode_script };
const Contracts = std.EnumSet(Contract);

const CONTRACT_FILTERS = std.enums.EnumArray(Contract, []const u8).init(.{
    .model_request = "bench request: ",
    .codemode_script = "the recorded scripts give the recorded text and calls",
});

/// Tool texts, hints and refusals of these areas are part of the model request.
const SERVER_TEXT: Contracts = .initMany(&.{ .model_request, .codemode_script });

const Area = struct {
    name: []const u8,
    folder: []const u8,
    contracts: Contracts = .empty,
};

const AREAS = [_]Area{
    .{ .name = "server codemode", .folder = "server/src/codemode", .contracts = SERVER_TEXT },
    .{ .name = "harness", .folder = "server/src/harness", .contracts = SERVER_TEXT },
    .{ .name = "subagents", .folder = "server/src/subagent", .contracts = SERVER_TEXT },
    .{ .name = "runner text", .folder = "server/src/runner", .contracts = SERVER_TEXT },
    .{ .name = "policy", .folder = "server/src/policy" },
    .{ .name = "sandbox", .folder = "server/src/sandbox" },
    .{ .name = "wire", .folder = "server/src/wire" },

    .{ .name = "build/tools", .folder = "tools" },
};

pub const ReviewClass = enum {
    policy,
    sandbox,
    trust,
    credential,
    consent,
    data_removal,
};

pub const MatchKind = enum {
    prefix,
    exact,
};

pub const ReviewRule = struct {
    match: MatchKind,
    path: []const u8,
    class: ReviewClass,
};

/// Paths that require an independent review before merge.
pub const REVIEW_RULES = [_]ReviewRule{
    // Policy enforcement, hardening and secret masking.
    .{ .match = .prefix, .path = "server/src/policy/", .class = .policy },
    .{ .match = .exact, .path = "server/src/policy_portability_observe.zig", .class = .policy },
    .{ .match = .exact, .path = "server/src/policy_portability_test.zig", .class = .policy },
    .{ .match = .exact, .path = "server/src/platform/secrets.zig", .class = .policy },
    .{ .match = .exact, .path = "server/src/platform/harden.zig", .class = .policy },
    .{ .match = .exact, .path = "server/src/agent/secret_mask.zig", .class = .policy },
    // Sandbox profiles and network guards.
    .{ .match = .prefix, .path = "server/src/sandbox/", .class = .sandbox },
    // Workspace trust roots and private store ownership checks.
    .{ .match = .exact, .path = "server/src/settings/trust.zig", .class = .trust },
    .{ .match = .exact, .path = "server/src/store/private.zig", .class = .trust },
    .{ .match = .exact, .path = "server/src/store/private_windows.zig", .class = .trust },
    .{ .match = .exact, .path = "shared/safe_root.zig", .class = .trust },
    // Credentials, logins, provider keys and pool auth.
    .{ .match = .exact, .path = "server/src/providers/credential_pool.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/agent/login.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/runner/provider_keys.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/runner/env_file.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/runner/chatgpt_login.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/runner/chatgpt_signin.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/runner/claude_login.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/runner/codex_login.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/host/pool_settings.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/host/provider_settings.zig", .class = .credential },
    .{ .match = .exact, .path = "server/src/cli/pool_cli.zig", .class = .credential },
    // Plugin and MCP user consent stores and CLI/host routes.
    .{ .match = .exact, .path = "server/src/plugin/consent.zig", .class = .consent },
    .{ .match = .exact, .path = "server/src/plugin/cli.zig", .class = .consent },
    .{ .match = .exact, .path = "server/src/plugin/check.zig", .class = .consent },
    .{ .match = .exact, .path = "server/src/mcp/config.zig", .class = .consent },
    .{ .match = .exact, .path = "server/src/mcp/cli.zig", .class = .consent },
    .{ .match = .exact, .path = "server/src/host/plugin_settings.zig", .class = .consent },
    // Worktree cleanup, artifact deletion, retention and housekeeping.
    .{ .match = .exact, .path = "server/src/subagent/cleanup.zig", .class = .data_removal },
    .{
        .match = .exact,
        .path = "server/src/subagent/cleanup_artifacts.zig",
        .class = .data_removal,
    },
    .{ .match = .exact, .path = "server/src/subagent/retention.zig", .class = .data_removal },
    .{ .match = .exact, .path = "server/src/subagent/housekeeping.zig", .class = .data_removal },
};

pub const ReviewReason = struct {
    path: []const u8,
    class: ReviewClass,
};

pub const ReviewSummary = struct {
    required: bool,
    reasons: []const ReviewReason,
};

const SOURCE_BYTES_MAX = 16 * 1024 * 1024;
const ENTRY_COUNT_MAX = 100_000;
const NAMES_BYTES_MAX = 1_000_000;
const GIT_SECONDS_MAX = 120;
/// A prefix is the text before the first colon of a test name, when it is this short.
const PREFIX_BYTES_MAX = 40;
const FILTERS_SHOWN = 8;

const Prefix = struct {
    name: []const u8,
    count: u32,

    fn before(_: void, a: Prefix, b: Prefix) bool {
        if (a.count != b.count) return a.count > b.count;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

const Scan = struct {
    tests: u32 = 0,
    prefixes: std.StringHashMapUnmanaged(u32) = .empty,
};

pub const AreaTable = struct {
    scans: [AREAS.len]Scan,
    found: Contracts,
    doc_cited: std.StringHashMapUnmanaged(void) = .empty,
};

const Format = enum { text, json };

const Options = struct {
    format: Format = .text,
    base: ?[]const u8 = null,
};

pub const JsonArea = struct {
    name: []const u8,
    folder: []const u8,
    tests: u32,
    filters: []const []const u8,
    contracts: []const []const u8,
};

pub const ExtraFilter = text_detect.ExtraFilter;
pub const detect_extra_filters_range = text_detect.detect_extra_filters_range;

pub const JsonPlan = struct {
    base: ?[]const u8 = null,
    areas: []const JsonArea,
    filters: []const []const u8,
    contracts: []const []const u8,
    review: ReviewSummary,
    extra_filters: []const ExtraFilter = &.{},
    steps: []const []const u8 = &.{},
};

const Flag = enum { @"--json" };

pub fn classify_path(path: []const u8) ?ReviewClass {
    for (REVIEW_RULES) |rule| {
        const matched = switch (rule.match) {
            .prefix => std.mem.startsWith(u8, path, rule.path),
            .exact => std.mem.eql(u8, path, rule.path),
        };
        if (matched) return rule.class;
    }
    return null;
}

pub fn classify_paths(
    arena: Allocator,
    paths: []const []const u8,
) Allocator.Error!ReviewSummary {
    var reasons: std.ArrayList(ReviewReason) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (paths) |path| {
        const class = classify_path(path) orelse continue;
        const gop = try seen.getOrPut(arena, path);
        if (gop.found_existing) continue;
        try reasons.append(arena, .{
            .path = try arena.dupe(u8, path),
            .class = class,
        });
    }
    return .{
        .required = reasons.items.len > 0,
        .reasons = reasons.items,
    };
}

fn split_nul_names(arena: Allocator, names: []const u8) Allocator.Error![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, names, 0);
    while (it.next()) |name| try paths.append(arena, name);
    return paths.items;
}

fn parse_args(args: []const []const u8) ?Options {
    var opts: Options = .{};
    var saw_json = false;
    for (args[1..]) |arg| {
        if (arg.len == 0) return null;
        if (std.meta.stringToEnum(Flag, arg)) |flag| switch (flag) {
            .@"--json" => {
                if (saw_json) return null;
                saw_json = true;
                opts.format = .json;
                continue;
            },
        };
        if (arg[0] == '-') return null;
        if (opts.base != null) return null;
        opts.base = arg;
    }
    return opts;
}

fn sorted_prefixes(arena: Allocator, scan: Scan) ![]const Prefix {
    var prefixes: std.ArrayList(Prefix) = .empty;
    var it = scan.prefixes.iterator();
    while (it.next()) |entry| {
        try prefixes.append(arena, .{ .name = entry.key_ptr.*, .count = entry.value_ptr.* });
    }
    std.mem.sort(Prefix, prefixes.items, {}, Prefix.before);
    return prefixes.items[0..@min(prefixes.items.len, FILTERS_SHOWN)];
}

fn make_json_area(arena: Allocator, area: Area, scan: Scan) !JsonArea {
    const shown = try sorted_prefixes(arena, scan);
    const filters = try arena.alloc([]const u8, shown.len);
    for (shown, filters) |prefix, *slot| slot.* = prefix.name;
    var contracts: std.ArrayList([]const u8) = .empty;
    var contract_it = area.contracts.iterator();
    while (contract_it.next()) |contract| {
        try contracts.append(arena, CONTRACT_FILTERS.get(contract));
    }
    return .{
        .name = area.name,
        .folder = area.folder,
        .tests = scan.tests,
        .filters = filters,
        .contracts = contracts.items,
    };
}

fn append_unique(
    arena: Allocator,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList([]const u8),
    items: []const []const u8,
) !void {
    for (items) |item| {
        const gop = try seen.getOrPut(arena, item);
        if (!gop.found_existing) try out.append(arena, item);
    }
}

fn build_json_plan(
    arena: Allocator,
    base: ?[]const u8,
    areas: []const JsonArea,
    review: ReviewSummary,
    extra_filters: []const ExtraFilter,
    steps: []const []const u8,
) Allocator.Error!JsonPlan {
    var all_filters: std.ArrayList([]const u8) = .empty;
    var seen_filters: std.StringHashMapUnmanaged(void) = .empty;
    var all_contracts: std.ArrayList([]const u8) = .empty;
    var seen_contracts: std.StringHashMapUnmanaged(void) = .empty;
    for (areas) |area| {
        try append_unique(arena, &seen_filters, &all_filters, area.filters);
        try append_unique(arena, &seen_contracts, &all_contracts, area.contracts);
    }
    for (extra_filters) |extra| {
        try append_unique(arena, &seen_filters, &all_filters, &.{extra.filter});
    }
    return .{
        .base = base,
        .areas = areas,
        .filters = all_filters.items,
        .contracts = all_contracts.items,
        .review = review,
        .extra_filters = extra_filters,
        .steps = steps,
    };
}

fn write_json(
    arena: Allocator,
    out: *Io.Writer,
    base: ?[]const u8,
    areas: []const JsonArea,
    review: ReviewSummary,
    extra_filters: []const ExtraFilter,
    steps: []const []const u8,
) !void {
    const payload = try build_json_plan(arena, base, areas, review, extra_filters, steps);
    const encoded = try std.json.Stringify.valueAlloc(
        arena,
        payload,
        .{ .emit_null_optional_fields = false },
    );
    try out.writeAll(encoded);
    try out.writeByte('\n');
}

fn write_review_text(out: *Io.Writer, review: ReviewSummary) !void {
    if (!review.required) {
        try out.writeAll("review: not required\n");
        return;
    }
    try out.writeAll("review: required (");
    for (review.reasons, 0..) |reason, idx| {
        if (idx > 0) try out.writeAll(", ");
        try out.print("{t}: {s}", .{ reason.class, reason.path });
    }
    try out.writeAll(")\n");
}

/// The name of the test that a source line declares.
fn test_name(line: []const u8) ?[]const u8 {
    const open = "test \"";
    if (!std.mem.startsWith(u8, line, open)) return null;
    const rest = line[open.len..];
    const end = std.mem.findLast(u8, rest, "\"") orelse return null;
    return rest[0..end];
}

fn name_prefix(name: []const u8) ?[]const u8 {
    const at = std.mem.findScalar(u8, name, ':') orelse return null;
    if (at == 0 or at > PREFIX_BYTES_MAX) return null;
    return name[0..at];
}

fn path_in_folder(path: []const u8, folder: []const u8) bool {
    return path.len > folder.len and path[folder.len] == '/' and
        std.mem.startsWith(u8, path, folder);
}

/// True when a changed path (a NUL-separated list) is inside the folder.
fn touches(names: []const u8, folder: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, names, 0);
    while (it.next()) |name| {
        if (path_in_folder(name, folder)) return true;
    }
    return false;
}

fn touches_paths(paths: []const []const u8, folder: []const u8) bool {
    for (paths) |path| {
        if (path_in_folder(path, folder)) return true;
    }
    return false;
}

/// Resolves `rel` against repo-relative `base_dir`, normalizing `.` and `..` segments.
/// Returns null if the path escapes the repository root or resolves to empty.
fn normalize_rel_path(
    arena: Allocator,
    base_dir: []const u8,
    rel: []const u8,
) Allocator.Error!?[]const u8 {
    if (rel.len == 0 or rel[0] == '/') return null;
    var parts: std.ArrayList([]const u8) = .empty;
    if (base_dir.len > 0 and !(base_dir.len == 1 and base_dir[0] == '.')) {
        var base_it = std.mem.splitScalar(u8, base_dir, '/');
        while (base_it.next()) |seg| {
            if (seg.len == 0 or (seg.len == 1 and seg[0] == '.')) continue;
            if (seg.len == 2 and seg[0] == '.' and seg[1] == '.') {
                if (parts.items.len == 0) return null;
                _ = parts.pop();
                continue;
            }
            try parts.append(arena, seg);
        }
    }
    var rel_it = std.mem.splitScalar(u8, rel, '/');
    while (rel_it.next()) |seg| {
        if (seg.len == 0 or (seg.len == 1 and seg[0] == '.')) continue;
        if (seg.len == 2 and seg[0] == '.' and seg[1] == '.') {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, seg);
    }
    if (parts.items.len == 0) return null;
    return try std.mem.join(arena, "/", parts.items);
}

fn record_cited_path(
    arena: Allocator,
    cited: *std.StringHashMapUnmanaged(void),
    base_dir: []const u8,
    raw: []const u8,
) Allocator.Error!void {
    const normalized = try normalize_rel_path(arena, base_dir, raw) orelse return;
    const gop = try cited.getOrPut(arena, normalized);
    if (!gop.found_existing) gop.key_ptr.* = normalized;
}

fn top_level_exists(
    arena: Allocator,
    io: Io,
    root_dir: Io.Dir,
    cache: *std.StringHashMapUnmanaged(bool),
    segment: []const u8,
) Allocator.Error!bool {
    const gop = try cache.getOrPut(arena, segment);
    if (gop.found_existing) return gop.value_ptr.*;
    gop.key_ptr.* = try arena.dupe(u8, segment);
    const present = gate_common.exists(io, root_dir, segment);
    gop.value_ptr.* = present;
    return present;
}

/// Extracts repo-relative file paths cited by a doc via links, code pointers, and cited tests,
/// matching the rules of `tools/gate/doc_check.zig`.
fn collect_doc_cited_from_text(
    arena: Allocator,
    io: Io,
    root_dir: Io.Dir,
    top_cache: *std.StringHashMapUnmanaged(bool),
    doc_path: []const u8,
    text: []const u8,
    cited: *std.StringHashMapUnmanaged(void),
) Allocator.Error!void {
    const doc_dir = gate_common.dir_name(doc_path);
    var inside_fence = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (doc_check.is_fence(line)) {
            inside_fence = !inside_fence;
            continue;
        }
        if (inside_fence) continue;

        // Markdown links: ](TARGET)
        var i: usize = 0;
        while (i + 1 < line.len) {
            if (line[i] == ']' and line[i + 1] == '(') {
                var j = i + 2;
                while (j < line.len and line[j] != ')' and !gate_common.is_space(line[j])) {
                    j += 1;
                }
                if (j > i + 2 and j < line.len and line[j] == ')') {
                    const target = line[i + 2 .. j];
                    if (!doc_check.is_url(target)) {
                        const hash = std.mem.findScalar(u8, target, '#');
                        const file = if (hash) |h| target[0..h] else target;
                        if (file.len > 0) try record_cited_path(arena, cited, doc_dir, file);
                    }
                    i = j + 1;
                    continue;
                }
            }
            i += 1;
        }

        // Code pointers (`DIR/FILE.EXT[:SYMBOL]`) and cited tests (`FILE.zig` "NAME").
        i = 0;
        while (i < line.len) {
            if (doc_check.code_span_end(line, i)) |end| {
                const token = line[i + 1 .. end];
                if (doc_check.match_pointer(token)) |pointer| {
                    const slash = std.mem.findScalar(u8, pointer.file, '/').?;
                    if (slash > 0 and try top_level_exists(
                        arena,
                        io,
                        root_dir,
                        top_cache,
                        pointer.file[0..slash],
                    )) {
                        try record_cited_path(arena, cited, ".", pointer.file);
                    }
                }
                var j = end + 1;
                while (j < line.len and gate_common.is_space(line[j])) j += 1;
                if (j > end + 1 and j < line.len and line[j] == '"') {
                    const name_start = j + 1;
                    if (std.mem.findScalarPos(u8, line, name_start, '"')) |close| {
                        if (close > name_start and std.mem.endsWith(u8, token, ".zig")) {
                            try record_cited_path(arena, cited, ".", token);
                        }
                    }
                }
                i = end + 1;
            } else {
                i += 1;
            }
        }
    }
}

/// Scans all docs in `doc_check.DOCS` under `root_dir` and collects cited repo-relative paths.
fn scan_doc_cited_in(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    root_dir: Io.Dir,
) !std.StringHashMapUnmanaged(void) {
    var cited: std.StringHashMapUnmanaged(void) = .empty;
    var top_cache: std.StringHashMapUnmanaged(bool) = .empty;
    for (doc_check.DOCS) |d| {
        const source = root_dir.readFileAlloc(
            io,
            d.path,
            gpa,
            .limited(SOURCE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(source);
        try collect_doc_cited_from_text(
            arena,
            io,
            root_dir,
            &top_cache,
            d.path,
            source,
            &cited,
        );
    }
    return cited;
}

/// True when touching `path` requires running `zig build doc_check`.
pub fn path_triggers_doc_check(
    path: []const u8,
    doc_cited: *const std.StringHashMapUnmanaged(void),
) bool {
    if (path_in_folder(path, DOCS_FOLDER)) return true;
    if (std.mem.eql(u8, path, doc_check.AGENTS_MD_PATH)) return true;
    for (doc_check.DOCS) |d| {
        if (std.mem.eql(u8, path, d.path)) return true;
    }
    for (std.enums.values(doc_check.PluginLanguage)) |lang| {
        if (std.mem.eql(u8, path, doc_check.PLUGIN_FILES.get(lang))) return true;
    }
    return doc_cited.contains(path);
}

/// True when any changed path triggers `zig build doc_check`.
pub fn needs_doc_check(
    paths: []const []const u8,
    doc_cited: *const std.StringHashMapUnmanaged(void),
) bool {
    for (paths) |path| {
        if (path_triggers_doc_check(path, doc_cited)) return true;
    }
    return false;
}

/// Builds the ordered list of `zig build ...` steps for a set of changed paths.
pub fn steps_for_paths(
    arena: Allocator,
    paths: []const []const u8,
    doc_cited: *const std.StringHashMapUnmanaged(void),
) Allocator.Error![]const []const u8 {
    var roots: impact.Roots = .empty;
    var leaf_steps: impact.LeafSteps = .empty;
    var all_leaf_tests = paths.len != 0;
    for (paths) |path| {
        roots.setUnion(impact.path_roots(path));
        if (impact.is_leaf_test_file(path)) {
            if (impact.leaf_step_for_path(path)) |leaf| leaf_steps.insert(leaf);
        } else {
            all_leaf_tests = false;
        }
    }
    var steps: std.ArrayList([]const u8) = .empty;
    if (all_leaf_tests and leaf_steps.count() != 0 and !needs_doc_check(paths, doc_cited)) {
        var leaf_it = leaf_steps.iterator();
        while (leaf_it.next()) |leaf| {
            try steps.append(arena, try arena.print("zig build {t}", .{leaf}));
        }
        return steps.items;
    }
    var it = roots.iterator();
    while (it.next()) |root| {
        try steps.append(arena, try arena.print("zig build test_{t}", .{root}));
    }
    if (needs_doc_check(paths, doc_cited)) {
        try steps.append(arena, DOC_CHECK_STEP);
    }
    return steps.items;
}

/// Fast inner-loop steps for `paths` (leaf server binaries or `test_server_unit`).
pub fn fast_steps_for_paths(
    arena: Allocator,
    paths: []const []const u8,
) Allocator.Error![]const []const u8 {
    var leaves: impact.LeafSteps = .empty;
    var has_other_server = false;
    for (paths) |path| {
        if (impact.leaf_step_for_path(path)) |leaf| {
            leaves.insert(leaf);
        } else if (std.mem.startsWith(u8, path, "server/src/")) {
            has_other_server = true;
        }
    }
    var out: std.ArrayList([]const u8) = .empty;
    var it = leaves.iterator();
    while (it.next()) |leaf| {
        try out.append(arena, try arena.print("zig build {t}", .{leaf}));
    }
    if (has_other_server) {
        try out.append(arena, "zig build test_server_unit");
    }
    return out.items;
}

fn all_steps(arena: Allocator) Allocator.Error![]const []const u8 {
    var roots: impact.Roots = .empty;
    for (AREAS) |area| {
        const folder_slash = try arena.print("{s}/", .{area.folder});
        roots.setUnion(impact.path_roots(folder_slash));
    }
    var steps: std.ArrayList([]const u8) = .empty;
    var it = roots.iterator();
    while (it.next()) |root| {
        try steps.append(arena, try arena.print("zig build test_{t}", .{root}));
    }
    try steps.append(arena, DOC_CHECK_STEP);
    return steps.items;
}

fn write_docs_area_text(out: *Io.Writer) Io.Writer.Error!void {
    try out.writeAll("## docs: docs/, AGENTS.md, cited files\n");
    try out.print("steps:     {s};\n\n", .{DOC_CHECK_STEP});
}

fn write_lane_text(
    out: *Io.Writer,
    base: []const u8,
    steps: []const []const u8,
    fast_steps: []const []const u8,
    extra_filters: []const ExtraFilter,
    review: ReviewSummary,
) Io.Writer.Error!void {
    try out.print("## lane {s}...HEAD\nsteps:    ", .{base});
    for (steps) |step| try out.print(" {s};", .{step});
    if (fast_steps.len != 0) {
        try out.writeAll("\nfast:     ");
        for (fast_steps) |step| try out.print(" {s};", .{step});
    }
    try out.print("\nor:        zig build test_impact -Dbase={s}\n", .{base});
    for (extra_filters) |extra| {
        try out.print("extra:     -Dfilter=\"{s}\" ({s})\n", .{
            extra.filter, extra.reason,
        });
    }
    try write_review_text(out, review);
}

fn scan_area_in(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    base_dir: Io.Dir,
    folder: []const u8,
    found: *Contracts,
    allow_missing: bool,
) !Scan {
    var scan: Scan = .{};
    var dir = base_dir.openDir(io, folder, .{ .iterate = true }) catch |err| {
        if (allow_missing and err == error.FileNotFound) return scan;
        return err;
    };
    defer dir.close(io);
    var walk = try dir.walk(gpa);
    defer walk.deinit(io);
    for (0..ENTRY_COUNT_MAX) |_| {
        const entry = try walk.next(io) orelse break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAlloc(
            io,
            entry.basename,
            gpa,
            .limited(SOURCE_BYTES_MAX),
        );
        defer gpa.free(source);
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const name = test_name(line) orelse continue;
            scan.tests += 1;
            for (std.enums.values(Contract)) |contract| {
                if (std.mem.find(u8, name, CONTRACT_FILTERS.get(contract)) != null) {
                    found.insert(contract);
                }
            }
            const prefix = name_prefix(name) orelse continue;
            const slot = try scan.prefixes.getOrPut(arena, prefix);
            if (!slot.found_existing) {
                slot.key_ptr.* = try arena.dupe(u8, prefix);
                slot.value_ptr.* = 0;
            }
            slot.value_ptr.* += 1;
        }
    } else return error.TooManyEntries;
    return scan;
}

/// Scans all known area folders in `repo_dir` once; missing folders yield empty scans.
pub fn scan_table(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo_dir: []const u8,
) anyerror!AreaTable {
    var root = try Io.Dir.cwd().openDir(io, repo_dir, .{});
    defer root.close(io);
    var table: AreaTable = .{
        .scans = undefined,
        .found = .empty,
    };
    for (AREAS, 0..) |area, idx| {
        table.scans[idx] = try scan_area_in(
            arena,
            io,
            gpa,
            root,
            area.folder,
            &table.found,
            true,
        );
    }
    table.doc_cited = try scan_doc_cited_in(arena, io, gpa, root);
    return table;
}

/// Computes the JSON verification plan for a list of changed paths against a pre-scanned table.
pub fn plan_for_paths(
    arena: Allocator,
    table: *const AreaTable,
    base: ?[]const u8,
    paths: []const []const u8,
    extra_filters: []const ExtraFilter,
) Allocator.Error!JsonPlan {
    var areas: std.ArrayList(JsonArea) = .empty;
    for (AREAS, 0..) |area, idx| {
        if (!touches_paths(paths, area.folder)) continue;
        try areas.append(arena, try make_json_area(arena, area, table.scans[idx]));
    }
    const review = try classify_paths(arena, paths);
    const steps = try steps_for_paths(arena, paths, &table.doc_cited);
    return build_json_plan(arena, base, areas.items, review, extra_filters, steps);
}

fn write_area(init: std.process.Init, out: *Io.Writer, area: Area, scan: Scan) !void {
    const arena = init.arena.allocator();
    const folder_slash = try arena.print("{s}/", .{area.folder});
    const roots = impact.path_roots(folder_slash);
    try out.print("## {s}: {s} ({d} tests)\n", .{ area.name, area.folder, scan.tests });
    try out.writeAll("check:     zig build check\n");
    try out.writeAll("steps:    ");
    var root_it = roots.iterator();
    while (root_it.next()) |root| try out.print(" zig build test_{t};", .{root});
    if (impact.leaf_step_for_path(folder_slash)) |leaf| {
        try out.print("\nfast:      zig build {t}", .{leaf});
    } else if (std.mem.startsWith(u8, folder_slash, "server/src/")) {
        try out.writeAll("\nfast:      zig build test_server_unit");
    }
    try out.writeAll("\nfilters:  ");
    const shown = try sorted_prefixes(arena, scan);
    for (shown) |prefix| try out.print(" -Dfilter=\"{s}\" ({d});", .{ prefix.name, prefix.count });
    try out.writeAll("\n");
    if (area.contracts.count() != 0) {
        try out.writeAll("contracts: zig build test");
        var contract_it = area.contracts.iterator();
        while (contract_it.next()) |contract| {
            try out.print(" -Dfilter=\"{s}\"", .{CONTRACT_FILTERS.get(contract)});
        }
        try out.writeAll("\n");
    }
    try out.writeAll("\n");
}

fn changed_names(init: std.process.Init, base: []const u8) ![]u8 {
    const range = try init.arena.allocator().print("{s}...HEAD", .{base});
    const result = try std.process.run(init.gpa, init.io, .{
        .argv = &.{ "git", "diff", "--no-renames", "--name-only", "-z", range, "--" },
        .stdout_limit = .limited(NAMES_BYTES_MAX),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_SECONDS_MAX) } },
    });
    defer init.gpa.free(result.stderr);
    errdefer init.gpa.free(result.stdout);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.log.err(
            "git diff {s}: {s}",
            .{ range, std.mem.trimEnd(u8, result.stderr, "\r\n") },
        );
        return error.GitFailed;
    }
    return result.stdout;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("verify_table: {t}", .{err});
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const opts = parse_args(args) orelse {
        std.log.err("usage: verify_table [--json] [BASE]", .{});
        return 2;
    };
    const names: ?[]u8 = if (opts.base) |ref| try changed_names(init, ref) else null;
    defer if (names) |list| init.gpa.free(list);
    const paths: ?[]const []const u8 = if (names) |list|
        try split_nul_names(arena, list)
    else
        null;
    const review: ReviewSummary = if (paths) |list|
        try classify_paths(arena, list)
    else
        .{ .required = false, .reasons = &.{} };
    const doc_cited = try scan_doc_cited_in(arena, init.io, init.gpa, Io.Dir.cwd());
    const steps = if (paths) |list|
        try steps_for_paths(arena, list, &doc_cited)
    else
        try all_steps(arena);
    const extra_filters: []const ExtraFilter = if (opts.base) |ref|
        try text_detect.detect_extra_filters(arena, init.gpa, init.io, null, ref)
    else
        &.{};
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var found: Contracts = .empty;
    var json_areas: std.ArrayList(JsonArea) = .empty;
    for (AREAS) |area| {
        const scan = try scan_area_in(
            arena,
            init.io,
            init.gpa,
            Io.Dir.cwd(),
            area.folder,
            &found,
            false,
        );
        if (paths) |list| if (!touches_paths(list, area.folder)) continue;
        switch (opts.format) {
            .text => try write_area(init, out, area, scan),
            .json => try json_areas.append(arena, try make_json_area(arena, area, scan)),
        }
    }
    if (opts.format == .text) {
        if (opts.base) |ref| {
            const fast_steps = if (paths) |list| try fast_steps_for_paths(arena, list) else &.{};
            try write_lane_text(out, ref, steps, fast_steps, extra_filters, review);
        } else {
            try write_docs_area_text(out);
        }
    }
    var failed = false;
    for (std.enums.values(Contract)) |contract| {
        if (found.contains(contract)) continue;
        switch (opts.format) {
            .text => try out.print("FAIL no test matches the contract filter \"{s}\"\n", .{
                CONTRACT_FILTERS.get(contract),
            }),
            .json => std.log.err("FAIL no test matches the contract filter \"{s}\"", .{
                CONTRACT_FILTERS.get(contract),
            }),
        }
        failed = true;
    }
    if (opts.format == .json and !failed) {
        try write_json(arena, out, opts.base, json_areas.items, review, extra_filters, steps);
    }
    try out.flush();
    return @intFromBool(failed);
}

test "verify table: a test line gives its name and its prefix" {
    const name = test_name("test \"codemode helpers: steps stop on a failure\" {").?;
    try std.testing.expectEqualStrings("codemode helpers: steps stop on a failure", name);
    try std.testing.expectEqualStrings("codemode helpers", name_prefix(name).?);
}

test "verify table: a line that declares no test gives no name" {
    try std.testing.expectEqual(null, test_name("    try expect(test_name(\"x\") == null);"));
    try std.testing.expectEqual(null, test_name("test {"));
}

test "verify table: a name with no colon or a long first part has no prefix" {
    try std.testing.expectEqual(null, name_prefix("a plain name"));
    try std.testing.expectEqual(null, name_prefix(": starts with a colon"));
    const long: [PREFIX_BYTES_MAX + 1]u8 = @splat('a');
    try std.testing.expectEqual(null, name_prefix(long ++ ": x"));
}

test "verify table: a changed path touches its folder and not a sibling folder" {
    const names = "docs/a.md\x00server/src/runner/process.zig\x00";
    try std.testing.expect(touches(names, "server/src/runner"));
    try std.testing.expect(!touches("server/src/runner2/a.zig\x00", "server/src/runner"));
    try std.testing.expect(!touches("server/src/runner\x00", "server/src/runner"));
}

test "verify table: each area folder selects the steps of test_impact" {
    for (AREAS) |area| {
        var buffer: [128]u8 = undefined;
        const path = try std.mem.print(&buffer, "{s}/", .{area.folder});
        try std.testing.expect(impact.path_roots(path).count() != 0);
    }
    try std.testing.expectEqual(
        impact.Roots.initOne(.server),
        impact.path_roots("server/src/runner/"),
    );
    try std.testing.expectEqual(
        impact.Roots.initMany(&.{ .client, .tui, .ymui, .app, .gui, .tools }),
        impact.path_roots("ui/client/"),
    );
}

test "verify table: parse_args accepts text, --json, BASE in either order and rejects bad flags" {
    const text_all = parse_args(&.{"verify_table"}).?;
    try std.testing.expectEqual(Format.text, text_all.format);
    try std.testing.expectEqual(@as(?[]const u8, null), text_all.base);

    const text_base = parse_args(&.{ "verify_table", "main" }).?;
    try std.testing.expectEqual(Format.text, text_base.format);
    try std.testing.expectEqualStrings("main", text_base.base.?);

    const json_base = parse_args(&.{ "verify_table", "--json", "main" }).?;
    try std.testing.expectEqual(Format.json, json_base.format);
    try std.testing.expectEqualStrings("main", json_base.base.?);

    const base_json = parse_args(&.{ "verify_table", "main", "--json" }).?;
    try std.testing.expectEqual(Format.json, base_json.format);
    try std.testing.expectEqualStrings("main", base_json.base.?);

    try std.testing.expectEqual(@as(?Options, null), parse_args(&.{ "verify_table", "--bad" }));
    try std.testing.expectEqual(
        @as(?Options, null),
        parse_args(&.{ "verify_table", "--json", "--json" }),
    );
    try std.testing.expectEqual(
        @as(?Options, null),
        parse_args(&.{ "verify_table", "main", "other" }),
    );
}

test "verify table: --json output prints areas, deduplicated filters, contracts and review" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const areas = [_]JsonArea{
        .{
            .name = "server codemode",
            .folder = "server/src/codemode",
            .tests = 10,
            .filters = &.{ "codemode helpers", "steps_lane" },
            .contracts = &.{ "bench request: ", "contract_b" },
        },
        .{
            .name = "harness",
            .folder = "server/src/harness",
            .tests = 5,
            .filters = &.{ "steps_lane", "harness" },
            .contracts = &.{"bench request: "},
        },
    };
    const review = try classify_paths(arena, &.{"server/src/policy/rules.zig"});
    var out_buf: Io.Writer.Allocating = .init(arena);
    try write_json(arena, &out_buf.writer, "main", &areas, review, &.{}, &.{});
    const line = std.mem.trimEnd(u8, out_buf.written(), "\n");
    try std.testing.expect(std.mem.findScalar(u8, line, '\n') == null);

    const parsed = try std.json.parseFromSliceLeaky(JsonPlan, arena, line, .{});
    try std.testing.expectEqualStrings("main", parsed.base.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.areas.len);
    try std.testing.expectEqualStrings("server codemode", parsed.areas[0].name);
    try std.testing.expectEqual(@as(usize, 3), parsed.filters.len);
    try std.testing.expectEqualStrings("codemode helpers", parsed.filters[0]);
    try std.testing.expectEqualStrings("steps_lane", parsed.filters[1]);
    try std.testing.expectEqualStrings("harness", parsed.filters[2]);
    try std.testing.expectEqual(@as(usize, 2), parsed.contracts.len);
    try std.testing.expectEqualStrings("bench request: ", parsed.contracts[0]);
    try std.testing.expectEqualStrings("contract_b", parsed.contracts[1]);
    try std.testing.expect(parsed.review.required);
    try std.testing.expectEqual(@as(usize, 1), parsed.review.reasons.len);
    try std.testing.expectEqual(ReviewClass.policy, parsed.review.reasons[0].class);
    try std.testing.expectEqualStrings(
        "server/src/policy/rules.zig",
        parsed.review.reasons[0].path,
    );
}

test "verify table: review field classifies all six review classes and clean paths" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paths = [_][]const u8{
        "docs/readme.md",
        "server/src/policy/rules.zig",
        "server/src/policy/rules.zig",
        "server/src/policy2/rules.zig",
        "server/src/sandbox/seatbelt.zig",
        "server/src/settings/trust.zig",
        "server/src/providers/credential_pool.zig",
        "server/src/plugin/consent.zig",
        "server/src/subagent/cleanup.zig",
    };
    const summary = try classify_paths(arena, &paths);
    try std.testing.expect(summary.required);
    try std.testing.expectEqual(@as(usize, 6), summary.reasons.len);
    try std.testing.expectEqual(ReviewClass.policy, summary.reasons[0].class);
    try std.testing.expectEqualStrings("server/src/policy/rules.zig", summary.reasons[0].path);
    try std.testing.expectEqual(ReviewClass.sandbox, summary.reasons[1].class);
    try std.testing.expectEqual(ReviewClass.trust, summary.reasons[2].class);
    try std.testing.expectEqual(ReviewClass.credential, summary.reasons[3].class);
    try std.testing.expectEqual(ReviewClass.consent, summary.reasons[4].class);
    try std.testing.expectEqual(ReviewClass.data_removal, summary.reasons[5].class);

    var req_buf: Io.Writer.Allocating = .init(arena);
    try write_review_text(&req_buf.writer, .{
        .required = true,
        .reasons = summary.reasons[0..2],
    });
    try std.testing.expectEqualStrings(
        "review: required (policy: server/src/policy/rules.zig, " ++
            "sandbox: server/src/sandbox/seatbelt.zig)\n",
        req_buf.written(),
    );

    const clean = try classify_paths(arena, &.{"tools/verify_table.zig"});
    try std.testing.expect(!clean.required);
    try std.testing.expectEqual(@as(usize, 0), clean.reasons.len);

    var clean_buf: Io.Writer.Allocating = .init(arena);
    try write_review_text(&clean_buf.writer, clean);
    try std.testing.expectEqualStrings("review: not required\n", clean_buf.written());
}

test "verify table: DET-1 schema field list and changed text literal add cross-file test filters" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const subagents_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "subagent" });
    const runner_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "runner" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, subagents_dir);
    try cwd.createDirPath(io, runner_dir);

    const git_cmds = [_][]const []const u8{
        &.{ "git", "init", "-b", "main" },
        &.{ "git", "config", "user.name", "Test" },
        &.{ "git", "config", "user.email", "t@e.com" },
    };
    for (git_cmds) |cmd| {
        gpa.free(try text_detect.run_git_in(gpa, io, repo, cmd, 4096));
    }

    const tools_path = try std.fs.path.join(arena, &.{ subagents_dir, "tools.zig" });
    const runner_path = try std.fs.path.join(arena, &.{ runner_dir, "process.zig" });
    try cwd.writeFile(io, .{
        .sub_path = tools_path,
        .data =
        \\const SUBAGENT_SCHEMA =
        \\    "{\"properties\":{\"action\":{\"type\":\"string\"}," ++
        \\    "\"agent\":{\"type\":\"string\"}," ++
        \\    "\"discard\":{\"type\":\"boolean\"}," ++
        \\    "\"task\":{\"type\":\"string\"}}}";
        \\const ERR_TEXT = "start requires a valid task";
        \\
        ,
    });
    try cwd.writeFile(io, .{
        .sub_path = runner_path,
        .data =
        \\const std = @import("std");
        \\test "runner process: native subagent reports field errors" {
        \\    const fields = "fields: action, agent, discard, task";
        \\    try std.testing.expect(fields.len > 0);
        \\}
        \\test "runner errors: start refusal golden" {
        \\    const expected = "start requires a valid task";
        \\    try std.testing.expect(expected.len > 0);
        \\}
        \\
        ,
    });
    gpa.free(try text_detect.run_git_in(gpa, io, repo, &.{ "git", "add", "." }, 4096));
    gpa.free(try text_detect.run_git_in(gpa, io, repo, &.{ "git", "commit", "-m", "base" }, 4096));

    // DET-1 style change: add `base` field to SUBAGENT_SCHEMA and change ERR_TEXT.
    try cwd.writeFile(io, .{
        .sub_path = tools_path,
        .data =
        \\const SUBAGENT_SCHEMA =
        \\    "{\"properties\":{\"action\":{\"type\":\"string\"}," ++
        \\    "\"agent\":{\"type\":\"string\"}," ++
        \\    "\"base\":{\"type\":\"string\"}," ++
        \\    "\"discard\":{\"type\":\"boolean\"}," ++
        \\    "\"task\":{\"type\":\"string\"}}}";
        \\const ERR_TEXT = "start requires a nonempty task";
        \\
        ,
    });
    const commit_cmds = [_][]const []const u8{
        &.{ "git", "add", "." },
        &.{ "git", "commit", "-m", "add base field" },
    };
    for (commit_cmds) |cmd| {
        gpa.free(try text_detect.run_git_in(gpa, io, repo, cmd, 4096));
    }

    const extras = try text_detect.detect_extra_filters(arena, gpa, io, repo, "main~1");
    var saw_schema = false;
    var saw_text = false;
    for (extras) |extra| {
        if (std.mem.eql(u8, extra.filter, "runner process") and
            std.mem.eql(u8, extra.reason, "prints the field list of SUBAGENT_SCHEMA"))
        {
            saw_schema = true;
        }
        if (std.mem.eql(u8, extra.filter, "runner errors")) {
            saw_text = true;
        }
    }
    try std.testing.expect(saw_schema);
    try std.testing.expect(saw_text);
}

test "verify table: field list matcher requires 3+ names in schema order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map: std.StringHashMapUnmanaged(usize) = .empty;
    for ([_][]const u8{ "action", "agent", "discard", "task" }, 0..) |name, idx| {
        try map.put(arena, name, idx);
    }
    try std.testing.expect(text_detect.line_holds_field_list("action, agent, discard", &map));
    try std.testing.expect(
        text_detect.line_holds_field_list("fields: action, x, agent, task", &map),
    );
    try std.testing.expect(!text_detect.line_holds_field_list("action, agent", &map));
    try std.testing.expect(!text_detect.line_holds_field_list("task, discard, agent", &map));
}

test "verify table: --json includes extra_filters and merges them into filters" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const areas = [_]JsonArea{.{
        .name = "subagents",
        .folder = "server/src/subagent",
        .tests = 2,
        .filters = &.{"subagents"},
        .contracts = &.{},
    }};
    const extras = [_]text_detect.ExtraFilter{.{
        .filter = "runner process",
        .reason = "prints the field list of SUBAGENT_SCHEMA",
    }};
    var out_buf: Io.Writer.Allocating = .init(arena);
    const clean_review: ReviewSummary = .{ .required = false, .reasons = &.{} };
    try write_json(
        arena,
        &out_buf.writer,
        "main",
        &areas,
        clean_review,
        &extras,
        &.{"zig build test_server"},
    );
    const line = std.mem.trimEnd(u8, out_buf.written(), "\n");
    const parsed = try std.json.parseFromSliceLeaky(JsonPlan, arena, line, .{});
    try std.testing.expectEqual(@as(usize, 2), parsed.filters.len);
    try std.testing.expectEqualStrings("runner process", parsed.filters[1]);
    try std.testing.expectEqual(@as(usize, 1), parsed.extra_filters.len);
    try std.testing.expectEqualStrings(
        "prints the field list of SUBAGENT_SCHEMA",
        parsed.extra_filters[0].reason,
    );
    try std.testing.expectEqual(@as(usize, 1), parsed.steps.len);
    try std.testing.expectEqualStrings("zig build test_server", parsed.steps[0]);
}

fn contains_step(steps: []const []const u8, needle: []const u8) bool {
    for (steps) |step| {
        if (std.mem.eql(u8, step, needle)) return true;
    }
    return false;
}

test "verify table: doc_check triggers for docs/, AGENTS.md, cited files and not unrelated code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "doc_repo" });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "docs", "architecture" }));
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "server", "src", "policy" }));
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "tools" }));
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "sdk", "plugin" }));

    // Fixture doc citing a code pointer, a cited test, a relative link, a fenced block, and a
    // placeholder path whose root folder does not exist in the repo.
    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ repo, "docs", "plugins.md" }),
        .data =
        \\# Plugins
        \\See `sdk/plugin/ymir_plugin.h` and `server/src/policy/gate.zig:check`.
        \\Test: `server/src/policy/gate_test.zig` "policy gate: allow"
        \\Link: [root tool](../tools/linked_helper.zig#L1) and [ext](https://example.com)
        \\Placeholder: `DIR/settings.json`
        \\```zig
        \\// fenced `tools/fenced_only.zig` should not count as a citation
        \\```
        \\
        ,
    });
    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ repo, "tools", "unrelated.zig" }),
        .data = "const std = @import(\"std\");\n",
    });

    const table = try scan_table(arena, io, gpa, repo);
    const clean_review: ReviewSummary = .{ .required = false, .reasons = &.{} };

    // 1. Diff touching docs/... (including docs/architecture/primitives.zon) triggers doc_check.
    const docs_plan = try plan_for_paths(
        arena,
        &table,
        "main",
        &.{"docs/architecture/primitives.zon"},
        &.{},
    );
    try std.testing.expect(contains_step(docs_plan.steps, DOC_CHECK_STEP));

    const docs_md_plan = try plan_for_paths(arena, &table, "main", &.{"docs/plugins.md"}, &.{});
    try std.testing.expect(contains_step(docs_md_plan.steps, DOC_CHECK_STEP));

    // 2. Diff touching AGENTS.md triggers doc_check.
    const agents_plan = try plan_for_paths(arena, &table, "main", &.{"AGENTS.md"}, &.{});
    try std.testing.expect(contains_step(agents_plan.steps, DOC_CHECK_STEP));

    // Root doc in doc_check.DOCS (README.md) and plugin example file also trigger doc_check.
    const readme_plan = try plan_for_paths(arena, &table, "main", &.{"README.md"}, &.{});
    try std.testing.expect(contains_step(readme_plan.steps, DOC_CHECK_STEP));
    const plugin_plan = try plan_for_paths(
        arena,
        &table,
        "main",
        &.{"examples/plugins/hello_c/plugin.c"},
        &.{},
    );
    try std.testing.expect(contains_step(plugin_plan.steps, DOC_CHECK_STEP));

    // 3. Diff touching files cited by a checked doc triggers doc_check (pointer, test, link).
    for ([_][]const u8{
        "sdk/plugin/ymir_plugin.h",
        "server/src/policy/gate.zig",
        "server/src/policy/gate_test.zig",
        "tools/linked_helper.zig",
    }) |cited_path| {
        const plan = try plan_for_paths(arena, &table, "main", &.{cited_path}, &.{});
        try std.testing.expect(contains_step(plan.steps, DOC_CHECK_STEP));
    }

    // 4. Unrelated code files (and fenced-only / placeholder paths) do NOT trigger doc_check.
    for ([_][]const u8{
        "tools/unrelated.zig",
        "tools/fenced_only.zig",
        "DIR/settings.json",
        "server/src/policy/uncited.zig",
    }) |uncited_path| {
        const plan = try plan_for_paths(arena, &table, "main", &.{uncited_path}, &.{});
        try std.testing.expect(!contains_step(plan.steps, DOC_CHECK_STEP));
    }

    // Verify both --json and text output carry zig build doc_check when triggered, and omit it
    // when not triggered.
    var json_yes: Io.Writer.Allocating = .init(arena);
    try write_json(
        arena,
        &json_yes.writer,
        "main",
        docs_md_plan.areas,
        clean_review,
        &.{},
        docs_md_plan.steps,
    );
    const parsed_yes = try std.json.parseFromSliceLeaky(
        JsonPlan,
        arena,
        std.mem.trimEnd(u8, json_yes.written(), "\n"),
        .{},
    );
    try std.testing.expect(contains_step(parsed_yes.steps, DOC_CHECK_STEP));

    var text_yes: Io.Writer.Allocating = .init(arena);
    try write_lane_text(&text_yes.writer, "main", docs_md_plan.steps, &.{}, &.{}, clean_review);
    try std.testing.expect(std.mem.find(u8, text_yes.written(), "zig build doc_check;") != null);

    const unrelated_plan = try plan_for_paths(
        arena,
        &table,
        "main",
        &.{"tools/unrelated.zig"},
        &.{},
    );
    var json_no: Io.Writer.Allocating = .init(arena);
    try write_json(
        arena,
        &json_no.writer,
        "main",
        unrelated_plan.areas,
        clean_review,
        &.{},
        unrelated_plan.steps,
    );
    const parsed_no = try std.json.parseFromSliceLeaky(
        JsonPlan,
        arena,
        std.mem.trimEnd(u8, json_no.written(), "\n"),
        .{},
    );
    try std.testing.expect(!contains_step(parsed_no.steps, DOC_CHECK_STEP));
    try std.testing.expect(contains_step(parsed_no.steps, "zig build test_tools"));

    var text_no: Io.Writer.Allocating = .init(arena);
    try write_lane_text(&text_no.writer, "main", unrelated_plan.steps, &.{}, &.{}, clean_review);
    try std.testing.expect(std.mem.find(u8, text_no.written(), "zig build doc_check") == null);
    try std.testing.expect(std.mem.find(u8, text_no.written(), "zig build test_tools;") != null);
}
