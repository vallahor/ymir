//! Client-only Lua plugin command catalog, callback result parsing, and diagnostics formatting.
//! Keeps command labels and descriptions in a flat byte store with bounded spans.
//! reference: src/gui/app_plugin_runtime.odin.
const std = @import("std");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const COMMANDS_MAX: usize = 256;
pub const STORE_BYTES_MAX: usize = 128 * 1024;
pub const JSON_BUF_MAX: usize = 32 * 1024;

pub const LABEL_RELOAD = "Plugins: Reload";
pub const LABEL_INSPECT = "Plugins: Inspect (copy diagnostics)";

pub const TOAST_RELOADED = "Plugins: client runtime reloaded";
pub const TOAST_INSPECT_COPIED = "Plugins: diagnostics copied";
pub const TOAST_WORKING = "Plugins: working…";
pub const TOAST_BUSY = "Plugins: another operation is still running";
pub const TOAST_SESSION_CHANGED = "Plugin result not applied: the active session changed";
pub const TOAST_DRAFT_CHANGED = "Plugin result not applied: the composer draft changed";
pub const ERR_INVALID_JSON = "Plugin command returned invalid client result JSON";
pub const ERR_LIMIT = "Plugins: command palette limit exceeded (256 commands)";

pub const JobKind = enum(u8) {
    reload,
    inspect,
    command,
    sandbox,
};

pub const ApplyDecision = enum(u8) {
    apply,
    skip_session_changed,
    skip_draft_changed,
};

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const CommandInput = struct {
    plugin: []const u8,
    id: []const u8,
    description: []const u8 = "",
};

pub const CommandEntry = struct {
    plugin: Span,
    id: Span,
    label: Span,
    description: Span,
};

pub const CatalogError = Allocator.Error || error{
    CommandLimitExceeded,
    StoreLimitExceeded,
};

pub const CallbackError = Allocator.Error || error{InvalidResultJson};

/// Parsed JSON result from a client plugin palette command callback.
/// reference: src/gui/app_plugin_runtime.odin:206 (plugins_apply).
pub const CallbackResult = struct {
    text: []u8 = &.{},
    composer: ?[]u8 = null,

    pub fn deinit(res: *CallbackResult, gpa: Allocator) void {
        if (res.text.len > 0) gpa.free(res.text);
        if (res.composer) |c| gpa.free(c);
        res.* = .{};
    }
};

/// Bounded catalog of client-only plugin commands shown in the command palette.
/// reference: src/gui/app_palette.odin:356, src/gui/app_plugin_runtime.odin:189.
pub const PaletteCatalog = struct {
    entries: std.ArrayList(CommandEntry) = .empty,
    store: std.ArrayList(u8) = .empty,
    root: Span = .{},

    pub fn deinit(cat: *PaletteCatalog, gpa: Allocator) void {
        cat.entries.deinit(gpa);
        cat.store.deinit(gpa);
        cat.* = .{};
    }

    pub fn clear(cat: *PaletteCatalog) void {
        cat.entries.clearRetainingCapacity();
        cat.store.clearRetainingCapacity();
        cat.root = .{};
    }

    pub fn count(cat: *const PaletteCatalog) usize {
        return cat.entries.items.len;
    }

    pub fn root_dir(cat: *const PaletteCatalog) []const u8 {
        return cat.slice(cat.root);
    }

    pub fn slice(cat: *const PaletteCatalog, span: Span) []const u8 {
        if (span.len == 0) return "";
        return cat.store.items[span.start..][0..span.len];
    }

    pub fn label_at(cat: *const PaletteCatalog, index: usize) []const u8 {
        return cat.slice(cat.entries.items[index].label);
    }

    pub fn description_at(cat: *const PaletteCatalog, index: usize) []const u8 {
        return cat.slice(cat.entries.items[index].description);
    }

    pub fn plugin_at(cat: *const PaletteCatalog, index: usize) []const u8 {
        return cat.slice(cat.entries.items[index].plugin);
    }

    pub fn id_at(cat: *const PaletteCatalog, index: usize) []const u8 {
        return cat.slice(cat.entries.items[index].id);
    }

    /// Replace the catalog with client commands for `root_path`.
    /// Enforces `COMMANDS_MAX` (256) and formats each label as `"Plugin <plugin>: <id>"`.
    pub fn set(
        cat: *PaletteCatalog,
        gpa: Allocator,
        root_path: []const u8,
        commands: []const CommandInput,
    ) CatalogError!void {
        if (commands.len > COMMANDS_MAX) return error.CommandLimitExceeded;
        cat.clear();
        cat.root = try cat.append_bytes(gpa, root_path);
        var label_buf: [256]u8 = undefined;
        for (commands) |cmd| {
            const plugin_span = try cat.append_bytes(gpa, cmd.plugin);
            const id_span = try cat.append_bytes(gpa, cmd.id);
            const label = format_command_label(&label_buf, cmd.plugin, cmd.id);
            const label_span = try cat.append_bytes(gpa, label);
            const desc_span = try cat.append_bytes(gpa, cmd.description);
            try cat.entries.append(gpa, .{
                .plugin = plugin_span,
                .id = id_span,
                .label = label_span,
                .description = desc_span,
            });
        }
    }

    fn append_bytes(cat: *PaletteCatalog, gpa: Allocator, bytes: []const u8) CatalogError!Span {
        if (bytes.len == 0) return .{};
        if (cat.store.items.len + bytes.len > STORE_BYTES_MAX) return error.StoreLimitExceeded;
        const start: u32 = @intCast(cat.store.items.len);
        try cat.store.appendSlice(gpa, bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }
};

/// Format a client plugin palette row label: `"Plugin <plugin>: <id>"`.
/// reference: src/gui/app_palette.odin:357.
pub fn format_command_label(buf: []u8, plugin: []const u8, id: []const u8) []const u8 {
    return std.mem.print(buf, "Plugin {s}: {s}", .{ plugin, id }) catch {
        const prefix = "Plugin ";
        const n = @min(prefix.len, buf.len);
        @memcpy(buf[0..n], prefix[0..n]);
        return buf[0..n];
    };
}

/// Decide whether a callback's composer draft may be applied on the UI thread.
/// reference: src/gui/app_plugin_runtime.odin:214.
pub fn decide_composer_apply(
    same_session: bool,
    current_draft: []const u8,
    before_draft: []const u8,
) ApplyDecision {
    if (!same_session) return .skip_session_changed;
    if (!std.mem.eql(u8, current_draft, before_draft)) return .skip_draft_changed;
    return .apply;
}

/// Parse the JSON object returned by a client plugin callback (`text`, optional `composer`).
/// reference: src/gui/app_plugin_runtime.odin:206 (plugins_apply).
pub fn parse_callback_result(gpa: Allocator, output: []const u8) CallbackError!CallbackResult {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, output, .{}) catch {
        return error.InvalidResultJson;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResultJson;
    const obj = parsed.value.object;
    var res: CallbackResult = .{};
    errdefer res.deinit(gpa);
    if (obj.get("text")) |v| {
        if (v != .string) return error.InvalidResultJson;
        if (v.string.len > 0) res.text = try gpa.dupe(u8, v.string);
    }
    if (obj.get("composer")) |v| {
        if (v == .string) {
            res.composer = try gpa.dupe(u8, v.string);
        } else if (v != .null) {
            return error.InvalidResultJson;
        }
    }
    return res;
}

/// Format client plugin diagnostics JSON for clipboard copy (`Plugins: Inspect`).
/// reference: ui/gui/testdata/headless/plugins_client.txt:15-16.
pub fn format_inspect_json(
    gpa: Allocator,
    cat: *const PaletteCatalog,
) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll("{\"role\":\"client\",\"root\":") catch return error.OutOfMemory;
    w.print("{f}", .{std.json.fmt(cat.root_dir(), .{})}) catch return error.OutOfMemory;
    w.writeAll(",\"commands\":[") catch return error.OutOfMemory;
    for (0..cat.count()) |i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll("{\"plugin\":") catch return error.OutOfMemory;
        w.print("{f}", .{std.json.fmt(cat.plugin_at(i), .{})}) catch return error.OutOfMemory;
        w.writeAll(",\"id\":") catch return error.OutOfMemory;
        w.print("{f}", .{std.json.fmt(cat.id_at(i), .{})}) catch return error.OutOfMemory;
        w.writeAll(",\"description\":") catch return error.OutOfMemory;
        w.print("{f}", .{std.json.fmt(cat.description_at(i), .{})}) catch return error.OutOfMemory;
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

const testing = std.testing;

// reference: src/gui/app_palette.odin:357
test "palette client plugins: catalog stores bounded commands and formats palette labels" {
    const gpa = testing.allocator;
    var cat: PaletteCatalog = .{};
    defer cat.deinit(gpa);
    try cat.set(gpa, "/proj", &.{
        .{
            .plugin = "client-demo",
            .id = "hello",
            .description = "A client-only palette callback",
        },
    });
    try testing.expectEqual(@as(usize, 1), cat.count());
    try testing.expectEqualStrings("Plugin client-demo: hello", cat.label_at(0));
    try testing.expectEqualStrings("A client-only palette callback", cat.description_at(0));

    const diag = try format_inspect_json(gpa, &cat);
    defer gpa.free(diag);
    try testing.expect(std.mem.find(u8, diag, "\"role\":\"client\"") != null);
    try testing.expect(std.mem.find(u8, diag, "\"id\":\"hello\"") != null);

    var too_many: [COMMANDS_MAX + 1]CommandInput = undefined;
    for (&too_many) |*item| item.* = .{ .plugin = "p", .id = "c" };
    try testing.expectError(error.CommandLimitExceeded, cat.set(gpa, "/proj", &too_many));
}

// reference: src/gui/app_plugin_runtime.odin:206
test "palette client plugins: parse_callback_result and composer apply guards match reference" {
    const gpa = testing.allocator;
    var ok = try parse_callback_result(
        gpa,
        "{\"text\":\"Client-only callback completed\",\"composer\":\"Draft from client plugin\"}",
    );
    defer ok.deinit(gpa);
    try testing.expectEqualStrings("Client-only callback completed", ok.text);
    try testing.expectEqualStrings("Draft from client plugin", ok.composer.?);

    try testing.expectError(error.InvalidResultJson, parse_callback_result(gpa, "not json"));
    try testing.expectError(error.InvalidResultJson, parse_callback_result(gpa, "{\"text\":42}"));

    try testing.expectEqual(ApplyDecision.apply, decide_composer_apply(true, "a", "a"));
    try testing.expectEqual(
        ApplyDecision.skip_session_changed,
        decide_composer_apply(false, "a", "a"),
    );
    try testing.expectEqual(
        ApplyDecision.skip_draft_changed,
        decide_composer_apply(true, "b", "a"),
    );
}
