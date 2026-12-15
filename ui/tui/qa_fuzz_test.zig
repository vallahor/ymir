//! Model-free, deterministic TUI cell-grid fuzzing and layout invariant QA harness.
//! Drives `App` + `Screen.draw` -> captured ANSI stream -> `ghostty-vt` `vt.Terminal`
//! purely in-process with seeded PRNG and synthetic fixtures (zero network, zero LLM).

const std = @import("std");
const builtin = @import("builtin");
const vt = @import("ghostty-vt");
const ymir_client = @import("ymir_client");

const App = @import("app.zig");
const Screen = @import("screen.zig");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const event = @import("event.zig");
const tty = @import("tty.zig");
const hit = @import("hit.zig");
const popup = @import("popup.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;
const wire = ymir_client.wire;
const Client = ymir_client.client.Client;

const Viewport = struct { cols: u16, rows: u16 };

const MATRIX_VIEWPORTS = [_]Viewport{
    .{ .cols = 1, .rows = 1 },
    .{ .cols = 2, .rows = 2 },
    .{ .cols = 10, .rows = 4 },
    .{ .cols = 40, .rows = 12 },
    .{ .cols = 60, .rows = 20 },
    .{ .cols = 80, .rows = 24 },
    .{ .cols = 100, .rows = 30 },
    .{ .cols = 120, .rows = 40 },
    .{ .cols = 200, .rows = 60 },
};

const FUZZ_SEEDS = [_]u64{
    0x5a17_0001_cafe_babe,
    0x5a17_0002_dead_beef,
    0x5a17_0003_1234_5678,
};

const FUZZ_STEPS_PER_SEED: u32 = 100;

const OverlayKind = enum {
    none,
    help,
    model_picker,
    resume_picker,
    fork_picker,
    subagents,
    settings,
    access,
    usage,

    fn label(kind: OverlayKind) []const u8 {
        return @tagName(kind);
    }
};

const TESTABLE_OVERLAYS = [_]OverlayKind{
    .help,
    .model_picker,
    .resume_picker,
    .fork_picker,
    .subagents,
    .settings,
    .access,
};

const AppStateKind = enum {
    idle,
    streaming,
    approval,
    subagents,
    fuzz,

    fn label(state: AppStateKind) []const u8 {
        return @tagName(state);
    }
};

const AuditContext = struct {
    seed: u64 = 0,
    step: u32 = 0,
    width: u16,
    height: u16,
    overlay: OverlayKind,
    state: AppStateKind,
};

const SYNTHETIC_MODELS = [_]wire.ModelInfo{
    .{ .provider = "acme", .id = "nova-mini", .name = "Nova Mini", .context_window = 128_000 },
    .{ .provider = "acme", .id = "nova-pro", .name = "Nova Pro", .context_window = 200_000 },
    .{
        .provider = "acme",
        .id = "nova-ultra",
        .name = "Nova Ultra",
        .context_window = 1_000_000,
    },
    .{ .provider = "local", .id = "qwen-coder", .name = "Qwen Coder", .context_window = 64_000 },
};

const SYNTHETIC_SESSIONS = [_]wire.SessionSummary{
    .{
        .id = "sess_alpha_001",
        .title = "Refactor cell buffer",
        .last_active = "2026-12-15T05:00:00Z",
        .status = .idle,
        .size_bytes = 4096,
        .events = 24,
    },
    .{
        .id = "sess_beta_002",
        .title = "Debug CJK table wrap 日本語",
        .last_active = "2026-12-14T22:15:00Z",
        .status = .idle,
        .size_bytes = 12_800,
        .events = 68,
    },
    .{
        .id = "sess_gamma_003",
        .title = "Investigate approval chips",
        .last_active = "2026-12-13T11:30:00Z",
        .status = .idle,
        .size_bytes = 2048,
        .events = 12,
    },
};

const SYNTHETIC_SUBAGENTS = [_]wire.SubagentInfo{
    .{
        .session = "sub_worker_1",
        .state = "running",
        .name = "build-check",
        .role = "worker",
        .model = "acme/nova-pro",
        .activity = "Running unit tests",
        .started_ms = 1000,
        .diff_add = 42,
        .diff_del = 7,
        .diff_files = 2,
    },
    .{
        .session = "sub_worker_2",
        .state = "completed",
        .name = "lint-audit",
        .role = "reviewer",
        .model = "acme/nova-mini",
        .activity = "Done",
        .started_ms = 500,
        .ended_ms = 1800,
        .result = "Clean diff",
    },
};

const CellSnapshot = struct {
    wide: vt.Cell.Wide,
    cp_count: u8,
    cps: [cells.GRAPHEME_CODEPOINTS_MAX]u21,

    fn eql(a: CellSnapshot, b: CellSnapshot) bool {
        if (a.wide != b.wide) return false;
        if (a.cp_count != b.cp_count) return false;
        return std.mem.eql(u21, a.cps[0..a.cp_count], b.cps[0..b.cp_count]);
    }
};

/// In-process TUI harness wiring `App`, `Screen`, `cells.Buffer`, and `vt.Terminal`
/// through an anonymous capture file so every `Screen.draw` ANSI byte is parsed by
/// `ghostty-vt` without any PTY, subprocess, or network socket.
const Harness = struct {
    gpa: Allocator,
    fixture_arena: std.heap.ArenaAllocator,
    frame_arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    sink_file: std.Io.File,
    read_pos: u64 = 0,
    sink_tty: tty.Tty,
    app: App,
    client: Client,
    screen: Screen = .{},
    front: cells.Buffer,
    back: cells.Buffer,
    terminal: vt.Terminal,
    width: u16,
    height: u16,
    method: cells.WidthMethod = .grapheme_cluster,
    depth: diff.Depth = .truecolor,
    clear_next: bool = true,
    now_s: i64 = 1_765_000_000,
    awake_ms: i64 = 10_000,
    seq: i64 = 100,

    fn init(gpa: Allocator, cols: u16, rows: u16) !Harness {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var sink_file = try tmp.dir.createFile(testing.io, "ansi_capture.bin", .{ .read = true });
        errdefer sink_file.close(testing.io);

        var sink_tty: tty.Tty = if (builtin.os.tag == .windows)
            .{ .win = .{ .out_handle = sink_file.handle } }
        else
            .{ .fd = sink_file.handle };
        _ = &sink_tty;

        var front = try cells.Buffer.init(gpa, cols, rows);
        errdefer front.deinit(gpa);
        var back = try cells.Buffer.init(gpa, cols, rows);
        errdefer back.deinit(gpa);

        var terminal = try vt.Terminal.init(testing.io, gpa, .{ .cols = cols, .rows = rows });
        errdefer terminal.deinit(gpa);
        feed_vt(&terminal, "\x1b[?2027h");

        var client = try Client.init(gpa, testing.io, .{});
        errdefer client.deinit();

        var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
        errdefer app.deinit();
        set_session(&app, "sess_qa_01", "QA Session");
        app.models = &SYNTHETIC_MODELS;
        app.status.set_setting(.{ .key = "model", .value = .{ .string = "acme/nova-pro" } });
        app.status.set_model_catalog(&SYNTHETIC_MODELS);
        app.status.set_setting(.{ .key = "mode", .value = .{ .string = "default" } });
        app.status.set_setting(.{ .key = "thinking", .value = .{ .string = "medium" } });

        return .{
            .gpa = gpa,
            .fixture_arena = .init(gpa),
            .frame_arena = .init(gpa),
            .tmp = tmp,
            .sink_file = sink_file,
            .sink_tty = sink_tty,
            .app = app,
            .client = client,
            .front = front,
            .back = back,
            .terminal = terminal,
            .width = cols,
            .height = rows,
        };
    }

    fn deinit(h: *Harness) void {
        h.screen.deinit(h.gpa);
        h.app.deinit();
        h.client.deinit();
        h.terminal.deinit(h.gpa);
        h.back.deinit(h.gpa);
        h.front.deinit(h.gpa);
        h.sink_file.close(testing.io);
        h.tmp.cleanup();
        h.frame_arena.deinit();
        h.fixture_arena.deinit();
    }

    fn active_overlay(h: *const Harness) OverlayKind {
        if (h.app.status.usage.shown) return .usage;
        if (h.app.help_overlay.open) return .help;
        if (h.app.subagents.open) return .subagents;
        if (h.app.resume_picker.open) return .resume_picker;
        if (h.app.model_picker.open) return .model_picker;
        if (h.app.fork_picker.open) return .fork_picker;
        if (h.app.settings_overlay.open) {
            return switch (h.app.settings_overlay.tab) {
                .policy, .sandbox => .access,
                .general, .model, .account => .settings,
            };
        }
        return .none;
    }

    fn resize(h: *Harness, cols: u16, rows: u16) !void {
        try h.front.resize(h.gpa, cols, rows);
        try h.back.resize(h.gpa, cols, rows);
        try h.terminal.resize(h.gpa, .{ .cols = cols, .rows = rows });
        h.width = cols;
        h.height = rows;
        h.clear_next = true;
    }

    fn render_and_audit(h: *Harness, seed: u64, step: u32, state: AppStateKind) !void {
        _ = h.frame_arena.reset(.retain_capacity);
        const arena = h.frame_arena.allocator();

        h.now_s += 1;
        h.awake_ms += 50;

        try h.screen.draw(
            arena,
            &h.sink_tty,
            &h.app,
            &h.front,
            &h.back,
            h.clear_next,
            h.method,
            h.depth,
            h.now_s,
            h.awake_ms,
        );
        h.clear_next = false;

        const file_len = try h.sink_file.length(testing.io);
        if (file_len > h.read_pos) {
            const delta: usize = @intCast(file_len - h.read_pos);
            const chunk = try arena.alloc(u8, delta);
            const read_n = try h.sink_file.readPositionalAll(testing.io, chunk, h.read_pos);
            h.read_pos += read_n;
            feed_vt(&h.terminal, chunk[0..read_n]);
        }

        const ctx: AuditContext = .{
            .seed = seed,
            .step = step,
            .width = h.width,
            .height = h.height,
            .overlay = h.active_overlay(),
            .state = state,
        };
        try audit_grid(arena, &h.front, &h.terminal, ctx);
    }

    fn load_standard_chat(h: *Harness) !void {
        const arena = h.fixture_arena.allocator();
        try h.app.timeline.load(arena, .{
            .snapshot_seq = 6,
            .session = .{
                .id = "sess_qa_01",
                .title = "QA Session",
                .status = .idle,
                .last_seq = 6,
            },
            .items = &.{
                .{
                    .id = "u1",
                    .kind = .user_message,
                    .status = .completed,
                    .data = try parse_json(arena, "{\"text\":\"USER_CARD_ONE: check layout\"}"),
                },
                .{
                    .id = "a1",
                    .kind = .agent_message,
                    .status = .completed,
                    .data = try parse_json(
                        arena,
                        "{\"text\":\"AGENT_REPLY_ONE: **bold** and `code` with 日本語 🚀\"}",
                    ),
                },
                .{
                    .id = "t1",
                    .kind = .tool_call,
                    .status = .completed,
                    .data = try parse_json(
                        arena,
                        "{\"tool\":\"bash\",\"args\":{\"command\":\"echo TOOL_CARD_ONE\"}," ++
                            "\"output\":\"TOOL_CARD_ONE\\n\",\"duration_ms\":42}",
                    ),
                },
                .{
                    .id = "u2",
                    .kind = .user_message,
                    .status = .completed,
                    .data = try parse_json(arena, "{\"text\":\"USER_CARD_TWO: second turn\"}"),
                },
                .{
                    .id = "a2",
                    .kind = .agent_message,
                    .status = .completed,
                    .data = try parse_json(
                        arena,
                        "{\"text\":\"AGENT_REPLY_TWO: second response line\"}",
                    ),
                },
                .{
                    .id = "n1",
                    .kind = .notice,
                    .status = .completed,
                    .data = try parse_json(arena, "{\"text\":\"NOTICE_CARD_ONE: done\"}"),
                },
            },
        });
        h.seq = 10;
    }

    fn load_table_chat(h: *Harness, markdown_body: []const u8) !void {
        const arena = h.fixture_arena.allocator();
        var obj: std.json.ObjectMap = .empty;
        try obj.put(arena, "text", .{ .string = markdown_body });
        try h.app.timeline.load(arena, .{
            .snapshot_seq = 2,
            .session = .{
                .id = "sess_qa_tbl",
                .title = "Table QA",
                .status = .idle,
                .last_seq = 2,
            },
            .items = &.{
                .{
                    .id = "u_tbl",
                    .kind = .user_message,
                    .status = .completed,
                    .data = try parse_json(arena, "{\"text\":\"Render the benchmark table\"}"),
                },
                .{
                    .id = "a_tbl",
                    .kind = .agent_message,
                    .status = .completed,
                    .data = .{ .object = obj },
                },
            },
        });
    }
    fn push_approval_request(h: *Harness, kind: wire.RequestKind) !void {
        h.clear_requests();
        var req_arena: std.heap.ArenaAllocator = .init(h.gpa);
        errdefer req_arena.deinit();
        const a = req_arena.allocator();

        const options: []const []const u8 = if (kind == .select)
            try a.dupe([]const u8, &.{ "Option Alpha", "Option Beta", "Option Gamma" })
        else
            &.{};
        const id = try a.dupe(u8, "req_qa_01");
        const title = try a.dupe(u8, "Run verification command");
        const reason = try a.dupe(u8, "Needs permission to execute shell command in workspace");
        const message = try a.dupe(u8, "zig build test_tui");

        h.app.requests[0] = .{
            .arena = req_arena,
            .id = id,
            .kind = kind,
            .title = title,
            .reason = reason,
            .message = message,
            .options = options,
            .default_text = "",
            .decisions = .initMany(&.{ .once, .session, .project, .deny, .cancel }),
        };
        h.app.request_count = 1;
        h.app.request_choice = 0;
        h.app.request_editor.discard();
    }

    fn clear_requests(h: *Harness) void {
        for (0..h.app.request_count) |i| {
            h.app.requests[i].arena.deinit();
        }
        h.app.request_count = 0;
        h.app.request_choice = 0;
        h.app.request_editor.discard();
    }

    fn open_overlay(h: *Harness, kind: OverlayKind) !void {
        h.app.close_overlays();
        switch (kind) {
            .none => {},
            .help => h.app.help_overlay.show(),
            .model_picker => try h.app.model_picker.open_with(
                h.gpa,
                h.app.models,
                h.app.status.model(),
            ),
            .resume_picker => {
                h.app.resume_picker.reset_open();
                _ = try h.app.resume_picker.append_page(.{
                    .sessions = &SYNTHETIC_SESSIONS,
                    .next = null,
                });
            },
            .fork_picker => try h.app.fork_picker.open_from_timeline(&h.app.timeline),
            .subagents => {
                h.app.subagents.replace(&SYNTHETIC_SUBAGENTS);
                h.app.subagents.show();
            },
            .settings => {
                h.app.settings_overlay.clear_settings();
                h.app.settings_overlay.show(.general);
            },
            .access => {
                h.app.settings_overlay.clear_settings();
                h.app.settings_overlay.show(.policy);
            },
            .usage => h.app.status.usage.shown = true,
        }
    }

    fn send_key(h: *Harness, key: event.Key, utf8_text: []const u8) !void {
        _ = h.frame_arena.reset(.retain_capacity);
        const arena = h.frame_arena.allocator();
        var events: event.EventList = .{};
        defer events.deinit(h.gpa);

        var k = key;
        if (utf8_text.len > 0) {
            k.text = try events.append_text(h.gpa, utf8_text);
        }
        _ = h.app.input(&h.client, arena, .{ .key = k }, &events, .last) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    fn send_paste(h: *Harness, pasted: []const u8) !void {
        _ = h.frame_arena.reset(.retain_capacity);
        const arena = h.frame_arena.allocator();
        var events: event.EventList = .{};
        defer events.deinit(h.gpa);

        const span = try events.append_text(h.gpa, pasted);
        _ = h.app.input(
            &h.client,
            arena,
            .{ .paste = .{ .text = span } },
            &events,
            .last,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    fn send_motion(h: *Harness, x: f32, y: f32) !void {
        _ = h.frame_arena.reset(.retain_capacity);
        const arena = h.frame_arena.allocator();
        var events: event.EventList = .{};
        defer events.deinit(h.gpa);
        _ = h.app.input(
            &h.client,
            arena,
            .{ .motion = .{ .position = .{ .x = x, .y = y } } },
            &events,
            .last,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    fn send_mouse(
        h: *Harness,
        button: event.MouseButton,
        action: event.ButtonAction,
        x: f32,
        y: f32,
    ) !void {
        _ = h.frame_arena.reset(.retain_capacity);
        const arena = h.frame_arena.allocator();
        var events: event.EventList = .{};
        defer events.deinit(h.gpa);
        _ = h.app.input(&h.client, arena, .{ .mouse = .{
            .button = button,
            .action = action,
            .position = .{ .x = x, .y = y },
        } }, &events, .last) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    fn send_click(h: *Harness, col: u16, row: u16) !void {
        const fx: f32 = @floatFromInt(col);
        const fy: f32 = @floatFromInt(row);
        try h.send_mouse(.left, .press, fx, fy);
        try h.send_mouse(.left, .release, fx, fy);
    }

    fn send_wheel(h: *Harness, x: f32, y: f32, dy: f32) !void {
        _ = h.frame_arena.reset(.retain_capacity);
        const arena = h.frame_arena.allocator();
        var events: event.EventList = .{};
        defer events.deinit(h.gpa);
        _ = h.app.input(&h.client, arena, .{ .wheel = .{
            .position = .{ .x = x, .y = y },
            .delta = .{ .x = 0, .y = dy },
        } }, &events, .last) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    fn append_stream_chunk(h: *Harness, item_id: []const u8, offset: i64, chunk: []const u8) !void {
        const arena = h.fixture_arena.allocator();
        const d_json = try std.json.Stringify.valueAlloc(arena, wire.ItemDeltaData{
            .item = item_id,
            .field = "text",
            .offset = offset,
            .text = chunk,
        }, .{});
        const d_val = try std.json.parseFromSliceLeaky(wire.Value, arena, d_json, .{});
        h.seq += 1;
        _ = try h.app.timeline.apply(arena, .{
            .session = "sess_qa_01",
            .seq = h.seq,
            .type = .@"item.delta",
            .data = d_val,
        });
    }

    fn start_stream_item(h: *Harness, item_id: []const u8) !void {
        const arena = h.fixture_arena.allocator();
        var obj: std.json.ObjectMap = .empty;
        try obj.put(arena, "text", .{ .string = "" });
        const start_json = try std.json.Stringify.valueAlloc(arena, wire.Item{
            .id = item_id,
            .kind = .agent_message,
            .status = .running,
            .data = .{ .object = obj },
        }, .{});
        const start_val = try std.json.parseFromSliceLeaky(wire.Value, arena, start_json, .{});
        h.seq += 1;
        _ = try h.app.timeline.apply(arena, .{
            .session = "sess_qa_01",
            .seq = h.seq,
            .type = .@"item.started",
            .data = start_val,
        });
    }

    fn snapshot_vt_grid(h: *const Harness, allocator: Allocator) ![]CellSnapshot {
        const total = @as(usize, h.width) * h.height;
        const out = try allocator.alloc(CellSnapshot, total);
        const pages = &h.terminal.screens.active.pages;
        for (0..h.height) |row_idx| {
            const y: u16 = @intCast(row_idx);
            for (0..h.width) |col_idx| {
                const x: u16 = @intCast(col_idx);
                const got = pages.getCell(.{ .active = .{ .x = x, .y = y } }).?;
                var snap: CellSnapshot = .{
                    .wide = got.cell.wide,
                    .cp_count = 0,
                    .cps = @splat(0),
                };
                if (got.cell.wide == .narrow or got.cell.wide == .wide) {
                    var cp0 = got.cell.content.codepoint.data;
                    if (cp0 == 0 and !got.cell.hasGrapheme()) cp0 = ' ';
                    snap.cps[0] = cp0;
                    snap.cp_count = 1;
                    if (got.cell.hasGrapheme()) {
                        const rest = got.node.page().lookupGrapheme(got.cell).?;
                        const keep = @min(rest.len, cells.GRAPHEME_CODEPOINTS_MAX - 1);
                        @memcpy(snap.cps[1..][0..keep], rest[0..keep]);
                        snap.cp_count = @intCast(1 + keep);
                    }
                }
                out[row_idx * h.width + col_idx] = snap;
            }
        }
        return out;
    }
};

fn set_session(app: *App, id: []const u8, title: []const u8) void {
    @memcpy(app.session_bytes[0..id.len], id);
    app.session_len = @intCast(id.len);
    @memcpy(app.title_bytes[0..title.len], title);
    app.title_len = @intCast(title.len);
}

fn parse_json(arena: Allocator, text: []const u8) !wire.Value {
    return std.json.parseFromSliceLeaky(wire.Value, arena, text, .{});
}

fn feed_vt(terminal: *vt.Terminal, bytes: []const u8) void {
    var stream = terminal.vtStream();
    defer stream.deinit();
    var parts = std.mem.splitScalar(u8, bytes, 0x18);
    while (parts.next()) |part| stream.nextSlice(part);
}

fn is_control_cp(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

fn is_valid_scalar(cp: u21) bool {
    return cp <= 0x10ffff and (cp < 0xd800 or cp > 0xdfff);
}

fn vt_row_string(allocator: Allocator, terminal: *const vt.Terminal, y: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const pages = &terminal.screens.active.pages;
    var utf8_buf: [4]u8 = undefined;
    for (0..terminal.cols) |col_idx| {
        const x: u16 = @intCast(col_idx);
        const got = pages.getCell(.{ .active = .{ .x = x, .y = y } }) orelse continue;
        if (got.cell.wide == .spacer_tail or got.cell.wide == .spacer_head) continue;
        if (got.cell.content_tag != .codepoint and got.cell.content_tag != .codepoint_grapheme) {
            try out.append(allocator, '?');
            continue;
        }
        const cp0 = got.cell.content.codepoint.data;
        if (cp0 == 0 and !got.cell.hasGrapheme()) {
            try out.append(allocator, ' ');
            continue;
        }
        const n0 = std.unicode.utf8Encode(cp0, &utf8_buf) catch {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            continue;
        };
        try out.appendSlice(allocator, utf8_buf[0..n0]);
        if (got.cell.hasGrapheme()) {
            if (got.node.page().lookupGrapheme(got.cell)) |rest| {
                for (rest) |ecp| {
                    const n = std.unicode.utf8Encode(ecp, &utf8_buf) catch continue;
                    try out.appendSlice(allocator, utf8_buf[0..n]);
                }
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

fn fail_audit(
    arena: Allocator,
    terminal: *const vt.Terminal,
    ctx: AuditContext,
    x: u16,
    y: u16,
    reason: []const u8,
) error{AuditFailed} {
    const row_text = if (y < terminal.rows)
        vt_row_string(arena, terminal, y) catch "<row-read-failed>"
    else
        "<row-out-of-bounds>";
    std.debug.print(
        "\n[qa_fuzz AUDIT FAILURE]\n" ++
            "  seed=0x{x} step={d} viewport={d}x{d} overlay={s} state={s}\n" ++
            "  reason: {s} (x={d}, y={d})\n" ++
            "  row[{d}]: \"{s}\"\n",
        .{
            ctx.seed,
            ctx.step,
            ctx.width,
            ctx.height,
            ctx.overlay.label(),
            ctx.state.label(),
            reason,
            x,
            y,
            y,
            row_text,
        },
    );
    return error.AuditFailed;
}

/// Inspects both the rendered `cells.Buffer` and the parsed `vt.Terminal` cell grid.
/// Enforces viewport bounds, visible cursor bounds, valid UTF-8, absence of leaked C0/C1
/// control bytes, and strict wide-char head/tail cell pairing.
fn audit_grid(
    arena: Allocator,
    front: *const cells.Buffer,
    terminal: *const vt.Terminal,
    ctx: AuditContext,
) error{AuditFailed}!void {
    if (front.cols != ctx.width or front.rows != ctx.height) {
        return fail_audit(arena, terminal, ctx, 0, 0, "cells.Buffer dimensions mismatch viewport");
    }
    if (terminal.cols != ctx.width or terminal.rows != ctx.height) {
        return fail_audit(arena, terminal, ctx, 0, 0, "vt.Terminal dimensions mismatch viewport");
    }

    if (terminal.modes.get(.cursor_visible)) {
        const cursor = terminal.screens.active.cursor;
        if (cursor.x >= ctx.width or cursor.y >= ctx.height) {
            return fail_audit(
                arena,
                terminal,
                ctx,
                cursor.x,
                cursor.y,
                "visible cursor is out of viewport bounds",
            );
        }
    }

    // 1. Audit cells.Buffer (`front`) invariants.
    var scratch: [4]u8 = undefined;
    for (0..ctx.height) |row_idx| {
        const y: u16 = @intCast(row_idx);
        for (0..ctx.width) |col_idx| {
            const x: u16 = @intCast(col_idx);
            const cell = front.cell(x, y);
            switch (cell.width) {
                0 => {
                    if (cell.text != .tail) {
                        return fail_audit(arena, terminal, ctx, x, y, "width-0 cell without .tail");
                    }
                    if (x == 0 or front.cell(x - 1, y).width != 2) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "orphaned wide-char tail in cells.Buffer",
                        );
                    }
                },
                1 => {
                    if (cell.text == .tail) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "width-1 cell has .tail text",
                        );
                    }
                },
                2 => {
                    if (cell.text == .tail) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "width-2 cell has .tail text",
                        );
                    }
                    if (x + 1 >= ctx.width) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "width-2 head at right viewport edge in cells.Buffer",
                        );
                    }
                    const next = front.cell(x + 1, y);
                    if (next.width != 0 or next.text != .tail) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "orphaned wide-char head in cells.Buffer",
                        );
                    }
                },
                else => {
                    return fail_audit(arena, terminal, ctx, x, y, "invalid cell width (>2)");
                },
            }

            if (cell.width != 0) {
                const bytes = front.text_bytes(cell.text, &scratch);
                if (!std.unicode.utf8ValidateSlice(bytes)) {
                    return fail_audit(
                        arena,
                        terminal,
                        ctx,
                        x,
                        y,
                        "invalid UTF-8 bytes in cells.Buffer",
                    );
                }
                var view = std.unicode.Utf8View.initUnchecked(bytes);
                var it = view.iterator();
                while (it.nextCodepoint()) |cp| {
                    if (!is_valid_scalar(cp) or is_control_cp(cp)) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "leaked control byte or invalid scalar in cells.Buffer",
                        );
                    }
                }
            }
        }
    }

    // 2. Audit vt.Terminal grid invariants.
    const pages = &terminal.screens.active.pages;
    for (0..ctx.height) |row_idx| {
        const y: u16 = @intCast(row_idx);
        for (0..ctx.width) |col_idx| {
            const x: u16 = @intCast(col_idx);
            const got = pages.getCell(.{ .active = .{ .x = x, .y = y } }) orelse {
                return fail_audit(arena, terminal, ctx, x, y, "missing cell in vt.Terminal");
            };
            switch (got.cell.wide) {
                .narrow => {},
                .wide => {
                    if (x + 1 >= ctx.width) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "wide head at right edge in vt.Terminal",
                        );
                    }
                    const next = pages.getCell(.{ .active = .{ .x = x + 1, .y = y } }) orelse {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x + 1,
                            y,
                            "missing spacer_tail cell in vt.Terminal",
                        );
                    };
                    if (next.cell.wide != .spacer_tail) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "orphaned wide head without spacer_tail in vt.Terminal",
                        );
                    }
                },
                .spacer_tail => {
                    if (x == 0) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "orphaned spacer_tail at column 0 in vt.Terminal",
                        );
                    }
                    const prev = pages.getCell(.{ .active = .{ .x = x - 1, .y = y } }) orelse {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x - 1,
                            y,
                            "missing wide head before spacer_tail in vt.Terminal",
                        );
                    };
                    if (prev.cell.wide != .wide) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "orphaned spacer_tail without preceding wide head in vt.Terminal",
                        );
                    }
                    continue;
                },
                .spacer_head => {
                    if (x + 1 != ctx.width) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "unexpected spacer_head away from right edge in vt.Terminal",
                        );
                    }
                    continue;
                },
            }

            if (got.cell.content_tag != .codepoint and
                got.cell.content_tag != .codepoint_grapheme)
            {
                return fail_audit(
                    arena,
                    terminal,
                    ctx,
                    x,
                    y,
                    "unexpected cell content_tag in vt.Terminal",
                );
            }
            const cp0 = got.cell.content.codepoint.data;
            if (cp0 != 0 and (!is_valid_scalar(cp0) or is_control_cp(cp0))) {
                return fail_audit(
                    arena,
                    terminal,
                    ctx,
                    x,
                    y,
                    "leaked control byte or invalid scalar in vt.Terminal",
                );
            }
            if (got.cell.hasGrapheme()) {
                const rest = got.node.page().lookupGrapheme(got.cell) orelse {
                    return fail_audit(
                        arena,
                        terminal,
                        ctx,
                        x,
                        y,
                        "dangling grapheme reference in vt.Terminal",
                    );
                };
                for (rest) |ecp| {
                    if (!is_valid_scalar(ecp) or is_control_cp(ecp)) {
                        return fail_audit(
                            arena,
                            terminal,
                            ctx,
                            x,
                            y,
                            "leaked control byte in grapheme cluster in vt.Terminal",
                        );
                    }
                }
            }
        }
    }
}

fn find_row_containing(
    arena: Allocator,
    terminal: *const vt.Terminal,
    needle: []const u8,
) !?u16 {
    for (0..terminal.rows) |row_idx| {
        const y: u16 = @intCast(row_idx);
        const row = try vt_row_string(arena, terminal, y);
        if (std.mem.find(u8, row, needle) != null) return y;
    }
    return null;
}

fn is_row_blank(arena: Allocator, terminal: *const vt.Terminal, y: u16) !bool {
    const row = try vt_row_string(arena, terminal, y);
    return std.mem.trim(u8, row, " ").len == 0;
}

fn is_box_vertical_cp(cp: u21) bool {
    return switch (cp) {
        '┌', '┬', '┐', '├', '┼', '┤', '└', '┴', '┘', '│' => true,
        else => false,
    };
}

fn collect_box_columns(terminal: *const vt.Terminal, y: u16, out: []u16) usize {
    const pages = &terminal.screens.active.pages;
    var count: usize = 0;
    for (0..terminal.cols) |col_idx| {
        const x: u16 = @intCast(col_idx);
        const got = pages.getCell(.{ .active = .{ .x = x, .y = y } }) orelse continue;
        if (got.cell.wide == .spacer_tail or got.cell.wide == .spacer_head) continue;
        if (got.cell.content_tag != .codepoint and got.cell.content_tag != .codepoint_grapheme) {
            continue;
        }
        if (is_box_vertical_cp(got.cell.content.codepoint.data)) {
            if (count < out.len) out[count] = x;
            count += 1;
        }
    }
    return count;
}

// ============================================================================
// Tests
// ============================================================================

test "qa_fuzz: extreme and standard viewports across idle, streaming, approval, and subagents" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 80, 24);
    defer h.deinit();
    try h.load_standard_chat();

    var step: u32 = 0;
    for (MATRIX_VIEWPORTS) |vp| {
        try h.resize(vp.cols, vp.rows);

        // 1. Idle state
        h.app.close_overlays();
        h.clear_requests();
        h.app.busy = false;
        h.app.turn_started_ms = null;
        try h.render_and_audit(1, step, .idle);
        step += 1;

        // 2. Streaming state with live timer and incremental frame (clear=false)
        h.app.busy = true;
        h.app.turn_started_ms = h.awake_ms - 1200;
        try h.render_and_audit(1, step, .streaming);
        step += 1;

        // 3. Pending approval card
        try h.push_approval_request(.command);
        try h.render_and_audit(1, step, .approval);
        step += 1;
        h.clear_requests();

        // 4. Subagents drawer open
        try h.open_overlay(.subagents);
        try h.render_and_audit(1, step, .subagents);
        step += 1;
        h.app.close_overlays();
    }
}

test "qa_fuzz: no fused cards in normal chat >= 80x24" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 80, 24);
    defer h.deinit();
    try h.load_standard_chat();

    const viewports = [_]Viewport{
        .{ .cols = 80, .rows = 24 },
        .{ .cols = 100, .rows = 30 },
        .{ .cols = 120, .rows = 40 },
    };

    const card_markers = [_][]const u8{
        "USER_CARD_ONE",
        "AGENT_REPLY_ONE",
        "TOOL_CARD_ONE",
        "USER_CARD_TWO",
        "AGENT_REPLY_TWO",
        "NOTICE_CARD_ONE",
    };

    for (viewports, 0..) |vp, vp_idx| {
        try h.resize(vp.cols, vp.rows);
        try h.render_and_audit(2, @intCast(vp_idx), .idle);
        const arena = h.frame_arena.allocator();

        var found_rows: [card_markers.len]?u16 = @splat(null);
        for (card_markers, 0..) |marker, idx| {
            found_rows[idx] = try find_row_containing(arena, &h.terminal, marker);
        }

        // At 100x30 and 120x40 all 6 cards fit; at 80x24 the tail cards fit.
        // Every pair of visible consecutive top-level cards must have >=1 blank row between them.
        var pairs_checked: usize = 0;
        for (0..card_markers.len - 1) |i| {
            const r_top = found_rows[i] orelse continue;
            const r_bot = found_rows[i + 1] orelse continue;
            if (r_bot <= r_top + 1) {
                return fail_audit(
                    arena,
                    &h.terminal,
                    .{
                        .seed = 2,
                        .step = @intCast(vp_idx),
                        .width = vp.cols,
                        .height = vp.rows,
                        .overlay = .none,
                        .state = .idle,
                    },
                    0,
                    r_bot,
                    "consecutive top-level cards are fused without a blank separator row",
                );
            }
            var has_blank = false;
            var row: u16 = r_top + 1;
            while (row < r_bot) : (row += 1) {
                if (try is_row_blank(arena, &h.terminal, row)) {
                    has_blank = true;
                    break;
                }
            }
            if (!has_blank) {
                return fail_audit(
                    arena,
                    &h.terminal,
                    .{
                        .seed = 2,
                        .step = @intCast(vp_idx),
                        .width = vp.cols,
                        .height = vp.rows,
                        .overlay = .none,
                        .state = .idle,
                    },
                    0,
                    r_bot,
                    "no blank rhythm separator row between consecutive top-level cards",
                );
            }
            pairs_checked += 1;
        }
        try testing.expect(pairs_checked >= 2);
    }
}

test "qa_fuzz: approval chips and footer non-clipping at 50x20, 80x24, 120x40" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 50, 20);
    defer h.deinit();
    try h.load_standard_chat();
    try h.push_approval_request(.command);

    const viewports = [_]Viewport{
        .{ .cols = 50, .rows = 20 },
        .{ .cols = 80, .rows = 24 },
        .{ .cols = 120, .rows = 40 },
    };

    const required_chips = [_][]const u8{
        "[y] Allow once",
        "[s] Allow session",
        "[p] Allow project",
        "[n] Deny",
        "[Esc] Cancel",
    };

    for (viewports, 0..) |vp, idx| {
        try h.resize(vp.cols, vp.rows);
        try h.render_and_audit(3, @intCast(idx), .approval);
        const arena = h.frame_arena.allocator();

        for (required_chips) |chip| {
            const maybe_row = try find_row_containing(arena, &h.terminal, chip);
            if (maybe_row == null) {
                return fail_audit(
                    arena,
                    &h.terminal,
                    .{
                        .seed = 3,
                        .step = @intCast(idx),
                        .width = vp.cols,
                        .height = vp.rows,
                        .overlay = .none,
                        .state = .approval,
                    },
                    0,
                    vp.rows -| 1,
                    "approval chip missing or clipped at right edge",
                );
            }
        }

        // Verify footer rows are populated inside viewport bounds.
        const footer_row = try vt_row_string(arena, &h.terminal, vp.rows - 1);
        const footer_prev = try vt_row_string(arena, &h.terminal, vp.rows - 2);
        const has_footer = std.mem.trim(u8, footer_row, " ").len > 0 or
            std.mem.trim(u8, footer_prev, " ").len > 0;
        try testing.expect(has_footer);
    }
}

test "qa_fuzz: markdown table border alignment at 44x20, 80x24, 120x40" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 120, 40);
    defer h.deinit();

    const table_md =
        \\Benchmark summary:
        \\
        \\| Component | Region | Status | Metric | Notes |
        \\| :--- | :---: | :---: | ---: | :--- |
        \\| **Parser** | 東京テスト | 🚀 OK | `12ms` | fast path |
        \\| **Renderer** | 日本語UI | 🔥 Hot | `4.2ms` | **aligned** `grid` |
        \\| RaggedShort | Berlin |
        \\| RaggedExtra | Seoul | OK | `9ms` | keep | dropped |
    ;
    try h.load_table_chat(table_md);

    // 80x24 and 120x40 must render an aligned box-drawing grid where every box-drawing row
    // has identical vertical border column x-positions.
    const grid_viewports = [_]Viewport{
        .{ .cols = 80, .rows = 24 },
        .{ .cols = 120, .rows = 40 },
    };
    for (grid_viewports, 0..) |vp, vp_idx| {
        try h.resize(vp.cols, vp.rows);
        try h.render_and_audit(4, @intCast(vp_idx), .idle);
        const arena = h.frame_arena.allocator();

        var expected_cols: [16]u16 = undefined;
        var expected_len: usize = 0;
        var box_rows: usize = 0;

        for (0..vp.rows) |row_idx| {
            const y: u16 = @intCast(row_idx);
            var cols: [16]u16 = undefined;
            const n = collect_box_columns(&h.terminal, y, &cols);
            if (n < 2) continue;
            box_rows += 1;
            if (expected_len == 0) {
                expected_len = @min(n, expected_cols.len);
                @memcpy(expected_cols[0..expected_len], cols[0..expected_len]);
            } else {
                const same_len = n == expected_len;
                const same_pos = same_len and
                    std.mem.eql(u16, expected_cols[0..expected_len], cols[0..expected_len]);
                if (!same_pos) {
                    return fail_audit(
                        arena,
                        &h.terminal,
                        .{
                            .seed = 4,
                            .step = @intCast(vp_idx),
                            .width = vp.cols,
                            .height = vp.rows,
                            .overlay = .none,
                            .state = .idle,
                        },
                        0,
                        y,
                        "markdown table vertical box-drawing borders are misaligned",
                    );
                }
            }
        }
        // Top rule, header, mid rule, body rows, bottom rule => at least 5 box rows.
        try testing.expect(box_rows >= 5);
        try testing.expect(expected_len >= 6); // 5 columns => 6 vertical borders
    }

    // 44x20: 5-column table triggers stacked card fallback cleanly without broken box borders.
    try h.resize(44, 20);
    try h.render_and_audit(4, 2, .idle);
    const arena = h.frame_arena.allocator();
    // Stacked fallback emits no misaligned multi-column box borders, and preserves cell content.
    var narrow_cols: [16]u16 = undefined;
    var narrow_expected: usize = 0;
    for (0..20) |row_idx| {
        const y: u16 = @intCast(row_idx);
        var cols: [16]u16 = undefined;
        const n = collect_box_columns(&h.terminal, y, &cols);
        if (n < 2) continue;
        if (narrow_expected == 0) {
            narrow_expected = @min(n, narrow_cols.len);
            @memcpy(narrow_cols[0..narrow_expected], cols[0..narrow_expected]);
        } else {
            if (n != narrow_expected or
                !std.mem.eql(u16, narrow_cols[0..narrow_expected], cols[0..narrow_expected]))
            {
                return fail_audit(
                    arena,
                    &h.terminal,
                    .{
                        .seed = 4,
                        .step = 2,
                        .width = 44,
                        .height = 20,
                        .overlay = .none,
                        .state = .idle,
                    },
                    0,
                    y,
                    "narrow 44x20 table has misaligned box borders",
                );
            }
        }
    }
    const found_stacked_content =
        (try find_row_containing(arena, &h.terminal, "RaggedExtra")) != null or
        (try find_row_containing(arena, &h.terminal, "Renderer")) != null or
        (try find_row_containing(arena, &h.terminal, "Seoul")) != null;
    try testing.expect(found_stacked_content);
}

test "qa_fuzz: overlay isolation and clean Esc teardown for all 7 overlays" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 100, 30);
    defer h.deinit();
    try h.load_standard_chat();
    h.app.subagents.replace(&SYNTHETIC_SUBAGENTS);

    const viewports = [_]Viewport{
        .{ .cols = 80, .rows = 24 },
        .{ .cols = 100, .rows = 30 },
    };
    const esc_key: event.Key = .{ .code = .escape };

    for (viewports, 0..) |vp, vp_idx| {
        try h.resize(vp.cols, vp.rows);
        // Render baseline chat twice so incremental state and scrollback are settled.
        try h.render_and_audit(5, @intCast(vp_idx * 100), .idle);
        try h.render_and_audit(5, @intCast(vp_idx * 100 + 1), .idle);

        const baseline = try h.snapshot_vt_grid(gpa);
        defer gpa.free(baseline);

        for (TESTABLE_OVERLAYS, 0..) |overlay, idx| {
            const step_base: u32 = @intCast(vp_idx * 100 + 10 + idx * 3);
            try h.open_overlay(overlay);
            try testing.expect(h.app.has_open_overlay());
            try h.render_and_audit(5, step_base, .idle);

            // Verify the overlay visibly changed the screen from baseline.
            const opened = try h.snapshot_vt_grid(gpa);
            defer gpa.free(opened);
            var diffs: usize = 0;
            for (baseline, opened) |b, o| {
                if (!b.eql(o)) diffs += 1;
            }
            try testing.expect(diffs > 0);

            // Send Esc through App.input and confirm overlay closed cleanly.
            try h.send_key(esc_key, "");
            try testing.expect(!h.app.has_open_overlay());

            // Re-render chat and assert cell-exact restoration (zero stale artifacts).
            try h.render_and_audit(5, step_base + 1, .idle);
            const restored = try h.snapshot_vt_grid(gpa);
            defer gpa.free(restored);

            const arena = h.frame_arena.allocator();
            for (0..h.height) |row_idx| {
                for (0..h.width) |col_idx| {
                    const pos = row_idx * h.width + col_idx;
                    if (!baseline[pos].eql(restored[pos])) {
                        return fail_audit(
                            arena,
                            &h.terminal,
                            .{
                                .seed = 5,
                                .step = step_base + 1,
                                .width = h.width,
                                .height = h.height,
                                .overlay = overlay,
                                .state = .idle,
                            },
                            @intCast(col_idx),
                            @intCast(row_idx),
                            "stale overlay artifact remained after Esc teardown",
                        );
                    }
                }
            }
        }
    }
}

const FuzzAction = enum(u8) {
    type_ascii,
    type_utf8_cjk_emoji,
    backspace,
    paste_block,
    scroll_nav,
    toggle_ctrl_o,
    tab_key,
    escape_key,
    ctrl_c_key,
    open_random_overlay,
    resize_viewport,
    mutate_state,
    mouse_move_hover,
    mouse_click,
    mouse_wheel,
};

const FUZZ_ASCII_SAMPLES = [_][]const u8{
    "a", "Z", "0", "/", "?", " ", "-", "_", "@", "x",
};

const FUZZ_UTF8_SAMPLES = [_][]const u8{
    "é",
    "ñ",
    "日",
    "本",
    "語",
    "🚀",
    "🔥",
    "🧪",
    "漢",
    "Ω",
};

const FUZZ_PASTE_SAMPLES = [_][]const u8{
    "multi\nline\npaste\twith\ttabs",
    "東京テスト 🚀 inline `code` and **bold**",
    "line1\r\nline2\x00\x07\x1b[31mraw_ctrl\nend",
    "a very long single pasted line that exceeds narrow viewports and forces prompt wrapping",
};

const FUZZ_STREAM_CHUNKS = [_][]const u8{
    "Streaming chunk with **markdown** and `inline`. ",
    "Wide chars: 東京テスト 🚀🔥\n",
    "| A | B |\n|---|---|\n| 1 | 日本 |\n",
    "Trailing prose line.\n",
};

test "qa_fuzz: deterministic seeded key, paste, scroll, overlay, and resize fuzzing" {
    const gpa = testing.allocator;

    for (FUZZ_SEEDS) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();

        var h = try Harness.init(gpa, 80, 24);
        defer h.deinit();
        try h.load_standard_chat();
        try h.render_and_audit(seed, 0, .fuzz);

        var stream_offset: i64 = 0;
        var stream_started = false;

        for (1..FUZZ_STEPS_PER_SEED + 1) |step_usize| {
            const step: u32 = @intCast(step_usize);
            const action: FuzzAction = rng.enumValue(FuzzAction);

            switch (action) {
                .type_ascii => {
                    const s = FUZZ_ASCII_SAMPLES[rng.uintLessThan(usize, FUZZ_ASCII_SAMPLES.len)];
                    try h.send_key(.{ .code = .codepoint, .codepoint = s[0] }, s);
                },
                .type_utf8_cjk_emoji => {
                    const s = FUZZ_UTF8_SAMPLES[rng.uintLessThan(usize, FUZZ_UTF8_SAMPLES.len)];
                    const cp = std.unicode.utf8Decode(s) catch 'x';
                    try h.send_key(.{ .code = .codepoint, .codepoint = cp }, s);
                },
                .backspace => {
                    try h.send_key(.{ .code = .backspace }, "");
                },
                .paste_block => {
                    const p = FUZZ_PASTE_SAMPLES[rng.uintLessThan(usize, FUZZ_PASTE_SAMPLES.len)];
                    try h.send_paste(p);
                },
                .scroll_nav => {
                    const nav_keys = [_]event.KeyCode{
                        .page_up,
                        .page_down,
                        .home,
                        .end,
                        .up,
                        .down,
                        .left,
                        .right,
                    };
                    const code = nav_keys[rng.uintLessThan(usize, nav_keys.len)];
                    try h.send_key(.{ .code = code }, "");
                },
                .toggle_ctrl_o => {
                    try h.send_key(.{
                        .code = .codepoint,
                        .codepoint = 'o',
                        .mods = .{ .ctrl = true },
                    }, "");
                },
                .tab_key => {
                    try h.send_key(.{
                        .code = .tab,
                        .mods = .{ .shift = rng.boolean() },
                    }, "");
                },
                .escape_key => {
                    try h.send_key(.{ .code = .escape }, "");
                },
                .ctrl_c_key => {
                    try h.send_key(.{
                        .code = .codepoint,
                        .codepoint = 'c',
                        .mods = .{ .ctrl = true },
                    }, "");
                },
                .open_random_overlay => {
                    const ov = TESTABLE_OVERLAYS[rng.uintLessThan(usize, TESTABLE_OVERLAYS.len)];
                    try h.open_overlay(ov);
                    if (ov == .subagents and rng.boolean()) {
                        const a = h.fixture_arena.allocator();
                        try h.app.subagents.show_transcript(a, 0, .{
                            .items = &.{.{
                                .id = "sub_m1",
                                .kind = .agent_message,
                                .status = .completed,
                                .data = try parse_json(
                                    a,
                                    "{\"text\":\"Subagent transcript 日本語 🚀\"}",
                                ),
                            }},
                            .next = null,
                        });
                    }
                },
                .resize_viewport => {
                    const extreme = rng.uintLessThan(u8, 4) == 0;
                    const cols: u16 = if (extreme)
                        rng.intRangeAtMost(u16, 1, 12)
                    else
                        rng.intRangeAtMost(u16, 13, 160);
                    const rows: u16 = if (extreme)
                        rng.intRangeAtMost(u16, 1, 6)
                    else
                        rng.intRangeAtMost(u16, 7, 50);
                    try h.resize(cols, rows);
                },
                .mutate_state => {
                    switch (rng.uintLessThan(u8, 4)) {
                        0 => {
                            // Stream a chunk into an active assistant item.
                            if (!stream_started) {
                                try h.start_stream_item("a_stream");
                                stream_started = true;
                            }
                            const chunk = FUZZ_STREAM_CHUNKS[
                                rng.uintLessThan(usize, FUZZ_STREAM_CHUNKS.len)
                            ];
                            try h.append_stream_chunk("a_stream", stream_offset, chunk);
                            stream_offset += @intCast(chunk.len);
                            h.app.busy = true;
                            h.app.turn_started_ms = h.awake_ms - 500;
                        },
                        1 => {
                            // Toggle idle state.
                            h.app.busy = false;
                            h.app.turn_started_ms = null;
                        },
                        2 => {
                            // Push or clear a synthetic request card.
                            if (h.app.request_count == 0) {
                                const kinds = [_]wire.RequestKind{
                                    .command,
                                    .select,
                                    .confirm,
                                    .input,
                                };
                                try h.push_approval_request(
                                    kinds[rng.uintLessThan(usize, kinds.len)],
                                );
                            } else {
                                h.clear_requests();
                            }
                        },
                        else => {
                            // Update subagent metadata live.
                            h.app.update_subagent(SYNTHETIC_SUBAGENTS[
                                rng.uintLessThan(usize, SYNTHETIC_SUBAGENTS.len)
                            ]);
                        },
                    }
                },
                .mouse_move_hover => {
                    const oob = rng.uintLessThan(u8, 4) == 0;
                    const x: f32 = if (oob)
                        @floatFromInt(rng.intRangeAtMost(u16, 0, 65535))
                    else
                        @floatFromInt(rng.uintLessThan(u16, @max(1, h.width)));
                    const y: f32 = if (oob)
                        @floatFromInt(rng.intRangeAtMost(u16, 0, 65535))
                    else
                        @floatFromInt(rng.uintLessThan(u16, @max(1, h.height)));
                    try h.send_motion(x, y);
                },
                .mouse_click => {
                    const buttons = [_]event.MouseButton{ .left, .right, .middle };
                    const btn = buttons[rng.uintLessThan(usize, buttons.len)];
                    if (h.app.hit_map.len > 0 and rng.boolean()) {
                        const idx = rng.uintLessThan(usize, h.app.hit_map.len);
                        const rect = h.app.hit_map.entries[idx].rect;
                        const fx: f32 = @floatFromInt(rect.x);
                        const fy: f32 = @floatFromInt(rect.y);
                        try h.send_mouse(btn, .press, fx, fy);
                        try h.send_mouse(btn, .release, fx, fy);
                    } else {
                        const x: f32 = @floatFromInt(rng.intRangeAtMost(u16, 0, 65535));
                        const y: f32 = @floatFromInt(rng.intRangeAtMost(u16, 0, 65535));
                        try h.send_mouse(btn, .press, x, y);
                        try h.send_mouse(btn, .release, x, y);
                    }
                },
                .mouse_wheel => {
                    const x: f32 = @floatFromInt(rng.uintLessThan(u16, @max(1, h.width)));
                    const y: f32 = @floatFromInt(rng.uintLessThan(u16, @max(1, h.height)));
                    const dy: f32 = if (rng.boolean()) 1.0 else -1.0;
                    try h.send_wheel(x, y, dy);
                },
            }

            try h.render_and_audit(seed, step, .fuzz);
        }
    }
}

test "qa_fuzz: SettingsOverlay mouse clicks tabs (80x24 & 52x20), rows, wheel, and hover hygiene" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 80, 24);
    defer h.deinit();
    try h.load_standard_chat();
    try h.open_overlay(.settings);

    const viewports = [_]Viewport{
        .{ .cols = 80, .rows = 24 },
        .{ .cols = 52, .rows = 20 },
    };
    const tabs = std.enums.values(popup.SettingsTab);

    for (viewports, 0..) |vp, vp_idx| {
        try h.resize(vp.cols, vp.rows);
        h.app.settings_overlay.show(.general);
        try h.render_and_audit(10, @intCast(vp_idx * 16), .idle);

        for (tabs, 0..) |tab, t_idx| {
            const rect = h.app.hit_map.find_rect(.{ .settings_tab = tab }) orelse
                return error.MissingTabHitRect;
            // Hover tab -> hover state set without shifting layout.
            try h.send_motion(@floatFromInt(rect.x), @floatFromInt(rect.y));
            try testing.expect(h.app.is_hovered(.{ .settings_tab = tab }));
            try h.render_and_audit(10, @intCast(vp_idx * 16 + t_idx * 2 + 1), .idle);
            // Click exact painted tab cell -> switches straight to that tab.
            try h.send_click(rect.x, rect.y);
            try testing.expectEqual(tab, h.app.settings_overlay.tab);
            try h.render_and_audit(10, @intCast(vp_idx * 16 + t_idx * 2 + 2), .idle);
        }
    }

    // Clicking General tab rows toggles Show thinking (row 3) and Tool output (row 4).
    try h.resize(80, 24);
    h.app.settings_overlay.show(.general);
    try h.render_and_audit(11, 0, .idle);

    const think_before = h.app.thinking_shown;
    const think_rect = h.app.hit_map.find_rect(.{ .settings_row = 3 }) orelse
        return error.MissingRowHitRect;
    try h.send_motion(@floatFromInt(think_rect.x + 2), @floatFromInt(think_rect.y));
    try testing.expect(h.app.is_hovered(.{ .settings_row = 3 }));
    try h.render_and_audit(11, 1, .idle);
    try h.send_click(think_rect.x + 2, think_rect.y);
    try testing.expectEqual(!think_before, h.app.thinking_shown);

    const tools_before = h.app.tools_expanded;
    const tools_rect = h.app.hit_map.find_rect(.{ .settings_row = 4 }) orelse
        return error.MissingRowHitRect;
    try h.send_click(tools_rect.x + 2, tools_rect.y);
    try testing.expectEqual(!tools_before, h.app.tools_expanded);

    // Wheel scrolls active SettingsOverlay tab cleanly without leaking to chat underneath.
    try h.resize(52, 12);
    h.app.page_offset = 0;
    try h.render_and_audit(11, 2, .idle);
    const scroll_before = h.app.settings_overlay.current_scroll_ptr().*;
    try h.send_wheel(10, 5, 1.0);
    try h.send_wheel(10, 5, 1.0);
    try h.send_wheel(10, 5, 1.0);
    try h.render_and_audit(11, 3, .idle);
    const scroll_down = h.app.settings_overlay.current_scroll_ptr().*;
    try testing.expect(scroll_down > scroll_before);
    try testing.expectEqual(@as(u32, 0), h.app.page_offset);

    for (0..scroll_down + 1) |_| try h.send_wheel(10, 5, -1.0);
    try h.render_and_audit(11, 4, .idle);
    try testing.expectEqual(@as(u32, 0), h.app.settings_overlay.current_scroll_ptr().*);
    try testing.expectEqual(@as(u32, 0), h.app.page_offset);

    // Moving mouse off-target and out-of-bounds clears hover cleanly (zero sticky hover).
    try h.send_motion(0, 1); // separator rule
    try testing.expectEqual(@as(?hit.HitKind, null), h.app.hover);
    try h.send_motion(65535, 65535);
    try testing.expectEqual(@as(?hit.HitKind, null), h.app.hover);
}

test "qa_fuzz: wrapped Approval chips at 50x20 hit-test exact decisions and hover hygiene" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 50, 20);
    defer h.deinit();
    try h.load_standard_chat();
    try h.push_approval_request(.command);
    try h.render_and_audit(12, 0, .approval);

    const expected = [_]wire.ApprovalDecision{ .once, .session, .project, .deny, .cancel };
    var min_y: u16 = std.math.maxInt(u16);
    var max_y: u16 = 0;
    for (expected, 0..) |decision, idx| {
        const rect = h.app.hit_map.find_rect(.{ .approval_chip = decision }) orelse
            return error.MissingApprovalChipHitRect;
        min_y = @min(min_y, rect.y);
        max_y = @max(max_y, rect.y);

        // Both start and end cells of each chip resolve to the exact decision.
        try testing.expect(
            h.app.hit_map.hit_test(rect.x, rect.y).?.eql(.{ .approval_chip = decision }),
        );
        try testing.expect(
            h.app.hit_map.hit_test(rect.x + rect.w - 1, rect.y).?.eql(.{
                .approval_chip = decision,
            }),
        );

        // Hovering sets exact chip hover and renders cleanly without layout shift.
        try h.send_motion(@floatFromInt(rect.x), @floatFromInt(rect.y));
        try testing.expect(h.app.is_hovered(.{ .approval_chip = decision }));
        try h.render_and_audit(12, @intCast(idx + 1), .approval);
    }
    // Chips must wrap across at least 2 rows at 50 cols.
    try testing.expect(max_y > min_y);

    // Moving off-chip clears hover cleanly.
    try h.send_motion(0, 0);
    try testing.expectEqual(@as(?hit.HitKind, null), h.app.hover);
}

test "qa_fuzz: overlay wheel isolation, chat tool toggle, composer click, and resize/1x1 safety" {
    const gpa = testing.allocator;
    var h = try Harness.init(gpa, 80, 24);
    defer h.deinit();
    try h.load_standard_chat();

    // 1. HelpOverlay wheel scrolls help without leaking to chat underneath.
    try h.open_overlay(.help);
    try h.render_and_audit(13, 0, .idle);
    try h.send_wheel(10, 5, 1.0);
    try h.render_and_audit(13, 1, .idle);
    try testing.expect(h.app.help_overlay.scroll > 0);
    try testing.expectEqual(@as(u32, 0), h.app.page_offset);
    h.app.close_overlays();

    // 2. Subagents transcript wheel scrolls transcript and header click returns to list.
    try h.open_overlay(.subagents);
    const fa = h.fixture_arena.allocator();
    try h.app.subagents.show_transcript(fa, 0, .{
        .items = &.{.{
            .id = "sub_t1",
            .kind = .agent_message,
            .status = .completed,
            .data = try parse_json(
                fa,
                "{\"text\":\"line1\\nline2\\nline3\\nline4\\nline5\\nline6\\n" ++
                    "line7\\nline8\\nline9\\nline10\\nline11\\nline12\\n" ++
                    "line13\\nline14\\nline15\\nline16\\nline17\\nline18\\n" ++
                    "line19\\nline20\"}",
            ),
        }},
        .next = null,
    });
    try h.render_and_audit(13, 2, .subagents);
    try h.send_wheel(10, 10, -1.0);
    try testing.expect(h.app.subagents.scroll > 0);
    try testing.expectEqual(@as(u32, 0), h.app.page_offset);
    const back_rect = h.app.hit_map.find_rect(.subagents_transcript_back) orelse
        return error.MissingTranscriptBackRect;
    try h.send_click(back_rect.x, back_rect.y);
    try testing.expectEqual(@as(@TypeOf(h.app.subagents.view), .list), h.app.subagents.view);
    h.app.close_overlays();

    // 3. Tool card click toggles tools_expanded; composer click places cursor accurately.
    try h.render_and_audit(13, 3, .idle);
    if (h.app.hit_map.find_rect(.chat_tool_toggle)) |tool_rect| {
        const before = h.app.tools_expanded;
        try h.send_click(tool_rect.x + 1, tool_rect.y);
        try testing.expectEqual(!before, h.app.tools_expanded);
    }

    _ = h.app.editor.prefill("hello world");
    try h.render_and_audit(13, 4, .idle);
    const comp_rect = h.app.hit_map.find_rect(.composer_area) orelse
        return error.MissingComposerRect;
    const span = h.app.hit_map.prompt_row_at(comp_rect.y) orelse
        return error.MissingPromptRowSpan;
    try h.send_click(span.start_col + 5, comp_rect.y);
    try testing.expectEqual(@as(u32, 5), h.app.editor.cursor);

    // 4. Resize event clears stale hit map; 1x1 viewport + OOB clicks/motion never panic.
    var evs: event.EventList = .{};
    defer evs.deinit(gpa);
    _ = try h.app.input(
        &h.client,
        h.frame_arena.allocator(),
        .{ .resize = .{ .width = 1, .height = 1 } },
        &evs,
        .last,
    );
    try testing.expectEqual(@as(u16, 0), h.app.hit_map.len);
    try testing.expectEqual(@as(?hit.HitKind, null), h.app.hover);
    try h.send_click(0, 0);

    try h.resize(1, 1);
    try h.render_and_audit(13, 5, .idle);
    try h.send_motion(0, 0);
    try h.send_motion(65535, 65535);
    try h.send_click(0, 0);
    try h.send_mouse(.left, .press, 65535, 65535);
    try h.send_mouse(.left, .press, -5, -5);
    try h.send_wheel(0, 0, -1.0);
    try h.send_wheel(65535, 65535, 1.0);
    try testing.expectEqual(@as(?hit.HitKind, null), h.app.hover);
}
