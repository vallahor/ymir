//! The published plugin descriptors. A reload validates the whole batch of every plugin first
//! and publishes it only when every rule holds: a failed reload keeps the old set, so nothing
//! is ever half replaced. Rules: one package per plugin id; a built-in provider is replaced
//! only by an explicit `override`; no two descriptors win the same provider id; no plugin
//! registers the same tool, command, context or limit id twice. Entries are in plugin id order,
//! so context hooks add up in that order.

const Registry = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const descriptor_module = @import("descriptor.zig");
const mcp_names = @import("../mcp/names.zig");

const Descriptor = descriptor_module.Descriptor;

gpa: Allocator,
/// Holds the published entries; replaced as one at a publish.
arena: std.heap.ArenaAllocator,
entries: []const Entry = &.{},
/// Counts the publications: a client sees a new set once per successful reload.
generation: u32 = 0,
built_in_providers: []const []const u8,

/// A plugin tool's name in the tool catalog: `plugin__<plugin>__<tool>`. The policy reads the
/// action `mcp plugin/tool` from it (policy/check.zig); neither part holds `__`.
pub const TOOL_PREFIX = "plugin__";
pub const SEPARATOR = "__";
/// The most plugins of one set.
pub const PLUGINS_MAX: u32 = 64;

pub const Batch = struct {
    plugin: []const u8,
    descriptors: []const Descriptor,
};

pub const Entry = struct {
    plugin: []const u8,
    descriptor: Descriptor,
};

pub fn init(gpa: Allocator, built_in_providers: []const []const u8) Registry {
    return .{ .gpa = gpa, .arena = .init(gpa), .built_in_providers = built_in_providers };
}

pub fn deinit(registry: *Registry) void {
    registry.arena.deinit();
    registry.* = undefined;
}

/// Checks every batch, then publishes them as one set. On a refusal the old set stays,
/// and `diagnostics` gets the detail (its texts live in `scratch` and the batches).
pub fn publish(
    registry: *Registry,
    scratch: Allocator,
    batches: []const Batch,
    diagnostics: ?*Diagnostics,
) Error!void {
    if (batches.len > PLUGINS_MAX) return refuse(
        diagnostics,
        .{ .count = batches.len },
        error.PluginsMax,
    );
    var total: usize = 0;
    for (batches) |batch| total += batch.descriptors.len;
    if (total > descriptor_module.DESCRIPTORS_MAX) return refuse(
        diagnostics,
        .{ .count = total },
        error.DescriptorsMax,
    );
    const sorted = try scratch.dupe(Batch, batches);
    std.mem.sortUnstable(Batch, sorted, {}, plugin_less);
    try check_rules(scratch, registry.built_in_providers, sorted, diagnostics);
    var next: std.heap.ArenaAllocator = .init(registry.gpa);
    errdefer next.deinit();
    const arena = next.allocator();
    var count: usize = 0;
    for (sorted) |batch| count += batch.descriptors.len;
    const entries = try arena.alloc(Entry, count);
    var at: usize = 0;
    for (sorted) |batch| {
        const plugin = try arena.dupe(u8, batch.plugin);
        for (batch.descriptors) |descriptor| {
            entries[at] = .{ .plugin = plugin, .descriptor = try copy(arena, descriptor) };
            at += 1;
        }
    }
    assert(at == count);
    errdefer comptime unreachable;
    registry.arena.deinit();
    registry.arena = next;
    registry.entries = entries;
    registry.generation += 1;
}

/// The tool entry of a catalog name `plugin__<plugin>__<tool>`, or null.
pub fn find_tool(registry: *const Registry, name: []const u8) ?Entry {
    const split = split_tool_name(name) orelse return null;
    for (registry.entries) |entry| {
        if (entry.descriptor != .tool) continue;
        if (!std.mem.eql(u8, entry.plugin, split.plugin)) continue;
        if (std.mem.eql(u8, entry.descriptor.tool.id, split.tool)) return entry;
    }
    return null;
}

fn plugin_less(_: void, a: Batch, b: Batch) bool {
    return std.mem.order(u8, a.plugin, b.plugin) == .lt;
}

/// Why a publish is refused.
pub const PublishError = error{
    PluginsMax,
    DescriptorsMax,
    PluginTwice,
    ToolNameSpace,
    ProviderBuiltIn,
    ProviderTwice,
    DescriptorTwice,
};
pub const Error = PublishError || Allocator.Error;

/// The detail of a refused publish.
pub const Diagnostics = struct {
    /// The plugins or the descriptors of all plugins together.
    count: usize = 0,
    plugin: []const u8 = "",
    /// The plugin that registers the provider first.
    other: []const u8 = "",
    /// The tool name, the provider id or the descriptor id.
    id: []const u8 = "",
    kind: descriptor_module.Kind = .tool,
};

/// The refusal line of `err`, in `arena`.
pub fn describe(
    arena: Allocator,
    err: PublishError,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const d = diagnostics;
    return switch (err) {
        error.PluginsMax => arena.print("{d} plugins; at most {d}", .{ d.count, PLUGINS_MAX }),
        error.DescriptorsMax => arena.print(
            "{d} plugin descriptors; at most {d} for all plugins together",
            .{ d.count, descriptor_module.DESCRIPTORS_MAX },
        ),
        error.PluginTwice => arena.print("two packages have the plugin id {s}", .{d.plugin}),
        error.ToolNameSpace => arena.print(
            "plugin {s}: the tool {s} claims the MCP name space",
            .{ d.plugin, d.id },
        ),
        error.ProviderBuiltIn => arena.print(
            "plugin {s}: the provider {s} is built in; set \"override\": true to replace it",
            .{ d.plugin, d.id },
        ),
        error.ProviderTwice => arena.print(
            "plugins {s} and {s} both register the provider {s}",
            .{ d.other, d.plugin, d.id },
        ),
        error.DescriptorTwice => arena.print(
            "plugin {s} registers the {t} {s} twice",
            .{ d.plugin, d.kind, d.id },
        ),
    };
}

fn refuse(diagnostics: ?*Diagnostics, detail: Diagnostics, err: PublishError) PublishError {
    if (diagnostics) |out| out.* = detail;
    return err;
}

/// Refuses the first broken rule of the sorted batches.
fn check_rules(
    scratch: Allocator,
    built_in: []const []const u8,
    sorted: []const Batch,
    diagnostics: ?*Diagnostics,
) Error!void {
    for (sorted, 0..) |batch, index| {
        if (index > 0 and std.mem.eql(u8, sorted[index - 1].plugin, batch.plugin)) {
            return refuse(diagnostics, .{ .plugin = batch.plugin }, error.PluginTwice);
        }
        for (batch.descriptors, 0..) |descriptor, at| {
            if (descriptor == .tool) {
                const name = try tool_name(scratch, batch.plugin, descriptor.tool.id);
                mcp_names.plugin_claim(name) catch |err| switch (err) {
                    error.McpNameSpace => return refuse(
                        diagnostics,
                        .{ .plugin = batch.plugin, .id = name },
                        error.ToolNameSpace,
                    ),
                };
            }
            if (descriptor == .provider) {
                const provider = descriptor.provider;
                for (built_in) |id| {
                    if (std.mem.eql(u8, id, provider.id) and !provider.override) {
                        return refuse(
                            diagnostics,
                            .{ .plugin = batch.plugin, .id = id },
                            error.ProviderBuiltIn,
                        );
                    }
                }
                if (provider_owner(sorted, provider.id, index, at)) |other| {
                    return refuse(
                        diagnostics,
                        .{ .plugin = batch.plugin, .other = other, .id = provider.id },
                        error.ProviderTwice,
                    );
                }
                continue;
            }
            for (batch.descriptors[0..at]) |earlier| {
                if (@as(descriptor_module.Kind, earlier) != @as(descriptor_module.Kind, descriptor))
                    continue;
                if (std.mem.eql(u8, earlier.id(), descriptor.id())) {
                    return refuse(
                        diagnostics,
                        .{ .plugin = batch.plugin, .id = descriptor.id(), .kind = descriptor },
                        error.DescriptorTwice,
                    );
                }
            }
        }
    }
}

/// The plugin of an earlier provider descriptor with the same id, or null.
fn provider_owner(
    sorted: []const Batch,
    id: []const u8,
    batch_index: usize,
    at: usize,
) ?[]const u8 {
    for (sorted[0 .. batch_index + 1], 0..) |batch, index| {
        const end = if (index == batch_index) at else batch.descriptors.len;
        for (batch.descriptors[0..end]) |descriptor| {
            if (descriptor == .provider and std.mem.eql(u8, descriptor.provider.id, id))
                return batch.plugin;
        }
    }
    return null;
}

/// `plugin__<plugin>__<tool>` in `arena`.
pub fn tool_name(
    arena: Allocator,
    plugin: []const u8,
    tool: []const u8,
) Allocator.Error![]const u8 {
    return arena.print(TOOL_PREFIX ++ "{s}" ++ SEPARATOR ++ "{s}", .{ plugin, tool });
}

pub const ToolName = struct { plugin: []const u8, tool: []const u8 };

/// The plugin and tool parts of `plugin__<plugin>__<tool>`, split at the first `__`.
pub fn split_tool_name(name: []const u8) ?ToolName {
    if (!std.mem.startsWith(u8, name, TOOL_PREFIX)) return null;
    const rest = name[TOOL_PREFIX.len..];
    const at = std.mem.find(u8, rest, SEPARATOR) orelse return null;
    if (at == 0 or at + SEPARATOR.len >= rest.len) return null;
    return .{ .plugin = rest[0..at], .tool = rest[at + SEPARATOR.len ..] };
}

fn copy(arena: Allocator, descriptor: Descriptor) Allocator.Error!Descriptor {
    switch (descriptor) {
        .provider => |provider| {
            var out = provider;
            out.id = try arena.dupe(u8, provider.id);
            out.base = try arena.dupe(u8, provider.base);
            out.key_env = try arena.dupe(u8, provider.key_env);
            if (provider.usage_origin) |origin| out.usage_origin = try arena.dupe(u8, origin);
            if (provider.models_origin) |origin| out.models_origin = try arena.dupe(u8, origin);
            out.description = try arena.dupe(u8, provider.description);
            const models = try arena.alloc(descriptor_module.Model, provider.models.len);
            for (provider.models, models) |model, *slot| slot.* = .{
                .id = try arena.dupe(u8, model.id),
                .name = try arena.dupe(u8, model.name),
                .window = model.window,
            };
            out.models = models;
            return .{ .provider = out };
        },
        .tool => |tool| return .{ .tool = .{
            .id = try arena.dupe(u8, tool.id),
            .description = try arena.dupe(u8, tool.description),
            .input_schema = try arena.dupe(u8, tool.input_schema),
            .service = if (tool.service) |service| .{
                .base = try arena.dupe(u8, service.base),
                .key_env = try arena.dupe(u8, service.key_env),
            } else null,
        } },
        .context => |context| return .{ .context = .{ .id = try arena.dupe(
            u8,
            context.id,
        ), .hook = context.hook } },
        .command => |command| return .{ .command = .{ .id = try arena.dupe(
            u8,
            command.id,
        ), .description = try arena.dupe(u8, command.description) } },
        .limit => |limit| return .{ .limit = .{ .id = try arena.dupe(
            u8,
            limit.id,
        ), .description = try arena.dupe(u8, limit.description) } },
    }
}

const testing = std.testing;

const TOOL: Descriptor = .{
    .tool = .{ .id = "echo", .description = "Echo", .input_schema = "{}" },
};
const WIRE: Descriptor = .{
    .provider = .{ .id = "custom-wire", .wire = .custom, .base = "http://x" },
};

fn publish_test(registry: *Registry, batches: []const Batch) !bool {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    registry.publish(scratch.allocator(), batches, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

test "plugin registry: a valid batch publishes" {
    var registry: Registry = .init(testing.allocator, &.{"anthropic"});
    defer registry.deinit();
    try testing.expect(
        try publish_test(&registry, &.{.{ .plugin = "a", .descriptors = &.{ TOOL, WIRE } }}),
    );
}

test "plugin registry: the published catalog origin does not borrow registration memory" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    const origin = "https://catalog.example.invalid";
    var source = (origin ++ "/v1/messages").*;
    const provider: Descriptor = .{ .provider = .{
        .id = "test-catalog",
        .wire = .anthropic,
        .base = &source,
        .models_origin = source[0..origin.len],
    } };
    try testing.expect(try publish_test(
        &registry,
        &.{.{ .plugin = "a", .descriptors = &.{provider} }},
    ));
    @memset(&source, 0);
    try testing.expectEqualStrings(origin, registry.entries[0].descriptor.provider.models_origin.?);
}

test "plugin registry: two plugins cannot win the same provider id" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    try testing.expect(!try publish_test(
        &registry,
        &.{
            .{ .plugin = "a", .descriptors = &.{WIRE} },
            .{ .plugin = "b", .descriptors = &.{WIRE} },
        },
    ));
}

test "plugin registry: a built-in provider is replaced only by explicit override" {
    var registry: Registry = .init(testing.allocator, &.{"anthropic"});
    defer registry.deinit();
    const silent: Descriptor = .{
        .provider = .{ .id = "anthropic", .wire = .anthropic, .base = "http://x" },
    };
    try testing.expect(
        !try publish_test(&registry, &.{.{ .plugin = "a", .descriptors = &.{silent} }}),
    );
}

test "plugin registry: an explicit override replaces a built-in provider" {
    var registry: Registry = .init(testing.allocator, &.{"anthropic"});
    defer registry.deinit();
    const explicit: Descriptor = .{
        .provider = .{
            .id = "anthropic",
            .wire = .anthropic,
            .base = "http://x",
            .override = true,
        },
    };
    try testing.expect(
        try publish_test(&registry, &.{.{ .plugin = "a", .descriptors = &.{explicit} }}),
    );
}

test "plugin registry: a plugin cannot register one tool id twice" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    try testing.expect(
        !try publish_test(&registry, &.{.{ .plugin = "a", .descriptors = &.{ TOOL, TOOL } }}),
    );
}

test "plugin registry: a failed reload keeps the old set" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    _ = try publish_test(&registry, &.{.{ .plugin = "a", .descriptors = &.{TOOL} }});
    _ = try publish_test(
        &registry,
        &.{
            .{ .plugin = "a", .descriptors = &.{WIRE} },
            .{ .plugin = "b", .descriptors = &.{WIRE} },
        },
    );
    try testing.expect(registry.find_tool("plugin__a__echo") != null);
}

test "plugin registry: a failed reload publishes nothing" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    _ = try publish_test(&registry, &.{.{ .plugin = "a", .descriptors = &.{TOOL} }});
    _ = try publish_test(
        &registry,
        &.{
            .{ .plugin = "a", .descriptors = &.{WIRE} },
            .{ .plugin = "b", .descriptors = &.{WIRE} },
        },
    );
    try testing.expectEqual(@as(u32, 1), registry.generation);
}

test "plugin registry: two packages with one plugin id are refused" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    try testing.expect(!try publish_test(
        &registry,
        &.{ .{ .plugin = "a", .descriptors = &.{} }, .{ .plugin = "a", .descriptors = &.{} } },
    ));
}

test "plugin registry: context hooks run in plugin id order" {
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    const hook: Descriptor = .{ .context = .{ .id = "note", .hook = .before_request } };
    _ = try publish_test(
        &registry,
        &.{
            .{ .plugin = "zeta", .descriptors = &.{hook} },
            .{ .plugin = "alpha", .descriptors = &.{hook} },
        },
    );
    try testing.expectEqualStrings("alpha", registry.entries[0].plugin);
}

/// `count` tool descriptors with the ids t0, t1, ...
fn tools_test(arena: Allocator, count: usize) ![]const Descriptor {
    const out = try arena.alloc(Descriptor, count);
    for (out, 0..) |*slot, index| slot.* = .{ .tool = .{ .id = try arena.print(
        "t{d}",
        .{index},
    ), .description = "", .input_schema = "{}" } };
    return out;
}

test "plugin registry: descriptors limit: 256 descriptors of all plugins together publish" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    const half = try tools_test(arena_state.allocator(), descriptor_module.DESCRIPTORS_MAX / 2);
    try testing.expect(try publish_test(
        &registry,
        &.{ .{ .plugin = "a", .descriptors = half }, .{ .plugin = "b", .descriptors = half } },
    ));
}

test "plugin registry: descriptors limit: 257 descriptors of all plugins together are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry: Registry = .init(testing.allocator, &.{});
    defer registry.deinit();
    const half = try tools_test(arena, descriptor_module.DESCRIPTORS_MAX / 2);
    const more = try tools_test(arena, descriptor_module.DESCRIPTORS_MAX / 2 + 1);
    var diagnostics: Diagnostics = .{};
    const result = registry.publish(
        arena,
        &.{ .{ .plugin = "a", .descriptors = half }, .{ .plugin = "b", .descriptors = more } },
        &diagnostics,
    );
    try testing.expectError(error.DescriptorsMax, result);
    try testing.expectEqualStrings(
        "257 plugin descriptors; at most 256 for all plugins together",
        try describe(arena, error.DescriptorsMax, diagnostics),
    );
}

test "plugin registry: a tool name splits back into its plugin and tool" {
    const split = split_tool_name("plugin__notes__write").?;
    try testing.expectEqualStrings("write", split.tool);
}
