//! Lightweight reusable inline recipes stored under `<root>/.ymir/recipes/<name>.lua`.
//!
//! Recipes declare their metadata header at the top of the `.lua` file:
//! ```lua
//! --- @recipe release_notes
//! --- @description Summarize commits since a git tag
//! --- @input tag: string required Git tag to diff from
//! --- @input limit: integer optional default=20 Max commits to include
//! ```
//! Inputs are validated strictly against the declared schema before any Lua executes.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Relative directory under a project root where inline recipes are stored.
pub const RECIPES_REL_DIR = ".ymir/recipes";
/// Maximum byte length of a recipe name (`[a-z0-9][a-z0-9_-]{0,63}`).
pub const RECIPE_NAME_MAX_BYTES: usize = 64;
/// Maximum byte length of a declared input field name.
pub const INPUT_NAME_MAX_BYTES: usize = 64;
/// Maximum byte size of one `.lua` recipe file.
pub const RECIPE_FILE_MAX_BYTES: usize = 64 * 1024;
/// Maximum number of declared `@input` fields per recipe.
pub const RECIPE_INPUTS_MAX: usize = 32;
/// Maximum number of recipes returned by `list_recipes`.
pub const RECIPE_LIST_MAX: usize = 128;
/// Maximum number of supplied inputs checked in one `validate_inputs` call.
pub const SUPPLIED_INPUTS_MAX: usize = 64;
/// Maximum number of lines inspected in the leading metadata header block.
pub const HEADER_LINES_MAX: usize = 128;

/// Closed-set input value type declared by `--- @input <name>: <type> ...`.
pub const InputType = enum(u8) {
    string,
    integer,
    number,
    boolean,
    array,
    table,
};

pub const ParseTypeError = error{
    UnknownInputType,
};

/// Parses a closed-set `InputType` string.
pub fn parse_input_type(raw: []const u8) ParseTypeError!InputType {
    return std.meta.stringToEnum(InputType, raw) orelse error.UnknownInputType;
}

/// Closed-set requirement modifier in `--- @input` declarations.
const RequirementFlag = enum(u8) {
    required,
    optional,
};

/// One declared input parameter from a recipe metadata header.
pub const InputSpec = struct {
    name: []const u8,
    kind: InputType,
    required: bool,
    default_text: ?[]const u8 = null,
    description: []const u8 = "",
};

/// Parsed, owned recipe metadata and Lua source body.
pub const RecipeMeta = struct {
    name: []const u8,
    description: []const u8,
    inputs: []InputSpec,
    source_path: []const u8,
    body: []const u8,

    pub fn deinit(self: *RecipeMeta, gpa: Allocator) void {
        if (self.name.len > 0) gpa.free(self.name);
        if (self.description.len > 0) gpa.free(self.description);
        for (self.inputs) |spec| {
            if (spec.name.len > 0) gpa.free(spec.name);
            if (spec.default_text) |d| {
                if (d.len > 0) gpa.free(d);
            }
            if (spec.description.len > 0) gpa.free(spec.description);
        }
        if (self.inputs.len > 0) gpa.free(self.inputs);
        if (self.source_path.len > 0) gpa.free(self.source_path);
        if (self.body.len > 0) gpa.free(self.body);
        self.* = undefined;
    }
};

/// Frees a slice of recipes returned by `list_recipes`.
pub fn free_recipe_list(gpa: Allocator, list: []RecipeMeta) void {
    for (list) |*item| item.deinit(gpa);
    if (list.len > 0) gpa.free(list);
}

/// Structured input for `save_recipe`.
pub const SaveRecipeInput = struct {
    name: []const u8,
    description: []const u8 = "",
    inputs: []const InputSpec = &.{},
    body: []const u8,
};

/// Key-value pair inside a `table` input value.
pub const TableEntry = struct {
    key: []const u8,
    value: []const u8,
};

/// Typed runtime value supplied for a recipe input before Lua execution.
pub const InputValue = union(InputType) {
    string: []const u8,
    integer: i64,
    number: f64,
    boolean: bool,
    array: []const []const u8,
    table: []const TableEntry,
};

/// One caller-supplied named input passed to `validate_inputs`.
pub const NamedInput = struct {
    name: []const u8,
    value: InputValue,
};

/// Closed-set validation failure kind for a recipe input.
pub const ValidationIssueKind = enum(u8) {
    missing_required,
    wrong_type,
    unknown_field,
    duplicate_field,
};

/// One structured validation issue discovered before running a recipe.
pub const ValidationIssue = struct {
    field: []const u8,
    kind: ValidationIssueKind,
    expected: ?InputType = null,
    actual: ?InputType = null,
};

/// Owned result of `validate_inputs`.
pub const ValidationResult = struct {
    ok: bool,
    issues: []ValidationIssue,
    error_text: []u8,

    pub fn deinit(self: *ValidationResult, gpa: Allocator) void {
        for (self.issues) |issue| {
            if (issue.field.len > 0) gpa.free(issue.field);
        }
        if (self.issues.len > 0) gpa.free(self.issues);
        if (self.error_text.len > 0) gpa.free(self.error_text);
        self.* = undefined;
    }
};

pub const NameError = error{
    InvalidRecipeName,
};

pub const PathError = Allocator.Error || NameError;

pub const ParseHeaderError = Allocator.Error || NameError || ParseTypeError || error{
    MissingRecipeHeader,
    DuplicateRecipeHeader,
    DuplicateDescriptionHeader,
    InvalidHeaderDirective,
    InvalidInputSpec,
    DuplicateInputName,
    TooManyInputs,
    HeaderTooLong,
    NameMismatch,
    EmptyBody,
    RecipeTooLarge,
};

pub const SaveError = ParseHeaderError || error{
    SymlinkForbidden,
    IoFailed,
};

pub const LoadError = ParseHeaderError || error{
    RecipeNotFound,
    SymlinkForbidden,
    IoFailed,
};

pub const ListError = ParseHeaderError || error{
    TooManyRecipes,
    SymlinkForbidden,
    IoFailed,
};

pub const ValidateError = Allocator.Error || error{
    TooManySuppliedInputs,
};

/// Validates a recipe name against `[a-z0-9][a-z0-9_-]{0,63}`.
/// Rejects path separators, `..`, `.`, spaces, uppercase, and control characters.
pub fn validate_recipe_name(name: []const u8) NameError!void {
    if (name.len == 0 or name.len > RECIPE_NAME_MAX_BYTES) return error.InvalidRecipeName;
    const first = name[0];
    const first_ok = (first >= 'a' and first <= 'z') or (first >= '0' and first <= '9');
    if (!first_ok) return error.InvalidRecipeName;
    for (name[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '_' or c == '-';
        if (!ok) return error.InvalidRecipeName;
    }
}

/// Validates an input field identifier against `[a-zA-Z_][a-zA-Z0-9_]{0,63}`.
pub fn is_valid_input_name(name: []const u8) bool {
    if (name.len == 0 or name.len > INPUT_NAME_MAX_BYTES) return false;
    const first = name[0];
    if (!std.ascii.isAlphabetic(first) and first != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Returns the canonical relative path `.ymir/recipes/<name>.lua` after validating `name`.
pub fn recipe_rel_path(gpa: Allocator, name: []const u8) PathError![]u8 {
    try validate_recipe_name(name);
    return try std.fmt.allocPrint(gpa, "{s}/{s}.lua", .{ RECIPES_REL_DIR, name });
}

fn format_leaf_name(buf: *[RECIPE_NAME_MAX_BYTES + 4]u8, name: []const u8) NameError![]const u8 {
    try validate_recipe_name(name);
    return std.fmt.bufPrint(buf, "{s}.lua", .{name}) catch unreachable;
}

fn contains_newline(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "\r\n") != null;
}

/// Formats a structured recipe into canonical `.ymir/recipes/<name>.lua` text with header.
pub fn format_recipe_source(gpa: Allocator, input: SaveRecipeInput) ParseHeaderError![]u8 {
    try validate_recipe_name(input.name);
    if (contains_newline(input.description)) return error.InvalidHeaderDirective;
    if (input.inputs.len > RECIPE_INPUTS_MAX) return error.TooManyInputs;
    if (std.mem.trim(u8, input.body, " \t\r\n").len == 0) return error.EmptyBody;

    for (input.inputs, 0..) |spec, idx| {
        if (!is_valid_input_name(spec.name)) return error.InvalidInputSpec;
        if (contains_newline(spec.description)) return error.InvalidInputSpec;
        if (spec.default_text) |d| {
            if (d.len == 0 or std.mem.indexOfAny(u8, d, " \t\r\n") != null) {
                return error.InvalidInputSpec;
            }
        }
        for (input.inputs[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.name, spec.name)) return error.DuplicateInputName;
        }
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);

    const header_name = try std.fmt.allocPrint(gpa, "--- @recipe {s}\n", .{input.name});
    defer gpa.free(header_name);
    try out.appendSlice(gpa, header_name);

    const desc_trimmed = std.mem.trim(u8, input.description, " \t");
    if (desc_trimmed.len > 0) {
        const desc_line = try std.fmt.allocPrint(gpa, "--- @description {s}\n", .{desc_trimmed});
        defer gpa.free(desc_line);
        try out.appendSlice(gpa, desc_line);
    }

    for (input.inputs) |spec| {
        const req_word: []const u8 = if (spec.required) "required" else "optional";
        const base = try std.fmt.allocPrint(
            gpa,
            "--- @input {s}: {s} {s}",
            .{ spec.name, @tagName(spec.kind), req_word },
        );
        defer gpa.free(base);
        try out.appendSlice(gpa, base);

        if (spec.default_text) |def_val| {
            const def_part = try std.fmt.allocPrint(gpa, " default={s}", .{def_val});
            defer gpa.free(def_part);
            try out.appendSlice(gpa, def_part);
        }
        const spec_desc = std.mem.trim(u8, spec.description, " \t");
        if (spec_desc.len > 0) {
            try out.append(gpa, ' ');
            try out.appendSlice(gpa, spec_desc);
        }
        try out.append(gpa, '\n');
    }

    try out.appendSlice(gpa, input.body);
    if (input.body[input.body.len - 1] != '\n') {
        try out.append(gpa, '\n');
    }

    if (out.items.len > RECIPE_FILE_MAX_BYTES) return error.RecipeTooLarge;
    return try out.toOwnedSlice(gpa);
}

const HeaderDirective = enum(u8) {
    recipe,
    description,
    input,
};

fn parse_header_directive(word: []const u8) error{InvalidHeaderDirective}!HeaderDirective {
    return std.meta.stringToEnum(HeaderDirective, word) orelse error.InvalidHeaderDirective;
}

fn split_first_word(text: []const u8) struct { word: []const u8, rest: []const u8 } {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    if (trimmed.len == 0) return .{ .word = "", .rest = "" };
    var i: usize = 0;
    while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != '\t') : (i += 1) {}
    return .{
        .word = trimmed[0..i],
        .rest = std.mem.trimStart(u8, trimmed[i..], " \t"),
    };
}

fn parse_input_line(gpa: Allocator, raw: []const u8) ParseHeaderError!InputSpec {
    const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return error.InvalidInputSpec;
    const name = std.mem.trim(u8, raw[0..colon], " \t");
    if (!is_valid_input_name(name)) return error.InvalidInputSpec;

    const after_colon = std.mem.trimStart(u8, raw[colon + 1 ..], " \t");
    const type_split = split_first_word(after_colon);
    if (type_split.word.len == 0) return error.InvalidInputSpec;
    const kind = try parse_input_type(type_split.word);

    var rest = type_split.rest;
    var required = true;
    var default_slice: ?[]const u8 = null;

    if (rest.len > 0) {
        const next_split = split_first_word(rest);
        if (std.meta.stringToEnum(RequirementFlag, next_split.word)) |flag| {
            required = switch (flag) {
                .required => true,
                .optional => false,
            };
            rest = next_split.rest;
        }
    }

    if (rest.len > 0) {
        const maybe_def = split_first_word(rest);
        if (std.mem.startsWith(u8, maybe_def.word, "default=")) {
            const val = maybe_def.word["default=".len..];
            if (val.len == 0) return error.InvalidInputSpec;
            default_slice = val;
            rest = maybe_def.rest;
        }
    }

    // Strip optional leading separator (`-` or `--`) before description text.
    var desc_raw = std.mem.trim(u8, rest, " \t");
    if (std.mem.startsWith(u8, desc_raw, "- ")) {
        desc_raw = std.mem.trimStart(u8, desc_raw[2..], " \t");
    }

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);

    const owned_default: ?[]const u8 = if (default_slice) |d|
        try gpa.dupe(u8, d)
    else
        null;
    errdefer if (owned_default) |d| gpa.free(d);

    const owned_desc: []const u8 = if (desc_raw.len > 0)
        try gpa.dupe(u8, desc_raw)
    else
        "";

    return .{
        .name = owned_name,
        .kind = kind,
        .required = required,
        .default_text = owned_default,
        .description = owned_desc,
    };
}

/// Parses a `.ymir/recipes/<name>.lua` source buffer into an owned `RecipeMeta`.
/// When `expected_name` is non-null, verifies the declared `@recipe` name matches it.
pub fn parse_recipe_source(
    gpa: Allocator,
    source: []const u8,
    expected_name: ?[]const u8,
) ParseHeaderError!RecipeMeta {
    if (source.len > RECIPE_FILE_MAX_BYTES) return error.RecipeTooLarge;

    var recipe_name: ?[]u8 = null;
    errdefer if (recipe_name) |n| gpa.free(n);

    var description: ?[]u8 = null;
    errdefer if (description) |d| gpa.free(d);

    var inputs: std.ArrayListUnmanaged(InputSpec) = .empty;
    errdefer {
        for (inputs.items) |spec| {
            if (spec.name.len > 0) gpa.free(spec.name);
            if (spec.default_text) |d| gpa.free(d);
            if (spec.description.len > 0) gpa.free(spec.description);
        }
        inputs.deinit(gpa);
    }

    var pos: usize = 0;
    var header_lines: usize = 0;
    var body_start: usize = 0;

    while (pos < source.len) {
        const line_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        const next_pos = if (line_end < source.len) line_end + 1 else source.len;
        const raw_line = std.mem.trimEnd(u8, source[pos..line_end], "\r");
        const trimmed = std.mem.trimStart(u8, raw_line, " \t");

        if (!std.mem.startsWith(u8, trimmed, "---")) {
            body_start = pos;
            break;
        }

        header_lines += 1;
        if (header_lines > HEADER_LINES_MAX) return error.HeaderTooLong;

        const content = std.mem.trim(u8, trimmed[3..], " \t");
        if (content.len > 0) {
            if (content[0] != '@') return error.InvalidHeaderDirective;
            const split = split_first_word(content[1..]);
            const directive = try parse_header_directive(split.word);
            switch (directive) {
                .recipe => {
                    if (recipe_name != null) return error.DuplicateRecipeHeader;
                    const name_val = std.mem.trim(u8, split.rest, " \t");
                    try validate_recipe_name(name_val);
                    recipe_name = try gpa.dupe(u8, name_val);
                },
                .description => {
                    if (description != null) return error.DuplicateDescriptionHeader;
                    description = try gpa.dupe(u8, std.mem.trim(u8, split.rest, " \t"));
                },
                .input => {
                    if (inputs.items.len >= RECIPE_INPUTS_MAX) return error.TooManyInputs;
                    const spec = try parse_input_line(gpa, split.rest);
                    errdefer {
                        gpa.free(spec.name);
                        if (spec.default_text) |d| gpa.free(d);
                        if (spec.description.len > 0) gpa.free(spec.description);
                    }
                    for (inputs.items) |prev| {
                        if (std.mem.eql(u8, prev.name, spec.name)) {
                            return error.DuplicateInputName;
                        }
                    }
                    try inputs.append(gpa, spec);
                },
            }
        }

        pos = next_pos;
        body_start = next_pos;
    }

    const final_name = recipe_name orelse return error.MissingRecipeHeader;
    if (expected_name) |exp| {
        if (!std.mem.eql(u8, final_name, exp)) return error.NameMismatch;
    }

    const body_raw = source[body_start..];
    if (std.mem.trim(u8, body_raw, " \t\r\n").len == 0) return error.EmptyBody;

    const source_path = try recipe_rel_path(gpa, final_name);
    errdefer gpa.free(source_path);

    const body_owned = try gpa.dupe(u8, body_raw);
    errdefer gpa.free(body_owned);

    const owned_inputs = try inputs.toOwnedSlice(gpa);
    const desc_slice: []const u8 = description orelse "";

    return .{
        .name = final_name,
        .description = desc_slice,
        .inputs = owned_inputs,
        .source_path = source_path,
        .body = body_owned,
    };
}

fn ensure_subdir_no_symlink(
    io: Io,
    parent: Io.Dir,
    name: []const u8,
    iterate: bool,
) (error{ SymlinkForbidden, IoFailed })!Io.Dir {
    parent.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.IoFailed,
    };
    const st = parent.statFile(io, name, .{ .follow_symlinks = false }) catch {
        return error.IoFailed;
    };
    if (st.kind == .sym_link) return error.SymlinkForbidden;
    if (st.kind != .directory) return error.IoFailed;
    return parent.openDir(io, name, .{
        .follow_symlinks = false,
        .iterate = iterate,
    }) catch |err| switch (err) {
        error.SymLinkLoop, error.NotDir => return error.SymlinkForbidden,
        else => return error.IoFailed,
    };
}

fn open_recipes_dir_readonly(
    io: Io,
    root_dir: Io.Dir,
    iterate: bool,
) (error{ NotFound, SymlinkForbidden, IoFailed })!Io.Dir {
    const ymir_st = root_dir.statFile(io, ".ymir", .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return error.IoFailed,
        };
    if (ymir_st.kind == .sym_link) return error.SymlinkForbidden;
    if (ymir_st.kind != .directory) return error.IoFailed;

    var ymir_dir = root_dir.openDir(io, ".ymir", .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return error.NotFound,
            error.SymLinkLoop, error.NotDir => return error.SymlinkForbidden,
            else => return error.IoFailed,
        };
    defer ymir_dir.close(io);

    const rec_st = ymir_dir.statFile(io, "recipes", .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return error.IoFailed,
        };
    if (rec_st.kind == .sym_link) return error.SymlinkForbidden;
    if (rec_st.kind != .directory) return error.IoFailed;

    return ymir_dir.openDir(io, "recipes", .{
        .follow_symlinks = false,
        .iterate = iterate,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        error.SymLinkLoop, error.NotDir => return error.SymlinkForbidden,
        else => return error.IoFailed,
    };
}

/// Validates and saves a recipe under `<root_dir>/.ymir/recipes/<name>.lua`.
/// Admission checks run strictly before opening or creating any filesystem entry.
pub fn save_recipe(
    gpa: Allocator,
    io: Io,
    root_dir: Io.Dir,
    input: SaveRecipeInput,
) SaveError!RecipeMeta {
    // Admission and formatting strictly before touching the filesystem.
    const source = try format_recipe_source(gpa, input);
    defer gpa.free(source);

    var leaf_buf: [RECIPE_NAME_MAX_BYTES + 4]u8 = undefined;
    const leaf = try format_leaf_name(&leaf_buf, input.name);

    var meta = try parse_recipe_source(gpa, source, input.name);
    errdefer meta.deinit(gpa);

    var ymir_dir = try ensure_subdir_no_symlink(io, root_dir, ".ymir", false);
    defer ymir_dir.close(io);

    var rec_dir = try ensure_subdir_no_symlink(io, ymir_dir, "recipes", false);
    defer rec_dir.close(io);

    if (rec_dir.statFile(io, leaf, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.SymlinkForbidden;
        if (st.kind != .file) return error.IoFailed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.IoFailed,
    }

    var file = rec_dir.createFile(io, leaf, .{ .truncate = true }) catch {
        return error.IoFailed;
    };
    defer file.close(io);

    file.writeStreamingAll(io, source) catch return error.IoFailed;
    return meta;
}

/// Validates `name` and loads `<root_dir>/.ymir/recipes/<name>.lua`.
pub fn load_recipe(
    gpa: Allocator,
    io: Io,
    root_dir: Io.Dir,
    name: []const u8,
) LoadError!RecipeMeta {
    var leaf_buf: [RECIPE_NAME_MAX_BYTES + 4]u8 = undefined;
    const leaf = try format_leaf_name(&leaf_buf, name);

    var rec_dir = open_recipes_dir_readonly(io, root_dir, false) catch |err| switch (err) {
        error.NotFound => return error.RecipeNotFound,
        error.SymlinkForbidden => return error.SymlinkForbidden,
        error.IoFailed => return error.IoFailed,
    };
    defer rec_dir.close(io);

    const st = rec_dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.RecipeNotFound,
        else => return error.IoFailed,
    };
    if (st.kind == .sym_link) return error.SymlinkForbidden;
    if (st.kind != .file) return error.RecipeNotFound;
    if (st.size > RECIPE_FILE_MAX_BYTES) return error.RecipeTooLarge;

    const raw = rec_dir.readFileAlloc(
        io,
        leaf,
        gpa,
        .limited(RECIPE_FILE_MAX_BYTES),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.RecipeNotFound,
        error.StreamTooLong => return error.RecipeTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    return try parse_recipe_source(gpa, raw, name);
}

fn sort_recipes_by_name(items: []RecipeMeta) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and std.mem.order(u8, cur.name, items[j - 1].name) == .lt) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

/// Lists and parses all valid recipes under `<root_dir>/.ymir/recipes/*.lua`, sorted by name.
/// Returns an empty slice when `<root_dir>/.ymir/recipes/` does not exist yet.
pub fn list_recipes(
    gpa: Allocator,
    io: Io,
    root_dir: Io.Dir,
) ListError![]RecipeMeta {
    var rec_dir = open_recipes_dir_readonly(io, root_dir, true) catch |err| switch (err) {
        error.NotFound => return &.{},
        error.SymlinkForbidden => return error.SymlinkForbidden,
        error.IoFailed => return error.IoFailed,
    };
    defer rec_dir.close(io);

    var out: std.ArrayListUnmanaged(RecipeMeta) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(gpa);
        out.deinit(gpa);
    }

    var it = rec_dir.iterate();
    while (true) {
        const maybe_entry = it.next(io) catch return error.IoFailed;
        const entry = maybe_entry orelse break;
        if (!std.mem.endsWith(u8, entry.name, ".lua")) continue;
        if (entry.kind == .sym_link) return error.SymlinkForbidden;
        if (entry.kind != .file) continue;

        if (out.items.len >= RECIPE_LIST_MAX) return error.TooManyRecipes;

        const stem = entry.name[0 .. entry.name.len - ".lua".len];
        try validate_recipe_name(stem);

        const raw = rec_dir.readFileAlloc(
            io,
            entry.name,
            gpa,
            .limited(RECIPE_FILE_MAX_BYTES),
        ) catch |err| switch (err) {
            error.StreamTooLong => return error.RecipeTooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(raw);

        const parsed = try parse_recipe_source(gpa, raw, stem);
        try out.append(gpa, parsed);
    }

    sort_recipes_by_name(out.items);
    return try out.toOwnedSlice(gpa);
}

fn value_matches_type(expected: InputType, value: InputValue) bool {
    const actual: InputType = std.meta.activeTag(value);
    if (actual == expected) return true;
    // An integer is a valid Lua number.
    if (expected == .number and actual == .integer) return true;
    return false;
}

fn find_input_spec(inputs: []const InputSpec, name: []const u8) ?InputSpec {
    for (inputs) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

fn sample_value_for(kind: InputType) []const u8 {
    return switch (kind) {
        .string => "\"...\"",
        .integer => "1",
        .number => "1.0",
        .boolean => "true",
        .array => "{\"a\"}",
        .table => "{k=\"v\"}",
    };
}

/// Validates `supplied` arguments against `meta.inputs` BEFORE any Lua executes.
/// When invalid, formats `error_text` strictly as `Error: ...\nNext step: ...`.
pub fn validate_inputs(
    gpa: Allocator,
    meta: *const RecipeMeta,
    supplied: []const NamedInput,
) ValidateError!ValidationResult {
    if (supplied.len > SUPPLIED_INPUTS_MAX) return error.TooManySuppliedInputs;

    var issues: std.ArrayListUnmanaged(ValidationIssue) = .empty;
    errdefer {
        for (issues.items) |issue| gpa.free(issue.field);
        issues.deinit(gpa);
    }

    // Check unknown, duplicate, and wrong-type supplied inputs.
    for (supplied, 0..) |item, idx| {
        var duplicate = false;
        for (supplied[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.name, item.name)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            try issues.append(gpa, .{
                .field = try gpa.dupe(u8, item.name),
                .kind = .duplicate_field,
            });
            continue;
        }

        const spec = find_input_spec(meta.inputs, item.name) orelse {
            try issues.append(gpa, .{
                .field = try gpa.dupe(u8, item.name),
                .kind = .unknown_field,
            });
            continue;
        };

        if (!value_matches_type(spec.kind, item.value)) {
            try issues.append(gpa, .{
                .field = try gpa.dupe(u8, item.name),
                .kind = .wrong_type,
                .expected = spec.kind,
                .actual = std.meta.activeTag(item.value),
            });
        }
    }

    // Check missing required declared inputs.
    for (meta.inputs) |spec| {
        if (!spec.required) continue;
        var found = false;
        for (supplied) |item| {
            if (std.mem.eql(u8, item.name, spec.name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            try issues.append(gpa, .{
                .field = try gpa.dupe(u8, spec.name),
                .kind = .missing_required,
                .expected = spec.kind,
            });
        }
    }

    if (issues.items.len == 0) {
        return .{
            .ok = true,
            .issues = &.{},
            .error_text = &.{},
        };
    }

    var msg: std.ArrayListUnmanaged(u8) = .empty;
    errdefer msg.deinit(gpa);

    const prefix = try std.fmt.allocPrint(
        gpa,
        "Error: invalid inputs for recipe \"{s}\": ",
        .{meta.name},
    );
    defer gpa.free(prefix);
    try msg.appendSlice(gpa, prefix);

    for (issues.items, 0..) |issue, idx| {
        if (idx > 0) try msg.appendSlice(gpa, "; ");
        const part = switch (issue.kind) {
            .missing_required => try std.fmt.allocPrint(
                gpa,
                "missing required input '{s}' ({s})",
                .{ issue.field, @tagName(issue.expected.?) },
            ),
            .wrong_type => try std.fmt.allocPrint(
                gpa,
                "input '{s}' expected {s}, got {s}",
                .{ issue.field, @tagName(issue.expected.?), @tagName(issue.actual.?) },
            ),
            .unknown_field => try std.fmt.allocPrint(
                gpa,
                "unknown input '{s}'",
                .{issue.field},
            ),
            .duplicate_field => try std.fmt.allocPrint(
                gpa,
                "duplicate input '{s}'",
                .{issue.field},
            ),
        };
        defer gpa.free(part);
        try msg.appendSlice(gpa, part);
    }

    const next_prefix = try std.fmt.allocPrint(
        gpa,
        ".\nNext step: call recipe{{name=\"{s}\", inputs={{",
        .{meta.name},
    );
    defer gpa.free(next_prefix);
    try msg.appendSlice(gpa, next_prefix);

    for (meta.inputs, 0..) |spec, idx| {
        if (idx > 0) try msg.appendSlice(gpa, ", ");
        const sample = try std.fmt.allocPrint(
            gpa,
            "{s}={s}",
            .{ spec.name, sample_value_for(spec.kind) },
        );
        defer gpa.free(sample);
        try msg.appendSlice(gpa, sample);
    }
    try msg.appendSlice(gpa, "}}.");

    return .{
        .ok = false,
        .issues = try issues.toOwnedSlice(gpa),
        .error_text = try msg.toOwnedSlice(gpa),
    };
}

const testing = std.testing;

test "recipes: save, load, and list round-trip under .ymir/recipes/" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Empty workspace returns empty list without error.
    const empty_list = try list_recipes(gpa, io, tmp.dir);
    defer free_recipe_list(gpa, empty_list);
    try testing.expectEqual(@as(usize, 0), empty_list.len);

    const inputs_a = [_]InputSpec{
        .{
            .name = "tag",
            .kind = .string,
            .required = true,
            .description = "Git tag to diff from",
        },
        .{
            .name = "limit",
            .kind = .integer,
            .required = false,
            .default_text = "20",
            .description = "Maximum commits",
        },
    };
    var saved_a = try save_recipe(gpa, io, tmp.dir, .{
        .name = "release_notes",
        .description = "Summarize commits since a tag",
        .inputs = &inputs_a,
        .body = "return git{range=args.tag .. '..HEAD'}\n",
    });
    defer saved_a.deinit(gpa);

    var saved_b = try save_recipe(gpa, io, tmp.dir, .{
        .name = "alpha-check",
        .description = "Run check on src",
        .inputs = &.{},
        .body = "local ok, rep = check{paths={'src'}}\nreturn rep\n",
    });
    defer saved_b.deinit(gpa);

    var loaded = try load_recipe(gpa, io, tmp.dir, "release_notes");
    defer loaded.deinit(gpa);
    try testing.expectEqualStrings("release_notes", loaded.name);
    try testing.expectEqualStrings("Summarize commits since a tag", loaded.description);
    try testing.expectEqualStrings(".ymir/recipes/release_notes.lua", loaded.source_path);
    try testing.expectEqual(@as(usize, 2), loaded.inputs.len);
    try testing.expectEqualStrings("tag", loaded.inputs[0].name);
    try testing.expectEqual(InputType.string, loaded.inputs[0].kind);
    try testing.expect(loaded.inputs[0].required);
    try testing.expectEqualStrings("limit", loaded.inputs[1].name);
    try testing.expectEqual(InputType.integer, loaded.inputs[1].kind);
    try testing.expect(!loaded.inputs[1].required);
    try testing.expectEqualStrings("20", loaded.inputs[1].default_text.?);
    try testing.expect(std.mem.indexOf(u8, loaded.body, "git{range=") != null);

    // list_recipes returns recipes sorted deterministically by name.
    const listed = try list_recipes(gpa, io, tmp.dir);
    defer free_recipe_list(gpa, listed);
    try testing.expectEqual(@as(usize, 2), listed.len);
    try testing.expectEqualStrings("alpha-check", listed[0].name);
    try testing.expectEqualStrings("release_notes", listed[1].name);
}

test "recipes: validate_inputs covers happy, missing required, wrong type, and unknown field" {
    const gpa = testing.allocator;
    const source =
        "--- @recipe deploy_preview\n" ++
        "--- @description Deploy a preview environment\n" ++
        "--- @input env: string required Target environment\n" ++
        "--- @input replicas: integer required Instance count\n" ++
        "--- @input ratio: number optional default=0.5 Traffic weight\n" ++
        "--- @input dry_run: boolean optional\n" ++
        "return args.env\n";

    var meta = try parse_recipe_source(gpa, source, "deploy_preview");
    defer meta.deinit(gpa);

    // Happy path (also proves integer is accepted for number input).
    {
        const supplied = [_]NamedInput{
            .{ .name = "env", .value = .{ .string = "staging" } },
            .{ .name = "replicas", .value = .{ .integer = 3 } },
            .{ .name = "ratio", .value = .{ .integer = 1 } },
            .{ .name = "dry_run", .value = .{ .boolean = true } },
        };
        var res = try validate_inputs(gpa, &meta, &supplied);
        defer res.deinit(gpa);
        try testing.expect(res.ok);
        try testing.expectEqual(@as(usize, 0), res.issues.len);
        try testing.expectEqual(@as(usize, 0), res.error_text.len);
    }

    // Missing required field.
    {
        const supplied = [_]NamedInput{
            .{ .name = "env", .value = .{ .string = "staging" } },
        };
        var res = try validate_inputs(gpa, &meta, &supplied);
        defer res.deinit(gpa);
        try testing.expect(!res.ok);
        try testing.expectEqual(@as(usize, 1), res.issues.len);
        try testing.expectEqual(ValidationIssueKind.missing_required, res.issues[0].kind);
        try testing.expectEqualStrings("replicas", res.issues[0].field);
        try testing.expect(std.mem.startsWith(u8, res.error_text, "Error: "));
        try testing.expect(std.mem.indexOf(u8, res.error_text, "\nNext step: ") != null);
    }

    // Wrong type (string supplied for integer) + unknown field.
    {
        const supplied = [_]NamedInput{
            .{ .name = "env", .value = .{ .string = "staging" } },
            .{ .name = "replicas", .value = .{ .string = "three" } },
            .{ .name = "bogus", .value = .{ .boolean = false } },
        };
        var res = try validate_inputs(gpa, &meta, &supplied);
        defer res.deinit(gpa);
        try testing.expect(!res.ok);
        try testing.expectEqual(@as(usize, 2), res.issues.len);
        try testing.expectEqual(ValidationIssueKind.wrong_type, res.issues[0].kind);
        try testing.expectEqual(InputType.integer, res.issues[0].expected.?);
        try testing.expectEqual(InputType.string, res.issues[0].actual.?);
        try testing.expectEqual(ValidationIssueKind.unknown_field, res.issues[1].kind);
        try testing.expectEqualStrings("bogus", res.issues[1].field);
        try testing.expect(
            std.mem.indexOf(u8, res.error_text, "expected integer, got string") != null,
        );
        try testing.expect(std.mem.indexOf(u8, res.error_text, "unknown input 'bogus'") != null);
        try testing.expect(std.mem.indexOf(u8, res.error_text, "\nNext step: ") != null);
    }
}

test "recipes: path traversal and invalid recipe names are rejected before filesystem access" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const bad_names = [_][]const u8{
        "",
        ".",
        "..",
        "../evil",
        "sub/name",
        "sub\\name",
        "-leading-dash",
        "_leading_underscore",
        "UpperCase",
        "has space",
        "name.lua",
    };
    const too_long_name: [RECIPE_NAME_MAX_BYTES + 1]u8 = @splat('a');
    try testing.expectError(error.InvalidRecipeName, validate_recipe_name(&too_long_name));
    try testing.expectError(
        error.InvalidRecipeName,
        save_recipe(gpa, io, tmp.dir, .{ .name = &too_long_name, .body = "return 1\n" }),
    );

    for (bad_names) |bad| {
        try testing.expectError(error.InvalidRecipeName, validate_recipe_name(bad));
        try testing.expectError(
            error.InvalidRecipeName,
            save_recipe(gpa, io, tmp.dir, .{ .name = bad, .body = "return 1\n" }),
        );
        try testing.expectError(
            error.InvalidRecipeName,
            load_recipe(gpa, io, tmp.dir, bad),
        );
    }

    // Confirm no .ymir folder was created when admission failed.
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, ".ymir", .{ .follow_symlinks = false }),
    );
}

test "recipes: invalid headers, unknown types, duplicate inputs, and mismatched names fail" {
    const gpa = testing.allocator;

    // Missing @recipe header.
    try testing.expectError(
        error.MissingRecipeHeader,
        parse_recipe_source(gpa, "return 1\n", null),
    );

    // Unknown @directive.
    try testing.expectError(
        error.InvalidHeaderDirective,
        parse_recipe_source(gpa, "--- @recipe ok\n--- @bogus foo\nreturn 1\n", null),
    );

    // Unknown input type.
    try testing.expectError(
        error.UnknownInputType,
        parse_recipe_source(
            gpa,
            "--- @recipe ok\n--- @input x: float required\nreturn 1\n",
            null,
        ),
    );

    // Duplicate input name.
    try testing.expectError(
        error.DuplicateInputName,
        parse_recipe_source(
            gpa,
            "--- @recipe ok\n" ++
                "--- @input x: string required\n" ++
                "--- @input x: integer optional\nreturn 1\n",
            null,
        ),
    );

    // Header name mismatch with filename stem.
    try testing.expectError(
        error.NameMismatch,
        parse_recipe_source(gpa, "--- @recipe alpha\nreturn 1\n", "beta"),
    );

    // Empty body after header.
    try testing.expectError(
        error.EmptyBody,
        parse_recipe_source(gpa, "--- @recipe alpha\n   \n", "alpha"),
    );
}
