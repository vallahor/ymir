//! On-demand codemode topic cards (loaded like skills via `help{load="<topic>"}`).
//! Pure data with enum-indexed lookups and zero runtime dependencies.

const std = @import("std");
const policy_layers = @import("../policy/layers.zig");
const prompts = @import("codemode.zig");
const texts = @import("texts.zig");

pub const Capability = policy_layers.Capability;
pub const CapabilitySet = policy_layers.CapabilitySet;

/// Closed set of non-core codemode topic cards loadable on demand.
pub const Topic = enum(u8) {
    http,
    db,
    db_session,
    db_project,
    db_planner,
    db_ymir,
    mcp,
    workflow,
    subagent,
    plan,
    git,
    fs,
    expect,
    lessons,
    data,
    regex,
    waits,
    img,

    pub fn name(topic: Topic) []const u8 {
        return @tagName(topic);
    }

    /// Governing access-policy capability for this topic, or `null` if always available.
    pub fn capability(topic: Topic) ?Capability {
        return switch (topic) {
            .http => .http,
            .mcp => .mcp,
            .workflow, .subagent => .subagent,
            .git => .git,
            .db,
            .db_session,
            .db_project,
            .db_planner,
            .db_ymir,
            .plan,
            .expect,
            .lessons,
            .data,
            .regex,
            .waits,
            .fs,
            .img,
            => null,
        };
    }
    pub fn is_disabled(topic: Topic, disabled_caps: CapabilitySet) bool {
        const cap = topic.capability() orelse return false;
        return disabled_caps.contains(cap);
    }
};

pub const TopicSet = std.EnumSet(Topic);

/// Comma-separated list of enabled topic names. Zero-alloc fast path when `disabled_caps` is empty.
pub fn valid_names_csv(
    arena: std.mem.Allocator,
    disabled_caps: CapabilitySet,
) std.mem.Allocator.Error![]const u8 {
    if (disabled_caps.count() == 0) return VALID_NAMES_CSV;
    var out: std.ArrayList(u8) = .empty;
    for (ALL) |topic| {
        if (topic.is_disabled(disabled_caps)) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, topic.name());
    }
    return out.items;
}
pub const Card = struct {
    topic: Topic,
    title: []const u8,
    summary: []const u8,
    body: []const u8,
};

pub const ALL = std.enums.values(Topic);

pub const VALID_NAMES_CSV =
    "http, db, db_session, db_project, db_planner, db_ymir, mcp, workflow, subagent, " ++
    "plan, git, fs, expect, lessons, data, regex, waits, img";

const ALIASES = std.StaticStringMap(Topic).initComptime(.{
    .{ "http", .http },
    .{ "https", .http },
    .{ "http.get", .http },
    .{ "http.post", .http },
    .{ "http.put", .http },
    .{ "http.patch", .http },
    .{ "http.delete", .http },
    .{ "web", .http },
    .{ "db", .db },
    .{ "sqlite", .db },
    .{ "sql", .db },
    .{ "db_session", .db_session },
    .{ "db:session", .db_session },
    .{ "session", .db_session },
    .{ "session.db", .db_session },
    .{ "transcript", .db_session },
    .{ "db_project", .db_project },
    .{ "db:project", .db_project },
    .{ "project", .db_project },
    .{ "project.db", .db_project },
    .{ "db_planner", .db_planner },
    .{ "db:planner", .db_planner },
    .{ "planner", .db_planner },
    .{ "planner.db", .db_planner },
    .{ "db_ymir", .db_ymir },
    .{ "db:ymir", .db_ymir },
    .{ "ymir", .db_ymir },
    .{ "ymir.db", .db_ymir },
    .{ "mcp", .mcp },
    .{ "workflow", .workflow },
    .{ "workflows", .workflow },
    .{ "subagent", .subagent },
    .{ "subagents", .subagent },
    .{ "agent", .subagent },
    .{ "agents", .subagent },
    .{ "plan", .plan },
    .{ "plans", .plan },
    .{ "checklist", .plan },
    .{ "git", .git },
    .{ "fs", .fs },
    .{ "filesystem", .fs },
    .{ "file_ops", .fs },
    .{ "mv", .fs },
    .{ "cp", .fs },
    .{ "mkdir", .fs },
    .{ "rm", .fs },
    .{ "rmdir", .fs },
    .{ "move", .fs },
    .{ "copy", .fs },
    .{ "delete", .fs },
    .{ "rename", .fs },
    .{ "stat", .fs },
    .{ "disk_free", .fs },
    .{ "chmod", .fs },
    .{ "ln", .fs },
    .{ "symlink", .fs },
    .{ "touch", .fs },
    .{ "du", .fs },
    .{ "sha256", .fs },
    .{ "hash", .fs },
    .{ "checksum", .fs },
    .{ "which", .fs },
    .{ "diff", .fs },
    .{ "tar", .fs },
    .{ "unzip", .fs },
    .{ "zip", .fs },
    .{ "archive", .fs },
    .{ "expect", .expect },
    .{ "errors", .expect },
    .{ "lessons", .lessons },
    .{ "lesson", .lessons },
    .{ "decisions", .lessons },
    .{ "backlog", .lessons },
    .{ "data", .data },
    .{ "helpers", .data },
    .{ "pick", .data },
    .{ "filter", .data },
    .{ "map", .data },
    .{ "toon", .data },
    .{ "regex", .regex },
    .{ "re", .regex },
    .{ "patterns", .regex },
    .{ "waits", .waits },
    .{ "wait", .waits },
    .{ "wait_for", .waits },
    .{ "jobs", .waits },
    .{ "background", .waits },
    .{ "procs", .waits },
    .{ "img", .img },
    .{ "image", .img },
    .{ "images", .img },
    .{ "screenshot", .img },
    .{ "screenshots", .img },
    .{ "compare", .img },
    .{ "crop", .img },
    .{ "palette", .img },
    .{ "contrast", .img },
    .{ "eyedropper", .img },
});

/// Parses a topic name or canonical alias into `Topic` (case-insensitive ASCII).
pub fn parse(raw: []const u8) ?Topic {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 32) return null;
    var buf: [32]u8 = undefined;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return ALIASES.get(buf[0..trimmed.len]);
}

/// Maps a `help{db="..."}` target (built-in DB name, session/run ID, or external `.db` path)
/// to its focused DB card.
pub fn for_db(raw: []const u8) Topic {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .db;
    if (std.mem.startsWith(u8, trimmed, "s_") or std.mem.startsWith(u8, trimmed, "yw_")) {
        return .db_session;
    }
    if (parse(trimmed)) |topic| {
        return switch (topic) {
            .db, .db_session, .db_project, .db_planner, .db_ymir => topic,
            else => .db,
        };
    }
    return .db;
}
/// Returns the pure-data card for `topic` (exhaustive switch over `Topic`).
pub fn card(topic: Topic) Card {
    return switch (topic) {
        inline else => |tag| .{
            .topic = tag,
            .title = texts.get(.topics, @field(Key, @tagName(tag) ++ "_title")),
            .summary = texts.get(.topics, @field(Key, @tagName(tag) ++ "_summary")),
            .body = texts.get(.topics, @field(Key, @tagName(tag) ++ "_body")),
        },
    };
}

const Key = texts.Key(.topics);

test "topics: every enum variant parses canonically and has non-empty card" {
    const testing = std.testing;
    for (ALL) |t| {
        try testing.expectEqual(@as(?Topic, t), parse(t.name()));
        const c = card(t);
        try testing.expectEqual(t, c.topic);
        try testing.expect(c.title.len > 0);
        try testing.expect(c.summary.len > 0);
        try testing.expect(c.body.len > 0);
    }
    try testing.expectEqual(@as(?Topic, .http), parse("HTTPS"));
    try testing.expectEqual(@as(?Topic, .db), parse("sqlite"));
    try testing.expectEqual(@as(?Topic, .img), parse("img"));
    try testing.expectEqual(@as(?Topic, .img), parse("screenshot"));
    try testing.expectEqual(@as(?Topic, .img), parse("contrast"));
    try testing.expectEqual(@as(?Topic, .db_session), for_db("session"));
    try testing.expectEqual(@as(?Topic, .db_session), for_db("s_1234"));
    try testing.expectEqual(@as(?Topic, .db_session), for_db("yw_abcd"));
    try testing.expectEqual(@as(?Topic, .db_project), for_db("project.db"));
    try testing.expectEqual(@as(?Topic, .db_planner), for_db("planner"));
    try testing.expectEqual(@as(?Topic, .db_ymir), for_db("ymir"));
    try testing.expectEqual(@as(?Topic, .db), for_db("external/app.db"));
    try testing.expectEqual(@as(?Topic, null), parse("nonexistent"));
}

test "topics: every bundled workflow is in the prompts and in the workflow help" {
    const testing = std.testing;
    const bundled = @import("../workflow/bundled.zig");
    const help = @import("../codemode/help.zig");
    const signature = help.SIGNATURES.get("workflow.start") orelse return error.SignatureMissing;
    const workflow_body = card(.workflow).body;
    var names = std.mem.splitSequence(u8, prompts.BUNDLED_WORKFLOW_NAMES, ", ");
    for (bundled.ENTRIES) |entry| {
        try testing.expectEqualStrings(entry.name, names.next() orelse return error.NameMissing);
        const marker = try std.fmt.allocPrint(testing.allocator, "\n  {s}: ", .{entry.name});
        defer testing.allocator.free(marker);
        try testing.expect(std.mem.find(u8, workflow_body, marker) != null);
        try testing.expect(std.mem.find(u8, signature, marker) != null);
    }
    try testing.expect(names.next() == null);
    try testing.expect(std.mem.find(u8, signature, prompts.NATIVE_ARGS_COMMON) != null);
    const plan = help.SIGNATURES.get("plan") orelse return error.SignatureMissing;
    try testing.expect(std.mem.find(u8, plan, "{title=\"...\" (required)") != null);
    const plan_body = card(.plan).body;
    try testing.expect(std.mem.find(u8, plan_body, prompts.PLAN_STEP_FORM) != null);
    try testing.expect(std.mem.find(
        u8,
        plan_body,
        "never description/acceptance/check/verify",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        plan_body,
        "never pass summary or title on an update",
    ) != null);
    try testing.expect(std.mem.find(u8, plan_body, "action=\"step\"") != null);
    const waits_body = card(.waits).body;
    try testing.expect(std.mem.find(u8, waits_body, "workflow.wait") != null);
    try testing.expect(std.mem.find(u8, waits_body, "workflow.status") != null);
    try testing.expect(std.mem.find(u8, waits_body, "db{from=\"procs\"") != null);
    try testing.expect(std.mem.find(u8, waits_body, "subagent.wait") == null);
    try testing.expect(std.mem.find(u8, waits_body, "subagent.status") == null);
    try testing.expect(std.mem.find(u8, waits_body, "ok=false, exit=-1") != null);
    try testing.expect(std.mem.find(
        u8,
        waits_body,
        "run{job=J, wait?=seconds|true, kill?}",
    ) != null);
    try testing.expect(std.mem.find(u8, card(.expect).body, "ok=true, exit=-1") == null);
    try testing.expect(std.mem.find(u8, card(.expect).body, "ok=false, exit=-1") != null);
}
