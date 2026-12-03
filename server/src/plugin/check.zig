//! The plugin check: `ymir-server plugin-check DIR [--config JSON] [--call OPERATION [--input
//! JSON]]`.
//! It loads the package in DIR the way the server does, checks that a native entry refuses
//! another ABI major, registers the plugin, publishes its descriptors beside the built-in
//! providers, and makes one call when asked. tools/plugin_check.zig runs it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Package = @import("package.zig");
const Registry = @import("registry.zig");
const NativePlugin = @import("native_plugin.zig");
const providers_descriptor = @import("../providers/descriptor.zig");

pub const Options = struct {
    config: []const u8 = "{}",
    /// The one operation to call after the registration, as `tool.greet`.
    operation: ?[]const u8 = null,
    input: []const u8 = "{}",
    /// More calls of the operation after the first, timed: the per-call overhead.
    repeat: u32 = 0,
};

/// The most timed calls of one check.
pub const REPEAT_MAX: u32 = 1_000_000;

const USAGE = "usage: ymir-server plugin-check DIR [--config JSON] [--call OPERATION [--input " ++
    "JSON] [--repeat N]]\n";

const Flag = enum { @"--config", @"--call", @"--input", @"--repeat" };

pub fn parse(args: []const []const u8, err: *Writer) Writer.Error!?Options {
    if (args.len == 0) {
        try err.writeAll(USAGE);
        return null;
    }
    var options: Options = .{};
    var at: usize = 1;
    while (at < args.len) : (at += 2) {
        const flag = std.meta.stringToEnum(Flag, args[at]) orelse {
            try err.print("plugin-check: unknown argument {s}\n" ++ USAGE, .{args[at]});
            return null;
        };
        if (at + 1 == args.len) {
            try err.print("plugin-check: {s} needs a value\n" ++ USAGE, .{args[at]});
            return null;
        }
        const text = args[at + 1];
        switch (flag) {
            .@"--config" => options.config = text,
            .@"--call" => options.operation = text,
            .@"--input" => options.input = text,
            .@"--repeat" => {
                const repeat = std.fmt.parseInt(u32, text, 10) catch REPEAT_MAX + 1;
                if (repeat > REPEAT_MAX) {
                    try err.print("plugin-check: --repeat is 0 to {d}\n" ++ USAGE, .{REPEAT_MAX});
                    return null;
                }
                options.repeat = repeat;
            },
        }
    }
    return options;
}

/// Exit 0 when the plugin passes, 1 when it is refused, 2 on a usage error.
pub fn run(init: std.process.Init, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    const options = (try parse(args, err)) orelse return 2;
    const root = args[0];
    var dir = std.Io.Dir.cwd().openDir(init.io, root, .{}) catch |open_error| {
        try err.print("plugin-check: {s}: the folder does not open ({t})\n", .{ root, open_error });
        return 1;
    };
    defer dir.close(init.io);
    if (try check(init.gpa, init.arena.allocator(), init.io, dir, root, options, out)) |why| {
        try err.print("plugin-check: refused: {s}\n", .{why});
        return 1;
    }
    try out.writeAll("ok\n");
    return 0;
}

/// Runs every step and prints one line per step to `out`. Null when the plugin passes; else
/// the reason, in `scratch`.
pub fn check(
    gpa: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    options: Options,
    out: *Writer,
) (Allocator.Error || Writer.Error)!?[]const u8 {
    var package: Package = undefined;
    var load_refused: Package.Diagnostics = .{};
    package.load(
        gpa,
        scratch,
        io,
        dir,
        root,
        options.config,
        null,
        null,
        &load_refused,
    ) catch |load_error| switch (load_error) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try Package.describe(scratch, refusal, load_refused),
    };
    defer package.deinit();
    const manifest = package.manifest;
    try out.print("load: {s} {s} ({t})\n", .{ manifest.id, manifest.version, manifest.runtime });
    switch (package.runtime) {
        .native => |*native| {
            const other = NativePlugin.ABI_MAJOR + 1;
            if (!native.refuses_major(other)) {
                return try scratch.print(NativePlugin.ENTRY ++
                    " returned a table for ABI major {d}; it must return NULL for a major it " ++
                    "was not built for", .{
                    other,
                });
            }
            try out.print("abi: " ++ NativePlugin.ENTRY ++ " refuses ABI major {d}\n", .{other});
        },
        .lua => {},
    }
    const descriptors = switch (try Package.register(scratch, package.as_plugin())) {
        .descriptors => |descriptors| descriptors,
        .refused => |why| return why,
    };
    try out.print("register: {d} descriptors\n", .{descriptors.len});
    for (descriptors) |descriptor| {
        switch (descriptor) {
            .tool => |tool| try out.print("  tool {s} as {s}\n", .{
                tool.id,
                try Registry.tool_name(scratch, manifest.id, tool.id),
            }),
            else => try out.print("  {s} {s}\n", .{ @tagName(descriptor), descriptor.id() }),
        }
    }
    const built_in = try scratch.alloc([]const u8, providers_descriptor.BUILT_IN.len);
    for (providers_descriptor.BUILT_IN, built_in) |provider, *id| id.* = provider.id;
    var registry: Registry = .init(gpa, built_in);
    defer registry.deinit();
    var refused: Registry.Diagnostics = .{};
    registry.publish(
        scratch,
        &.{.{ .plugin = manifest.id, .descriptors = descriptors }},
        &refused,
    ) catch |publish_error| switch (publish_error) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try Registry.describe(scratch, refusal, refused),
    };
    try out.writeAll("publish: ok\n");
    const operation = options.operation orelse return null;
    const outcome = try package.as_plugin().invoke(scratch, operation, options.input);
    if (outcome.log.len > 0) try out.print("log:\n{s}", .{outcome.log});
    if (outcome.is_error)
        return try scratch.print("call {s} failed: {s}", .{ operation, outcome.text });
    try out.print("call {s}: {s}\n", .{ operation, outcome.text });
    if (options.repeat == 0) return null;
    var call_arena: std.heap.ArenaAllocator = .init(gpa);
    defer call_arena.deinit();
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..options.repeat) |_| {
        _ = call_arena.reset(.retain_capacity);
        const again = try package.as_plugin().invoke(
            call_arena.allocator(),
            operation,
            options.input,
        );
        if (again.is_error)
            return try scratch.print("call {s} failed: {s}", .{ operation, again.text });
    }
    const total_ns: u64 = @intCast(@max(0, start.untilNow(io, .awake).toNanoseconds()));
    try out.print(
        "repeat {s} x {d}: {d} ns per call\n",
        .{ operation, options.repeat, total_ns / options.repeat },
    );
    return null;
}

const testing = std.testing;
const test_options = @import("test_options");

const HELLO_C_MANIFEST = "{\"id\":\"hello-c\",\"version\":\"0.1.0\",\"contract\":1," ++
    "\"experimental\":true,\"runtime\":\"native\",\"entry\":\"plugin.so\",\"roles\":\"server\"" ++
    "}";
const LUA_MANIFEST = "{\"id\":\"hello-lua\",\"version\":\"0.1.0\",\"contract\":1," ++
    "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";
const LUA_TOOL =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({{kind = "tool", id = "greet", description = "Greets", input_schema = "{}"}}))
    \\  end
    \\  if operation == "tool.greet" then return ymir.json.encode({text = "hello, " .. ymir.json.decode(input).name}) end
    \\  error("unsupported operation " .. operation)
    \\end
;
const LUA_BUILT_IN =
    \\return function(operation)
    \\  return ymir.json.encode(ymir.json.array({{kind = "provider", id = "anthropic", wire = "anthropic", base = "http://127.0.0.1:9"}}))
    \\end
;

/// The check of a package with `manifest` and `entry` at `entry_name`; the result line or "".
fn check_test(
    manifest: []const u8,
    entry_name: []const u8,
    entry: []const u8,
    options: Options,
) !?[]const u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Package.MANIFEST_NAME, .data = manifest });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = entry_name, .data = entry });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const root = try arena.allocator().print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    var out: Writer.Allocating = .init(arena.allocator());
    const why = try check(
        testing.allocator,
        arena.allocator(),
        testing.io,
        tmp.dir,
        root,
        options,
        &out.writer,
    );
    return if (why) |text| try testing.allocator.dupe(u8, text) else null;
}

fn expect_pass(
    manifest: []const u8,
    entry_name: []const u8,
    entry: []const u8,
    options: Options,
) !void {
    const why = try check_test(manifest, entry_name, entry, options);
    defer if (why) |text| testing.allocator.free(text);
    try testing.expectEqual(@as(?[]const u8, null), why);
}

fn expect_refused(
    manifest: []const u8,
    entry_name: []const u8,
    entry: []const u8,
    options: Options,
) !void {
    const why = try check_test(manifest, entry_name, entry, options);
    defer if (why) |text| testing.allocator.free(text);
    try testing.expect(why != null);
}

fn hello_c_library() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        test_options.hello_c,
        testing.allocator,
        .limited(64 << 20),
    );
}

test "plugin check: the C example loads, registers and answers its tool" {
    const library = try hello_c_library();
    defer testing.allocator.free(library);
    try expect_pass(
        HELLO_C_MANIFEST,
        "plugin.so",
        library,
        .{ .operation = "tool.greet", .input = "{\"name\":\"Ada\"}" },
    );
}

test "plugin check: a Lua tool plugin loads, registers and answers its tool" {
    try expect_pass(
        LUA_MANIFEST,
        "plugin.lua",
        LUA_TOOL,
        .{ .operation = "tool.greet", .input = "{\"name\":\"Ada\"}" },
    );
}

test "plugin check: a failed call fails the check" {
    try expect_refused(LUA_MANIFEST, "plugin.lua", LUA_TOOL, .{ .operation = "tool.wave" });
}

test "plugin check: a provider with a built-in id and no override is refused" {
    try expect_refused(LUA_MANIFEST, "plugin.lua", LUA_BUILT_IN, .{});
}

test "plugin check: a library that is no plugin is refused" {
    try expect_refused(HELLO_C_MANIFEST, "plugin.so", "not a library", .{});
}
