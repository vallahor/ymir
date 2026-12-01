//! `ymir-server antigravity usage`: prints the Antigravity 5-hour and weekly quota by sending
//! `/usage` over ACP to a clean temporary `agy` session (never writing `~/.gemini`), then
//! cleaning up the temporary folder before exit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const descriptor = @import("descriptor.zig");
const products = @import("products.zig");
const child_module = @import("child.zig");
const BackendChild = child_module;
const wire = @import("wire.zig");
const AcpAdapter = @import("wire_acp.zig");
const Loop = @import("../loop/loop.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const guard_module = @import("../sandbox/guard.zig");
const settings_files = @import("../settings/files.zig");
const settings_layers = @import("../settings/layers.zig");

pub const USAGE =
    "usage: ymir-server antigravity usage   (the Antigravity 5-hour and weekly quota)\n";

/// Maximum time to wait for `agy` to answer `/usage` before terminating the child.
pub const TIMEOUT_NS: u64 = 90 * std.time.ns_per_s;

const STDERR_TAIL_MAX: usize = 1500;
const CHILD_TOKEN_BASE: Loop.Token = 100;
const TIMEOUT_TOKEN: Loop.Token = 200;

/// Closed set of `ymir-server antigravity <subcommand>` verbs.
pub const Subcommand = enum {
    usage,
};

pub fn valid_args(args: []const []const u8) bool {
    return args.len == 1 and std.meta.stringToEnum(Subcommand, args[0]) != null;
}

/// Normalizes raw `/usage` text chunks collected from ACP into the printable stdout line.
pub fn format_quota_output(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw, " \t\r\n");
}

const ProbeState = struct {
    gpa: Allocator,
    adapter: *AcpAdapter,
    child: ?*BackendChild = null,
    output: std.ArrayList(u8) = .empty,
    stderr_tail: std.ArrayList(u8) = .empty,
    failure: ?[]u8 = null,
    prompt_sent: bool = false,
    done: bool = false,

    fn deinit(self: *ProbeState) void {
        self.output.deinit(self.gpa);
        self.stderr_tail.deinit(self.gpa);
        if (self.failure) |msg| self.gpa.free(msg);
    }

    fn set_failure(self: *ProbeState, text: []const u8) void {
        if (self.failure != null) return;
        self.failure = self.gpa.dupe(u8, text) catch null;
        self.done = true;
    }

    fn callbacks(self: *ProbeState) BackendChild.Callbacks {
        return .{
            .ctx = self,
            .on_line = on_line_cb,
            .on_err_line = on_err_line_cb,
            .on_exit = on_exit_cb,
        };
    }

    fn send_lines(self: *ProbeState, lines: []const []const u8) void {
        const ch = self.child orelse return;
        for (lines) |line| {
            ch.write_line(line) catch |err| {
                var buf: [160]u8 = undefined;
                const msg = std.fmt.bufPrint(
                    &buf,
                    "Antigravity: failed to write ACP request: {t}",
                    .{err},
                ) catch "Antigravity: failed to write ACP request";
                self.set_failure(msg);
                return;
            };
        }
    }

    fn on_line_cb(ctx: ?*anyopaque, line: []const u8) void {
        const self: *ProbeState = @ptrCast(@alignCast(ctx.?));
        if (self.done) return;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const decoded = self.adapter.decode(arena, line) catch return;
        self.send_lines(decoded.lines);

        for (decoded.events) |ev| {
            switch (ev) {
                .ready => {
                    if (self.prompt_sent) continue;
                    self.prompt_sent = true;
                    const blocks = products.usage_prompt_blocks();
                    const encoded = self.adapter.encode(arena, .{ .prompt = .{
                        .id = "usage",
                        .blocks = blocks,
                    } }) catch {
                        self.set_failure("Antigravity: failed to encode /usage prompt");
                        return;
                    };
                    self.send_lines(encoded.lines);
                },
                .text_delta => |chunk| {
                    self.output.appendSlice(self.gpa, chunk) catch {
                        self.set_failure("Antigravity: out of memory reading /usage output");
                        return;
                    };
                },
                .turn_end => |end| {
                    if (end.stop == .@"error") {
                        const msg = if (end.message.len > 0)
                            end.message
                        else
                            "Antigravity: /usage failed";
                        self.set_failure(msg);
                    } else {
                        self.done = true;
                    }
                },
                .auth_required => |auth| {
                    const msg = if (auth.url.len > 0)
                        std.fmt.allocPrint(
                            arena,
                            "Antigravity: sign in required ({s}; {s})",
                            .{ auth.hint, auth.url },
                        ) catch auth.hint
                    else
                        auth.hint;
                    self.set_failure(msg);
                },
                .err => |e| {
                    self.set_failure(e.message);
                },
                .limit => |lim| {
                    self.set_failure(lim.text);
                },
                else => {},
            }
        }
    }

    fn on_err_line_cb(ctx: ?*anyopaque, line: []const u8) void {
        const self: *ProbeState = @ptrCast(@alignCast(ctx.?));
        if (self.stderr_tail.items.len > 0) {
            self.stderr_tail.append(self.gpa, '\n') catch |err| {
                std.log.warn("antigravity usage: stderr capture failed: {t}", .{err});
                return;
            };
        }
        self.stderr_tail.appendSlice(self.gpa, line) catch |err| {
            std.log.warn("antigravity usage: stderr capture failed: {t}", .{err});
        };
        if (self.stderr_tail.items.len > STDERR_TAIL_MAX * 2) {
            const drop = self.stderr_tail.items.len - STDERR_TAIL_MAX;
            std.mem.copyForwards(
                u8,
                self.stderr_tail.items[0..STDERR_TAIL_MAX],
                self.stderr_tail.items[drop..],
            );
            self.stderr_tail.items.len = STDERR_TAIL_MAX;
        }

        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        if (self.adapter.stderr_line(arena_state.allocator(), line) catch null) |events| {
            for (events) |ev| {
                switch (ev) {
                    .auth_required => |auth| {
                        const msg = std.fmt.allocPrint(
                            arena_state.allocator(),
                            "Antigravity: sign in required ({s}; {s})",
                            .{ auth.hint, auth.url },
                        ) catch auth.hint;
                        self.set_failure(msg);
                    },
                    else => {},
                }
            }
        }
    }

    fn on_exit_cb(ctx: ?*anyopaque, info: BackendChild.ExitInfo) void {
        const self: *ProbeState = @ptrCast(@alignCast(ctx.?));
        if (self.done) return;
        if (info.stop_reason) |why| {
            if (why.len > 0) {
                self.set_failure(why);
                return;
            }
        }
        self.set_failure("Antigravity ended without answering /usage");
    }
};

/// Reads an optional `backends.antigravity.path` override from the user's global settings file.
fn read_path_override(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    const state_dir = env.get("YMIR_STATE_DIR") orelse blk: {
        const home = env.get("HOME") orelse return null;
        if (home.len == 0) return null;
        break :blk try std.fs.path.join(arena, &.{ home, ".ymir" });
    };
    if (state_dir.len == 0) return null;
    const settings_path = try std.fs.path.join(arena, &.{ state_dir, "settings.json" });
    const read = settings_files.read_layer(arena, io, .cwd(), settings_path) catch return null;
    var stack = settings_layers.empty_stack();
    stack.set(.global, read.values);
    const cfg = try settings_layers.backend_config(arena, &stack, .antigravity);
    return cfg.path;
}

/// Runs `ymir-server antigravity usage` against the installed `agy` binary.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    if (!valid_args(args)) {
        try err_out.writeAll(USAGE);
        return 2;
    }

    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const home = init.environ_map.get("HOME") orelse "";
    const path_override = try read_path_override(arena, io, init.environ_map);

    const probe_guard = guard_module.detect(gpa, io, guard_module.Kind.native());
    var cache: descriptor.DiscoveryCache = .init(gpa);
    defer cache.deinit();
    const found = try cache.discover(
        io,
        clock,
        &probe_guard,
        .full,
        &products.ANTIGRAVITY,
        init.environ_map,
        path_override,
    );
    const exe_path = switch (found) {
        .ready => |r| r.exe_path,
        else => {
            const msg = found.error_message() orelse "Antigravity (agy) is not available.";
            try err_out.print("{s}\n", .{msg});
            return 1;
        },
    };

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(arena, "/tmp/ymir-agy-usage-{s}", .{rand_hex});
    try std.Io.Dir.cwd().createDirPath(io, tmp_root);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch |err| {
        std.log.warn("antigravity usage: cleanup failed: {t}", .{err});
    };

    const session_dir = try std.fs.path.join(
        arena,
        &.{ tmp_root, "backends", products.ANTIGRAVITY.id, "usage" },
    );
    const cwd = std.process.currentPathAlloc(io, arena) catch "/tmp";

    // Render clean agent definition (tools: []) and an empty MCP config so /usage makes no MCP.
    const agent_md = try products.render_template(
        arena,
        .agy_agent_md,
        products.ANTIGRAVITY.rules_place,
        .{
            .ymir_server_exe = "",
            .mcp_socket = "",
            .system_prompt = "",
        },
    );
    const session_files = [_]child_module.SessionFile{
        .{ .path = "config/agents/ymir.md", .content = agent_md },
        .{ .path = "config/mcp_config.json", .content = "{\"mcpServers\":{}}\n" },
    };

    const values = try products.build_placeholder_values(arena, &products.ANTIGRAVITY, .{
        .folder = session_dir,
        .home = home,
    });
    const argv = try descriptor.resolve_argv(
        arena,
        exe_path,
        &products.ANTIGRAVITY,
        values,
    );

    var loop = try Loop.init(gpa, io, clock, .{});
    defer loop.deinit();

    var adapter = try AcpAdapter.init(
        gpa,
        products.ANTIGRAVITY.tool_name,
        products.ANTIGRAVITY.login_hint,
    );
    defer adapter.deinit();

    var state: ProbeState = .{ .gpa = gpa, .adapter = &adapter };
    defer state.deinit();

    var limiter: child_module.Limiter = .{};
    defer limiter.deinit(gpa);

    const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
    var backend_child: BackendChild = undefined;
    var start_err_buf: [256]u8 = undefined;
    var start_err_msg: []const u8 = "";
    backend_child.start(
        gpa,
        io,
        &loop,
        &limiter,
        &products.ANTIGRAVITY,
        .{
            .argv = argv,
            .cwd = cwd,
            .ymir_home = tmp_root,
            .session_id = "usage",
            .home = home,
            .runner_env = init.environ_map,
            .files = &session_files,
            .guard = &guard,
            .sandbox_enabled = false,
            .callbacks = state.callbacks(),
        },
        CHILD_TOKEN_BASE,
        &start_err_buf,
        &start_err_msg,
    ) catch |err| {
        if (start_err_msg.len > 0) {
            try err_out.print("{s}\n", .{start_err_msg});
        } else {
            try err_out.print("Antigravity did not start ({s}: {t})\n", .{ exe_path, err });
        }
        return 1;
    };
    defer backend_child.deinit();
    state.child = &backend_child;

    // Kick off ACP initialize handshake (`clientInfo: {"name":"ymir","version":...}`).
    const init_out = try adapter.encode(arena, .{ .start = .{
        .cwd = cwd,
        .client_name = products.CLIENT_NAME,
        .client_version = products.CLIENT_VERSION,
    } });
    state.send_lines(init_out.lines);

    const timeout_id = try loop.timer_after(TIMEOUT_NS, TIMEOUT_TOKEN);
    defer _ = loop.timer_cancel(timeout_id) catch false;

    var events: [16]Loop.Event = undefined;
    while (!state.done and !backend_child.done()) {
        const ready = try loop.wait(&events, 50 * std.time.ns_per_ms);
        for (ready) |ev| {
            if (ev.token == TIMEOUT_TOKEN) {
                state.set_failure("Antigravity timed out waiting for /usage");
                break;
            }
            if (backend_child.owns(ev.token)) {
                backend_child.handle(ev);
            }
        }
    }

    if (!backend_child.done()) {
        backend_child.stop();
        const stop_deadline = clock.monotonic_ns() + 2 * std.time.ns_per_s;
        while (!backend_child.done() and clock.monotonic_ns() < stop_deadline) {
            const ready = loop.wait(&events, 20 * std.time.ns_per_ms) catch break;
            for (ready) |ev| {
                if (backend_child.owns(ev.token)) backend_child.handle(ev);
            }
        }
    }
    backend_child.close();

    if (state.failure) |msg| {
        try err_out.print("{s}\n", .{msg});
        if (state.stderr_tail.items.len > 0) {
            const tail = if (state.stderr_tail.items.len > STDERR_TAIL_MAX)
                state.stderr_tail.items[state.stderr_tail.items.len - STDERR_TAIL_MAX ..]
            else
                state.stderr_tail.items;
            try err_out.print("{s}\n", .{tail});
        }
        return 1;
    }

    const formatted = format_quota_output(state.output.items);
    if (formatted.len == 0) {
        try err_out.writeAll("Antigravity ended without an answer\n");
        return 1;
    }
    try out.print("{s}\n", .{formatted});
    return 0;
}

const testing = std.testing;

// no reference test: grep for "agy_usage" in a0301b53d found Odin src/runner/agy_usage.odin
// with no unit test.
test "backend_usage: argument validation and quota output formatting" {
    try testing.expect(valid_args(&.{"usage"}));
    try testing.expect(!valid_args(&.{}));
    try testing.expect(!valid_args(&.{"status"}));
    try testing.expect(!valid_args(&.{ "usage", "--extra" }));

    try testing.expectEqualStrings(
        "5h: 12% used\nweekly: 4% used",
        format_quota_output("  \n\r5h: 12% used\nweekly: 4% used\r\n  "),
    );
    try testing.expectEqualStrings("", format_quota_output("   \n\t\r  "));
}
