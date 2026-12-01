//! Layer 7 integration tests for the agent backend driver, routing, discovery gating,
//! settings validation, Ymir policy ask flow over MCP, worker steer delivery, rate-limit
//! stop without retry, subscription cost accounting, and `antigravity usage` CLI helpers.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const BackendDriver = @import("backend_driver.zig");
const agent_module = @import("agent.zig");
const claude_module = @import("claude.zig");
const backend = @import("../backend/root.zig");
const descriptor = backend.descriptor;
const products = backend.products;
const McpServer = backend.mcp_server;
const Session = backend.session;
const usage_cli = backend.usage;
const plugin = @import("../plugin/root.zig");
const settings_table = @import("../settings/table.zig");
const settings_layers = @import("../settings/layers.zig");
const notes_module = @import("../agent/notes.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const unix_socket = @import("../loop/unix_socket.zig");
const fd_module = @import("../loop/fd.zig");

const FakeChild = struct {
    gpa: Allocator,
    start_count: u32 = 0,
    stop_count: u32 = 0,
    written: std.ArrayList([]u8) = .empty,

    fn init(gpa: Allocator) FakeChild {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FakeChild) void {
        for (self.written.items) |line| self.gpa.free(line);
        self.written.deinit(self.gpa);
    }

    fn ops(self: *FakeChild) Session.ChildOps {
        return .{
            .ctx = self,
            .start_fn = start_fn,
            .write_line_fn = write_fn,
            .stop_fn = stop_fn,
        };
    }

    fn start_fn(ctx: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
        const self: *FakeChild = @ptrCast(@alignCast(ctx));
        self.start_count += 1;
        return .ok;
    }

    fn write_fn(ctx: *anyopaque, line: []const u8) bool {
        const self: *FakeChild = @ptrCast(@alignCast(ctx));
        const dup = self.gpa.dupe(u8, line) catch return false;
        self.written.append(self.gpa, dup) catch {
            self.gpa.free(dup);
            return false;
        };
        return true;
    }

    fn stop_fn(ctx: *anyopaque) void {
        const self: *FakeChild = @ptrCast(@alignCast(ctx));
        self.stop_count += 1;
    }
};

fn write_fake_exe(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    version_output: []const u8,
) !void {
    var buf: [256]u8 = undefined;
    const script = try std.fmt.bufPrint(&buf, "#!/bin/sh\necho \"{s}\"\n", .{version_output});
    try dir.writeFile(io, .{
        .sub_path = name,
        .data = script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });
}

fn send_mcp_request(sock_path: []const u8, req_line: []const u8, gpa: Allocator) ![]u8 {
    const fd = try unix_socket.connect(sock_path);
    defer fd_module.close(fd);

    var sent: usize = 0;
    while (sent < req_line.len) {
        const rc = std.c.write(fd, req_line.ptr + sent, req_line.len - sent);
        if (rc <= 0) return error.WriteFailed;
        sent += @intCast(rc);
    }
    const nl = "\n";
    _ = std.c.write(fd, nl.ptr, 1);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [1024]u8 = undefined;
    var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        const prc = std.c.poll(&pfd, 1, 5000);
        if (prc <= 0) break;
        const rc = std.c.read(fd, &chunk, chunk.len);
        if (rc <= 0) break;
        const slice = chunk[0..@intCast(rc)];
        if (std.mem.findScalar(u8, slice, '\n')) |idx| {
            try out.appendSlice(gpa, slice[0..idx]);
            break;
        }
        try out.appendSlice(gpa, slice);
    }
    return out.toOwnedSlice(gpa);
}

// no reference test: grep for "backend_integration" in a0301b53d found no L7 backend driver tests
test "backend_integration: route selection, discovery gating, and API-key isolation" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    // API-key providers ALWAYS resolve to native, never a backend.
    const native = BackendDriver.RouteDecision.native;
    try testing.expectEqual(native, BackendDriver.resolve_route("anthropic/claude-opus-4-6", &.{}));
    try testing.expectEqual(native, BackendDriver.resolve_route("openai/gpt-5", &.{}));
    try testing.expectEqual(native, BackendDriver.resolve_route("google/gemini-2.5-pro", &.{}));
    try testing.expectEqual(native, BackendDriver.resolve_route("custom/local-llm", &.{}));
    try testing.expectEqual(native, BackendDriver.resolve_route("bare-model", &.{}));

    // Backend providers route to their product when no native subscription plugin overrides them.
    try testing.expectEqual(
        BackendDriver.RouteDecision{ .backend = .@"claude-code" },
        BackendDriver.resolve_route("claude-code/sonnet", &.{}),
    );
    try testing.expectEqual(
        BackendDriver.RouteDecision{ .backend = .antigravity },
        BackendDriver.resolve_route("antigravity/gemini-4-neon", &.{}),
    );

    // Enabled `claude-subscription` provider plugin keeps `claude-code` on the native route,
    // while `antigravity` remains on the backend route.
    const sub_entries = [_]plugin.Registry.Entry{.{
        .plugin = "claude-sub",
        .descriptor = .{ .provider = .{
            .id = "claude-subscription",
            .wire = .anthropic,
            .base = "",
            .credential_strategy = .@"claude-subscription",
        } },
    }};
    try testing.expectEqual(
        BackendDriver.RouteDecision.native,
        BackendDriver.resolve_route("claude-code/opus", &sub_entries),
    );
    try testing.expectEqual(
        BackendDriver.RouteDecision{ .backend = .antigravity },
        BackendDriver.resolve_route("antigravity/gemini-4-neon", &sub_entries),
    );

    // Discovery gating: no executables found -> 0 backend models offered.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var empty_env: std.process.Environ.Map = .init(arena);
    var empty_cache: descriptor.DiscoveryCache = .init(gpa);
    defer empty_cache.deinit();
    const none_found = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &empty_cache,
        &empty_env,
        .{},
        &.{},
    );
    try testing.expectEqual(@as(usize, 0), none_found.len);

    // Below-min-version binary is NOT offered; valid binary via `backends.<id>.path` IS offered.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_fake_exe(io, tmp.dir, "claude-old", "2.1.100 (Claude Code)");
    try write_fake_exe(io, tmp.dir, "claude-ok", "2.1.332 (Claude Code)");
    try write_fake_exe(io, tmp.dir, "agy-ok", "1.5.20");
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const claude_old = try std.fs.path.join(arena, &.{ root_path, "claude-old" });
    const claude_ok = try std.fs.path.join(arena, &.{ root_path, "claude-ok" });
    const agy_ok = try std.fs.path.join(arena, &.{ root_path, "agy-ok" });

    var old_cache: descriptor.DiscoveryCache = .init(gpa);
    defer old_cache.deinit();
    const old_rows = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &old_cache,
        &empty_env,
        .{ .claude_code = .{ .path = claude_old } },
        &.{},
    );
    try testing.expectEqual(@as(usize, 0), old_rows.len);

    var ok_cache: descriptor.DiscoveryCache = .init(gpa);
    defer ok_cache.deinit();
    const both_rows = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &ok_cache,
        &empty_env,
        .{
            .claude_code = .{ .path = claude_ok },
            .antigravity = .{ .path = agy_ok },
        },
        &.{},
    );
    try testing.expectEqual(
        claude_module.MODELS.len + BackendDriver.ANTIGRAVITY_MODELS.len,
        both_rows.len,
    );

    // With `claude-subscription` enabled, `claude-code` is omitted while `antigravity` stays.
    const sub_rows = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &ok_cache,
        &empty_env,
        .{
            .claude_code = .{ .path = claude_ok },
            .antigravity = .{ .path = agy_ok },
        },
        &sub_entries,
    );
    try testing.expectEqual(BackendDriver.ANTIGRAVITY_MODELS.len, sub_rows.len);
    for (sub_rows) |row| {
        try testing.expectEqualStrings("antigravity", row.provider);
    }
}

// no reference test: grep for "backends" settings in a0301b53d found no override setting tests
test "backend_integration: settings backends path and max_children overrides" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const setting = settings_table.find("backends").?;
    try testing.expect(try settings_layers.valid(
        gpa,
        setting,
        "{\"claude-code\":{\"path\":\"/opt/bin/claude\",\"max_children\":5}," ++
            "\"antigravity\":{\"path\":\"~/.local/bin/agy\",\"max_children\":2}}",
    ));
    // Arbitrary argv is strictly refused.
    try testing.expect(!try settings_layers.valid(
        gpa,
        setting,
        "{\"claude-code\":{\"argv\":[\"--bare\"]}}",
    ));

    var stack = settings_layers.empty_stack();
    stack.set(.global, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"claude-code\":{\"path\":\"/usr/local/bin/claude\",\"max_children\":3}," ++
            "\"antigravity\":{\"path\":\"/opt/bin/agy\"}}",
    }} });
    stack.set(.project, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"antigravity\":{\"max_children\":6}}",
    }} });

    const overrides = try BackendDriver.BackendOverrides.from_stack(arena, &stack);
    try testing.expectEqualStrings("/usr/local/bin/claude", overrides.claude_code.path.?);
    try testing.expectEqual(@as(?u32, 3), overrides.claude_code.max_children);
    try testing.expectEqualStrings("/opt/bin/agy", overrides.antigravity.path.?);
    try testing.expectEqual(@as(?u32, 6), overrides.antigravity.max_children);
}

// no reference test: grep for "codemode ask policy" backend test in a0301b53d found none
test "backend_integration: codemode ask fires once from ymir, never from backend" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const AskHook = struct {
        asks_requested: std.atomic.Value(u32) = .init(0),
        executed: std.atomic.Value(u32) = .init(0),

        fn run(
            ctx: ?*anyopaque,
            alloc: Allocator,
            parent_call_id: []const u8,
            _: []const u8,
            approval: agent_module.ApprovalWait,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!McpServer.CallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.asks_requested.fetchAdd(1, .acq_rel);
            const outcome = try approval.wait(approval.context, .{
                .call_id = parent_call_id,
                .tool = "edit",
                .what = "src/app.zig",
                .policy = "The project policy asks: edit src/*",
            });
            switch (outcome) {
                .allow => {
                    _ = self.executed.fetchAdd(1, .acq_rel);
                    return .{ .text = try alloc.dupe(u8, "edited src/app.zig"), .is_error = false };
                },
                .deny, .stopped, .unavailable => {
                    return .{
                        .text = try alloc.dupe(u8, "denied by ymir policy"),
                        .is_error = true,
                    };
                },
            }
        }
    };

    var hook: AskHook = .{};
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .test_child_ops = fake_child.ops(),
        .test_codemode_run = AskHook.run,
        .test_codemode_ctx = &hook,
    });
    defer driver.deinit();
    try driver.open();
    const sock_path = try driver.start_mcp_for_test();

    // Start turn and feed Claude stream-json init + backend permission prompt for codemode.
    try driver.agent().prompt(.{ .text = "edit src/app.zig" });
    try driver.feed_line(
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-ask\"," ++
            "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
    );
    // Product asks permission for mcp__ymir__codemode: L4 MUST auto-allow with no card!
    try driver.feed_line(
        "{\"type\":\"control_request\",\"request_id\":\"perm-1\"," ++
            "\"request\":{\"subtype\":\"can_use_tool\"," ++
            "\"tool_name\":\"mcp__ymir__codemode\"," ++
            "\"input\":{\"code\":\"tools.edit{}\"}}}",
    );
    // Product emits tool_use for mcp__ymir__codemode.
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\"," ++
            "\"id\":\"call-1\",\"name\":\"mcp__ymir__codemode\"," ++
            "\"input\":{\"code\":\"tools.edit{}\"}}],\"stop_reason\":\"tool_use\"}}",
    );

    // Drain outputs so far: MUST see tool_start and ZERO approval events from backend permission!
    var saw_tool_start = false;
    var backend_approvals: u32 = 0;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .pending => break,
            .tool_start => |t| {
                try testing.expectEqualStrings("codemode", t.name);
                saw_tool_start = true;
            },
            .approval => backend_approvals += 1,
            else => {},
        }
    }
    try testing.expect(saw_tool_start);
    try testing.expectEqual(@as(u32, 0), backend_approvals);

    // Verify L4 auto-allowed the product permission directly on the wire.
    var saw_wire_allow = false;
    for (fake_child.written.items) |line| {
        if (std.mem.find(u8, line, "\"behavior\":\"allow\"") != null) {
            saw_wire_allow = true;
            break;
        }
    }
    try testing.expect(saw_wire_allow);

    // Now invoke codemode over the real L2 MCP Unix socket from a client thread; it will block
    // on Ymir's own `ask` policy rule until the runner answers.
    const McpThreadArgs = struct {
        sock: []const u8,
        gpa: Allocator,
        reply: ?[]u8 = null,
    };
    var mcp_args: McpThreadArgs = .{ .sock = sock_path, .gpa = gpa };
    const client_thread = try std.Thread.spawn(.{}, struct {
        fn run(a: *McpThreadArgs) void {
            const req =
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
                "\"params\":{\"name\":\"codemode\"," ++
                "\"arguments\":{\"code\":\"tools.edit{}\"}}}";
            a.reply = send_mcp_request(a.sock, req, a.gpa) catch null;
        }
    }.run, .{&mcp_args});

    // Poll driver.next() until Ymir's SINGLE policy approval card arrives, then answer allow.
    var ymir_approvals: u32 = 0;
    var deadline_spins: u32 = 0;
    while (ymir_approvals == 0 and deadline_spins < 200) : (deadline_spins += 1) {
        if (driver.agent().next()) |ev| {
            switch (ev) {
                .approval => |appr| {
                    ymir_approvals += 1;
                    try testing.expectEqualStrings("edit", appr.tool);
                    try testing.expectEqualStrings("src/app.zig", appr.what);
                    try testing.expectEqualStrings(
                        "The project policy asks: edit src/*",
                        appr.policy,
                    );
                    driver.agent().answer(.{ .call_id = appr.call_id, .nonce = appr.nonce }, true);
                },
                .pending => io.sleep(.fromMilliseconds(5), .awake) catch |err| switch (err) {
                    error.Canceled => break,
                },
                else => {},
            }
        }
    }
    client_thread.join();
    defer if (mcp_args.reply) |rep| gpa.free(rep);

    try testing.expectEqual(@as(u32, 1), ymir_approvals);
    try testing.expectEqual(@as(u32, 1), hook.asks_requested.load(.acquire));
    try testing.expectEqual(@as(u32, 1), hook.executed.load(.acquire));
    try testing.expect(mcp_args.reply != null);
    try testing.expect(std.mem.find(u8, mcp_args.reply.?, "edited src/app.zig") != null);

    // Finish the turn and verify tool_end uses the L2 result text and done fires cleanly.
    try driver.feed_line(
        "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\"," ++
            "\"tool_use_id\":\"call-1\",\"content\":\"product-summary\"," ++
            "\"is_error\":false}]}}",
    );
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":" ++
            "[{\"type\":\"text\",\"text\":\"Done.\"}],\"stop_reason\":\"end_turn\"}}",
    );
    try driver.feed_line(
        "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
            "\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}",
    );

    var saw_tool_end = false;
    var saw_done = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .tool_end => |te| {
                try testing.expectEqualStrings("edited src/app.zig", te.output);
                try testing.expect(!te.is_error);
                saw_tool_end = true;
            },
            .done => {
                saw_done = true;
                break;
            },
            .pending => break,
            else => {},
        }
    }
    try testing.expect(saw_tool_end);
    try testing.expect(saw_done);
}

// no reference test: grep for "worker steer" backend test in a0301b53d found none
test "backend_integration: worker pushed mail delivers as steer on claude-code and antigravity" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const MailFeed = struct {
        pending: ?[]const u8 = null,

        const VTABLE: notes_module.Sources.VTable = blk: {
            var vt = notes_module.Sources.none.vtable.*;
            vt.take_steers = take_steers_fn;
            break :blk vt;
        };

        fn sources(self: *@This()) notes_module.Sources {
            return .{
                .context = self,
                .vtable = &VTABLE,
            };
        }

        fn take_steers_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = self.pending orelse return &.{};
            self.pending = null;
            const out = try arena.alloc([]const u8, 1);
            out[0] = try arena.dupe(u8, msg);
            return out;
        }
    };

    // 1. Claude Code (stream_json): steer writes immediately during an active turn.
    {
        var feed: MailFeed = .{};
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .@"claude-code",
            .cwd = "/tmp",
            .notes = feed.sources(),
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        try driver.agent().prompt(.{ .text = "start work" });
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"w-cc\"," ++
                "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
                "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
        );
        const before_lines = fake_child.written.items.len;

        // Push worker mail and let driver.next() poll worker steers.
        feed.pending = "[ymir steer from parent]\nprioritize tests first";
        _ = driver.agent().next();

        try testing.expect(fake_child.written.items.len > before_lines);
        const last = fake_child.written.items[fake_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, last, "prioritize tests first") != null);
    }

    // 2. Antigravity (acp): steer queues during a turn and flushes as one prompt on turn_end.
    {
        var feed: MailFeed = .{};
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .antigravity,
            .cwd = "/tmp",
            .notes = feed.sources(),
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        // Complete ACP initialize + session/new handshake.
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-w1"}}
        );
        try driver.agent().prompt(.{ .text = "start work" });

        // Push worker mail while ACP turn is in flight: MUST queue (not send mid-turn).
        const lines_before = fake_child.written.items.len;
        feed.pending = "[ymir steer from parent]\ncheck edge case";
        _ = driver.agent().next();
        try testing.expectEqual(lines_before, fake_child.written.items.len);
        try testing.expect(driver.agent().steer_pending());

        // End current ACP prompt -> queued steer flushes immediately as the next prompt.
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
        );
        try testing.expect(!driver.agent().steer_pending());
        try testing.expect(fake_child.written.items.len > lines_before);
        const flushed = fake_child.written.items[fake_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, flushed, "check edge case") != null);
    }
}

// no reference test: grep for "rate_limit_event" backend driver test in a0301b53d found none
test "backend_integration: rate limit stops turn without retry and subscription cost is included" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .test_child_ops = fake_child.ops(),
    });
    defer driver.deinit();
    try driver.open();
    try driver.agent().prompt(.{ .text = "hello" });
    try driver.feed_line(
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-lim\"," ++
            "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
    );
    const starts_before = fake_child.start_count;

    // Emit usage update first to verify subscription cost = included ($0 known, not unknown).
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":" ++
            "[{\"type\":\"text\",\"text\":\"Working...\"}]," ++
            "\"usage\":{\"input_tokens\":500,\"output_tokens\":25," ++
            "\"cache_read_input_tokens\":100}}}",
    );
    const st = driver.agent().stats();
    try testing.expectEqualStrings("claude-code", st.provider);
    try testing.expectEqual(@as(i64, 500), st.input);
    try testing.expectEqual(@as(i64, 25), st.output);
    try testing.expectEqual(@as(i64, 100), st.cache_read);
    try testing.expectEqual(@as(f64, 0), st.cost);
    try testing.expectEqual(@as(f64, 0), st.estimated);
    try testing.expect(st.reported >= 1);
    try testing.expectEqual(@as(i64, 0), st.unknown);

    // Emit rejected rate-limit event: MUST stop turn immediately with product text, NO retry!
    try driver.feed_line(
        "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\"," ++
            "\"resetsAt\":1796100000,\"rateLimitType\":\"five_hour\"}}",
    );

    var saw_failure = false;
    var saw_retry = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .failure => |f| {
                saw_failure = true;
                try testing.expect(f.text.len > 0);
            },
            .retry_start => saw_retry = true,
            .pending => break,
            else => {},
        }
    }
    try testing.expect(saw_failure);
    try testing.expect(!saw_retry);
    // No restart / no retry attempt occurred.
    try testing.expectEqual(starts_before, fake_child.start_count);
    // Turn is no longer active (next returns null).
    try testing.expect(driver.agent().next() == null);
}

// no reference test: grep for "antigravity usage" CLI test in a0301b53d found none
test "backend_integration: antigravity usage command args and output formatting" {
    try testing.expect(usage_cli.valid_args(&.{"usage"}));
    try testing.expect(!usage_cli.valid_args(&.{}));
    try testing.expect(!usage_cli.valid_args(&.{"quota"}));
    try testing.expect(!usage_cli.valid_args(&.{ "usage", "extra" }));

    try testing.expectEqualStrings(
        "5-hour: 10% used\nWeekly: 2% used",
        usage_cli.format_quota_output("\n  5-hour: 10% used\nWeekly: 2% used \r\n"),
    );

    const blocks = products.usage_prompt_blocks();
    try testing.expect(products.is_usage_passthrough(&products.ANTIGRAVITY, blocks));
}

// no reference test: grep for "post_call_envelope" in a0301b53d found none
test "backend_integration: acp mid-turn piggyback drains steer_queue and caps oversized output" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const LiveFeed = struct {
        mail: ?[]const u8 = null,
        status: ?[]const u8 = null,

        const VTABLE: notes_module.Sources.VTable = blk: {
            var vt = notes_module.Sources.none.vtable.*;
            vt.take_mail = take_mail_fn;
            vt.status = status_fn;
            break :blk vt;
        };

        fn sources(self: *@This()) notes_module.Sources {
            return .{ .context = self, .vtable = &VTABLE };
        }

        fn take_mail_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = self.mail orelse return &.{};
            self.mail = null;
            const out = try arena.alloc([]const u8, 1);
            out[0] = try arena.dupe(u8, msg);
            return out;
        }

        fn status_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = self.status orelse return "";
            self.status = null;
            return arena.dupe(u8, msg);
        }
    };

    const HookCtx = struct {
        big_output: bool = false,

        fn run(
            ctx: ?*anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: agent_module.ApprovalWait,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!McpServer.CallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.big_output) {
                const buf = try alloc.alloc(u8, 12_000);
                @memset(buf, 'x');
                return .{ .text = buf, .is_error = false };
            }
            return .{ .text = try alloc.dupe(u8, "ok-result"), .is_error = false };
        }
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(io, &cwd_buf);
    const cwd_path = cwd_buf[0..cwd_len];

    var feed: LiveFeed = .{};
    var hook: HookCtx = .{};
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = cwd_path,
        .notes = feed.sources(),
        .test_child_ops = fake_child.ops(),
        .test_codemode_run = HookCtx.run,
        .test_codemode_ctx = &hook,
    });
    defer driver.deinit();
    try driver.open();
    const sock_path = try driver.start_mcp_for_test();

    // Complete ACP initialize + session/new handshake and start turn 1.
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-piggy"}}
    );
    try driver.agent().prompt(.{ .text = "start work" });

    // (b) Queue a steer + unread mail + child status during active turn.
    _ = try driver.agent().steer(.{ .text = "urgent: rebase first" });
    try testing.expect(driver.agent().steer_pending());
    feed.mail = "#8613 reply from oracle";
    feed.status = "yw_child1 (tests): done (exit 0)";

    const lines_before_mcp = fake_child.written.items.len;
    const resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 1\"}}}",
        gpa,
    );
    defer gpa.free(resp);

    // Mid-turn MCP response carries piggybacked steer, mail, and child status.
    try testing.expect(std.mem.find(u8, resp, "ok-result") != null);
    try testing.expect(std.mem.find(u8, resp, "[ymir mail] urgent: rebase first") != null);
    try testing.expect(std.mem.find(u8, resp, "[ymir mail] #8613 reply from oracle") != null);
    try testing.expect(
        std.mem.find(u8, resp, "[ymir status] yw_child1 (tests): done (exit 0)") != null,
    );
    // steer_queue was atomically drained, so turn_end does NOT send a duplicate prompt.
    try testing.expect(!driver.agent().steer_pending());
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
    );
    try testing.expectEqual(lines_before_mcp, fake_child.written.items.len);

    // (c) Steer arriving after the last tools/call still flushes once on turn_end.
    try driver.agent().prompt(.{ .text = "turn 2" });
    const lines_before_t2_end = fake_child.written.items.len;
    _ = try driver.agent().steer(.{ .text = "after last tool call" });
    try testing.expect(driver.agent().steer_pending());
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}
    );
    try testing.expect(!driver.agent().steer_pending());
    try testing.expectEqual(lines_before_t2_end + 1, fake_child.written.items.len);
    const flushed = fake_child.written.items[fake_child.written.items.len - 1];
    try testing.expect(std.mem.find(u8, flushed, "after last tool call") != null);

    // P0.4: Oversized 12 KB ACP response spills to file and stays <= 7,500 B.
    hook.big_output = true;
    const big_resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 2\"}}}",
        gpa,
    );
    defer gpa.free(big_resp);
    try testing.expect(std.mem.find(u8, big_resp, "truncated for ACP") != null);
    try testing.expect(std.mem.find(u8, big_resp, "mcp-spill-") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, big_resp, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("result").?.object.get("content").?.array.items[0];
    const text_val = content.object.get("text").?.string;
    try testing.expect(text_val.len <= products.ANTIGRAVITY.mcp_max_response_bytes);
}
