const std = @import("std");
const ymui = @import("ymui");
const gh = @import("github.zig");
const PullRequests = @import("PullRequests.zig");
const Context = ymui.Context;
const Error = ymui.context.Error;
const PLACEHOLDER = "ghp_… or github_pat_…";
const NOTE = "Pull requests reads GitHub with this token. It is kept in the macOS Keychain " ++
    "(ymir-github), never in ymir's files.";
const SCOPES = "A fine-grained token with read access to pull requests, contents, checks " ++
    "and commit statuses is enough (a classic one: repo).";

pub fn draw(state: *PullRequests, ctx: *Context) Error!void {
    state.discover();
    _ = try ymui.label(ctx, @src(), NOTE, .{ .color = .muted });
    _ = try ymui.label(ctx, @src(), "Token", .{ .role = .bold });
    const source = state.source orelse .none;
    const status = if (state.source == null) "Loading…" else switch (source) {
        .none => "No token: public repositories only",
        .keychain => "In the Keychain",
        .environment => "From GITHUB_TOKEN / GH_TOKEN",
    };
    _ = try ymui.label(ctx, @src(), status, .{ .color = .muted });
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    const submit = try credential(state, ctx);
    const test_clicked = try ymui.buttons.button(ctx, @src(), "Test", .{
        .tag = "github_test",
        .loading = state.busy(),
    });
    const remove = source == .keychain and try ymui.buttons.button(ctx, @src(), "Remove", .{
        .tag = "github_remove",
        .disabled = state.busy(),
    });
    ymui.row_end(ctx);
    if (submit or test_clicked or remove) {
        state.test_or_remove(remove);
        ctx.refresh(@src());
    }
    switch (state.settings_status()) {
        .idle => {},
        .failed => |message| _ = try ymui.label(ctx, @src(), message, .{ .color = .danger }),
        .signed_in => |login| {
            var buffer: [256]u8 = undefined;
            const message = std.mem.print(&buffer, "Signed in as {s}", .{login}) catch return;
            _ = try ymui.label(ctx, @src(), message, .{ .color = .success });
        },
    }
    _ = try ymui.label(ctx, @src(), SCOPES, .{ .color = .muted, .role = .small });
}

// No undo, clipboard output, or text label ever receives the credential.
fn credential(state: *PullRequests, ctx: *Context) Error!bool {
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{
        .tab = .field,
        .disabled = state.busy(),
    });
    const submit = if (hit.focused) read_secret(&state.draft, ctx) else false;
    try ymui.element.box_open(ctx, id, .{
        .tag = "github_token",
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.line * 1.6 },
        .align_y = .center,
        .padding_x = .sm,
        .fill = .input,
        .border = .thin,
        .border_color = if (hit.focused) .border_focus else .border,
        .radius = .round,
        .clip_x = true,
        .accessible_label = "GitHub token",
    });
    defer ctx.close();
    var mask: [48 * "•".len]u8 = undefined;
    const count = @min(state.draft.len, 48);
    for (0..count) |at| @memcpy(mask[at * "•".len ..][0.."•".len], "•");
    const text = if (count == 0) PLACEHOLDER else mask[0 .. count * "•".len];
    _ = try ymui.label(ctx, @src(), text, .{
        .color = if (count == 0) .muted else .text,
        .wrap = .none,
    });
    return submit;
}

fn read_secret(token: *gh.Token, ctx: *Context) bool {
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (key.mods.is_command() and key.code == .codepoint and key.codepoint == 'a') {
                    token.clear();
                } else {
                    if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                    switch (key.code) {
                        .enter => {
                            ctx.handle(event, @src());
                            return true;
                        },
                        .backspace => if (token.len > 0) {
                            token.len -= 1;
                            token.bytes[token.len] = 0;
                        },
                        .codepoint => if (key.codepoint < 128) {
                            append(token, &.{@intCast(key.codepoint)});
                        },
                        else => continue,
                    }
                }
            },
            .paste => |paste| append(token, ctx.event_text(paste.text)),
            else => continue,
        }
        ctx.handle(event, @src());
        ctx.refresh(@src());
    }
    return false;
}

fn append(token: *gh.Token, typed: []const u8) void {
    const tail = token.bytes[token.len..];
    if (typed.len > tail.len) return;
    for (typed) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != ' ') return;
    }
    @memcpy(tail[0..typed.len], typed);
    token.len += @intCast(typed.len);
}
