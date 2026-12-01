//! Settings > Security sandbox layers: global, shared project (narrowing only), local project,
//! and session effective resolution, source layer attribution, scoped editing, secret grants
//! revocation, and `/ymir-sandbox on|off` command parsing.
const SandboxView = @This();
const std = @import("std");
const ymui = @import("ymui");
const wire = @import("ymir_client").wire;
const controls = @import("settings_controls.zig");

const Context = ymui.Context;
const Error = ymui.context.Error;

pub const GRANTS_MAX = 32;
pub const GRANT_PATH_BYTES_MAX = 512;

pub const Key = enum(u8) {
    sandbox,
    sandbox_net,
    sandbox_bash,

    pub fn wire_key(key: Key) []const u8 {
        return switch (key) {
            .sandbox => "sandbox",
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
    project,
    session,

    pub fn write_scope(scope: TargetScope) wire.WriteScope {
        return switch (scope) {
            .project => .project,
            .session => .session,
        };
    }

    pub fn layer(scope: TargetScope) Layer {
        return switch (scope) {
            .project => .project,
            .session => .session,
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
            .on => "On",
            .off => "Off",
        };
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

pub const Value = union(enum) {
    inherit,
    sandbox: SandboxMode,
    net: NetPolicy,
    bash: BashPolicy,

    pub fn wire_value(val: Value) wire.Value {
        return switch (val) {
            .inherit => .null,
            .sandbox => |m| .{ .string = m.wire_str() },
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
    revoke_grant: struct {
        scope: TargetScope,
        index: u8,
    },
};

pub const Effective = struct {
    sandbox: SandboxMode = .on,
    sandbox_from: Layer = .default,
    net: NetPolicy = .on,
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

sandbox_layers: std.EnumArray(Layer, ?SandboxMode) = .initFill(null),
net_layers: std.EnumArray(Layer, ?NetPolicy) = .initFill(null),
bash_layers: std.EnumArray(Layer, ?BashPolicy) = .initFill(null),
grants: std.EnumArray(TargetScope, GrantList) = .initFill(.{}),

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

/// Name the layer that supplied a value (src/i18n/i18n.odin set_layer_*).
pub fn layer_name(layer: Layer) []const u8 {
    return switch (layer) {
        .default => "the default",
        .global => "the global setting",
        .project_shared => "the project's shared file",
        .project => "the project",
        .session => "the session",
    };
}

/// Read sandbox values, full layer chains, and secret grants from a host `SettingValue`.
pub fn take_setting(self: *SandboxView, setting: wire.SettingValue) void {
    const Known = enum { sandbox, sandbox_net, sandbox_bash, secret_grants };
    const which = std.meta.stringToEnum(Known, setting.key) orelse return;
    switch (which) {
        .sandbox => {
            if (setting.chain.len > 0) {
                self.sandbox_layers = .initFill(null);
                for (setting.chain) |entry| {
                    if (entry.refused) continue;
                    const layer = Layer.from_wire(entry.scope);
                    self.sandbox_layers.set(layer, parse_sandbox_val(entry.value));
                }
            } else if (setting.scope) |scope| {
                self.sandbox_layers.set(Layer.from_wire(scope), parse_sandbox_val(setting.value));
            }
        },
        .sandbox_net => {
            if (setting.chain.len > 0) {
                self.net_layers = .initFill(null);
                for (setting.chain) |entry| {
                    if (entry.refused) continue;
                    const layer = Layer.from_wire(entry.scope);
                    self.net_layers.set(layer, parse_net_val(entry.value));
                }
            } else if (setting.scope) |scope| {
                self.net_layers.set(Layer.from_wire(scope), parse_net_val(setting.value));
            }
        },
        .sandbox_bash => {
            if (setting.chain.len > 0) {
                self.bash_layers = .initFill(null);
                for (setting.chain) |entry| {
                    if (entry.refused) continue;
                    const layer = Layer.from_wire(entry.scope);
                    self.bash_layers.set(layer, parse_bash_val(entry.value));
                }
            } else if (setting.scope) |scope| {
                self.bash_layers.set(Layer.from_wire(scope), parse_bash_val(setting.value));
            }
        },
        .secret_grants => {
            if (setting.chain.len > 0) {
                self.grants.getPtr(.project).clear();
                self.grants.getPtr(.session).clear();
                for (setting.chain) |entry| {
                    if (entry.refused) continue;
                    switch (entry.scope) {
                        .project => load_grants(self.grants.getPtr(.project), entry.value),
                        .session => load_grants(self.grants.getPtr(.session), entry.value),
                        else => {},
                    }
                }
            } else if (setting.scope) |scope| {
                switch (scope) {
                    .project => {
                        self.grants.getPtr(.project).clear();
                        load_grants(self.grants.getPtr(.project), setting.value);
                    },
                    .session => {
                        self.grants.getPtr(.session).clear();
                        load_grants(self.grants.getPtr(.session), setting.value);
                    },
                    else => {},
                }
            }
        },
    }
}

/// Update one scoped layer locally right after a successful `settings/write`.
pub fn apply_write(
    self: *SandboxView,
    scope: TargetScope,
    key: Key,
    value: Value,
) void {
    const layer = scope.layer();
    switch (key) {
        .sandbox => self.sandbox_layers.set(layer, switch (value) {
            .sandbox => |m| m,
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

/// Combine default -> global -> project_shared (narrowing only) -> project -> session.
pub fn combine_layers(self: *const SandboxView) Effective {
    var eff: Effective = .{};

    // 1. Default layer
    if (self.sandbox_layers.get(.default)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .default;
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
    if (self.sandbox_layers.get(.global)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .global;
    }
    if (self.net_layers.get(.global)) |v| {
        eff.net = v;
        eff.net_from = .global;
    }
    if (self.bash_layers.get(.global)) |v| {
        eff.bash = v;
        eff.bash_from = .global;
    }

    // 3. Shared project layer: may only narrow (turn sandbox on, tighten net/bash).
    if (self.sandbox_layers.get(.project_shared)) |v| {
        if (v == .on and eff.sandbox == .off) {
            eff.sandbox = .on;
            eff.sandbox_from = .project_shared;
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
    if (self.sandbox_layers.get(.project)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .project;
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
    if (self.sandbox_layers.get(.session)) |v| {
        eff.sandbox = v;
        eff.sandbox_from = .session;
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

/// Draw the project and session sandbox controls, effective attribution lines, and secret grants.
pub fn draw(
    self: *const SandboxView,
    ctx: *Context,
    has_project: bool,
    has_session: bool,
) Error!?Edit {
    var edit: ?Edit = null;
    const layer_note = "The session's choice wins over the project's, the project's over " ++
        "the global one. A change reaches the agent's next command; commands already running " ++
        "keep the sandbox they started with";

    const scopes = [_]TargetScope{ .project, .session };
    for (scopes) |scope| {
        if (scope == .project and !has_project) continue;
        if (scope == .session and !has_session) continue;
        const layer = scope.layer();

        // OS sandbox
        {
            const title = switch (scope) {
                .project => "OS sandbox for this project",
                .session => "OS sandbox for this session",
            };
            const cur = self.sandbox_layers.get(layer);
            const at: u32 = if (cur) |m| switch (m) {
                .on => 1,
                .off => 2,
            } else 0;
            const opts = [_][]const u8{ "Inherit", "On", "Off" };
            const row = try controls.settings_row_begin(ctx, @src(), .{
                .key = .{ .number = @as(u64, @backingInt(scope)) * 4 + 0 },
                .title = title,
                .description = layer_note,
                .dirty = at != 0,
            });
            defer controls.settings_row_end(ctx);
            if (row.reset and edit == null) {
                edit = .{ .set = .{ .scope = scope, .key = .sandbox, .value = .inherit } };
            }
            const tag = switch (scope) {
                .project => "sandbox_0_0",
                .session => "sandbox_1_0",
            };
            var picked = at;
            if (try ymui.segmented(ctx, @src(), &opts, &picked, .{
                .key = .{ .number = @as(u64, @backingInt(scope)) * 4 + 0 },
                .tag = tag,
            }) and picked != at and edit == null) {
                const val: Value = switch (picked) {
                    0 => .inherit,
                    1 => .{ .sandbox = .on },
                    else => .{ .sandbox = .off },
                };
                edit = .{ .set = .{ .scope = scope, .key = .sandbox, .value = val } };
            }
        }

        // Sandbox network
        {
            const title = switch (scope) {
                .project => "Sandbox network for this project",
                .session => "Sandbox network for this session",
            };
            const cur = self.net_layers.get(layer);
            const has_allowlist = cur == .allowlist;
            const at: u32 = if (cur) |p| switch (p) {
                .on => 1,
                .off => 2,
                .localhost => 3,
                .allowlist => 4,
            } else 0;
            const opts_4 = [_][]const u8{ "Inherit", "On", "Off", "Localhost" };
            const opts_5 = [_][]const u8{ "Inherit", "On", "Off", "Localhost", "Allowlist" };
            const opts: []const []const u8 = if (has_allowlist) &opts_5 else &opts_4;
            const row = try controls.settings_row_begin(ctx, @src(), .{
                .key = .{ .number = @as(u64, @backingInt(scope)) * 4 + 1 },
                .title = title,
                .dirty = at != 0,
            });
            defer controls.settings_row_end(ctx);
            if (row.reset and edit == null) {
                edit = .{ .set = .{ .scope = scope, .key = .sandbox_net, .value = .inherit } };
            }
            const tag = switch (scope) {
                .project => "sandbox_0_1",
                .session => "sandbox_1_1",
            };
            var picked = at;
            if (try ymui.segmented(ctx, @src(), opts, &picked, .{
                .key = .{ .number = @as(u64, @backingInt(scope)) * 4 + 1 },
                .tag = tag,
            }) and picked != at and edit == null) {
                const val: Value = switch (picked) {
                    0 => .inherit,
                    1 => .{ .net = .on },
                    2 => .{ .net = .off },
                    3 => .{ .net = .localhost },
                    else => .{ .net = .allowlist },
                };
                edit = .{ .set = .{ .scope = scope, .key = .sandbox_net, .value = val } };
            }
        }

        // Sandbox bash
        {
            const title = switch (scope) {
                .project => "Bash without asking for this project",
                .session => "Bash without asking for this session",
            };
            const cur = self.bash_layers.get(layer);
            const at: u32 = if (cur) |p| switch (p) {
                .ask => 1,
                .read => 2,
                .all => 3,
            } else 0;
            const opts = [_][]const u8{ "Inherit", "Ask", "Read-only", "All" };
            const row = try controls.settings_row_begin(ctx, @src(), .{
                .key = .{ .number = @as(u64, @backingInt(scope)) * 4 + 2 },
                .title = title,
                .dirty = at != 0,
            });
            defer controls.settings_row_end(ctx);
            if (row.reset and edit == null) {
                edit = .{ .set = .{ .scope = scope, .key = .sandbox_bash, .value = .inherit } };
            }
            const tag = switch (scope) {
                .project => "sandbox_0_2",
                .session => "sandbox_1_2",
            };
            var picked = at;
            if (try ymui.segmented(ctx, @src(), &opts, &picked, .{
                .key = .{ .number = @as(u64, @backingInt(scope)) * 4 + 2 },
                .tag = tag,
            }) and picked != at and edit == null) {
                const val: Value = switch (picked) {
                    0 => .inherit,
                    1 => .{ .bash = .ask },
                    2 => .{ .bash = .read },
                    else => .{ .bash = .all },
                };
                edit = .{ .set = .{ .scope = scope, .key = .sandbox_bash, .value = val } };
            }
        }
    }

    // Effective summary with layer attribution
    const eff = self.combine_layers();
    var eff_buf: [256]u8 = undefined;
    const eff_line = std.mem.print(
        &eff_buf,
        "Now: sandbox {s} (from {s}), network {s} (from {s})",
        .{
            eff.sandbox.label(),
            layer_name(eff.sandbox_from),
            eff.net.wire_str(),
            layer_name(eff.net_from),
        },
    ) catch "";
    _ = try ymui.label(ctx, @src(), eff_line, .{
        .tag = "sandbox_effective",
        .role = .small,
        .color = .muted,
    });
    var bash_buf: [160]u8 = undefined;
    const bash_line = std.mem.print(
        &bash_buf,
        "Bash without asking: {s} (from {s})",
        .{ eff.bash.wire_str(), layer_name(eff.bash_from) },
    ) catch "";
    _ = try ymui.label(ctx, @src(), bash_line, .{
        .tag = "sandbox_bash_effective",
        .role = .small,
        .color = .muted,
    });

    // Secret grants (each revocable)
    const grant_note = "A hidden path (only its owner can read it) the user allowed from " ++
        "the agent's card. Revoke hides it again from the next command";
    for (scopes) |scope| {
        const list = self.grants.getPtrConst(scope);
        for (list.slice(), 0..) |grant, idx| {
            var title_buf: [GRANT_PATH_BYTES_MAX + 40]u8 = undefined;
            const title = switch (scope) {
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
            };
            const key_num: u64 = 100 + @as(u64, @backingInt(scope)) * GRANTS_MAX + idx;
            _ = try controls.settings_row_begin(ctx, @src(), .{
                .key = .{ .number = key_num },
                .title = title,
                .description = grant_note,
            });
            defer controls.settings_row_end(ctx);
            var tag_buf: [32]u8 = undefined;
            const tag = std.mem.print(
                &tag_buf,
                "secret_grant_{d}_{d}",
                .{ @backingInt(scope), idx },
            ) catch "secret_grant";
            if (try controls.text_button(ctx, @src(), "Revoke", .{
                .key = .{ .number = key_num },
                .tag = tag,
                .style = .filled,
            })) {
                if (edit == null) {
                    edit = .{ .revoke_grant = .{ .scope = scope, .index = @intCast(idx) } };
                }
            }
        }
    }

    return edit;
}

fn parse_sandbox_val(value: wire.Value) ?SandboxMode {
    return switch (value) {
        .string => |s| SandboxMode.parse(s),
        .bool => |b| if (b) .on else .off,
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

fn load_grants(list: *GrantList, value: wire.Value) void {
    switch (value) {
        .array => |arr| for (arr.items) |item| {
            if (item == .string) list.add(item.string);
        },
        else => {},
    }
}
