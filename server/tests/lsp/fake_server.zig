//! A fake language server for the lsp client tests: Content-Length framed JSON-RPC on stdin and
//! stdout. argv[1] is the mode:
//! - `serve` answers every request with fixed places, publishes one diagnostic per document
//!   version and echoes the init options in its hover text;
//! - `crash` exits with code 3 at the first request after `initialize`;
//! - `hang` answers `initialize` and nothing after it;
//! - `settle` serves, and publishes a second diagnostic 100 ms after the first;
//! - `pull` serves as a pull server: `textDocument/diagnostic` answers, nothing is published;
//! - `pull_fail` is a pull server whose `textDocument/diagnostic` fails; it publishes;
//! - `reject_init` answers `initialize` with an error;
//! - `close_after_init` sends a successful `initialize` reply and exits.
const std = @import("std");

const Mode = enum {
    serve,
    crash,
    hang,
    settle,
    pull,
    pull_fail,
    drop_open,
    end_on_open,
    block_write,
    slow_reply,
    reject_init,
    close_after_init,
    ledger_reject,
    ledger_silent,
    ledger_definition,
};

const MESSAGES_MAX: u32 = 100_000;
const HEADER_LINES_MAX: u32 = 16;
const BODY_BYTES_MAX: usize = 16 << 20;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode: Mode = if (args.len > 1)
        std.meta.stringToEnum(Mode, args[1]) orelse return 2
    else
        .serve;
    if (mode == .ledger_reject) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "launches", .data = "launch\n" });
    }
    var in_buffer: [64 * 1024]u8 = undefined;
    var in_file = std.Io.File.stdin().reader(io, &in_buffer);
    const in = &in_file.interface;
    var out_buffer: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &out_file.interface;
    var init_options: std.ArrayList(u8) = .empty;
    defer init_options.deinit(init.gpa);
    var root_uri: std.ArrayList(u8) = .empty;
    defer root_uri.deinit(init.gpa);
    var definition_moved = false;
    var outline_broken = false;
    var messages: u32 = 0;
    while (messages < MESSAGES_MAX) : (messages += 1) {
        var scratch: std.heap.ArenaAllocator = .init(init.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const body = read_message(arena, in) catch return 1;
        const text = body orelse return 0;
        const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        const method = message.object.get("method").?.string;
        const id = message.object.get("id");
        const params = message.object.get("params") orelse .null;
        if (std.mem.eql(u8, method, "exit")) return 0;
        if (mode == .drop_open and std.mem.eql(u8, method, "initialized")) return 0;
        if (mode == .slow_reply and std.mem.eql(u8, method, "initialized")) {
            try io.sleep(.fromMilliseconds(800), .awake);
            continue;
        }
        if (mode == .block_write and std.mem.eql(u8, method, "initialized")) {
            // Keep the socket open but unread until the client stops this fixture.
            try io.sleep(.fromMilliseconds(10_000), .awake);
            return 0;
        }
        if (std.mem.eql(u8, method, "initialize")) {
            if (mode == .reject_init or mode == .ledger_reject) {
                if (mode == .ledger_reject) {
                    try std.Io.Dir.cwd().writeFile(io, .{
                        .sub_path = "requests",
                        .data = text,
                    });
                }
                try send(arena, out, try arena.print(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":-32002,\"message\":\"fixture failure\"}}}}",
                    .{std.json.fmt(id.?, .{})},
                ));
                continue;
            }
            try root_uri.appendSlice(init.gpa, params.object.get("rootUri").?.string);
            const options = params.object.get("initializationOptions") orelse .null;
            try init_options.appendSlice(
                init.gpa,
                try std.json.Stringify.valueAlloc(arena, options, .{}),
            );
            if (mode == .close_after_init)
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "init-response", .data = "" });
            const pull = mode == .pull or mode == .pull_fail;
            try reply(arena, out, id.?, if (pull)
                "{\"capabilities\":{\"definitionProvider\":true,\"diagnosticProvider\":{\"interF" ++
                    "ileDependencies\":false,\"workspaceDiagnostics\":false}}," ++
                    "\"serverInfo\":{\"name\":\"fake\"}}"
            else
                "{\"capabilities\":{\"definitionProvider\":true,\"referencesProvider\":true," ++
                    "\"hoverProvider\":true,\"documentSymbolProvider\":true}," ++
                    "\"serverInfo\":{\"name\":\"fake\"}}");
            if (mode == .close_after_init) return 0;
            continue;
        }
        if (std.mem.eql(
            u8,
            method,
            "textDocument/didOpen",
        ) or std.mem.eql(u8, method, "textDocument/didChange")) {
            const document = params.object.get("textDocument").?;
            const uri = document.object.get("uri").?.string;
            const version = document.object.get("version").?.integer;
            if (std.mem.endsWith(u8, uri, "/repaired.zig")) definition_moved = version > 1;
            if (std.mem.endsWith(u8, uri, "/broken_outline.zig")) outline_broken = version > 1;
            if (mode == .ledger_definition) {
                if (std.mem.eql(u8, method, "textDocument/didChange") and
                    std.mem.find(u8, text, "Foo new") != null) definition_moved = true;
                continue;
            }
            if (mode == .ledger_silent) continue;
            if (mode == .end_on_open) return 0;
            if (mode == .pull or std.mem.endsWith(u8, uri, "/quiet.fk") or
                std.mem.endsWith(u8, uri, "/quiet.fkf")) continue;
            if (version > 1 and std.mem.endsWith(u8, uri, "/old.fk")) continue;
            // A log line first: the client skips notifications it does not use.
            try send(arena, out, "{\"jsonrpc\":\"2.0\",\"method\":\"window/logMessage\"," ++
                "\"params\":{\"type\":3,\"message\":\"opened\"}}");
            try publish_list(arena, out, uri, version, try diagnostic_list(arena, uri, version));
            if (mode == .settle) {
                io.sleep(.fromMilliseconds(100), .awake) catch {};
                try publish(arena, out, uri, version, "fake warning settled");
            }
            continue;
        }
        const request_id = id orelse continue;
        if (mode == .ledger_definition and std.mem.eql(u8, method, "textDocument/definition")) {
            const uri = params.object.get("textDocument").?.object.get("uri").?.string;
            const line: u32 = if (definition_moved) 1 else 0;
            const result = try std.json.Stringify.valueAlloc(arena, .{.{
                .uri = uri,
                .range = .{
                    .start = .{ .line = line, .character = 0 },
                    .end = .{ .line = line, .character = 3 },
                },
            }}, .{});
            try reply(arena, out, request_id, result);
            continue;
        }
        switch (mode) {
            .crash => return 3,
            .hang => continue,
            .serve,
            .settle,
            .pull,
            .pull_fail,
            .drop_open,
            .end_on_open,
            .block_write,
            .slow_reply,
            .reject_init,
            .close_after_init,
            .ledger_reject,
            .ledger_silent,
            .ledger_definition,
            => {},
        }
        if (mode == .slow_reply and std.mem.eql(u8, method, "workspace/symbol")) {
            try io.sleep(.fromMilliseconds(800), .awake);
            const uri = try arena.print("{s}/a.fk", .{root_uri.items});
            const hit = try workspace_hit(arena, "alpha", uri);
            try reply(arena, out, request_id, try arena.print("[{s}]", .{hit}));
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/diagnostic") and mode == .pull) {
            try reply(arena, out, request_id, "{\"kind\":\"full\",\"items\":[{\"range\":{\"start" ++
                "\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":8}}," ++
                "\"severity\":1,\"message\":\"fake pull\"}]}");
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            try reply(arena, out, request_id, "null");
            continue;
        }
        const document = (params.object.get("textDocument") orelse .null);
        const uri = if (document == .object) document.object.get("uri").?.string else "";
        if (std.mem.eql(u8, method, "textDocument/definition") and std.mem.endsWith(u8, uri, "/blank_markup.fk")) return 4;
        if (outline_broken and std.mem.eql(u8, method, "textDocument/documentSymbol") and
            std.mem.endsWith(u8, uri, "/broken_outline.zig")) return 5;
        if (std.mem.eql(u8, method, "textDocument/definition")) {
            const reply_body: ?[]const u8 = if (std.mem.endsWith(u8, uri, "/bad_json.fk"))
                "{"
            else if (std.mem.endsWith(u8, uri, "/missing_result.fk"))
                try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":{f}}}", .{std.json.fmt(request_id, .{})})
            else if (std.mem.endsWith(u8, uri, "/rpc_error.fk"))
                try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":-32603," ++
                    "\"message\":\"server rejected the request\"}}}}", .{std.json.fmt(request_id, .{})})
            else
                null;
            if (reply_body) |reply_bytes| {
                try send(arena, out, reply_bytes);
                continue;
            }
        }
        if (std.mem.eql(u8, method, "textDocument/documentSymbol") and
            std.mem.endsWith(u8, uri, "/symbols_error.fk"))
        {
            try send(arena, out, try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":{f}," ++
                "\"error\":{{\"code\":-32603,\"message\":\"bad\"}}}}", .{std.json.fmt(
                request_id,
                .{},
            )}));
            continue;
        }
        const result: []const u8 = if (std.mem.eql(u8, method, "textDocument/definition"))
            try definition(arena, uri)
        else if (std.mem.eql(u8, method, "textDocument/references"))
            try references(arena, uri)
        else if (std.mem.eql(u8, method, "workspace/symbol"))
            try workspace_symbols(arena, params, root_uri.items)
        else if (std.mem.eql(u8, method, "textDocument/hover") and std.mem.endsWith(u8, uri, "/empty.fk"))
            "{\"contents\":null}"
        else if (std.mem.eql(u8, method, "textDocument/hover") and std.mem.endsWith(u8, uri, "/blank_markup.fk"))
            "{\"contents\":{\"language\":\"zig\",\"value\":\"\"}}"
        else if (std.mem.eql(u8, method, "textDocument/hover") and std.mem.endsWith(u8, uri, "/markup.fk"))
            "{\"contents\":[\"Signature:\",{\"language\":\"zig\",\"value\":\"fn alpha() void\"}]}"
        else if (std.mem.eql(u8, method, "textDocument/hover"))
            try arena.print(
                "{{\"contents\":{{\"kind\":\"plaintext\",\"value\":{f}}}}}",
                .{
                    std.json.fmt(try arena.print("fake hover at {d}:{d} init={s}", .{
                        params.object.get("position").?.object.get("line").?.integer,
                        params.object.get("position").?.object.get("character").?.integer,
                        init_options.items,
                    }), .{}),
                },
            )
        else if (std.mem.eql(u8, method, "textDocument/documentSymbol"))
            try document_symbols(arena, uri, definition_moved)
        else {
            try send(arena, out, try arena.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":-32601,\"message\":\"unkn" ++
                    "own method\"}}}}",
                .{std.json.fmt(request_id, .{})},
            ));
            continue;
        };
        try reply(arena, out, request_id, result);
    }
    return 0;
}

/// The next message body, or null at the end of the input.
fn definition(arena: std.mem.Allocator, uri: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, uri, "/empty.fk")) return "[]";
    if (std.mem.endsWith(u8, uri, "/many_locations.fk")) {
        const item = try arena.print("{{\"uri\":{f},\"range\":{{\"start\":{{\"line\":0," ++
            "\"character\":4}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{std.json.fmt(uri, .{})});
        return repeated_rows(arena, item, 201);
    }
    const long = std.mem.endsWith(u8, uri, "/long.zig");
    const line: u32 = if (long) 1 else 0;
    const last: u32 = if (long) 43 else 2;
    return arena.print("[{{\"targetUri\":{f},\"targetRange\":{{\"start\":{{\"line\":{d}," ++
        "\"character\":0}},\"end\":{{\"line\":{d},\"character\":1}}}},\"targetSelectionR" ++
        "ange\":{{\"start\":{{\"line\":{d},\"character\":3}},\"end\":{{\"line\":{d}," ++
        "\"character\":8}}}}}}]", .{ std.json.fmt(uri, .{}), line, last, line, line });
}

fn references(arena: std.mem.Allocator, uri: []const u8) ![]const u8 {
    const decl = try arena.print("{{\"uri\":{f},\"range\":{{\"start\":{{\"line\":0," ++
        "\"character\":3}},\"end\":{{\"line\":0,\"character\":8}}}}}}", .{std.json.fmt(uri, .{})});
    const use = try arena.print("{{\"uri\":{f},\"range\":{{\"start\":{{\"line\":1," ++
        "\"character\":7}},\"end\":{{\"line\":1,\"character\":12}}}}}}", .{std.json.fmt(uri, .{})});
    if (std.mem.endsWith(u8, uri, "/large_relations.zig")) return repeated_rows(arena, use, 3000);
    if (std.mem.endsWith(u8, uri, "/decl.zig")) return arena.print("[{s}]", .{decl});
    if (std.mem.endsWith(u8, uri, "/use.zig")) return arena.print("[{s}]", .{use});
    return arena.print("[{s},{s}]", .{ decl, use });
}

fn workspace_symbols(arena: std.mem.Allocator, params: std.json.Value, root_uri: []const u8) ![]const u8 {
    const query = params.object.get("query") orelse return error.MissingQuery;
    const outside = "{\"name\":\"outside\",\"kind\":12,\"location\":{\"uri\":\"file:///other/library.zig\"," ++
        "\"range\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":10}}}}";
    if (std.mem.eql(u8, query.string, "absent")) return "[]";
    if (std.mem.eql(u8, query.string, "outside")) return "[" ++ outside ++ "]";
    const uri = try arena.print("{s}/a.fk", .{root_uri});
    const hit = try workspace_hit(arena, "alpha", uri);
    if (std.mem.eql(u8, query.string, "alpha") or std.mem.eql(u8, query.string, "alph") or
        std.mem.eql(u8, query.string, "alphabet")) return arena.print("[{s}]", .{hit});
    if (std.mem.eql(u8, query.string, "ambig")) {
        const other = try arena.print("{s}/sub/b.fk", .{root_uri});
        return arena.print("[{s},{s}]", .{
            try workspace_hit(arena, "ambig", uri), try workspace_hit(arena, "ambig", other),
        });
    }
    if (std.mem.eql(u8, query.string, "many")) return repeated_rows(arena, hit, 51);
    if (std.mem.eql(u8, query.string, "mixed")) return arena.print(
        "[{s},{s},{{\"name\":\"no_uri\",\"kind\":12,\"location\":{{}}}}]",
        .{ hit, outside },
    );
    return error.UnexpectedQuery;
}

fn workspace_hit(arena: std.mem.Allocator, name: []const u8, uri: []const u8) ![]const u8 {
    return arena.print("{{\"name\":{f},\"kind\":12,\"location\":{{\"uri\":{f}," ++
        "\"range\":{{\"start\":{{\"line\":0,\"character\":3}},\"end\":{{\"line\":0,\"character\":8}}}}}}}}", .{
        std.json.fmt(name, .{}), std.json.fmt(uri, .{}),
    });
}

const SINGLE_SYMBOL = "{\"name\":\"alpha\",\"kind\":12,\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
    "\"end\":{\"line\":0,\"character\":8}}}";
const RANGED_SYMBOL = "{\"name\":\"alpha\",\"kind\":12,\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
    "\"end\":{\"line\":2,\"character\":1}},\"selectionRange\":{\"start\":{\"line\":0,\"character\":3}," ++
    "\"end\":{\"line\":0,\"character\":8}}";

fn document_symbols(arena: std.mem.Allocator, uri: []const u8, definition_moved: bool) ![]const u8 {
    if (std.mem.endsWith(u8, uri, "/repaired.zig") and definition_moved)
        return "[{\"name\":\"alpha\",\"kind\":12,\"range\":{\"start\":{\"line\":1,\"character\":0}," ++
            "\"end\":{\"line\":3,\"character\":1}},\"selectionRange\":{\"start\":{\"line\":1,\"character\":3}," ++
            "\"end\":{\"line\":1,\"character\":8}}}]";
    if (std.mem.endsWith(u8, uri, "/empty.fk")) return "[]";
    if (std.mem.endsWith(u8, uri, "/one_line.fk")) return "[" ++ SINGLE_SYMBOL ++ "]";
    if (std.mem.endsWith(u8, uri, "/ranged.fk")) return "[" ++ RANGED_SYMBOL ++ "}]";
    if (std.mem.endsWith(u8, uri, "/many_symbols.fk")) return repeated_rows(arena, SINGLE_SYMBOL, 201);
    return "[" ++ RANGED_SYMBOL ++ ",\"children\":[{\"name\":\"inner\",\"kind\":13," ++
        "\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":13}}," ++
        "\"selectionRange\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":6}}}]}]";
}

fn repeated_rows(arena: std.mem.Allocator, row: []const u8, count: u32) ![]const u8 {
    const items = try arena.alloc([]const u8, count);
    @memset(items, row);
    return arena.print("[{s}]", .{try std.mem.join(arena, ",", items)});
}

fn read_message(arena: std.mem.Allocator, in: *std.Io.Reader) !?[]const u8 {
    var length: ?usize = null;
    var lines: u32 = 0;
    while (lines < HEADER_LINES_MAX) : (lines += 1) {
        const raw = try in.takeDelimiter('\n') orelse return null;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const PREFIX = "Content-Length:";
        if (std.ascii.startsWithIgnoreCase(line, PREFIX)) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[PREFIX.len..], " "), 10);
        }
    } else return error.BadHeader;
    const size = length orelse return error.BadHeader;
    if (size > BODY_BYTES_MAX) return error.TooLarge;
    const body = try arena.alloc(u8, size);
    try in.readSliceAll(body);
    return body;
}

fn publish(arena: std.mem.Allocator, out: *std.Io.Writer, uri: []const u8, version: i64, message: []const u8) !void {
    const entry = try diagnostic(arena, 1, 2, 2, message);
    try publish_list(arena, out, uri, version, try arena.print("[{s}]", .{entry}));
}

fn publish_list(arena: std.mem.Allocator, out: *std.Io.Writer, uri: []const u8, version: i64, list: []const u8) !void {
    try send(arena, out, try arena.print("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\"," ++
        "\"params\":{{\"uri\":{f},\"version\":{d},\"diagnostics\":{s}}}}}", .{ std.json.fmt(uri, .{}), version, list }));
}

fn diagnostic(arena: std.mem.Allocator, line: u32, column: u32, severity: u32, message: []const u8) ![]const u8 {
    return arena.print("{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}," ++
        "\"severity\":{d},\"message\":{f}}}", .{ line, column, line, column + 1, severity, std.json.fmt(message, .{}) });
}

fn diagnostic_list(arena: std.mem.Allocator, uri: []const u8, version: i64) ![]const u8 {
    if (std.mem.endsWith(u8, uri, "/clean.fk")) return "[]";
    if (std.mem.endsWith(u8, uri, "/many_diags.fk"))
        return repeated_rows(arena, try diagnostic(arena, 0, 0, 1, "same message"), 51);
    if (std.mem.endsWith(u8, uri, "/mixed_diags.fk")) return arena.print("[{s},{s},{s},{s}]", .{
        try diagnostic(arena, 1, 0, 3, "info text"),
        try diagnostic(arena, 3, 0, 2, "warning text"),
        try diagnostic(arena, 0, 0, 4, "hint text"),
        try diagnostic(arena, 2, 0, 1, "error text"),
    });
    const entry = if (std.mem.endsWith(u8, uri, "/utf16_diag.fk"))
        try diagnostic(arena, 0, 2, 2, "  first line \n next line ")
    else
        try diagnostic(arena, 1, 2, 2, try arena.print("fake warning v{d}", .{version}));
    return arena.print("[{s}]", .{entry});
}

fn send(arena: std.mem.Allocator, out: *std.Io.Writer, body: []const u8) !void {
    _ = arena;
    try out.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    try out.flush();
}

fn reply(
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    id: std.json.Value,
    result: []const u8,
) !void {
    try send(arena, out, try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}",
        .{ std.json.fmt(id, .{}), result },
    ));
}
