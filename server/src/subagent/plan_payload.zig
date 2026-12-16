//! The plan tool's payload check, before any planner work: the field types of the tool's
//! schema (also the nested steps and checks), the fields each action takes, and positive
//! identifiers. It reads only the schema forms that the plan schema uses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const assert = std.debug.assert;

/// The plan schema nests four levels (plan, steps, a step, its needs); a deeper walk is a fault
/// of the schema.
const DEPTH_MAX = 8;

const STEP_SHAPE = ". A step is a string or {title=\"...\" (required), summary?=\"...\", " ++
    "accept?={\"criterion\", ...} (a list), needs?={1}, uses?={1}, who?=\"...\"}.";
const CHECKS_SHAPE = ". checks={{n=1, pass=true, note=\"...\"}}: n is the accept criterion's " ++
    "number (an integer, not its text), one check per criterion.";
/// The plan tool's own refusal of the same payload has these bytes.
const TWO_NUMBERS = "plan: pass either plan= or id=, not two different numbers";

const SchemaType = enum { object, array, string, integer, boolean };
const Action = enum { create, step, entry, decide, show, list, drop, continuation };

const Error = error{ OutOfMemory, BadSchema };

/// The refusal of a plan payload, or null when the payload is valid. `schema_json`: the plan
/// tool's schema. A title means append, never rename or update: mixed actions are refused,
/// not dropped.
pub fn check(
    arena: Allocator,
    schema_json: []const u8,
    args_json: []const u8,
) error{OutOfMemory}!?[]const u8 {
    // The schema is the tool's constant: a schema it cannot read is a fault of this file.
    return check_schema(arena, schema_json, args_json) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadSchema => unreachable,
    };
}

fn check_schema(
    arena: Allocator,
    schema_json: []const u8,
    args_json: []const u8,
) Error!?[]const u8 {
    const schema = std.json.parseFromSliceLeaky(Value, arena, schema_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadSchema,
        };
    const source = if (args_json.len == 0) "{}" else args_json;
    const args = std.json.parseFromSliceLeaky(Value, arena, source, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "plan: the arguments are not JSON.",
    };
    const o = switch (args) {
        .object => |o| o,
        else => return "plan: arguments must be an object.",
    };
    // No action: the coordination form of plan{} (its steps also carry start fields), which
    // the plan call checks by its own fields.
    if (!o.contains("action")) return null;
    // Codemode reads go the read-only way: its own field checks, no schema walk.
    switch (std.meta.stringToEnum(Action, text_of(o.get("action"))) orelse .create) {
        .show, .list => return read_problem(o),
        .create, .step, .entry, .decide, .drop, .continuation => {},
    }
    start_fields_out(o);
    if (try value_problem(arena, args, schema, "plan", 0)) |problem| {
        // One field's error, then the whole shape: fixing only the named field led to the next.
        if (std.mem.startsWith(u8, problem, "plan.steps[")) {
            return try std.mem.concat(arena, u8, &.{ problem, STEP_SHAPE });
        }
        if (std.mem.startsWith(u8, problem, "plan.checks")) {
            return try std.mem.concat(arena, u8, &.{ problem, CHECKS_SHAPE });
        }
        return problem;
    }
    const action_text = text_of(o.get("action"));
    // The schema checked the action against its enum.
    const action = std.meta.stringToEnum(Action, action_text) orelse
        return error.BadSchema;
    const allowed: []const u8 = switch (action) {
        .create => "action title summary steps",
        .step => if (o.contains("title")) appended: {
            for ([_][]const u8{ "state", "brief", "who", "notes", "checks" }) |key| {
                if (o.contains(key)) return try arena.print("plan: title appends " ++
                    "a new todo step and cannot be combined with {s}; update an existing step " ++
                    "with step=N and no title", .{key});
            }
            break :appended "action plan step title summary needs uses accept skills";
        } else "action plan step state brief who needs uses accept skills notes checks",
        .entry => "action plan step kind text verdict",
        .decide => "action plan step what why evidence result decision",
        .show => "action plan step all after",
        .list => "action",
        .continuation => "action text",
        .drop => "action plan",
    };
    for (o.keys()) |key| {
        // id is the plan number's other name: an action takes it where it takes plan.
        const name = if (std.mem.eql(u8, key, "id")) "plan" else key;
        var fields = std.mem.tokenizeScalar(u8, allowed, ' ');
        const found = while (fields.next()) |field| {
            if (std.mem.eql(u8, field, name)) break true;
        } else false;
        if (!found) return try arena.print(
            "plan: {s} does not accept {s}; fields: {s}",
            .{ action_text, key, allowed },
        );
    }
    // Positive identifiers only. after=0 stays the first page; an omitted step can mean a run
    // review or a decision.
    for ([_][]const u8{ "plan", "id", "step", "decision", "after" }) |key| {
        const field = o.get(key) orelse continue;
        const n: i64 = switch (field) {
            .integer => |n| n,
            else => 0,
        };
        const after = std.mem.eql(u8, key, "after");
        if (n < 0 or (n == 0 and !after)) return try arena.print(
            "plan: {s} must be a positive integer{s}",
            .{ key, if (after) " (or 0 for the first page)" else "" },
        );
    }
    if (two_numbers(o)) return TWO_NUMBERS;
    return null;
}

/// The refusal of a show or list payload; null when it is valid.
fn read_problem(o: std.json.ObjectMap) ?[]const u8 {
    for (o.keys(), o.values()) |key, field| {
        const Key = enum { action, all, after, plan, id, step };
        switch (std.meta.stringToEnum(Key, key) orelse
            return "plan: show accepts only action, plan, step, all and after") {
            .action => {},
            .all => if (field != .bool) return "plan: all must be true or false",
            .after => if (field != .integer or field.integer < 0) {
                return "plan: after must be an entry id";
            },
            .plan, .step => if (field != .integer or field.integer <= 0) {
                return "plan: plan/step must be positive integers";
            },
            .id => if (field != .integer or field.integer <= 0) {
                return "plan: id must be a positive integer";
            },
        }
    }
    const list = std.mem.eql(u8, text_of(o.get("action")), "list");
    if (list and o.count() != 1) {
        return "plan: list accepts only action; one plan: plan action=show plan=N";
    }
    if (two_numbers(o)) return TWO_NUMBERS;
    return null;
}

/// plan= and id= name two different plans; the caller checked that each is an integer.
fn two_numbers(o: std.json.ObjectMap) bool {
    const plan = o.get("plan") orelse return false;
    const id = o.get("id") orelse return false;
    assert(plan == .integer);
    assert(id == .integer);
    return plan.integer != id.integer;
}

/// The first field of `item` that `schema` refuses, by its path; null when it fits.
fn value_problem(
    arena: Allocator,
    item: Value,
    schema: Value,
    path: []const u8,
    depth: u32,
) Error!?[]const u8 {
    if (depth == DEPTH_MAX) return error.BadSchema;
    const s = switch (schema) {
        .object => |s| s,
        else => return error.BadSchema,
    };
    if (s.get("anyOf")) |any_of| {
        const variants = switch (any_of) {
            .array => |variants| variants.items,
            else => return error.BadSchema,
        };
        for (variants) |variant| {
            if (try value_problem(arena, item, variant, path, depth + 1) == null) return null;
        }
        // A step object gets its nested field error, not just "string or object".
        if (item == .object) for (variants) |variant| {
            const variant_type = switch (variant) {
                .object => |v| text_of(v.get("type")),
                else => "",
            };
            if (std.mem.eql(u8, variant_type, "object")) {
                return value_problem(arena, item, variant, path, depth + 1);
            }
        };
        return try arena.print("{s} must be a string or step object", .{path});
    }
    const type_text = text_of(s.get("type"));
    const kind = std.meta.stringToEnum(SchemaType, type_text) orelse return error.BadSchema;
    const valid = switch (kind) {
        .object => object: {
            const o = switch (item) {
                .object => |o| o,
                else => return try arena.print("{s} must be an object", .{path}),
            };
            if (s.get("required")) |required| if (required == .array) {
                for (required.array.items) |field| {
                    const key = text_of(field);
                    if (!o.contains(key)) {
                        return try arena.print("{s}.{s} is required", .{ path, key });
                    }
                }
            };
            const properties: ?std.json.ObjectMap = if (s.get("properties")) |p| switch (p) {
                .object => |properties| properties,
                else => null,
            } else null;
            var fields = o.iterator();
            while (fields.next()) |entry| {
                const key = entry.key_ptr.*;
                const field = if (properties) |p| p.get(key) else null;
                if (field == null) return try arena.print(
                    "{s}.{s} is not a supported field",
                    .{ path, key },
                );
                const inner = try arena.print("{s}.{s}", .{ path, key });
                const problem =
                    try value_problem(arena, entry.value_ptr.*, field.?, inner, depth + 1);
                if (problem) |text| return text;
            }
            break :object true;
        },
        .array => array: {
            const items = switch (item) {
                .array => |items| items.items,
                else => return try arena.print("{s} must be an array", .{path}),
            };
            const items_schema = s.get("items") orelse return error.BadSchema;
            for (items, 1..) |element, index| {
                const inner = try arena.print("{s}[{d}]", .{ path, index });
                const problem = try value_problem(arena, element, items_schema, inner, depth + 1);
                if (problem) |text| return text;
            }
            break :array true;
        },
        .string => item == .string,
        .integer => item == .integer,
        .boolean => item == .bool,
    };
    if (!valid) return try arena.print("{s} must be {s}", .{ path, type_text });
    const choices = switch (s.get("enum") orelse return null) {
        .array => |choices| choices.items,
        else => return error.BadSchema,
    };
    assert(choices.len > 0);
    for (choices) |choice| {
        if (std.mem.eql(u8, text_of(choice), text_of(item))) return null;
    }
    var names: std.Io.Writer.Allocating = .init(arena);
    for (choices, 0..) |choice, index| {
        names.writer.print("{s}{s}", .{ if (index == 0) "" else ", ", text_of(choice) }) catch
            return error.OutOfMemory;
    }
    return try arena.print("{s} must be one of: {s}", .{ path, names.written() });
}

/// A step's start fields go to the run that starts it, not to the planner: the check skips
/// them.
fn start_fields_out(o: std.json.ObjectMap) void {
    const steps = switch (o.get("steps") orelse return) {
        .array => |steps| steps.items,
        else => return,
    };
    for (steps) |*step| switch (step.*) {
        .object => |*fields| for (START_FIELDS) |key| {
            _ = fields.orderedRemove(key);
        },
        else => {},
    };
}

const START_FIELDS = [_][]const u8{
    "task", "query_skip", "model", "name", "effort", "policy",
};

/// A JSON string's text; "" for any other value or none.
fn text_of(v: ?Value) []const u8 {
    return switch (v orelse return "") {
        .string => |s| s,
        else => "",
    };
}
