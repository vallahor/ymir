//! The grammar store's network and compiler as tool calls: each download and each compile is
//! one bash call through the harness catalog. The caller's gate (the policy check) sees the call
//! first, and the bash tool runs it in the sandbox, as it runs every shell of the agent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const catalog_module = @import("../harness/catalog.zig");
const codemode = @import("../codemode/codemode.zig");
const installer = @import("installer.zig");

/// Seconds one download or one compile may take.
pub const TIMEOUT_S: u32 = 300;

pub const CatalogTools = struct {
    io: Io,
    catalog: catalog_module.Catalog,
    /// The policy check of a call before it starts; null: none (the caller checked).
    gate: ?codemode.Gate = null,
    /// A folder the downloads land in before they are read (the store root).
    download_dir: []const u8,
    /// A folder the sandbox may write: the compiler writes the library here, then it is copied
    /// to its place in the store. Null: the compiler writes in place.
    build_dir: ?[]const u8 = null,
    stop: std.atomic.Value(bool) = .init(false),
    downloads: u32 = 0,

    const COMPILER_VTABLE: installer.Compiler.VTable = .{ .found = found, .run = run };

    pub fn network(tools: *CatalogTools) installer.Network {
        return .{ .context = tools, .fetch = fetch };
    }

    pub fn compiler(tools: *CatalogTools) installer.Compiler {
        return .{ .context = tools, .vtable = &COMPILER_VTABLE };
    }

    /// One bash call: null when it ended with exit 0, else its first line.
    fn bash(tools: *CatalogTools, arena: Allocator, command: []const u8) Allocator.Error!?[]const u8 {
        const args_json = try std.json.Stringify.valueAlloc(arena, .{ .command = command, .timeout = TIMEOUT_S }, .{});
        if (tools.gate) |gate| {
            const refusal = try gate.check(gate.context, arena, "bash", args_json);
            if (refusal.len > 0) return try std.fmt.allocPrint(arena, "refused: {s}", .{first_line(refusal)});
        }
        const id = tools.catalog.start("bash", args_json, false, &tools.stop) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownTool => return "no bash tool",
            error.TooManyCalls => return "too many tool calls are open",
        };
        const result = try tools.catalog.wait(id, arena);
        if (!result.failed) return null;
        return first_line(result.text);
    }

    fn fetch(context: *anyopaque, arena: Allocator, url: []const u8, bytes_max: u32) Allocator.Error!installer.Fetched {
        const tools: *CatalogTools = @ptrCast(@alignCast(context));
        tools.downloads += 1;
        const name = try std.fmt.allocPrint(arena, ".download-{d}", .{tools.downloads});
        const path = try std.fs.path.join(arena, &.{ tools.download_dir, name });
        Io.Dir.cwd().createDirPath(tools.io, tools.download_dir) catch {};
        const command = try std.fmt.allocPrint(arena, "curl -fsSL --max-time {d} -o {f} {f}", .{ TIMEOUT_S, Quoted{ .text = path }, Quoted{ .text = url } });
        if (try tools.bash(arena, command)) |reason| return .{ .failure = reason };
        defer Io.Dir.cwd().deleteFile(tools.io, path) catch {};
        const data = Io.Dir.cwd().readFileAlloc(tools.io, path, arena, .limited(bytes_max)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failure = try std.fmt.allocPrint(arena, "cannot read the download: {t}", .{err}) },
        };
        return .{ .data = data };
    }

    fn found(context: *anyopaque, arena: Allocator, program: []const u8) Allocator.Error!bool {
        const tools: *CatalogTools = @ptrCast(@alignCast(context));
        const command = try std.fmt.allocPrint(arena, "command -v {f}", .{Quoted{ .text = program }});
        return try tools.bash(arena, command) == null;
    }

    fn run(context: *anyopaque, arena: Allocator, argv: []const []const u8) Allocator.Error!?[]const u8 {
        const tools: *CatalogTools = @ptrCast(@alignCast(context));
        var command: std.Io.Writer.Allocating = .init(arena);
        var output: ?[]const u8 = null;
        var built: []const u8 = "";
        for (argv, 0..) |arg, index| {
            var shown = arg;
            if (index > 0 and std.mem.eql(u8, argv[index - 1], "-o")) if (tools.build_dir) |dir| {
                tools.downloads += 1;
                const name = try std.fmt.allocPrint(arena, ".build-{d}-{s}", .{ tools.downloads, std.fs.path.basename(arg) });
                output = arg;
                built = try std.fs.path.join(arena, &.{ dir, name });
                shown = built;
            };
            if (index > 0) command.writer.writeByte(' ') catch return error.OutOfMemory;
            command.writer.print("{f}", .{Quoted{ .text = shown }}) catch return error.OutOfMemory;
        }
        if (output != null) Io.Dir.cwd().createDirPath(tools.io, tools.build_dir.?) catch {};
        defer if (output != null) Io.Dir.cwd().deleteFile(tools.io, built) catch {};
        if (try tools.bash(arena, command.written())) |reason| return reason;
        const target = output orelse return null;
        Io.Dir.copyFile(Io.Dir.cwd(), built, Io.Dir.cwd(), target, tools.io, .{}) catch |err| {
            return try std.fmt.allocPrint(arena, "cannot copy the library to {s}: {t}", .{ target, err });
        };
        return null;
    }
};

fn first_line(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed[0 .. std.mem.findAny(u8, trimmed, "\r\n") orelse trimmed.len];
}

/// One shell word in single quotes (a quote inside becomes '\'').
const Quoted = struct {
    text: []const u8,

    pub fn format(quoted: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('\'');
        for (quoted.text) |byte| {
            if (byte == '\'') try w.writeAll("'\\''") else try w.writeByte(byte);
        }
        try w.writeByte('\'');
    }
};

const testing = std.testing;

/// A catalog whose bash records each command and ends with the exit the test sets.
const FakeCatalog = struct {
    commands: std.ArrayList([]const u8) = .empty,
    arena: Allocator,
    fail: bool = false,

    const TOOLS = [_]catalog_module.Tool{.{ .name = "bash", .description = "", .schema_json = "{}", .effect = .process }};
    const VTABLE: catalog_module.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &TOOLS;
    }

    fn start(context: *anyopaque, name: []const u8, args_json: []const u8, _: bool, _: *const std.atomic.Value(bool)) catalog_module.StartError!catalog_module.CallId {
        const fake: *FakeCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, "bash")) return error.UnknownTool;
        const parsed = std.json.parseFromSliceLeaky(struct { command: []const u8, timeout: u32 }, fake.arena, args_json, .{}) catch return error.OutOfMemory;
        try fake.commands.append(fake.arena, parsed.command);
        return @fromBackingInt(@intCast(fake.commands.items.len - 1));
    }

    fn wait(context: *anyopaque, _: catalog_module.CallId, _: Allocator) error{OutOfMemory}!catalog_module.Result {
        const fake: *FakeCatalog = @ptrCast(@alignCast(context));
        if (fake.fail) return .{ .text = "clang: error: no such file\nmore", .failed = true };
        return .{ .text = "" };
    }
};

test "syntax catalog tools: the compile is one quoted bash call; a failure gives its first line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var fake: FakeCatalog = .{ .arena = arena };
    var tools: CatalogTools = .{ .io = testing.io, .catalog = .{ .context = &fake, .vtable = &FakeCatalog.VTABLE }, .download_dir = "/nowhere" };
    const compiler = tools.compiler();
    try testing.expectEqual(@as(?[]const u8, null), try compiler.vtable.run(compiler.context, arena, &.{ "zig", "cc", "it's.c" }));
    try testing.expectEqualStrings("'zig' 'cc' 'it'\\''s.c'", fake.commands.items[0]);
    fake.fail = true;
    try testing.expectEqualStrings("clang: error: no such file", (try compiler.vtable.run(compiler.context, arena, &.{"clang"})).?);
}
