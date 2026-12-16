//! VT500 / ANSI escape sequence state machine (Paul Williams table) for TUI input parsing
//! and the in-memory VT terminal model.

const std = @import("std");

pub const MAX_PARAMS: usize = 32;
pub const MAX_INTERMEDIATES: usize = 4;

pub const CSI = struct {
    intermediates: []const u8,
    params: []const u16,
    /// Bit `i` is 1 when `params[i]` was followed by `:` (subparameter separator) instead of `;`.
    params_sep: u32 = 0,
    final: u8,
};

pub const Esc = struct {
    intermediates: []const u8,
    final: u8,
};

pub const Action = union(enum) {
    print: u8,
    execute: u8,
    esc_dispatch: Esc,
    csi_dispatch: CSI,
    osc_start,
    osc_put: u8,
    osc_end,
    dcs_hook: CSI,
    dcs_put: u8,
    dcs_unhook,
};

pub const Parser = struct {
    state: State = .ground,
    params: [MAX_PARAMS]u16 = @splat(0),
    params_len: u8 = 0,
    params_sep: u32 = 0,
    param_acc: u16 = 0,
    param_has_digits: bool = false,
    intermediates: [MAX_INTERMEDIATES]u8 = @splat(0),
    intermediates_len: u8 = 0,

    pub const State = enum {
        ground,
        escape,
        escape_intermediate,
        csi_entry,
        csi_param,
        csi_intermediate,
        csi_ignore,
        dcs_entry,
        dcs_param,
        dcs_intermediate,
        dcs_passthrough,
        dcs_ignore,
        osc_string,
        sos_pm_apc_string,
    };

    pub fn init() Parser {
        return .{};
    }

    pub fn deinit(_: *Parser) void {}

    fn clear(p: *Parser) void {
        p.params_len = 0;
        p.params_sep = 0;
        p.param_acc = 0;
        p.param_has_digits = false;
        p.intermediates_len = 0;
    }

    fn collect(p: *Parser, byte: u8) void {
        if (p.intermediates_len < MAX_INTERMEDIATES) {
            p.intermediates[p.intermediates_len] = byte;
            p.intermediates_len += 1;
        }
    }

    fn push_param(p: *Parser, is_subparam: bool) void {
        if (p.params_len < MAX_PARAMS) {
            const idx = p.params_len;
            p.params[idx] = p.param_acc;
            if (is_subparam and idx < 32) {
                p.params_sep |= (@as(u32, 1) << @intCast(idx));
            }
            p.params_len += 1;
        }
        p.param_acc = 0;
        p.param_has_digits = false;
    }

    fn finish_params(p: *Parser) void {
        if (p.param_has_digits or p.params_len > 0) {
            p.push_param(false);
        }
    }

    fn csi_value(p: *Parser, final: u8) CSI {
        return .{
            .intermediates = p.intermediates[0..p.intermediates_len],
            .params = p.params[0..p.params_len],
            .params_sep = p.params_sep,
            .final = final,
        };
    }

    /// Advances the state machine by one byte, returning up to two actions (for state exit + entry).
    pub fn next(p: *Parser, byte: u8) [2]?Action {
        var out: [2]?Action = .{ null, null };
        var n: usize = 0;

        // Anywhere transitions (VT500 spec): CAN/SUB abort to ground; ESC enters escape.
        if (byte == 0x18 or byte == 0x1A) {
            if (p.state == .osc_string) {
                out[n] = .osc_end;
                n += 1;
            } else if (p.state == .dcs_passthrough) {
                out[n] = .dcs_unhook;
                n += 1;
            }
            p.state = .ground;
            p.clear();
            out[n] = .{ .execute = byte };
            return out;
        }
        if (byte == 0x1B) {
            if (p.state == .osc_string) {
                out[n] = .osc_end;
                n += 1;
            } else if (p.state == .dcs_passthrough) {
                out[n] = .dcs_unhook;
                n += 1;
            }
            p.clear();
            p.state = .escape;
            return out;
        }

        switch (p.state) {
            .ground => {
                if (byte < 0x20 or byte == 0x7F) {
                    if (byte != 0x7F) out[0] = .{ .execute = byte };
                } else {
                    out[0] = .{ .print = byte };
                }
            },
            .escape => {
                if (byte < 0x20) {
                    out[0] = .{ .execute = byte };
                } else if (byte <= 0x2F) {
                    p.collect(byte);
                    p.state = .escape_intermediate;
                } else if (byte == '[') {
                    p.clear();
                    p.state = .csi_entry;
                } else if (byte == 'P') {
                    p.clear();
                    p.state = .dcs_entry;
                } else if (byte == ']') {
                    p.clear();
                    p.state = .osc_string;
                    out[0] = .osc_start;
                } else if (byte == 'X' or byte == '^' or byte == '_') {
                    p.clear();
                    p.state = .sos_pm_apc_string;
                } else if (byte == 0x7F) {
                    // ignore
                } else {
                    p.state = .ground;
                    out[0] = .{ .esc_dispatch = .{
                        .intermediates = p.intermediates[0..p.intermediates_len],
                        .final = byte,
                    } };
                }
            },
            .escape_intermediate => {
                if (byte < 0x20) {
                    out[0] = .{ .execute = byte };
                } else if (byte <= 0x2F) {
                    p.collect(byte);
                } else if (byte == 0x7F) {
                    // ignore
                } else {
                    p.state = .ground;
                    out[0] = .{ .esc_dispatch = .{
                        .intermediates = p.intermediates[0..p.intermediates_len],
                        .final = byte,
                    } };
                }
            },
            .csi_entry => {
                if (byte < 0x20) {
                    out[0] = .{ .execute = byte };
                } else if (byte <= 0x2F) {
                    p.collect(byte);
                    p.state = .csi_intermediate;
                } else if (byte >= '0' and byte <= '9') {
                    p.param_acc = byte - '0';
                    p.param_has_digits = true;
                    p.state = .csi_param;
                } else if (byte == ';' or byte == ':') {
                    p.push_param(byte == ':');
                    p.state = .csi_param;
                } else if (byte >= '<' and byte <= '?') {
                    p.collect(byte);
                    p.state = .csi_param;
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.state = .ground;
                    out[0] = .{ .csi_dispatch = p.csi_value(byte) };
                } else if (byte != 0x7F) {
                    p.state = .csi_ignore;
                }
            },
            .csi_param => {
                if (byte < 0x20) {
                    out[0] = .{ .execute = byte };
                } else if (byte <= 0x2F) {
                    p.finish_params();
                    p.collect(byte);
                    p.state = .csi_intermediate;
                } else if (byte >= '0' and byte <= '9') {
                    p.param_acc = p.param_acc *| 10 +| (byte - '0');
                    p.param_has_digits = true;
                } else if (byte == ';' or byte == ':') {
                    p.push_param(byte == ':');
                } else if (byte >= '<' and byte <= '?') {
                    p.state = .csi_ignore;
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.finish_params();
                    p.state = .ground;
                    out[0] = .{ .csi_dispatch = p.csi_value(byte) };
                } else if (byte != 0x7F) {
                    p.state = .csi_ignore;
                }
            },
            .csi_intermediate => {
                if (byte < 0x20) {
                    out[0] = .{ .execute = byte };
                } else if (byte <= 0x2F) {
                    p.collect(byte);
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.state = .ground;
                    out[0] = .{ .csi_dispatch = p.csi_value(byte) };
                } else if (byte != 0x7F) {
                    p.state = .csi_ignore;
                }
            },
            .csi_ignore => {
                if (byte < 0x20) {
                    out[0] = .{ .execute = byte };
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.state = .ground;
                }
            },
            .dcs_entry => {
                if (byte < 0x20 or byte == 0x7F) {
                    // ignore
                } else if (byte <= 0x2F) {
                    p.collect(byte);
                    p.state = .dcs_intermediate;
                } else if (byte >= '0' and byte <= '9') {
                    p.param_acc = byte - '0';
                    p.param_has_digits = true;
                    p.state = .dcs_param;
                } else if (byte == ';' or byte == ':') {
                    p.push_param(byte == ':');
                    p.state = .dcs_param;
                } else if (byte >= '<' and byte <= '?') {
                    p.collect(byte);
                    p.state = .dcs_param;
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.state = .dcs_passthrough;
                    out[0] = .{ .dcs_hook = p.csi_value(byte) };
                } else {
                    p.state = .dcs_ignore;
                }
            },
            .dcs_param => {
                if (byte < 0x20 or byte == 0x7F) {
                    // ignore
                } else if (byte <= 0x2F) {
                    p.finish_params();
                    p.collect(byte);
                    p.state = .dcs_intermediate;
                } else if (byte >= '0' and byte <= '9') {
                    p.param_acc = p.param_acc *| 10 +| (byte - '0');
                    p.param_has_digits = true;
                } else if (byte == ';' or byte == ':') {
                    p.push_param(byte == ':');
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.finish_params();
                    p.state = .dcs_passthrough;
                    out[0] = .{ .dcs_hook = p.csi_value(byte) };
                } else {
                    p.state = .dcs_ignore;
                }
            },
            .dcs_intermediate => {
                if (byte < 0x20 or byte == 0x7F) {
                    // ignore
                } else if (byte <= 0x2F) {
                    p.collect(byte);
                } else if (byte >= 0x40 and byte <= 0x7E) {
                    p.state = .dcs_passthrough;
                    out[0] = .{ .dcs_hook = p.csi_value(byte) };
                } else {
                    p.state = .dcs_ignore;
                }
            },
            .dcs_passthrough => {
                if (byte != 0x7F) out[0] = .{ .dcs_put = byte };
            },
            .dcs_ignore => {},
            .osc_string => {
                if (byte == 0x07) {
                    p.state = .ground;
                    out[0] = .osc_end;
                } else if (byte >= 0x20) {
                    out[0] = .{ .osc_put = byte };
                }
            },
            .sos_pm_apc_string => {},
        }
        return out;
    }
};

test "parser: CSI with private prefix, params, and intermediate" {
    var p = Parser.init();
    defer p.deinit();
    const seq = "\x1b[?2026;1$y";
    var got: ?CSI = null;
    for (seq) |b| {
        for (p.next(b)) |maybe| {
            if (maybe) |a| switch (a) {
                .csi_dispatch => |c| got = c,
                else => {},
            };
        }
    }
    const c = got.?;
    try std.testing.expectEqual(@as(u8, 'y'), c.final);
    try std.testing.expectEqualStrings("?$", c.intermediates);
    try std.testing.expectEqualSlices(u16, &.{ 2026, 1 }, c.params);
}
