//! Native zero-allocation structured fx2 / TOON output parser and Titan renderer for
//! Workbench v2 Codemode cards: scalar KV pills (`[ok ✓ true]`, `[edits 1]`), structured tables
//! (`name[N]{cols}:`), `=== section ===` headers, and the dark inner `trace / net / verified` box.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const elements = @import("ymui").elements;
const themes = @import("ymui").themes;
const ScriptCard = @import("script_card.zig");

const Context = context.Context;
const Error = context.Error;
const ColorToken = command.ColorToken;
const div = elements.div;

pub const KV_MAX = 24;
pub const TRACE_MAX = 24;
pub const TABLES_MAX = 4;
pub const COLS_MAX = 10;
pub const ROWS_MAX = 16;

pub const KvPair = struct {
    key: []const u8,
    val: []const u8,
};

pub const TraceRow = struct {
    line: []const u8,
    call: []const u8,
    outcome: []const u8,
    effect: []const u8,
};

pub const TableRow = struct {
    cells: [COLS_MAX][]const u8 = @splat(""),
    cell_count: u8 = 0,
};

pub const Table = struct {
    title: []const u8 = "",
    total: u32 = 0,
    cols: [COLS_MAX][]const u8 = @splat(""),
    col_count: u8 = 0,
    rows: [ROWS_MAX]TableRow = undefined,
    row_count: u8 = 0,
    truncated: bool = false,
};

pub const Parsed = struct {
    kvs: [KV_MAX]KvPair = undefined,
    kv_count: u8 = 0,
    tables: [TABLES_MAX]Table = undefined,
    table_count: u8 = 0,
    traces: [TRACE_MAX]TraceRow = undefined,
    trace_count: u8 = 0,
    net: []const u8 = "",
    verified: []const u8 = "",
    has_unstructured: bool = false,

    pub fn has_structure(self: *const Parsed) bool {
        return self.kv_count > 0 or self.table_count > 0 or
            self.trace_count > 0 or self.net.len > 0 or self.verified.len > 0;
    }

    pub fn is_ok(self: *const Parsed) ?bool {
        for (self.kvs[0..self.kv_count]) |kv| {
            if (std.mem.eql(u8, kv.key, "ok")) {
                if (std.mem.eql(u8, kv.val, "true")) return true;
                if (std.mem.eql(u8, kv.val, "false")) return false;
            }
        }
        for (self.traces[0..self.trace_count]) |tr| {
            if (std.mem.eql(u8, tr.outcome, "err") or
                std.mem.eql(u8, tr.outcome, "error") or
                std.mem.eql(u8, tr.outcome, "failed")) return false;
        }
        if (self.trace_count > 0) return true;
        return null;
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn unquote(s: []const u8) []const u8 {
    const t = trim(s);
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') return t[1 .. t.len - 1];
    return t;
}

/// Splits a CSV line respecting double quotes into up to `max_cols` slices.
fn split_csv(line: []const u8, out: [][]const u8) u8 {
    var count: usize = 0;
    var i: usize = 0;
    const n = line.len;
    while (i <= n and count < out.len) {
        if (count + 1 == out.len) {
            out[count] = unquote(line[i..]);
            count += 1;
            break;
        }
        const start = i;
        var in_quotes = false;
        while (i < n) : (i += 1) {
            const c = line[i];
            if (c == '"') {
                in_quotes = !in_quotes;
            } else if (c == ',' and !in_quotes) {
                break;
            }
        }
        out[count] = unquote(line[start..i]);
        count += 1;
        if (i >= n) break;
        i += 1;
    }
    return @intCast(count);
}

/// Parses a table header line like `trace[3]{line,call,outcome,effect:raw}:` or `[12]{a,b}:`.
const TableHeader = struct {
    name: []const u8,
    total: u32,
    cols_raw: []const u8,
};

fn parse_table_header(line: []const u8) ?TableHeader {
    const t = trim(line);
    if (t.len < 6 or t[t.len - 1] != ':') return null;
    const lb = std.mem.findScalar(u8, t, '[') orelse return null;
    const rb = std.mem.findScalarPos(u8, t, lb + 1, ']') orelse return null;
    if (rb + 1 >= t.len or t[rb + 1] != '{') return null;
    const rc = std.mem.findScalarPos(u8, t, rb + 2, '}') orelse return null;
    if (rc + 1 != t.len - 1) return null;
    const total = std.fmt.parseInt(u32, t[lb + 1 .. rb], 10) catch return null;
    return .{
        .name = trim(t[0..lb]),
        .total = total,
        .cols_raw = t[rb + 2 .. rc],
    };
}

fn is_ident_key(s: []const u8) bool {
    if (s.len == 0 or s.len > 40) return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    }
    return true;
}

/// Parses Ymir fx2 / TOON output into zero-allocation structured KV pills, tables, and
/// `trace / net / verified` receipts.
pub fn parse(raw: []const u8) Parsed {
    var out: Parsed = .{};
    var it = std.mem.splitScalar(u8, raw, '\n');
    var pending_section: []const u8 = "";
    var active_table: ?usize = null;
    var active_trace = false;

    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = trim(line);
        if (trimmed.len == 0) {
            active_table = null;
            active_trace = false;
            continue;
        }
        const indented = line.len >= 2 and (line[0] == ' ' or line[0] == '\t');
        if (active_trace and indented) {
            if (out.trace_count < TRACE_MAX) {
                var cells: [4][]const u8 = @splat("");
                const got = split_csv(trimmed, &cells);
                if (got >= 3) {
                    out.traces[out.trace_count] = .{
                        .line = cells[0],
                        .call = cells[1],
                        .outcome = cells[2],
                        .effect = cells[3],
                    };
                    out.trace_count += 1;
                }
            }
            continue;
        }
        if (active_table) |tidx| {
            if (indented) {
                var tbl = &out.tables[tidx];
                if (tbl.row_count < ROWS_MAX) {
                    var row: TableRow = .{};
                    const cap = @min(@as(usize, tbl.col_count), COLS_MAX);
                    row.cell_count = split_csv(trimmed, row.cells[0..cap]);
                    tbl.rows[tbl.row_count] = row;
                    tbl.row_count += 1;
                } else {
                    tbl.truncated = true;
                }
                continue;
            }
            active_table = null;
        }
        active_trace = false;

        // `=== section ===`
        if (std.mem.startsWith(u8, trimmed, "=== ") and std.mem.endsWith(u8, trimmed, " ===")) {
            pending_section = trim(trimmed[4 .. trimmed.len - 4]);
            continue;
        }
        // `net: ...` / `verified: ...`
        if (std.mem.startsWith(u8, trimmed, "net:")) {
            out.net = trim(trimmed[4..]);
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "verified:")) {
            out.verified = trim(trimmed[9..]);
            continue;
        }
        // `trace[N]{...}:` or `name[N]{cols}:`
        if (parse_table_header(trimmed)) |hdr| {
            if (std.mem.eql(u8, hdr.name, "trace")) {
                active_trace = true;
                continue;
            }
            if (out.table_count < TABLES_MAX) {
                var tbl: Table = .{
                    .title = if (hdr.name.len > 0) hdr.name else pending_section,
                    .total = hdr.total,
                };
                var col_it = std.mem.splitScalar(u8, hdr.cols_raw, ',');
                while (col_it.next()) |raw_col| {
                    if (tbl.col_count >= COLS_MAX) break;
                    const c = trim(raw_col);
                    const colon = std.mem.findScalar(u8, c, ':');
                    tbl.cols[tbl.col_count] = if (colon) |pos| c[0..pos] else c;
                    tbl.col_count += 1;
                }
                out.tables[out.table_count] = tbl;
                active_table = out.table_count;
                out.table_count += 1;
                pending_section = "";
            }
            continue;
        }
        // Scalar `key: value`
        if (!indented) {
            if (std.mem.findScalar(u8, trimmed, ':')) |colon| {
                const k = trim(trimmed[0..colon]);
                const v = unquote(trimmed[colon + 1 ..]);
                if (is_ident_key(k) and v.len > 0 and v.len <= 96 and
                    !std.mem.eql(u8, k, "summary") and !std.mem.eql(u8, k, "shown") and
                    !std.mem.eql(u8, k, "tree"))
                {
                    if (out.kv_count < KV_MAX) {
                        out.kvs[out.kv_count] = .{ .key = k, .val = v };
                        out.kv_count += 1;
                        continue;
                    }
                }
            }
        }
        out.has_unstructured = true;
    }
    return out;
}

fn classify_value(val: []const u8, buf: *[104]u8) struct { text: []const u8, tone: ScriptCard.ValueTone } {
    if (std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "ok") or std.mem.eql(u8, val, "pass")) {
        const s = std.mem.print(buf, "✓ {s}", .{val}) catch val;
        return .{ .text = s, .tone = .ok };
    }
    if (std.mem.eql(u8, val, "false") or std.mem.eql(u8, val, "err") or
        std.mem.eql(u8, val, "error") or std.mem.eql(u8, val, "failed"))
    {
        const s = std.mem.print(buf, "✕ {s}", .{val}) catch val;
        return .{ .text = s, .tone = .err };
    }
    var all_num = val.len > 0;
    for (val) |c| {
        if (!std.ascii.isDigit(c) and c != '.' and c != '-' and c != 'm' and c != 's' and c != '%') {
            all_num = false;
            break;
        }
    }
    if (all_num and std.ascii.isDigit(val[0])) return .{ .text = val, .tone = .number };
    if (std.mem.findScalar(u8, val, '/') != null) return .{ .text = val, .tone = .link };
    return .{ .text = val, .tone = .plain };
}

/// Computes the exact pixel height drawn by `draw()` for `parsed` at `width` and `row_height`,
/// so virtualized timeline rows match Levi layout with zero pixel drift.
pub fn measure_height(
    ctx: *const Context,
    width: f32,
    parsed: *const Parsed,
    row_height: f32,
) f32 {
    const pad_x: f32 = @floatFromInt(ctx.metrics.space(.md));
    const pad_y: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const gap_y: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const inner_w = @max(1, width - pad_x * 2);
    const kv_row_h = kv_line_height(ctx, row_height);

    var total: f32 = pad_y * 2;
    var sections: u32 = 0;

    // 1. Scalar KV pill rows
    if (parsed.kv_count > 0) {
        var idx: usize = 0;
        const gap_w: f32 = @floatFromInt(ctx.metrics.space(.sm));
        const pill_extra = ScriptCard.kv_pill_extra(ctx);
        while (idx < parsed.kv_count) {
            var used: f32 = 0;
            while (idx < parsed.kv_count) {
                const kv = parsed.kvs[idx];
                var vbuf: [104]u8 = undefined;
                const cls = classify_value(kv.val, &vbuf);
                const est_w = ctx.text_advance(.mono, kv.key) +
                    ctx.text_advance(.mono, cls.text) + pill_extra;
                if (used > 0 and used + gap_w + est_w > inner_w) break;
                used += (if (used > 0) gap_w else 0) + est_w;
                idx += 1;
            }
            if (sections > 0) total += gap_y;
            total += kv_row_h;
            sections += 1;
        }
    }

    // 2. Structured fx2 tables
    for (parsed.tables[0..parsed.table_count]) |*tbl| {
        const tbl_h = table_height(tbl, row_height);
        if (sections > 0) total += gap_y;
        total += tbl_h;
        sections += 1;
    }

    // 3. Trace / net / verified receipt box
    const trace_h = trace_box_height(ctx, parsed, row_height);
    if (trace_h > 0) {
        if (sections > 0) total += gap_y;
        total += trace_h;
        sections += 1;
    }

    return @max(total, row_height);
}

fn table_height(tbl: *const Table, row_height: f32) f32 {
    const shown_rows = @min(@as(usize, tbl.row_count), 12);
    const title_rows: usize = if (tbl.title.len > 0) 1 else 0;
    return @as(f32, @floatFromInt(title_rows + 1 + shown_rows)) * row_height;
}

fn kv_line_height(ctx: *const Context, row_height: f32) f32 {
    const mono_h = ctx.text_size(.mono, "x").height;
    const pill_pad: f32 = @floatFromInt(ctx.metrics.space(.xs) * 2);
    return @max(row_height, mono_h + pill_pad);
}

fn trace_box_height(ctx: *const Context, parsed: *const Parsed, row_height: f32) f32 {
    const items: u32 = @as(u32, parsed.trace_count) +
        @as(u32, @intFromBool(parsed.net.len > 0)) +
        @as(u32, @intFromBool(parsed.verified.len > 0));
    if (items == 0) return 0;
    const pad_y: f32 = @floatFromInt(ctx.metrics.space(.xs) * 2);
    const gap_y: f32 = @floatFromInt(ctx.metrics.space(.xs));
    return pad_y + @as(f32, @floatFromInt(items)) * row_height +
        @as(f32, @floatFromInt(items - 1)) * gap_y;
}

/// Renders structured fx2 output inside a Codemode card output body.
/// Drawn Levi height is fixed to `measure_height(ctx, width, parsed, row_height)` (zero drift).
pub fn draw(
    ctx: *Context,
    width: f32,
    parsed: *const Parsed,
    row_height: f32,
) Error!void {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const pad_x: f32 = @floatFromInt(ctx.metrics.space(.md));
    const inner_w = @max(1, width - pad_x * 2);
    const total_h = measure_height(ctx, width, parsed, row_height);
    const kv_row_h = kv_line_height(ctx, row_height);

    const col_open = elements.open(ctx);
    const col_scope = try col_open.begin_and_close(
        ctx,
        div().at(@src()).flex_col().w(.{ .fixed = width }).h(.{ .fixed = total_h })
            .px(.md).py(.sm).gap(.sm).overflow_x_hidden(),
    );
    defer col_scope.end(ctx);

    // 1. Scalar KV pills row(s) — wraps cleanly by width.
    if (parsed.kv_count > 0) {
        var idx: usize = 0;
        var line_idx: usize = 0;
        while (idx < parsed.kv_count) : (line_idx += 1) {
            const row_open = elements.open(ctx);
            const row_scope = try row_open.begin_and_close(
                ctx,
                div().at(@src()).key(line_idx).flex_row().w(.grow).h(.{ .fixed = kv_row_h })
                    .gap(.sm).items_center(),
            );
            defer row_scope.end(ctx);
            var used: f32 = 0;
            const gap_w: f32 = @floatFromInt(ctx.metrics.space(.sm));
            const pill_extra = ScriptCard.kv_pill_extra(ctx);
            while (idx < parsed.kv_count) {
                const kv = parsed.kvs[idx];
                var vbuf: [104]u8 = undefined;
                const cls = classify_value(kv.val, &vbuf);
                const est_w = ctx.text_advance(.mono, kv.key) +
                    ctx.text_advance(.mono, cls.text) + pill_extra;
                if (used > 0 and used + gap_w + est_w > inner_w) break;
                try ScriptCard.draw_kv_pill(ctx, idx, kv.key, cls.text, cls.tone);
                used += (if (used > 0) gap_w else 0) + est_w;
                idx += 1;
            }
        }
    }

    // 2. Structured fx2 tables (e.g. `cm_top[20]{...}:`).
    for (parsed.tables[0..parsed.table_count], 0..) |*tbl, tidx| {
        const shown_rows = @min(@as(usize, tbl.row_count), 12);
        const tbl_h = table_height(tbl, row_height);
        const tbl_id = try ctx.make_id(@src(), .{ .number = tidx });
        const tbl_open = elements.open(ctx);
        const tbl_scope = try tbl_open.begin_and_close(
            ctx,
            div().with_id(tbl_id).tag("cm_out_table").flex_col()
                .w(.{ .fixed = inner_w }).h(.{ .fixed = tbl_h })
                .bg(.code).rounded(.card).overflow_x_hidden()
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .overlay_border(),
        );
        defer tbl_scope.end(ctx);

        // Dedicated `.cm-out-sec-hdr` title bar above column headers when titled
        if (tbl.title.len > 0) {
            const topen = elements.open(ctx);
            const title_scope = try topen.begin_and_close(
                ctx,
                div().at(@src()).tag("cm_out_tbl_title").flex_row().w(.grow)
                    .h(.{ .fixed = row_height }).px(.sm).gap(.sm)
                    .items_center().bg(.bubble).fill_override(tokens.surface_2)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
                    .overlay_border(),
            );
            defer title_scope.end(ctx);
            var ttree = elements.open(ctx);
            defer ttree.close();
            var tbuf: [64]u8 = undefined;
            const ttl = std.mem.print(&tbuf, "{s} ({d})", .{ tbl.title, tbl.total }) catch
                tbl.title;
            try ttree.lower(ctx, elements.text(ttl).text_role(.mono).text_color(.strong)
                .whitespace_nowrap());
        }

        // Column headers bar
        {
            const hopen = elements.open(ctx);
            const hdr_scope = try hopen.begin_and_close(
                ctx,
                div().at(@src()).tag("cm_out_tbl_cols").flex_row().w(.grow)
                    .h(.{ .fixed = row_height }).px(.sm).gap(.md)
                    .items_center().bg(.bubble).fill_override(tokens.surface_2)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
                    .overlay_border(),
            );
            defer hdr_scope.end(ctx);
            var htree = elements.open(ctx);
            defer htree.close();
            for (tbl.cols[0..tbl.col_count]) |col_name| {
                try htree.lower(ctx, div().w(.grow).overflow_x_hidden().items_center()
                    .child(elements.text(col_name).text_role(.mono).text_color(.muted)
                    .whitespace_nowrap()));
            }
        }

        // Data rows
        for (tbl.rows[0..shown_rows], 0..) |*r, ridx| {
            const ropen = elements.open(ctx);
            var rdiv = div().at(@src()).key(ridx).flex_row().w(.grow).h(.{ .fixed = row_height })
                .px(.sm).gap(.md).items_center();
            if (ridx + 1 < shown_rows) {
                rdiv = rdiv.border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
                    .overlay_border();
            }
            const rscope = try ropen.begin_and_close(ctx, rdiv);
            defer rscope.end(ctx);
            var rtree = elements.open(ctx);
            defer rtree.close();
            for (r.cells[0..r.cell_count]) |cell| {
                var cbuf: [104]u8 = undefined;
                const cls = classify_value(cell, &cbuf);
                const is_id = cell.len > 1 and cell[0] == '#';
                const ccolor: ColorToken = if (is_id)
                    .muted
                else switch (cls.tone) {
                    .ok => .success,
                    .err => .danger,
                    .warn => .tool,
                    .number => .text,
                    .link => .accent_text,
                    .plain => .text,
                };
                try rtree.lower(ctx, div().w(.grow).overflow_x_hidden().items_center()
                    .child(elements.text(cls.text).text_role(.mono).text_color(ccolor)
                    .whitespace_nowrap()));
            }
        }
    }
    // 3. Bordered dark inner Trace / Net / Verified card (Image #2 bottom receipt!).
    if (parsed.trace_count > 0 or parsed.net.len > 0 or parsed.verified.len > 0) {
        const trace_id = try ctx.make_id(@src(), .none);
        const trace_scope = try ScriptCard.begin_trace_box(ctx, trace_id, inner_w);
        defer trace_scope.end(ctx);

        const tcol_open = elements.open(ctx);
        const tcol_scope = try tcol_open.begin_and_close(
            ctx,
            div().at(@src()).flex_col().w(.grow).px(.sm).py(.xs).gap(.xs),
        );
        defer tcol_scope.end(ctx);

        for (parsed.traces[0..parsed.trace_count], 0..) |tr, ti| {
            const ok = !std.mem.eql(u8, tr.outcome, "err") and
                !std.mem.eql(u8, tr.outcome, "error") and
                !std.mem.eql(u8, tr.outcome, "failed") and
                !std.mem.eql(u8, tr.outcome, "expected fail");
            const ropen = elements.open(ctx);
            const rscope = try ropen.begin_and_close(
                ctx,
                div().at(@src()).key(ti).flex_row().w(.grow).h(.{ .fixed = row_height })
                    .gap(.sm).items_center(),
            );
            defer rscope.end(ctx);
            try ScriptCard.draw_trace_badge(ctx, ok, if (ok) "✓ ok" else "✕ err");
            var rtree = elements.open(ctx);
            defer rtree.close();
            try rtree.lower(ctx, div().at(@src()).w(.grow).overflow_x_hidden().items_center()
                .child(elements.text(tr.call).text_role(.mono).text_color(.text)
                .whitespace_nowrap()));
            if (tr.effect.len > 0 and !std.mem.eql(u8, tr.effect, "-")) {
                try rtree.lower(ctx, elements.text(tr.effect).text_role(.mono)
                    .text_color(.faint_text).whitespace_nowrap());
            }
        }

        if (parsed.net.len > 0) {
            var ntree = elements.open(ctx);
            defer ntree.close();
            try ntree.lower(ctx, div().at(@src()).flex_row().w(.grow).h(.{ .fixed = row_height })
                .gap(.sm).items_center()
                .child(elements.text("net").text_role(.mono).text_color(.faint_text)
                    .whitespace_nowrap())
                .child(div().w(.grow))
                .child(elements.text(parsed.net).text_role(.mono).text_color(.muted)
                .whitespace_nowrap()));
        }

        if (parsed.verified.len > 0) {
            const is_none = std.mem.startsWith(u8, parsed.verified, "none");
            var vtree = elements.open(ctx);
            defer vtree.close();
            try vtree.lower(ctx, div().at(@src()).flex_row().w(.grow).h(.{ .fixed = row_height })
                .gap(.sm).items_center()
                .child(elements.text("verified").text_role(.mono).text_color(.faint_text)
                    .whitespace_nowrap())
                .child(div().w(.grow))
                .child(elements.text(parsed.verified).text_role(.mono)
                .text_color(if (is_none) .faint_text else .success).whitespace_nowrap()));
        }
    }
}

test "fx2_output: parses Image #2 KV pills and trace/net/verified receipt" {
    const raw =
        \\ok: true
        \\edits: 1
        \\check_ms: 115
        \\trace[3]{line,call,outcome,effect:raw}:
        \\  1,read ui/app/pages/chat/composer/queue.zig,ok,lines 1815-1860 (8ms)
        \\  2,edit ui/app/pages/chat/composer/queue.zig,ok,lines 1815-1860 (19ms)
        \\  3,check -Dui=both,ok,246/246 modules clean (115ms)
        \\net: 1 file +18 -6: ui/app/pages/chat/composer/queue.zig
        \\verified: zig build check -Dui=both (0 errors)
    ;
    const p = parse(raw);
    try std.testing.expect(p.has_structure());
    try std.testing.expectEqual(@as(u8, 3), p.kv_count);
    try std.testing.expectEqualStrings("ok", p.kvs[0].key);
    try std.testing.expectEqualStrings("true", p.kvs[0].val);
    try std.testing.expectEqual(@as(u8, 3), p.trace_count);
    try std.testing.expectEqualStrings("read ui/app/pages/chat/composer/queue.zig", p.traces[0].call);
    try std.testing.expectEqualStrings("1 file +18 -6: ui/app/pages/chat/composer/queue.zig", p.net);
    try std.testing.expectEqualStrings("zig build check -Dui=both (0 errors)", p.verified);
    try std.testing.expectEqual(@as(?bool, true), p.is_ok());
}

test "fx2_output: parses fx2 tables" {
    const raw =
        \\cm_top[2]{files,name,uses}:
        \\  1,CandidateFile,38
        \\  3,Store,35
    ;
    const p = parse(raw);
    try std.testing.expect(p.has_structure());
    try std.testing.expectEqual(@as(u8, 1), p.table_count);
    try std.testing.expectEqualStrings("cm_top", p.tables[0].title);
    try std.testing.expectEqual(@as(u32, 2), p.tables[0].total);
    try std.testing.expectEqual(@as(u8, 3), p.tables[0].col_count);
    try std.testing.expectEqual(@as(u8, 2), p.tables[0].row_count);
    try std.testing.expectEqualStrings("CandidateFile", p.tables[0].rows[0].cells[1]);
}

test "fx2_output: titled table height accounts for dedicated title header bar" {
    const titled = parse("calls[2]{n,name}:\n  53,read\n  54,edit\n");
    const untitled = parse("[2]{n,name}:\n  53,read\n  54,edit\n");
    const ctx = try Context.create(std.testing.allocator, .{});
    defer ctx.destroy(std.testing.allocator);
    const h_titled = measure_height(ctx, 640, &titled, 20);
    const h_untitled = measure_height(ctx, 640, &untitled, 20);
    try std.testing.expectEqual(h_untitled + 20, h_titled);
}
