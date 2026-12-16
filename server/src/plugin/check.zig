//! The plugin check: `ymir-server plugin-check DIR [--config JSON] [--call OPERATION [--input
//! JSON] [--repeat N]] [--root DIR] [--state DIR]`.
//! It runs the shared admission check (manifest, id rules, path confinement and content trust in
//! the user's consent store) before loading or evaluating any plugin code. Then it loads the
//! package, checks that a native entry refuses another ABI major, registers the plugin, publishes
//! its descriptors beside the built-in providers, and makes one call when asked.
//! tools/plugin_check.zig runs it.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const paths = @import("../platform/paths.zig");
const consent = @import("consent.zig");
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
    /// Working-tree root whose consent row is checked (`--root DIR`, default `.`).
    root: []const u8 = ".",
    /// State folder override (`--state DIR`, default `YMIR_STATE_DIR` or user state).
    state: ?[]const u8 = null,
};

/// The most timed calls of one check.
pub const REPEAT_MAX: u32 = 1_000_000;

const USAGE = "usage: ymir-server plugin-check DIR [--config JSON] [--call OPERATION [--input " ++
    "JSON] [--repeat N]] [--root DIR] [--state DIR]\n";

const Flag = enum { @"--config", @"--call", @"--input", @"--repeat", @"--root", @"--state" };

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
                const repeat = std.fmt.parseInt(u32, text, 10) catch (REPEAT_MAX + 1);
                if (repeat > REPEAT_MAX) {
                    try err.print("plugin-check: --repeat is 0 to {d}\n" ++ USAGE, .{REPEAT_MAX});
                    return null;
                }
                options.repeat = repeat;
            },
            .@"--root" => options.root = text,
            .@"--state" => options.state = text,
        }
    }
    return options;
}

pub const RunError = paths.Error || Writer.Error || Allocator.Error;

/// Exit 0 when the plugin passes, 1 when it is refused, 2 on a usage error.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
) RunError!u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const options = (try parse(args, err)) orelse return 2;
    const root = args[0];
    const consent_root = paths.real_path(arena, io, options.root) catch {
        try err.print("plugin-check: the root {s} does not resolve\n", .{options.root});
        return 1;
    };
    const current = paths.real_path(arena, io, ".") catch {
        try err.writeAll("plugin-check: the current folder does not resolve\n");
        return 1;
    };
    const folders = try paths.native_folders(arena, init.environ_map);
    const layout = try paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(options.state, init.environ_map),
        current,
    );
    const store_path = try arena.dupeSentinel(
        u8,
        try layout.file(arena, .native, consent.STORE_FILE),
        0,
    );
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch |open_error| {
        try err.print("plugin-check: {s}: the folder does not open ({t})\n", .{ root, open_error });
        return 1;
    };
    defer dir.close(io);
    const trust_context: Package.TrustContext = .{
        .store_path = store_path,
        .root = consent_root,
    };
    if (try check(init.gpa, arena, io, dir, root, trust_context, options, out)) |why| {
        try err.print("plugin-check: refused: {s}\n", .{why});
        return 1;
    }
    try out.writeAll("ok\n");
    return 0;
}

/// Admits the package (manifest, id rules, path confinement and content trust) before loading or
/// evaluating any plugin code, then runs every check step and prints one line per step to `out`.
/// Null when the plugin passes; else the reason, in `scratch`.
pub fn check(
    gpa: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    trust_context: Package.TrustContext,
    options: Options,
    out: *Writer,
) (Allocator.Error || Writer.Error)!?[]const u8 {
    const admitted = switch (try Package.admit(
        scratch,
        scratch,
        io,
        dir,
        root,
        .{ .execute = trust_context },
    )) {
        .admitted => |admitted| admitted,
        .refused => |why| return why,
    };
    const snapshot_dir = std.fs.path.dirname(trust_context.store_path) orelse "";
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
        admitted.trust.?,
        snapshot_dir,
        &load_refused,
    ) catch |load_error| switch (load_error) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try Package.describe(scratch, refusal, load_refused),
    };
    defer package.deinit(io);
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

const Host = @import("host.zig");

const TestFixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,
    pkg_path: []const u8,
    plugins_dir: []const u8,
    store_path: [:0]const u8,

    fn init(f: *TestFixture) !void {
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.arena_state = .init(testing.allocator);
        errdefer f.arena_state.deinit();
        const a = f.arena_state.allocator();
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const n = try f.tmp.dir.realPath(testing.io, &real);
        f.base = try a.dupe(u8, real[0..n]);
        try f.tmp.dir.createDirPath(testing.io, "pkg");
        try f.tmp.dir.createDirPath(testing.io, "state");
        f.pkg_path = try std.fs.path.join(a, &.{ f.base, "pkg" });
        f.plugins_dir = try std.fs.path.join(a, &.{ f.base, "state/plugins" });
        f.store_path = try a.dupeSentinel(
            u8,
            try std.fs.path.join(a, &.{ f.base, "state/plugins.db" }),
            0,
        );
    }

    fn deinit(f: *TestFixture) void {
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    fn arena(f: *TestFixture) Allocator {
        return f.arena_state.allocator();
    }

    fn trust_context(f: *const TestFixture) Package.TrustContext {
        return .{ .store_path = f.store_path, .root = f.base };
    }

    fn write_package(
        f: *TestFixture,
        manifest: []const u8,
        entry_name: []const u8,
        entry: []const u8,
    ) !void {
        const a = f.arena();
        const manifest_path = try std.fs.path.join(a, &.{ "pkg", Package.MANIFEST_NAME });
        const entry_path = try std.fs.path.join(a, &.{ "pkg", entry_name });
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = manifest_path, .data = manifest });
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = entry_path, .data = entry });
    }

    fn host(f: *const TestFixture, root: []const u8) !Host {
        return .init(testing.allocator, testing.io, .{
            .plugins_dir = f.plugins_dir,
            .store_path = f.store_path,
            .root = root,
        });
    }

    fn install_and_trust(f: *TestFixture, id: []const u8, scope: consent.Scope) !void {
        var h = try f.host(f.base);
        defer h.deinit();
        try h.install(f.arena(), f.pkg_path, null);
        try h.set_in(f.arena(), id, .trust, scope, null);
    }

    fn run_check(
        f: *TestFixture,
        ctx: Package.TrustContext,
        options: Options,
        out: *Writer,
    ) !?[]const u8 {
        var pkg_dir = try f.tmp.dir.openDir(testing.io, "pkg", .{});
        defer pkg_dir.close(testing.io);
        return check(
            testing.allocator,
            f.arena(),
            testing.io,
            pkg_dir,
            f.pkg_path,
            ctx,
            options,
            out,
        );
    }
};

fn skip_on_windows() !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
}

/// Checks a trusted package with `manifest` and `entry` at `entry_name`; the refusal line or null.
fn check_trusted_test(
    id: []const u8,
    manifest: []const u8,
    entry_name: []const u8,
    entry: []const u8,
    options: Options,
) !?[]const u8 {
    try skip_on_windows();
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(manifest, entry_name, entry);
    try f.install_and_trust(id, .project);
    var out: Writer.Allocating = .init(f.arena());
    const why = try f.run_check(f.trust_context(), options, &out.writer);
    return if (why) |text| try testing.allocator.dupe(u8, text) else null;
}

fn expect_pass(
    id: []const u8,
    manifest: []const u8,
    entry_name: []const u8,
    entry: []const u8,
    options: Options,
) !void {
    const why = try check_trusted_test(id, manifest, entry_name, entry, options);
    defer if (why) |text| testing.allocator.free(text);
    try testing.expectEqual(@as(?[]const u8, null), why);
}

fn expect_refused(
    id: []const u8,
    manifest: []const u8,
    entry_name: []const u8,
    entry: []const u8,
    options: Options,
    expected: []const u8,
) !void {
    const why = try check_trusted_test(id, manifest, entry_name, entry, options);
    defer if (why) |text| testing.allocator.free(text);
    try testing.expect(why != null);
    try testing.expect(std.mem.find(u8, why.?, expected) != null);
}

fn hello_c_library() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        test_options.hello_c,
        testing.allocator,
        .limited(64 << 20),
    );
}

fn marker_library() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        test_options.plugin_marker_fixture,
        testing.allocator,
        .limited(64 << 20),
    );
}

test "plugin check: the C example loads, registers and answers its tool" {
    const library = try hello_c_library();
    defer testing.allocator.free(library);
    try expect_pass(
        "hello-c",
        HELLO_C_MANIFEST,
        "plugin.so",
        library,
        .{ .operation = "tool.greet", .input = "{\"name\":\"Ada\"}" },
    );
}

test "plugin check: a Lua tool plugin loads, registers and answers its tool" {
    try expect_pass(
        "hello-lua",
        LUA_MANIFEST,
        "plugin.lua",
        LUA_TOOL,
        .{ .operation = "tool.greet", .input = "{\"name\":\"Ada\"}" },
    );
}

test "plugin check: a failed call fails the check" {
    try expect_refused(
        "hello-lua",
        LUA_MANIFEST,
        "plugin.lua",
        LUA_TOOL,
        .{ .operation = "tool.wave" },
        "call tool.wave failed: ",
    );
}

test "plugin check: a provider with a built-in id and no override is refused" {
    try expect_refused(
        "hello-lua",
        LUA_MANIFEST,
        "plugin.lua",
        LUA_BUILT_IN,
        .{},
        "plugin hello-lua: the provider anthropic is built in; " ++
            "set \"override\": true to replace it",
    );
}

test "plugin check: a library that is no plugin is refused" {
    try expect_refused(
        "hello-c",
        HELLO_C_MANIFEST,
        "plugin.so",
        "not a library",
        .{},
        ": the library does not load (",
    );
}

test "plugin check: untrusted native package refuses before any code runs" {
    try skip_on_windows();
    const library = try marker_library();
    defer testing.allocator.free(library);
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    const manifest = "{\"id\":\"marker-test\",\"version\":\"0.1.0\",\"contract\":1," ++
        "\"experimental\":true,\"runtime\":\"native\",\"entry\":\"plugin.so\"," ++
        "\"roles\":\"server\"}";
    try f.write_package(manifest, "plugin.so", library);
    const marker = try std.fs.path.join(f.arena(), &.{ f.base, "marker" });
    const config = try f.arena().print("{{\"marker\":\"{s}\"}}", .{marker});
    var out: Writer.Allocating = .init(f.arena());
    const why = try f.run_check(f.trust_context(), .{ .config = config }, &out.writer);
    try testing.expect(why != null);
    try testing.expectEqualStrings(
        "plugin marker-test is not trusted for the current package content",
        why.?,
    );
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "marker", .{}));
    try testing.expectError(
        error.FileNotFound,
        f.tmp.dir.access(testing.io, "state/plugins.db", .{}),
    );
    try testing.expectEqualStrings("", out.written());

    // After trusting the exact same content, check runs and the marker proves execution works.
    try f.install_and_trust("marker-test", .project);
    var trusted_out: Writer.Allocating = .init(f.arena());
    const trusted_why = try f.run_check(
        f.trust_context(),
        .{ .config = config },
        &trusted_out.writer,
    );
    try testing.expectEqual(@as(?[]const u8, null), trusted_why);
    try f.tmp.dir.access(testing.io, "marker", .{});
}

test "plugin check: untrusted Lua package refuses before any code runs" {
    try skip_on_windows();
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(LUA_MANIFEST, "plugin.lua", "error(\"UNTRUSTED_LUA_EXECUTED\")");
    var out: Writer.Allocating = .init(f.arena());
    const why = try f.run_check(f.trust_context(), .{}, &out.writer);
    try testing.expect(why != null);
    try testing.expectEqualStrings(
        "plugin hello-lua is not trusted for the current package content",
        why.?,
    );
    try testing.expect(std.mem.find(u8, why.?, "UNTRUSTED_LUA_EXECUTED") == null);
    try testing.expectEqualStrings("", out.written());

    // A trusted Lua package that changes content after trust is refused before running.
    try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
    try f.install_and_trust("hello-lua", .project);
    try f.write_package(LUA_MANIFEST, "plugin.lua", "error(\"MODIFIED_LUA_EXECUTED\")");
    var modified_out: Writer.Allocating = .init(f.arena());
    const modified_why = try f.run_check(f.trust_context(), .{}, &modified_out.writer);
    try testing.expect(modified_why != null);
    try testing.expectEqualStrings(
        "plugin hello-lua is not trusted for the current package content",
        modified_why.?,
    );
    try testing.expectEqualStrings("", modified_out.written());
}

test "plugin check: reserved Windows device ids refuse with install's text" {
    const ids = [_][]const u8{
        "con",  "CON",    "Con",
        "nul",  "NUL",    "Nul",
        "com1", "COM1",   "Com1",
        "lpt1", "LPT1",   "Lpt1",
        "aux",  "AUX",    "Aux",
        "prn",  "PRN",    "Prn",
        "com0", "com9",   "lpt0",
        "lpt9", "conin$", "CONOUT$",
    };
    for (ids) |id| {
        var f: TestFixture = undefined;
        try f.init();
        defer f.deinit();
        const manifest = try f.arena().print(
            "{{\"id\":\"{s}\",\"version\":\"0.1.0\",\"contract\":1,\"experimental\":true," ++
                "\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}}",
            .{id},
        );
        try f.write_package(manifest, "plugin.lua", "error(\"RESERVED_ID_EXECUTED\")");
        var h = try f.host(f.base);
        defer h.deinit();
        var diag: Host.Diagnostics = .{};
        try testing.expectError(error.SourceRefused, h.install(f.arena(), f.pkg_path, &diag));
        const install_why = try Host.describe(f.arena(), error.SourceRefused, diag);
        const expected = try f.arena().print(
            "{s}: the id {s} is a reserved Windows name",
            .{ f.pkg_path, id },
        );
        try testing.expectEqualStrings(expected, install_why);
        var out: Writer.Allocating = .init(f.arena());
        const check_why = try f.run_check(f.trust_context(), .{}, &out.writer);
        try testing.expect(check_why != null);
        try testing.expectEqualStrings(install_why, check_why.?);
        try testing.expectEqualStrings("", out.written());
    }
}

test "plugin check: install and check agree on a table of ids" {
    try skip_on_windows();
    const Case = struct { id: []const u8, accepted: bool };
    const over_max: [65]u8 = @splat('a');
    const cases = [_]Case{
        .{ .id = "hello-lua", .accepted = true },
        .{ .id = "a", .accepted = true },
        .{ .id = "0", .accepted = true },
        .{ .id = "com10", .accepted = true },
        .{ .id = "console", .accepted = true },
        .{ .id = "lpt", .accepted = true },
        .{ .id = "nul-free", .accepted = true },
        .{ .id = "native-tool", .accepted = true },
        .{ .id = "con", .accepted = false },
        .{ .id = "CON", .accepted = false },
        .{ .id = "nul", .accepted = false },
        .{ .id = "Nul", .accepted = false },
        .{ .id = "com1", .accepted = false },
        .{ .id = "COM1", .accepted = false },
        .{ .id = "lpt1", .accepted = false },
        .{ .id = "Lpt1", .accepted = false },
        .{ .id = "aux", .accepted = false },
        .{ .id = "AUX", .accepted = false },
        .{ .id = "prn", .accepted = false },
        .{ .id = "PRN", .accepted = false },
        .{ .id = "native", .accepted = false },
        .{ .id = "", .accepted = false },
        .{ .id = "-a", .accepted = false },
        .{ .id = "a-", .accepted = false },
        .{ .id = "a__b", .accepted = false },
        .{ .id = "a_b", .accepted = false },
        .{ .id = "a.b", .accepted = false },
        .{ .id = "FOO", .accepted = false },
        .{ .id = "../x", .accepted = false },
        .{ .id = &over_max, .accepted = false },
    };
    for (cases) |case| {
        var f: TestFixture = undefined;
        try f.init();
        defer f.deinit();
        const manifest = try f.arena().print(
            "{{\"id\":\"{s}\",\"version\":\"0.1.0\",\"contract\":1,\"experimental\":true," ++
                "\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}}",
            .{case.id},
        );
        try f.write_package(manifest, "plugin.lua", LUA_TOOL);
        var h = try f.host(f.base);
        defer h.deinit();
        var diag: Host.Diagnostics = .{};
        if (case.accepted) {
            try h.install(f.arena(), f.pkg_path, &diag);
            var untrusted_out: Writer.Allocating = .init(f.arena());
            const untrusted = try f.run_check(f.trust_context(), .{}, &untrusted_out.writer);
            try testing.expect(untrusted != null);
            try testing.expectEqualStrings("", untrusted_out.written());
            try h.set(f.arena(), case.id, .trust, null);
            var trusted_out: Writer.Allocating = .init(f.arena());
            try testing.expectEqual(
                @as(?[]const u8, null),
                try f.run_check(f.trust_context(), .{}, &trusted_out.writer),
            );
        } else {
            try testing.expectError(error.SourceRefused, h.install(f.arena(), f.pkg_path, &diag));
            const install_why = try Host.describe(f.arena(), error.SourceRefused, diag);
            var out: Writer.Allocating = .init(f.arena());
            const check_why = try f.run_check(f.trust_context(), .{}, &out.writer);
            try testing.expect(check_why != null);
            try testing.expectEqualStrings(install_why, check_why.?);
            try testing.expectEqualStrings("", out.written());
        }
    }
}

test "plugin check: path confinement refuses escaping and symlink entries with install's text" {
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    const escaping = "{\"id\":\"escape-test\",\"version\":\"0.1.0\",\"contract\":1," ++
        "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"../outside.lua\"," ++
        "\"roles\":\"server\"}";
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.lua", .data = LUA_TOOL });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "pkg/plugin.json", .data = escaping });
    var h = try f.host(f.base);
    defer h.deinit();
    var diag: Host.Diagnostics = .{};
    try testing.expectError(error.SourceRefused, h.install(f.arena(), f.pkg_path, &diag));
    const install_why = try Host.describe(f.arena(), error.SourceRefused, diag);
    var out: Writer.Allocating = .init(f.arena());
    const check_why = try f.run_check(f.trust_context(), .{}, &out.writer);
    try testing.expect(check_why != null);
    try testing.expectEqualStrings(install_why, check_why.?);

    const linked = "{\"id\":\"link-test\",\"version\":\"0.1.0\",\"contract\":1," ++
        "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"plugin.lua\"," ++
        "\"roles\":\"server\"}";
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "pkg/plugin.json", .data = linked });
    try f.tmp.dir.symLink(testing.io, "../outside.lua", "pkg/plugin.lua", .{});
    diag = .{};
    try testing.expectError(error.SourceRefused, h.install(f.arena(), f.pkg_path, &diag));
    const link_install_why = try Host.describe(f.arena(), error.SourceRefused, diag);
    var link_out: Writer.Allocating = .init(f.arena());
    const link_check_why = try f.run_check(f.trust_context(), .{}, &link_out.writer);
    try testing.expect(link_check_why != null);
    try testing.expectEqualStrings(link_install_why, link_check_why.?);
}

test "plugin check: global trust allows check and project override blocks it" {
    try skip_on_windows();
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
    try f.install_and_trust("hello-lua", .global);
    var other_out: Writer.Allocating = .init(f.arena());
    const other_ctx: Package.TrustContext = .{ .store_path = f.store_path, .root = "/other-tree" };
    try testing.expectEqual(
        @as(?[]const u8, null),
        try f.run_check(other_ctx, .{}, &other_out.writer),
    );
    // An untrusted project row for /blocked overrides global trust and fails closed.
    var h = try f.host("/blocked");
    defer h.deinit();
    try h.configure(f.arena(), "hello-lua", "{}", null);
    var refusal: @import("../store/store.zig").Refusal = .{};
    var db = try consent.open_store(f.store_path, &refusal);
    defer db.close();
    try consent.write(f.arena(), db, "/blocked", "hello-lua", .{});
    var blocked_out: Writer.Allocating = .init(f.arena());
    const blocked_ctx: Package.TrustContext = .{ .store_path = f.store_path, .root = "/blocked" };
    const blocked_why = try f.run_check(blocked_ctx, .{}, &blocked_out.writer);
    try testing.expect(blocked_why != null);
    try testing.expectEqualStrings(
        "plugin hello-lua is not trusted for the current package content",
        blocked_why.?,
    );
    try testing.expectEqualStrings("", blocked_out.written());
}

test "plugin check: parse accepts --root and --state" {
    var buf: [512]u8 = undefined;
    var err: Writer = .fixed(&buf);
    const parsed = (try parse(
        &.{ "pkg", "--root", "/proj", "--state", "/state", "--call", "tool.greet" },
        &err,
    )).?;
    try testing.expectEqualStrings("/proj", parsed.root);
    try testing.expectEqualStrings("/state", parsed.state.?);
    try testing.expectEqualStrings("tool.greet", parsed.operation.?);
}

test "plugin check: a native entry replaced between admission and load does not run" {
    // skip: requires POSIX file permissions (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const trusted_lib = try hello_c_library();
    defer testing.allocator.free(trusted_lib);
    const evil_lib = try marker_library();
    defer testing.allocator.free(evil_lib);
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(HELLO_C_MANIFEST, "plugin.so", trusted_lib);
    try f.install_and_trust("hello-c", .project);

    var pkg_dir = try f.tmp.dir.openDir(testing.io, "pkg", .{});
    defer pkg_dir.close(testing.io);
    const admitted = switch (try Package.admit(
        f.arena(),
        f.arena(),
        testing.io,
        pkg_dir,
        f.pkg_path,
        .{ .execute = f.trust_context() },
    )) {
        .admitted => |admitted| admitted,
        .refused => return error.TestUnexpectedResult,
    };

    // Replace the package folder at `f.pkg_path` with the marker library after admission while
    // `pkg_dir` still refers to the verified package folder.
    try f.tmp.dir.rename("pkg", f.tmp.dir, "pkg_trusted", testing.io);
    try f.tmp.dir.createDirPath(testing.io, "pkg");
    try f.write_package(HELLO_C_MANIFEST, "plugin.so", evil_lib);

    const state_dir = std.fs.path.dirname(f.store_path) orelse return error.TestUnexpectedResult;
    const marker = try std.fs.path.join(f.arena(), &.{ f.base, "marker" });
    const config = try f.arena().print("{{\"marker\":\"{s}\"}}", .{marker});
    var cache_folder: []const u8 = "";
    var cache_file: []const u8 = "";
    {
        var package: Package = undefined;
        var diag: Package.Diagnostics = .{};
        try package.load(
            testing.allocator,
            f.arena(),
            testing.io,
            pkg_dir,
            f.pkg_path,
            config,
            null,
            admitted.trust.?,
            state_dir,
            &diag,
        );
        defer package.deinit(testing.io);
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "marker", .{}));
        const outcome = try package.as_plugin().invoke(
            f.arena(),
            "tool.greet",
            "{\"name\":\"Ada\"}",
        );
        try testing.expect(!outcome.is_error);
        try testing.expectEqualStrings("{\"text\":\"hello, Ada\"}", outcome.text);
        try testing.expect(package.cache != null);
        try testing.expectEqual(Package.CacheStatus.created, package.cache.?.status);
        cache_folder = try f.arena().print(
            "state/{s}/{s}",
            .{ Package.CACHE_FOLDER, &package.cache.?.key },
        );
        cache_file = try f.arena().print("{s}/plugin.so", .{cache_folder});
        const snap_stat = try f.tmp.dir.statFile(
            testing.io,
            cache_folder,
            .{ .follow_symlinks = false },
        );
        try testing.expectEqual(std.Io.File.Kind.directory, snap_stat.kind);
        try testing.expectEqual(@as(u32, 0o700), snap_stat.permissions.toMode() & 0o777);
        const file_stat = try f.tmp.dir.statFile(
            testing.io,
            cache_file,
            .{ .follow_symlinks = false },
        );
        try testing.expectEqual(@as(u32, 0o500), file_stat.permissions.toMode() & 0o777);
    }
    // The content-addressed cache entry persists across loads and is reused without rewriting.
    try f.tmp.dir.access(testing.io, cache_file, .{});
    {
        var second: Package = undefined;
        var diag: Package.Diagnostics = .{};
        try second.load(
            testing.allocator,
            f.arena(),
            testing.io,
            pkg_dir,
            f.pkg_path,
            config,
            null,
            admitted.trust.?,
            state_dir,
            &diag,
        );
        defer second.deinit(testing.io);
        try testing.expect(second.cache != null);
        try testing.expectEqual(Package.CacheStatus.reused, second.cache.?.status);
    }

    // In-place replacement of the entry after admission is refused before loading.
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "pkg_trusted/plugin.so",
        .data = evil_lib,
    });
    var replaced: Package = undefined;
    try testing.expectError(error.ContentChanged, replaced.load(
        testing.allocator,
        f.arena(),
        testing.io,
        pkg_dir,
        f.pkg_path,
        config,
        null,
        admitted.trust.?,
        state_dir,
        null,
    ));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "marker", .{}));
}

test "plugin check: an existing 0-byte plugins.db stays 0 bytes with no table" {
    // skip: requires POSIX file permissions (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
    const fd = std.c.open(
        f.store_path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0o600),
    );
    try testing.expect(fd >= 0);
    _ = std.c.close(fd);
    _ = std.c.chmod(f.store_path, 0o600);

    var out: Writer.Allocating = .init(f.arena());
    const why = try f.run_check(f.trust_context(), .{}, &out.writer);
    try testing.expect(why != null);
    try testing.expectEqualStrings("the plugin consent store cannot be read", why.?);
    try testing.expectEqualStrings("", out.written());

    const stat = try f.tmp.dir.statFile(
        testing.io,
        "state/plugins.db",
        .{ .follow_symlinks = false },
    );
    try testing.expectEqual(@as(u64, 0), stat.size);
    try testing.expectError(
        error.FileNotFound,
        f.tmp.dir.access(testing.io, "state/plugins.db-wal", .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        f.tmp.dir.access(testing.io, "state/plugins.db-shm", .{}),
    );
}

test "plugin check: a rollback-journal plugins.db keeps its journal mode" {
    try skip_on_windows();
    const sqlite = @import("../store/sqlite.zig");
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
    try f.install_and_trust("hello-lua", .project);

    {
        var db = try sqlite.Db.open(f.store_path, .read_write);
        defer db.close();
        try db.exec("PRAGMA journal_mode = DELETE");
        var stmt = try db.prepare("PRAGMA journal_mode");
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings("delete", stmt.column_text(0));
    }

    var out: Writer.Allocating = .init(f.arena());
    const why = try f.run_check(f.trust_context(), .{}, &out.writer);
    try testing.expectEqual(@as(?[]const u8, null), why);

    {
        var db = try sqlite.Db.open(f.store_path, .read_only);
        defer db.close();
        var stmt = try db.prepare("PRAGMA journal_mode");
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings("delete", stmt.column_text(0));
    }
}

test "plugin check: store refusals cover unsafe permissions and non-database files" {
    // skip: requires POSIX file permissions (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    {
        var f: TestFixture = undefined;
        try f.init();
        defer f.deinit();
        try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
        try f.install_and_trust("hello-lua", .project);
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(f.store_path, 0o644));
        var out: Writer.Allocating = .init(f.arena());
        const why = try f.run_check(f.trust_context(), .{}, &out.writer);
        try testing.expect(why != null);
        try testing.expectEqualStrings("the plugin consent store does not open: Unsafe", why.?);
        try testing.expectEqualStrings("", out.written());
    }
    {
        var f: TestFixture = undefined;
        try f.init();
        defer f.deinit();
        try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
        const garbage = "not a sqlite database";
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/plugins.db", .data = garbage });
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(f.store_path, 0o600));
        var out: Writer.Allocating = .init(f.arena());
        const why = try f.run_check(f.trust_context(), .{}, &out.writer);
        try testing.expect(why != null);
        try testing.expect(
            std.mem.startsWith(u8, why.?, "the plugin consent store does not open: "),
        );
        try testing.expectEqualStrings("", out.written());
        const after = try f.tmp.dir.readFileAlloc(
            testing.io,
            "state/plugins.db",
            f.arena(),
            .limited(1024),
        );
        try testing.expectEqualStrings(garbage, after);
    }
}

test "plugin check: run wires --root and --state to consent lookup" {
    // skip: requires POSIX consent store and process.Args layout (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var f: TestFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write_package(LUA_MANIFEST, "plugin.lua", LUA_TOOL);
    try f.tmp.dir.createDirPath(testing.io, "other");
    const state_dir = try std.fs.path.join(f.arena(), &.{ f.base, "state" });
    const other_root = try std.fs.path.join(f.arena(), &.{ f.base, "other" });
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", f.base);
    const run_init: std.process.Init = .{
        .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty },
        .arena = &f.arena_state,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = &environ,
        .preopens = .empty,
    };

    // Untrusted: exit 1 and refusal names the plugin.
    var out1: Writer.Allocating = .init(f.arena());
    var err1: Writer.Allocating = .init(f.arena());
    const exit1 = try run(
        run_init,
        &.{ f.pkg_path, "--root", f.base, "--state", state_dir },
        &out1.writer,
        &err1.writer,
    );
    try testing.expectEqual(@as(u8, 1), exit1);
    try testing.expectEqualStrings(
        "plugin-check: refused: plugin hello-lua is not trusted for the current package content\n",
        err1.written(),
    );
    try testing.expectEqualStrings("", out1.written());

    // After trusting for f.base in state_dir, --root f.base passes and --root other fails.
    try f.install_and_trust("hello-lua", .project);
    var out2: Writer.Allocating = .init(f.arena());
    var err2: Writer.Allocating = .init(f.arena());
    const exit2 = try run(
        run_init,
        &.{ f.pkg_path, "--root", f.base, "--state", state_dir },
        &out2.writer,
        &err2.writer,
    );
    try testing.expectEqual(@as(u8, 0), exit2);
    try testing.expectEqualStrings("", err2.written());
    try testing.expect(std.mem.endsWith(u8, out2.written(), "ok\n"));

    var out3: Writer.Allocating = .init(f.arena());
    var err3: Writer.Allocating = .init(f.arena());
    const exit3 = try run(
        run_init,
        &.{ f.pkg_path, "--root", other_root, "--state", state_dir },
        &out3.writer,
        &err3.writer,
    );
    try testing.expectEqual(@as(u8, 1), exit3);
    try testing.expectEqualStrings(
        "plugin-check: refused: plugin hello-lua is not trusted for the current package content\n",
        err3.written(),
    );
}
