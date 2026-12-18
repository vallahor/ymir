//! Bounded flowcharts and sequence diagrams for a Markdown fence.
const std = @import("std");
const titan = @import("titan");
const Canvas = titan.Canvas;
const Point = Canvas.Point;
const Rect = Canvas.Rect;
const Size = titan.metrics.Size;
const Color = titan.command.ColorToken;

pub const BYTES_MAX = 8192;
const NAMES_MAX = 24;
const EDGES_MAX = 48;
const STEPS_MAX = 56;
const STATEMENTS_MAX = 128;
const DEPTH_MAX = 8;
const LABEL_BYTES_MAX = 160;

pub const ParseError = error{ Unsupported, InvalidDiagram, DiagramTooLarge };
pub const Error = ParseError || Canvas.Error;
pub const Options = struct { canvas: ?Canvas = null, width: f32 = 0 };
const Kind = enum { flowchart, graph, sequenceDiagram };
const Direction = enum { TD, TB, BT, LR, RL };
const Shape = enum { rectangle, round, stadium, diamond, circle, cylinder };
const Stroke = enum { solid, dotted, thick, line, dotted_line };
const Id = enum(u8) { _ };
const Statements = struct {
    lines: std.mem.TokenIterator(u8, .any),

    fn next(input: *Statements) ?[]const u8 {
        while (input.lines.next()) |raw| {
            const line = trim(if (std.mem.cut(u8, raw, "%%")) |parts| parts[0] else raw);
            if (line.len > 0) return line;
        }
        return null;
    }
};

/// Measure with a null canvas; otherwise center the same geometry in the available width.
pub fn draw(ctx: *const titan.Context, source: []const u8, options: Options) Error!Size {
    if (source.len > BYTES_MAX) return error.DiagramTooLarge;
    var input: Statements = .{ .lines = std.mem.tokenizeAny(u8, source, "\n;") };
    var header = std.mem.tokenizeAny(u8, input.next() orelse return error.InvalidDiagram, " \t");
    const kind = std.meta.stringToEnum(Kind, header.next().?) orelse return error.Unsupported;
    const paint: Paint = .{ .ctx = ctx, .canvas = options.canvas, .unit = ctx.metrics.line / 20 };
    switch (kind) {
        .flowchart, .graph => {
            const direction = std.meta.stringToEnum(Direction, header.next() orelse "TD") orelse
                return error.Unsupported;
            if (header.next() != null) return error.Unsupported;
            var flow: Flow = .{};
            try flow.parse(&input);
            return flow.draw(paint, direction, options.width);
        },
        .sequenceDiagram => {
            if (header.next() != null) return error.Unsupported;
            var scratch: [STEPS_MAX * @sizeOf(Step) + 128]u8 align(@alignOf(Step)) = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
            var sequence: Sequence = .{
                .steps = try .initCapacity(fixed.allocator(), STEPS_MAX),
            };
            try sequence.parse(&input);
            return sequence.draw(paint, options.width);
        },
    }
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r");
}

fn label(text: []const u8) ParseError![]const u8 {
    const clean = trim(text);
    const unquoted = if (clean.len >= 2 and clean[0] == '"' and clean[clean.len - 1] == '"')
        clean[1 .. clean.len - 1]
    else
        clean;
    if (unquoted.len > LABEL_BYTES_MAX) return error.DiagramTooLarge;
    return unquoted;
}

fn take_name(rest: *[]const u8) ParseError![]const u8 {
    const text = trim(rest.*);
    var end: u32 = 0;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') break;
        end += 1;
    }
    if (end == 0) return error.InvalidDiagram;
    rest.* = trim(text[end..]);
    return text[0..end];
}

const Names = struct {
    keys: [NAMES_MAX][]const u8 = undefined,
    labels: [NAMES_MAX][]const u8 = undefined,
    count: u8 = 0,

    fn resolve(names: *Names, key: []const u8) ParseError!Id {
        for (names.keys[0..names.count], 0..) |known, index| {
            if (std.mem.eql(u8, known, key)) return @fromBackingInt(@as(u8, @intCast(index)));
        }
        if (names.count == NAMES_MAX or key.len > LABEL_BYTES_MAX) return error.DiagramTooLarge;
        const index = names.count;
        names.count += 1;
        names.keys[index] = key;
        names.labels[index] = key;
        return @fromBackingInt(index);
    }
};

const Flow = struct {
    nodes: Names = .{},
    shapes: [NAMES_MAX]Shape = @splat(.rectangle),
    origins: [EDGES_MAX]Id = undefined,
    targets: [EDGES_MAX]Id = undefined,
    strokes: [EDGES_MAX]Stroke = undefined,
    labels: [EDGES_MAX][]const u8 = undefined,
    count: u8 = 0,

    fn parse(flow: *Flow, input: *Statements) ParseError!void {
        for (0..STATEMENTS_MAX) |_| {
            const statement = input.next() orelse {
                if (flow.nodes.count == 0) return error.InvalidDiagram;
                return;
            };
            var rest = statement;
            var starts: [NAMES_MAX]Id = undefined;
            var ends: [NAMES_MAX]Id = undefined;
            var count = try flow.node_list(&rest, &starts);
            for (0..EDGES_MAX) |_| {
                if (rest.len == 0) break;
                const edge = try read_edge(&rest);
                const next = try flow.node_list(&rest, &ends);
                for (starts[0..count]) |from| for (ends[0..next]) |to| {
                    if (flow.count == EDGES_MAX) return error.DiagramTooLarge;
                    const index = flow.count;
                    flow.count += 1;
                    flow.origins[index] = from;
                    flow.targets[index] = to;
                    flow.strokes[index] = edge.stroke;
                    flow.labels[index] = edge.text;
                };
                @memcpy(starts[0..next], ends[0..next]);
                count = next;
            }
            if (rest.len != 0) return error.DiagramTooLarge;
        }
        return error.DiagramTooLarge;
    }

    fn node_list(flow: *Flow, rest: *[]const u8, items: *[NAMES_MAX]Id) ParseError!u8 {
        for (items, 1..) |*item, count| {
            const key = try take_name(rest);
            const id = try flow.nodes.resolve(key);
            item.* = id;
            if (Delimiter.of(rest.*)) |shape| {
                rest.* = rest.*[shape.open.len..];
                const body, const after = std.mem.cut(u8, rest.*, shape.close) orelse
                    return error.InvalidDiagram;
                flow.nodes.labels[@backingInt(id)] = try label(body);
                flow.shapes[@backingInt(id)] = shape.kind;
                rest.* = trim(after);
            }
            if (!std.mem.startsWith(u8, rest.*, "&")) return @intCast(count);
            rest.* = rest.*[1..];
        }
        return error.DiagramTooLarge;
    }

    // Prefer sources. If none remain, break a cycle at the first least-dependent node.
    fn ranks(flow: *const Flow, rank: *[NAMES_MAX]u8) u8 {
        var pending: [NAMES_MAX]u8 = @splat(0);
        var done: [NAMES_MAX]bool = @splat(false);
        for (flow.targets[0..flow.count]) |id| pending[@backingInt(id)] += 1;
        var highest: u8 = 0;
        for (0..flow.nodes.count) |_| {
            var fewest: u8 = EDGES_MAX + 1;
            var chosen: Id = undefined;
            for (0..flow.nodes.count) |index| {
                if (done[index] or pending[index] >= fewest) continue;
                chosen = @fromBackingInt(@as(u8, @intCast(index)));
                fewest = pending[index];
            }
            const index = @backingInt(chosen);
            done[index] = true;
            highest = @max(highest, rank[index]);
            for (flow.origins[0..flow.count], flow.targets[0..flow.count]) |from, to| {
                const next = @backingInt(to);
                if (from != chosen or done[next]) continue;
                pending[next] -= 1;
                rank[next] = @max(rank[next], rank[index] + 1);
            }
        }
        return highest + 1;
    }

    fn draw(flow: *const Flow, paint: Paint, direction: Direction, avail: f32) Canvas.Error!Size {
        var rank: [NAMES_MAX]u8 = @splat(0);
        const levels = flow.ranks(&rank);
        var lanes: [NAMES_MAX]u8 = @splat(0);
        for (rank[0..flow.nodes.count]) |level| lanes[level] += 1;
        const across = direction == .LR or direction == .RL;
        const reverse = direction == .BT or direction == .RL;
        const unit = paint.unit;
        var width: f32 = 0;
        var height: f32 = 0;
        var nodes: [NAMES_MAX]Size = undefined;
        const labels = flow.nodes.labels[0..flow.nodes.count];
        const shapes = flow.shapes[0..flow.nodes.count];
        for (labels, shapes, nodes[0..flow.nodes.count]) |text, s, *node| {
            const measured = paint.ctx.text_size(.ui, text);
            const w = @max(60 * unit, measured.width + 22 * unit);
            const h = @max(36 * unit, measured.height + 14 * unit);
            node.* = switch (s) {
                .diamond => .{ .width = w + 20 * unit, .height = h + 8 * unit },
                .circle => .{ .width = @max(w, h), .height = @max(w, h) },
                else => .{ .width = w, .height = h },
            };
            width = @max(width, node.width);
            height = @max(height, node.height);
        }
        var caption_width: f32 = 0;
        for (flow.labels[0..flow.count]) |text| {
            caption_width = @max(caption_width, paint.ctx.text_size(.small, text).width);
        }
        const gap = if (across) @max(30 * unit, caption_width + 14 * unit) else 30 * unit;
        const margin = 20 * unit + if (across) @as(f32, 0) else caption_width / 2;
        var most: u8 = 0;
        for (lanes[0..levels]) |count| most = @max(most, count);
        const columns, const rows = if (across) .{ levels, most } else .{ most, levels };
        const gap_x = if (across) gap else 20 * unit;
        const gap_y = if (across) 18 * unit else gap;
        const size: Size = .{
            .width = number(columns) * (width + gap_x) - gap_x + 2 * margin,
            .height = number(rows) * (height + gap_y) - gap_y + 24 * unit,
        };
        if (paint.canvas == null) return size;
        var boxes: [NAMES_MAX]Rect = undefined;
        var slots: [NAMES_MAX]u8 = @splat(0);
        const left = @max(0, avail - size.width) / 2 + margin;
        for (rank[0..flow.nodes.count], 0..) |layer, index| {
            const major = number(if (reverse) levels - 1 - layer else layer);
            const minor = number(slots[layer]) + number(most - lanes[layer]) / 2;
            slots[layer] += 1;
            const x = (if (across) major else minor) * (width + gap_x);
            const y = (if (across) minor else major) * (height + gap_y);
            boxes[index] = .{
                .x = x + left + (width - nodes[index].width) / 2,
                .y = y + 12 * unit + (height - nodes[index].height) / 2,
                .width = nodes[index].width,
                .height = nodes[index].height,
            };
        }
        const band: Band = .{
            .across = across,
            .reverse = reverse,
            .width = size.width - 2 * margin,
            .left = left,
            .top = 12 * unit,
        };
        try flow.draw_edges(paint, &boxes, &rank, band);
        for (boxes[0..flow.nodes.count], 0..) |box, index| {
            try paint.node(box, flow.shapes[index], flow.nodes.labels[index]);
        }
        return size;
    }

    const Band = struct { across: bool, reverse: bool, width: f32, left: f32, top: f32 };

    fn draw_edges(
        flow: *const Flow,
        paint: Paint,
        boxes: *const [NAMES_MAX]Rect,
        rank: *const [NAMES_MAX]u8,
        band: Band,
    ) Canvas.Error!void {
        const across = band.across;
        const reverse = band.reverse;
        for (0..flow.count) |index| {
            const first = @backingInt(flow.origins[index]);
            const last = @backingInt(flow.targets[index]);
            const a = boxes[first];
            const b = boxes[last];
            const ap = a.center();
            const bp = b.center();
            var path: [4]Point = undefined;
            const feedback = rank[last] <= rank[first];
            const side_route = feedback or rank[last] > rank[first] + 1;
            if (side_route) {
                if (across) {
                    const y = band.top - 9 * paint.unit;
                    const end = bp.x + 6 * paint.unit;
                    path = .{
                        .{ .x = ap.x, .y = a.y },
                        .{ .x = ap.x, .y = y },
                        .{ .x = end, .y = y },
                        .{ .x = end, .y = b.y },
                    };
                } else {
                    const bend = 12 * paint.unit;
                    const x = if (feedback) band.left - bend else band.left + band.width + bend;
                    const start = if (feedback) a.x else a.x + a.width;
                    const end = if (feedback) b.x else b.x + b.width;
                    const y = if (first == last) bp.y + 6 * paint.unit else bp.y;
                    path = .{
                        .{ .x = start, .y = ap.y },
                        .{ .x = x, .y = ap.y },
                        .{ .x = x, .y = y },
                        .{ .x = end, .y = y },
                    };
                }
            } else if (across) {
                const start = if (reverse) a.x else a.x + a.width;
                const end = if (reverse) b.x + b.width else b.x;
                const mid = (start + end) / 2;
                path = .{
                    .{ .x = start, .y = ap.y },
                    .{ .x = mid, .y = ap.y },
                    .{ .x = mid, .y = bp.y },
                    .{ .x = end, .y = bp.y },
                };
            } else {
                const start = if (reverse) a.y else a.y + a.height;
                const end = if (reverse) b.y + b.height else b.y;
                // Leave the top and bottom tips of diamonds clear of the routing bend.
                const mid = start + (end - start) * 0.6;
                path = .{
                    .{ .x = ap.x, .y = start },
                    .{ .x = ap.x, .y = mid },
                    .{ .x = bp.x, .y = mid },
                    .{ .x = bp.x, .y = end },
                };
            }
            try paint.connection(&path, flow.strokes[index]);
            const text = flow.labels[index];
            if (text.len == 0) continue;
            const horizontal = @abs(path[1].y - path[2].y) < paint.unit;
            const middle = if (side_route or horizontal != across)
                midpoint(path[1], path[2])
            else
                midpoint(path[0], path[1]);
            try paint.caption(middle, text, true);
        }
    }
};

const Delimiter = struct {
    open: []const u8,
    close: []const u8,
    kind: Shape,

    fn of(text: []const u8) ?Delimiter {
        const forms: []const Delimiter = &.{
            .{ .open = "([", .close = "])", .kind = .stadium },
            .{ .open = "((", .close = "))", .kind = .circle },
            .{ .open = "[(", .close = ")]", .kind = .cylinder },
            .{ .open = "[", .close = "]", .kind = .rectangle },
            .{ .open = "(", .close = ")", .kind = .round },
            .{ .open = "{", .close = "}", .kind = .diamond },
        };
        for (forms) |form| if (std.mem.startsWith(u8, text, form.open)) return form;
        return null;
    }
};

const Edge = struct { stroke: Stroke, text: []const u8 = "" };
const edge_forms = std.StaticStringMap(Stroke).initComptime(.{
    .{ "-->", .solid }, .{ "-.->", .dotted },     .{ "==>", .thick },
    .{ "---", .line },  .{ "-.-", .dotted_line },
});

fn read_edge(rest: *[]const u8) ParseError!Edge {
    const forms = [_][]const u8{ "-.->", "-->", "==>", "---", "-.-" };
    for (forms) |key| {
        if (!std.mem.startsWith(u8, rest.*, key)) continue;
        rest.* = trim(rest.*[key.len..]);
        var edge: Edge = .{ .stroke = edge_forms.get(key).? };
        if (std.mem.startsWith(u8, rest.*, "|")) {
            const text, const after = std.mem.cutScalar(u8, rest.*[1..], '|') orelse
                return error.InvalidDiagram;
            edge.text = try label(text);
            rest.* = trim(after);
        }
        return edge;
    }
    const Delimiters = struct { []const u8, []const u8, Stroke };
    const open, const close, const stroke = if (std.mem.startsWith(u8, rest.*, "-."))
        @as(Delimiters, .{ "-.", ".->", .dotted })
    else if (std.mem.startsWith(u8, rest.*, "-- "))
        @as(Delimiters, .{ "--", "-->", .solid })
    else
        return error.Unsupported;
    const text, const after = std.mem.cut(u8, rest.*[open.len..], close) orelse
        return error.InvalidDiagram;
    rest.* = trim(after);
    return .{ .stroke = stroke, .text = try label(text) };
}

const Step = union(enum) {
    message: struct { from: Id, to: Id, stroke: Stroke, text: []const u8 },
    note: struct { first: Id, last: Id, side: Side, text: []const u8 },
    enter: []const u8,
    branch: []const u8,
    leave,
};
comptime {
    std.debug.assert(@sizeOf(Step) == 4 * @sizeOf(usize));
    std.debug.assert(5 * NAMES_MAX + 3 * STEPS_MAX < Canvas.OPS_MAX);
    std.debug.assert(4 * NAMES_MAX + 4 * EDGES_MAX < Canvas.OPS_MAX);
}
const Side = enum { left, right, over };
const Keyword = enum {
    participant,
    actor,
    note,
    loop,
    alt,
    opt,
    par,
    critical,
    @"break",
    rect,
    @"else",
    @"and",
    end,
    message,
};
const sequence_arrows = std.StaticStringMap(Stroke).initComptime(.{
    .{ "->>", .solid }, .{ "-->>", .dotted }, .{ "->", .line }, .{ "-->", .dotted_line },
});

const Sequence = struct {
    names: Names = .{},
    steps: std.MultiArrayList(Step),

    fn parse(sequence: *Sequence, input: *Statements) ParseError!void {
        var depth: u8 = 0;
        for (0..STATEMENTS_MAX) |_| {
            const line = input.next() orelse {
                if (depth != 0 or sequence.names.count == 0) return error.InvalidDiagram;
                return;
            };
            const end = std.mem.findAny(u8, line, " \t") orelse line.len;
            const word = line[0..end];
            const tail = trim(line[end..]);
            const keyword = std.meta.stringToEnum(Keyword, word) orelse
                if (std.ascii.eqlIgnoreCase(word, "note")) Keyword.note else Keyword.message;
            const step: Step = switch (keyword) {
                .participant, .actor => {
                    var rest = tail;
                    const id = try sequence.names.resolve(try take_name(&rest));
                    if (rest.len != 0) {
                        if (!std.mem.startsWith(u8, rest, "as ")) return error.Unsupported;
                        sequence.names.labels[@backingInt(id)] = try label(rest[3..]);
                    }
                    continue;
                },
                .note => try sequence.note(tail),
                .loop, .alt, .opt, .par, .critical, .@"break", .rect => enter: {
                    if (depth == DEPTH_MAX) return error.DiagramTooLarge;
                    depth += 1;
                    break :enter .{ .enter = try label(line) };
                },
                .@"else", .@"and" => .{ .branch = try label(line) },
                .end => leave: {
                    if (depth == 0 or tail.len != 0) return error.InvalidDiagram;
                    depth -= 1;
                    break :leave .leave;
                },
                .message => try sequence.message(line),
            };
            if (sequence.steps.len == STEPS_MAX) return error.DiagramTooLarge;
            sequence.steps.appendAssumeCapacity(step);
        }
        return error.DiagramTooLarge;
    }

    fn note(sequence: *Sequence, tail: []const u8) ParseError!Step {
        const header, const text = std.mem.cutScalar(u8, tail, ':') orelse
            return error.InvalidDiagram;
        const word, const body = std.mem.cutScalar(u8, trim(header), ' ') orelse
            return error.InvalidDiagram;
        const side = std.meta.stringToEnum(Side, word) orelse return error.Unsupported;
        var rest = trim(body);
        if (side != .over) {
            if (!std.mem.startsWith(u8, rest, "of ")) return error.InvalidDiagram;
            rest = trim(rest[3..]);
        }
        const first = try sequence.names.resolve(try take_name(&rest));
        const last = if (side == .over and std.mem.startsWith(u8, rest, ",")) second: {
            rest = rest[1..];
            break :second try sequence.names.resolve(try take_name(&rest));
        } else first;
        if (rest.len != 0) return error.Unsupported;
        const content = try label(text);
        return .{ .note = .{ .first = first, .last = last, .side = side, .text = content } };
    }

    fn message(sequence: *Sequence, line: []const u8) ParseError!Step {
        var rest = line;
        const from = try sequence.names.resolve(try take_name(&rest));
        // Longest prefix first, as one form can start with another form.
        const forms = [_][]const u8{ "-->>", "-->", "->>", "->" };
        for (forms) |form| {
            if (!std.mem.startsWith(u8, rest, form)) continue;
            rest = rest[form.len..];
            const to = try sequence.names.resolve(try take_name(&rest));
            if (!std.mem.startsWith(u8, rest, ":")) return error.InvalidDiagram;
            return .{ .message = .{
                .from = from,
                .to = to,
                .stroke = sequence_arrows.get(form).?,
                .text = try label(rest[1..]),
            } };
        }
        return error.Unsupported;
    }

    fn draw(sequence: *const Sequence, paint: Paint, avail: f32) Canvas.Error!Size {
        const unit = paint.unit;
        const actor_height = 30 * unit;
        var actor_width = 64 * unit;
        for (sequence.names.labels[0..sequence.names.count]) |text| {
            actor_width = @max(actor_width, paint.ctx.text_size(.ui, text).width + 22 * unit);
        }
        var left: f32 = 38 * unit;
        var right = left;
        var pitch = actor_width + 20 * unit;
        var rows: [STEPS_MAX + 1]f32 = undefined;
        var y = actor_height + 18 * unit;
        const steps = sequence.steps.slice();
        for (0..steps.len) |index| {
            rows[index] = y;
            switch (steps.get(index)) {
                .message => |item| {
                    pitch = @max(pitch, paint.ctx.text_size(.small, item.text).width + 20 * unit);
                    y += (if (item.from == item.to) @as(f32, 44) else 30) * unit;
                },
                .note => |item| {
                    const w = paint.ctx.text_size(.small, item.text).width + 24 * unit;
                    switch (item.side) {
                        .left => left = @max(left, w),
                        .right => right = @max(right, w),
                        .over => pitch = @max(pitch, w),
                    }
                    y += 33 * unit;
                },
                .enter, .branch => y += 23 * unit,
                .leave => y += 9 * unit,
            }
        }
        rows[steps.len] = y;
        const size: Size = .{
            .width = actor_width + left + right + number(sequence.names.count - 1) * pitch,
            .height = y + actor_height + 18 * unit,
        };
        if (paint.canvas == null) return size;
        const x = left + actor_width / 2 + @max(0, avail - size.width) / 2;
        const layout: SequenceLayout = .{ .first = x, .pitch = pitch, .actor = actor_width };
        try sequence.frames(paint, layout, rows[0 .. steps.len + 1]);
        for (sequence.names.labels[0..sequence.names.count], 0..) |text, index| {
            const at = x + number(index) * pitch;
            const top: Rect = .{
                .x = at - actor_width / 2,
                .y = 8 * unit,
                .width = actor_width,
                .height = actor_height,
            };
            var bottom = top;
            bottom.y = y + 10 * unit;
            try paint.connection(&.{
                .{ .x = at, .y = top.y + top.height },
                .{ .x = at, .y = bottom.y },
            }, .dotted_line);
            try paint.box(top, .selection, .border_focus, 4 * unit);
            try paint.box(bottom, .selection, .border_focus, 4 * unit);
            try paint.title(top.center(), text);
            try paint.title(bottom.center(), text);
        }
        for (0..steps.len) |index| {
            try sequence_step(paint, layout, rows[index], steps.get(index));
        }
        return size;
    }

    fn frames(
        sequence: *const Sequence,
        paint: Paint,
        layout: SequenceLayout,
        rows: []const f32,
    ) Canvas.Error!void {
        var stack: [DEPTH_MAX]usize = undefined;
        var depth: u8 = 0;
        const steps = sequence.steps.slice();
        for (0..steps.len) |index| switch (steps.get(index)) {
            .enter => {
                stack[depth] = index;
                depth += 1;
            },
            .leave => {
                depth -= 1;
                const start = stack[depth];
                const unit = paint.unit;
                const pad = @max(4, 14 - number(depth) * 2) * unit;
                const left = layout.first - layout.actor / 2 - pad;
                const width = number(sequence.names.count - 1) * layout.pitch;
                try paint.box(.{
                    .x = left,
                    .y = rows[start],
                    .width = width + layout.actor + 2 * pad,
                    .height = rows[index] - rows[start],
                }, .none, .border_focus, 4 * unit);
                const point: Point = .{ .x = left + 6 * unit, .y = rows[start] + 4 * unit };
                try paint.frame_title(point, steps.get(start).enter);
            },
            else => {},
        };
    }
};

const SequenceLayout = struct {
    first: f32,
    pitch: f32,
    actor: f32,

    fn x(layout: SequenceLayout, id: Id) f32 {
        return layout.first + number(@backingInt(id)) * layout.pitch;
    }
};

fn sequence_step(paint: Paint, layout: SequenceLayout, y: f32, step: Step) Canvas.Error!void {
    const unit = paint.unit;
    switch (step) {
        .message => |item| {
            const from = layout.x(item.from);
            const to = layout.x(item.to);
            const line = y + 20 * unit;
            if (from == to) {
                const out = from + 24 * unit;
                try paint.connection(&.{
                    .{ .x = from, .y = line },
                    .{ .x = out, .y = line },
                    .{ .x = out, .y = line + 14 * unit },
                    .{ .x = from, .y = line + 14 * unit },
                }, item.stroke);
                try paint.caption(.{ .x = from + 12 * unit, .y = y + 9 * unit }, item.text, false);
            } else {
                try paint.connection(&.{
                    .{ .x = from, .y = line },
                    .{ .x = to, .y = line },
                }, item.stroke);
                try paint.caption(.{ .x = (from + to) / 2, .y = y + 9 * unit }, item.text, false);
            }
        },
        .note => |item| {
            const first = layout.x(item.first);
            const last = layout.x(item.last);
            const width = paint.ctx.text_size(.small, item.text).width + 16 * unit;
            const x = switch (item.side) {
                .left => first - 8 * unit - width,
                .right => first + 8 * unit,
                .over => (first + last - width) / 2,
            };
            const box: Rect = .{ .x = x, .y = y, .width = width, .height = 26 * unit };
            try paint.box(box, .raised, .warning, 3 * unit);
            try paint.caption(box.center(), item.text, false);
        },
        .branch => |text| try paint.frame_title(.{ .x = layout.first, .y = y + 2 * unit }, text),
        .enter, .leave => {},
    }
}

const Paint = struct {
    ctx: *const titan.Context,
    canvas: ?Canvas,
    unit: f32,

    fn box(paint: Paint, bounds: Rect, fill: Color, border: Color, radius: f32) Canvas.Error!void {
        try paint.canvas.?.draw_rect(bounds, .{ .fill = fill, .stroke = border, .radius = radius });
    }

    fn title(paint: Paint, point: Point, text: []const u8) Canvas.Error!void {
        try paint.canvas.?.text(point, text, .{ .anchor = .middle, .baseline = .middle });
    }

    fn frame_title(paint: Paint, point: Point, text: []const u8) Canvas.Error!void {
        try paint.canvas.?.text(point, text, .{ .role = .small, .color = .muted });
    }

    fn caption(paint: Paint, point: Point, text: []const u8, fill: bool) Canvas.Error!void {
        if (fill) {
            const size = paint.ctx.text_size(.small, text);
            const pad = 4 * paint.unit;
            try paint.box(.{
                .x = point.x - size.width / 2 - pad,
                .y = point.y - size.height / 2,
                .width = size.width + 2 * pad,
                .height = size.height,
            }, .code, .none, 3 * paint.unit);
        }
        try paint.canvas.?.text(point, text, .{
            .anchor = .middle,
            .baseline = .middle,
            .role = .small,
            .color = .text,
        });
    }

    fn connection(paint: Paint, points: []const Point, stroke: Stroke) Canvas.Error!void {
        const canvas = paint.canvas.?;
        const unit = paint.unit;
        const dashed = stroke == .dotted or stroke == .dotted_line;
        try canvas.polyline(points, .{
            .color = .muted,
            .width = (if (stroke == .thick) @as(f32, 2.5) else 1.25) * unit,
            .dash = if (dashed) .{ .on = 5 * unit, .off = 4 * unit } else null,
        });
        if (stroke == .line or stroke == .dotted_line) return;
        const tip = points[points.len - 1];
        const from = points[points.len - 2];
        const x = tip.x - from.x;
        const y = tip.y - from.y;
        const len = @sqrt(x * x + y * y);
        if (len <= 0) return;
        const head = 7 * unit / len;
        const base: Point = .{ .x = tip.x - x * head, .y = tip.y - y * head };
        try canvas.polygon(&.{
            tip,
            .{ .x = base.x + y * head / 2, .y = base.y - x * head / 2 },
            .{ .x = base.x - y * head / 2, .y = base.y + x * head / 2 },
        }, .{ .fill = .muted });
    }

    fn node(paint: Paint, bounds: Rect, shape: Shape, text: []const u8) Canvas.Error!void {
        const center = bounds.center();
        switch (shape) {
            .diamond => try paint.canvas.?.polygon(&.{
                .{ .x = center.x, .y = bounds.y },
                .{ .x = bounds.x + bounds.width, .y = center.y },
                .{ .x = center.x, .y = bounds.y + bounds.height },
                .{ .x = bounds.x, .y = center.y },
            }, .{ .fill = .input, .stroke = .border_focus }),
            .circle => try paint.canvas.?.circle(center, bounds.width / 2, .{
                .fill = .input,
                .stroke = .border_focus,
            }),
            .rectangle, .round, .stadium, .cylinder => {
                const radius = switch (shape) {
                    .rectangle => 4 * paint.unit,
                    .round => 10 * paint.unit,
                    .stadium => @min(bounds.width, bounds.height) / 2,
                    .cylinder => 8 * paint.unit,
                    .diamond, .circle => unreachable,
                };
                try paint.box(bounds, .input, .border_focus, radius);
                if (shape == .cylinder) {
                    const y = bounds.y + 8 * paint.unit;
                    try paint.connection(&.{
                        .{ .x = bounds.x, .y = y },
                        .{ .x = bounds.x + bounds.width, .y = y },
                    }, .line);
                }
            },
        }
        try paint.title(center, text);
    }
};

fn midpoint(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

fn number(value: usize) f32 {
    return @floatFromInt(value);
}
