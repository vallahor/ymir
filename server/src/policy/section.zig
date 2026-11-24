//! The policy in the model's payload (H18). Without a deny or ask rule in a layer the payload
//! has no policy bytes. With them, the system text ends with one `<security_policy>` block:
//! an intro, then the effective rules this role can meet, one per line, capped at
//! `SECTION_BYTES_MAX`. The block sits outside the cached head of the prompt; a mid-session
//! change reaches the model as one notice. The first refusal by a rule in a session adds one
//! guide line. `YMIR_POLICY_SECTION=0` turns all three off: it is only the bench's control arm.

const std = @import("std");
const assert = std.debug.assert;
const action = @import("action.zig");
const rules = @import("rules.zig");
const layers = @import("layers.zig");
const Policy = layers.Policy;

/// The bytes of rule lines; the rest is a count.
pub const SECTION_BYTES_MAX: u32 = 1024;
/// The most rules whose guide line a session remembers.
pub const GUIDE_RULES_MAX: u32 = 64;

pub const OPEN = "\n<security_policy>\n";
pub const CLOSE = "</security_policy>\n";
const INTRO = "This session has a security policy: these rules hold for every route (direct " ++
    "calls, codemode scripts, helpers, MCP tools). A deny refuses the call, and the refusal is " ++
    "final for that call: the same action in another form is refused too. ";
const INTRO_ASK = "An ask waits for the user's approval on a card. ";
const INTRO_ASK_WORKER = "An ask is a deny for a worker: a worker cannot ask the user yet, so " ++
    "report the block to your parent. ";
const INTRO_LIMIT =
    "Limit: this is the policy when the session started; a change arrives as a notice.\n";

pub const GUIDE = "[ymir guide] If the task needs this action: the rule refuses it in every " ++
    "form (another tool, a script, a helper), so a retry fails too. Ask the user, or report the " ++
    "block and go on with the rest.";
pub const GUIDE_WORKER = "[ymir guide] If the task needs this action: the rule refuses it in " ++
    "every form (another tool, a script, a helper), so a retry fails too. Your parent decides: " ++
    "report the block with done{} or send it to the parent with msg{}.";

/// The words of the on/off switch `YMIR_POLICY_SECTION`; another word is on.
const EnvSwitch = enum { @"0", @"1" };

/// Is the block on? Only `YMIR_POLICY_SECTION=0` turns it off.
pub fn enabled(env_value: ?[]const u8) bool {
    return std.meta.stringToEnum(EnvSwitch, env_value orelse "1") != .@"0";
}

/// The kinds a role's tools can meet: a reviewer or a consultant writes no file and starts
/// or stops no worker.
fn role_meets(role: layers.Role, kind: action.Kind) bool {
    return switch (role) {
        .main, .worker => true,
        .reviewer, .consultant => kind != .file_write and kind != .spawn and kind != .signal,
    };
}

/// Does a user-owned layer more local than `layer` hold a rule that covers `rule`'s whole
/// pattern (the pattern read as a target)?
fn overridden(policy: *const Policy, layer: action.Layer, rule: *const rules.Rule) bool {
    const target = if (action.is_file(rule.kind) and
        rule.glob_count > 0) policy.globs[rule.glob_start].text else rule.pattern;
    var buffer: [rules.TARGET_WORDS_MAX][]const u8 = undefined;
    const subject: rules.Subject = .init(.{ .kind = rule.kind, .target = target }, &buffer);
    for ([_]action.Layer{ .project_local, .session }) |above| {
        if (@backingInt(above) <= @backingInt(layer)) continue;
        if (policy.closed.contains(above)) continue;
        for (policy.layer_rules(above)) |*other| {
            if (rules.rule_match(other, policy.globs, policy.words, &subject)) return true;
        }
    }
    return false;
}

/// Writes the block; nothing when no effective deny or ask rule applies or the block is off.
pub fn write(w: *std.Io.Writer, policy: *const Policy, on: bool) std.Io.Writer.Error!void {
    if (!on) return;
    var count: u32 = 0;
    var bytes: u32 = 0;
    var listed: u32 = 0;
    // Two passes over the rules: the first counts, the second writes within the cap.
    for ([_]bool{ false, true }) |emit| {
        if (emit and count == 0) return;
        if (emit) {
            try w.writeAll(OPEN);
            try w.writeAll(INTRO);
            try w.writeAll(if (policy.role == .main) INTRO_ASK else INTRO_ASK_WORKER);
            try w.writeAll(INTRO_LIMIT);
        }
        for (action.TEXT_LAYERS) |layer| {
            const narrow = !action.is_user_owned(layer) or policy.closed.contains(layer);
            const layer_rules = policy.layer_rules(layer);
            assert(layer_rules.len <= layers.LAYER_RULES_MAX);
            var indices: [layers.LAYER_RULES_MAX]u16 = undefined;
            for (layer_rules, 0..) |rule, index| {
                assert(rule.source_position < layer_rules.len);
                indices[rule.source_position] = @intCast(index);
            }
            for (indices[0..layer_rules.len]) |index| {
                const rule = &layer_rules[index];
                if (rule.decision == .allow or !role_meets(policy.role, rule.kind)) continue;
                if (!narrow and overridden(policy, layer, rule)) continue;
                if (!emit) {
                    count += 1;
                    continue;
                }
                const line_bytes: u32 = @intCast(rule.text.len + 1 + if (rule.why.len > 0)
                    rule.why.len + 4
                else
                    0);
                if (bytes + line_bytes > SECTION_BYTES_MAX) continue;
                bytes += line_bytes;
                listed += 1;
                try w.writeAll(rule.text);
                if (rule.why.len > 0) try w.print("  ({s})", .{rule.why});
                try w.writeByte('\n');
            }
        }
    }
    if (listed < count) try w.print(
        "{d} more rules not listed; a refusal names its rule.\n",
        .{count - listed},
    );
    try w.writeAll(CLOSE);
}

/// The block as text in `gpa`; empty when none.
pub fn text(gpa: std.mem.Allocator, policy: *const Policy, on: bool) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, policy, on) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The notice for a block the model does not know yet: null when `sent` (the block of the
/// system text that this request sends) equals `current`.
pub fn change_notice(
    gpa: std.mem.Allocator,
    sent: []const u8,
    current: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    if (std.mem.eql(u8, sent, current)) return null;
    if (current.len == 0) return try gpa.dupe(u8, "[ymir policy] The security policy changed: " ++
        "no deny or ask rules apply now; the list in the system prompt no longer holds.");
    return try gpa.print("[ymir policy] The security policy changed; this list replaces the one " ++
        "in the system prompt.{s}", .{current});
}

/// The rules a session has refused by once: the first refusal by a rule adds the guide line.
pub const Guide = struct {
    hashes: [GUIDE_RULES_MAX]u64 = undefined,
    count: u32 = 0,

    /// The guide line for the first refusal by `rule`; null after that. Past the limit every
    /// refusal gets it again: a longer text, never a lost hint.
    pub fn line(guide: *Guide, rule: []const u8, worker: bool, on: bool) ?[]const u8 {
        if (!on) return null;
        const hash = std.hash.Wyhash.hash(0, rule);
        for (guide.hashes[0..guide.count]) |seen| {
            if (seen == hash) return null;
        }
        if (guide.count < GUIDE_RULES_MAX) {
            guide.hashes[guide.count] = hash;
            guide.count += 1;
        }
        return if (worker) GUIDE_WORKER else GUIDE;
    }
};

const testing = std.testing;

fn section_of(policy: *const Policy) ![]u8 {
    return text(testing.allocator, policy, true);
}

test "policy_section_absent: no deny or ask rule, no bytes" {
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"exec *\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expectEqual(@as(usize, 0), block.len);
}

test "policy_section_rules: one rule per line with its why, off by the control arm" {
    var policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"exec git push *\",\"why\":\"the parent merges\"}]}",
        "{\"rules\":[{\"ask\":\"exec npm publish *\"}]}",
    }, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expect(std.mem.startsWith(u8, block, OPEN));
    try testing.expect(std.mem.endsWith(u8, block, CLOSE));
    try testing.expect(std.mem.find(
        u8,
        block,
        "deny exec git push *  (the parent merges)\n",
    ) != null);
    try testing.expect(std.mem.find(u8, block, "ask exec npm publish *\n") != null);
    try testing.expect(std.mem.find(u8, block, "file.write @ymir_state") == null);
    const off = try text(testing.allocator, &policy, enabled("0"));
    defer testing.allocator.free(off);
    try testing.expectEqual(@as(usize, 0), off.len);
    try testing.expect(enabled(null));
    try testing.expect(enabled("1"));
}

test "policy_section_effective: a more local rule hides a covered user rule, narrow rules stay" {
    var policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"ask\":\"exec git push *\"},{\"deny\":\"exec rm *\"}]}",
        "{\"rules\":[{\"deny\":\"exec curl *\"}]}",
        "{\"rules\":[{\"allow\":\"exec git *\"}]}",
    }, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expect(std.mem.find(u8, block, "ask exec git push *") == null);
    try testing.expect(std.mem.find(u8, block, "deny exec rm *") != null);
    try testing.expect(std.mem.find(u8, block, "deny exec curl *") != null);
}

test "policy_section: the cap counts the rest" {
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"rules\":[");
    for (0..80) |i| {
        if (i > 0) try json.writer.writeByte(',');
        try json.writer.print(
            "{{\"deny\":\"exec tool{d} *\",\"why\":\"rule number {d}\"}}",
            .{ i, i },
        );
    }
    try json.writer.writeAll("]}");
    var policy = try Policy.load(testing.allocator, &.{json.written()}, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expect(std.mem.find(u8, block, "more rules not listed") != null);
    try testing.expect(block.len < SECTION_BYTES_MAX + 600);
}

test "policy_section_change: a notice only when the block changed" {
    try testing.expect((try change_notice(testing.allocator, "a", "a")) == null);
    const notice = (try change_notice(testing.allocator, "a", "")).?;
    defer testing.allocator.free(notice);
    try testing.expect(std.mem.startsWith(u8, notice, "[ymir policy]"));
}

test "policy_guide_once: the first refusal by a rule gets the guide line" {
    var guide: Guide = .{};
    try testing.expectEqualStrings(GUIDE, guide.line("deny exec rm *", false, true).?);
    try testing.expect(guide.line("deny exec rm *", false, true) == null);
    try testing.expectEqualStrings(GUIDE_WORKER, guide.line("deny exec curl *", true, true).?);
    try testing.expect(guide.line("deny exec x *", false, false) == null);
}
