//! Segmented TOON model context for active access controls (policy and OS sandbox).
//! Format follows TOON 4.4 conventions in `docs/architecture/model-text.md` using
//! `harness/model_text.zig:cell` (comma delimiter, 2-space indent, deterministic order).
//!
//! Zero-overhead invariant: when BOTH `policy_enabled == .off` and `sandbox == .off` (the
//! default), `render` and `from_stack` return an empty slice (0 bytes) with zero prompt or
//! cache overhead. When either is `.on`, only active sections are emitted.

const std = @import("std");
const action = @import("action.zig");
const layers = @import("layers.zig");
const sandbox_level = @import("../sandbox/level.zig");
const settings_layers = @import("../settings/layers.zig");
const model_text = @import("../harness/model_text.zig");

pub const OPEN = "\n<access_control>\n";
pub const CLOSE = "</access_control>\n";

/// Maximum body bytes before remaining items in a section are summarized as a count.
pub const BLOCK_BYTES_MAX: u32 = 2048;

pub const Input = struct {
    policy_enabled: layers.PolicySwitch = .off,
    policy_default: layers.PolicyDefault = .ask,
    sandbox_enabled: bool = false,
    sandbox_level: sandbox_level.Level = .off,
    sandbox_net: layers.SandboxNet = .allowlist,
    policy: ?*const layers.Policy = null,
    /// Optional explicit override for disabled capabilities; null derives from `policy` and
    /// `sandbox_enabled and sandbox_net == .off`.
    disabled_caps: ?layers.CapabilitySet = null,
    writable_dirs: []const []const u8 = &.{},
    net_allow: []const []const u8 = &.{},
    policy_grants: []const []const u8 = &.{},
    secret_grants: []const []const u8 = &.{},
    /// Bench control arm (`YMIR_POLICY_SECTION=0` sets this false).
    on: bool = true,
};

/// Builds the segmented TOON block directly from the merged settings stack, active `Policy`,
/// and effective OS sandbox level. Returns 0 bytes when both policy and sandbox are off.
pub fn from_stack(
    gpa: std.mem.Allocator,
    stack: *const settings_layers.Stack,
    policy: *const layers.Policy,
    os_level: sandbox_level.Level,
    on: bool,
) std.mem.Allocator.Error![]u8 {
    if (!on or (policy.enabled == .off and os_level == .off)) return gpa.alloc(u8, 0);

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const sandbox_on = os_level != .off;
    const effective_net = if (sandbox_on)
        effective_sandbox_net(os_level, policy.sandbox_net)
    else
        .off;
    const net_allow = if (sandbox_on and effective_net == .allowlist)
        try settings_layers.net_allow_of(scratch, stack)
    else
        &.{};
    const writable_dirs = if (sandbox_on)
        try writable_dirs_of(scratch, os_level, policy)
    else
        &.{};
    const policy_grants = if (policy.enabled == .on)
        try settings_layers.grants_of(scratch, stack, "policy_grants")
    else
        &.{};
    const secret_grants = if (policy.enabled == .on)
        try settings_layers.grants_of(scratch, stack, "secret_grants")
    else
        &.{};

    return render(gpa, .{
        .policy_enabled = policy.enabled,
        .policy_default = policy.default_decision,
        .sandbox_enabled = sandbox_on,
        .sandbox_level = os_level,
        .sandbox_net = effective_net,
        .policy = policy,
        .writable_dirs = writable_dirs,
        .net_allow = net_allow,
        .policy_grants = policy_grants,
        .secret_grants = secret_grants,
        .on = on,
    });
}

/// The capabilities codemode projects out: the `disabled_caps` the block lists for `policy`
/// and `os_level`. Empty in O(1) when policy, sandbox, and read-only mode are all off.
pub fn disabled_caps_of(
    policy: *const layers.Policy,
    os_level: sandbox_level.Level,
) layers.CapabilitySet {
    if (policy.enabled == .off and os_level == .off and policy.mode != .read_only) return .empty;
    const net_off = os_level != .off and
        effective_sandbox_net(os_level, policy.sandbox_net) == .off;
    return policy.disabled_capabilities(net_off);
}

/// The capabilities a role does not have, whatever the policy says: a role that cannot edit
/// (reviewer, eval, summarize, oracle) has no `write`.
pub fn role_caps(can_edit: bool) layers.CapabilitySet {
    var caps: layers.CapabilitySet = .empty;
    if (!can_edit) caps.insert(.write);
    return caps;
}

/// Renders the segmented TOON block for `input`. Returns 0 bytes when both policy and sandbox
/// are off (or when `input.on == false`).
pub fn render(gpa: std.mem.Allocator, input: Input) std.mem.Allocator.Error![]u8 {
    if (!input.on or (input.policy_enabled == .off and !input.sandbox_enabled)) {
        return gpa.alloc(u8, 0);
    }

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var allow_dirs: std.ArrayList([]const u8) = .empty;
    var deny_dirs: std.ArrayList([]const u8) = .empty;
    var allow_cmds: std.ArrayList([]const u8) = .empty;
    var deny_cmds: std.ArrayList([]const u8) = .empty;
    var net_allow: std.ArrayList([]const u8) = .empty;
    var deny_net: std.ArrayList([]const u8) = .empty;
    var ask_rules: std.ArrayList([]const u8) = .empty;
    var deny_rules: std.ArrayList([]const u8) = .empty;
    var closed_layers: std.ArrayList([]const u8) = .empty;
    var disabled_caps: std.ArrayList([]const u8) = .empty;

    const sandbox_net_off = input.sandbox_enabled and input.sandbox_net == .off;
    const effective_disabled: layers.CapabilitySet = if (input.disabled_caps) |explicit|
        explicit
    else if (input.policy) |policy| blk: {
        var caps = policy.disabled_capabilities(sandbox_net_off);
        if (input.policy_enabled == .off) {
            caps = .empty;
            if (sandbox_net_off) caps.insert(.http);
            if (policy.mode == .read_only) caps.insert(.write);
        }
        break :blk caps;
    } else blk: {
        var caps: layers.CapabilitySet = .empty;
        if (sandbox_net_off) caps.insert(.http);
        break :blk caps;
    };
    for (std.enums.values(layers.Capability)) |cap| {
        if (effective_disabled.contains(cap)) try disabled_caps.append(scratch, cap.name());
    }

    if (input.sandbox_enabled) {
        for (input.net_allow) |host| try append_unique(scratch, &net_allow, host);
    }

    if (input.policy_enabled == .on) {
        if (input.policy) |policy| {
            for (action.TEXT_LAYERS) |layer| {
                if (policy.closed.contains(layer)) {
                    try append_unique(scratch, &closed_layers, action.layer_name(layer));
                    continue;
                }
                for (policy.layer_rules(layer)) |rule| {
                    switch (rule.decision) {
                        .allow => switch (rule.kind) {
                            .file_read, .file_write => try append_unique(
                                scratch,
                                &allow_dirs,
                                rule.pattern,
                            ),
                            .exec, .git => try append_unique(scratch, &allow_cmds, rule.pattern),
                            .net => try append_unique(scratch, &net_allow, rule.pattern),
                            else => {},
                        },
                        .deny => switch (rule.kind) {
                            .file_read, .file_write => try append_unique(
                                scratch,
                                &deny_dirs,
                                rule.pattern,
                            ),
                            .exec, .git => try append_unique(scratch, &deny_cmds, rule.pattern),
                            .net => try append_unique(scratch, &deny_net, rule.pattern),
                            else => try append_unique(scratch, &deny_rules, rule.text),
                        },
                        .ask => try append_unique(scratch, &ask_rules, rule.text),
                    }
                }
            }
        }
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    write_block(w, .{
        .input = input,
        .allow_dirs = allow_dirs.items,
        .deny_dirs = deny_dirs.items,
        .allow_cmds = allow_cmds.items,
        .deny_cmds = deny_cmds.items,
        .net_allow = net_allow.items,
        .deny_net = deny_net.items,
        .ask_rules = ask_rules.items,
        .deny_rules = deny_rules.items,
        .closed_layers = closed_layers.items,
        .disabled_caps = disabled_caps.items,
    }) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const Sections = struct {
    input: Input,
    allow_dirs: []const []const u8,
    deny_dirs: []const []const u8,
    allow_cmds: []const []const u8,
    deny_cmds: []const []const u8,
    net_allow: []const []const u8,
    deny_net: []const []const u8,
    ask_rules: []const []const u8,
    deny_rules: []const []const u8,
    closed_layers: []const []const u8,
    disabled_caps: []const []const u8,
};
fn write_block(w: *std.Io.Writer, s: Sections) std.Io.Writer.Error!void {
    const input = s.input;
    try w.writeAll(OPEN);
    try w.writeAll("access{policy,policy_default,sandbox,sandbox_level,sandbox_net}:\n  ");
    try w.writeAll(@tagName(input.policy_enabled));
    try w.writeByte(',');
    try w.writeAll(if (input.policy_enabled == .on) @tagName(input.policy_default) else "off");
    try w.writeByte(',');
    try w.writeAll(if (input.sandbox_enabled) "on" else "off");
    try w.writeByte(',');
    try w.writeAll(if (input.sandbox_enabled) input.sandbox_level.text() else "off");
    try w.writeByte(',');
    try w.writeAll(if (input.sandbox_enabled) @tagName(input.sandbox_net) else "off");
    try w.writeByte('\n');

    var budget: u32 = BLOCK_BYTES_MAX;
    try write_list(w, &budget, "disabled_caps", s.disabled_caps);
    if (input.policy_enabled == .on) {
        try write_list(w, &budget, "closed_layers", s.closed_layers);
        try write_list(w, &budget, "allow_dirs", s.allow_dirs);
        try write_list(w, &budget, "deny_dirs", s.deny_dirs);
    }
    if (input.sandbox_enabled) {
        try write_list(w, &budget, "writable_dirs", input.writable_dirs);
    }
    if (input.policy_enabled == .on) {
        try write_list(w, &budget, "allow_cmds", s.allow_cmds);
        try write_list(w, &budget, "deny_cmds", s.deny_cmds);
        try write_list(w, &budget, "ask_rules", s.ask_rules);
        try write_list(w, &budget, "deny_rules", s.deny_rules);
    }
    try write_list(w, &budget, "net_allow", s.net_allow);
    if (input.policy_enabled == .on) {
        try write_list(w, &budget, "deny_net", s.deny_net);
        try write_list(w, &budget, "policy_grants", input.policy_grants);
        try write_list(w, &budget, "secret_grants", input.secret_grants);
    }
    try w.writeAll(CLOSE);
}

fn write_list(
    w: *std.Io.Writer,
    budget: *u32,
    name: []const u8,
    items: []const []const u8,
) std.Io.Writer.Error!void {
    if (items.len == 0 or budget.* == 0) return;
    try w.print("{s}[{d}]: ", .{ name, items.len });
    const header_cost: u32 = @intCast(@min(name.len + 12, budget.*));
    budget.* -|= header_cost;
    for (items, 0..) |item, index| {
        const item_cost: u32 = @intCast(@min(item.len + 3, std.math.maxInt(u32)));
        if (index > 0 and item_cost > budget.*) {
            try w.print(",+{d} more", .{items.len - index});
            budget.* = 0;
            break;
        }
        if (index > 0) try w.writeByte(',');
        try model_text.cell(w, item);
        budget.* -|= item_cost;
    }
    try w.writeByte('\n');
}

fn append_unique(
    arena: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    value: []const u8,
) std.mem.Allocator.Error!void {
    if (value.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(arena, value);
}

fn effective_sandbox_net(
    level: sandbox_level.Level,
    configured: layers.SandboxNet,
) layers.SandboxNet {
    return switch (level.shape().net) {
        .open => .on,
        .closed => .off,
        .setting => configured,
        .allowlist_most => switch (configured) {
            .on => .allowlist,
            else => configured,
        },
    };
}

fn writable_dirs_of(
    arena: std.mem.Allocator,
    level: sandbox_level.Level,
    policy: *const layers.Policy,
) std.mem.Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (level.shape().writes) {
        .anywhere => try out.append(arena, "anywhere(except_floor)"),
        .standard, .project => {
            if (policy.roots.workspace.len > 0) try out.append(arena, policy.roots.workspace);
            if (policy.roots.scratch.len > 0)
                try out.append(arena, policy.roots.scratch)
            else if (policy.roots.tmp.len > 0)
                try out.append(arena, policy.roots.tmp);
            if (out.items.len == 0) try out.append(arena, "workspace");
        },
        .scratch => {
            if (policy.roots.scratch.len > 0)
                try out.append(arena, policy.roots.scratch)
            else if (policy.roots.tmp.len > 0)
                try out.append(arena, policy.roots.tmp)
            else
                try out.append(arena, "scratch_only");
        },
    }
    return out.toOwnedSlice(arena);
}

const testing = std.testing;

test "toon_context: both policy and sandbox off emits 0 bytes" {
    const gpa = testing.allocator;
    const text = try render(gpa, .{
        .policy_enabled = .off,
        .sandbox_enabled = false,
    });
    defer gpa.free(text);
    try testing.expectEqual(@as(usize, 0), text.len);

    const stack = settings_layers.empty_stack();
    var policy = try layers.Policy.load(gpa, &.{}, .{ .workspace = "/repo" });
    defer policy.deinit();
    policy.enabled = .off;
    const from_default = try from_stack(gpa, &stack, &policy, .off, true);
    defer gpa.free(from_default);
    try testing.expectEqual(@as(usize, 0), from_default.len);
}

test "toon_context: policy-only on emits active policy sections without sandbox sections" {
    const gpa = testing.allocator;
    var policy = try layers.Policy.load(gpa, &.{
        "{\"allow_dirs\":[\"src/**\"],\"deny_dirs\":[\"secrets\"]," ++
            "\"allow_cmds\":[\"zig build *\"],\"deny_cmds\":[\"rm -rf *\"]," ++
            "\"allow_net\":[\"api.github.com\"]," ++
            "\"rules\":[{\"ask\":\"exec git push *\"}]}",
    }, .{ .workspace = "/repo" });
    defer policy.deinit();
    policy.enabled = .on;
    policy.default_decision = .ask;

    const text = try render(gpa, .{
        .policy_enabled = .on,
        .policy_default = .ask,
        .sandbox_enabled = false,
        .policy = &policy,
        .policy_grants = &.{"exec git push origin"},
        .secret_grants = &.{"/repo/.env"},
    });
    defer gpa.free(text);

    try testing.expect(std.mem.startsWith(u8, text, OPEN));
    try testing.expect(std.mem.endsWith(u8, text, CLOSE));
    const expected_hdr = "access{policy,policy_default,sandbox,sandbox_level,sandbox_net}:\n" ++
        "  on,ask,off,off,off\n";
    try testing.expect(std.mem.find(u8, text, expected_hdr) != null);
    try testing.expect(std.mem.find(u8, text, "allow_dirs[1]: src/**\n") != null);
    try testing.expect(std.mem.find(u8, text, "deny_dirs[1]: secrets/**\n") != null);
    try testing.expect(std.mem.find(u8, text, "allow_cmds[1]: zig build *\n") != null);
    try testing.expect(std.mem.find(u8, text, "deny_cmds[1]: rm -rf *\n") != null);
    try testing.expect(std.mem.find(u8, text, "ask_rules[1]: ask exec git push *\n") != null);
    try testing.expect(std.mem.find(u8, text, "net_allow[1]: api.github.com\n") != null);
    try testing.expect(std.mem.find(u8, text, "policy_grants[1]: exec git push origin\n") != null);
    try testing.expect(std.mem.find(u8, text, "secret_grants[1]: /repo/.env\n") != null);
    try testing.expect(std.mem.find(u8, text, "writable_dirs") == null);
}

test "toon_context: sandbox-only on emits sandbox sections without policy rules" {
    const gpa = testing.allocator;
    var policy = try layers.Policy.load(gpa, &.{
        \\{"deny_cmds":["curl *"]}
    }, .{ .workspace = "/repo", .scratch = "/tmp/scratch" });
    defer policy.deinit();
    policy.enabled = .off;
    policy.sandbox_net = .allowlist;

    var stack = settings_layers.empty_stack();
    stack.set(.project, .{ .members = &.{
        .{ .key = "sandbox", .value = "\"on\"" },
        .{ .key = "sandbox_level", .value = "\"guarded\"" },
        .{ .key = "net_allow", .value = "[\"api.github.com\",\"*.ziglang.org\"]" },
    } });

    const text = try from_stack(gpa, &stack, &policy, .guarded, true);
    defer gpa.free(text);

    try testing.expect(std.mem.find(u8, text, "  off,off,on,guarded,allowlist\n") != null);
    try testing.expect(std.mem.find(u8, text, "writable_dirs[2]: /repo,/tmp/scratch\n") != null);
    try testing.expect(
        std.mem.find(u8, text, "net_allow[2]: api.github.com,*.ziglang.org\n") != null,
    );
    try testing.expect(std.mem.find(u8, text, "deny_cmds") == null);
}

test "toon_context: both on and dynamic update transitions cleanly including back to 0 bytes" {
    const gpa = testing.allocator;
    var policy = try layers.Policy.load(gpa, &.{
        \\{"deny_cmds":["sudo *"]}
    }, .{ .workspace = "/repo" });
    defer policy.deinit();
    policy.enabled = .on;
    policy.default_decision = .deny;
    policy.sandbox_net = .off;

    var stack = settings_layers.empty_stack();
    stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "policy_default", .value = "\"deny\"" },
        .{ .key = "sandbox", .value = "\"on\"" },
        .{ .key = "sandbox_level", .value = "\"locked\"" },
    } });

    const both = try from_stack(gpa, &stack, &policy, .locked, true);
    defer gpa.free(both);
    try testing.expect(std.mem.find(u8, both, "  on,deny,on,locked,off\n") != null);
    try testing.expect(std.mem.find(u8, both, "writable_dirs[1]: scratch_only\n") != null);
    try testing.expect(std.mem.find(u8, both, "deny_cmds[1]: sudo *\n") != null);

    // Dynamic update: disable both -> returns to 0 bytes.
    policy.enabled = .off;
    const cleared = try from_stack(gpa, &stack, &policy, .off, true);
    defer gpa.free(cleared);
    try testing.expectEqual(@as(usize, 0), cleared.len);
}

test "toon_context: a role that cannot edit has no write capability" {
    try testing.expectEqual(@as(usize, 0), role_caps(true).count());
    try testing.expect(role_caps(false).contains(.write));
    try testing.expectEqual(@as(usize, 1), role_caps(false).count());
}
test "toon_context: disabled_caps emitted only when non-empty and 0 bytes when OFF" {
    const gpa = testing.allocator;

    // 1. Policy on with explicit deny_caps + wildcard inference emits disabled_caps.
    var policy = try layers.Policy.load(gpa, &.{
        "{\"deny_caps\":[\"git\",\"mcp\"],\"deny_net\":[\"*\"]}",
    }, .{ .workspace = "/repo" });
    defer policy.deinit();
    policy.enabled = .on;

    const rendered = try render(gpa, .{
        .policy_enabled = .on,
        .policy_default = .ask,
        .sandbox_enabled = false,
        .policy = &policy,
    });
    defer gpa.free(rendered);
    try testing.expect(std.mem.find(u8, rendered, "disabled_caps[3]: http,git,mcp\n") != null);

    // 2. Policy on with no disabled capabilities omits disabled_caps cleanly.
    var clean = try layers.Policy.load(gpa, &.{
        "{\"allow_cmds\":[\"zig *\"]}",
    }, .{ .workspace = "/repo" });
    defer clean.deinit();
    clean.enabled = .on;

    const clean_text = try render(gpa, .{
        .policy_enabled = .on,
        .policy_default = .ask,
        .sandbox_enabled = false,
        .policy = &clean,
    });
    defer gpa.free(clean_text);
    try testing.expect(std.mem.find(u8, clean_text, "disabled_caps") == null);

    // 3. Policy OFF and sandbox OFF emits 0 bytes even if policy had deny_caps.
    policy.enabled = .off;
    const off_text = try render(gpa, .{
        .policy_enabled = .off,
        .sandbox_enabled = false,
        .policy = &policy,
    });
    defer gpa.free(off_text);
    try testing.expectEqual(@as(usize, 0), off_text.len);
}
