//! Settings > Security access configuration: decoupled optional Policy (agent rules) and
//! OS Sandbox (shell isolation), both OFF by default, synced across Global, Project, and
//! Session layers via `settings/write`, plus secret grants revocation and `/ymir-sandbox`.
const SandboxView = @This();
const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const controls = @import("settings_controls.zig");
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
const Select = titan.components.Select;
const elements = titan.elements;
const div = elements.div;

const Context = titan.Context;
const Error = titan.context.Error;
const Allocator = std.mem.Allocator;

pub const GRANTS_MAX = 32;
pub const GRANT_PATH_BYTES_MAX = 512;
pub const RULE_TEXT_BYTES_MAX = 256;
pub const POLICY_LOG_MAX = 50;
pub const POLICY_LOG_TEXT_MAX = 256;
pub const POLICY_LOG_META_MAX = 96;

/// Closed capability set matching `server/src/policy/layers.zig` `Capability` (`deny_caps`).
pub const Capability = enum(u8) {
    shell,
    write,
    http,
    git,
    subagent,
    mcp,

    pub fn parse(text: []const u8) ?Capability {
        return std.meta.stringToEnum(Capability, text);
    }

    pub fn wire_str(cap: Capability) []const u8 {
        return @tagName(cap);
    }

    pub fn label(cap: Capability) []const u8 {
        return switch (cap) {
            .shell => "Block shell",
            .write => "Block file writes",
            .http => "Block outbound HTTP",
            .git => "Block git",
            .subagent => "Block subagents",
            .mcp => "Block MCP tools",
        };
    }

    pub fn description(cap: Capability) []const u8 {
        return switch (cap) {
            .shell => "Deny shell execution (`run{}`, `procs{}`).",
            .write => "Deny file modifications (`edit{}`, `write{}`).",
            .http => "Deny outbound HTTP requests (`http{}`).",
            .git => "Deny git operations (`git.*`).",
            .subagent => "Deny subagent and workflow delegation (`subagent.*`, `workflow.*`).",
            .mcp => "Deny external MCP tool calls (`mcp.*`).",
        };
    }

    pub fn tag_name(cap: Capability) []const u8 {
        return switch (cap) {
            .shell => "access_deny_cap_shell",
            .write => "access_deny_cap_write",
            .http => "access_deny_cap_http",
            .git => "access_deny_cap_git",
            .subagent => "access_deny_cap_subagent",
            .mcp => "access_deny_cap_mcp",
        };
    }
};

pub const CapabilitySet = std.EnumSet(Capability);
pub const Key = enum(u8) {
    policy_enabled,
    policy_default,
    sandbox,
    sandbox_level,
    sandbox_net,
    sandbox_bash,

    pub fn wire_key(key: Key) []const u8 {
        return switch (key) {
            .policy_enabled => "policy_enabled",
            .policy_default => "policy_default",
            .sandbox => "sandbox",
            .sandbox_level => "sandbox_level",
            .sandbox_net => "sandbox_net",
            .sandbox_bash => "sandbox_bash",
        };
    }
};

pub const Layer = enum(u8) {
    default,
    global,
    project_shared,
    project,
    session,

    pub fn from_wire(scope: wire.SettingLayer) Layer {
        return switch (scope) {
            .default => .default,
            .global => .global,
            .project_shared => .project_shared,
            .project => .project,
            .session => .session,
        };
    }
};

pub const TargetScope = enum(u8) {
    global,
    project,
    session,

    pub fn write_scope(scope: TargetScope) wire.WriteScope {
        return switch (scope) {
            .global => .global,
            .project => .project,
            .session => .session,
        };
    }

    pub fn layer(scope: TargetScope) Layer {
        return switch (scope) {
            .global => .global,
            .project => .project,
            .session => .session,
        };
    }

    pub fn label(scope: TargetScope) []const u8 {
        return switch (scope) {
            .global => "Global",
            .project => "Project",
            .session => "Session",
        };
    }

    pub fn storage_label(scope: TargetScope) []const u8 {
        return switch (scope) {
            .global => "~/.ymir/settings.json",
            .project => ".ymir/local/settings.json",
            .session => "Session DB override",
        };
    }

    /// `net_allow` uses `PROJECT_TOO` on the server (global, project_shared, project; not session).
    pub fn allows_net_allow(scope: TargetScope) bool {
        return switch (scope) {
            .global, .project => true,
            .session => false,
        };
    }

    /// `secret_grants` uses `PROJECT_AND_SESSION` on the server.
    pub fn allows_secret_grants(scope: TargetScope) bool {
        return switch (scope) {
            .project, .session => true,
            .global => false,
        };
    }

    pub fn from_wire_layer(layer_id: wire.SettingLayer) ?TargetScope {
        return switch (layer_id) {
            .global => .global,
            .project => .project,
            .session => .session,
            .default, .project_shared => null,
        };
    }
};

pub const PolicySwitch = enum(u8) {
    off,
    on,

    pub fn parse(text: []const u8) ?PolicySwitch {
        return std.meta.stringToEnum(PolicySwitch, text);
    }

    pub fn wire_str(mode: PolicySwitch) []const u8 {
        return @tagName(mode);
    }

    pub fn label(mode: PolicySwitch) []const u8 {
        return switch (mode) {
            .off => "OFF",
            .on => "ON",
        };
    }
};

pub const PolicyDefault = enum(u8) {
    ask,
    deny,

    pub fn parse(text: []const u8) ?PolicyDefault {
        return std.meta.stringToEnum(PolicyDefault, text);
    }

    pub fn wire_str(default: PolicyDefault) []const u8 {
        return @tagName(default);
    }

    pub fn label(default: PolicyDefault) []const u8 {
        return switch (default) {
            .ask => "Ask",
            .deny => "Deny",
        };
    }

    /// Lower rank is stricter (shared project files may only narrow).
    fn strictness(default: PolicyDefault) u8 {
        return switch (default) {
            .deny => 0,
            .ask => 1,
        };
    }
};

pub const SimpleRuleList = enum(u8) {
    allow_dirs,
    deny_dirs,
    allow_cmds,
    deny_cmds,
    allow_net,
    deny_net,

    pub fn wire_key(list: SimpleRuleList) []const u8 {
        return @tagName(list);
    }

    pub fn label(list: SimpleRuleList) []const u8 {
        return switch (list) {
            .allow_dirs => "Allow dirs",
            .deny_dirs => "Deny dirs",
            .allow_cmds => "Allow cmds",
            .deny_cmds => "Deny cmds",
            .allow_net => "Allow net",
            .deny_net => "Deny net",
        };
    }

    pub fn placeholder(list: SimpleRuleList) []const u8 {
        return switch (list) {
            .allow_dirs => "/path/to/dir or src/**",
            .deny_dirs => "/path/to/secret or ~/.ssh",
            .allow_cmds => "git status or zig build",
            .deny_cmds => "rm -rf or curl",
            .allow_net => "api.example.com or *.github.com",
            .deny_net => "blocked.example.com",
        };
    }
};

pub const SandboxMode = enum(u8) {
    on,
    off,

    pub fn parse(text: []const u8) ?SandboxMode {
        const Map = enum { on, off };
        return switch (std.meta.stringToEnum(Map, text) orelse return null) {
            .on => .on,
            .off => .off,
        };
    }

    pub fn wire_str(mode: SandboxMode) []const u8 {
        return switch (mode) {
            .on => "on",
            .off => "off",
        };
    }

    pub fn label(mode: SandboxMode) []const u8 {
        return switch (mode) {
            .on => "ON",
            .off => "OFF",
        };
    }
};

/// Exact `sandbox_level` words accepted by `server/src/sandbox/level.zig`, in slider order.
pub const SandboxLevel = enum(u8) {
    off,
    floor_state,
    floor_secrets,
    floor_startup,
    open,
    standard,
    guarded,
    locked,

    pub fn parse(text: []const u8) ?SandboxLevel {
        return std.meta.stringToEnum(SandboxLevel, text);
    }

    pub fn wire_str(level: SandboxLevel) []const u8 {
        return @tagName(level);
    }

    pub fn label(level: SandboxLevel) []const u8 {
        return switch (level) {
            .off => "Off",
            .floor_state => "Floor state",
            .floor_secrets => "Floor secrets",
            .floor_startup => "Floor startup",
            .open => "Open",
            .standard => "Standard",
            .guarded => "Guarded",
            .locked => "Locked",
        };
    }

    /// Higher rank is stricter (shared project files may only narrow).
    fn rank(level: SandboxLevel) u8 {
        return @backingInt(level);
    }
};

pub const NetPolicy = enum(u8) {
    on,
    off,
    localhost,
    allowlist,

    pub fn parse(text: []const u8) ?NetPolicy {
        const Map = enum { on, off, localhost, allowlist };
        return switch (std.meta.stringToEnum(Map, text) orelse return null) {
            .on => .on,
            .off => .off,
            .localhost => .localhost,
            .allowlist => .allowlist,
        };
    }

    pub fn wire_str(policy: NetPolicy) []const u8 {
        return switch (policy) {
            .on => "on",
            .off => "off",
            .localhost => "localhost",
            .allowlist => "allowlist",
        };
    }

    /// Lower rank is stricter (shared project files may only narrow).
    fn strictness(policy: NetPolicy) u8 {
        return switch (policy) {
            .off => 0,
            .localhost => 1,
            .allowlist => 2,
            .on => 3,
        };
    }
};

pub const BashPolicy = enum(u8) {
    ask,
    read,
    all,

    pub fn parse(text: []const u8) ?BashPolicy {
        const Map = enum { ask, read, all };
        return switch (std.meta.stringToEnum(Map, text) orelse return null) {
            .ask => .ask,
            .read => .read,
            .all => .all,
        };
    }

    pub fn wire_str(policy: BashPolicy) []const u8 {
        return switch (policy) {
            .ask => "ask",
            .read => "read",
            .all => "all",
        };
    }

    /// Lower rank is stricter (shared project files may only narrow).
    fn strictness(policy: BashPolicy) u8 {
        return switch (policy) {
            .ask => 0,
            .read => 1,
            .all => 2,
        };
    }
};

pub const RuleText = struct {
    bytes: [RULE_TEXT_BYTES_MAX]u8 = undefined,
    len: u16 = 0,

    pub fn slice(self: *const RuleText) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn init(raw: []const u8) ?RuleText {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > RULE_TEXT_BYTES_MAX) return null;
        var out: RuleText = .{ .len = @intCast(trimmed.len) };
        @memcpy(out.bytes[0..trimmed.len], trimmed);
        return out;
    }
};

pub const Value = union(enum) {
    inherit,
    policy_enabled: PolicySwitch,
    policy_default: PolicyDefault,
    sandbox: SandboxMode,
    sandbox_level: SandboxLevel,
    net: NetPolicy,
    bash: BashPolicy,

    pub fn wire_value(val: Value) wire.Value {
        return switch (val) {
            .inherit => .null,
            .policy_enabled => |p| .{ .string = p.wire_str() },
            .policy_default => |d| .{ .string = d.wire_str() },
            .sandbox => |m| .{ .string = m.wire_str() },
            .sandbox_level => |l| .{ .string = l.wire_str() },
            .net => |p| .{ .string = p.wire_str() },
            .bash => |p| .{ .string = p.wire_str() },
        };
    }
};

pub const Edit = union(enum) {
    set: struct {
        scope: TargetScope,
        key: Key,
        value: Value,
    },
    toggle_deny_cap: struct {
        scope: TargetScope,
        cap: Capability,
        deny: bool,
    },
    add_policy_rule: struct {
        scope: TargetScope,
        list: SimpleRuleList,
        text: RuleText,
    },
    remove_policy_rule: struct {
        scope: TargetScope,
        list: SimpleRuleList,
        index: u16,
    },
    add_net_allow: struct {
        scope: TargetScope,
        host: RuleText,
    },
    remove_net_allow: struct {
        scope: TargetScope,
        index: u16,
    },
    revoke_grant: struct {
        scope: TargetScope,
        index: u8,
    },
    revoke_policy_grant: struct {
        scope: TargetScope,
        index: u8,
    },
    refresh_policy_log,
};

pub const Effective = struct {
    policy_enabled: PolicySwitch = .off,
    policy_enabled_from: Layer = .default,
    policy_default: PolicyDefault = .ask,
    policy_default_from: Layer = .default,
    sandbox: SandboxMode = .off,
    sandbox_from: Layer = .default,
    sandbox_level: SandboxLevel = .standard,
    sandbox_level_from: Layer = .default,
    net: NetPolicy = .allowlist,
    net_from: Layer = .default,
    bash: BashPolicy = .all,
    bash_from: Layer = .default,
};

pub const CommandResult = union(enum) {
    not_command,
    invalid,
    set: SandboxMode,
};

pub const GrantPath = struct {
    bytes: [GRANT_PATH_BYTES_MAX]u8 = undefined,
    len: u16 = 0,

    pub fn slice(self: *const GrantPath) []const u8 {
        return self.bytes[0..self.len];
    }

    fn init(text: []const u8) ?GrantPath {
        if (text.len == 0 or text.len > GRANT_PATH_BYTES_MAX) return null;
        var out: GrantPath = .{ .len = @intCast(text.len) };
        @memcpy(out.bytes[0..text.len], text);
        return out;
    }
};

pub const GrantList = struct {
    items: [GRANTS_MAX]GrantPath = undefined,
    count: u8 = 0,

    pub fn slice(self: *const GrantList) []const GrantPath {
        return self.items[0..self.count];
    }

    pub fn clear(self: *GrantList) void {
        self.count = 0;
    }

    pub fn add(self: *GrantList, path: []const u8) void {
        if (self.count >= GRANTS_MAX) return;
        for (self.slice()) |existing| {
            if (std.mem.eql(u8, existing.slice(), path)) return;
        }
        const entry = GrantPath.init(path) orelse return;
        self.items[self.count] = entry;
        self.count += 1;
    }

    pub fn remove_at(self: *GrantList, idx: u8) void {
        if (idx >= self.count) return;
        var i: u8 = idx;
        while (i + 1 < self.count) : (i += 1) {
            self.items[i] = self.items[i + 1];
        }
        self.count -= 1;
    }
};

/// Bounded copy of one `session/policy_log` row for display in Settings > Security.
pub const PolicyLogEntry = struct {
    decision: wire.PolicyLogResult.Decision = .deny,
    at: i64 = 0,
    action_buf: [POLICY_LOG_TEXT_MAX]u8 = undefined,
    action_len: u16 = 0,
    tool_buf: [POLICY_LOG_META_MAX]u8 = undefined,
    tool_len: u8 = 0,
    rule_buf: [POLICY_LOG_TEXT_MAX]u8 = undefined,
    rule_len: u16 = 0,
    layer_buf: [POLICY_LOG_META_MAX]u8 = undefined,
    layer_len: u8 = 0,
    answer_buf: [POLICY_LOG_META_MAX]u8 = undefined,
    answer_len: u8 = 0,

    pub fn from_wire(row: wire.PolicyLogResult.Row) PolicyLogEntry {
        var out: PolicyLogEntry = .{
            .decision = row.decision,
            .at = row.at,
        };
        out.action_len = copy_clipped(&out.action_buf, row.action);
        out.tool_len = @intCast(copy_clipped(&out.tool_buf, row.tool));
        out.rule_len = copy_clipped(&out.rule_buf, row.rule);
        out.layer_len = @intCast(copy_clipped(&out.layer_buf, row.layer));
        out.answer_len = @intCast(copy_clipped(&out.answer_buf, row.answer));
        return out;
    }

    pub fn action(self: *const PolicyLogEntry) []const u8 {
        return self.action_buf[0..self.action_len];
    }

    pub fn tool(self: *const PolicyLogEntry) []const u8 {
        return self.tool_buf[0..self.tool_len];
    }

    pub fn rule(self: *const PolicyLogEntry) []const u8 {
        return self.rule_buf[0..self.rule_len];
    }

    pub fn layer(self: *const PolicyLogEntry) []const u8 {
        return self.layer_buf[0..self.layer_len];
    }

    pub fn answer(self: *const PolicyLogEntry) []const u8 {
        return self.answer_buf[0..self.answer_len];
    }

    pub fn decision_label(self: *const PolicyLogEntry) []const u8 {
        return switch (self.decision) {
            .deny => "DENY",
            .ask => "ASK",
            .sandbox_deny => "SANDBOX DENY",
        };
    }

    fn copy_clipped(dst: []u8, src: []const u8) u16 {
        const clipped = titan.markdown.clip_utf8(src, dst.len);
        @memcpy(dst[0..clipped.len], clipped);
        return @intCast(clipped.len);
    }
};

/// One scope's `policy` JSON object: `deny_caps`, 6 editable simple rule lists, plus serialized
/// preservation of any other keys (`rules`, `escalate`, etc.) so writes never drop custom rules.
pub const PolicyScopeData = struct {
    deny_caps: CapabilitySet = .empty,
    lists: std.EnumArray(SimpleRuleList, std.ArrayList([]u8)) = .initFill(.empty),
    /// Compact JSON object holding non-simple keys (e.g. `{"rules":[...]}`), or null if none.
    extra_json: ?[]u8 = null,
    has_raw_rules: bool = false,

    pub fn clear(self: *PolicyScopeData, gpa: Allocator) void {
        self.deny_caps = .empty;
        for (std.enums.values(SimpleRuleList)) |kind| {
            const list = self.lists.getPtr(kind);
            for (list.items) |item| gpa.free(item);
            list.clearRetainingCapacity();
        }
        if (self.extra_json) |buf| gpa.free(buf);
        self.extra_json = null;
        self.has_raw_rules = false;
    }
    pub fn deinit(self: *PolicyScopeData, gpa: Allocator) void {
        self.clear(gpa);
        for (std.enums.values(SimpleRuleList)) |kind| {
            self.lists.getPtr(kind).deinit(gpa);
        }
    }

    pub fn items_of(self: *const PolicyScopeData, kind: SimpleRuleList) []const []u8 {
        return self.lists.getPtrConst(kind).items;
    }

    pub fn total_simple_rules(self: *const PolicyScopeData) usize {
        var total: usize = 0;
        for (std.enums.values(SimpleRuleList)) |kind| {
            total += self.lists.getPtrConst(kind).items.len;
        }
        return total;
    }

    pub fn add_item(
        self: *PolicyScopeData,
        gpa: Allocator,
        kind: SimpleRuleList,
        raw: []const u8,
    ) Allocator.Error!bool {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return false;
        const list = self.lists.getPtr(kind);
        for (list.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) return false;
        }
        const copy = try gpa.dupe(u8, trimmed);
        errdefer gpa.free(copy);
        try list.append(gpa, copy);
        return true;
    }

    pub fn remove_item(
        self: *PolicyScopeData,
        gpa: Allocator,
        kind: SimpleRuleList,
        index: u16,
    ) bool {
        const list = self.lists.getPtr(kind);
        if (index >= list.items.len) return false;
        const removed = list.orderedRemove(index);
        gpa.free(removed);
        return true;
    }

    pub fn set_deny_cap(self: *PolicyScopeData, cap: Capability, deny: bool) bool {
        if (self.deny_caps.contains(cap) == deny) return false;
        self.deny_caps.setPresent(cap, deny);
        return true;
    }

    pub fn load_value(self: *PolicyScopeData, gpa: Allocator, val: wire.Value) void {
        self.clear(gpa);
        const obj = switch (val) {
            .object => |o| o,
            else => return,
        };
        var extras: std.json.ObjectMap = .empty;
        defer extras.deinit(gpa);
        const SpecialKey = enum { rules, deny_caps };
        var it = obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.meta.stringToEnum(SimpleRuleList, key)) |kind| {
                if (entry.value_ptr.* == .array) {
                    for (entry.value_ptr.array.items) |elem| {
                        if (elem != .string) continue;
                        _ = self.add_item(gpa, kind, elem.string) catch |err| {
                            std.log.warn("access: rule load: {s}", .{@errorName(err)});
                            return;
                        };
                    }
                }
            } else if (std.meta.stringToEnum(SpecialKey, key) == .deny_caps) {
                self.deny_caps = parse_deny_caps_val(entry.value_ptr.*);
            } else {
                if (std.meta.stringToEnum(SpecialKey, key) == .rules) self.has_raw_rules = true;
                extras.put(gpa, key, entry.value_ptr.*) catch |err| {
                    std.log.warn("access: policy extra load failed: {s}", .{@errorName(err)});
                    return;
                };
            }
        }
        if (extras.count() > 0) {
            self.extra_json = std.json.Stringify.valueAlloc(
                gpa,
                wire.Value{ .object = extras },
                .{},
            ) catch null;
        }
    }

    /// Build the wire JSON object for `settings/write` (`key = "policy"`), preserving all
    /// non-simple keys (`rules`, etc.). Returns `.null` when completely empty.
    pub fn build_wire_value(
        self: *const PolicyScopeData,
        arena: Allocator,
    ) Allocator.Error!wire.Value {
        var obj: std.json.ObjectMap = .empty;
        const SpecialKey = enum { deny_caps };
        if (self.extra_json) |raw_json| {
            const parsed = std.json.parseFromSliceLeaky(
                wire.Value,
                arena,
                raw_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (parsed) |val| {
                if (val == .object) {
                    var it = val.object.iterator();
                    while (it.next()) |entry| {
                        const key_name = entry.key_ptr.*;
                        if (std.meta.stringToEnum(SimpleRuleList, key_name) != null) continue;
                        if (std.meta.stringToEnum(SpecialKey, key_name) == .deny_caps) continue;
                        try obj.put(arena, try arena.dupe(u8, key_name), entry.value_ptr.*);
                    }
                }
            }
        }
        if (self.deny_caps.count() > 0) {
            var arr: std.json.Array = .empty;
            for (std.enums.values(Capability)) |cap| {
                if (self.deny_caps.contains(cap)) {
                    try arr.append(arena, .{ .string = try arena.dupe(u8, cap.wire_str()) });
                }
            }
            try obj.put(arena, "deny_caps", .{ .array = arr });
        }
        for (std.enums.values(SimpleRuleList)) |kind| {
            const items = self.lists.getPtrConst(kind).items;
            if (items.len == 0) continue;
            var arr: std.json.Array = .empty;
            for (items) |item| {
                try arr.append(arena, .{ .string = try arena.dupe(u8, item) });
            }
            try obj.put(arena, kind.wire_key(), .{ .array = arr });
        }
        if (obj.count() == 0) return .null;
        return .{ .object = obj };
    }
};

/// One scope's `net_allow` host list (`global` or `project`).
pub const HostList = struct {
    items: std.ArrayList([]u8) = .empty,

    pub fn clear(self: *HostList, gpa: Allocator) void {
        for (self.items.items) |host| gpa.free(host);
        self.items.clearRetainingCapacity();
    }

    pub fn deinit(self: *HostList, gpa: Allocator) void {
        self.clear(gpa);
        self.items.deinit(gpa);
    }

    pub fn add(self: *HostList, gpa: Allocator, raw: []const u8) Allocator.Error!bool {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return false;
        for (self.items.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) return false;
        }
        const copy = try gpa.dupe(u8, trimmed);
        errdefer gpa.free(copy);
        try self.items.append(gpa, copy);
        return true;
    }

    pub fn remove_at(self: *HostList, gpa: Allocator, index: u16) bool {
        if (index >= self.items.items.len) return false;
        const removed = self.items.orderedRemove(index);
        gpa.free(removed);
        return true;
    }

    pub fn load_value(self: *HostList, gpa: Allocator, val: wire.Value) void {
        self.clear(gpa);
        const arr = switch (val) {
            .array => |a| a,
            else => return,
        };
        for (arr.items) |elem| {
            if (elem != .string) continue;
            _ = self.add(gpa, elem.string) catch |err| {
                std.log.warn("access: net_allow load failed: {s}", .{@errorName(err)});
                return;
            };
        }
    }

    pub fn build_wire_value(self: *const HostList, arena: Allocator) Allocator.Error!wire.Value {
        if (self.items.items.len == 0) return .null;
        var arr: std.json.Array = .empty;
        for (self.items.items) |host| {
            try arr.append(arena, .{ .string = try arena.dupe(u8, host) });
        }
        return .{ .array = arr };
    }
};

selected_scope: TargetScope = .global,
selected_rule_list: SimpleRuleList = .allow_dirs,
policy_input_bytes: [RULE_TEXT_BYTES_MAX]u8 = @splat(0),
policy_input_len: u16 = 0,
net_allow_input_bytes: [RULE_TEXT_BYTES_MAX]u8 = @splat(0),
net_allow_input_len: u16 = 0,

policy_enabled_layers: std.EnumArray(Layer, ?PolicySwitch) = .initFill(null),
policy_default_layers: std.EnumArray(Layer, ?PolicyDefault) = .initFill(null),
sandbox_layers: std.EnumArray(Layer, ?SandboxMode) = .initFill(null),
sandbox_level_layers: std.EnumArray(Layer, ?SandboxLevel) = .initFill(null),
net_layers: std.EnumArray(Layer, ?NetPolicy) = .initFill(null),
bash_layers: std.EnumArray(Layer, ?BashPolicy) = .initFill(null),
policy_scopes: std.EnumArray(TargetScope, PolicyScopeData) = .initFill(.{}),
shared_deny_caps: CapabilitySet = .empty,
net_allow_scopes: std.EnumArray(TargetScope, HostList) = .initFill(.{}),
grants: std.EnumArray(TargetScope, GrantList) = .initFill(.{}),
policy_grants: std.EnumArray(TargetScope, GrantList) = .initFill(.{}),
policy_log: [POLICY_LOG_MAX]PolicyLogEntry = undefined,
policy_log_len: u16 = 0,
policy_log_loaded: bool = false,
policy_log_error_buf: [160]u8 = undefined,
policy_log_error_len: u16 = 0,

pub fn deinit(self: *SandboxView, gpa: Allocator) void {
    for (std.enums.values(TargetScope)) |scope| {
        self.policy_scopes.getPtr(scope).deinit(gpa);
        self.net_allow_scopes.getPtr(scope).deinit(gpa);
    }
}

/// Clears cached server settings (scalar layers, policy rules, allowed hosts, grants, audit log).
/// Call on session switch and before applying a full `settings/read` snapshot because omitted
/// keys mean unset in every layer.
pub fn clear_settings(self: *SandboxView, gpa: Allocator) void {
    self.policy_enabled_layers = .initFill(null);
    self.policy_default_layers = .initFill(null);
    self.sandbox_layers = .initFill(null);
    self.sandbox_level_layers = .initFill(null);
    self.net_layers = .initFill(null);
    self.bash_layers = .initFill(null);
    self.shared_deny_caps = .empty;
    for (std.enums.values(TargetScope)) |scope| {
        self.policy_scopes.getPtr(scope).clear(gpa);
        self.net_allow_scopes.getPtr(scope).clear(gpa);
        self.grants.getPtr(scope).clear();
        self.policy_grants.getPtr(scope).clear();
    }
    self.clear_policy_log();
}

pub fn clear_policy_log(self: *SandboxView) void {
    self.policy_log_len = 0;
    self.policy_log_loaded = false;
    self.policy_log_error_len = 0;
}

pub fn take_policy_log(self: *SandboxView, result: wire.PolicyLogResult) void {
    const count = @min(result.events.len, POLICY_LOG_MAX);
    for (result.events[0..count], 0..) |row, idx| {
        self.policy_log[idx] = PolicyLogEntry.from_wire(row);
    }
    self.policy_log_len = @intCast(count);
    self.policy_log_loaded = true;
    self.policy_log_error_len = 0;
}

pub fn take_policy_log_error(self: *SandboxView, msg: []const u8) void {
    const clipped = titan.markdown.clip_utf8(msg, self.policy_log_error_buf.len);
    @memcpy(self.policy_log_error_buf[0..clipped.len], clipped);
    self.policy_log_error_len = @intCast(clipped.len);
    self.policy_log_loaded = true;
}

pub fn policy_log_slice(self: *const SandboxView) []const PolicyLogEntry {
    return self.policy_log[0..self.policy_log_len];
}

pub fn effective_deny_caps(self: *const SandboxView) CapabilitySet {
    var all = self.shared_deny_caps;
    for (std.enums.values(TargetScope)) |scope| {
        all.setUnion(self.policy_scopes.getPtrConst(scope).deny_caps);
    }
    return all;
}

pub fn deny_caps_other_scopes(self: *const SandboxView, current: TargetScope) CapabilitySet {
    var other = self.shared_deny_caps;
    for (std.enums.values(TargetScope)) |scope| {
        if (scope == current) continue;
        other.setUnion(self.policy_scopes.getPtrConst(scope).deny_caps);
    }
    return other;
}

/// Parse `/ymir-sandbox on|off` typed in the composer.
pub fn parse_command(text: []const u8) CommandResult {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const prefix = "/ymir-sandbox";
    if (!std.mem.eql(u8, trimmed, prefix) and !std.mem.startsWith(u8, trimmed, prefix ++ " ")) {
        return .not_command;
    }
    const arg = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
    const mode = SandboxMode.parse(arg) orelse return .invalid;
    return .{ .set = mode };
}

/// Name the layer that supplied a value.
pub fn layer_name(layer: Layer) []const u8 {
    return switch (layer) {
        .default => "the default",
        .global => "the global setting",
        .project_shared => "the project's shared file",
        .project => "the project",
        .session => "the session",
    };
}

/// Read policy, sandbox, net_allow, and secret grants (with full layer chains) from `SettingValue`.
pub fn take_setting(self: *SandboxView, gpa: Allocator, setting: wire.SettingValue) void {
    const Known = enum {
        policy_enabled,
        policy_default,
        policy,
        sandbox,
        sandbox_level,
        sandbox_net,
        net_allow,
        sandbox_bash,
        secret_grants,
        policy_grants,
    };
    const which = std.meta.stringToEnum(Known, setting.key) orelse return;
    switch (which) {
        .policy_enabled => load_scalar_layers(
            PolicySwitch,
            &self.policy_enabled_layers,
            setting,
            parse_policy_switch_val,
        ),
        .policy_default => load_scalar_layers(
            PolicyDefault,
            &self.policy_default_layers,
            setting,
            parse_policy_default_val,
        ),
        .sandbox => load_scalar_layers(
            SandboxMode,
            &self.sandbox_layers,
            setting,
            parse_sandbox_val,
        ),
        .sandbox_level => load_scalar_layers(
            SandboxLevel,
            &self.sandbox_level_layers,
            setting,
            parse_sandbox_level_val,
        ),
        .sandbox_net => load_scalar_layers(
            NetPolicy,
            &self.net_layers,
            setting,
            parse_net_val,
        ),
        .sandbox_bash => load_scalar_layers(
            BashPolicy,
            &self.bash_layers,
            setting,
            parse_bash_val,
        ),
        .policy => {
            if (setting.chain.len > 0) {
                self.shared_deny_caps = .empty;
                for (std.enums.values(TargetScope)) |scope| {
                    self.policy_scopes.getPtr(scope).clear(gpa);
                }
                for (setting.chain) |entry| {
                    if (entry.refused) continue;
                    if (entry.scope == .project_shared) {
                        self.shared_deny_caps = parse_policy_obj_deny_caps(entry.value);
                        continue;
                    }
                    const scope = TargetScope.from_wire_layer(entry.scope) orelse continue;
                    self.policy_scopes.getPtr(scope).load_value(gpa, entry.value);
                }
            } else if (setting.scope) |wire_scope| {
                if (wire_scope == .project_shared) {
                    self.shared_deny_caps = parse_policy_obj_deny_caps(setting.value);
                } else if (TargetScope.from_wire_layer(wire_scope)) |scope| {
                    self.policy_scopes.getPtr(scope).load_value(gpa, setting.value);
                }
            } else if (setting.value == .null) {
                self.shared_deny_caps = .empty;
                for (std.enums.values(TargetScope)) |scope| {
                    self.policy_scopes.getPtr(scope).clear(gpa);
                }
            }
        },
        .net_allow => {
            if (setting.chain.len > 0) {
                self.net_allow_scopes.getPtr(.global).clear(gpa);
                self.net_allow_scopes.getPtr(.project).clear(gpa);
                for (setting.chain) |entry| {
                    if (entry.refused) continue;
                    const scope = TargetScope.from_wire_layer(entry.scope) orelse continue;
                    if (!scope.allows_net_allow()) continue;
                    self.net_allow_scopes.getPtr(scope).load_value(gpa, entry.value);
                }
            } else if (setting.scope) |wire_scope| {
                if (TargetScope.from_wire_layer(wire_scope)) |scope| {
                    if (scope.allows_net_allow()) {
                        self.net_allow_scopes.getPtr(scope).load_value(gpa, setting.value);
                    }
                }
            } else if (setting.value == .null) {
                self.net_allow_scopes.getPtr(.global).clear(gpa);
                self.net_allow_scopes.getPtr(.project).clear(gpa);
            }
        },
        .secret_grants => load_scoped_grants(&self.grants, setting),
        .policy_grants => load_scoped_grants(&self.policy_grants, setting),
    }
}

fn load_scalar_layers(
    comptime T: type,
    target: *std.EnumArray(Layer, ?T),
    setting: wire.SettingValue,
    parse_fn: fn (wire.Value) ?T,
) void {
    if (setting.chain.len > 0) {
        target.* = .initFill(null);
        for (setting.chain) |entry| {
            if (entry.refused) continue;
            target.set(Layer.from_wire(entry.scope), parse_fn(entry.value));
        }
    } else if (setting.scope) |scope| {
        target.set(Layer.from_wire(scope), parse_fn(setting.value));
    }
}

/// Update one scoped scalar layer locally right after a successful `settings/write`.
pub fn apply_write(
    self: *SandboxView,
    scope: TargetScope,
    key: Key,
    value: Value,
) void {
    const layer = scope.layer();
    switch (key) {
        .policy_enabled => self.policy_enabled_layers.set(layer, switch (value) {
            .policy_enabled => |p| p,
            else => null,
        }),
        .policy_default => self.policy_default_layers.set(layer, switch (value) {
            .policy_default => |d| d,
            else => null,
        }),
        .sandbox => self.sandbox_layers.set(layer, switch (value) {
            .sandbox => |m| m,
            else => null,
        }),
        .sandbox_level => self.sandbox_level_layers.set(layer, switch (value) {
            .sandbox_level => |l| l,
            else => null,
        }),
        .sandbox_net => self.net_layers.set(layer, switch (value) {
            .net => |p| p,
            else => null,
        }),
        .sandbox_bash => self.bash_layers.set(layer, switch (value) {
            .bash => |p| p,
            else => null,
        }),
    }
}

pub fn apply_deny_cap(
    self: *SandboxView,
    scope: TargetScope,
    cap: Capability,
    deny: bool,
) bool {
    return self.policy_scopes.getPtr(scope).set_deny_cap(cap, deny);
}

pub fn apply_policy_add(
    self: *SandboxView,
    gpa: Allocator,
    scope: TargetScope,
    list: SimpleRuleList,
    text: []const u8,
) Allocator.Error!bool {
    return self.policy_scopes.getPtr(scope).add_item(gpa, list, text);
}
pub fn apply_policy_remove(
    self: *SandboxView,
    gpa: Allocator,
    scope: TargetScope,
    list: SimpleRuleList,
    index: u16,
) bool {
    return self.policy_scopes.getPtr(scope).remove_item(gpa, list, index);
}

pub fn build_policy_value(
    self: *const SandboxView,
    arena: Allocator,
    scope: TargetScope,
) Allocator.Error!wire.Value {
    return self.policy_scopes.getPtrConst(scope).build_wire_value(arena);
}

pub fn apply_net_allow_add(
    self: *SandboxView,
    gpa: Allocator,
    scope: TargetScope,
    host: []const u8,
) Allocator.Error!bool {
    if (!scope.allows_net_allow()) return false;
    return self.net_allow_scopes.getPtr(scope).add(gpa, host);
}

pub fn apply_net_allow_remove(
    self: *SandboxView,
    gpa: Allocator,
    scope: TargetScope,
    index: u16,
) bool {
    if (!scope.allows_net_allow()) return false;
    return self.net_allow_scopes.getPtr(scope).remove_at(gpa, index);
}

pub fn build_net_allow_value(
    self: *const SandboxView,
    arena: Allocator,
    scope: TargetScope,
) Allocator.Error!wire.Value {
    std.debug.assert(scope.allows_net_allow());
    return self.net_allow_scopes.getPtrConst(scope).build_wire_value(arena);
}

/// Combine default -> global -> project_shared (narrowing only) -> project -> session.
pub fn combine_layers(self: *const SandboxView) Effective {
    var eff: Effective = .{};

    // 1. Default layer
    if (self.policy_enabled_layers.get(.default)) |v| {
        eff.policy_enabled = v;
        eff.policy_enabled_from = .default;
    }
    if (self.policy_default_layers.get(.default)) |v| {
        eff.policy_default = v;
        eff.policy_default_from = .default;
    }
    if (self.sandbox_layers.get(.default)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .default;
    }
    if (self.sandbox_level_layers.get(.default)) |v| {
        eff.sandbox_level = v;
        eff.sandbox_level_from = .default;
    }
    if (self.net_layers.get(.default)) |v| {
        eff.net = v;
        eff.net_from = .default;
    }
    if (self.bash_layers.get(.default)) |v| {
        eff.bash = v;
        eff.bash_from = .default;
    }

    // 2. Global layer
    if (self.policy_enabled_layers.get(.global)) |v| {
        eff.policy_enabled = v;
        eff.policy_enabled_from = .global;
    }
    if (self.policy_default_layers.get(.global)) |v| {
        eff.policy_default = v;
        eff.policy_default_from = .global;
    }
    if (self.sandbox_layers.get(.global)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .global;
    }
    if (self.sandbox_level_layers.get(.global)) |v| {
        eff.sandbox_level = v;
        eff.sandbox_level_from = .global;
    }
    if (self.net_layers.get(.global)) |v| {
        eff.net = v;
        eff.net_from = .global;
    }
    if (self.bash_layers.get(.global)) |v| {
        eff.bash = v;
        eff.bash_from = .global;
    }

    // 3. Shared project layer: may only narrow.
    if (self.policy_enabled_layers.get(.project_shared)) |v| {
        if (v == .on and eff.policy_enabled == .off) {
            eff.policy_enabled = .on;
            eff.policy_enabled_from = .project_shared;
        }
    }
    if (self.policy_default_layers.get(.project_shared)) |v| {
        if (v.strictness() < eff.policy_default.strictness()) {
            eff.policy_default = v;
            eff.policy_default_from = .project_shared;
        }
    }
    if (self.sandbox_layers.get(.project_shared)) |v| {
        if (v == .on and eff.sandbox == .off) {
            eff.sandbox = .on;
            eff.sandbox_from = .project_shared;
        }
    }
    if (self.sandbox_level_layers.get(.project_shared)) |v| {
        if (v.rank() > eff.sandbox_level.rank()) {
            eff.sandbox_level = v;
            eff.sandbox_level_from = .project_shared;
        }
    }
    if (self.net_layers.get(.project_shared)) |v| {
        if (v.strictness() < eff.net.strictness()) {
            eff.net = v;
            eff.net_from = .project_shared;
        }
    }
    if (self.bash_layers.get(.project_shared)) |v| {
        if (v.strictness() < eff.bash.strictness()) {
            eff.bash = v;
            eff.bash_from = .project_shared;
        }
    }

    // 4. Local project layer
    if (self.policy_enabled_layers.get(.project)) |v| {
        eff.policy_enabled = v;
        eff.policy_enabled_from = .project;
    }
    if (self.policy_default_layers.get(.project)) |v| {
        eff.policy_default = v;
        eff.policy_default_from = .project;
    }
    if (self.sandbox_layers.get(.project)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .project;
    }
    if (self.sandbox_level_layers.get(.project)) |v| {
        eff.sandbox_level = v;
        eff.sandbox_level_from = .project;
    }
    if (self.net_layers.get(.project)) |v| {
        eff.net = v;
        eff.net_from = .project;
    }
    if (self.bash_layers.get(.project)) |v| {
        eff.bash = v;
        eff.bash_from = .project;
    }

    // 5. Session layer
    if (self.policy_enabled_layers.get(.session)) |v| {
        eff.policy_enabled = v;
        eff.policy_enabled_from = .session;
    }
    if (self.policy_default_layers.get(.session)) |v| {
        eff.policy_default = v;
        eff.policy_default_from = .session;
    }
    if (self.sandbox_layers.get(.session)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .session;
    }
    if (self.sandbox_level_layers.get(.session)) |v| {
        eff.sandbox_level = v;
        eff.sandbox_level_from = .session;
    }
    if (self.net_layers.get(.session)) |v| {
        eff.net = v;
        eff.net_from = .session;
    }
    if (self.bash_layers.get(.session)) |v| {
        eff.bash = v;
        eff.bash_from = .session;
    }

    return eff;
}

/// Format the concise effective status banner shown at the top of Access settings.
pub fn format_effective_banner(eff: Effective, buf: []u8) []const u8 {
    if (eff.policy_enabled == .off and eff.sandbox == .off) {
        return std.mem.print(
            buf,
            "Effective: Policy OFF · OS Sandbox OFF (fast default)",
            .{},
        ) catch "Effective: Policy OFF · OS Sandbox OFF (fast default)";
    }
    var pol_buf: [96]u8 = undefined;
    const pol_part = if (eff.policy_enabled == .on)
        std.mem.print(
            &pol_buf,
            "Policy ON ({s}, from {s})",
            .{ eff.policy_default.wire_str(), layer_name(eff.policy_enabled_from) },
        ) catch "Policy ON"
    else
        "Policy OFF";

    var sb_buf: [128]u8 = undefined;
    const sb_part = if (eff.sandbox == .on)
        std.mem.print(
            &sb_buf,
            "OS Sandbox ON ({s}, net {s}, from {s})",
            .{
                eff.sandbox_level.wire_str(),
                eff.net.wire_str(),
                layer_name(eff.sandbox_from),
            },
        ) catch "OS Sandbox ON"
    else
        "OS Sandbox OFF";

    return std.mem.print(buf, "Effective: {s} · {s}", .{ pol_part, sb_part }) catch
        "Effective: custom access";
}

/// Draw the decoupled Policy + OS Sandbox Access view with Global / Project / Session scopes.
pub fn draw(
    self: *SandboxView,
    ctx: *Context,
    has_project: bool,
    has_session: bool,
) Error!?Edit {
    var edit: ?Edit = null;
    const eff = self.combine_layers();

    // Ensure selected scope is available.
    if (self.selected_scope == .session and !has_session) {
        self.selected_scope = if (has_project) .project else .global;
    }
    if (self.selected_scope == .project and !has_project) {
        self.selected_scope = .global;
    }

    // 0. Effective summary banner
    {
        var banner_buf: [256]u8 = undefined;
        const banner_text = format_effective_banner(eff, &banner_buf);
        const active_any = eff.policy_enabled == .on or eff.sandbox == .on;
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(
            ctx,
            div()
                .at(@src())
                .tag("access_effective_banner")
                .w(.grow)
                .px(.md)
                .py(.sm)
                .bg(.surface)
                .border(.thin)
                .border_color(if (active_any) .accent else .border)
                .rounded(.round)
                .child(elements.text(banner_text)
                .text_role(.small)
                .text_color(if (active_any) .text else .muted)),
        );
    }

    // Scope selector: Global / Project / Session
    {
        var scopes_buf: [3]TargetScope = undefined;
        var labels_buf: [3][]const u8 = undefined;
        var count: usize = 0;
        scopes_buf[count] = .global;
        labels_buf[count] = TargetScope.global.label();
        count += 1;
        if (has_project) {
            scopes_buf[count] = .project;
            labels_buf[count] = TargetScope.project.label();
            count += 1;
        }
        if (has_session) {
            scopes_buf[count] = .session;
            labels_buf[count] = TargetScope.session.label();
            count += 1;
        }
        var picked: u32 = 0;
        for (scopes_buf[0..count], 0..) |s, idx| {
            if (s == self.selected_scope) picked = @intCast(idx);
        }
        var desc_buf: [160]u8 = undefined;
        const scope_desc = std.mem.print(
            &desc_buf,
            "Editing {s} ({s}). Session overrides Project; Project overrides Global.",
            .{ self.selected_scope.label(), self.selected_scope.storage_label() },
        ) catch self.selected_scope.storage_label();
        _ = try SettingsRow.new("Configuration scope")
            .description(scope_desc)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (try titan.Segmented.new(&picked, labels_buf[0..count])
            .tag("access_scope_selector")
            .show(ctx, @src()))
        {
            if (picked < count) {
                self.selected_scope = scopes_buf[picked];
                ctx.refresh(@src());
            }
        }
    }

    const scope = self.selected_scope;
    const layer = scope.layer();

    // 1. Policy (Agent rules) card/section — default OFF
    try SectionHeader.new("Policy (Agent rules)").tag("access_policy_section").show(ctx, @src());
    {
        const cur = self.policy_enabled_layers.get(layer);
        const at: u32 = if (cur) |p| switch (p) {
            .off => 1,
            .on => 2,
        } else 0;
        var desc_buf: [160]u8 = undefined;
        const desc = std.mem.print(
            &desc_buf,
            "Evaluate policy rules on tool calls (off by default). Effective: {s} (from {s}).",
            .{ eff.policy_enabled.label(), layer_name(eff.policy_enabled_from) },
        ) catch "Evaluate policy rules on tool calls (off by default).";
        const row = try SettingsRow.new("Policy gate")
            .key(.{ .number = 10 })
            .description(desc)
            .dirty(at != 0)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset and edit == null) {
            edit = .{ .set = .{ .scope = scope, .key = .policy_enabled, .value = .inherit } };
        }
        const opts = [_][]const u8{ "Inherit", "Off", "On" };
        var picked = at;
        if (try titan.Segmented.new(&picked, &opts)
            .key(.{ .number = 10 })
            .tag("access_policy_enabled")
            .accessible_label("Policy gate")
            .show(ctx, @src()) and picked != at and edit == null)
        {
            const val: Value = switch (picked) {
                0 => .inherit,
                1 => .{ .policy_enabled = .off },
                else => .{ .policy_enabled = .on },
            };
            edit = .{ .set = .{ .scope = scope, .key = .policy_enabled, .value = val } };
        }
    }
    {
        const cur = self.policy_default_layers.get(layer);
        const at: u32 = if (cur) |d| switch (d) {
            .ask => 1,
            .deny => 2,
        } else 0;
        var desc_buf: [180]u8 = undefined;
        const active_hint = if (eff.policy_enabled == .on) "Active" else "Used when Policy is ON";
        const desc = std.mem.print(
            &desc_buf,
            "Fallback when no rule matches ({s}). Effective: {s} (from {s}).",
            .{ active_hint, eff.policy_default.wire_str(), layer_name(eff.policy_default_from) },
        ) catch "Fallback decision when no rule matches.";
        const row = try SettingsRow.new("Policy default")
            .key(.{ .number = 11 })
            .description(desc)
            .dirty(at != 0)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset and edit == null) {
            edit = .{ .set = .{ .scope = scope, .key = .policy_default, .value = .inherit } };
        }
        const opts = [_][]const u8{ "Inherit", "Ask", "Deny" };
        var picked = at;
        if (try titan.Segmented.new(&picked, &opts)
            .key(.{ .number = 11 })
            .tag("access_policy_default")
            .accessible_label("Policy default")
            .show(ctx, @src()) and picked != at and edit == null)
        {
            const val: Value = switch (picked) {
                0 => .inherit,
                1 => .{ .policy_default = .ask },
                else => .{ .policy_default = .deny },
            };
            edit = .{ .set = .{ .scope = scope, .key = .policy_default, .value = val } };
        }
    }

    // Capability deny_caps toggles for the selected scope (union across active layers)
    {
        const scope_caps = self.policy_scopes.getPtrConst(scope).deny_caps;
        const other_caps = self.deny_caps_other_scopes(scope);
        const cap_hint = if (eff.policy_enabled == .on) "Active" else "Used when Policy is ON";
        for (std.enums.values(Capability), 0..) |cap, idx| {
            const denied_here = scope_caps.contains(cap);
            const denied_elsewhere = other_caps.contains(cap);
            var desc_buf: [192]u8 = undefined;
            const desc = if (denied_elsewhere and !denied_here)
                std.mem.print(
                    &desc_buf,
                    "{s} Also blocked by another scope ({s}).",
                    .{ cap.description(), cap_hint },
                ) catch cap.description()
            else
                std.mem.print(
                    &desc_buf,
                    "{s} ({s}).",
                    .{ cap.description(), cap_hint },
                ) catch cap.description();
            const key_num: u64 = 100 + idx;
            const row = try SettingsRow.new(cap.label())
                .key(.{ .number = key_num })
                .description(desc)
                .dirty(denied_here)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            if (row.reset and denied_here and edit == null) {
                edit = .{ .toggle_deny_cap = .{ .scope = scope, .cap = cap, .deny = false } };
            }
            var on = denied_here;
            if (try titan.Toggle.draw(ctx, @src(), "", &on, .{
                .key = .{ .number = key_num },
                .tag = cap.tag_name(),
            }) and on != denied_here and edit == null) {
                edit = .{ .toggle_deny_cap = .{ .scope = scope, .cap = cap, .deny = on } };
            }
        }
    }

    // Simple policy rule lists for the selected scope
    {
        const policy_data = self.policy_scopes.getPtrConst(scope);
        var list_labels: [6][]const u8 = undefined;
        for (std.enums.values(SimpleRuleList), 0..) |kind, idx| {
            list_labels[idx] = kind.label();
        }
        var rule_desc_buf: [192]u8 = undefined;
        const rule_desc = std.mem.print(
            &rule_desc_buf,
            "Add simple allow/deny rules to {s} policy (preserves any existing custom rules).",
            .{scope.label()},
        ) catch "Add simple allow/deny rules to policy.";
        _ = try SettingsRow.new("Policy rules")
            .key(.{ .number = 12 })
            .description(rule_desc)
            .control_below(true)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);

        const controls_row = try elements.open(ctx).begin_and_close(
            ctx,
            div().at(@src()).w(.grow).gap(.sm).items_center(),
        );
        defer controls_row.end(ctx);

        var list_idx: u32 = @backingInt(self.selected_rule_list);
        if ((try Select.new(&list_idx, &list_labels)
            .tag("access_policy_list_kind")
            .width(controls.capped_px(ctx, 130, 14))
            .tab_navigates(true)
            .show(ctx, @src())).changed)
        {
            self.selected_rule_list = @fromBackingInt(@as(u8, @intCast(list_idx)));
            ctx.refresh(@src());
        }

        var input_buf: titan.TextField.TextBuffer = .{
            .bytes = &self.policy_input_bytes,
            .len = self.policy_input_len,
        };
        const input = try titan.TextField.new(.none)
            .value(&input_buf)
            .tag("access_policy_rule_input")
            .label("Policy rule entry")
            .placeholder(self.selected_rule_list.placeholder())
            .enter(.submit)
            .height(.{ .fixed = ctx.metrics.control_height(.medium) })
            .show(ctx, @src());
        self.policy_input_len = @intCast(input_buf.len);
        const trimmed = std.mem.trim(u8, input_buf.text(), " \t\r\n");
        const add_click = try titan.Button.wide(ctx, @src(), "Add", .{
            .tag = "access_policy_rule_add",
            .disabled = trimmed.len == 0,
        });
        if (trimmed.len > 0 and (add_click or input.submitted) and edit == null) {
            if (RuleText.init(trimmed)) |rule_text| {
                edit = .{ .add_policy_rule = .{
                    .scope = scope,
                    .list = self.selected_rule_list,
                    .text = rule_text,
                } };
                self.policy_input_len = 0;
                ctx.refresh(@src());
            }
        }

        if (policy_data.has_raw_rules) {
            try controls.note(
                ctx,
                @src(),
                "Custom raw `rules` entries exist in this scope and are preserved on write.",
                .{ .tag = "access_policy_raw_preserved" },
            );
        }
    }
    // Render existing simple rule entries for the selected scope
    {
        const policy_data = self.policy_scopes.getPtrConst(scope);
        for (std.enums.values(SimpleRuleList)) |kind| {
            const items = policy_data.items_of(kind);
            for (items, 0..) |item, idx| {
                var title_buf: [RULE_TEXT_BYTES_MAX + 24]u8 = undefined;
                const title = std.mem.print(
                    &title_buf,
                    "{s}: {s}",
                    .{ kind.label(), item },
                ) catch item;
                const key_num: u64 = 10_000 + @as(u64, @backingInt(kind)) * 10_000 + idx;
                _ = try SettingsRow.new(title)
                    .key(.{ .number = key_num })
                    .begin(ctx, @src());
                defer SettingsRow.end(ctx);
                var tag_buf: [48]u8 = undefined;
                const tag = std.mem.print(
                    &tag_buf,
                    "access_policy_rm_{s}_{d}",
                    .{ kind.wire_key(), idx },
                ) catch "access_policy_rm";
                if (try titan.Button.wide(ctx, @src(), "Remove", .{
                    .key = .{ .number = key_num },
                    .tag = tag,
                    .variant = .secondary,
                }) and edit == null) {
                    edit = .{ .remove_policy_rule = .{
                        .scope = scope,
                        .list = kind,
                        .index = @intCast(idx),
                    } };
                }
            }
        }
    }

    // Policy grants (each revocable, project & session scopes)
    {
        const policy_grant_note = "An asked action allowed from an approval card " ++
            "(\"<kind> <target>\"). Revoke makes the policy gate ask again.";
        var any_policy_grant = false;
        for ([_]TargetScope{ .project, .session }) |grant_scope| {
            const list = self.policy_grants.getPtrConst(grant_scope);
            for (list.slice(), 0..) |grant, idx| {
                any_policy_grant = true;
                var title_buf: [GRANT_PATH_BYTES_MAX + 40]u8 = undefined;
                const title = switch (grant_scope) {
                    .project => std.mem.print(
                        &title_buf,
                        "Project policy grant: {s}",
                        .{grant.slice()},
                    ) catch grant.slice(),
                    .session => std.mem.print(
                        &title_buf,
                        "Session policy grant: {s}",
                        .{grant.slice()},
                    ) catch grant.slice(),
                    .global => unreachable,
                };
                const key_num: u64 = 1700 + @as(u64, @backingInt(grant_scope)) * GRANTS_MAX + idx;
                _ = try SettingsRow.new(title)
                    .key(.{ .number = key_num })
                    .description(policy_grant_note)
                    .begin(ctx, @src());
                defer SettingsRow.end(ctx);
                var tag_buf: [32]u8 = undefined;
                const tag = std.mem.print(
                    &tag_buf,
                    "policy_grant_{d}_{d}",
                    .{ @backingInt(grant_scope), idx },
                ) catch "policy_grant";
                if (try titan.Button.wide(ctx, @src(), "Revoke", .{
                    .key = .{ .number = key_num },
                    .tag = tag,
                    .variant = .secondary,
                }) and edit == null) {
                    edit = .{ .revoke_policy_grant = .{
                        .scope = grant_scope,
                        .index = @intCast(idx),
                    } };
                }
            }
        }
        if (!any_policy_grant) {
            try controls.note(
                ctx,
                @src(),
                "No session or project policy grants.",
                .{ .tag = "access_policy_grants_empty" },
            );
        }
    }

    // Policy audit log (`session/policy_log`, newest first)
    try SectionHeader.new("Policy audit log")
        .tag("access_policy_log_section")
        .show(ctx, @src());
    {
        var desc_buf: [160]u8 = undefined;
        const log_desc = if (!has_session)
            "Open a session to inspect policy audit events (deny, ask, sandbox_deny)."
        else if (self.policy_log_loaded)
            std.mem.print(
                &desc_buf,
                "Showing {d} recent policy audit event(s) for this session (newest first).",
                .{self.policy_log_len},
            ) catch "Recent policy audit events for this session (newest first)."
        else
            "Audit log of policy deny, ask, and sandbox_deny decisions for this session.";
        _ = try SettingsRow.new("Audit events")
            .key(.{ .number = 18 })
            .description(log_desc)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (try titan.Button.wide(ctx, @src(), "Refresh", .{
            .key = .{ .number = 18 },
            .tag = "access_policy_log_refresh",
            .variant = .secondary,
            .disabled = !has_session,
        }) and edit == null) {
            edit = .refresh_policy_log;
        }
    }
    if (self.policy_log_error_len > 0) {
        try controls.note(
            ctx,
            @src(),
            self.policy_log_error_buf[0..self.policy_log_error_len],
            .{ .tag = "access_policy_log_error", .color = .danger },
        );
    } else if (has_session and self.policy_log_loaded and self.policy_log_len == 0) {
        try controls.note(
            ctx,
            @src(),
            "No policy audit events recorded for this session.",
            .{ .tag = "access_policy_log_empty" },
        );
    } else if (self.policy_log_len > 0) {
        for (self.policy_log_slice(), 0..) |*entry, idx| {
            var title_buf: [POLICY_LOG_TEXT_MAX + 24]u8 = undefined;
            const title = std.mem.print(
                &title_buf,
                "[{s}] {s}",
                .{ entry.decision_label(), entry.action() },
            ) catch entry.action();
            var meta_buf: [POLICY_LOG_TEXT_MAX + POLICY_LOG_META_MAX * 3 + 32]u8 = undefined;
            const meta = format_policy_log_meta(entry, &meta_buf);
            const key_num: u64 = 2000 + idx;
            _ = try SettingsRow.new(title)
                .key(.{ .number = key_num })
                .description(meta)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
        }
    }

    // 2. OS Sandbox (Shell isolation) card/section — default OFF
    try SectionHeader.new("OS Sandbox (Shell isolation)")
        .tag("access_sandbox_section")
        .show(ctx, @src());
    {
        const cur = self.sandbox_layers.get(layer);
        const at: u32 = if (cur) |m| switch (m) {
            .off => 1,
            .on => 2,
        } else 0;
        var desc_buf: [160]u8 = undefined;
        const desc = std.mem.print(
            &desc_buf,
            "Isolate agent shells at the OS level (off by default). Effective: {s} (from {s}).",
            .{ eff.sandbox.label(), layer_name(eff.sandbox_from) },
        ) catch "Isolate agent shells at the OS level (off by default).";
        const row = try SettingsRow.new("OS sandbox")
            .key(.{ .number = 20 })
            .description(desc)
            .dirty(at != 0)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset and edit == null) {
            edit = .{ .set = .{ .scope = scope, .key = .sandbox, .value = .inherit } };
        }
        const opts = [_][]const u8{ "Inherit", "Off", "On" };
        var picked = at;
        if (try titan.Segmented.new(&picked, &opts)
            .key(.{ .number = 20 })
            .tag("access_sandbox_enabled")
            .accessible_label("OS sandbox")
            .show(ctx, @src()) and picked != at and edit == null)
        {
            const val: Value = switch (picked) {
                0 => .inherit,
                1 => .{ .sandbox = .off },
                else => .{ .sandbox = .on },
            };
            edit = .{ .set = .{ .scope = scope, .key = .sandbox, .value = val } };
        }
    }
    {
        const cur = self.sandbox_level_layers.get(layer);
        const at: u32 = if (cur) |l| @as(u32, @backingInt(l)) + 1 else 0;
        var desc_buf: [160]u8 = undefined;
        const desc = std.mem.print(
            &desc_buf,
            "Strictness of the OS sandbox. Effective: {s} (from {s}).",
            .{ eff.sandbox_level.wire_str(), layer_name(eff.sandbox_level_from) },
        ) catch "Strictness of the OS sandbox.";
        const row = try SettingsRow.new("Sandbox level")
            .key(.{ .number = 21 })
            .description(desc)
            .dirty(at != 0)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset and edit == null) {
            edit = .{ .set = .{ .scope = scope, .key = .sandbox_level, .value = .inherit } };
        }
        const level_labels = [_][]const u8{
            "Inherit",
            "Off",
            "Floor state",
            "Floor secrets",
            "Floor startup",
            "Open",
            "Standard",
            "Guarded",
            "Locked",
        };
        var picked = at;
        if ((try Select.new(&picked, &level_labels)
            .tag("access_sandbox_level")
            .width(controls.capped_px(ctx, 160, 16))
            .tab_navigates(true)
            .show(ctx, @src())).changed and picked != at and edit == null)
        {
            const val: Value = if (picked == 0)
                .inherit
            else
                .{ .sandbox_level = @fromBackingInt(@as(u8, @intCast(picked - 1))) };
            edit = .{ .set = .{ .scope = scope, .key = .sandbox_level, .value = val } };
        }
    }
    {
        const cur = self.net_layers.get(layer);
        const at: u32 = if (cur) |p| switch (p) {
            .off => 1,
            .localhost => 2,
            .allowlist => 3,
            .on => 4,
        } else 0;
        var desc_buf: [160]u8 = undefined;
        const desc = std.mem.print(
            &desc_buf,
            "Network access for sandboxed shells. Effective: {s} (from {s}).",
            .{ eff.net.wire_str(), layer_name(eff.net_from) },
        ) catch "Network access for sandboxed shells.";
        const row = try SettingsRow.new("Sandbox network")
            .key(.{ .number = 22 })
            .description(desc)
            .dirty(at != 0)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset and edit == null) {
            edit = .{ .set = .{ .scope = scope, .key = .sandbox_net, .value = .inherit } };
        }
        const opts = [_][]const u8{ "Inherit", "Off", "Localhost", "Allowlist", "On" };
        var picked = at;
        const narrow_net = ctx.metrics.unit == .pixel and
            controls.column_width(ctx) < controls.px(ctx, 320, 40);
        const net_changed = if (narrow_net)
            (try Select.new(&picked, &opts)
                .key(.{ .number = 22 })
                .tag("access_sandbox_net")
                .width(controls.capped_px(ctx, 160, 16))
                .tab_navigates(true)
                .show(ctx, @src())).changed
        else
            try titan.Segmented.new(&picked, &opts)
                .key(.{ .number = 22 })
                .tag("access_sandbox_net")
                .accessible_label("Sandbox network")
                .show(ctx, @src());
        if (net_changed and picked != at and edit == null) {
            const val: Value = switch (picked) {
                0 => .inherit,
                1 => .{ .net = .off },
                2 => .{ .net = .localhost },
                3 => .{ .net = .allowlist },
                else => .{ .net = .on },
            };
            edit = .{ .set = .{ .scope = scope, .key = .sandbox_net, .value = val } };
        }
    }

    // net_allow host allowlist (Global & Project scopes ONLY — server forbids session scope)
    if (scope.allows_net_allow()) {
        _ = try SettingsRow.new("Allowed hosts (net_allow)")
            .key(.{ .number = 23 })
            .description("Hosts reachable when Sandbox network is allowlist (host or host:port).")
            .control_below(true)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);

        const row = try elements.open(ctx).begin_and_close(
            ctx,
            div().at(@src()).w(.grow).gap(.sm).items_center(),
        );
        defer row.end(ctx);

        var host_buf: titan.TextField.TextBuffer = .{
            .bytes = &self.net_allow_input_bytes,
            .len = self.net_allow_input_len,
        };
        const input = try titan.TextField.new(.none)
            .value(&host_buf)
            .tag("access_net_allow_input")
            .label("Allowed host")
            .placeholder("api.github.com or *.example.com:443")
            .enter(.submit)
            .height(.{ .fixed = ctx.metrics.control_height(.medium) })
            .show(ctx, @src());
        self.net_allow_input_len = @intCast(host_buf.len);
        const trimmed = std.mem.trim(u8, host_buf.text(), " \t\r\n");
        const add_click = try titan.Button.wide(ctx, @src(), "Add", .{
            .tag = "access_net_allow_add",
            .disabled = trimmed.len == 0,
        });
        if (trimmed.len > 0 and (add_click or input.submitted) and edit == null) {
            if (RuleText.init(trimmed)) |host_text| {
                edit = .{ .add_net_allow = .{ .scope = scope, .host = host_text } };
                self.net_allow_input_len = 0;
                ctx.refresh(@src());
            }
        }
    } else {
        try controls.note(
            ctx,
            @src(),
            "Allowed hosts (net_allow) apply to Global or Project scope; switch scope to edit.",
            .{ .tag = "access_net_allow_scope_note" },
        );
    }
    if (scope.allows_net_allow()) {
        const hosts = self.net_allow_scopes.getPtrConst(scope).items.items;
        for (hosts, 0..) |host, idx| {
            const key_num: u64 = 1200 + idx;
            _ = try SettingsRow.new(host)
                .key(.{ .number = key_num })
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            var tag_buf: [32]u8 = undefined;
            const tag = std.mem.print(&tag_buf, "access_net_allow_rm_{d}", .{idx}) catch
                "access_net_allow_rm";
            if (try titan.Button.wide(ctx, @src(), "Remove", .{
                .key = .{ .number = key_num },
                .tag = tag,
                .variant = .secondary,
            }) and edit == null) {
                edit = .{ .remove_net_allow = .{
                    .scope = scope,
                    .index = @intCast(idx),
                } };
            }
        }
    }

    // Sandbox bash
    {
        const cur = self.bash_layers.get(layer);
        const at: u32 = if (cur) |p| switch (p) {
            .ask => 1,
            .read => 2,
            .all => 3,
        } else 0;
        var desc_buf: [160]u8 = undefined;
        const desc = std.mem.print(
            &desc_buf,
            "In ask mode, sandboxed bash calls skipping cards. Effective: {s} (from {s}).",
            .{ eff.bash.wire_str(), layer_name(eff.bash_from) },
        ) catch "In ask mode, sandboxed bash calls skipping cards.";
        const row = try SettingsRow.new("Bash without asking")
            .key(.{ .number = 24 })
            .description(desc)
            .dirty(at != 0)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset and edit == null) {
            edit = .{ .set = .{ .scope = scope, .key = .sandbox_bash, .value = .inherit } };
        }
        const opts = [_][]const u8{ "Inherit", "Ask", "Read-only", "All" };
        var picked = at;
        if (try titan.Segmented.new(&picked, &opts)
            .key(.{ .number = 24 })
            .tag("access_sandbox_bash")
            .accessible_label("Bash without asking")
            .show(ctx, @src()) and picked != at and edit == null)
        {
            const val: Value = switch (picked) {
                0 => .inherit,
                1 => .{ .bash = .ask },
                2 => .{ .bash = .read },
                else => .{ .bash = .all },
            };
            edit = .{ .set = .{ .scope = scope, .key = .sandbox_bash, .value = val } };
        }
    }

    // Secret grants (each revocable, project & session scopes)
    const grant_note = "A hidden path (only its owner can read it) the user allowed from " ++
        "the agent's card. Revoke hides it again from the next command";
    for ([_]TargetScope{ .project, .session }) |grant_scope| {
        const list = self.grants.getPtrConst(grant_scope);
        for (list.slice(), 0..) |grant, idx| {
            var title_buf: [GRANT_PATH_BYTES_MAX + 40]u8 = undefined;
            const title = switch (grant_scope) {
                .project => std.mem.print(
                    &title_buf,
                    "Allowed for this project: {s}",
                    .{grant.slice()},
                ) catch grant.slice(),
                .session => std.mem.print(
                    &title_buf,
                    "Allowed for this session: {s}",
                    .{grant.slice()},
                ) catch grant.slice(),
                .global => unreachable,
            };
            const key_num: u64 = 1500 + @as(u64, @backingInt(grant_scope)) * GRANTS_MAX + idx;
            _ = try SettingsRow.new(title)
                .key(.{ .number = key_num })
                .description(grant_note)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            var tag_buf: [32]u8 = undefined;
            const tag = std.mem.print(
                &tag_buf,
                "secret_grant_{d}_{d}",
                .{ @backingInt(grant_scope), idx },
            ) catch "secret_grant";
            if (try titan.Button.wide(ctx, @src(), "Revoke", .{
                .key = .{ .number = key_num },
                .tag = tag,
                .variant = .secondary,
            })) {
                if (edit == null) {
                    edit = .{ .revoke_grant = .{
                        .scope = grant_scope,
                        .index = @intCast(idx),
                    } };
                }
            }
        }
    }

    return edit;
}

fn parse_policy_switch_val(value: wire.Value) ?PolicySwitch {
    return switch (value) {
        .string => |s| PolicySwitch.parse(s),
        .bool => |b| if (b) .on else .off,
        else => null,
    };
}

fn parse_policy_default_val(value: wire.Value) ?PolicyDefault {
    return switch (value) {
        .string => |s| PolicyDefault.parse(s),
        else => null,
    };
}

fn parse_sandbox_val(value: wire.Value) ?SandboxMode {
    return switch (value) {
        .string => |s| SandboxMode.parse(s),
        .bool => |b| if (b) .on else .off,
        else => null,
    };
}

fn parse_sandbox_level_val(value: wire.Value) ?SandboxLevel {
    return switch (value) {
        .string => |s| SandboxLevel.parse(s),
        else => null,
    };
}

fn parse_net_val(value: wire.Value) ?NetPolicy {
    return switch (value) {
        .string => |s| NetPolicy.parse(s),
        else => null,
    };
}

fn parse_bash_val(value: wire.Value) ?BashPolicy {
    return switch (value) {
        .string => |s| BashPolicy.parse(s),
        else => null,
    };
}

fn load_grants(dst: *GrantList, value: wire.Value) void {
    const arr = switch (value) {
        .array => |a| a,
        else => return,
    };
    for (arr.items) |elem| {
        if (elem == .string) dst.add(elem.string);
    }
}

fn load_scoped_grants(
    target: *std.EnumArray(TargetScope, GrantList),
    setting: wire.SettingValue,
) void {
    if (setting.chain.len > 0) {
        target.getPtr(.project).clear();
        target.getPtr(.session).clear();
        for (setting.chain) |entry| {
            if (entry.refused) continue;
            switch (entry.scope) {
                .project => load_grants(target.getPtr(.project), entry.value),
                .session => load_grants(target.getPtr(.session), entry.value),
                else => {},
            }
        }
    } else if (setting.scope) |scope| {
        switch (scope) {
            .project => {
                target.getPtr(.project).clear();
                load_grants(target.getPtr(.project), setting.value);
            },
            .session => {
                target.getPtr(.session).clear();
                load_grants(target.getPtr(.session), setting.value);
            },
            else => {},
        }
    } else if (setting.value == .null) {
        target.getPtr(.project).clear();
        target.getPtr(.session).clear();
    }
}

fn parse_deny_caps_val(value: wire.Value) CapabilitySet {
    var set: CapabilitySet = .empty;
    const arr = switch (value) {
        .array => |a| a,
        else => return set,
    };
    for (arr.items) |elem| {
        if (elem != .string) continue;
        if (Capability.parse(elem.string)) |cap| set.insert(cap);
    }
    return set;
}

fn parse_policy_obj_deny_caps(value: wire.Value) CapabilitySet {
    const obj = switch (value) {
        .object => |o| o,
        else => return .empty,
    };
    const field = obj.get("deny_caps") orelse return .empty;
    return parse_deny_caps_val(field);
}

fn format_policy_log_meta(entry: *const PolicyLogEntry, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var first = true;
    const parts = [_]struct { prefix: []const u8, val: []const u8 }{
        .{ .prefix = "tool: ", .val = entry.tool() },
        .{ .prefix = "rule: ", .val = entry.rule() },
        .{ .prefix = "layer: ", .val = entry.layer() },
        .{ .prefix = "answer: ", .val = entry.answer() },
    };
    for (parts) |part| {
        if (part.val.len == 0) continue;
        if (!first) w.writeAll(" · ") catch break;
        w.writeAll(part.prefix) catch break;
        w.writeAll(part.val) catch break;
        first = false;
    }
    return w.buffered();
}
