//! The headless script: what `ymir --headless SCRIPT` plays against the app with no window and
//! no person. One command per line; `#` starts a comment line. Arguments are words or "quoted
//! strings" with the escapes `\n`, `\t`, `\"` and `\\`. `def NAME` ... `end` records lines,
//! `call NAME ARGS` plays them with `$1` to `$9` replaced by the arguments (as written, without
//! their quotes), and `include FILE` reads FILE (relative to the folder of the script that names
//! it) in place. The commands and their syntax are in docs/headless.md.
//!
//! The parser decodes each line once: a command word is a `CommandKind`, a key is a `KeySpec`,
//! a text target is a `Target`, and an agent line is a typed `agent.Event`. The runner
//! (`headless_run.zig`) switches on them; it sees no command words.
//!
//! Scripted runs use a virtual clock that starts at a fixed constant: waits advance it without
//! sleeping unless live external work (such as a terminal or usage host) is pending, and
//! `advance MS` adds to it. Real-host runs (`YMIR_HEADLESS_REAL=1`) use the real clock.

const std = @import("std");
const ymui = @import("ymui");
const agent = @import("headless_agent.zig");

const Role = ymui.a11y.Role;

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The window of a run in points, and its physical pixels per point.
pub const SIZE_WIDTH: f32 = 1400;
pub const SIZE_HEIGHT: f32 = 900;
pub const DENSITY: f32 = 2;
/// The default timeout of `wait` and `agent-expect`.
pub const WAIT_MS: u32 = 5000;
/// The longest settle after an input: an endless animation must not hang the script.
pub const SETTLE_MS: u32 = 3000;
/// The default timeout of `idle`.
pub const IDLE_MS: u32 = 120_000;
/// `wait MS` with no number.
pub const WAIT_DEFAULT_MS: u32 = 100;
/// The include and call depth: a file that includes itself fails instead of looping.
pub const NEST_MAX = 16;
/// The largest script or included file.
pub const SCRIPT_BYTES_MAX = 4 << 20;
/// The commands of one script after its includes and calls.
pub const COMMANDS_MAX = 200_000;
/// The arguments of one line.
pub const TOKENS_MAX = 64;
/// The defs of one script.
pub const DEFS_MAX = 512;
/// The lines of one file.
pub const LINES_MAX = 1_000_000;
/// The text bytes of one parsed script.
pub const BYTES_MAX = 64 << 20;
/// The smallest window side.
pub const SIDE_MIN: f32 = 200;
pub const DENSITY_MIN: f32 = 0.5;
pub const DENSITY_MAX: f32 = 4;

/// Text of the script's byte store.
pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub const empty: Span = .{};
};

/// A range of the script's key or target list.
pub const Range = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const Point = struct { x: f32, y: f32 };

pub const Rect = struct { x: f32, y: f32, width: f32, height: f32 };

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// The modifiers of a key or a pointer command.
pub const Mods = bitpack struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    cmd: bool = false,
    _padding: u4 = 0,

    pub const none: Mods = .{};

    pub fn join(a: Mods, b: Mods) Mods {
        const bits: u8 = @as(u8, @bitCast(a)) | @as(u8, @bitCast(b));
        return @bitCast(bits);
    }
};

/// A named key; `char` is a printable ASCII key (lower case).
pub const Key = enum(u8) {
    enter,
    escape,
    tab,
    backspace,
    delete,
    up,
    down,
    left,
    right,
    home,
    end,
    f1,
    f2,
    f5,
    f6,
    char,
};

pub const KeySpec = struct {
    key: Key,
    /// The character of a `char` key.
    char: u8 = 0,
    mods: Mods = .none,
};

const key_names = std.StaticStringMap(KeySpec).initComptime(.{
    .{ "enter", KeySpec{ .key = .enter } },
    .{ "return", KeySpec{ .key = .enter } },
    .{ "esc", KeySpec{ .key = .escape } },
    .{ "escape", KeySpec{ .key = .escape } },
    .{ "tab", KeySpec{ .key = .tab } },
    .{ "backspace", KeySpec{ .key = .backspace } },
    .{ "delete", KeySpec{ .key = .delete } },
    .{ "del", KeySpec{ .key = .delete } },
    .{ "up", KeySpec{ .key = .up } },
    .{ "down", KeySpec{ .key = .down } },
    .{ "left", KeySpec{ .key = .left } },
    .{ "right", KeySpec{ .key = .right } },
    .{ "home", KeySpec{ .key = .home } },
    .{ "end", KeySpec{ .key = .end } },
    .{ "space", KeySpec{ .key = .char, .char = ' ' } },
    .{ "f1", KeySpec{ .key = .f1 } },
    .{ "f2", KeySpec{ .key = .f2 } },
    .{ "f5", KeySpec{ .key = .f5 } },
    .{ "f6", KeySpec{ .key = .f6 } },
});

const modifier_names = std.StaticStringMap(Mods).initComptime(.{
    .{ "cmd", Mods{ .cmd = true } },
    .{ "gui", Mods{ .cmd = true } },
    .{ "super", Mods{ .cmd = true } },
    .{ "shift", Mods{ .shift = true } },
    .{ "ctrl", Mods{ .ctrl = true } },
    .{ "control", Mods{ .ctrl = true } },
    .{ "alt", Mods{ .alt = true } },
    .{ "opt", Mods{ .alt = true } },
    .{ "option", Mods{ .alt = true } },
});

/// The longest key word: `cmd+shift+backspace` and the like.
const KEY_WORD_BYTES_MAX = 64;

/// `enter`, `esc`, `cmd+w`, `ctrl+a`, `cmd+shift+n`, `f1`, `a`, `[`: modifiers joined with `+`,
/// the key last. Case does not count.
pub fn parse_key(word: []const u8) error{UnknownKey}!KeySpec {
    if (word.len == 0 or word.len > KEY_WORD_BYTES_MAX) return error.UnknownKey;
    var buffer: [KEY_WORD_BYTES_MAX]u8 = undefined;
    std.ascii.lowerString(buffer[0..word.len], word);
    const lower = buffer[0..word.len];
    var mods: Mods = .none;
    var parts = std.mem.splitScalar(u8, lower, '+');
    var last: []const u8 = parts.first();
    while (parts.next()) |part| {
        mods = mods.join(modifier_names.get(last) orelse return error.UnknownKey);
        last = part;
    }
    var spec: KeySpec = if (key_names.get(last)) |named| named else single: {
        if (last.len != 1) return error.UnknownKey;
        if (last[0] < '!' or last[0] > '~') return error.UnknownKey;
        break :single .{ .key = .char, .char = last[0] };
    };
    spec.mods = mods;
    return spec;
}

/// `cmd`, `shift`, `cmd+shift`: modifiers only; null: not a modifier word.
pub fn parse_modifiers(word: []const u8) ?Mods {
    if (word.len == 0 or word.len > KEY_WORD_BYTES_MAX) return null;
    var buffer: [KEY_WORD_BYTES_MAX]u8 = undefined;
    std.ascii.lowerString(buffer[0..word.len], word);
    const lower = buffer[0..word.len];
    var mods: Mods = .none;
    var parts = std.mem.splitScalar(u8, lower, '+');
    while (parts.next()) |part| mods = mods.join(modifier_names.get(part) orelse return null);
    return mods;
}

/// The icons a script names as `"<Name>"`: the names of the reference icon set.
pub const IconId = enum(u8) {
    chevron_left,
    chevron_right,
    chevron_down,
    chevron_up,
    arrow_left,
    arrow_right,
    arrow_up,
    arrow_down,
    at_sign,
    search,
    square_pen,
    folder,
    folder_open,
    message_square,
    bot,
    git_branch,
    git_merge,
    git_pull_request,
    corner_down_right,
    clock,
    archive,
    archive_restore,
    alarm_clock,
    settings,
    activity,
    folders,
    layout_grid,
    paperclip,
    mic,
    square,
    x,
    plus,
    copy,
    check,
    circle,
    circle_dot,
    dot,
    loader_circle,
    triangle_alert,
    info,
    file,
    file_plus,
    file_diff,
    panel_left,
    panel_right,
    ellipsis,
    list,
    arrow_down_to_line,
    pin,
    pin_off,
    eye,
    eye_off,
    rocket,
    list_checks,
    layers,
    git_compare,
    terminal,
    wrench,
    pencil,
    trash_2,
    refresh_cw,
    history,
    sparkles,
    list_todo,
    dollar_sign,
    external_link,
    link,
    image,
    globe,
    lock,
    shield,
    zap,
    cpu,
    brain,
    circle_check,
    circle_x,
    circle_pause,
    hourglass,
    inbox,
    user,
    command,
    keyboard,
    circle_dashed,
    circle_alert,
    message_circle_question,
    folder_plus,
    chevrons_up_down,
    chevrons_down_up,
    text_wrap,
    pilcrow,
    flask_conical_off,
    folder_tree,
    rotate_ccw,
    play,
    rows_3,
    columns_2,
    maximize_2,
    minimize_2,
    git_commit,
    git_fork,
    upload,
    download,
    pyramid,
    broom,
    box,
    bug,
    flask_conical,
    hammer,
    package,
    container,
    send,
    timer,
    hand,
    diamond,
    pyramid_own,
    pyramid_dot,
    oct_folder,
    oct_search,
    oct_gear,
    oct_chevron_down,
    oct_chevron_right,
    oct_chevron_up,
    oct_pin,
    pyramid_unread,
    pyramid_running,
    pyramid_live,
    pyramid_waiting,
    pyramid_failed,
    triangle,

    /// `<Name>` with each word capitalized, as a script writes it: `<Oct_Gear>`.
    pub fn format(icon: IconId, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('<');
        var capital = true;
        for (@tagName(icon)) |byte| {
            try w.writeByte(if (capital) std.ascii.toUpper(byte) else byte);
            capital = byte == '_';
        }
        try w.writeByte('>');
    }
};

/// The longest icon name.
const ICON_NAME_BYTES_MAX = 32;

/// `<Oct_Gear>` as its icon; null: not an icon word. An unknown name in brackets is an error.
pub fn parse_icon(text: []const u8) error{UnknownIcon}!?IconId {
    if (text.len < 3 or text[0] != '<' or text[text.len - 1] != '>') return null;
    const name = text[1 .. text.len - 1];
    if (std.mem.findScalar(u8, name, ' ') != null) return null;
    if (name.len > ICON_NAME_BYTES_MAX) return error.UnknownIcon;
    var buffer: [ICON_NAME_BYTES_MAX]u8 = undefined;
    std.ascii.lowerString(buffer[0..name.len], name);
    return std.meta.stringToEnum(IconId, buffer[0..name.len]) orelse
        error.UnknownIcon;
}

/// What a text command looks for among the drawn texts.
pub const Target = union(enum) {
    /// A drawn text that contains it (an exact match first, where an order counts).
    text: Span,
    /// `"=text"`: a drawn text equal to it.
    exact: Span,
    /// `"<Name>"`: a drawn icon.
    icon: IconId,
    /// `"@button:Save"`: a visible element by its role and accessible name; `"@button:"`: any.
    role: RoleTarget,
    /// `x y` in points.
    point: Point,
};

/// An element as a person names it: its role and its whole accessible name.
pub const RoleTarget = struct { role: Role, name: Span };

/// Where a pointer command goes: a target, its `#n` among the matches (from 1) and `x=X`.
pub const Locator = struct {
    target: Target,
    nth: u16 = 1,
    /// The text's row at this x (a switch at the row's end).
    x: ?f32 = null,
};

pub const PointerAction = enum(u8) { move, click, rclick, dclick, down, up };

pub const WindowAction = enum(u8) { blur, focus, hide, show, close };

/// The commands the reference runner has that this GUI does not serve: a run fails at them.
pub const Unsupported = enum(u8) {
    @"stats-reset",
    mem,
    die,
    reload,
    @"tabs-native",
    @"host-wire",
};

/// The command words, as a script writes them.
pub const CommandKind = enum(u8) {
    echo,
    quit,
    settle,
    size,
    density,
    wait,
    @"wait-gone",
    expect,
    @"expect-not",
    @"expect-order",
    @"expect-indent",
    @"expect-x",
    @"expect-y",
    @"expect-gap",
    @"expect-clip",
    @"expect-not-clip",
    @"expect-color",
    @"expect-fill",
    shot,
    dump,
    @"dump-color",
    move,
    click,
    rclick,
    dclick,
    down,
    up,
    wheel,
    drag,
    key,
    @"key-up",
    hold,
    type,
    paste,
    agent,
    @"agent-bg",
    @"agent-file",
    @"agent-fail",
    @"diff-fail",
    @"agent-exit",
    @"agent-start",
    @"agent-expect",
    @"agent-expect-not",
    idle,
    @"client-state",
    @"place-watch",
    @"place-end",
    @"expect-alerts",
    @"refuse-items",
    @"agent-sent",
    clip,
    include,
    def,
    end,
    call,
    advance,
    @"disk-free",
    @"fake-model",
    drop,
    folder,
    @"expect-notdef",
    @"host-build",
    window,
    @"wait-session",
    @"usage-host",
    @"usage-reply",
    @"profile-reply",
    @"expect-usage-meter",
    scale,
    @"audit-frame",
    audit_frame,
    @"audit-hover-sweep",
    @"audit-matrix",
    @"expect-layout",
    @"expect-focus",
    @"expect-value",
    @"expect-tab-walk",
    @"dump-roles",
    ime,
    @"ime-commit",
    @"ime-cancel",
    @"expect-ime",
    // The reference runner's commands that this GUI does not serve.
    @"stats-reset",
    mem,
    die,
    reload,
    mic,
    @"agent-oracle",
    @"tabs-native",
    @"host-wire",
    @"oracle-ready",
};

/// Two drawn texts and the occurrence of each (`expect-x`, `expect-y`, `expect-indent`,
/// `expect-gap`) with a limit in points.
pub const Pair = struct {
    first: Target,
    first_nth: u16 = 1,
    second: Target,
    second_nth: u16 = 1,
    /// The tolerance (`expect-x`, `expect-y`), the least indent or the largest gap.
    limit: f32,
};

/// The rounding of a text's height between two frames, in points (`place-watch`).
const PLACE_TOLERANCE: f32 = 0.75;

/// How a sent line holds the wanted text: as a part, or as the whole line (`"=text"`).
pub const TextMatch = enum(u8) { contains, equal };

/// One decoded command.
pub const Command = union(enum) {
    /// Fixture transcript to deliver on the next stop.
    mic: Span,
    echo: Span,
    quit,
    settle,
    size: struct { width: ?f32, height: ?f32 },
    density: f32,
    /// `wait "text" [#n] [MS]`.
    wait_text: struct { target: Target, count: u16, timeout_ms: u32 },
    /// `wait [MS]`.
    wait_ms: u32,
    wait_gone: struct { target: Target, timeout_ms: u32 },
    /// `wait-session ID [MS]`: until the open session's id ends with ID.
    wait_session: struct { session: Span, timeout_ms: u32 },
    /// `expect "text" [#n]`: drawn (at least n times).
    expect: struct { target: Target, count: ?u16 },
    /// `expect-not "text" [#n]`: not drawn (fewer than n times).
    expect_not: struct { target: Target, count: ?u16 },
    /// The texts are drawn left to right in this order: a range of `targets`.
    expect_order: Range,
    expect_indent: Pair,
    expect_x: Pair,
    expect_y: Pair,
    expect_gap: Pair,
    expect_clip: Target,
    expect_not_clip: Span,
    expect_fill: struct { at: Point, color: Rgb },
    expect_color: struct { target: Target, color: Rgb, nth: u16 },
    shot: struct { path: Span, area: ?Rect, scale: f32 },
    dump: struct { filter: Span, colors: bool },
    pointer: struct { action: PointerAction, at: Locator, mods: Mods },
    /// `wheel TARGET DY [DX]`: DY > 0 scrolls up (toward the start), as SDL's wheel.
    wheel: struct { at: Locator, dy: f32, dx: f32 },
    drag: struct { from: Locator, to: Locator },
    /// A range of `keys`; `up`: the release only.
    key: struct { keys: Range, up: bool },
    hold: Mods,
    type: Span,
    paste: struct { text: Span, from_file: bool },
    /// An agent event for the open session, or for the open session whose id ends with
    /// `session` (`agent@PATH`).
    agent: struct { session: Span, event: u32 },
    /// `agent-bg TEXT {json}`: to the open session whose id contains TEXT.
    agent_bg: struct { session: Span, event: u32 },
    /// The agent lines of a file, one event each: a range of `events`.
    agent_file: Range,
    agent_fail: struct { command: agent.CommandType, message: Span },
    /// `diff-fail "message"`: the next read of the Git diff fails with the message.
    diff_fail: Span,
    agent_exit: struct { session: Span, code: i32, stderr: Span },
    agent_start,
    /// `agent-oracle [SESSION [TITLE [DESCRIPTION]]]`: attach a scripted Oracle to a session.
    agent_oracle: struct { session: Span, title: Span, description: Span },
    /// `oracle-ready [MS]`: wait until the scripted Oracle conversation is ready.
    oracle_ready: u32,
    /// `agent-expect TYPE [MS] ["text"]`: a leading `=` in the text wants the whole line.
    agent_expect: struct {
        command: agent.CommandType,
        timeout_ms: u32,
        has: Span,
        match: TextMatch,
    },
    agent_expect_not: agent.CommandType,
    idle: u32,
    client_state,
    /// `place-watch "text" [Y]`: from now on, each frame that draws "text" must draw the same
    /// topmost text with it, at most Y points from where this frame draws it.
    place_watch: struct { needle: Span, tolerance: f32 },
    /// `place-end "text"`: frames drew the watched place again, and none drew another one.
    place_end: Span,
    /// `expect-alerts N`: the window got N attention notices since the script started.
    expect_alerts: u32,
    /// `refuse-items N`: the real host refuses the next N `session/items` reads of the open
    /// session; each goes out with a bad cursor. It fails when an earlier one did not refuse all.
    refuse_items: u32,
    agent_sent,
    clip,
    /// `advance MS`: the app's clock jumps MS ahead.
    advance: u32,
    /// `disk-free GB`: the free disk size that the app reads from now on, at once. On the first
    /// line it acts before the first frame, also in a real run, which else reads the volume.
    disk_free: u32,
    /// `fake-model PROVIDER MODEL`: the open session runs this model from now on.
    fake_model: struct { provider: Span, model: Span },
    /// `drop PATH...`: the files dropped on the window, a range of `spans`.
    drop: Range,
    /// `folder [PATH]`: answer a pending folder chooser; no path cancels.
    folder: ?Span,
    /// `expect-notdef [N]`: at most N missing-glyph boxes since the start or the last one.
    expect_notdef: u32,
    /// `host-build [ID]`: the app's build against the host's, as a link compares them;
    /// empty: its real one.
    host_build: Span,
    window: WindowAction,
    usage_host: struct { unix_ms: i64, methods: Span },
    usage_reply: Span,
    /// `profile-reply FILE`: opens the Profiler with this `x-ymir/session/profile` result.
    profile_reply: Span,
    expect_usage_meter: struct { used: u8, tick: u8 },
    /// `audit-frame`: check the current rendered frame for structural layout invariants.
    audit_frame,
    /// `audit-hover-sweep [MAX]`: sweep pointer over every visible interactive target.
    audit_hover_sweep: u32,
    /// `audit-matrix [MAX_HOVER]`: sweep canonical viewports and densities with frame/hover audit.
    audit_matrix: u32,
    /// `expect-layout [sizes]`: the layout lint of the frame, or of the frame at each size of
    /// the sweep.
    expect_layout: enum { frame, sizes },
    /// `expect-focus "@role:Name"`: the element has the keyboard focus.
    expect_focus: RoleTarget,
    /// `expect-value "@role:Name" "text"`: the element's whole value.
    expect_value: struct { target: RoleTarget, value: Span },
    /// `expect-tab-walk [MIN]`: Tab visits at least MIN stops and comes back to the first, and
    /// Shift+Tab visits them in the reverse order.
    expect_tab_walk: u32,
    /// `dump-roles [FILTER]`: each element with a role, its state, name, value and box.
    dump_roles: Span,
    /// `ime "text" [CURSOR]`: the IME's preedit, its cursor in codepoints (default: the end).
    ime: struct { text: Span, cursor: ?u32 },
    /// `ime-commit "text"`: the preedit ends and the text is typed.
    ime_commit: Span,
    /// `ime-cancel`: the preedit ends with nothing typed.
    ime_cancel,
    /// `expect-ime "text"`: the IME's candidate area is at the caret, on the text's line.
    expect_ime: Target,
    unsupported: Unsupported,
};

pub const Entry = struct {
    command: Command,
    /// The line of the top script (an include's or a call's lines take the line that names it).
    line: u32,
};

/// A parsed script: its commands and the lists their payloads index.
pub const Script = struct {
    entries: std.MultiArrayList(Entry) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    keys: std.ArrayList(KeySpec) = .empty,
    targets: std.ArrayList(Target) = .empty,
    /// The texts of a command that takes many (`drop`).
    spans: std.ArrayList(Span) = .empty,
    events: agent.EventList = .empty,
    /// A command names elements by their role: the runner keeps the elements of each frame.
    roles: bool = false,

    pub fn deinit(script: *Script, gpa: Allocator) void {
        script.entries.deinit(gpa);
        script.bytes.deinit(gpa);
        script.keys.deinit(gpa);
        script.targets.deinit(gpa);
        script.spans.deinit(gpa);
        script.events.deinit(gpa);
        script.* = undefined;
    }

    pub fn text(script: *const Script, span: Span) []const u8 {
        assert(span.start + span.len <= script.bytes.items.len);
        return script.bytes.items[span.start..][0..span.len];
    }

    pub fn len(script: *const Script) u32 {
        return @intCast(script.entries.len);
    }

    fn add_text(script: *Script, gpa: Allocator, bytes: []const u8) Error!Span {
        if (bytes.len > BYTES_MAX - script.bytes.items.len) return error.ScriptTooLarge;
        const start: u32 = @intCast(script.bytes.items.len);
        try script.bytes.appendSlice(gpa, bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }
};

pub const Error = error{
    OutOfMemory,
    UnknownCommand,
    UnknownKey,
    UnknownIcon,
    UnclosedQuote,
    BadArgument,
    NestTooDeep,
    NoDef,
    DefNoEnd,
    IncludeFailed,
    ScriptTooLarge,
} || agent.DecodeError;

/// Where a parse failed, for the person who wrote the script.
pub const Diagnostics = struct {
    line: u32 = 0,
    message: []const u8 = "",
    /// The word or the path that failed (a slice of the source, valid while it lives).
    subject: [128]u8 = undefined,
    subject_len: u8 = 0,

    fn set(diagnostics: *Diagnostics, line: u32, message: []const u8, subject: []const u8) void {
        diagnostics.line = line;
        diagnostics.message = message;
        const kept = subject[0..@min(subject.len, diagnostics.subject.len)];
        @memcpy(diagnostics.subject[0..kept.len], kept);
        diagnostics.subject_len = @intCast(kept.len);
    }

    pub fn subject_text(diagnostics: *const Diagnostics) []const u8 {
        return diagnostics.subject[0..diagnostics.subject_len];
    }
};

/// One argument of a line: its text (escapes resolved) and whether it was quoted.
const Token = struct {
    text: []const u8,
    quoted: bool,
};

const Def = struct {
    name: []const u8,
    body: []const u8,
};

/// What the parser keeps across files: the defs, and the sources they point into.
const Parser = struct {
    gpa: Allocator,
    /// The sources, the expanded calls and the unescaped tokens: freed after the parse.
    arena: Allocator,
    io: std.Io,
    script: *Script,
    defs: std.ArrayList(Def) = .empty,
    diagnostics: *Diagnostics,
};

/// Reads and parses the script at `path` ("-": the standard input).
pub fn parse_file(
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
    diagnostics: *Diagnostics,
) Error!Script {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = read_source(io, arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostics.set(0, "cannot read the script", path);
            return error.IncludeFailed;
        },
    };
    return parse_in_arena(gpa, arena, io, source, std.fs.path.dirname(path) orelse "", diagnostics);
}

/// Parses `source`; `dir` is the folder that its includes are relative to.
pub fn parse(
    gpa: Allocator,
    io: std.Io,
    source: []const u8,
    dir: []const u8,
    diagnostics: *Diagnostics,
) Error!Script {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    return parse_in_arena(gpa, arena_state.allocator(), io, source, dir, diagnostics);
}

fn parse_in_arena(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    source: []const u8,
    dir: []const u8,
    diagnostics: *Diagnostics,
) Error!Script {
    var script: Script = .{};
    errdefer script.deinit(gpa);
    var parser: Parser = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .script = &script,
        .diagnostics = diagnostics,
    };
    try parse_lines(&parser, source, dir, 0, 0);
    return script;
}

fn read_source(io: std.Io, arena: Allocator, path: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "-")) {
        var buffer: [4096]u8 = undefined;
        var reader = std.Io.File.stdin().reader(io, &buffer);
        return reader.interface.allocRemaining(arena, .limited(SCRIPT_BYTES_MAX));
    }
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(SCRIPT_BYTES_MAX));
}

/// The lines of one file or call. `at`: the top script's line that names them (0: their own
/// numbers).
fn parse_lines(
    parser: *Parser,
    source: []const u8,
    dir: []const u8,
    depth: u32,
    at: u32,
) Error!void {
    if (depth > NEST_MAX) {
        parser.diagnostics.set(at, "include / call nested too deep", "");
        return error.NestTooDeep;
    }
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: u32 = 0;
    // Inside `def`: its name and the offset where its lines start.
    var def_name: ?[]const u8 = null;
    var def_start: usize = 0;
    while (lines.next()) |raw| {
        if (number >= LINES_MAX) return error.ScriptTooLarge;
        number += 1;
        const line_start = @intFromPtr(raw.ptr) - @intFromPtr(source.ptr);
        const line_no = if (at > 0) at else number;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (def_name) |name| {
            if (std.mem.eql(u8, line, "end")) {
                try add_def(parser, name, source[def_start..line_start], line_no);
                def_name = null;
            }
            continue;
        }
        if (line.len == 0 or line[0] == '#') continue;
        const name_end = std.mem.findAny(u8, line, " \t") orelse line.len;
        const word = line[0..name_end];
        const after = std.mem.trim(u8, line[name_end..], " \t");
        // `agent@PATH`, `agent-exit@PATH`: to the session whose id ends with PATH, on screen or
        // in the background.
        const at_index = std.mem.findScalar(u8, word, '@');
        const name = if (at_index) |index| word[0..index] else word;
        const session = if (at_index) |index| word[index + 1 ..] else "";
        const kind = std.meta.stringToEnum(CommandKind, name) orelse {
            parser.diagnostics.set(line_no, "unknown command", word);
            return error.UnknownCommand;
        };
        if (at_index != null and kind != .agent and kind != .@"agent-exit") {
            parser.diagnostics.set(line_no, "unknown command", word);
            return error.UnknownCommand;
        }
        switch (kind) {
            .def => {
                if (after.len == 0 or std.mem.findAny(u8, after, " \t") != null) {
                    parser.diagnostics.set(line_no, "def NAME", after);
                    return error.BadArgument;
                }
                def_name = after;
                def_start = line_start + raw.len + 1;
                if (def_start > source.len) def_start = source.len;
                continue;
            },
            .end => {
                parser.diagnostics.set(line_no, "end without def", "");
                return error.BadArgument;
            },
            else => {},
        }
        var tokens: [TOKENS_MAX]Token = undefined;
        const raw_tokens = kind == .call;
        const count = if (kind == .agent or kind == .@"agent-bg")
            0
        else
            tokenize(parser.arena, after, &tokens, raw_tokens) catch |err| {
                parser.diagnostics.set(line_no, switch (err) {
                    error.UnclosedQuote => "unclosed quote",
                    error.BadArgument => "too many arguments",
                    error.OutOfMemory => "out of memory",
                }, "");
                return err;
            };
        const args = tokens[0..count];
        switch (kind) {
            .include => {
                if (args.len == 0) {
                    parser.diagnostics.set(line_no, "include FILE", "");
                    return error.BadArgument;
                }
                const path = if (std.fs.path.isAbsolute(args[0].text) or dir.len == 0)
                    args[0].text
                else
                    try std.fs.path.join(parser.arena, &.{ dir, args[0].text });
                const data = read_source(parser.io, parser.arena, path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        parser.diagnostics.set(line_no, "cannot include", path);
                        return error.IncludeFailed;
                    },
                };
                const next_dir = std.fs.path.dirname(path) orelse "";
                try parse_lines(parser, data, next_dir, depth + 1, line_no);
            },
            .call => {
                const def_wanted = if (args.len > 0) args[0].text else "";
                const body = find_def(parser, def_wanted) orelse {
                    parser.diagnostics.set(line_no, "call: no def", def_wanted);
                    return error.NoDef;
                };
                const expanded = try expand(parser.arena, body, args[@min(args.len, 1)..]);
                try parse_lines(parser, expanded, dir, depth + 1, line_no);
            },
            else => {
                const command = decode(parser, kind, session, args, after) catch |err| {
                    if (parser.diagnostics.message.len == 0 or parser.diagnostics.line != line_no) {
                        parser.diagnostics.set(line_no, @errorName(err), word);
                    }
                    return err;
                };
                if (parser.script.entries.len >= COMMANDS_MAX) return error.ScriptTooLarge;
                const entry: Entry = .{ .command = command, .line = line_no };
                try parser.script.entries.append(parser.gpa, entry);
            },
        }
    }
    if (def_name) |name| {
        parser.diagnostics.set(at, "def has no end", name);
        return error.DefNoEnd;
    }
}

fn add_def(parser: *Parser, name: []const u8, body: []const u8, line: u32) Error!void {
    for (parser.defs.items) |*def| {
        if (std.mem.eql(u8, def.name, name)) {
            def.body = body;
            return;
        }
    }
    if (parser.defs.items.len >= DEFS_MAX) {
        parser.diagnostics.set(line, "too many defs", name);
        return error.ScriptTooLarge;
    }
    try parser.defs.append(parser.arena, .{ .name = name, .body = body });
}

fn find_def(parser: *const Parser, name: []const u8) ?[]const u8 {
    for (parser.defs.items) |def| {
        if (std.mem.eql(u8, def.name, name)) return def.body;
    }
    return null;
}

/// A def's lines with `$1` to `$9` replaced by the arguments (a missing one by nothing).
fn expand(arena: Allocator, body: []const u8, args: []const Token) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, body.len);
    var index: usize = 0;
    while (index < body.len) : (index += 1) {
        const byte = body[index];
        const placeholder = byte == '$' and index + 1 < body.len and
            body[index + 1] >= '1' and body[index + 1] <= '9';
        if (!placeholder) {
            try out.append(arena, byte);
            continue;
        }
        const position: usize = body[index + 1] - '1';
        if (position < args.len) try out.appendSlice(arena, args[position].text);
        index += 1;
    }
    if (out.items.len > SCRIPT_BYTES_MAX) return error.ScriptTooLarge;
    return out.items;
}

/// Splits `after` into words and quoted strings. `raw`: a quoted string is what stands between
/// its quotes with its escapes kept (a call's arguments: the def's lines are parsed again).
fn tokenize(
    arena: Allocator,
    after: []const u8,
    tokens: *[TOKENS_MAX]Token,
    raw: bool,
) error{ UnclosedQuote, BadArgument, OutOfMemory }!usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < after.len) {
        const byte = after[index];
        if (byte == ' ' or byte == '\t') {
            index += 1;
            continue;
        }
        // A `#` word alone starts a comment; `#2` is a count.
        const comment = byte == '#' and
            (index + 1 == after.len or after[index + 1] == ' ' or after[index + 1] == '\t');
        if (comment) break;
        if (count == TOKENS_MAX) return error.BadArgument;
        if (byte != '"') {
            const end = std.mem.findAnyPos(u8, after, index, " \t") orelse after.len;
            tokens[count] = .{ .text = after[index..end], .quoted = false };
            count += 1;
            index = end;
            continue;
        }
        var text: std.ArrayList(u8) = .empty;
        var cursor = index + 1;
        while (cursor < after.len and after[cursor] != '"') : (cursor += 1) {
            if (after[cursor] == '\\' and cursor + 1 < after.len) {
                cursor += 1;
                try text.append(arena, switch (after[cursor]) {
                    'n' => '\n',
                    't' => '\t',
                    else => after[cursor],
                });
            } else try text.append(arena, after[cursor]);
        }
        if (cursor >= after.len) return error.UnclosedQuote;
        tokens[count] = .{
            .text = if (raw) after[index + 1 .. cursor] else text.items,
            .quoted = true,
        };
        count += 1;
        index = cursor + 1;
    }
    return count;
}

fn argument(args: []const Token, index: usize) []const u8 {
    return if (index < args.len) args[index].text else "";
}

fn number_of(comptime T: type, text: []const u8) Error!T {
    return switch (@typeInfo(T)) {
        .float => std.fmt.parseFloat(T, text) catch error.BadArgument,
        else => std.fmt.parseInt(T, text, 10) catch error.BadArgument,
    };
}

/// The number at `index`, or `default` when there is none.
fn number_or(comptime T: type, args: []const Token, index: usize, default: T) Error!T {
    if (index >= args.len) return default;
    return number_of(T, args[index].text);
}

/// `#n` at `index`: its n; null: no count there (a `# comment` is not one).
fn count_at(args: []const Token, index: usize) ?u16 {
    if (index >= args.len) return null;
    const text = args[index].text;
    if (args[index].quoted or text.len < 2 or text[0] != '#') return null;
    return std.fmt.parseInt(u16, text[1..], 10) catch null;
}

/// `@role:Name`; null: not that form. A word that is no role is an error.
fn role_of(parser: *Parser, token: []const u8) Error!?RoleTarget {
    if (token.len == 0 or token[0] != '@') return null;
    const word, const name = std.mem.cutScalar(u8, token[1..], ':') orelse return null;
    if (word.len == 0) return null;
    for (word) |byte| if (byte != '_' and !std.ascii.isLower(byte)) return null;
    const role = std.meta.stringToEnum(Role, word) orelse return error.BadArgument;
    parser.script.roles = true;
    return .{ .role = role, .name = try parser.script.add_text(parser.gpa, name) };
}

/// A text, an exact text, an icon or a role with a name.
fn target_of(parser: *Parser, token: []const u8) Error!Target {
    if (try parse_icon(token)) |icon| return .{ .icon = icon };
    if (try role_of(parser, token)) |role| return .{ .role = role };
    if (token.len > 0 and token[0] == '=') {
        return .{ .exact = try parser.script.add_text(parser.gpa, token[1..]) };
    }
    return .{ .text = try parser.script.add_text(parser.gpa, token) };
}

/// `"text" [#n] [x=X]` or `x y`; `next` is the index after it.
fn locator_of(parser: *Parser, args: []const Token, index: usize, next: *usize) Error!Locator {
    if (index >= args.len) return error.BadArgument;
    if (args[index].quoted) {
        var locator: Locator = .{ .target = try target_of(parser, args[index].text) };
        var cursor = index + 1;
        if (count_at(args, cursor)) |nth| {
            locator.nth = nth;
            cursor += 1;
        }
        if (cursor < args.len and std.mem.startsWith(u8, args[cursor].text, "x=")) {
            locator.x = try number_of(f32, args[cursor].text[2..]);
            cursor += 1;
        }
        next.* = cursor;
        return locator;
    }
    if (index + 1 >= args.len) return error.BadArgument;
    const x = try number_of(f32, args[index].text);
    const y = try number_of(f32, args[index + 1].text);
    next.* = index + 2;
    return .{ .target = .{ .point = .{ .x = x, .y = y } } };
}

fn pair_of(
    parser: *Parser,
    args: []const Token,
    layout: enum { counts_between, counts_after },
) Error!Pair {
    switch (layout) {
        // "a" N "b" M [LIMIT]
        .counts_between => {
            if (args.len < 4) return error.BadArgument;
            return .{
                .first = try target_of(parser, args[0].text),
                .first_nth = try number_of(u16, args[1].text),
                .second = try target_of(parser, args[2].text),
                .second_nth = try number_of(u16, args[3].text),
                .limit = try number_or(f32, args, 4, 1),
            };
        },
        // "a" "b" MAX [N M]
        .counts_after => {
            if (args.len != 3 and args.len != 5) return error.BadArgument;
            const first_nth = try number_or(u16, args, 3, 1);
            const second_nth = try number_or(u16, args, 4, 1);
            if (first_nth == 0 or second_nth == 0) return error.BadArgument;
            return .{
                .first = try target_of(parser, args[0].text),
                .first_nth = first_nth,
                .second = try target_of(parser, args[1].text),
                .second_nth = second_nth,
                .limit = try number_of(f32, args[2].text),
            };
        },
    }
}

fn rgb_of(text: []const u8) Error!Rgb {
    const hex = if (text.len > 0 and text[0] == '#') text[1..] else text;
    if (hex.len != 6) return error.BadArgument;
    const value = std.fmt.parseInt(u24, hex, 16) catch return error.BadArgument;
    return .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
}

/// The command of one line, from its kind and its arguments.
fn decode(
    parser: *Parser,
    kind: CommandKind,
    session_word: []const u8,
    args: []const Token,
    after: []const u8,
) Error!Command {
    const script = parser.script;
    const gpa = parser.gpa;
    return switch (kind) {
        .include, .def, .end, .call => unreachable,
        .echo => .{ .echo = try script.add_text(gpa, after) },
        .quit => .quit,
        .settle => .settle,
        .size => .{ .size = .{
            .width = if (args.len > 0) try number_of(f32, args[0].text) else null,
            .height = if (args.len > 1) try number_of(f32, args[1].text) else null,
        } },
        .density, .scale => .{ .density = try number_of(f32, argument(args, 0)) },
        .wait => wait: {
            if (args.len > 0 and args[0].quoted) {
                var timeout_at: usize = 1;
                const count = count_at(args, 1) orelse 1;
                if (count_at(args, 1) != null) timeout_at = 2;
                break :wait .{ .wait_text = .{
                    .target = try target_of(parser, args[0].text),
                    .count = count,
                    .timeout_ms = try number_or(u32, args, timeout_at, WAIT_MS),
                } };
            }
            break :wait .{ .wait_ms = try number_or(u32, args, 0, WAIT_DEFAULT_MS) };
        },
        .@"wait-gone" => .{ .wait_gone = .{
            .target = try target_of(parser, argument(args, 0)),
            .timeout_ms = try number_or(u32, args, 1, WAIT_MS),
        } },
        .@"wait-session" => session: {
            if (argument(args, 0).len == 0) return error.BadArgument;
            break :session .{ .wait_session = .{
                .session = try script.add_text(gpa, argument(args, 0)),
                .timeout_ms = try number_or(u32, args, 1, WAIT_MS),
            } };
        },
        .expect => .{ .expect = .{
            .target = try target_of(parser, argument(args, 0)),
            .count = count_at(args, 1),
        } },
        .@"expect-not" => .{ .expect_not = .{
            .target = try target_of(parser, argument(args, 0)),
            .count = count_at(args, 1),
        } },
        .@"expect-order" => order: {
            const start: u32 = @intCast(script.targets.items.len);
            for (args) |token| try script.targets.append(gpa, try target_of(parser, token.text));
            break :order .{ .expect_order = .{ .start = start, .len = @intCast(args.len) } };
        },
        .@"expect-indent" => indent: {
            if (args.len != 5) return error.BadArgument;
            const pair = try pair_of(parser, args, .counts_between);
            if (pair.first_nth == 0 or pair.second_nth == 0) return error.BadArgument;
            const in_range = pair.limit >= 0 and pair.limit <= std.math.floatMax(f32);
            if (!in_range) return error.BadArgument;
            break :indent .{ .expect_indent = pair };
        },
        .@"expect-x" => .{ .expect_x = try pair_of(parser, args, .counts_between) },
        .@"expect-y" => .{ .expect_y = try pair_of(parser, args, .counts_between) },
        .@"expect-gap" => .{ .expect_gap = try pair_of(parser, args, .counts_after) },
        .@"expect-clip" => clip: {
            const wanted = argument(args, 0);
            if (wanted.len > 0 and wanted[0] == '=') {
                break :clip .{ .expect_clip = .{ .exact = try script.add_text(gpa, wanted[1..]) } };
            }
            break :clip .{ .expect_clip = .{ .text = try script.add_text(gpa, wanted) } };
        },
        .@"expect-not-clip" => .{ .expect_not_clip = try script.add_text(gpa, argument(args, 0)) },
        .@"expect-fill" => fill: {
            if (args.len != 3) return error.BadArgument;
            const x = try number_of(f32, args[0].text);
            const y = try number_of(f32, args[1].text);
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.BadArgument;
            break :fill .{ .expect_fill = .{
                .at = .{ .x = x, .y = y },
                .color = try rgb_of(args[2].text),
            } };
        },
        .@"expect-color" => color: {
            const target = try target_of(parser, argument(args, 0));
            // An element has no one text color.
            if (target == .role) return error.BadArgument;
            break :color .{ .expect_color = .{
                .target = target,
                .color = try rgb_of(argument(args, 1)),
                .nth = try number_or(u16, args, 2, 1),
            } };
        },
        .shot => shot: {
            if (args.len == 0) return error.BadArgument;
            var area: ?Rect = null;
            var index: usize = 1;
            const has_area = args.len >= 5 and !args[1].quoted and
                !std.mem.eql(u8, args[1].text, "scale");
            if (has_area) {
                area = .{
                    .x = try number_of(f32, args[1].text),
                    .y = try number_of(f32, args[2].text),
                    .width = try number_of(f32, args[3].text),
                    .height = try number_of(f32, args[4].text),
                };
                index = 5;
            }
            var scale: f32 = 1;
            if (std.mem.eql(u8, argument(args, index), "scale")) {
                scale = try number_or(f32, args, index + 1, 1);
            }
            break :shot .{ .shot = .{
                .path = try script.add_text(gpa, args[0].text),
                .area = area,
                .scale = scale,
            } };
        },
        .dump, .@"dump-color" => .{ .dump = .{
            .filter = try script.add_text(gpa, argument(args, 0)),
            .colors = kind == .@"dump-color",
        } },
        .move, .click, .rclick, .dclick, .down, .up => pointer: {
            var next: usize = 0;
            const at = try locator_of(parser, args, 0, &next);
            var mods: Mods = .none;
            // Modifiers after the target: click "x" cmd.
            while (next < args.len and !args[next].quoted) : (next += 1) {
                mods = mods.join(parse_modifiers(args[next].text) orelse break);
            }
            const action: PointerAction = switch (kind) {
                .move => .move,
                .click => .click,
                .rclick => .rclick,
                .dclick => .dclick,
                .down => .down,
                .up => .up,
                else => unreachable,
            };
            break :pointer .{ .pointer = .{ .action = action, .at = at, .mods = mods } };
        },
        .wheel => wheel: {
            var next: usize = 0;
            const at = try locator_of(parser, args, 0, &next);
            break :wheel .{ .wheel = .{
                .at = at,
                .dy = try number_or(f32, args, next, 0),
                .dx = try number_or(f32, args, next + 1, 0),
            } };
        },
        .drag => drag: {
            var next: usize = 0;
            const from = try locator_of(parser, args, 0, &next);
            const to = try locator_of(parser, args, next, &next);
            break :drag .{ .drag = .{ .from = from, .to = to } };
        },
        .key, .@"key-up" => key: {
            const start: u32 = @intCast(script.keys.items.len);
            for (args) |token| {
                const spec = parse_key(token.text) catch |err| {
                    parser.diagnostics.set(0, "unknown key", token.text);
                    return err;
                };
                try script.keys.append(gpa, spec);
            }
            break :key .{ .key = .{
                .keys = .{ .start = start, .len = @intCast(args.len) },
                .up = kind == .@"key-up",
            } };
        },
        .hold => hold: {
            var mods: Mods = .none;
            for (args) |token| {
                mods = mods.join(parse_modifiers(token.text) orelse return error.UnknownKey);
            }
            break :hold .{ .hold = mods };
        },
        .type => .{ .type = try script.add_text(gpa, argument(args, 0)) },
        .paste => paste: {
            if (std.mem.eql(u8, argument(args, 0), "file") and !args[0].quoted) {
                const path = try script.add_text(gpa, argument(args, 1));
                break :paste .{ .paste = .{ .text = path, .from_file = true } };
            }
            const text = try script.add_text(gpa, argument(args, 0));
            break :paste .{ .paste = .{ .text = text, .from_file = false } };
        },
        .agent => .{ .agent = .{
            .session = try script.add_text(gpa, session_word),
            .event = try agent.decode_line(&script.events, gpa, after),
        } },
        .@"agent-bg" => bg: {
            const json_at = std.mem.findScalar(u8, after, '{') orelse return error.BadArgument;
            const word = std.mem.trim(u8, after[0..json_at], " \t\"");
            if (word.len == 0) return error.BadArgument;
            break :bg .{ .agent_bg = .{
                .session = try script.add_text(gpa, word),
                .event = try agent.decode_line(&script.events, gpa, after[json_at..]),
            } };
        },
        .@"agent-file" => file: {
            const path = argument(args, 0);
            const data = read_source(parser.io, parser.arena, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    parser.diagnostics.set(0, "cannot read", path);
                    return error.IncludeFailed;
                },
            };
            const start: u32 = @intCast(script.events.len());
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
                _ = try agent.decode_line(&script.events, gpa, line);
            }
            const count: u32 = @intCast(script.events.len() - start);
            break :file .{ .agent_file = .{ .start = start, .len = count } };
        },
        .@"agent-fail" => .{ .agent_fail = .{
            .command = try agent.command_type_of(argument(args, 0)),
            .message = try script.add_text(gpa, argument(args, 1)),
        } },
        .@"diff-fail" => .{ .diff_fail = try script.add_text(gpa, argument(args, 0)) },
        .@"agent-exit" => .{ .agent_exit = .{
            .session = try script.add_text(gpa, session_word),
            .code = try number_or(i32, args, 0, 0),
            .stderr = try script.add_text(gpa, argument(args, 1)),
        } },
        .@"agent-start" => .agent_start,
        .@"agent-expect" => {
            // The time is optional also before the text.
            const timed = args.len > 1 and !args[1].quoted;
            const has_at: usize = if (timed) 2 else 1;
            const has = argument(args, has_at);
            const equal = has.len > 0 and has[0] == '=';
            return .{ .agent_expect = .{
                .command = try agent.command_type_of(argument(args, 0)),
                .timeout_ms = if (timed) try number_of(u32, args[1].text) else WAIT_MS,
                .has = try script.add_text(gpa, if (equal) has[1..] else has),
                .match = if (equal) .equal else .contains,
            } };
        },
        .@"agent-expect-not" => .{
            .agent_expect_not = try agent.command_type_of(argument(args, 0)),
        },
        .idle => .{ .idle = try number_or(u32, args, 0, IDLE_MS) },
        .@"client-state" => .client_state,
        .@"place-watch" => .{ .place_watch = .{
            .needle = try script.add_text(gpa, argument(args, 0)),
            .tolerance = try number_or(f32, args, 1, PLACE_TOLERANCE),
        } },
        .@"place-end" => .{ .place_end = try script.add_text(gpa, argument(args, 0)) },
        .@"expect-alerts" => .{ .expect_alerts = try number_of(u32, argument(args, 0)) },
        .@"refuse-items" => .{ .refuse_items = try number_of(u32, argument(args, 0)) },
        .@"agent-sent" => .agent_sent,
        .clip => .clip,
        .advance => .{ .advance = try number_of(u32, argument(args, 0)) },
        .@"disk-free" => .{ .disk_free = try number_of(u32, argument(args, 0)) },
        .@"fake-model" => model: {
            if (args.len != 2) return error.BadArgument;
            break :model .{ .fake_model = .{
                .provider = try script.add_text(gpa, args[0].text),
                .model = try script.add_text(gpa, args[1].text),
            } };
        },
        .folder => .{ .folder = switch (args.len) {
            0 => null,
            1 => try script.add_text(gpa, args[0].text),
            else => return error.BadArgument,
        } },
        .drop => drop: {
            if (args.len == 0) return error.BadArgument;
            const start: u32 = @intCast(script.spans.items.len);
            for (args) |token| try script.spans.append(gpa, try script.add_text(gpa, token.text));
            break :drop .{ .drop = .{ .start = start, .len = @intCast(args.len) } };
        },
        .@"usage-host" => .{ .usage_host = .{
            .unix_ms = try number_of(i64, argument(args, 0)),
            .methods = try script.add_text(gpa, argument(args, 1)),
        } },
        .@"usage-reply" => .{ .usage_reply = try script.add_text(gpa, argument(args, 0)) },
        .@"profile-reply" => .{ .profile_reply = try script.add_text(gpa, argument(args, 0)) },
        .@"expect-usage-meter" => .{ .expect_usage_meter = .{
            .used = try number_of(u8, argument(args, 0)),
            .tick = try number_of(u8, argument(args, 1)),
        } },
        .@"audit-frame", .audit_frame => .audit_frame,
        .@"audit-hover-sweep" => .{ .audit_hover_sweep = try number_or(u32, args, 0, 96) },
        .@"audit-matrix" => .{ .audit_matrix = try number_or(u32, args, 0, 48) },
        .@"expect-layout" => .{ .expect_layout = if (args.len == 0)
            .frame
        else if (args.len == 1 and std.mem.eql(u8, args[0].text, "sizes"))
            .sizes
        else
            return error.BadArgument },
        .@"expect-focus" => .{
            .expect_focus = try role_of(parser, argument(args, 0)) orelse
                return error.BadArgument,
        },
        .@"expect-value" => value: {
            if (args.len != 2) return error.BadArgument;
            break :value .{ .expect_value = .{
                .target = try role_of(parser, args[0].text) orelse return error.BadArgument,
                .value = try script.add_text(gpa, args[1].text),
            } };
        },
        .@"expect-tab-walk" => walk: {
            script.roles = true;
            break :walk .{ .expect_tab_walk = try number_or(u32, args, 0, 1) };
        },
        .@"dump-roles" => roles: {
            script.roles = true;
            break :roles .{ .dump_roles = try script.add_text(gpa, argument(args, 0)) };
        },
        .ime => .{ .ime = .{
            .text = try script.add_text(gpa, argument(args, 0)),
            .cursor = if (args.len > 1) try number_of(u32, args[1].text) else null,
        } },
        .@"ime-commit" => .{ .ime_commit = try script.add_text(gpa, argument(args, 0)) },
        .@"ime-cancel" => .ime_cancel,
        .@"expect-ime" => .{ .expect_ime = try target_of(parser, argument(args, 0)) },
        .@"expect-notdef" => .{ .expect_notdef = try number_or(u32, args, 0, 0) },
        .@"host-build" => .{ .host_build = try script.add_text(gpa, argument(args, 0)) },
        .window => .{
            .window = std.meta.stringToEnum(WindowAction, argument(args, 0)) orelse
                return error.BadArgument,
        },
        .mic => .{ .mic = try script.add_text(gpa, argument(args, 0)) },
        .@"agent-oracle" => oracle: {
            if (args.len > 3) return error.BadArgument;
            const session = if (args.len >= 1)
                try script.add_text(gpa, args[0].text)
            else
                Span.empty;
            const title = if (args.len >= 2)
                try script.add_text(gpa, args[1].text)
            else
                Span.empty;
            const desc = if (args.len >= 3)
                try script.add_text(gpa, args[2].text)
            else
                Span.empty;
            break :oracle .{ .agent_oracle = .{
                .session = session,
                .title = title,
                .description = desc,
            } };
        },
        .@"oracle-ready" => .{ .oracle_ready = try number_or(u32, args, 0, WAIT_MS) },
        inline .@"stats-reset",
        .mem,
        .die,
        .reload,
        .@"tabs-native",
        .@"host-wire",
        => |tag| .{ .unsupported = @field(Unsupported, @tagName(tag)) },
    };
}

test "headless: expect-fill rejects extra arguments and non-finite coordinates" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    for ([_][]const u8{ "1 2 #abcdef extra", "nan 2 #abcdef", "1 inf #abcdef" }) |args| {
        const source = try gpa.print("expect-fill {s}", .{args});
        defer gpa.free(source);
        if (parse(gpa, std.testing.io, source, "", &diagnostics)) |value| {
            var script = value;
            script.deinit(gpa);
            return error.ExpectedBadArgument;
        } else |err| try std.testing.expectEqual(error.BadArgument, err);
    }
}

test "headless: a key word is its key and its modifiers" {
    try std.testing.expectEqual(KeySpec{ .key = .enter }, try parse_key("enter"));
    try std.testing.expectEqual(KeySpec{ .key = .enter }, try parse_key("Return"));
    const cmd_a = try parse_key("cmd+a");
    try std.testing.expectEqual(Key.char, cmd_a.key);
    try std.testing.expectEqual('a', cmd_a.char);
    try std.testing.expect(cmd_a.mods.cmd and !cmd_a.mods.shift);
    const shifted = try parse_key("ctrl+shift+Tab");
    try std.testing.expectEqual(Key.tab, shifted.key);
    try std.testing.expect(shifted.mods.ctrl and shifted.mods.shift);
    try std.testing.expectEqual(' ', (try parse_key("space")).char);
    try std.testing.expectEqual('[', (try parse_key("[")).char);
    try std.testing.expectError(error.UnknownKey, parse_key("hyper+a"));
    try std.testing.expectError(error.UnknownKey, parse_key("pageup"));
    try std.testing.expectError(error.UnknownKey, parse_key(""));
    try std.testing.expectEqual(Mods{ .cmd = true, .alt = true }, parse_modifiers("cmd+opt").?);
    try std.testing.expectEqual(null, parse_modifiers("x"));
}

test "headless: an icon word is its icon; an unknown name is an error" {
    try std.testing.expectEqual(IconId.oct_gear, (try parse_icon("<Oct_Gear>")).?);
    try std.testing.expectEqual(IconId.x, (try parse_icon("<X>")).?);
    try std.testing.expectEqual(null, try parse_icon("Main"));
    try std.testing.expectEqual(null, try parse_icon("<a b>"));
    try std.testing.expectError(error.UnknownIcon, parse_icon("<Nope>"));
    var buffer: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{IconId.trash_2});
    try std.testing.expectEqualStrings("<Trash_2>", w.buffered());
}

test "headless: lines decode into commands with typed arguments" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source =
        \\# a comment
        \\size 1400 900
        \\wait "Send a prompt" 2000
        \\wait "Ready" #2
        \\wait 500
        \\click "=Subagents" #2 cmd
        \\click 10 20
        \\click "<Oct_Gear>"
        \\key cmd+a enter
        \\type "a\"b\nc"
        \\expect-not "Busy" #3
        \\expect "x" # not a count
        \\shot out.png 0 0 100 50 scale 2
        \\paste file notes.txt
        \\agent-expect prompt 3000 "hi"
        \\quit
    ;
    var script = try parse(gpa, std.testing.io, source, "", &diagnostics);
    defer script.deinit(gpa);
    const commands = script.entries.items(.command);
    const lines = script.entries.items(.line);
    try std.testing.expectEqual(15, script.len());
    try std.testing.expectEqual(2, lines[0]);
    try std.testing.expectEqual(@as(?f32, 1400), commands[0].size.width);
    const wait = commands[1].wait_text;
    try std.testing.expectEqualStrings("Send a prompt", script.text(wait.target.text));
    try std.testing.expectEqual(2000, wait.timeout_ms);
    try std.testing.expectEqual(2, commands[2].wait_text.count);
    try std.testing.expectEqual(WAIT_MS, commands[2].wait_text.timeout_ms);
    try std.testing.expectEqual(500, commands[3].wait_ms);
    const click = commands[4].pointer;
    try std.testing.expectEqual(PointerAction.click, click.action);
    try std.testing.expectEqualStrings("Subagents", script.text(click.at.target.exact));
    try std.testing.expectEqual(2, click.at.nth);
    try std.testing.expect(click.mods.cmd);
    try std.testing.expectEqual(Point{ .x = 10, .y = 20 }, commands[5].pointer.at.target.point);
    try std.testing.expectEqual(IconId.oct_gear, commands[6].pointer.at.target.icon);
    const keys = commands[7].key.keys;
    try std.testing.expectEqual(2, keys.len);
    try std.testing.expectEqual(Key.enter, script.keys.items[keys.start + 1].key);
    try std.testing.expectEqualStrings("a\"b\nc", script.text(commands[8].type));
    try std.testing.expectEqual(@as(?u16, 3), commands[9].expect_not.count);
    try std.testing.expectEqual(@as(?u16, null), commands[10].expect.count);
    const shot = commands[11].shot;
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 100, .height = 50 }, shot.area.?);
    try std.testing.expectEqual(2, shot.scale);
    try std.testing.expect(commands[12].paste.from_file);
    const expect_sent = commands[13].agent_expect;
    try std.testing.expectEqual(agent.CommandType.prompt, expect_sent.command);
    try std.testing.expectEqual(3000, expect_sent.timeout_ms);
    try std.testing.expectEqualStrings("hi", script.text(expect_sent.has));
    try std.testing.expectEqual(Command.quit, commands[14]);
}

test "headless: def and call replace the arguments; the lines take the call's line" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source =
        \\def greet
        \\type "$1"
        \\key $2
        \\end
        \\call greet "hello there" enter
        \\call greet "x"
    ;
    var script = try parse(gpa, std.testing.io, source, "", &diagnostics);
    defer script.deinit(gpa);
    const commands = script.entries.items(.command);
    try std.testing.expectEqual(4, script.len());
    try std.testing.expectEqualStrings("hello there", script.text(commands[0].type));
    try std.testing.expectEqual(5, script.entries.items(.line)[1]);
    try std.testing.expectEqual(Key.enter, script.keys.items[commands[1].key.keys.start].key);
    try std.testing.expectEqual(6, script.entries.items(.line)[2]);
    // A missing argument is empty: `key` with no keys.
    try std.testing.expectEqual(0, commands[3].key.keys.len);
}

test "headless: an unknown word, an unclosed quote and a missing def fail with their line" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { source: []const u8, err: Error, line: u32 }{
        .{ .source = "wait 1\nfrobnicate x", .err = error.UnknownCommand, .line = 2 },
        .{ .source = "type \"open", .err = error.UnclosedQuote, .line = 1 },
        .{ .source = "\n\ncall nothing", .err = error.NoDef, .line = 3 },
        .{ .source = "def a\nwait 1", .err = error.DefNoEnd, .line = 0 },
        .{ .source = "key hyper+q", .err = error.UnknownKey, .line = 1 },
        .{ .source = "click \"<Nope>\"", .err = error.UnknownIcon, .line = 1 },
        .{ .source = "agent-expect launch", .err = error.UnknownCommandType, .line = 1 },
        .{ .source = "wait-x 1", .err = error.UnknownCommand, .line = 1 },
        .{ .source = "click@a 1 2", .err = error.UnknownCommand, .line = 1 },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        const result = parse(gpa, std.testing.io, case.source, "", &diagnostics);
        try std.testing.expectError(case.err, result);
        try std.testing.expectEqual(case.line, diagnostics.line);
    }
}

test "headless: a def that calls itself stops at the nesting limit" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source = "def loop\ncall loop\nend\ncall loop";
    const result = parse(gpa, std.testing.io, source, "", &diagnostics);
    try std.testing.expectError(error.NestTooDeep, result);
}

test "headless: a lone # is a comment, #2 a count; agent-expect takes a text without a time" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source =
        \\wait "a" # a comment "b"
        \\agent-expect prompt "hi"
        \\agent-expect bash 300 "ls"
        \\click "x" #2
        \\agent-expect abort "={\"type\":\"abort\"}"
    ;
    var script = try parse(gpa, std.testing.io, source, "", &diagnostics);
    defer script.deinit(gpa);
    const commands = script.entries.items(.command);
    try std.testing.expectEqual(5, commands.len);
    try std.testing.expectEqualStrings("a", script.text(commands[0].wait_text.target.text));
    try std.testing.expectEqual(WAIT_MS, commands[1].agent_expect.timeout_ms);
    try std.testing.expectEqualStrings("hi", script.text(commands[1].agent_expect.has));
    try std.testing.expectEqual(300, commands[2].agent_expect.timeout_ms);
    try std.testing.expectEqualStrings("ls", script.text(commands[2].agent_expect.has));
    try std.testing.expectEqual(.contains, commands[2].agent_expect.match);
    try std.testing.expectEqual(2, commands[3].pointer.at.nth);
    // The `=` mode is decoded here: the run compares the rest of the text with the whole line.
    try std.testing.expectEqual(.equal, commands[4].agent_expect.match);
    const has = script.text(commands[4].agent_expect.has);
    try std.testing.expectEqualStrings("{\"type\":\"abort\"}", has);
}

test "headless: a command this GUI lacks parses, so the run fails on its line with its name" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source =
        \\reload
        \\host-wire other
        \\stats-reset
        \\tabs-native
    ;
    var script = try parse(gpa, std.testing.io, source, "", &diagnostics);
    defer script.deinit(gpa);
    const commands = script.entries.items(.command);
    const expected = [_]Unsupported{ .reload, .@"host-wire", .@"stats-reset", .@"tabs-native" };
    try std.testing.expectEqual(expected.len, commands.len);
    for (expected, commands) |word, command| try std.testing.expectEqual(word, command.unsupported);
}

test "headless: advance, disk-free, fake-model, drop, notdef, host-build and window decode" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source =
        \\advance 1500
        \\fake-model anthropic claude-opus-5-5
        \\drop a.png "b c.png"
        \\expect-notdef
        \\expect-notdef 2
        \\host-build stale-build
        \\host-build
        \\window blur
        \\window close
        \\disk-free 14
    ;
    var script = try parse(gpa, std.testing.io, source, "", &diagnostics);
    defer script.deinit(gpa);
    const commands = script.entries.items(.command);
    try std.testing.expectEqual(10, commands.len);
    try std.testing.expectEqual(1500, commands[0].advance);
    try std.testing.expectEqualStrings("anthropic", script.text(commands[1].fake_model.provider));
    const model = commands[1].fake_model.model;
    try std.testing.expectEqualStrings("claude-opus-5-5", script.text(model));
    const dropped = commands[2].drop;
    try std.testing.expectEqual(2, dropped.len);
    const paths = script.spans.items[dropped.start..][0..dropped.len];
    try std.testing.expectEqualStrings("a.png", script.text(paths[0]));
    try std.testing.expectEqualStrings("b c.png", script.text(paths[1]));
    // No count: no box at all.
    try std.testing.expectEqual(0, commands[3].expect_notdef);
    try std.testing.expectEqual(2, commands[4].expect_notdef);
    try std.testing.expectEqualStrings("stale-build", script.text(commands[5].host_build));
    // No id: the app's real build again.
    try std.testing.expectEqual(0, commands[6].host_build.len);
    try std.testing.expectEqual(WindowAction.blur, commands[7].window);
    try std.testing.expectEqual(WindowAction.close, commands[8].window);
    try std.testing.expectEqual(14, commands[9].disk_free);
}

test "headless: wait-session takes the session's id ending and an optional time" {
    const gpa = std.testing.allocator;
    var diagnostics: Diagnostics = .{};
    const source = "wait-session aaa 3000\nwait-session bbb";
    var script = try parse(gpa, std.testing.io, source, "", &diagnostics);
    defer script.deinit(gpa);
    const commands = script.entries.items(.command);
    try std.testing.expectEqual(2, commands.len);
    try std.testing.expectEqualStrings("aaa", script.text(commands[0].wait_session.session));
    try std.testing.expectEqual(3000, commands[0].wait_session.timeout_ms);
    try std.testing.expectEqualStrings("bbb", script.text(commands[1].wait_session.session));
    try std.testing.expectEqual(WAIT_MS, commands[1].wait_session.timeout_ms);
}

test "headless: the new commands refuse a missing or unknown argument" {
    const gpa = std.testing.allocator;
    const sources = [_][]const u8{
        "advance",
        "advance -5",
        "disk-free",
        "disk-free low",
        "fake-model anthropic",
        "drop",
        "expect-notdef many",
        "window minimize",
        "window",
        "wait-session",
        "wait-session aaa soon",
    };
    for (sources) |source| {
        var diagnostics: Diagnostics = .{};
        const parsed = parse(gpa, std.testing.io, source, "", &diagnostics);
        try std.testing.expectError(error.BadArgument, parsed);
    }
}

test {
    _ = agent;
}
