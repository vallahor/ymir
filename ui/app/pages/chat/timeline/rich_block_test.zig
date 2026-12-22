const std = @import("std");
const rich = @import("rich_block.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;

fn parse_chart(arena: *std.heap.ArenaAllocator, bytes: []const u8) !rich.ChartSpec {
    const result = rich.parse(arena.allocator(), .chart, bytes);
    try equal(.chart, std.meta.activeTag(result));
    return result.chart;
}

fn failure(
    arena: *std.heap.ArenaAllocator,
    info: rich.Info,
    bytes: []const u8,
    reason: rich.Reason,
) !rich.Failure {
    const result = rich.parse(arena.allocator(), info, bytes);
    try equal(.failed, std.meta.activeTag(result));
    try equal(reason, result.failed.reason);
    return result.failed;
}

test "rich_block: fence words are exact" {
    try equal(.chart, rich.info_of("chart"));
    try equal(.plot, rich.info_of("plot"));
    try equal(.table, rich.info_of("table"));
    try equal(null, rich.info_of("Chart"));
    try equal(null, rich.info_of("chart more"));
}

test "rich_block: line chart options and finite numbers" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try parse_chart(&arena,
        \\{"type":"line","title":"Lat\u0065ncy","x":{"label":"time","type":"time"},
        \\ "y":{"label":"ms","type":"log"},"unit":"ms","legend":true,
        \\ "series":[{"name":"p50","points":[[1700000000,12.5],[1700000060,13.1]]}]}
    );
    try equal(.line, chart.kind);
    try strings("Latency", chart.title);
    try equal(.time, chart.x.kind);
    try equal(.log, chart.y.kind);
    try strings("time", chart.x.label);
    try strings("ms", chart.unit);
    try expect(chart.legend);
    try expect(!chart.stacked);
    try strings("p50", chart.series[0].name);
    try equal(rich.Point{ .x = 1700000060, .y = 13.1 }, chart.series[0].points[1]);
}

test "rich_block: bar stacks, categories share indices, and legend defaults on" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try parse_chart(&arena,
        \\{"type":"bar","stacked":true,"x":{"type":"category"},"series":[
        \\ {"points":[["b",1],["a",2]]},{"points":[["a",3],["b",4]]}]}
    );
    try expect(chart.stacked);
    try expect(chart.legend);
    try strings("b", chart.x.categories[0]);
    try strings("a", chart.x.categories[1]);
    try equal(1, chart.series[1].points[0].x);
    try equal(0, chart.series[1].points[1].x);
}

test "rich_block: pie has one series and uses slice names" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bytes =
        \\{"type":"pie","series":[{"points":[["A",1]]}]}
    ;
    const chart = try parse_chart(&arena, bytes);
    try equal(.category, chart.x.kind);
    try strings("A", chart.x.categories[0]);
    try expect(!chart.legend);
    _ = try failure(&arena, .chart, "{\"type\":\"pie\",\"series\":[]}", .shape);
}

test "rich_block: sparkline and linear defaults" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try parse_chart(&arena, "{\"type\":\"sparkline\",\"series\":[]}");
    try equal(.sparkline, chart.kind);
    try equal(.linear, chart.x.kind);
    try equal(.linear, chart.y.kind);
}

test "rich_block: time accepts dates, time zones and fractional seconds" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try parse_chart(&arena,
        \\{"type":"area","x":{"type":"time"},"series":[{"points":[
        \\ ["1969-12-31",0],["2000-02-29",0],["1970-01-01T02:30:01.25+02:30",0],
        \\ ["1969-12-31T20:30:00-0330",0],["1970-01-01T00:00:03Z",0]]}]}
    );
    const points = chart.series[0].points;
    try equal(-86400, points[0].x);
    try equal(951782400, points[1].x);
    try equal(1.25, points[2].x);
    try equal(0, points[3].x);
    try equal(3, points[4].x);
}

test "rich_block: non-finite samples drop but finite numbers remain" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try parse_chart(&arena,
        \\{"type":"scatter","series":[{"points":[[1,2],["NaN",1],[0,"-Inf"],[1e999,1],
        \\ [0,9999999999999999999999999999999]]}]}
    );
    try equal(3, chart.series[0].dropped);
    try equal(2, chart.series[0].points.len);
    try equal(null, chart.series[0].downsampled_from);
}

test "rich_block: histogram bins default to twenty" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const hist = (try parse_chart(&arena,
        \\{"type":"histogram","values":[1,"Infinity",3,1e999]}
    )).histogram.?;
    try equal(20, hist.bins);
    try equal(2, hist.dropped);
    try std.testing.expectEqualSlices(f64, &.{ 1, 3 }, hist.values);
}

test "rich_block: histogram bins at and over the limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const at = try parse_chart(&arena, "{\"type\":\"histogram\",\"values\":[],\"bins\":64}");
    try equal(rich.HISTOGRAM_BINS_MAX, at.histogram.?.bins);
    _ = try failure(&arena, .chart, "{\"type\":\"histogram\",\"values\":[],\"bins\":65}", .bins);
    _ = try failure(&arena, .chart, "{\"type\":\"histogram\",\"values\":[],\"bins\":0}", .bins);
}

test "rich_block: heatmap has row-major cells and holes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try parse_chart(&arena,
        \\{"type":"heatmap","x":{"categories":["east","west"]},"y":{"categories":["cold","hot"]},
        \\ "values":[[1,2],[3,"NaN"]]}
    );
    try equal(.category, chart.x.kind);
    try strings("hot", chart.y.categories[1]);
    try equal(1, chart.heatmap.?.dropped);
    try std.testing.expectEqualSlices(?f64, &.{ 1, 2, 3, null }, chart.heatmap.?.values);
}

test "rich_block: block bytes at and over the limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const valid = "{\"type\":\"line\",\"series\":[]}";
    var bytes: [rich.BLOCK_BYTES_MAX + 1]u8 = @splat(' ');
    @memcpy(bytes[0..valid.len], valid);
    _ = try parse_chart(&arena, bytes[0..rich.BLOCK_BYTES_MAX]);
    _ = try failure(&arena, .chart, &bytes, .block_bytes);
}

test "rich_block: depth at and over the limit includes unused fields" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const at = "{\"type\":\"line\",\"series\":[],\"extra\":[[[[[[[0]]]]]]] }";
    const over = "{\"type\":\"line\",\"series\":[],\"extra\":[[[[[[[[0]]]]]]]] }";
    _ = try parse_chart(&arena, at);
    _ = try failure(&arena, .chart, over, .depth);
}

fn repeated(writer: *std.Io.Writer, item: []const u8, count: usize) !void {
    try writer.writeByte('[');
    for (0..count) |index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll(item);
    }
    try writer.writeByte(']');
}

test "rich_block: series at and over the limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [512]u8 = undefined;
    for (rich.SERIES_MAX..rich.SERIES_MAX + 2) |count| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"type\":\"line\",\"series\":");
        try repeated(&writer, "{\"points\":[]}", count);
        try writer.writeByte('}');
        if (count == rich.SERIES_MAX) {
            try equal(count, (try parse_chart(&arena, writer.buffered())).series.len);
        } else _ = try failure(&arena, .chart, writer.buffered(), .series);
    }
}

test "rich_block: title bytes at and over the limit after decoding" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;
    for (rich.TITLE_BYTES_MAX..rich.TITLE_BYTES_MAX + 2) |count| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"type\":\"line\",\"series\":[],\"title\":\"");
        for (0..count) |_| try writer.writeAll("\\u0041");
        try writer.writeAll("\"}");
        if (count == rich.TITLE_BYTES_MAX) {
            try equal(count, (try parse_chart(&arena, writer.buffered())).title.len);
        } else _ = try failure(&arena, .chart, writer.buffered(), .title_bytes);
    }
}

fn sample_chart(writer: *std.Io.Writer, kind: rich.ChartKind, count: usize) !void {
    try writer.print("{{\"type\":\"{t}\",\"series\":[{{\"points\":[", .{kind});
    for (0..count) |index| {
        const x = count - 1 - index;
        const y: i32 = switch (x) {
            11 => -1000,
            12 => 2000,
            else => 0,
        };
        if (index > 0) try writer.writeByte(',');
        try writer.print("[{d},{d}]", .{ x, y });
    }
    try writer.writeAll("]}]}");
}

test "rich_block: point count at the limit preserves source order" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [rich.BLOCK_BYTES_MAX]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try sample_chart(&writer, .line, rich.POINTS_PER_SERIES_MAX);
    const chart = try parse_chart(&arena, writer.buffered());
    try equal(rich.POINTS_PER_SERIES_MAX, chart.series[0].points.len);
    try equal(null, chart.series[0].downsampled_from);
    try equal(rich.POINTS_PER_SERIES_MAX - 1, chart.series[0].points[0].x);
}

test "rich_block: line and area retain both extrema in x order" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [rich.BLOCK_BYTES_MAX]u8 = undefined;
    const count = 4096;
    for ([_]rich.ChartKind{ .line, .area }) |kind| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try sample_chart(&writer, kind, count);
        const sample = (try parse_chart(&arena, writer.buffered())).series[0];
        try equal(rich.POINTS_PER_SERIES_MAX, sample.points.len);
        try equal(count, sample.downsampled_from.?);
        try equal(-1000, sample.points[5].y);
        try equal(2000, sample.points[6].y);
        for (sample.points[0 .. sample.points.len - 1], sample.points[1..]) |a, b| {
            try expect(a.x <= b.x);
        }
    }
}

test "rich_block: scatter over the point limit strides through source order" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [rich.BLOCK_BYTES_MAX]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const count = 4096;
    try sample_chart(&writer, .scatter, count);
    const sample = (try parse_chart(&arena, writer.buffered())).series[0];
    try equal(rich.POINTS_PER_SERIES_MAX, sample.points.len);
    try equal(count, sample.downsampled_from.?);
    try equal(count - 1, sample.points[0].x);
    try equal(count - 3, sample.points[1].x);
    try equal(0, sample.points[sample.points.len - 1].x);
}

test "rich_block: unknown chart and axis words point to their own tokens" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const chart = try failure(&arena, .chart, "{\n \"type\": \"sine\"}", .unknown_word);
    try equal(2, chart.line);
    try equal(10, chart.column);
    const axis = try failure(&arena, .chart,
        \\{"type":"line","series":[],
        \\ "x":{"type":"sine"}}
    , .unknown_word);
    try equal(2, axis.line);
    try equal(14, axis.column);
}

test "rich_block: missing comma has a positioned message" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bytes = "{\n\"type\":\"bar\"\n \"series\":[]}";
    const err = try failure(&arena, .chart, bytes, .expected_comma);
    var buffer: [100]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try err.write(&writer);
    try strings("chart: line 3, column 2: expected ','", writer.buffered());
}

test "rich_block: malformed JSON and EOF report different reasons" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try failure(&arena, .chart, "{\"type\" = \"line\"}", .expected_colon);
    _ = try failure(&arena, .chart, "{\"type\": [}", .syntax);
    _ = try failure(&arena, .chart, "{\"type\":\"line\"", .unexpected_end);
}

test "rich_block: semantic failures distinguish type, field, shape and date" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try failure(&arena, .chart, "[]", .wrong_type);
    _ = try failure(&arena, .chart, "{}", .missing_field);
    _ = try failure(&arena, .chart, "{\"type\":\"line\",\"type\":\"bar\"}", .invalid_value);
    _ = try failure(&arena, .chart,
        \\{"type":"line","series":[{"points":[[1]]}]}
    , .shape);
    _ = try failure(&arena, .chart,
        \\{"type":"line","x":{"type":"time"},"series":[{"points":[["1900-02-29",1]]}]}
    , .invalid_date);
}

test "rich_block: heatmap dimensions at and over the side limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [rich.BLOCK_BYTES_MAX]u8 = undefined;
    for (0..3) |example| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"type\":\"heatmap\",\"x\":{\"categories\":");
        try categories(&writer, rich.HEATMAP_SIDE_MAX);
        try writer.writeAll("},\"y\":{\"categories\":");
        try categories(&writer, rich.HEATMAP_SIDE_MAX);
        try writer.writeAll("},\"values\":[");
        const rows: usize = rich.HEATMAP_SIDE_MAX + @as(usize, @intFromBool(example == 1));
        const columns: usize = rich.HEATMAP_SIDE_MAX + @as(usize, @intFromBool(example == 2));
        for (0..rows) |index| {
            if (index != 0) try writer.writeByte(',');
            try repeated(&writer, "1", columns);
        }
        try writer.writeAll("]}");
        if (example == 0) {
            const chart = try parse_chart(&arena, writer.buffered());
            try equal(rows * columns, chart.heatmap.?.values.len);
        } else _ = try failure(&arena, .chart, writer.buffered(), .heatmap_side);
    }
    _ = try failure(&arena, .chart,
        \\{"type":"heatmap","x":{"categories":["a"]},"y":{"categories":["b"]},"values":[[]]}
    , .shape);
}

fn categories(writer: *std.Io.Writer, count: usize) !void {
    try writer.writeByte('[');
    for (0..count) |index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("\"c{d}\"", .{index});
    }
    try writer.writeByte(']');
}

test "rich_block: explicit and inferred categories at and over the limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    for (rich.CATEGORIES_MAX..rich.CATEGORIES_MAX + 2) |count| {
        for ([_]bool{ true, false }) |explicit| {
            var writer: std.Io.Writer = .fixed(&buffer);
            try writer.writeAll("{\"type\":\"bar\",\"x\":{\"type\":\"category\"");
            if (explicit) {
                try writer.writeAll(",\"categories\":");
                try categories(&writer, count);
                try writer.writeAll("},\"series\":[]}");
            } else {
                try writer.writeAll("},\"series\":[{\"points\":[");
                for (0..count) |index| {
                    if (index != 0) try writer.writeByte(',');
                    try writer.print("[\"c{d}\",1]", .{index});
                }
                try writer.writeAll("]}]}");
            }
            if (count == rich.CATEGORIES_MAX) {
                try equal(count, (try parse_chart(&arena, writer.buffered())).x.categories.len);
            } else _ = try failure(&arena, .chart, writer.buffered(), .categories);
        }
    }
}

test "rich_block: plot mark kinds and theme colors decode to enums" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    for (std.enums.values(rich.Color), 0..) |color, index| {
        const kinds = std.enums.values(rich.MarkKind);
        const kind = kinds[index % kinds.len];
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"x\":{\"type\":\"time\"},\"marks\":[{");
        try writer.print("\"type\":\"{t}\",\"color\":\"{t}\",", .{ kind, color });
        try writer.writeAll("\"label\":\"Label\",\"data\":[[\"1970-01-02\",2],[1,1e500]]}]}");
        const result = rich.parse(arena.allocator(), .plot, writer.buffered());
        try equal(.plot, std.meta.activeTag(result));
        const mark = result.plot.marks[0];
        try equal(kind, mark.kind);
        try equal(color, mark.color.?);
        try strings("Label", mark.label);
        try equal(86400, mark.data[0].x);
        try equal(1, mark.dropped);
    }
}

test "rich_block: unknown plot mark and color have token locations" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const kind = try failure(&arena, .plot,
        \\{"marks":[
        \\ {"type":"sine","data":[]}]}
    , .unknown_word);
    try equal(2, kind.line);
    try equal(10, kind.column);
    const color = try failure(&arena, .plot,
        \\{"marks":[{"type":"text",
        \\ "color": "blue","data":[]}]}
    , .unknown_word);
    try equal(2, color.line);
    try equal(11, color.column);
}

test "rich_block: marks at and over the limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;
    for (rich.MARKS_MAX..rich.MARKS_MAX + 2) |count| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"marks\":");
        try repeated(&writer, "{\"type\":\"point\",\"data\":[]}", count);
        try writer.writeByte('}');
        if (count == rich.MARKS_MAX) {
            const result = rich.parse(arena.allocator(), .plot, writer.buffered());
            try equal(.plot, std.meta.activeTag(result));
            try equal(count, result.plot.marks.len);
        } else _ = try failure(&arena, .plot, writer.buffered(), .marks);
    }
}

fn parse_table(arena: *std.heap.ArenaAllocator, bytes: []const u8) !rich.TableSpec {
    const result = rich.parse(arena.allocator(), .table, bytes);
    try equal(.table, std.meta.activeTag(result));
    return result.table;
}

test "rich_block: JSON table preserves scalar text, alignment and caption" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const table = try parse_table(&arena,
        \\{"columns":[{"name":"Name","align":"left","type":"text"},
        \\ {"name":"Count","align":"right","type":"number"},{"name":"OK","align":"center"}],
        \\ "rows":[["Foo",1.50e+2,true],["Bar",null,false]],"caption":"Totals"}
    );
    try equal(2, table.row_count);
    try equal(.left, table.columns[0].alignment);
    try equal(.right, table.columns[1].alignment);
    try equal(.number, table.columns[1].kind);
    try equal(.center, table.columns[2].alignment);
    try strings("Totals", table.caption);
    try strings("1.50e+2", table.row(0)[1]);
    try strings("true", table.row(0)[2]);
    try strings("", table.row(1)[1]);
}

test "rich_block: JSON table rejects unknown alignment, type and bad row shapes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try failure(&arena, .table,
        \\{"columns":[{"name":"n","align":"near"}],"rows":[]}
    , .unknown_word);
    _ = try failure(&arena, .table,
        \\{"columns":[{"name":"n","type":"decimal"}],"rows":[]}
    , .unknown_word);
    _ = try failure(&arena, .table,
        \\{"columns":[{"name":"n","type":"number"}],"rows":[["abc"]]}
    , .wrong_type);
    _ = try failure(&arena, .table,
        \\{"columns":[{"name":"n"}],"rows":[[1,2]]}
    , .shape);
}

test "rich_block: CSV accepts quoted commas, doubled quotes and embedded CRLF" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const csv = "name,\"text,label\",empty\r\n\"a\"\"b\",\"one\r\ntwo\",\r\n" ++
        "c,plain,end\r\n";
    const table = try parse_table(&arena, csv);
    try equal(2, table.row_count);
    try equal(.text, table.columns[1].kind);
    try strings("text,label", table.columns[1].name);
    try strings("a\"b", table.row(0)[0]);
    try strings("one\r\ntwo", table.row(0)[1]);
    try strings("", table.row(0)[2]);
    try strings("end", table.row(1)[2]);
    try equal(0, (try parse_table(&arena, "a,b")).row_count);
    try equal(1, (try parse_table(&arena, "a,b\nc,d")).row_count);
}

test "rich_block: CSV rejects malformed quoting, UTF-8 and jagged rows" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try failure(&arena, .table, "", .csv);
    _ = try failure(&arena, .table, "a\n\"unterminated", .csv);
    _ = try failure(&arena, .table, "a\na\"b", .csv);
    _ = try failure(&arena, .table, "a\n\"b\"c", .csv);
    _ = try failure(&arena, .table, "a\rnot CRLF", .csv);
    _ = try failure(&arena, .table, "a\n\xFF", .csv);
    _ = try failure(&arena, .table, "a,b\nc", .shape);
    _ = try failure(&arena, .table, "a,b\nc,d,e", .shape);
}

test "rich_block: table rows at and over the limit in JSON and CSV" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [4096]u8 = undefined;
    for (rich.TABLE_ROWS_MAX..rich.TABLE_ROWS_MAX + 2) |count| {
        for ([_]bool{ true, false }) |json| {
            var writer: std.Io.Writer = .fixed(&buffer);
            if (json) {
                try writer.writeAll("{\"columns\":[{\"name\":\"a\"}],\"rows\":");
                try repeated(&writer, "[0]", count);
                try writer.writeByte('}');
            } else {
                try writer.writeAll("a\n");
                for (0..count) |_| try writer.writeAll("0\n");
            }
            if (count == rich.TABLE_ROWS_MAX) {
                try equal(count, (try parse_table(&arena, writer.buffered())).row_count);
            } else _ = try failure(&arena, .table, writer.buffered(), .table_rows);
        }
    }
}

test "rich_block: table columns at and over the limit in JSON and CSV" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;
    for (rich.TABLE_COLUMNS_MAX..rich.TABLE_COLUMNS_MAX + 2) |count| {
        for ([_]bool{ true, false }) |json| {
            var writer: std.Io.Writer = .fixed(&buffer);
            if (json) {
                try writer.writeAll("{\"columns\":");
                try repeated(&writer, "{\"name\":\"a\"}", count);
                try writer.writeAll(",\"rows\":[]}");
            } else {
                for (0..count) |index| {
                    if (index != 0) try writer.writeByte(',');
                    try writer.writeByte('a');
                }
            }
            if (count == rich.TABLE_COLUMNS_MAX) {
                try equal(count, (try parse_table(&arena, writer.buffered())).columns.len);
            } else _ = try failure(&arena, .table, writer.buffered(), .table_columns);
        }
    }
}

test "rich_block: decoded cell bytes at and over the limit in JSON and CSV" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    for (rich.CELL_BYTES_MAX..rich.CELL_BYTES_MAX + 2) |count| {
        for ([_]bool{ true, false }) |json| {
            var writer: std.Io.Writer = .fixed(&buffer);
            if (json) {
                try writer.writeAll("{\"columns\":[{\"name\":\"a\"}],\"rows\":[[\"");
                for (0..count) |_| try writer.writeAll("\\u0041");
                try writer.writeAll("\"]]}");
            } else {
                try writer.writeAll("a\n\"");
                for (0..count) |_| try writer.writeAll("\"\"");
                try writer.writeByte('"');
            }
            if (count == rich.CELL_BYTES_MAX) {
                try equal(count, (try parse_table(&arena, writer.buffered())).row(0)[0].len);
            } else _ = try failure(&arena, .table, writer.buffered(), .cell_bytes);
        }
    }
}

fn allocate_parse(backing: std.mem.Allocator, info: rich.Info, bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(backing);
    defer arena.deinit();
    const result = rich.parse(arena.allocator(), info, bytes);
    if (result == .failed) {
        try equal(.out_of_memory, result.failed.reason);
        return error.OutOfMemory;
    }
    try equal(info, std.meta.stringToEnum(rich.Info, @tagName(result)).?);
}

test "rich_block: allocation failures report out of memory" {
    try std.testing.checkAllAllocationFailures(gpa, allocate_parse, .{
        rich.Info.chart,
        \\{"type":"line","title":"Esc\u0061pe","x":{"type":"category"},
        \\ "series":[{"name":"line","points":[["a",1],["b",2]]}]}
    });
    try std.testing.checkAllAllocationFailures(gpa, allocate_parse, .{
        rich.Info.plot,
        \\{"marks":[{"type":"point","data":[[1,2]],"label":"Pt"}]}
    });
    try std.testing.checkAllAllocationFailures(gpa, allocate_parse, .{
        rich.Info.table,
        \\{"columns":[{"name":"Text"}],"rows":[["line"]]}
    });
    try std.testing.checkAllAllocationFailures(gpa, allocate_parse, .{
        rich.Info.table,
        "a,b\r\nc,d\r\n",
    });
}

fn validate_axis(axis: rich.Axis) !void {
    try expect(axis.categories.len <= rich.CATEGORIES_MAX);
    try expect(axis.label.len <= rich.CELL_BYTES_MAX);
    for (axis.categories) |name| try expect(name.len <= rich.CELL_BYTES_MAX);
}

fn validate_points(points: []const rich.Point, x: rich.Axis, y: rich.Axis) !void {
    try expect(points.len <= rich.POINTS_PER_SERIES_MAX);
    for (points) |point| {
        try expect(std.math.isFinite(point.x));
        try expect(std.math.isFinite(point.y));
        if (x.kind == .category) try expect(point.x < @as(f64, @floatFromInt(x.categories.len)));
        if (y.kind == .category) try expect(point.y < @as(f64, @floatFromInt(y.categories.len)));
    }
}

fn validate_result(result: rich.Result) !void {
    switch (result) {
        .chart => |chart| {
            try expect(chart.title.len <= rich.TITLE_BYTES_MAX);
            try expect(chart.series.len <= rich.SERIES_MAX);
            try validate_axis(chart.x);
            try validate_axis(chart.y);
            for (chart.series) |series| try validate_points(series.points, chart.x, chart.y);
            if (chart.histogram) |histogram| {
                try expect(histogram.bins <= rich.HISTOGRAM_BINS_MAX);
                try expect(histogram.values.len <= rich.POINTS_PER_SERIES_MAX);
                for (histogram.values) |value| try expect(std.math.isFinite(value));
            }
            if (chart.heatmap) |heatmap| {
                try expect(chart.x.categories.len <= rich.HEATMAP_SIDE_MAX);
                try expect(chart.y.categories.len <= rich.HEATMAP_SIDE_MAX);
                try equal(chart.x.categories.len * chart.y.categories.len, heatmap.values.len);
            }
        },
        .plot => |plot| {
            try expect(plot.marks.len <= rich.MARKS_MAX);
            try validate_axis(plot.x);
            try validate_axis(plot.y);
            for (plot.marks) |mark| try validate_points(mark.data, plot.x, plot.y);
        },
        .table => |table| {
            try expect(table.row_count <= rich.TABLE_ROWS_MAX);
            try expect(table.columns.len <= rich.TABLE_COLUMNS_MAX);
            try expect(table.caption.len <= rich.TITLE_BYTES_MAX);
            try equal(table.row_count * table.columns.len, table.cells.len);
            for (table.cells) |cell| try expect(cell.len <= rich.CELL_BYTES_MAX);
        },
        .failed => |err| {
            try expect(err.reason != .out_of_memory);
            try expect(err.line > 0 and err.column > 0);
        },
    }
}

test "rich_block: 2000 seeded malformed and valid blocks stay bounded" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xdbe124);
    const random = prng.random();
    const infos = std.enums.values(rich.Info);
    const example = "{\"type\":\"line\",\"series\":[{\"points\":[[1,2],[3,4]]}]}";
    const special = [_][]const u8{ "\"NaN\"", "\"-Inf\"", "1e999999999999999999999999999" };
    var counts: [4]u32 = @splat(0);
    for (0..2000) |index| {
        _ = arena.reset(.retain_capacity);
        var buffer: [1024]u8 = undefined;
        const input_case = index % counts.len;
        counts[input_case] += 1;
        const result = switch (input_case) {
            0 => blk: {
                const bytes = buffer[0..random.uintLessThan(usize, buffer.len + 1)];
                random.bytes(bytes);
                break :blk rich.parse(arena.allocator(), random.enumValue(rich.Info), bytes);
            },
            1 => blk: {
                const length = random.uintLessThan(usize, example.len + 1);
                break :blk rich.parse(arena.allocator(), .chart, example[0..length]);
            },
            2 => blk: {
                const info = infos[(index / counts.len) % infos.len];
                const number = random.int(i64);
                const extra = special[random.uintLessThan(usize, special.len)];
                const bytes = switch (info) {
                    .chart => try std.mem.print(
                        &buffer,
                        "{{\"type\":\"line\",\"series\":[{{\"points\":[[{d},{s}]]}}]}}",
                        .{ number, extra },
                    ),
                    .plot => try std.mem.print(
                        &buffer,
                        "{{\"marks\":[{{\"type\":\"point\",\"data\":[[{d},{s}]]}}]}}",
                        .{ number, extra },
                    ),
                    .table => try std.mem.print(
                        &buffer,
                        "{{\"columns\":[{{\"name\":\"n\"}},{{\"name\":\"v\"}}]," ++
                            "\"rows\":[[{d},{s}]]}}",
                        .{ number, extra },
                    ),
                };
                const result = rich.parse(arena.allocator(), info, bytes);
                try expect(result != .failed);
                break :blk result;
            },
            else => blk: {
                const depth = random.intRangeAtMost(usize, 1, 128);
                @memset(buffer[0..depth], '[');
                buffer[depth] = '0';
                @memset(buffer[depth + 1 ..][0..depth], ']');
                const result = rich.parse(arena.allocator(), .chart, buffer[0 .. depth * 2 + 1]);
                try equal(.failed, std.meta.activeTag(result));
                const deep = depth > rich.JSON_DEPTH_MAX;
                const reason: rich.Reason = if (deep) .depth else .wrong_type;
                try equal(reason, result.failed.reason);
                break :blk result;
            },
        };
        try validate_result(result);
    }
    try equal([_]u32{ 500, 500, 500, 500 }, counts);
}
