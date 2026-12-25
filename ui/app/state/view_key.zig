//! Hash the named inputs of one retained row. Never hash a slice address or struct padding.
const std = @import("std");

pub const Title = struct {
    project: []const u8,
    project_place: []const u8 = "",
    project_root: []const u8 = "",
    project_branch: []const u8 = "",
    session: []const u8,
    open: bool,
    can_pick: bool,
    left: bool,
    right: bool,
    subagents: bool,
    subagent: []const u8,
    subagent_active: bool,
    btw_active: bool = false,
    menu_kind: u8 = 0,
    session_menu_open: bool = false,
    inset: f32 = 0,
    find_open: bool = false,
    workflows_open: bool = false,
    wide_actions: bool = false,
    can_back: bool = false,
    can_forward: bool = false,
};

pub const Toolbar = struct {
    source: []const u8,
    source_max: f32,
    width: f32,
    pane_width: f32,
    /// The head branch's box: it shrinks in a narrow pane.
    head_width: f32,
    narrow: bool,
    head: []const u8,
    base: []const u8,
    has_files: bool,
    added: u64,
    deleted: u64,
    controls: [6]bool,
    tests_present: bool,
    compact: bool,
    measured: bool,
    /// Refresh spins: a load waits. The time below is 0 both ways when the clock reads 0.
    loading: bool,
    /// The time while Refresh spins: each frame draws its next step.
    spin_ms: u64,
};

pub const ToolbarMeasure = struct {
    unit: u8,
    line: f32,
    density: f32,
    has_files: bool,
    added: u64,
    deleted: u64,
    tests_present: bool,
    has_branches: bool,
    base: []const u8,
    narrow: bool,
};

pub const Composer = struct {
    width: f32,
    model: []const u8,
    mode: ?u8,
    sandbox: ?u8,
    thinking: []const u8,
    running: bool,
    has_text: bool,
    access_text: []const u8 = "",
    access_color: u8 = 0,
};

pub const Search = struct { width: f32, active_only: bool };
pub const Key = union(enum) {
    title: Title,
    toolbar: Toolbar,
    toolbar_measure: ToolbarMeasure,
    composer: Composer,
    search: Search,
};

pub fn hash(key: Key) u64 {
    var state = std.hash.Wyhash.init(0);
    switch (key) {
        inline else => |fields| {
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
                const field = @field(fields, name);
                switch (@TypeOf(field)) {
                    []const u8 => {
                        std.hash.autoHash(&state, field.len);
                        state.update(field);
                    },
                    f32 => std.hash.autoHash(&state, @as(u32, @bitCast(field))),
                    else => std.hash.autoHash(&state, field),
                }
            }
        },
    }
    return state.final();
}
