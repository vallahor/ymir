//! Decode one closed rich fence. No view or device state enters the parser.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const BLOCK_BYTES_MAX = 64 * 1024;
pub const SERIES_MAX = 8;
pub const POINTS_PER_SERIES_MAX = 2048;
pub const MARKS_MAX = 16;
pub const TABLE_ROWS_MAX = 500;
pub const TABLE_COLUMNS_MAX = 16;
pub const CELL_BYTES_MAX = 256;
pub const TITLE_BYTES_MAX = 120;
pub const HISTOGRAM_BINS_MAX = 64;
pub const HEATMAP_SIDE_MAX = 64;
pub const CATEGORIES_MAX = 64;
pub const JSON_DEPTH_MAX = 8;

pub const Info = enum { chart, plot, table };
pub const Result = union(enum) {
    chart: ChartSpec,
    plot: PlotSpec,
    table: TableSpec,
    failed: Failure,
};
pub const ChartKind = enum { line, area, bar, scatter, pie, sparkline, histogram, heatmap };
pub const AxisType = enum { linear, log, time, category };
pub const MarkKind = enum { line, area, bar, point, rule, text };
pub const Color = enum {
    accent,
    success,
    warning,
    danger,
    muted,
    series1,
    series2,
    series3,
    series4,
    series5,
    series6,
    series7,
    series8,
};
pub const Alignment = enum { left, right, center };
pub const ColumnType = enum { text, number };

pub const Axis = struct {
    kind: AxisType = .linear,
    label: []const u8 = "",
    categories: []const []const u8 = &.{},
};

/// Time coordinates are epoch seconds. Category coordinates index the corresponding axis.
pub const Point = struct { x: f64, y: f64 };
pub const Series = struct {
    name: []const u8,
    points: []const Point,
    dropped: u32,
    downsampled_from: ?u32,
};
pub const Histogram = struct {
    values: []const f64,
    bins: u8,
    dropped: u32,
    downsampled_from: ?u32,
};
pub const Heatmap = struct {
    /// Row-major, with x varying fastest. Non-finite cells leave holes.
    values: []const ?f64,
    dropped: u32,
};
pub const ChartSpec = struct {
    kind: ChartKind,
    title: []const u8,
    x: Axis,
    y: Axis,
    legend: bool,
    stacked: bool,
    unit: []const u8,
    series: []const Series = &.{},
    histogram: ?Histogram = null,
    heatmap: ?Heatmap = null,
};
pub const Mark = struct {
    kind: MarkKind,
    color: ?Color,
    label: []const u8,
    data: []const Point,
    dropped: u32,
    downsampled_from: ?u32,
};
pub const PlotSpec = struct { x: Axis, y: Axis, marks: []const Mark };
pub const Column = struct {
    name: []const u8,
    alignment: Alignment = .left,
    kind: ColumnType = .text,
};
pub const TableSpec = struct {
    columns: []const Column,
    /// Row-major. Number cells keep their original decimal text for display and copy.
    cells: []const []const u8,
    row_count: u16,
    caption: []const u8 = "",

    pub fn row(table: TableSpec, index: u16) []const []const u8 {
        std.debug.assert(index < table.row_count);
        return table.cells[@as(usize, index) * table.columns.len ..][0..table.columns.len];
    }
};

pub const Reason = enum {
    block_bytes,
    depth,
    syntax,
    expected_comma,
    expected_colon,
    unexpected_end,
    missing_field,
    wrong_type,
    unknown_word,
    invalid_value,
    invalid_date,
    shape,
    csv,
    series,
    marks,
    table_rows,
    table_columns,
    cell_bytes,
    title_bytes,
    bins,
    heatmap_side,
    categories,
    out_of_memory,
};
pub const Failure = struct {
    info: Info,
    reason: Reason,
    line: u32,
    column: u32,

    pub fn write(failure: Failure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const message: []const u8 = switch (failure.reason) {
            .block_bytes => "block exceeds 64 KiB",
            .depth => "JSON exceeds depth 8",
            .syntax => "invalid JSON",
            .expected_comma => "expected ','",
            .expected_colon => "expected ':'",
            .unexpected_end => "unexpected end of JSON",
            .missing_field => "missing required field",
            .wrong_type => "unexpected value type",
            .unknown_word => "unknown word",
            .invalid_value => "invalid value",
            .invalid_date => "invalid ISO 8601 date or time",
            .shape => "wrong number of items",
            .csv => "invalid CSV",
            .series => "too many series",
            .marks => "too many marks",
            .table_rows => "too many rows",
            .table_columns => "too many columns",
            .cell_bytes => "cell exceeds 256 bytes",
            .title_bytes => "title exceeds 120 bytes",
            .bins => "histogram needs 1 to 64 bins",
            .heatmap_side => "heatmap side exceeds 64 cells",
            .categories => "too many categories",
            .out_of_memory => "not enough memory",
        };
        try writer.print("{t}: line {d}, column {d}: {s}", .{
            failure.info, failure.line, failure.column, message,
        });
    }
};

pub fn info_of(word: []const u8) ?Info {
    return std.meta.stringToEnum(Info, word);
}

/// Pass an arena for the result. Successful slices live until that arena is reset.
/// Temporary JSON nodes and work buffers are released before returning.
pub fn parse(scratch: Allocator, info: Info, bytes: []const u8) Result {
    if (bytes.len > BLOCK_BYTES_MAX) return failed(info, bytes, .block_bytes, BLOCK_BYTES_MAX);
    var temporary: std.heap.ArenaAllocator = .init(scratch);
    defer temporary.deinit();
    var parser: Parser = .{ .bytes = bytes };
    return parser.decode(scratch, temporary.allocator(), info) catch |err| switch (err) {
        error.Invalid => failed(info, bytes, parser.reason, parser.offset),
        error.OutOfMemory => failed(info, bytes, .out_of_memory, parser.offset),
    };
}

fn failed(info: Info, bytes: []const u8, reason: Reason, offset: usize) Result {
    std.debug.assert(offset <= BLOCK_BYTES_MAX);
    var line: u32 = 1;
    var column: u32 = 1;
    for (bytes[0..offset]) |byte| {
        if (byte == '\n') {
            line += 1;
            column = 1;
        } else column += 1;
    }
    return .{ .failed = .{ .info = info, .reason = reason, .line = line, .column = column } };
}

const DecodeError = Allocator.Error || error{Invalid};
const NodeIndex = u32;
const Node = struct {
    value: union(enum) { object, array, string: []const u8, number: []const u8, bool: bool, nil },
    offset: u32,
    /// Exclusive end of the subtree. An object has alternating key and value nodes.
    end: NodeIndex,
};
const Children = struct {
    next_index: NodeIndex,
    end: NodeIndex,

    fn next(children: *Children, nodes: []const Node) ?NodeIndex {
        if (children.next_index == children.end) return null;
        std.debug.assert(children.next_index < children.end);
        const index = children.next_index;
        children.next_index = nodes[index].end;
        return index;
    }
};

const Parser = struct {
    bytes: []const u8,
    nodes: []const Node = &.{},
    reason: Reason = .syntax,
    offset: u32 = 0,

    fn fail(parser: *Parser, reason: Reason, offset: usize) error{Invalid} {
        parser.reason = reason;
        parser.offset = @intCast(offset);
        return error.Invalid;
    }

    fn reject(parser: *Parser, reason: Reason, index: NodeIndex) error{Invalid} {
        return parser.fail(reason, parser.nodes[index].offset);
    }

    fn decode(parser: *Parser, result: Allocator, work: Allocator, info: Info) DecodeError!Result {
        if (info == .table) {
            const trimmed = std.mem.trimStart(u8, parser.bytes, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') {
                return .{ .table = try parser.csv_table(result, work) };
            }
        }
        try parser.scan_json(work);
        return switch (info) {
            .chart => .{ .chart = try parser.chart(result, work) },
            .plot => .{ .plot = try parser.plot(result, work) },
            .table => .{ .table = try parser.json_table(result) },
        };
    }

    fn scan_json(parser: *Parser, work: Allocator) DecodeError!void {
        var scanner: std.json.Scanner = .initCompleteInput(work, parser.bytes);
        defer scanner.deinit();
        var stack: [JSON_DEPTH_MAX]NodeIndex = undefined;
        var depth: u8 = 0;
        var nodes: std.ArrayList(Node) = .empty;
        // Each token consumes at least one byte, except the final end-of-document token.
        for (0..parser.bytes.len + 1) |_| {
            const key = scanner.string_is_object_key;
            _ = scanner.peekNextTokenType() catch |err| switch (err) {
                error.BufferUnderrun => unreachable,
                error.UnexpectedEndOfInput => return parser.fail(.unexpected_end, scanner.cursor),
                error.SyntaxError => {
                    const reason: Reason = if (depth > 0 and scanner.state == .post_value)
                        (if (key) .expected_colon else .expected_comma)
                    else
                        .syntax;
                    return parser.fail(reason, scanner.cursor);
                },
            };
            const offset = scanner.cursor;
            const token = scanner.nextAlloc(work, .alloc_if_needed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnexpectedEndOfInput => return parser.fail(.unexpected_end, scanner.cursor),
                error.ValueTooLong => unreachable,
                error.SyntaxError => return parser.fail(.syntax, scanner.cursor),
            };
            switch (token) {
                .end_of_document => {
                    parser.nodes = nodes.items;
                    return;
                },
                .object_end, .array_end => {
                    depth -= 1;
                    nodes.items[stack[depth]].end = @intCast(nodes.items.len);
                },
                else => {
                    const index: NodeIndex = @intCast(nodes.items.len);
                    const value: @FieldType(Node, "value") = switch (token) {
                        .object_begin, .array_begin => blk: {
                            if (depth == JSON_DEPTH_MAX) return parser.fail(.depth, offset);
                            stack[depth] = index;
                            depth += 1;
                            break :blk if (token == .object_begin) .object else .array;
                        },
                        .string, .allocated_string => |label| .{ .string = label },
                        .number, .allocated_number => |literal| .{ .number = literal },
                        .true, .false => .{ .bool = token == .true },
                        .null => .nil,
                        else => unreachable,
                    };
                    try nodes.append(work, .{
                        .value = value,
                        .offset = @intCast(offset),
                        .end = index + 1,
                    });
                },
            }
        }
        unreachable;
    }

    fn children(parser: *const Parser, index: NodeIndex) Children {
        return .{ .next_index = index + 1, .end = parser.nodes[index].end };
    }

    fn field(parser: *Parser, index: NodeIndex, name: []const u8) DecodeError!?NodeIndex {
        if (parser.nodes[index].value != .object) return parser.reject(.wrong_type, index);
        var found: ?NodeIndex = null;
        var members = parser.children(index);
        while (members.next(parser.nodes)) |key| {
            const value = members.next(parser.nodes).?;
            if (std.mem.eql(u8, parser.nodes[key].value.string, name)) {
                if (found != null) return parser.reject(.invalid_value, key);
                found = value;
            }
        }
        return found;
    }

    fn required(parser: *Parser, index: NodeIndex, name: []const u8) DecodeError!NodeIndex {
        return try parser.field(index, name) orelse parser.reject(.missing_field, index);
    }

    fn word(parser: *Parser, comptime Enum: type, index: NodeIndex) DecodeError!Enum {
        const value = parser.nodes[index].value;
        if (value != .string) return parser.reject(.wrong_type, index);
        return std.meta.stringToEnum(Enum, value.string) orelse parser.reject(.unknown_word, index);
    }

    fn text(
        parser: *Parser,
        result: Allocator,
        index: NodeIndex,
        reason: Reason,
    ) DecodeError![]const u8 {
        const value = parser.nodes[index].value;
        if (value != .string) return parser.reject(.wrong_type, index);
        const limit: usize = if (reason == .title_bytes) TITLE_BYTES_MAX else CELL_BYTES_MAX;
        if (value.string.len > limit) return parser.reject(reason, index);
        return result.dupe(u8, value.string);
    }

    fn optional_text(
        parser: *Parser,
        result: Allocator,
        index: NodeIndex,
        name: []const u8,
        reason: Reason,
    ) DecodeError![]const u8 {
        const item = try parser.field(index, name) orelse return "";
        return parser.text(result, item, reason);
    }

    fn boolean(parser: *Parser, name: []const u8, default: bool) DecodeError!bool {
        const index = try parser.field(0, name) orelse return default;
        const value = parser.nodes[index].value;
        return if (value == .bool) value.bool else parser.reject(.wrong_type, index);
    }

    fn array_count(
        parser: *Parser,
        index: NodeIndex,
        limit: usize,
        reason: Reason,
    ) DecodeError!u32 {
        if (parser.nodes[index].value != .array) return parser.reject(.wrong_type, index);
        var items = parser.children(index);
        var count: u32 = 0;
        while (items.next(parser.nodes)) |item| : (count += 1) {
            if (count == limit) return parser.reject(reason, item);
        }
        return count;
    }

    fn chart(parser: *Parser, result: Allocator, work: Allocator) DecodeError!ChartSpec {
        const kind = try parser.word(ChartKind, try parser.required(0, "type"));
        const axis_kind: AxisType = if (kind == .pie or kind == .heatmap) .category else .linear;
        var x = try parser.axis(result, "x", axis_kind);
        var y = try parser.axis(result, "y", if (kind == .heatmap) .category else .linear);
        var chart_spec: ChartSpec = .{
            .kind = kind,
            .title = try parser.optional_text(result, 0, "title", .title_bytes),
            .x = undefined,
            .y = undefined,
            .unit = try parser.optional_text(result, 0, "unit", .cell_bytes),
            .legend = undefined,
            .stacked = try parser.boolean("stacked", false),
        };
        if (chart_spec.stacked and kind != .area and kind != .bar) {
            return parser.reject(.invalid_value, (try parser.field(0, "stacked")).?);
        }
        switch (kind) {
            .histogram => chart_spec.histogram = try parser.histogram(result, work),
            .heatmap => {
                try parser.check_axis_kind("x", x, .category);
                try parser.check_axis_kind("y", y, .category);
                chart_spec.heatmap = try parser.heatmap(result, &x, &y);
            },
            else => {
                if (kind == .pie) try parser.check_axis_kind("x", x, .category);
                const index = try parser.required(0, "series");
                const count = try parser.array_count(index, SERIES_MAX, .series);
                if (kind == .pie and count != 1) return parser.reject(.shape, index);
                const series = try result.alloc(Series, count);
                var items = parser.children(index);
                for (series) |*out| {
                    const item = items.next(parser.nodes).?;
                    const name = try parser.optional_text(result, item, "name", .cell_bytes);
                    const data = try parser.required(item, "points");
                    out.* = try parser.points(result, work, data, .{
                        .x = &x,
                        .y = &y,
                        .extrema = kind == .line or kind == .area or kind == .sparkline,
                    });
                    out.name = name;
                }
                chart_spec.series = series;
            },
        }
        chart_spec.x = try x.finish(result);
        chart_spec.y = try y.finish(result);
        chart_spec.legend = try parser.boolean("legend", chart_spec.series.len >= 2);
        return chart_spec;
    }

    fn plot(parser: *Parser, result: Allocator, work: Allocator) DecodeError!PlotSpec {
        var x = try parser.axis(result, "x", .linear);
        var y = try parser.axis(result, "y", .linear);
        const index = try parser.required(0, "marks");
        const count = try parser.array_count(index, MARKS_MAX, .marks);
        const marks = try result.alloc(Mark, count);
        var items = parser.children(index);
        for (marks) |*mark| {
            const item = items.next(parser.nodes).?;
            const kind = try parser.word(MarkKind, try parser.required(item, "type"));
            const color = if (try parser.field(item, "color")) |color_index|
                try parser.word(Color, color_index)
            else
                null;
            const label = try parser.optional_text(result, item, "label", .cell_bytes);
            const data = try parser.points(result, work, try parser.required(item, "data"), .{
                .x = &x,
                .y = &y,
                .extrema = kind == .line or kind == .area,
            });
            mark.* = .{
                .kind = kind,
                .color = color,
                .label = label,
                .data = data.points,
                .dropped = data.dropped,
                .downsampled_from = data.downsampled_from,
            };
        }
        return .{ .x = try x.finish(result), .y = try y.finish(result), .marks = marks };
    }

    fn json_table(parser: *Parser, result: Allocator) DecodeError!TableSpec {
        const column_index = try parser.required(0, "columns");
        const column_count = try parser.array_count(
            column_index,
            TABLE_COLUMNS_MAX,
            .table_columns,
        );
        if (column_count == 0) return parser.reject(.shape, column_index);
        const columns = try result.alloc(Column, column_count);
        var column_items = parser.children(column_index);
        for (columns) |*column| {
            const item = column_items.next(parser.nodes).?;
            const name = try parser.required(item, "name");
            column.* = .{ .name = try parser.text(result, name, .cell_bytes) };
            if (try parser.field(item, "align")) |alignment| {
                column.alignment = try parser.word(Alignment, alignment);
            }
            if (try parser.field(item, "type")) |kind| {
                column.kind = try parser.word(ColumnType, kind);
            }
        }
        const row_index = try parser.required(0, "rows");
        const row_count = try parser.array_count(row_index, TABLE_ROWS_MAX, .table_rows);
        const cells = try result.alloc([]const u8, row_count * column_count);
        var rows = parser.children(row_index);
        for (0..row_count) |row_number| {
            const item = rows.next(parser.nodes).?;
            const count = try parser.array_count(item, TABLE_COLUMNS_MAX, .table_columns);
            if (count != column_count) return parser.reject(.shape, item);
            var row_cells = parser.children(item);
            for (cells[row_number * column_count ..][0..column_count], columns) |*cell, column| {
                const index = row_cells.next(parser.nodes).?;
                cell.* = try parser.json_cell(result, index, column.kind);
            }
        }
        return .{
            .columns = columns,
            .cells = cells,
            .row_count = @intCast(row_count),
            .caption = try parser.optional_text(result, 0, "caption", .title_bytes),
        };
    }

    fn json_cell(
        parser: *Parser,
        result: Allocator,
        index: NodeIndex,
        kind: ColumnType,
    ) DecodeError![]const u8 {
        const bytes = switch (parser.nodes[index].value) {
            .number => |bytes| bytes,
            .nil => return "",
            .string => |bytes| blk: {
                if (kind == .number) return parser.reject(.wrong_type, index);
                break :blk bytes;
            },
            .bool => |value| blk: {
                if (kind == .number) return parser.reject(.wrong_type, index);
                break :blk if (value) "true" else "false";
            },
            else => return parser.reject(.wrong_type, index),
        };
        if (bytes.len > CELL_BYTES_MAX) return parser.reject(.cell_bytes, index);
        return result.dupe(u8, bytes);
    }

    fn csv_table(parser: *Parser, result: Allocator, work: Allocator) DecodeError!TableSpec {
        if (parser.bytes.len == 0) return parser.fail(.csv, 0);
        const storage = try result.alloc(u8, parser.bytes.len);
        var csv: Csv = .{ .storage = storage };
        var header: [TABLE_COLUMNS_MAX]Column = undefined;
        var width: u8 = 0;
        while (width < TABLE_COLUMNS_MAX) {
            header[width] = .{ .name = try csv.field(parser) };
            width += 1;
            if (try csv.end_record(parser)) break;
        } else return parser.fail(.table_columns, csv.cursor);
        var cells: std.ArrayList([]const u8) = .empty;
        var row_count: u16 = 0;
        while (csv.cursor < parser.bytes.len) : (row_count += 1) {
            if (row_count == TABLE_ROWS_MAX) return parser.fail(.table_rows, csv.cursor);
            for (0..width) |column| {
                try cells.append(work, try csv.field(parser));
                const end = try csv.end_record(parser);
                if (end != (column + 1 == width)) {
                    const reason: Reason = if (!end and width == TABLE_COLUMNS_MAX)
                        .table_columns
                    else
                        .shape;
                    return parser.fail(reason, csv.cursor);
                }
            }
        }
        return .{
            .columns = try result.dupe(Column, header[0..width]),
            .cells = try result.dupe([]const u8, cells.items),
            .row_count = row_count,
        };
    }

    fn axis(
        parser: *Parser,
        result: Allocator,
        name: []const u8,
        default: AxisType,
    ) DecodeError!AxisBuild {
        var out: AxisBuild = .{ .spec = .{ .kind = default } };
        const index = try parser.field(0, name) orelse return out;
        const categories = try parser.field(index, "categories");
        if (try parser.field(index, "type")) |item| {
            out.spec.kind = try parser.word(AxisType, item);
        } else if (categories != null) out.spec.kind = .category;
        out.spec.label = try parser.optional_text(result, index, "label", .cell_bytes);
        if (categories) |list| {
            if (out.spec.kind != .category) return parser.reject(.invalid_value, list);
            const count = try parser.array_count(list, CATEGORIES_MAX, .categories);
            var items = parser.children(list);
            for (0..count) |_| {
                const item = items.next(parser.nodes).?;
                const label = try parser.text(result, item, .cell_bytes);
                if (out.find(label) != null) return parser.reject(.invalid_value, item);
                out.append(label);
            }
            out.explicit = true;
        }
        return out;
    }

    fn check_axis_kind(
        parser: *Parser,
        name: []const u8,
        axis_build: AxisBuild,
        kind: AxisType,
    ) DecodeError!void {
        if (axis_build.spec.kind == kind) return;
        const index = (try parser.field(0, name)).?;
        return parser.reject(.invalid_value, try parser.field(index, "type") orelse index);
    }

    fn number(parser: *Parser, index: NodeIndex) DecodeError!f64 {
        const value = parser.nodes[index].value;
        return switch (value) {
            .number => |bytes| std.fmt.parseFloat(f64, bytes) catch
                parser.reject(.invalid_value, index),
            .string => |bytes| nonfinite_text(bytes) orelse parser.reject(.wrong_type, index),
            else => parser.reject(.wrong_type, index),
        };
    }

    fn category_text(parser: *Parser, index: NodeIndex) DecodeError![]const u8 {
        const value = parser.nodes[index].value;
        if (value != .string) return parser.reject(.wrong_type, index);
        if (value.string.len > CELL_BYTES_MAX) return parser.reject(.cell_bytes, index);
        return value.string;
    }

    fn coordinate(parser: *Parser, index: NodeIndex, kind: AxisType) DecodeError!f64 {
        const value = parser.nodes[index].value;
        return switch (kind) {
            .category => blk: {
                _ = try parser.category_text(index);
                break :blk 0;
            },
            .time => if (value == .string)
                nonfinite_text(value.string) orelse iso_seconds(value.string) orelse
                    parser.reject(.invalid_date, index)
            else
                parser.number(index),
            .linear, .log => parser.number(index),
        };
    }

    fn category_index(
        parser: *Parser,
        result: Allocator,
        index: NodeIndex,
        axis_build: *AxisBuild,
    ) DecodeError!f64 {
        const label = parser.nodes[index].value.string;
        if (axis_build.find(label)) |found| return @floatFromInt(found);
        if (axis_build.explicit) return parser.reject(.invalid_value, index);
        if (axis_build.count == CATEGORIES_MAX) return parser.reject(.categories, index);
        const category = axis_build.count;
        axis_build.append(try result.dupe(u8, label));
        return @floatFromInt(category);
    }

    const PointOptions = struct { x: *AxisBuild, y: *AxisBuild, extrema: bool };

    fn points(
        parser: *Parser,
        result: Allocator,
        work: Allocator,
        index: NodeIndex,
        options: PointOptions,
    ) DecodeError!Series {
        const count = try parser.array_count(index, BLOCK_BYTES_MAX, .block_bytes);
        const values = try work.alloc(Point, count);
        defer work.free(values);
        var items = parser.children(index);
        var used: u32 = 0;
        for (0..count) |_| {
            const pair = items.next(parser.nodes).?;
            if (try parser.array_count(pair, 2, .shape) != 2) return parser.reject(.shape, pair);
            var parts = parser.children(pair);
            const x_index = parts.next(parser.nodes).?;
            const y_index = parts.next(parser.nodes).?;
            var x = try parser.coordinate(x_index, options.x.spec.kind);
            var y = try parser.coordinate(y_index, options.y.spec.kind);
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) continue;
            if (options.x.spec.kind == .category) {
                x = try parser.category_index(result, x_index, options.x);
            }
            if (options.y.spec.kind == .category) {
                y = try parser.category_index(result, y_index, options.y);
            }
            values[used] = .{ .x = x, .y = y };
            used += 1;
        }
        const out = try result.alloc(Point, @min(POINTS_PER_SERIES_MAX, used));
        if (used == out.len) {
            @memcpy(out, values[0..used]);
        } else if (options.extrema) {
            sample_extrema(out, values[0..used]);
        } else {
            for (out, 0..) |*point, n| point.* = values[stride_index(n, used)];
        }
        return .{
            .name = "",
            .points = out,
            .dropped = count - used,
            .downsampled_from = if (used > out.len) used else null,
        };
    }

    fn histogram(parser: *Parser, result: Allocator, work: Allocator) DecodeError!Histogram {
        var bins: u8 = 20;
        if (try parser.field(0, "bins")) |item| {
            const value = parser.nodes[item].value;
            if (value != .number) return parser.reject(.wrong_type, item);
            bins = std.fmt.parseInt(u8, value.number, 10) catch return parser.reject(.bins, item);
            if (bins == 0 or bins > HISTOGRAM_BINS_MAX) return parser.reject(.bins, item);
        }
        const index = try parser.required(0, "values");
        const count = try parser.array_count(index, BLOCK_BYTES_MAX, .block_bytes);
        const values = try work.alloc(f64, count);
        defer work.free(values);
        var used: u32 = 0;
        var items = parser.children(index);
        for (0..count) |_| {
            const value = try parser.number(items.next(parser.nodes).?);
            if (!std.math.isFinite(value)) continue;
            values[used] = value;
            used += 1;
        }
        const out = try result.alloc(f64, @min(used, POINTS_PER_SERIES_MAX));
        if (used == out.len) @memcpy(out, values[0..used]) else {
            for (out, 0..) |*value, n| value.* = values[stride_index(n, used)];
        }
        return .{
            .values = out,
            .bins = bins,
            .dropped = count - used,
            .downsampled_from = if (used > out.len) used else null,
        };
    }

    fn heatmap(
        parser: *Parser,
        result: Allocator,
        x: *const AxisBuild,
        y: *const AxisBuild,
    ) DecodeError!Heatmap {
        const index = try parser.required(0, "values");
        const rows = try parser.array_count(index, HEATMAP_SIDE_MAX, .heatmap_side);
        if (!x.explicit or !y.explicit or rows != y.count) return parser.reject(.shape, index);
        const values = try result.alloc(?f64, @as(usize, x.count) * rows);
        var dropped: u32 = 0;
        var rows_iter = parser.children(index);
        for (0..rows) |row| {
            const row_index = rows_iter.next(parser.nodes).?;
            const columns = try parser.array_count(row_index, HEATMAP_SIDE_MAX, .heatmap_side);
            if (columns != x.count) return parser.reject(.shape, row_index);
            var items = parser.children(row_index);
            for (values[row * columns ..][0..columns]) |*out| {
                const number_value = try parser.number(items.next(parser.nodes).?);
                out.* = if (std.math.isFinite(number_value)) number_value else null;
                if (out.* == null) dropped += 1;
            }
        }
        return .{ .values = values, .dropped = dropped };
    }
};

const Csv = struct {
    storage: []u8,
    cursor: u32 = 0,
    written: u32 = 0,

    /// Decode a field in one pass. Separators between fields are owned by end_record.
    fn field(csv: *Csv, parser: *Parser) DecodeError![]const u8 {
        const start = csv.cursor;
        const out_start = csv.written;
        const bytes = parser.bytes;
        const quoted = start < bytes.len and bytes[start] == '"';
        if (quoted) csv.cursor += 1;
        var closed = !quoted;
        while (csv.cursor < bytes.len) {
            const byte = bytes[csv.cursor];
            if (quoted) {
                if (byte == '"') {
                    csv.cursor += 1;
                    if (csv.cursor == bytes.len or bytes[csv.cursor] != '"') {
                        closed = true;
                        break;
                    }
                }
            } else switch (byte) {
                ',', '\r', '\n' => break,
                '"' => return parser.fail(.csv, csv.cursor),
                else => {},
            }
            if (csv.written - out_start == CELL_BYTES_MAX) {
                return parser.fail(.cell_bytes, csv.cursor);
            }
            csv.storage[csv.written] = byte;
            csv.written += 1;
            csv.cursor += 1;
        }
        if (!closed) return parser.fail(.csv, csv.cursor);
        const decoded = csv.storage[out_start..csv.written];
        if (!std.unicode.utf8ValidateSlice(decoded)) return parser.fail(.csv, start);
        return decoded;
    }

    fn end_record(csv: *Csv, parser: *Parser) DecodeError!bool {
        const bytes = parser.bytes;
        if (csv.cursor == bytes.len) return true;
        switch (bytes[csv.cursor]) {
            ',' => {
                csv.cursor += 1;
                return false;
            },
            '\n' => csv.cursor += 1,
            '\r' => {
                if (csv.cursor + 1 == bytes.len or bytes[csv.cursor + 1] != '\n') {
                    return parser.fail(.csv, csv.cursor);
                }
                csv.cursor += 2;
            },
            else => return parser.fail(.csv, csv.cursor),
        }
        return true;
    }
};

const AxisBuild = struct {
    spec: Axis,
    names: [CATEGORIES_MAX][]const u8 = undefined,
    count: u8 = 0,
    explicit: bool = false,

    fn find(axis_build: *const AxisBuild, name: []const u8) ?u8 {
        for (axis_build.names[0..axis_build.count], 0..) |existing, index| {
            if (std.mem.eql(u8, existing, name)) return @intCast(index);
        }
        return null;
    }

    fn append(axis_build: *AxisBuild, name: []const u8) void {
        std.debug.assert(axis_build.count < CATEGORIES_MAX);
        axis_build.names[axis_build.count] = name;
        axis_build.count += 1;
    }

    fn finish(axis_build: *const AxisBuild, result: Allocator) Allocator.Error!Axis {
        var spec = axis_build.spec;
        spec.categories = try result.dupe([]const u8, axis_build.names[0..axis_build.count]);
        return spec;
    }
};

fn stride_index(index: usize, count: u32) usize {
    std.debug.assert(index < POINTS_PER_SERIES_MAX);
    std.debug.assert(count > POINTS_PER_SERIES_MAX);
    std.debug.assert(count <= BLOCK_BYTES_MAX);
    // Keep the endpoints and distribute rounding error over the whole series.
    return @divFloor(index * (count - 1), POINTS_PER_SERIES_MAX - 1);
}

fn less_x(_: void, a: Point, b: Point) bool {
    return a.x < b.x;
}

fn sample_extrema(out: []Point, values: []Point) void {
    std.debug.assert(out.len == POINTS_PER_SERIES_MAX);
    std.debug.assert(values.len <= BLOCK_BYTES_MAX);
    std.debug.assert(values.len > out.len);
    // Stable sort keeps the input order when two samples share an x coordinate.
    std.mem.sort(Point, values, {}, less_x);
    const buckets = POINTS_PER_SERIES_MAX / 2;
    for (0..buckets) |bucket| {
        const start = @divFloor(bucket * values.len, buckets);
        const end = @divFloor((bucket + 1) * values.len, buckets);
        var min = start;
        var max = end - 1;
        for (start..end) |index| {
            if (values[index].y < values[min].y) min = index;
            if (values[index].y > values[max].y) max = index;
        }
        // A flat bucket retains both ends. Otherwise the extrema are distinct.
        out[2 * bucket] = values[@min(min, max)];
        out[2 * bucket + 1] = values[@max(min, max)];
    }
}

fn nonfinite_text(bytes: []const u8) ?f64 {
    if (bytes.len < 3 or bytes.len > 9) return null;
    const value = std.fmt.parseFloat(f64, bytes) catch return null;
    return if (std.math.isFinite(value)) null else value;
}

fn digits(bytes: []const u8) ?i64 {
    std.debug.assert(bytes.len <= 4);
    if (bytes.len == 0) return null;
    var value: i64 = 0;
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        value = value * 10 + byte - '0';
    }
    return value;
}

fn days_before_year(year: i64) i64 {
    return year * 365 + @divFloor(year + 3, 4) - @divFloor(year + 99, 100) +
        @divFloor(year + 399, 400);
}

fn iso_seconds(bytes: []const u8) ?f64 {
    if (bytes.len < 10 or bytes[4] != '-' or bytes[7] != '-') return null;
    const year = digits(bytes[0..4]) orelse return null;
    const month = digits(bytes[5..7]) orelse return null;
    const day = digits(bytes[8..10]) orelse return null;
    if (month < 1 or month > 12 or day < 1) return null;
    const leap = days_before_year(year + 1) - days_before_year(year) == 366;
    const month_days = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var days = days_before_year(year) - days_before_year(1970) + day - 1;
    const month_index: usize = @intCast(month - 1);
    if (day > month_days[month_index]) return null;
    for (month_days[0..month_index]) |length| days += length;
    const midnight: f64 = @floatFromInt(days * 86400);
    if (bytes.len == 10) return midnight;
    if (bytes[10] != 'T' and bytes[10] != 't') return null;
    return midnight + (iso_time(bytes[11..]) orelse return null);
}

fn iso_time(bytes: []const u8) ?f64 {
    if (bytes.len < 5 or bytes[2] != ':') return null;
    const hour = digits(bytes[0..2]) orelse return null;
    const minute = digits(bytes[3..5]) orelse return null;
    if (hour > 23 or minute > 59) return null;
    var seconds: f64 = @floatFromInt(hour * 3600 + minute * 60);
    var end: usize = 5;
    if (end < bytes.len and bytes[end] == ':') {
        if (bytes.len < 8) return null;
        const second = digits(bytes[6..8]) orelse return null;
        if (second > 59) return null;
        seconds += @floatFromInt(second);
        end = 8;
        if (end < bytes.len and (bytes[end] == '.' or bytes[end] == ',')) {
            end += 1;
            const start = end;
            var scale: f64 = 0.1;
            while (end < bytes.len and std.ascii.isDigit(bytes[end])) : (end += 1) {
                seconds += @as(f64, @floatFromInt(bytes[end] - '0')) * scale;
                scale *= 0.1;
            }
            if (start == end) return null;
        }
    }
    if (end == bytes.len) return seconds; // A local form has no viewer-dependent offset.
    const offset = iso_offset(bytes[end..]) orelse return null;
    return seconds - @as(f64, @floatFromInt(offset));
}

fn iso_offset(bytes: []const u8) ?i64 {
    if (bytes.len == 1 and (bytes[0] == 'Z' or bytes[0] == 'z')) return 0;
    if (bytes.len < 3 or (bytes[0] != '+' and bytes[0] != '-')) return null;
    const hour = digits(bytes[1..3]) orelse return null;
    const minute = switch (bytes.len) {
        3 => 0,
        5 => digits(bytes[3..5]) orelse return null,
        6 => if (bytes[3] == ':') digits(bytes[4..6]) orelse return null else return null,
        else => return null,
    };
    if (hour > 23 or minute > 59) return null;
    const magnitude = hour * 3600 + minute * 60;
    return if (bytes[0] == '-') -magnitude else magnitude;
}
