//! Trace possible script inputs backwards from shell stages. Keep separate input and
//! output nodes for groups: a child's output cannot feed a sibling after a separator.
const std = @import("std");
const bash = @import("bash.zig");
const shell_tokens = @import("shell_tokens.zig");

const Error = std.mem.Allocator.Error || error{FlowLimit};
const TOKENS_MAX = 8192;
const DEPTH_MAX = 64;
const Node = enum(u32) { none = std.math.maxInt(u32), _ };
const Link = enum(u32) { none = std.math.maxInt(u32), _ };
const Ports = struct { input: Node = .none, output: Node = .none };
const Frame = struct {
    enclosing: Ports = .{},
    stage: Ports = .{},
    upstream: Node = .none,
    words_start: usize,
    process_arg: bool = false,
};

const Graph = struct {
    heads: std.ArrayList(Link) = .empty,
    edges: std.MultiArrayList(struct { source: Node, next: Link }) = .empty,
    sinks: std.ArrayList(Node) = .empty,
    dynamic: std.ArrayList(Node) = .empty,

    fn node(graph: *Graph, arena: std.mem.Allocator) Error!Node {
        const id: Node = @fromBackingInt(@intCast(graph.heads.items.len));
        try graph.heads.append(arena, .none);
        return id;
    }

    fn connect(graph: *Graph, arena: std.mem.Allocator, source: Node, dest: Node) Error!void {
        if (source == .none or dest == .none) return;
        const head = &graph.heads.items[@backingInt(dest)];
        const link: Link = @fromBackingInt(@intCast(graph.edges.len));
        try graph.edges.append(arena, .{ .source = source, .next = head.* });
        head.* = link;
    }

    fn stage(graph: *Graph, arena: std.mem.Allocator, frame: *Frame) Error!Ports {
        if (frame.stage.input != .none) return frame.stage;
        const ports: Ports = .{ .input = try graph.node(arena), .output = try graph.node(arena) };
        try graph.connect(arena, ports.input, ports.output);
        try graph.connect(arena, frame.upstream, ports.input);
        try graph.connect(arena, frame.enclosing.input, ports.input);
        try graph.connect(arena, ports.output, frame.enclosing.output);
        frame.upstream = .none;
        frame.stage = ports;
        return ports;
    }

    fn finish(
        graph: *Graph,
        arena: std.mem.Allocator,
        frame: *Frame,
        words: *std.ArrayList([]const u8),
    ) Error!void {
        const argv = words.items[frame.words_start..];
        defer words.shrinkRetainingCapacity(frame.words_start);
        defer frame.stage = .{};
        defer frame.process_arg = false;
        if (argv.len == 0) return;
        const head = try bash.command_head(arena, argv);
        if (head.lookup) return;
        // env's split string names another command. Do not exclude a possible reader.
        if (head.split == null) {
            if (head.at == argv.len) return;
            const program = bash.Program.of(bash.basename(argv[head.at])) orelse return;
            switch (program) {
                .sh, .bash, .zsh, .dash, .ksh => switch (bash.shell_input(argv[head.at + 1 ..])) {
                    .stdin => {},
                    .operand, .command => if (!frame.process_arg) return,
                },
                else => return,
            }
        }
        try graph.sinks.append(arena, frame.stage.input);
    }

    fn reachable(graph: *Graph, arena: std.mem.Allocator) Error![]const bool {
        const seen = try arena.alloc(bool, graph.heads.items.len);
        @memset(seen, false);
        const edges = graph.edges.slice();
        while (graph.sinks.pop()) |dest| {
            const index = @backingInt(dest);
            if (seen[index]) continue;
            seen[index] = true;
            var link = graph.heads.items[index];
            while (link != .none) {
                const at = @backingInt(link);
                try graph.sinks.append(arena, edges.items(.source)[at]);
                link = edges.items(.next)[at];
            }
        }
        return seen;
    }
};

fn redirect(op: shell_tokens.Op) bool {
    return switch (op) {
        .read,
        .write,
        .append,
        .clobber,
        .write_all,
        .append_all,
        .write_dup,
        .read_dup,
        .read_write,
        .heredoc,
        .heredoc_tabs,
        .herestring,
        => true,
        else => false,
    };
}

pub const Plan = struct {
    tokens: []const shell_tokens.Token,
    owned: []const bool = &.{},
    unknown: bool = false,

    /// The key is the byte offset of the redirect operator, not the offset of its body.
    pub fn reads(plan: Plan, redirect_start: u32) bool {
        return redirect_start < plan.owned.len and plan.owned[redirect_start];
    }

    /// Lock if computed process output or an expanded here-string can supply a shell script.
    pub fn unresolved(plan: Plan) bool {
        return plan.unknown;
    }

    pub fn build(arena: std.mem.Allocator, text: []const u8) Error!Plan {
        if (text.len > bash.COMMAND_BYTES_MAX) return error.FlowLimit;
        const tokens = try shell_tokens.lex(arena, text);
        for (tokens) |token| switch (token.op) {
            .heredoc, .heredoc_tabs, .herestring, .process_in, .process_out => break,
            else => {},
        } else return .{ .tokens = tokens };
        if (tokens.len > TOKENS_MAX) return error.FlowLimit;

        var graph: Graph = .{};
        var sources: std.MultiArrayList(struct { offset: u32, node: Node }) = .empty;
        var words: std.ArrayList([]const u8) = .empty;
        var stack: [DEPTH_MAX + 1]Frame = undefined;
        stack[0] = .{ .words_start = 0 };
        var depth: usize = 0;
        var index: usize = 0;
        while (index < tokens.len) : (index += 1) {
            const token = tokens[index];
            const next = if (index + 1 < tokens.len) tokens[index + 1] else null;
            const frame = &stack[depth];
            switch (token.op) {
                .body, .odd_body, .open_body, .comment => {},
                .word => {
                    if (next) |after| {
                        const adjacent = token.end == after.start and redirect(after.op);
                        if (adjacent and token.bare and
                            std.mem.trimStart(u8, token.word, "0123456789").len == 0) continue;
                    }
                    _ = try graph.stage(arena, frame);
                    if (words.items.len - frame.words_start == bash.WORDS_MAX) {
                        return error.FlowLimit;
                    }
                    try words.append(arena, token.word);
                },
                .newline,
                .semicolon,
                .background,
                .case_end,
                .and_and,
                .or_or,
                .pipe,
                .pipe_all,
                => {
                    if (token.op == .newline and frame.stage.input == .none) continue;
                    frame.upstream = switch (token.op) {
                        .pipe, .pipe_all => frame.stage.output,
                        else => .none,
                    };
                    try graph.finish(arena, frame, &words);
                },
                .open, .group_open, .process_in, .process_out => {
                    if (depth == DEPTH_MAX) return error.FlowLimit;
                    const parent_ports = try graph.stage(arena, frame);
                    const enclosing: Ports = switch (token.op) {
                        .process_in => ports: {
                            const output = try graph.node(arena);
                            try graph.dynamic.append(arena, output);
                            try graph.connect(arena, output, parent_ports.input);
                            frame.process_arg = true;
                            break :ports .{ .output = output };
                        },
                        .process_out => .{ .input = parent_ports.output },
                        else => parent_ports,
                    };
                    depth += 1;
                    stack[depth] = .{ .words_start = words.items.len, .enclosing = enclosing };
                },
                .close, .group_close => {
                    try graph.finish(arena, frame, &words);
                    if (depth > 0) depth -= 1;
                },
                else => {
                    std.debug.assert(redirect(token.op));
                    const ports = try graph.stage(arena, frame);
                    const target = if (next != null and next.?.op == .word) next else null;
                    if (target != null) index += 1;
                    switch (token.op) {
                        .heredoc, .heredoc_tabs, .herestring => {
                            try sources.append(arena, .{
                                .offset = token.start,
                                .node = ports.input,
                            });
                            if (token.op == .herestring and (target == null or target.?.dynamic)) {
                                try graph.dynamic.append(arena, ports.input);
                            }
                        },
                        else => {},
                    }
                },
            }
        }
        while (true) {
            try graph.finish(arena, &stack[depth], &words);
            if (depth == 0) break;
            depth -= 1;
        }
        const seen = try graph.reachable(arena);
        const owned = try arena.alloc(bool, text.len);
        @memset(owned, false);
        const entries = sources.slice();
        for (entries.items(.offset), entries.items(.node)) |offset, node| {
            owned[offset] = seen[@backingInt(node)];
        }
        const unknown = for (graph.dynamic.items) |node_id| {
            if (seen[@backingInt(node_id)]) break true;
        } else false;
        return .{ .tokens = tokens, .owned = owned, .unknown = unknown };
    }
};
