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
const INTRO_ASK_SUBAGENT = "An ask waits for an approval: a subagent cannot ask the user, " ++
    "so your parent decides (by its policy, or its user's card). ";
const INTRO_LIMIT =
    "Limit: this is the policy when the session started; a change arrives as a notice.\n";

pub const GUIDE = "[ymir guide] If the task needs this action: the rule refuses it in every " ++
    "form (another tool, a script, a helper), so a retry fails too. Ask the user, or report the " ++
    "block and go on with the rest.";
pub const GUIDE_SUBAGENT = "[ymir guide] If the task needs this action: the rule refuses it in " ++
    "every form (another tool, a script, a helper), so a retry fails too. Your parent decides: " ++
    "report the block with done{} or send it to the parent with msg{}.";

/// The words of the on/off switch `YMIR_POLICY_SECTION`; another word is on.
const EnvSwitch = enum { @"0", @"1" };

/// Is the block on? Only `YMIR_POLICY_SECTION=0` turns it off.
pub fn enabled(env_value: ?[]const u8) bool {
    return std.meta.stringToEnum(EnvSwitch, env_value orelse "1") != .@"0";
}

/// The kinds a role's tools can meet: a reviewer or a consultant writes no file and starts
/// or stops no subagent.
fn role_meets(role: layers.Role, kind: action.Kind) bool {
    return switch (role) {
        .main, .subagent => true,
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

/// Is `rule` of `layer` one of the block's lines: a deny or ask this role can meet that no
/// more local user-owned rule covers (a narrow layer's rules always count)?
fn effective(policy: *const Policy, layer: action.Layer, rule: *const rules.Rule) bool {
    if (rule.decision == .allow or !role_meets(policy.role, rule.kind)) return false;
    const narrow = !action.is_user_owned(layer) or policy.closed.contains(layer);
    return narrow or !overridden(policy, layer, rule);
}

/// The rule of `list` at source position `position`: a layer lists its rules in the order of
/// its file, whatever order the matcher keeps.
fn at_position(list: []const rules.Rule, position: u32) *const rules.Rule {
    assert(position < list.len);
    for (list) |*rule| {
        if (rule.source_position == position) return rule;
    }
    unreachable;
}

/// The block's lines in order: the effective rules in source order, each line once (a rule
/// whose line an earlier rule already gives is skipped). Bounded by the policy's rules.
const Lines = struct {
    policy: *const Policy,
    layer_index: u32 = 0,
    rule_index: u32 = 0,

    fn next(lines: *Lines) ?*const rules.Rule {
        while (lines.layer_index < action.TEXT_LAYERS.len) {
            const layer = action.TEXT_LAYERS[lines.layer_index];
            const list = lines.policy.layer_rules(layer);
            if (lines.rule_index >= list.len) {
                lines.layer_index += 1;
                lines.rule_index = 0;
                continue;
            }
            const rule = at_position(list, lines.rule_index);
            const before: Lines = .{
                .policy = lines.policy,
                .layer_index = lines.layer_index,
                .rule_index = lines.rule_index,
            };
            lines.rule_index += 1;
            if (!effective(lines.policy, layer, rule)) continue;
            if (!before.listed(rule)) return rule;
        }
        return null;
    }

    /// Does an effective rule before this position give the same line as `rule`?
    fn listed(end: Lines, rule: *const rules.Rule) bool {
        for (action.TEXT_LAYERS[0 .. end.layer_index + 1], 0..) |layer, index| {
            const list = end.policy.layer_rules(layer);
            const count = if (index == end.layer_index) end.rule_index else list.len;
            for (0..count) |position| {
                const earlier = at_position(list, @intCast(position));
                if (!std.mem.eql(u8, earlier.text, rule.text)) continue;
                if (!std.mem.eql(u8, earlier.why, rule.why)) continue;
                if (effective(end.policy, layer, earlier)) return true;
            }
        }
        return false;
    }

    /// The rule at `position` in its layer's source order (the storage order differs).
    fn at(list: []const rules.Rule, position: u32) *const rules.Rule {
        for (list) |*rule| {
            if (rule.source_position == position) return rule;
        }
        unreachable;
    }
};

/// Writes the block; nothing when no effective deny or ask rule applies or the block is off.
/// The lines go in order while they fit `SECTION_BYTES_MAX`; the first that does not fit
/// ends the list with the count of the lines left.
pub fn write(w: *std.Io.Writer, policy: *const Policy, on: bool) std.Io.Writer.Error!void {
    if (!on) return;
    var count: u32 = 0;
    var counting: Lines = .{ .policy = policy };
    while (counting.next()) |_| count += 1;
    if (count == 0) return;
    try w.writeAll(OPEN);
    try w.writeAll(INTRO);
    try w.writeAll(if (policy.role == .main) INTRO_ASK else INTRO_ASK_SUBAGENT);
    try w.writeAll(INTRO_LIMIT);
    var bytes: u32 = 0;
    var listed: u32 = 0;
    var lines: Lines = .{ .policy = policy };
    while (lines.next()) |rule| : (listed += 1) {
        const line_bytes: u32 = @intCast(rule.text.len + 1 + if (rule.why.len > 0)
            rule.why.len + 4
        else
            0);
        if (bytes + line_bytes > SECTION_BYTES_MAX) {
            try w.print(
                "{d} more rules not listed; a refusal names its rule.\n",
                .{count - listed},
            );
            break;
        }
        bytes += line_bytes;
        try w.writeAll(rule.text);
        if (rule.why.len > 0) try w.print("  ({s})", .{rule.why});
        try w.writeByte('\n');
    }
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
    pub fn line(guide: *Guide, rule: []const u8, subagent: bool, on: bool) ?[]const u8 {
        if (!on) return null;
        const hash = std.hash.Wyhash.hash(0, rule);
        for (guide.hashes[0..guide.count]) |seen| {
            if (seen == hash) return null;
        }
        if (guide.count < GUIDE_RULES_MAX) {
            guide.hashes[guide.count] = hash;
            guide.count += 1;
        }
        return if (subagent) GUIDE_SUBAGENT else GUIDE;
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

test "policy_section: the block bytes of each role; a repeated line is listed once" {
    var policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"exec git push *\",\"why\":\"the parent merges\"}," ++
            "{\"ask\":\"exec npm publish *\"},{\"allow\":\"file.write notes/**\"}," ++
            "{\"deny\":\"file.write secret/**\"},{\"deny\":\"spawn * model=*opus*\"}," ++
            "{\"deny\":\"exec git push *\",\"why\":\"the parent merges\"}]}",
    }, .{ .workspace = "/p" });
    defer policy.deinit();
    const head = "\n<security_policy>\nThis session has a security policy: these rules hold for " ++
        "every route (direct calls, codemode scripts, helpers, MCP tools). A deny refuses the " ++
        "call, and the refusal is final for that call: the same action in another form is " ++
        "refused too. ";
    const limit = "Limit: this is the policy when the session started; a change arrives as a " ++
        "notice.\n";
    const all = "deny exec git push *  (the parent merges)\nask exec npm publish *\n" ++
        "deny file.write secret/**\ndeny spawn * model=*opus*\n</security_policy>\n";
    const main_block = try section_of(&policy);
    defer testing.allocator.free(main_block);
    try testing.expectEqualStrings(head ++ "An ask waits for the user's approval on a card. " ++
        limit ++ all, main_block);
    policy.role = .subagent;
    const subagent_block = try section_of(&policy);
    defer testing.allocator.free(subagent_block);
    const subagent_head = head ++
        "An ask waits for an approval: a subagent cannot ask the user, " ++
        "so your parent decides (by its policy, or its user's card). ";
    try testing.expectEqualStrings(subagent_head ++ limit ++ all, subagent_block);
    policy.role = .reviewer;
    const reviewer_block = try section_of(&policy);
    defer testing.allocator.free(reviewer_block);
    try testing.expectEqualStrings(subagent_head ++ limit ++
        "deny exec git push *  (the parent merges)\nask exec npm publish *\n" ++
        "</security_policy>\n", reviewer_block);
}

test "policy_section: the first line past the cap ends the list; the count holds it" {
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"rules\":[{\"deny\":\"exec a *\",\"why\":\"");
    for (0..990) |_| try json.writer.writeByte('x');
    try json.writer.writeAll("\"},{\"deny\":\"exec b *\",\"why\":\"");
    for (0..100) |_| try json.writer.writeByte('y');
    try json.writer.writeAll("\"},{\"deny\":\"exec c *\"}]}");
    var policy = try Policy.load(testing.allocator, &.{json.written()}, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expect(std.mem.find(u8, block, "\ndeny exec a *  (xxx") != null);
    try testing.expect(std.mem.find(u8, block, "exec b *") == null);
    try testing.expect(std.mem.find(u8, block, "exec c *") == null);
    try testing.expect(std.mem.endsWith(u8, block, "x)\n2 more rules not listed; a refusal " ++
        "names its rule.\n</security_policy>\n"));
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
    try testing.expectEqualStrings(GUIDE_SUBAGENT, guide.line("deny exec curl *", true, true).?);
    try testing.expect(guide.line("deny exec x *", false, false) == null);
}

test "policy_section_absent: no policy key gives no block and no notice" {
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expectEqual(0, block.len);
    try testing.expect(std.mem.find(u8, block, "<security_policy>") == null);
    try testing.expect((try change_notice(testing.allocator, block, block)) == null);
}

test "policy_section_rules: forty long rules: the first listed, the last counted" {
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"rules\":[");
    for (0..40) |i| {
        if (i > 0) try json.writer.writeByte(',');
        try json.writer.print("{{\"deny\":\"exec tool{d:0>2} run *\",\"why\":\"rule number " ++
            "{d:0>2} of a long list of rules\"}}", .{ i, i });
    }
    try json.writer.writeAll("]}");
    var policy = try Policy.load(testing.allocator, &.{json.written()}, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expect(std.mem.find(
        u8,
        block,
        "\ndeny exec tool00 run *  (rule number 00 of a long list of rules)\n",
    ) != null);
    try testing.expect(std.mem.find(u8, block, "tool39") == null);
    try testing.expect(std.mem.find(
        u8,
        block,
        "more rules not listed; a refusal names its rule.",
    ) != null);
    try testing.expect(block.len < SECTION_BYTES_MAX + 600);
    try testing.expect(std.mem.find(u8, block, "allow") == null);
}

test "policy_section_effective: a project deny under a session allow goes, an uncovered ask stays" {
    var policy = try Policy.load(testing.allocator, &.{
        null,
        null,
        "{\"rules\":[{\"deny\":\"exec git push *\"},{\"ask\":\"exec npm publish *\"}]}",
        "{\"rules\":[{\"allow\":\"exec git *\"}]}",
    }, .{ .workspace = "/p" });
    defer policy.deinit();
    const block = try section_of(&policy);
    defer testing.allocator.free(block);
    try testing.expect(std.mem.find(u8, block, "git push") == null);
    try testing.expect(std.mem.find(u8, block, "\nask exec npm publish *\n") != null);
}

test "policy_section_change: the replacement lists the new block; equal blocks and a clear" {
    var sent_policy = try Policy.load(
        testing.allocator,
        &.{ null, null, "{\"rules\":[{\"deny\":\"exec git push *\"}]}" },
        .{ .workspace = "/p" },
    );
    defer sent_policy.deinit();
    var fresh_policy = try Policy.load(testing.allocator, &.{
        null,
        null,
        "{\"rules\":[{\"deny\":\"exec git push *\"}]}",
        "{\"rules\":[{\"ask\":\"exec npm publish *\"}]}",
    }, .{ .workspace = "/p" });
    defer fresh_policy.deinit();
    const sent = try section_of(&sent_policy);
    defer testing.allocator.free(sent);
    const fresh = try section_of(&fresh_policy);
    defer testing.allocator.free(fresh);
    try testing.expect(std.mem.find(u8, fresh, "ask exec npm publish *") != null);
    try testing.expect(std.mem.find(u8, sent, "npm publish") == null);
    try testing.expect((try change_notice(testing.allocator, sent, sent)) == null);
    const notice = (try change_notice(testing.allocator, sent, fresh)).?;
    defer testing.allocator.free(notice);
    try testing.expect(std.mem.startsWith(
        u8,
        notice,
        "[ymir policy] The security policy changed; this list replaces",
    ));
    try testing.expect(std.mem.find(u8, notice, "\nask exec npm publish *\n") != null);
    try testing.expect(std.mem.find(u8, notice, "\ndeny exec git push *\n") != null);
    // The pin adopts the fresh block: nothing to tell.
    try testing.expect((try change_notice(testing.allocator, fresh, fresh)) == null);
    // The policy goes away: one notice says so.
    const cleared = (try change_notice(testing.allocator, fresh, "")).?;
    defer testing.allocator.free(cleared);
    try testing.expect(std.mem.find(u8, cleared, "no deny or ask rules apply now") != null);
}
