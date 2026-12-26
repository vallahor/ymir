//! Native `img{}` builtin for codemode: image viewing, cropping, visual/pixel comparison,
//! exact eyedropper color sampling, and dominant palette extraction.
//!
//! Pure Zig + vendored `stb_png` (PNG/JPEG/GIF decode, resize, PNG encode; WebP raw attach).
//! Every file path passes Ymir's read PolicyGate and sandbox `access_guard(.read)`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const stb = @import("stb_png");
const types = @import("../providers/types.zig");
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const platform_paths = @import("../platform/paths.zig");
const image_shrink = @import("../agent/image_shrink.zig");
const read_image = @import("../agent/read_image.zig");
const codemode = @import("codemode.zig");
const surface = @import("surface.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const LuaFailure = value.Error;

/// Maximum attached images per codemode script call.
pub const IMAGES_MAX: usize = 6;
/// Default long-edge pixel limit when scaling attached images.
pub const DEFAULT_MAX_SIDE: u32 = 1568;
/// Hard ceiling for `max_side`.
pub const MAX_SIDE_CAP: u32 = 2048;
/// Maximum raw bytes per attached image (matches `read_image.READ_IMAGE_MAX`).
pub const READ_IMAGE_MAX: u32 = read_image.READ_IMAGE_MAX;
/// Maximum raw file bytes read from disk before decoding/scaling.
pub const READ_FILE_MAX: u32 = 41_943_040;
/// Maximum total base64 payload bytes across all attached images in one codemode call (12 MiB).
pub const TOTAL_BASE64_MAX: usize = 12 * 1024 * 1024;
/// Default per-channel delta threshold for `compare`.
pub const DEFAULT_THRESHOLD: u32 = 8;
/// Default top-N colors returned by `palette`.
pub const DEFAULT_PALETTE_TOP: u32 = 6;
/// Maximum top-N colors returned by `palette`.
pub const PALETTE_TOP_MAX: u32 = 32;
/// Maximum eyedropper sample points per call.
pub const SAMPLES_MAX: usize = 256;
pub const CONTRASTS_MAX: usize = 32;
pub const CHANGED_REGIONS_MAX: usize = 8;
const CHANGED_GRID_DIM: usize = 32;

const RGBA_BYTES: c_int = 4;

const PNG_SIG = "\x89PNG\r\n\x1a\n";
const JPEG_SIG = "\xff\xd8\xff";
const GIF87_SIG = "GIF87a";
const GIF89_SIG = "GIF89a";

pub const TEXT_ONLY_NOTICE =
    "Active model does not accept images (0 images attached; numeric results returned).";

pub const Context = struct {
    io: std.Io,
    root: []const u8,
    home_env: []const u8,
    takes_images: bool,
    /// Arena whose lifetime matches `codemode.Result` (outlives the Lua VM).
    result_arena: Allocator,
    images: *std.ArrayList(types.Image),
    total_base64_bytes: *usize,
    /// Per-block raw byte ceiling for MCP backends that drop large inline images (`0` = none).
    max_image_bytes: u32 = 0,
};

pub const CompareMode = surface.ImgCompareMode;

pub const ImageFormat = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn mime(fmt: ImageFormat) []const u8 {
        return switch (fmt) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }

    pub fn supports_pixels(fmt: ImageFormat) bool {
        return switch (fmt) {
            .png, .jpeg, .gif => true,
            .webp => false,
        };
    }
};

const CompareField = enum { ref, actual, crop, ref_crop, actual_crop };
const CropField = enum { x, y, w, h, label };
const SampleField = enum { x, y };
const ContrastField = enum { fg, bg, label };
const PaletteField = enum { x, y, w, h, top };

pub const RectInput = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    label: []const u8 = "",
};

pub const PixelRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

const SamplePoint = struct {
    x: i64,
    y: i64,
};

const ContrastPair = struct {
    fg: SamplePoint,
    bg: SamplePoint,
    label: []const u8 = "",
};

const PaletteSpec = struct {
    rect: ?RectInput = null,
    top: u32 = DEFAULT_PALETTE_TOP,
};

const ParsedArgs = struct {
    paths: []const []const u8 = &.{},
    labels: []const []const u8 = &.{},
    max_side: u32 = DEFAULT_MAX_SIDE,
    attach: ?bool = null,
    tile_max: ?u32 = null,
    crops: []const RectInput = &.{},
    compare_ref: ?[]const u8 = null,
    compare_actual: ?[]const u8 = null,
    compare_ref_crop: ?RectInput = null,
    compare_actual_crop: ?RectInput = null,
    mode: CompareMode = .both,
    threshold: u32 = DEFAULT_THRESHOLD,
    samples: []const SamplePoint = &.{},
    contrasts: []const ContrastPair = &.{},
    palette: ?PaletteSpec = null,
    has_single_path: bool = false,
    has_multi_paths: bool = false,
};

const DecodedImage = struct {
    w: u32,
    h: u32,
    rgba: []u8,
    from_stb: bool,

    fn deinit(self: DecodedImage) void {
        if (self.from_stb) stb.stbi_image_free(self.rgba.ptr);
    }
};

const PngOutput = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    out_of_memory: bool = false,
};

fn png_write_cb(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const out: *PngOutput = @ptrCast(@alignCast(context.?));
    if (out.out_of_memory or size <= 0) return;
    const ptr: [*]const u8 = @ptrCast(data.?);
    out.bytes.appendSlice(out.arena, ptr[0..@intCast(size)]) catch {
        out.out_of_memory = true;
    };
}

/// Entry point for the Lua `img{...}` builtin.
pub fn call(ev: *Eval, ctx: Context, args: []const Value) LuaFailure![]const Value {
    if (args.len != 1 or args[0].kind != .table) {
        return eval.throw(
            ev,
            "img expects one table argument: img{path=..., ...} or img{compare={ref=..., actual=...}}",
        );
    }
    const saved_images_len = ctx.images.items.len;
    const saved_b64_bytes = ctx.total_base64_bytes.*;
    errdefer {
        ctx.images.shrinkRetainingCapacity(saved_images_len);
        ctx.total_base64_bytes.* = saved_b64_bytes;
    }
    const parsed = try parse_args(ev, args[0].u.t);

    if (parsed.compare_ref != null) {
        const tbl = try run_compare(ev, ctx, parsed);
        return ret_table(ev, tbl);
    }
    if (parsed.crops.len > 0) {
        const tbl = try run_crops(ev, ctx, parsed);
        return ret_table(ev, tbl);
    }
    if (parsed.samples.len > 0 or parsed.contrasts.len > 0 or parsed.palette != null) {
        const tbl = try run_inspect(ev, ctx, parsed);
        return ret_table(ev, tbl);
    }
    const tbl = try run_view(ev, ctx, parsed);
    return ret_table(ev, tbl);
}

// ---------------------------------------------------------------------------
// Closed-world Lua argument parsing
// ---------------------------------------------------------------------------

fn str_slice(ev: *Eval, v: Value) []const u8 {
    return ev.o.bytes.items[@backingInt(v.u.s)..][0..v.n];
}

fn ret_table(ev: *Eval, tbl: TableId) LuaFailure![]const Value {
    return ev.arena.dupe(Value, &.{.{ .kind = .table, .u = .{ .t = tbl } }});
}

fn new_obj_table(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .object);
}

fn new_arr_table(ev: *Eval, narr: usize) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, narr, .array);
}

fn table_list_items(ev: *Eval, tbl: TableId, field: []const u8) LuaFailure![]const Value {
    var items: std.ArrayList(Value) = .empty;
    var i: i64 = 1;
    while (true) : (i += 1) {
        const v = value.raw_get(&ev.o, tbl, .{ .kind = .int, .u = .{ .i = i } });
        if (v.kind == .nil) break;
        try items.append(ev.arena, v);
    }
    // Reject unexpected non-integer keys in list tables.
    var key = value.NIL;
    while (value.table_next(&ev.o, tbl, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .int or next.k.u.i < 1 or next.k.u.i > @as(i64, @intCast(items.items.len))) {
            return eval.throw(ev, try ev.arena.print("{s} must be a sequence list", .{field}));
        }
    }
    return items.items;
}

fn parse_args(ev: *Eval, tbl: TableId) LuaFailure!ParsedArgs {
    var out: ParsedArgs = .{};
    var single_path: ?[]const u8 = null;
    var single_label: ?[]const u8 = null;
    var multi_paths: ?[]const []const u8 = null;
    var multi_labels: ?[]const []const u8 = null;
    var single_crop: ?RectInput = null;
    var multi_crops: ?[]const RectInput = null;
    var saw_mode = false;
    var saw_threshold = false;

    var key = value.NIL;
    while (value.table_next(&ev.o, tbl, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = next.k;
        const v = next.v;
        if (v.kind == .nil) continue;
        if (k.kind == .int) {
            return eval.throw(
                ev,
                try ev.arena.print("img: unexpected positional argument at index {d}", .{k.u.i}),
            );
        }
        if (k.kind != .string) {
            return eval.throw(ev, "img: table keys must be strings");
        }
        const key_name = str_slice(ev, k);
        const field = std.meta.stringToEnum(surface.ImgField, key_name) orelse {
            return eval.throw(ev, try ev.arena.print(
                "img: unknown field '{s}' (allowed: path, paths, label, labels, max_side, " ++
                    "attach, tile, crop, crops, compare, mode, threshold, sample, palette, contrast)",
                .{key_name},
            ));
        };
        switch (field) {
            .path => {
                single_path = try expect_nonempty_str(ev, v, "img.path");
                out.has_single_path = true;
            },
            .paths => {
                multi_paths = try expect_str_list(ev, v, "img.paths", true);
                out.has_multi_paths = true;
            },
            .label => single_label = try expect_str(ev, v, "img.label"),
            .labels => multi_labels = try expect_str_list(ev, v, "img.labels", false),
            .max_side => {
                const n = try expect_int(ev, v, "img.max_side");
                if (n < 1 or n > MAX_SIDE_CAP) {
                    return eval.throw(ev, try ev.arena.print(
                        "img.max_side must be between 1 and {d}",
                        .{MAX_SIDE_CAP},
                    ));
                }
                out.max_side = @intCast(n);
            },
            .attach => {
                if (v.kind != .bool) return eval.throw(ev, "img.attach must be a boolean");
                out.attach = v.u.b;
            },
            .tile => {
                if (v.kind == .bool) {
                    out.tile_max = if (v.u.b) null else 1;
                } else if (v.kind == .int or v.kind == .float) {
                    const n = try expect_int(ev, v, "img.tile");
                    if (n < 1 or n > @as(i64, @intCast(IMAGES_MAX))) {
                        return eval.throw(ev, try ev.arena.print(
                            "img.tile must be a boolean or integer between 1 and {d}",
                            .{IMAGES_MAX},
                        ));
                    }
                    out.tile_max = @intCast(n);
                } else {
                    return eval.throw(ev, try ev.arena.print(
                        "img.tile must be a boolean or integer between 1 and {d}",
                        .{IMAGES_MAX},
                    ));
                }
            },
            .crop => single_crop = try parse_rect_table(ev, v, "img.crop", true),
            .crops => multi_crops = try parse_crops_list(ev, v),
            .compare => try parse_compare_table(ev, v, &out),
            .mode => {
                saw_mode = true;
                const mode_str = try expect_nonempty_str(ev, v, "img.mode");
                out.mode = std.meta.stringToEnum(CompareMode, mode_str) orelse {
                    return eval.throw(ev, try ev.arena.print(
                        "img.mode '{s}' is invalid (allowed: both, side_by_side, diff, metrics)",
                        .{mode_str},
                    ));
                };
            },
            .threshold => {
                saw_threshold = true;
                const n = try expect_int(ev, v, "img.threshold");
                if (n < 0 or n > 255) {
                    return eval.throw(ev, "img.threshold must be between 0 and 255");
                }
                out.threshold = @intCast(n);
            },
            .sample => out.samples = try parse_samples_list(ev, v),
            .palette => out.palette = try parse_palette_table(ev, v),
            .contrast => out.contrasts = try parse_contrast_arg(ev, v),
        }
    }

    if (out.has_single_path and out.has_multi_paths) {
        return eval.throw(ev, "img: pass either 'path' or 'paths', not both");
    }
    if (single_crop != null and multi_crops != null) {
        return eval.throw(ev, "img: pass either 'crop' or 'crops', not both");
    }
    if (out.compare_ref != null) {
        if (out.has_single_path or out.has_multi_paths or
            multi_crops != null or out.samples.len > 0 or out.contrasts.len > 0 or out.palette != null)
        {
            return eval.throw(
                ev,
                "img: 'compare' cannot be combined with path, paths, crops, sample, contrast, or palette",
            );
        }
        if (single_crop) |c| {
            if (out.compare_ref_crop != null or out.compare_actual_crop != null) {
                return eval.throw(
                    ev,
                    "img: pass top-level 'crop' OR compare.{crop,ref_crop,actual_crop}, not both",
                );
            }
            out.compare_ref_crop = c;
            out.compare_actual_crop = c;
        }
        return out;
    }
    if (saw_mode or saw_threshold) {
        return eval.throw(ev, "img: 'mode' and 'threshold' are only valid with 'compare'");
    }

    if (single_path) |p| {
        const arr = try ev.arena.alloc([]const u8, 1);
        arr[0] = p;
        out.paths = arr;
        if (single_label) |lbl| {
            const larr = try ev.arena.alloc([]const u8, 1);
            larr[0] = lbl;
            out.labels = larr;
        } else if (multi_labels != null) {
            return eval.throw(ev, "img: use 'label' with single 'path' (or 'labels' with 'paths')");
        }
    } else if (multi_paths) |ps| {
        if (ps.len == 0) return eval.throw(ev, "img.paths must not be empty");
        out.paths = ps;
        if (single_label != null) {
            return eval.throw(ev, "img: use 'labels' with 'paths' (not 'label')");
        }
        if (multi_labels) |ls| out.labels = ls;
    } else {
        return eval.throw(ev, "img: pass 'path', 'paths', or 'compare'");
    }

    if (single_crop) |c| {
        if (out.paths.len != 1) return eval.throw(ev, "img: 'crop' requires a single 'path'");
        const arr = try ev.arena.alloc(RectInput, 1);
        arr[0] = c;
        if (arr[0].label.len == 0 and out.labels.len > 0) arr[0].label = out.labels[0];
        out.crops = arr;
    } else if (multi_crops) |cs| {
        if (out.paths.len != 1) return eval.throw(ev, "img: 'crops' requires a single 'path'");
        if (cs.len == 0) return eval.throw(ev, "img.crops must not be empty");
        out.crops = cs;
    }

    if (out.samples.len > 0 or out.contrasts.len > 0 or out.palette != null) {
        if (out.paths.len != 1) {
            return eval.throw(ev, "img: 'sample', 'contrast', and 'palette' require a single 'path'");
        }
    }

    return out;
}

fn parse_compare_table(ev: *Eval, v: Value, out: *ParsedArgs) LuaFailure!void {
    if (v.kind != .table) return eval.throw(ev, "img.compare must be a table {ref=..., actual=..., crop?, ref_crop?, actual_crop?}");
    var ref_path: ?[]const u8 = null;
    var actual_path: ?[]const u8 = null;
    var shared_crop: ?RectInput = null;
    var ref_crop: ?RectInput = null;
    var actual_crop: ?RectInput = null;
    var key = value.NIL;
    while (value.table_next(&ev.o, v.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = next.k;
        const ev_val = next.v;
        if (ev_val.kind == .nil) continue;
        if (k.kind != .string) return eval.throw(
            ev,
            "img.compare keys must be strings; expected {ref=..., actual=..., crop?, ref_crop?, actual_crop?} (see help{load=\"img\"})",
        );
        const kname = str_slice(ev, k);
        const f = std.meta.stringToEnum(CompareField, kname) orelse {
            return eval.throw(ev, try ev.arena.print(
                "img.compare: unknown field '{s}' (allowed: ref, actual, crop, ref_crop, actual_crop)",
                .{kname},
            ));
        };
        switch (f) {
            .ref => ref_path = try expect_nonempty_str(ev, ev_val, "img.compare.ref"),
            .actual => actual_path = try expect_nonempty_str(ev, ev_val, "img.compare.actual"),
            .crop => shared_crop = try parse_rect_table(ev, ev_val, "img.compare.crop", false),
            .ref_crop => ref_crop = try parse_rect_table(ev, ev_val, "img.compare.ref_crop", false),
            .actual_crop => actual_crop = try parse_rect_table(ev, ev_val, "img.compare.actual_crop", false),
        }
    }
    out.compare_ref = ref_path orelse return eval.throw(ev, "img.compare requires 'ref'");
    out.compare_actual = actual_path orelse return eval.throw(ev, "img.compare requires 'actual'");
    if (shared_crop != null and (ref_crop != null or actual_crop != null)) {
        return eval.throw(ev, "img.compare: pass either 'crop' or 'ref_crop'/'actual_crop', not both");
    }
    out.compare_ref_crop = ref_crop orelse shared_crop;
    out.compare_actual_crop = actual_crop orelse shared_crop;
}

fn parse_rect_table(
    ev: *Eval,
    v: Value,
    ctx_name: []const u8,
    allow_label: bool,
) LuaFailure!RectInput {
    if (v.kind != .table) {
        return eval.throw(ev, try ev.arena.print("{s} must be a table {{x, y, w, h}}", .{ctx_name}));
    }
    var x: ?f64 = null;
    var y: ?f64 = null;
    var w: ?f64 = null;
    var h: ?f64 = null;
    var label: []const u8 = "";
    var key = value.NIL;
    while (value.table_next(&ev.o, v.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = next.k;
        const ev_val = next.v;
        if (ev_val.kind == .nil) continue;
        if (k.kind != .string) {
            return eval.throw(ev, try ev.arena.print("{s}: keys must be strings", .{ctx_name}));
        }
        const kname = str_slice(ev, k);
        const f = std.meta.stringToEnum(CropField, kname) orelse {
            return eval.throw(ev, try ev.arena.print(
                "{s}: unknown field '{s}' (allowed: x, y, w, h{s})",
                .{ ctx_name, kname, if (allow_label) ", label" else "" },
            ));
        };
        switch (f) {
            .x => x = try expect_num(ev, ev_val, ctx_name),
            .y => y = try expect_num(ev, ev_val, ctx_name),
            .w => w = try expect_num(ev, ev_val, ctx_name),
            .h => h = try expect_num(ev, ev_val, ctx_name),
            .label => {
                if (!allow_label) {
                    return eval.throw(ev, try ev.arena.print("{s}: unknown field 'label'", .{ctx_name}));
                }
                label = try expect_str(ev, ev_val, ctx_name);
            },
        }
    }
    const xv = x orelse return eval.throw(ev, try ev.arena.print("{s} requires 'x'", .{ctx_name}));
    const yv = y orelse return eval.throw(ev, try ev.arena.print("{s} requires 'y'", .{ctx_name}));
    const wv = w orelse return eval.throw(ev, try ev.arena.print("{s} requires 'w'", .{ctx_name}));
    const hv = h orelse return eval.throw(ev, try ev.arena.print("{s} requires 'h'", .{ctx_name}));
    if (xv < 0 or yv < 0 or wv <= 0 or hv <= 0) {
        return eval.throw(ev, try ev.arena.print("{s}: x, y must be >= 0 and w, h must be > 0", .{ctx_name}));
    }
    return .{ .x = xv, .y = yv, .w = wv, .h = hv, .label = label };
}

fn parse_crops_list(ev: *Eval, v: Value) LuaFailure![]const RectInput {
    if (v.kind != .table) return eval.throw(ev, "img.crops must be a list of crop tables");
    const items = try table_list_items(ev, v.u.t, "img.crops");
    if (items.len == 0) return &.{};
    if (items.len > IMAGES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img.crops: at most {d} crops allowed per call (got {d})",
            .{ IMAGES_MAX, items.len },
        ));
    }
    const list = try ev.arena.alloc(RectInput, items.len);
    for (items, 0..) |item, i| {
        list[i] = try parse_rect_table(ev, item, "img.crops[]", true);
    }
    return list;
}

fn parse_point_table(ev: *Eval, item: Value, ctx_name: []const u8) LuaFailure!SamplePoint {
    if (item.kind != .table) {
        return eval.throw(ev, try ev.arena.print(
            "{s} must be a table {{x=N, y=N}} or {{x, y}}",
            .{ctx_name},
        ));
    }
    var x: ?i64 = null;
    var y: ?i64 = null;
    var saw_named = false;
    var saw_pos = false;
    var key = value.NIL;
    while (value.table_next(&ev.o, item.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = next.k;
        const ev_val = next.v;
        if (ev_val.kind == .nil) continue;
        if (k.kind == .string) {
            saw_named = true;
            const kname = str_slice(ev, k);
            const f = std.meta.stringToEnum(SampleField, kname) orelse {
                return eval.throw(ev, try ev.arena.print(
                    "{s}: unknown field '{s}' (allowed: x, y)",
                    .{ ctx_name, kname },
                ));
            };
            switch (f) {
                .x => x = try expect_int(ev, ev_val, try ev.arena.print("{s}.x", .{ctx_name})),
                .y => y = try expect_int(ev, ev_val, try ev.arena.print("{s}.y", .{ctx_name})),
            }
        } else if (k.kind == .int) {
            saw_pos = true;
            if (k.u.i == 1) {
                x = try expect_int(ev, ev_val, try ev.arena.print("{s}[1]", .{ctx_name}));
            } else if (k.u.i == 2) {
                y = try expect_int(ev, ev_val, try ev.arena.print("{s}[2]", .{ctx_name}));
            } else {
                return eval.throw(ev, try ev.arena.print(
                    "{s}: tuple point expects exactly 2 integers {{x, y}}",
                    .{ctx_name},
                ));
            }
        } else {
            return eval.throw(ev, try ev.arena.print(
                "{s} keys must be 'x'/'y' or positional {{x, y}}",
                .{ctx_name},
            ));
        }
    }
    if (saw_named and saw_pos) {
        return eval.throw(ev, try ev.arena.print(
            "{s}: do not mix named {{x=..., y=...}} and positional {{x, y}} keys",
            .{ctx_name},
        ));
    }
    return .{
        .x = x orelse return eval.throw(ev, try ev.arena.print("{s} requires 'x'", .{ctx_name})),
        .y = y orelse return eval.throw(ev, try ev.arena.print("{s} requires 'y'", .{ctx_name})),
    };
}

fn parse_samples_list(ev: *Eval, v: Value) LuaFailure![]const SamplePoint {
    if (v.kind != .table) return eval.throw(ev, "img.sample must be a list of {x=N, y=N} (or {x, y}) points");
    const items = try table_list_items(ev, v.u.t, "img.sample");
    if (items.len == 0) return eval.throw(ev, "img.sample must not be empty");
    if (items.len > SAMPLES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img.sample: at most {d} sample points allowed per call",
            .{SAMPLES_MAX},
        ));
    }
    const list = try ev.arena.alloc(SamplePoint, items.len);
    for (items, 0..) |item, i| {
        list[i] = try parse_point_table(ev, item, "img.sample[]");
    }
    return list;
}

fn parse_contrast_pair(ev: *Eval, item: Value, ctx_name: []const u8) LuaFailure!ContrastPair {
    if (item.kind != .table) {
        return eval.throw(ev, try ev.arena.print(
            "{s} must be a table {{fg={{x=N, y=N}}, bg={{x=N, y=N}}, label?}}",
            .{ctx_name},
        ));
    }
    var fg: ?SamplePoint = null;
    var bg: ?SamplePoint = null;
    var label: []const u8 = "";
    var key = value.NIL;
    while (value.table_next(&ev.o, item.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = next.k;
        const ev_val = next.v;
        if (ev_val.kind == .nil) continue;
        if (k.kind != .string) {
            return eval.throw(ev, try ev.arena.print(
                "{s} keys must be strings; expected {{fg={{x,y}}, bg={{x,y}}, label?}} (see help{{load=\"img\"}})",
                .{ctx_name},
            ));
        }
        const kname = str_slice(ev, k);
        const f = std.meta.stringToEnum(ContrastField, kname) orelse {
            return eval.throw(ev, try ev.arena.print(
                "{s}: unknown field '{s}' (allowed: fg, bg, label)",
                .{ ctx_name, kname },
            ));
        };
        switch (f) {
            .fg => fg = try parse_point_table(ev, ev_val, try ev.arena.print("{s}.fg", .{ctx_name})),
            .bg => bg = try parse_point_table(ev, ev_val, try ev.arena.print("{s}.bg", .{ctx_name})),
            .label => label = try expect_str(ev, ev_val, try ev.arena.print("{s}.label", .{ctx_name})),
        }
    }
    return .{
        .fg = fg orelse return eval.throw(ev, try ev.arena.print("{s} requires 'fg'", .{ctx_name})),
        .bg = bg orelse return eval.throw(ev, try ev.arena.print("{s} requires 'bg'", .{ctx_name})),
        .label = label,
    };
}

fn parse_contrast_arg(ev: *Eval, v: Value) LuaFailure![]const ContrastPair {
    if (v.kind != .table) {
        return eval.throw(ev, "img.contrast must be {fg={x=N,y=N}, bg={x=N,y=N}} or a list of such tables");
    }
    var has_string_key = false;
    var has_int_key = false;
    var key = value.NIL;
    while (value.table_next(&ev.o, v.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.v.kind == .nil) continue;
        if (next.k.kind == .string) has_string_key = true else if (next.k.kind == .int) has_int_key = true;
    }
    if (has_string_key and has_int_key) {
        return eval.throw(ev, "img.contrast: pass either a single {fg=..., bg=...} table or a list, not mixed");
    }
    if (has_string_key) {
        const list = try ev.arena.alloc(ContrastPair, 1);
        list[0] = try parse_contrast_pair(ev, v, "img.contrast");
        return list;
    }
    const items = try table_list_items(ev, v.u.t, "img.contrast");
    if (items.len == 0) return eval.throw(ev, "img.contrast must not be empty");
    if (items.len > CONTRASTS_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img.contrast: at most {d} contrast pairs allowed per call",
            .{CONTRASTS_MAX},
        ));
    }
    const list = try ev.arena.alloc(ContrastPair, items.len);
    for (items, 0..) |item, i| {
        list[i] = try parse_contrast_pair(ev, item, "img.contrast[]");
    }
    return list;
}

fn parse_palette_table(ev: *Eval, v: Value) LuaFailure!PaletteSpec {
    if (v.kind == .bool) {
        if (!v.u.b) {
            return eval.throw(
                ev,
                "img.palette must be true, a positive integer N, or a table {x?, y?, w?, h?, top?}",
            );
        }
        return .{};
    }
    if (v.kind == .int or v.kind == .float) {
        const n = try expect_int(ev, v, "img.palette");
        if (n < 1 or n > PALETTE_TOP_MAX) {
            return eval.throw(ev, try ev.arena.print(
                "img.palette top count must be between 1 and {d}",
                .{PALETTE_TOP_MAX},
            ));
        }
        return .{ .rect = null, .top = @intCast(n) };
    }
    if (v.kind != .table) {
        return eval.throw(
            ev,
            "img.palette must be true, a positive integer N, or a table {x?, y?, w?, h?, top?}",
        );
    }
    var x: ?f64 = null;
    var y: ?f64 = null;
    var w: ?f64 = null;
    var h: ?f64 = null;
    var top: u32 = DEFAULT_PALETTE_TOP;
    var key = value.NIL;
    while (value.table_next(&ev.o, v.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = next.k;
        const ev_val = next.v;
        if (ev_val.kind == .nil) continue;
        if (k.kind != .string) return eval.throw(ev, "img.palette keys must be strings");
        const kname = str_slice(ev, k);
        const f = std.meta.stringToEnum(PaletteField, kname) orelse {
            return eval.throw(ev, try ev.arena.print(
                "img.palette: unknown field '{s}' (allowed: x, y, w, h, top)",
                .{kname},
            ));
        };
        switch (f) {
            .x => x = try expect_num(ev, ev_val, "img.palette.x"),
            .y => y = try expect_num(ev, ev_val, "img.palette.y"),
            .w => w = try expect_num(ev, ev_val, "img.palette.w"),
            .h => h = try expect_num(ev, ev_val, "img.palette.h"),
            .top => {
                const n = try expect_int(ev, ev_val, "img.palette.top");
                if (n < 1 or n > PALETTE_TOP_MAX) {
                    return eval.throw(ev, try ev.arena.print(
                        "img.palette.top must be between 1 and {d}",
                        .{PALETTE_TOP_MAX},
                    ));
                }
                top = @intCast(n);
            },
        }
    }
    const any_rect = x != null or y != null or w != null or h != null;
    if (!any_rect) return .{ .rect = null, .top = top };
    if (x == null or y == null or w == null or h == null) {
        return eval.throw(ev, "img.palette: specify all of x, y, w, h or omit all for full image");
    }
    if (x.? < 0 or y.? < 0 or w.? <= 0 or h.? <= 0) {
        return eval.throw(ev, "img.palette: x, y must be >= 0 and w, h must be > 0");
    }
    return .{
        .rect = .{ .x = x.?, .y = y.?, .w = w.?, .h = h.? },
        .top = top,
    };
}

fn expect_str(ev: *Eval, v: Value, field: []const u8) LuaFailure![]const u8 {
    if (v.kind != .string) {
        return eval.throw(ev, try ev.arena.print("{s} must be a string", .{field}));
    }
    return str_slice(ev, v);
}

fn expect_nonempty_str(ev: *Eval, v: Value, field: []const u8) LuaFailure![]const u8 {
    const s = try expect_str(ev, v, field);
    if (s.len == 0) {
        return eval.throw(ev, try ev.arena.print("{s} must not be empty", .{field}));
    }
    return s;
}

fn expect_str_list(
    ev: *Eval,
    v: Value,
    field: []const u8,
    nonempty_items: bool,
) LuaFailure![]const []const u8 {
    if (v.kind != .table) {
        return eval.throw(ev, try ev.arena.print("{s} must be a list of strings", .{field}));
    }
    const items = try table_list_items(ev, v.u.t, field);
    const out = try ev.arena.alloc([]const u8, items.len);
    for (items, 0..) |item, i| {
        const s = try expect_str(ev, item, field);
        if (nonempty_items and s.len == 0) {
            return eval.throw(ev, try ev.arena.print("{s}[{d}] must not be empty", .{ field, i + 1 }));
        }
        out[i] = s;
    }
    return out;
}

fn expect_int(ev: *Eval, v: Value, field: []const u8) LuaFailure!i64 {
    return switch (v.kind) {
        .int => v.u.i,
        .float => blk: {
            const f = v.u.f;
            if (!std.math.isFinite(f) or @floor(f) != f) {
                return eval.throw(ev, try ev.arena.print("{s} must be an integer", .{field}));
            }
            if (f < @as(f64, @floatFromInt(std.math.minInt(i64))) or
                f >= @as(f64, @floatFromInt(std.math.maxInt(i64))))
            {
                return eval.throw(ev, try ev.arena.print("{s} integer out of range", .{field}));
            }
            break :blk @intFromFloat(f);
        },
        else => eval.throw(ev, try ev.arena.print("{s} must be an integer", .{field})),
    };
}

fn expect_num(ev: *Eval, v: Value, field: []const u8) LuaFailure!f64 {
    return switch (v.kind) {
        .int => @floatFromInt(v.u.i),
        .float => blk: {
            if (!std.math.isFinite(v.u.f)) {
                return eval.throw(ev, try ev.arena.print("{s} must be a finite number", .{field}));
            }
            break :blk v.u.f;
        },
        else => eval.throw(ev, try ev.arena.print("{s} must be a number", .{field})),
    };
}

// ---------------------------------------------------------------------------
// Policy-gated file read, MIME sniffing, decoding & encoding
// ---------------------------------------------------------------------------

const LoadedFile = struct {
    display_path: []const u8,
    bytes: []const u8,
    format: ImageFormat,
    width: u32,
    height: u32,
};

fn read_guarded_image(ev: *Eval, ctx: Context, raw_path: []const u8) LuaFailure!LoadedFile {
    const lexical = try platform_paths.tool_path(ev.arena, ctx.root, ctx.home_env, raw_path);
    const gate_args = try ev.arena.print("{{\"path\":{f}}}", .{std.json.fmt(lexical, .{})});
    const checked = try codemode.gate_check_path(ev, "read", gate_args);
    if (checked.refused) |why| return eval.throw(ev, why);
    try codemode.access_guard(ev, .read, lexical);
    const open_path = if (checked.resolved_path.len > 0) checked.resolved_path else lexical;
    if (checked.resolved_path.len > 0 and !std.mem.eql(u8, checked.resolved_path, lexical)) {
        try codemode.access_guard(ev, .read, checked.resolved_path);
    }

    const data = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        open_path,
        ev.arena,
        .limited(READ_FILE_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return eval.throw(ev, try ev.arena.print(
            "img: '{s}' exceeds maximum file size ({d} bytes)",
            .{ raw_path, READ_FILE_MAX },
        )),
        else => return eval.throw(ev, try ev.arena.print(
            "img: cannot read '{s}': {s}",
            .{ raw_path, @errorName(err) },
        )),
    };
    if (data.len == 0) {
        return eval.throw(ev, try ev.arena.print("img: '{s}' is empty", .{raw_path}));
    }
    const fmt = sniff_format(data) orelse {
        return eval.throw(ev, try ev.arena.print(
            "img: unsupported or unrecognized image format for '{s}' (supported: PNG, JPEG, GIF, WebP)",
            .{raw_path},
        ));
    };
    const dims = probe_dimensions(data, fmt);
    return .{
        .display_path = raw_path,
        .bytes = data,
        .format = fmt,
        .width = dims.w,
        .height = dims.h,
    };
}

pub fn sniff_format(data: []const u8) ?ImageFormat {
    if (std.mem.startsWith(u8, data, PNG_SIG)) return .png;
    if (std.mem.startsWith(u8, data, JPEG_SIG)) return .jpeg;
    if (std.mem.startsWith(u8, data, GIF87_SIG) or std.mem.startsWith(u8, data, GIF89_SIG)) {
        return .gif;
    }
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        return .webp;
    }
    return null;
}

const Dims = struct { w: u32, h: u32 };

fn probe_dimensions(data: []const u8, fmt: ImageFormat) Dims {
    if (fmt == .webp) return probe_webp_dimensions(data);
    if (data.len > std.math.maxInt(c_int)) return .{ .w = 0, .h = 0 };
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    if (stb.stbi_info_from_memory(data.ptr, @intCast(data.len), &w, &h, &comp) == 0) {
        return .{ .w = 0, .h = 0 };
    }
    if (w <= 0 or h <= 0) return .{ .w = 0, .h = 0 };
    return .{ .w = @intCast(w), .h = @intCast(h) };
}

fn probe_webp_dimensions(data: []const u8) Dims {
    if (data.len < 30) return .{ .w = 0, .h = 0 };
    const chunk = data[12..16];
    if (std.mem.eql(u8, chunk, "VP8X")) {
        const w = 1 + (@as(u32, data[24]) | (@as(u32, data[25]) << 8) | (@as(u32, data[26]) << 16));
        const h = 1 + (@as(u32, data[27]) | (@as(u32, data[28]) << 8) | (@as(u32, data[29]) << 16));
        return .{ .w = w, .h = h };
    }
    if (std.mem.eql(u8, chunk, "VP8L") and data.len >= 25 and data[20] == 0x2f) {
        const bits: u32 = @as(u32, data[21]) |
            (@as(u32, data[22]) << 8) |
            (@as(u32, data[23]) << 16) |
            (@as(u32, data[24]) << 24);
        const w = (bits & 0x3FFF) + 1;
        const h = ((bits >> 14) & 0x3FFF) + 1;
        return .{ .w = w, .h = h };
    }
    if (std.mem.eql(u8, chunk, "VP8 ") and data.len >= 30 and
        data[23] == 0x9d and data[24] == 0x01 and data[25] == 0x2a)
    {
        const raw_w: u16 = @as(u16, data[26]) | (@as(u16, data[27]) << 8);
        const raw_h: u16 = @as(u16, data[28]) | (@as(u16, data[29]) << 8);
        return .{ .w = raw_w & 0x3FFF, .h = raw_h & 0x3FFF };
    }
    return .{ .w = 0, .h = 0 };
}

fn decode_rgba(ev: *Eval, file: LoadedFile) LuaFailure!DecodedImage {
    if (!file.format.supports_pixels()) {
        return eval.throw(ev, try ev.arena.print(
            "img: pixel operations (crop/compare/sample/palette) do not support {s} ('{s}'); convert to PNG, JPEG, or GIF",
            .{ file.format.mime(), file.display_path },
        ));
    }
    if (file.bytes.len > std.math.maxInt(c_int)) {
        return eval.throw(ev, "img: image too large to decode");
    }
    const len: c_int = @intCast(file.bytes.len);
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    if (stb.stbi_info_from_memory(file.bytes.ptr, len, &w, &h, &comp) == 0 or w <= 0 or h <= 0) {
        return eval.throw(ev, try ev.arena.print(
            "img: failed to read header of '{s}'",
            .{file.display_path},
        ));
    }
    const decoded_bytes: u64 = @as(u64, @intCast(w)) * @as(u64, @intCast(h)) * RGBA_BYTES;
    if (decoded_bytes > image_shrink.DECODE_BYTES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: '{s}' ({d}x{d}) exceeds 64 MiB decoded pixel budget",
            .{ file.display_path, w, h },
        ));
    }
    const pixels = stb.stbi_load_from_memory(file.bytes.ptr, len, &w, &h, &comp, RGBA_BYTES);
    if (pixels == null) {
        return eval.throw(ev, try ev.arena.print(
            "img: failed to decode '{s}'",
            .{file.display_path},
        ));
    }
    const total: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * @as(usize, RGBA_BYTES);
    return .{
        .w = @intCast(w),
        .h = @intCast(h),
        .rgba = pixels[0..total],
        .from_stb = true,
    };
}

const EncodedBlock = struct {
    bytes: []const u8,
    mime: []const u8,
    w: u32,
    h: u32,
    label: []const u8,
    tile_rect: ?PixelRect = null,
};

const FittedImage = struct {
    bytes: []const u8,
    mime: []const u8,
    w: u32,
    h: u32,
};

const DOWNSCALE_STEPS_MAX: usize = 8;

fn resize_rgba(
    arena: Allocator,
    rgba: []const u8,
    w: u32,
    h: u32,
    max_side: u32,
) Allocator.Error!?struct { rgba: []const u8, w: u32, h: u32 } {
    std.debug.assert(w > 0);
    std.debug.assert(h > 0);
    std.debug.assert(max_side > 0);
    if (@max(w, h) <= max_side) {
        return .{ .rgba = rgba, .w = w, .h = h };
    }
    const factor = @as(f64, @floatFromInt(max_side)) / @as(f64, @floatFromInt(@max(w, h)));
    const out_w = @max(@as(u32, @intFromFloat(@as(f64, @floatFromInt(w)) * factor + 0.5)), 1);
    const out_h = @max(@as(u32, @intFromFloat(@as(f64, @floatFromInt(h)) * factor + 0.5)), 1);
    const scaled_buf = try arena.alloc(u8, @as(usize, out_w) * @as(usize, out_h) * 4);
    const resized = stb.stbir_resize_uint8_srgb(
        rgba.ptr,
        @intCast(w),
        @intCast(h),
        0,
        scaled_buf.ptr,
        @intCast(out_w),
        @intCast(out_h),
        0,
        stb.STBIR_RGBA,
    );
    if (resized == null) return null;
    return .{ .rgba = scaled_buf, .w = out_w, .h = out_h };
}

fn encode_png(arena: Allocator, rgba: []const u8, w: u32, h: u32) Allocator.Error!?[]u8 {
    var png_out: PngOutput = .{ .arena = arena };
    const stride: isize = @as(isize, @intCast(w)) * 4;
    const ok = stb.stbi_write_png_to_func(
        png_write_cb,
        &png_out,
        @intCast(w),
        @intCast(h),
        RGBA_BYTES,
        rgba.ptr,
        stride,
    );
    if (png_out.out_of_memory) return error.OutOfMemory;
    if (ok == 0 or png_out.bytes.items.len == 0) return null;
    return png_out.bytes.items;
}

fn encode_jpeg(
    arena: Allocator,
    rgba: []const u8,
    w: u32,
    h: u32,
    quality: c_int,
) Allocator.Error!?[]u8 {
    std.debug.assert(quality >= 1 and quality <= 100);
    var jpg_out: PngOutput = .{ .arena = arena };
    const ok = stb.stbi_write_jpg_to_func(
        png_write_cb,
        &jpg_out,
        @intCast(w),
        @intCast(h),
        RGBA_BYTES,
        rgba.ptr,
        quality,
    );
    if (jpg_out.out_of_memory) return error.OutOfMemory;
    if (ok == 0 or jpg_out.bytes.items.len == 0) return null;
    return jpg_out.bytes.items;
}

fn encode_png_scaled(
    arena: Allocator,
    rgba: []const u8,
    w: u32,
    h: u32,
    max_side: u32,
) Allocator.Error!?struct { png: []u8, w: u32, h: u32 } {
    const scaled = (try resize_rgba(arena, rgba, w, h, max_side)) orelse return null;
    const png = (try encode_png(arena, scaled.rgba, scaled.w, scaled.h)) orelse return null;
    return .{ .png = png, .w = scaled.w, .h = scaled.h };
}

fn extract_subrect_rgba(
    arena: Allocator,
    rgba: []const u8,
    src_w: u32,
    rect: PixelRect,
) Allocator.Error![]u8 {
    std.debug.assert(rect.w > 0 and rect.h > 0);
    const out = try arena.alloc(u8, @as(usize, rect.w) * @as(usize, rect.h) * 4);
    const src_stride = @as(usize, src_w) * 4;
    const dst_stride = @as(usize, rect.w) * 4;
    var row: u32 = 0;
    while (row < rect.h) : (row += 1) {
        const src_off = (@as(usize, rect.y + row) * src_stride) + (@as(usize, rect.x) * 4);
        const dst_off = @as(usize, row) * dst_stride;
        @memcpy(out[dst_off .. dst_off + dst_stride], rgba[src_off .. src_off + dst_stride]);
    }
    return out;
}

fn slots_for_item(used_slots: usize, remaining_items: usize) usize {
    if (used_slots >= IMAGES_MAX or remaining_items == 0) return 1;
    const avail = IMAGES_MAX - used_slots;
    return @max(avail / remaining_items, 1);
}
fn tile_budget_for_item(used_slots: usize, remaining_items: usize, tile_max: ?u32) usize {
    const avail = slots_for_item(used_slots, remaining_items);
    if (tile_max) |cap| return @min(avail, @as(usize, cap));
    return avail;
}

fn choose_tile_grid(w: u32, h: u32, max_tiles: usize) struct { cols: u32, rows: u32 } {
    if (max_tiles >= 6) {
        return if (w >= h) .{ .cols = 3, .rows = 2 } else .{ .cols = 2, .rows = 3 };
    }
    if (max_tiles >= 4) {
        return .{ .cols = 2, .rows = 2 };
    }
    if (max_tiles >= 2) {
        return if (w >= h) .{ .cols = 2, .rows = 1 } else .{ .cols = 1, .rows = 2 };
    }
    return .{ .cols = 1, .rows = 1 };
}

fn fit_single_block(
    arena: Allocator,
    rgba: []const u8,
    w: u32,
    h: u32,
    max_bytes: u32,
) Allocator.Error!?FittedImage {
    std.debug.assert(max_bytes > 0);
    if (try encode_png(arena, rgba, w, h)) |png| {
        if (png.len <= max_bytes) {
            return .{ .bytes = png, .mime = "image/png", .w = w, .h = h };
        }
    }
    const base_qualities = [_]c_int{ 82, 72, 60 };
    for (base_qualities) |q| {
        if (try encode_jpeg(arena, rgba, w, h, q)) |jpg| {
            if (jpg.len <= max_bytes) {
                return .{ .bytes = jpg, .mime = "image/jpeg", .w = w, .h = h };
            }
        }
    }
    var cur_max: u32 = @max(w, h);
    var step: usize = 0;
    while (step < DOWNSCALE_STEPS_MAX and cur_max > 16) : (step += 1) {
        cur_max = @max((cur_max * 78) / 100, 16);
        const scaled = (try resize_rgba(arena, rgba, w, h, cur_max)) orelse return null;
        if (@as(u64, scaled.w) * @as(u64, scaled.h) <= 250_000) {
            if (try encode_png(arena, scaled.rgba, scaled.w, scaled.h)) |png| {
                if (png.len <= max_bytes) {
                    return .{
                        .bytes = png,
                        .mime = "image/png",
                        .w = scaled.w,
                        .h = scaled.h,
                    };
                }
            }
        }
        const step_qualities = [_]c_int{ 72, 55, 40 };
        for (step_qualities) |q| {
            if (try encode_jpeg(arena, scaled.rgba, scaled.w, scaled.h, q)) |jpg| {
                if (jpg.len <= max_bytes) {
                    return .{
                        .bytes = jpg,
                        .mime = "image/jpeg",
                        .w = scaled.w,
                        .h = scaled.h,
                    };
                }
            }
        }
    }
    return null;
}

fn prepare_rgba_blocks(
    ev: *Eval,
    rgba: []const u8,
    w: u32,
    h: u32,
    max_side: u32,
    base_label: []const u8,
    max_image_bytes: u32,
    max_tiles: usize,
) LuaFailure![]EncodedBlock {
    if (max_image_bytes == 0) {
        const encoded = (try encode_png_scaled(ev.arena, rgba, w, h, max_side)) orelse {
            return eval.throw(ev, "img: failed to encode PNG");
        };
        const out = try ev.arena.alloc(EncodedBlock, 1);
        out[0] = .{
            .bytes = encoded.png,
            .mime = "image/png",
            .w = encoded.w,
            .h = encoded.h,
            .label = base_label,
        };
        return out;
    }

    const scaled = (try resize_rgba(ev.arena, rgba, w, h, max_side)) orelse {
        return eval.throw(ev, "img: failed to resize image");
    };
    if (try encode_png(ev.arena, scaled.rgba, scaled.w, scaled.h)) |png| {
        if (png.len <= max_image_bytes) {
            const out = try ev.arena.alloc(EncodedBlock, 1);
            out[0] = .{
                .bytes = png,
                .mime = "image/png",
                .w = scaled.w,
                .h = scaled.h,
                .label = base_label,
            };
            return out;
        }
    }
    for ([_]c_int{ 82, 72 }) |q| {
        if (try encode_jpeg(ev.arena, scaled.rgba, scaled.w, scaled.h, q)) |jpg| {
            if (jpg.len <= max_image_bytes) {
                const out = try ev.arena.alloc(EncodedBlock, 1);
                out[0] = .{
                    .bytes = jpg,
                    .mime = "image/jpeg",
                    .w = scaled.w,
                    .h = scaled.h,
                    .label = base_label,
                };
                return out;
            }
        }
    }

    if (max_tiles >= 2 and scaled.w >= 64 and scaled.h >= 64) {
        const grid = choose_tile_grid(scaled.w, scaled.h, max_tiles);
        const total_tiles: usize = @as(usize, grid.cols) * @as(usize, grid.rows);
        const out = try ev.arena.alloc(EncodedBlock, total_tiles);
        var tile_idx: usize = 0;
        var r: u32 = 0;
        while (r < grid.rows) : (r += 1) {
            const y0 = (r * scaled.h) / grid.rows;
            const y1 = ((r + 1) * scaled.h) / grid.rows;
            var c: u32 = 0;
            while (c < grid.cols) : (c += 1) {
                const x0 = (c * scaled.w) / grid.cols;
                const x1 = ((c + 1) * scaled.w) / grid.cols;
                const trect: PixelRect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
                const tile_rgba = try extract_subrect_rgba(ev.arena, scaled.rgba, scaled.w, trect);
                const fitted = (try fit_single_block(
                    ev.arena,
                    tile_rgba,
                    trect.w,
                    trect.h,
                    max_image_bytes,
                )) orelse {
                    return eval.throw(ev, try ev.arena.print(
                        "img: failed to fit tile into {d}-byte backend block limit",
                        .{max_image_bytes},
                    ));
                };
                const tile_lbl = try ev.arena.print(
                    "{s} [tile {d},{d}/{d}x{d}]",
                    .{ base_label, r + 1, c + 1, grid.rows, grid.cols },
                );
                out[tile_idx] = .{
                    .bytes = fitted.bytes,
                    .mime = fitted.mime,
                    .w = fitted.w,
                    .h = fitted.h,
                    .label = tile_lbl,
                    .tile_rect = trect,
                };
                tile_idx += 1;
            }
        }
        return out;
    }

    const fitted = (try fit_single_block(
        ev.arena,
        scaled.rgba,
        scaled.w,
        scaled.h,
        max_image_bytes,
    )) orelse {
        return eval.throw(ev, try ev.arena.print(
            "img: failed to fit image into {d}-byte backend block limit",
            .{max_image_bytes},
        ));
    };
    const out = try ev.arena.alloc(EncodedBlock, 1);
    out[0] = .{
        .bytes = fitted.bytes,
        .mime = fitted.mime,
        .w = fitted.w,
        .h = fitted.h,
        .label = base_label,
    };
    return out;
}

fn prepare_view_bytes(
    ev: *Eval,
    file: LoadedFile,
    max_side: u32,
) LuaFailure!struct { bytes: []const u8, mime: []const u8, w: u32, h: u32 } {
    var out_bytes = file.bytes;
    var out_mime = file.format.mime();
    var out_w = file.width;
    var out_h = file.height;

    if (file.format == .png and @max(file.width, file.height) > max_side) {
        const decoded = try decode_rgba(ev, file);
        defer decoded.deinit();
        if (try encode_png_scaled(ev.arena, decoded.rgba, decoded.w, decoded.h, max_side)) |scaled| {
            if (scaled.png.len < file.bytes.len or file.bytes.len > READ_IMAGE_MAX) {
                out_bytes = scaled.png;
                out_mime = "image/png";
                out_w = scaled.w;
                out_h = scaled.h;
            }
        }
    } else if (file.format.supports_pixels() and file.bytes.len > READ_IMAGE_MAX) {
        const decoded = try decode_rgba(ev, file);
        defer decoded.deinit();
        if (try encode_png_scaled(ev.arena, decoded.rgba, decoded.w, decoded.h, max_side)) |scaled| {
            out_bytes = scaled.png;
            out_mime = "image/png";
            out_w = scaled.w;
            out_h = scaled.h;
        }
    }
    if (out_bytes.len > READ_IMAGE_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: '{s}' ({d} bytes) still exceeds per-image limit ({d} bytes); try a smaller max_side or crop",
            .{ file.display_path, out_bytes.len, READ_IMAGE_MAX },
        ));
    }
    return .{ .bytes = out_bytes, .mime = out_mime, .w = out_w, .h = out_h };
}

fn prepare_view_blocks(
    ev: *Eval,
    file: LoadedFile,
    max_side: u32,
    base_label: []const u8,
    max_image_bytes: u32,
    max_tiles: usize,
) LuaFailure![]EncodedBlock {
    if (max_image_bytes == 0) {
        const prep = try prepare_view_bytes(ev, file, max_side);
        const out = try ev.arena.alloc(EncodedBlock, 1);
        out[0] = .{
            .bytes = prep.bytes,
            .mime = prep.mime,
            .w = prep.w,
            .h = prep.h,
            .label = base_label,
        };
        return out;
    }
    if (file.bytes.len <= max_image_bytes and @max(file.width, file.height) <= max_side) {
        const out = try ev.arena.alloc(EncodedBlock, 1);
        out[0] = .{
            .bytes = file.bytes,
            .mime = file.format.mime(),
            .w = file.width,
            .h = file.height,
            .label = base_label,
        };
        return out;
    }
    if (!file.format.supports_pixels()) {
        return eval.throw(ev, try ev.arena.print(
            "img: '{s}' ({s}, {d} bytes) exceeds {d}-byte backend block limit; convert to PNG or JPEG",
            .{ file.display_path, file.format.mime(), file.bytes.len, max_image_bytes },
        ));
    }
    const decoded = try decode_rgba(ev, file);
    defer decoded.deinit();
    return prepare_rgba_blocks(
        ev,
        decoded.rgba,
        decoded.w,
        decoded.h,
        max_side,
        base_label,
        max_image_bytes,
        max_tiles,
    );
}

fn attach_image(
    ev: *Eval,
    ctx: Context,
    raw_bytes: []const u8,
    mime: []const u8,
    label: []const u8,
) LuaFailure!usize {
    const effective_max: usize = if (ctx.max_image_bytes > 0)
        @min(@as(usize, READ_IMAGE_MAX), @as(usize, ctx.max_image_bytes))
    else
        READ_IMAGE_MAX;
    if (raw_bytes.len > effective_max) {
        return eval.throw(ev, try ev.arena.print(
            "img: encoded image ({d} bytes) exceeds per-image limit ({d} bytes)",
            .{ raw_bytes.len, effective_max },
        ));
    }
    if (ctx.images.items.len >= IMAGES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: attachment limit exceeded (max {d} images per codemode call)",
            .{IMAGES_MAX},
        ));
    }
    const encoder = std.base64.standard.Encoder;
    const b64_len = encoder.calcSize(raw_bytes.len);
    if (ctx.total_base64_bytes.* + b64_len > TOTAL_BASE64_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: total attached base64 payload exceeds 12 MiB cap ({d} bytes)",
            .{TOTAL_BASE64_MAX},
        ));
    }
    const encoded = try ctx.result_arena.alloc(u8, b64_len);
    _ = encoder.encode(encoded, raw_bytes);
    const mime_copy = try ctx.result_arena.dupe(u8, mime);
    const label_copy = if (label.len > 0) try ctx.result_arena.dupe(u8, label) else "";
    try ctx.images.append(ctx.result_arena, .{
        .media_type = mime_copy,
        .data = encoded,
        .label = label_copy,
    });
    ctx.total_base64_bytes.* += b64_len;
    return ctx.images.items.len;
}

// ---------------------------------------------------------------------------
// Operation 1: View 1 or more images
// ---------------------------------------------------------------------------

fn run_view(ev: *Eval, ctx: Context, parsed: ParsedArgs) LuaFailure!TableId {
    const want_attach = parsed.attach orelse true;
    const can_attach = want_attach and ctx.takes_images;
    if (can_attach and ctx.images.items.len + parsed.paths.len > IMAGES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: attaching {d} image(s) would exceed limit of {d} images per codemode call; pass tile=false or attach=false when batching (see help{{load=\"img\"}})",
            .{ parsed.paths.len, IMAGES_MAX },
        ));
    }

    const items_tbl = try new_arr_table(ev, parsed.paths.len);
    var summary: std.ArrayList(u8) = .empty;
    var attached_count: usize = 0;
    var item_out_idx: usize = 0;
    var single_w: u32 = 0;
    var single_h: u32 = 0;

    for (parsed.paths, 0..) |raw_path, idx| {
        const file = try read_guarded_image(ev, ctx, raw_path);
        if (idx == 0) {
            single_w = file.width;
            single_h = file.height;
        }
        const explicit_label = if (idx < parsed.labels.len) parsed.labels[idx] else "";
        const display_label = if (explicit_label.len > 0) explicit_label else raw_path;

        if (can_attach) {
            const tile_budget = tile_budget_for_item(
                ctx.images.items.len,
                parsed.paths.len - idx,
                parsed.tile_max,
            );
            const blocks = try prepare_view_blocks(
                ev,
                file,
                parsed.max_side,
                display_label,
                ctx.max_image_bytes,
                tile_budget,
            );
            for (blocks) |blk| {
                const slot_idx = try attach_image(ev, ctx, blk.bytes, blk.mime, blk.label);
                attached_count += 1;
                item_out_idx += 1;

                const item = try new_obj_table(ev);
                try set_str(ev, item, "path", raw_path);
                try set_int(ev, item, "width", blk.w);
                try set_int(ev, item, "height", blk.h);
                try set_int(ev, item, "orig_width", file.width);
                try set_int(ev, item, "orig_height", file.height);
                try set_str(ev, item, "mime", blk.mime);
                try set_int(ev, item, "bytes", blk.bytes.len);
                const out_label = if (blocks.len > 1) blk.label else explicit_label;
                try set_str(ev, item, "label", out_label);
                try set_bool(ev, item, "attached", true);
                try set_idx(ev, items_tbl, item_out_idx, table_val(item));

                if (attached_count == 1) {
                    try summary.appendSlice(ev.arena, "Attached images (in order): ");
                } else {
                    try summary.appendSlice(ev.arena, " · ");
                }
                if (blocks.len > 1) {
                    try summary.appendSlice(ev.arena, try ev.arena.print(
                        "[{d}] {s} ({d}x{d})",
                        .{ slot_idx, blk.label, blk.w, blk.h },
                    ));
                } else if (explicit_label.len > 0) {
                    try summary.appendSlice(ev.arena, try ev.arena.print(
                        "[{d}] {s} ({s}, {d}x{d})",
                        .{ slot_idx, explicit_label, raw_path, blk.w, blk.h },
                    ));
                } else {
                    try summary.appendSlice(ev.arena, try ev.arena.print(
                        "[{d}] {s} ({d}x{d})",
                        .{ slot_idx, raw_path, blk.w, blk.h },
                    ));
                }
            }
        } else {
            item_out_idx += 1;
            const item = try new_obj_table(ev);
            try set_str(ev, item, "path", raw_path);
            try set_int(ev, item, "width", file.width);
            try set_int(ev, item, "height", file.height);
            try set_int(ev, item, "orig_width", file.width);
            try set_int(ev, item, "orig_height", file.height);
            try set_str(ev, item, "mime", file.format.mime());
            try set_int(ev, item, "bytes", file.bytes.len);
            try set_str(ev, item, "label", explicit_label);
            try set_bool(ev, item, "attached", false);
            try set_idx(ev, items_tbl, item_out_idx, table_val(item));
        }
    }

    if (want_attach and !ctx.takes_images) {
        try summary.appendSlice(ev.arena, TEXT_ONLY_NOTICE);
    } else if (!want_attach) {
        try summary.appendSlice(ev.arena, try ev.arena.print(
            "Inspected {d} image(s) (attach=false).",
            .{parsed.paths.len},
        ));
    }

    const res = try new_obj_table(ev);
    try set_val(ev, res, "images", table_val(items_tbl));
    if (parsed.paths.len == 1) {
        try set_int(ev, res, "width", single_w);
        try set_int(ev, res, "height", single_h);
    }
    try set_int(ev, res, "attached", attached_count);
    try set_str(ev, res, "text", summary.items);
    return res;
}

// ---------------------------------------------------------------------------
// Operation 2: Crop 1 or more regions
// ---------------------------------------------------------------------------

fn resolve_coord(val: f64, dim: u32) u32 {
    if (!std.math.isFinite(val) or val <= 0.0) return 0;
    const dim_f = @as(f64, @floatFromInt(dim));
    if (val > 0.0 and val < 1.0) {
        const px = @as(u32, @intFromFloat(@min(val * dim_f + 0.5, dim_f)));
        return @min(px, dim);
    }
    if (val >= dim_f) return dim;
    return @min(@as(u32, @intFromFloat(val + 0.5)), dim);
}

fn resolve_extent(val: f64, dim: u32, start: u32) u32 {
    const avail = if (start < dim) dim - start else 1;
    if (!std.math.isFinite(val) or val <= 0.0) return 1;
    const dim_f = @as(f64, @floatFromInt(dim));
    const raw: u32 = if (val > 0.0 and val <= 1.0) blk: {
        break :blk @max(@as(u32, @intFromFloat(@min(val * dim_f + 0.5, dim_f))), 1);
    } else blk: {
        if (val >= dim_f) break :blk dim;
        break :blk @max(@as(u32, @intFromFloat(val + 0.5)), 1);
    };
    return @min(raw, avail);
}

pub fn resolve_rect(in: RectInput, img_w: u32, img_h: u32) PixelRect {
    std.debug.assert(img_w > 0);
    std.debug.assert(img_h > 0);
    const x = @min(resolve_coord(in.x, img_w), img_w - 1);
    const y = @min(resolve_coord(in.y, img_h), img_h - 1);
    const w = resolve_extent(in.w, img_w, x);
    const h = resolve_extent(in.h, img_h, y);
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn run_crops(ev: *Eval, ctx: Context, parsed: ParsedArgs) LuaFailure!TableId {
    const raw_path = parsed.paths[0];
    const want_attach = parsed.attach orelse true;
    const can_attach = want_attach and ctx.takes_images;
    if (can_attach and ctx.images.items.len + parsed.crops.len > IMAGES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: attaching {d} crop(s) would exceed limit of {d} images per codemode call; pass tile=false or attach=false when batching (see help{{load=\"img\"}})",
            .{ parsed.crops.len, IMAGES_MAX },
        ));
    }

    const file = try read_guarded_image(ev, ctx, raw_path);
    const decoded = try decode_rgba(ev, file);
    defer decoded.deinit();

    const items_tbl = try new_arr_table(ev, parsed.crops.len);
    var summary: std.ArrayList(u8) = .empty;
    var attached_count: usize = 0;
    var item_out_idx: usize = 0;

    for (parsed.crops, 0..) |crop_in, idx| {
        const pr = resolve_rect(crop_in, decoded.w, decoded.h);
        const crop_buf = try extract_subrect_rgba(ev.arena, decoded.rgba, decoded.w, pr);
        const label = if (crop_in.label.len > 0)
            crop_in.label
        else
            try ev.arena.print("CROP {d}", .{idx + 1});

        if (can_attach) {
            const tile_budget = tile_budget_for_item(
                ctx.images.items.len,
                parsed.crops.len - idx,
                parsed.tile_max,
            );
            const blocks = try prepare_rgba_blocks(
                ev,
                crop_buf,
                pr.w,
                pr.h,
                parsed.max_side,
                label,
                ctx.max_image_bytes,
                tile_budget,
            );
            for (blocks) |blk| {
                const slot_idx = try attach_image(ev, ctx, blk.bytes, blk.mime, blk.label);
                attached_count += 1;
                item_out_idx += 1;

                const item = try new_obj_table(ev);
                try set_str(ev, item, "path", raw_path);
                try set_int(ev, item, "width", blk.w);
                try set_int(ev, item, "height", blk.h);
                try set_int(ev, item, "orig_width", decoded.w);
                try set_int(ev, item, "orig_height", decoded.h);
                try set_str(ev, item, "mime", blk.mime);
                try set_int(ev, item, "bytes", blk.bytes.len);
                try set_str(ev, item, "label", blk.label);
                try set_bool(ev, item, "attached", true);
                const rect_tbl = try new_obj_table(ev);
                try set_int(ev, rect_tbl, "x", pr.x);
                try set_int(ev, rect_tbl, "y", pr.y);
                try set_int(ev, rect_tbl, "w", pr.w);
                try set_int(ev, rect_tbl, "h", pr.h);
                try set_val(ev, item, "crop", table_val(rect_tbl));
                try set_idx(ev, items_tbl, item_out_idx, table_val(item));

                if (attached_count == 1) {
                    try summary.appendSlice(ev.arena, "Attached images (in order): ");
                } else {
                    try summary.appendSlice(ev.arena, " · ");
                }
                try summary.appendSlice(ev.arena, try ev.arena.print(
                    "[{d}] {s} ({s} @{d},{d} {d}x{d})",
                    .{ slot_idx, blk.label, raw_path, pr.x, pr.y, blk.w, blk.h },
                ));
            }
        } else {
            const encoded = (try encode_png_scaled(ev.arena, crop_buf, pr.w, pr.h, parsed.max_side)) orelse {
                return eval.throw(ev, "img: failed to encode cropped PNG");
            };
            item_out_idx += 1;
            const item = try new_obj_table(ev);
            try set_str(ev, item, "path", raw_path);
            try set_int(ev, item, "width", encoded.w);
            try set_int(ev, item, "height", encoded.h);
            try set_int(ev, item, "orig_width", decoded.w);
            try set_int(ev, item, "orig_height", decoded.h);
            try set_str(ev, item, "mime", "image/png");
            try set_int(ev, item, "bytes", encoded.png.len);
            try set_str(ev, item, "label", label);
            try set_bool(ev, item, "attached", false);
            const rect_tbl = try new_obj_table(ev);
            try set_int(ev, rect_tbl, "x", pr.x);
            try set_int(ev, rect_tbl, "y", pr.y);
            try set_int(ev, rect_tbl, "w", pr.w);
            try set_int(ev, rect_tbl, "h", pr.h);
            try set_val(ev, item, "crop", table_val(rect_tbl));
            try set_idx(ev, items_tbl, item_out_idx, table_val(item));
        }
    }

    if (want_attach and !ctx.takes_images) {
        try summary.appendSlice(ev.arena, TEXT_ONLY_NOTICE);
    } else if (!want_attach) {
        try summary.appendSlice(ev.arena, try ev.arena.print(
            "Cropped {d} region(s) from {s} (attach=false).",
            .{ parsed.crops.len, raw_path },
        ));
    }

    const res = try new_obj_table(ev);
    try set_val(ev, res, "images", table_val(items_tbl));
    try set_int(ev, res, "width", decoded.w);
    try set_int(ev, res, "height", decoded.h);

    if (parsed.samples.len > 0) {
        try append_samples(ev, decoded, raw_path, parsed.samples, res, &summary);
    }
    if (parsed.contrasts.len > 0) {
        try append_contrasts(ev, decoded, raw_path, parsed.contrasts, res, &summary);
    }
    if (parsed.palette) |pal| {
        const default_region: PixelRect = if (parsed.crops.len == 1)
            resolve_rect(parsed.crops[0], decoded.w, decoded.h)
        else
            .{ .x = 0, .y = 0, .w = decoded.w, .h = decoded.h };
        try append_palette(ev, decoded, raw_path, pal, default_region, res, &summary);
    }

    try set_int(ev, res, "attached", attached_count);
    try set_str(ev, res, "text", summary.items);
    return res;
}

// ---------------------------------------------------------------------------
// Operation 3: Visual + numeric comparison (`compare`)
// ---------------------------------------------------------------------------

pub const CompareMetrics = struct {
    diff_pct: f64,
    mae: f64,
    diff_pixels: u64,
    total_pixels: u64,
    changed_bbox: ?PixelRect,
};

pub fn compute_compare_metrics(
    ref_rgba: []const u8,
    ref_w: u32,
    ref_h: u32,
    act_rgba: []const u8,
    act_w: u32,
    act_h: u32,
    threshold: u32,
) CompareMetrics {
    const cmp_w = @min(ref_w, act_w);
    const cmp_h = @min(ref_h, act_h);
    const total: u64 = @as(u64, cmp_w) * @as(u64, cmp_h);
    if (total == 0) {
        return .{ .diff_pct = 0, .mae = 0, .diff_pixels = 0, .total_pixels = 0, .changed_bbox = null };
    }

    var diff_count: u64 = 0;
    var mae_sum: u64 = 0;
    var min_x: u32 = std.math.maxInt(u32);
    var min_y: u32 = std.math.maxInt(u32);
    var max_x: u32 = 0;
    var max_y: u32 = 0;

    const thresh: u16 = @intCast(@min(threshold, 255));
    var y: u32 = 0;
    while (y < cmp_h) : (y += 1) {
        const ref_row = @as(usize, y) * @as(usize, ref_w) * 4;
        const act_row = @as(usize, y) * @as(usize, act_w) * 4;
        var x: u32 = 0;
        while (x < cmp_w) : (x += 1) {
            const ro = ref_row + @as(usize, x) * 4;
            const ao = act_row + @as(usize, x) * 4;
            const dr: u16 = abs_diff_u8(ref_rgba[ro + 0], act_rgba[ao + 0]);
            const dg: u16 = abs_diff_u8(ref_rgba[ro + 1], act_rgba[ao + 1]);
            const db: u16 = abs_diff_u8(ref_rgba[ro + 2], act_rgba[ao + 2]);
            mae_sum += dr + dg + db;
            if (@max(dr, @max(dg, db)) > thresh) {
                diff_count += 1;
                if (x < min_x) min_x = x;
                if (y < min_y) min_y = y;
                if (x > max_x) max_x = x;
                if (y > max_y) max_y = y;
            }
        }
    }

    const diff_pct = (100.0 * @as(f64, @floatFromInt(diff_count))) / @as(f64, @floatFromInt(total));
    const mae = @as(f64, @floatFromInt(mae_sum)) / (3.0 * @as(f64, @floatFromInt(total)));
    const bbox: ?PixelRect = if (diff_count > 0) .{
        .x = min_x,
        .y = min_y,
        .w = max_x - min_x + 1,
        .h = max_y - min_y + 1,
    } else null;

    return .{
        .diff_pct = diff_pct,
        .mae = mae,
        .diff_pixels = diff_count,
        .total_pixels = total,
        .changed_bbox = bbox,
    };
}

fn abs_diff_u8(a: u8, b: u8) u16 {
    return if (a >= b) a - b else b - a;
}
pub const ChangedRegion = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    diff_pct: f64,
    pixels: u64,
};

const RegionCell = struct {
    pixels: u64 = 0,
    min_x: u32 = std.math.maxInt(u32),
    min_y: u32 = std.math.maxInt(u32),
    max_x: u32 = 0,
    max_y: u32 = 0,
};

fn changed_region_desc(_: void, a: ChangedRegion, b: ChangedRegion) bool {
    if (a.pixels != b.pixels) return a.pixels > b.pixels;
    if (a.y != b.y) return a.y < b.y;
    return a.x < b.x;
}

pub fn compute_changed_regions(
    arena: Allocator,
    ref_rgba: []const u8,
    ref_w: u32,
    ref_h: u32,
    act_rgba: []const u8,
    act_w: u32,
    act_h: u32,
    threshold: u32,
) Allocator.Error![]ChangedRegion {
    const cmp_w = @min(ref_w, act_w);
    const cmp_h = @min(ref_h, act_h);
    if (cmp_w == 0 or cmp_h == 0) return &.{};

    const grid_cols: usize = @min(CHANGED_GRID_DIM, @as(usize, cmp_w));
    const grid_rows: usize = @min(CHANGED_GRID_DIM, @as(usize, cmp_h));
    const cell_w: u32 = @max(1, (cmp_w + @as(u32, @intCast(grid_cols)) - 1) / @as(u32, @intCast(grid_cols)));
    const cell_h: u32 = @max(1, (cmp_h + @as(u32, @intCast(grid_rows)) - 1) / @as(u32, @intCast(grid_rows)));
    const total_cells = grid_cols * grid_rows;

    const cells = try arena.alloc(RegionCell, total_cells);
    @memset(cells, RegionCell{});

    const thresh: u16 = @intCast(@min(threshold, 255));
    var any_diff = false;
    var y: u32 = 0;
    while (y < cmp_h) : (y += 1) {
        const gy: usize = @min(grid_rows - 1, @as(usize, y / cell_h));
        const ref_row = @as(usize, y) * @as(usize, ref_w) * 4;
        const act_row = @as(usize, y) * @as(usize, act_w) * 4;
        var x: u32 = 0;
        while (x < cmp_w) : (x += 1) {
            const ro = ref_row + @as(usize, x) * 4;
            const ao = act_row + @as(usize, x) * 4;
            const dr: u16 = abs_diff_u8(ref_rgba[ro + 0], act_rgba[ao + 0]);
            const dg: u16 = abs_diff_u8(ref_rgba[ro + 1], act_rgba[ao + 1]);
            const db: u16 = abs_diff_u8(ref_rgba[ro + 2], act_rgba[ao + 2]);
            if (@max(dr, @max(dg, db)) > thresh) {
                any_diff = true;
                const gx: usize = @min(grid_cols - 1, @as(usize, x / cell_w));
                const cell = &cells[gy * grid_cols + gx];
                cell.pixels += 1;
                if (x < cell.min_x) cell.min_x = x;
                if (y < cell.min_y) cell.min_y = y;
                if (x > cell.max_x) cell.max_x = x;
                if (y > cell.max_y) cell.max_y = y;
            }
        }
    }
    if (!any_diff) return &.{};

    const visited = try arena.alloc(bool, total_cells);
    @memset(visited, false);
    const queue = try arena.alloc(usize, total_cells);
    var regions: std.ArrayList(ChangedRegion) = .empty;

    for (0..total_cells) |start_idx| {
        if (visited[start_idx] or cells[start_idx].pixels == 0) continue;
        visited[start_idx] = true;
        var q_head: usize = 0;
        var q_tail: usize = 0;
        queue[q_tail] = start_idx;
        q_tail += 1;

        var pixels: u64 = 0;
        var min_x: u32 = std.math.maxInt(u32);
        var min_y: u32 = std.math.maxInt(u32);
        var max_x: u32 = 0;
        var max_y: u32 = 0;

        while (q_head < q_tail) {
            const cur = queue[q_head];
            q_head += 1;
            const c = cells[cur];
            pixels += c.pixels;
            if (c.min_x < min_x) min_x = c.min_x;
            if (c.min_y < min_y) min_y = c.min_y;
            if (c.max_x > max_x) max_x = c.max_x;
            if (c.max_y > max_y) max_y = c.max_y;

            const cy: isize = @intCast(cur / grid_cols);
            const cx: isize = @intCast(cur % grid_cols);
            var dy: isize = -1;
            while (dy <= 1) : (dy += 1) {
                const ny = cy + dy;
                if (ny < 0 or ny >= @as(isize, @intCast(grid_rows))) continue;
                var dx: isize = -1;
                while (dx <= 1) : (dx += 1) {
                    if (dx == 0 and dy == 0) continue;
                    const nx = cx + dx;
                    if (nx < 0 or nx >= @as(isize, @intCast(grid_cols))) continue;
                    const nidx = @as(usize, @intCast(ny)) * grid_cols + @as(usize, @intCast(nx));
                    if (!visited[nidx] and cells[nidx].pixels > 0) {
                        visited[nidx] = true;
                        queue[q_tail] = nidx;
                        q_tail += 1;
                    }
                }
            }
        }

        const rw = max_x - min_x + 1;
        const rh = max_y - min_y + 1;
        const area: u64 = @as(u64, rw) * @as(u64, rh);
        const dpct = if (area > 0) (100.0 * @as(f64, @floatFromInt(pixels))) / @as(f64, @floatFromInt(area)) else 0.0;
        try regions.append(arena, .{
            .x = min_x,
            .y = min_y,
            .w = rw,
            .h = rh,
            .diff_pct = dpct,
            .pixels = pixels,
        });
    }

    std.mem.sort(ChangedRegion, regions.items, {}, changed_region_desc);
    const keep = @min(regions.items.len, CHANGED_REGIONS_MAX);
    return regions.items[0..keep];
}

fn build_side_by_side_rgba(
    arena: Allocator,
    ref_img: DecodedImage,
    act_img: DecodedImage,
) Allocator.Error!struct { rgba: []u8, w: u32, h: u32 } {
    const border: u32 = 2;
    const divider: u32 = 2;
    const content_h = @max(ref_img.h, act_img.h);
    const out_w = border + ref_img.w + divider + act_img.w + border;
    const out_h = border + content_h + border;
    const buf = try arena.alloc(u8, @as(usize, out_w) * @as(usize, out_h) * 4);

    var p: usize = 0;
    while (p < buf.len) : (p += 4) {
        buf[p + 0] = 0x18;
        buf[p + 1] = 0x18;
        buf[p + 2] = 0x18;
        buf[p + 3] = 0xFF;
    }

    const ref_x0 = border;
    const div_x0 = border + ref_img.w;
    const act_x0 = div_x0 + divider;
    var by: u32 = 0;
    while (by < border) : (by += 1) {
        var rx: u32 = 0;
        while (rx < ref_img.w) : (rx += 1) {
            put_px(buf, out_w, ref_x0 + rx, by, 0x3B, 0x82, 0xF6, 0xFF);
        }
        var ax: u32 = 0;
        while (ax < act_img.w) : (ax += 1) {
            put_px(buf, out_w, act_x0 + ax, by, 0xF5, 0x9E, 0x0B, 0xFF);
        }
    }

    var dy: u32 = 0;
    while (dy < out_h) : (dy += 1) {
        var dx: u32 = 0;
        while (dx < divider) : (dx += 1) {
            put_px(buf, out_w, div_x0 + dx, dy, 0xA1, 0xA1, 0xAA, 0xFF);
        }
    }

    blit_rgba(buf, out_w, ref_x0, border, ref_img.rgba, ref_img.w, ref_img.h);
    blit_rgba(buf, out_w, act_x0, border, act_img.rgba, act_img.w, act_img.h);

    return .{ .rgba = buf, .w = out_w, .h = out_h };
}

fn build_diff_heatmap_rgba(
    arena: Allocator,
    ref_img: DecodedImage,
    act_img: DecodedImage,
    threshold: u32,
) Allocator.Error!struct { rgba: []u8, w: u32, h: u32 } {
    const out_w = act_img.w;
    const out_h = act_img.h;
    const cmp_w = @min(ref_img.w, act_img.w);
    const cmp_h = @min(ref_img.h, act_img.h);
    const buf = try arena.alloc(u8, @as(usize, out_w) * @as(usize, out_h) * 4);
    const thresh: u16 = @intCast(threshold);

    var y: u32 = 0;
    while (y < out_h) : (y += 1) {
        var x: u32 = 0;
        while (x < out_w) : (x += 1) {
            const ao = (@as(usize, y) * @as(usize, act_img.w) + @as(usize, x)) * 4;
            const ar = act_img.rgba[ao + 0];
            const ag = act_img.rgba[ao + 1];
            const ab = act_img.rgba[ao + 2];
            if (x < cmp_w and y < cmp_h) {
                const ro = (@as(usize, y) * @as(usize, ref_img.w) + @as(usize, x)) * 4;
                const dr = abs_diff_u8(ref_img.rgba[ro + 0], ar);
                const dg = abs_diff_u8(ref_img.rgba[ro + 1], ag);
                const db = abs_diff_u8(ref_img.rgba[ro + 2], ab);
                const max_d = @max(dr, @max(dg, db));
                if (max_d > thresh) {
                    const g_hi: u8 = @intCast(@min(@as(u32, 48), @as(u32, max_d) / 4));
                    const b_hi: u8 = @intCast(@min(@as(u32, 128), 64 + @as(u32, max_d) / 4));
                    buf[ao + 0] = 255;
                    buf[ao + 1] = g_hi;
                    buf[ao + 2] = b_hi;
                    buf[ao + 3] = 255;
                } else {
                    buf[ao + 0] = @intCast((@as(u16, ar) * 3) / 10);
                    buf[ao + 1] = @intCast((@as(u16, ag) * 3) / 10);
                    buf[ao + 2] = @intCast((@as(u16, ab) * 3) / 10);
                    buf[ao + 3] = 255;
                }
            } else {
                buf[ao + 0] = 0x06;
                buf[ao + 1] = 0xB6;
                buf[ao + 2] = 0xD4;
                buf[ao + 3] = 255;
            }
        }
    }
    return .{ .rgba = buf, .w = out_w, .h = out_h };
}

fn put_px(buf: []u8, w: u32, x: u32, y: u32, r: u8, g: u8, b: u8, a: u8) void {
    const off = (@as(usize, y) * @as(usize, w) + @as(usize, x)) * 4;
    buf[off + 0] = r;
    buf[off + 1] = g;
    buf[off + 2] = b;
    buf[off + 3] = a;
}

fn blit_rgba(
    dst: []u8,
    dst_w: u32,
    dst_x: u32,
    dst_y: u32,
    src: []const u8,
    src_w: u32,
    src_h: u32,
) void {
    const row_bytes = @as(usize, src_w) * 4;
    var row: u32 = 0;
    while (row < src_h) : (row += 1) {
        const d_off = (@as(usize, dst_y + row) * @as(usize, dst_w) + @as(usize, dst_x)) * 4;
        const s_off = @as(usize, row) * row_bytes;
        @memcpy(dst[d_off .. d_off + row_bytes], src[s_off .. s_off + row_bytes]);
    }
}

fn run_compare(ev: *Eval, ctx: Context, parsed: ParsedArgs) LuaFailure!TableId {
    const want_sbs = parsed.mode == .both or parsed.mode == .side_by_side;
    const want_diff = parsed.mode == .both or parsed.mode == .diff;
    const want_any_attach = (parsed.attach orelse (parsed.mode != .metrics)) and (want_sbs or want_diff);
    const can_attach = want_any_attach and ctx.takes_images;
    const needed_slots: usize = if (can_attach)
        @as(usize, @intFromBool(want_sbs)) + @as(usize, @intFromBool(want_diff))
    else
        0;
    if (needed_slots > 0 and ctx.images.items.len + needed_slots > IMAGES_MAX) {
        return eval.throw(ev, try ev.arena.print(
            "img: attaching {d} image(s) would exceed limit of {d} images per codemode call; pass tile=false or attach=false when batching (see help{{load=\"img\"}})",
            .{ needed_slots, IMAGES_MAX },
        ));
    }

    const ref_path = parsed.compare_ref.?;
    const actual_path = parsed.compare_actual.?;
    const ref_file = try read_guarded_image(ev, ctx, ref_path);
    const act_file = try read_guarded_image(ev, ctx, actual_path);
    const raw_ref_img = try decode_rgba(ev, ref_file);
    defer raw_ref_img.deinit();
    const raw_act_img = try decode_rgba(ev, act_file);
    defer raw_act_img.deinit();

    var ref_crop_rect: ?PixelRect = null;
    const ref_img: DecodedImage = if (parsed.compare_ref_crop) |rc| blk: {
        const pr = resolve_rect(rc, raw_ref_img.w, raw_ref_img.h);
        ref_crop_rect = pr;
        const sub = try extract_subrect_rgba(ev.arena, raw_ref_img.rgba, raw_ref_img.w, pr);
        break :blk .{ .w = pr.w, .h = pr.h, .rgba = sub, .from_stb = false };
    } else raw_ref_img;

    var act_crop_rect: ?PixelRect = null;
    const act_img: DecodedImage = if (parsed.compare_actual_crop) |ac| blk: {
        const pr = resolve_rect(ac, raw_act_img.w, raw_act_img.h);
        act_crop_rect = pr;
        const sub = try extract_subrect_rgba(ev.arena, raw_act_img.rgba, raw_act_img.w, pr);
        break :blk .{ .w = pr.w, .h = pr.h, .rgba = sub, .from_stb = false };
    } else raw_act_img;

    const m = compute_compare_metrics(
        ref_img.rgba,
        ref_img.w,
        ref_img.h,
        act_img.rgba,
        act_img.w,
        act_img.h,
        parsed.threshold,
    );
    const changed_regions = if (m.diff_pixels > 0)
        try compute_changed_regions(
            ev.arena,
            ref_img.rgba,
            ref_img.w,
            ref_img.h,
            act_img.rgba,
            act_img.w,
            act_img.h,
            parsed.threshold,
        )
    else
        &.{};
    const size_mismatch = ref_img.w != act_img.w or ref_img.h != act_img.h;
    var attached_count: usize = 0;
    var index_line: std.ArrayList(u8) = .empty;

    if (can_attach and want_sbs) {
        const sbs = try build_side_by_side_rgba(ev.arena, ref_img, act_img);
        const rem_items: usize = 1 + @as(usize, @intFromBool(want_diff));
        const tile_budget = tile_budget_for_item(ctx.images.items.len, rem_items, parsed.tile_max);
        const blocks = try prepare_rgba_blocks(
            ev,
            sbs.rgba,
            sbs.w,
            sbs.h,
            parsed.max_side,
            "SIDE-BY-SIDE (left=REF, right=ACTUAL)",
            ctx.max_image_bytes,
            tile_budget,
        );
        for (blocks) |blk| {
            const slot = try attach_image(ev, ctx, blk.bytes, blk.mime, blk.label);
            attached_count += 1;
            if (index_line.items.len > 0) try index_line.appendSlice(ev.arena, " · ");
            try index_line.appendSlice(ev.arena, try ev.arena.print("[{d}] {s}", .{ slot, blk.label }));
        }
    }

    if (can_attach and want_diff) {
        const heat = try build_diff_heatmap_rgba(ev.arena, ref_img, act_img, parsed.threshold);
        const lbl = try ev.arena.print(
            "DIFF HEATMAP (divergent pixels highlighted, diff_pct={d:.1}%)",
            .{m.diff_pct},
        );
        const tile_budget = tile_budget_for_item(ctx.images.items.len, 1, parsed.tile_max);
        const blocks = try prepare_rgba_blocks(
            ev,
            heat.rgba,
            heat.w,
            heat.h,
            parsed.max_side,
            lbl,
            ctx.max_image_bytes,
            tile_budget,
        );
        for (blocks) |blk| {
            const slot = try attach_image(ev, ctx, blk.bytes, blk.mime, blk.label);
            attached_count += 1;
            if (index_line.items.len > 0) try index_line.appendSlice(ev.arena, " · ");
            try index_line.appendSlice(ev.arena, try ev.arena.print("[{d}] {s}", .{ slot, blk.label }));
        }
    }

    var text_buf: std.ArrayList(u8) = .empty;
    if (index_line.items.len > 0) {
        try text_buf.appendSlice(ev.arena, index_line.items);
        try text_buf.append(ev.arena, '\n');
    } else if (want_any_attach and !ctx.takes_images) {
        try text_buf.appendSlice(ev.arena, TEXT_ONLY_NOTICE);
        try text_buf.append(ev.arena, '\n');
    }
    try text_buf.appendSlice(ev.arena, try ev.arena.print(
        "Compare ref={s} ({d}x{d}) vs actual={s} ({d}x{d}): diff_pct={d:.2}%, mae={d:.2}, threshold={d}",
        .{ ref_path, ref_img.w, ref_img.h, actual_path, act_img.w, act_img.h, m.diff_pct, m.mae, parsed.threshold },
    ));
    if (ref_crop_rect != null or act_crop_rect != null) {
        if (ref_crop_rect) |rc| {
            try text_buf.appendSlice(ev.arena, try ev.arena.print(
                ", ref_crop=({d},{d} {d}x{d})",
                .{ rc.x, rc.y, rc.w, rc.h },
            ));
        }
        if (act_crop_rect) |ac| {
            try text_buf.appendSlice(ev.arena, try ev.arena.print(
                ", actual_crop=({d},{d} {d}x{d})",
                .{ ac.x, ac.y, ac.w, ac.h },
            ));
        }
    }
    if (m.changed_bbox) |bb| {
        try text_buf.appendSlice(ev.arena, try ev.arena.print(
            ", changed_bbox=({d},{d} {d}x{d})",
            .{ bb.x, bb.y, bb.w, bb.h },
        ));
    }
    if (changed_regions.len > 0) {
        try text_buf.appendSlice(ev.arena, try ev.arena.print(
            "\nChanged regions ({d}):",
            .{changed_regions.len},
        ));
        const show_n = @min(changed_regions.len, 4);
        for (changed_regions[0..show_n]) |reg| {
            try text_buf.appendSlice(ev.arena, try ev.arena.print(
                " ({d},{d} {d}x{d} {d:.1}%)",
                .{ reg.x, reg.y, reg.w, reg.h, reg.diff_pct },
            ));
        }
    }
    if (size_mismatch) {
        try text_buf.appendSlice(ev.arena, try ev.arena.print(
            "\nSize mismatch: ref={d}x{d} vs actual={d}x{d} (compared on {d}x{d} intersection).",
            .{ ref_img.w, ref_img.h, act_img.w, act_img.h, @min(ref_img.w, act_img.w), @min(ref_img.h, act_img.h) },
        ));
    }

    const res = try new_obj_table(ev);
    try set_float(ev, res, "diff_pct", m.diff_pct);
    try set_float(ev, res, "mae", m.mae);

    const ref_sz = try new_obj_table(ev);
    try set_int(ev, ref_sz, "w", ref_img.w);
    try set_int(ev, ref_sz, "h", ref_img.h);
    try set_val(ev, res, "ref_size", table_val(ref_sz));

    const act_sz = try new_obj_table(ev);
    try set_int(ev, act_sz, "w", act_img.w);
    try set_int(ev, act_sz, "h", act_img.h);
    try set_val(ev, res, "actual_size", table_val(act_sz));

    if (m.changed_bbox) |bb| {
        const bb_tbl = try new_obj_table(ev);
        try set_int(ev, bb_tbl, "x", bb.x);
        try set_int(ev, bb_tbl, "y", bb.y);
        try set_int(ev, bb_tbl, "w", bb.w);
        try set_int(ev, bb_tbl, "h", bb.h);
        try set_val(ev, res, "changed_bbox", table_val(bb_tbl));
    }
    if (changed_regions.len > 0) {
        const regs_tbl = try new_arr_table(ev, changed_regions.len);
        for (changed_regions, 0..) |reg, idx| {
            const rt = try new_obj_table(ev);
            try set_int(ev, rt, "x", reg.x);
            try set_int(ev, rt, "y", reg.y);
            try set_int(ev, rt, "w", reg.w);
            try set_int(ev, rt, "h", reg.h);
            try set_float(ev, rt, "diff_pct", reg.diff_pct);
            try set_int(ev, rt, "pixels", reg.pixels);
            try set_idx(ev, regs_tbl, idx + 1, table_val(rt));
        }
        try set_val(ev, res, "changed_regions", table_val(regs_tbl));
    }
    try set_int(ev, res, "attached", attached_count);
    try set_str(ev, res, "text", text_buf.items);
    return res;
}

// ---------------------------------------------------------------------------
// Operation 4: Eyedropper (`sample`) & exact palette (`palette`)
// ---------------------------------------------------------------------------

const ColorCount = struct {
    rgb: u24,
    count: u64,
};

fn color_count_desc(_: void, a: ColorCount, b: ColorCount) bool {
    if (a.count != b.count) return a.count > b.count;
    return a.rgb < b.rgb;
}

fn run_inspect(ev: *Eval, ctx: Context, parsed: ParsedArgs) LuaFailure!TableId {
    const raw_path = parsed.paths[0];
    const file = try read_guarded_image(ev, ctx, raw_path);
    const decoded = try decode_rgba(ev, file);
    defer decoded.deinit();

    const want_attach = parsed.attach orelse false;
    const can_attach = want_attach and ctx.takes_images;

    var attached_count: usize = 0;
    var text_buf: std.ArrayList(u8) = .empty;

    if (can_attach) {
        const display_label = if (parsed.labels.len > 0 and parsed.labels[0].len > 0)
            parsed.labels[0]
        else
            raw_path;
        const tile_budget = tile_budget_for_item(ctx.images.items.len, 1, parsed.tile_max);
        const blocks = try prepare_view_blocks(
            ev,
            file,
            parsed.max_side,
            display_label,
            ctx.max_image_bytes,
            tile_budget,
        );
        try text_buf.appendSlice(ev.arena, "Attached images (in order): ");
        for (blocks) |blk| {
            const slot = try attach_image(ev, ctx, blk.bytes, blk.mime, blk.label);
            if (attached_count > 0) try text_buf.appendSlice(ev.arena, " · ");
            attached_count += 1;
            try text_buf.appendSlice(ev.arena, try ev.arena.print(
                "[{d}] {s} ({d}x{d})",
                .{ slot, blk.label, blk.w, blk.h },
            ));
        }
        try text_buf.append(ev.arena, '\n');
    } else if (want_attach and !ctx.takes_images) {
        try text_buf.appendSlice(ev.arena, TEXT_ONLY_NOTICE);
        try text_buf.append(ev.arena, '\n');
    }

    const res = try new_obj_table(ev);
    try set_int(ev, res, "width", decoded.w);
    try set_int(ev, res, "height", decoded.h);

    if (parsed.samples.len > 0) {
        try append_samples(ev, decoded, raw_path, parsed.samples, res, &text_buf);
    }
    if (parsed.contrasts.len > 0) {
        try append_contrasts(ev, decoded, raw_path, parsed.contrasts, res, &text_buf);
    }
    if (parsed.palette) |pal| {
        const full_region: PixelRect = .{ .x = 0, .y = 0, .w = decoded.w, .h = decoded.h };
        try append_palette(ev, decoded, raw_path, pal, full_region, res, &text_buf);
    }

    try set_int(ev, res, "attached", attached_count);
    try set_str(ev, res, "text", text_buf.items);
    return res;
}

fn append_samples(
    ev: *Eval,
    decoded: DecodedImage,
    raw_path: []const u8,
    samples: []const SamplePoint,
    res: TableId,
    text_buf: *std.ArrayList(u8),
) LuaFailure!void {
    const samples_tbl = try new_arr_table(ev, samples.len);
    if (text_buf.items.len > 0 and text_buf.items[text_buf.items.len - 1] != '\n') {
        try text_buf.append(ev.arena, '\n');
    }
    try text_buf.appendSlice(ev.arena, try ev.arena.print(
        "Samples ({s}, {d}x{d}):",
        .{ raw_path, decoded.w, decoded.h },
    ));
    for (samples, 0..) |pt, i| {
        if (pt.x < 0 or pt.y < 0 or pt.x >= decoded.w or pt.y >= decoded.h) {
            return eval.throw(ev, try ev.arena.print(
                "img.sample[{d}] ({d},{d}) out of bounds for {d}x{d} image",
                .{ i + 1, pt.x, pt.y, decoded.w, decoded.h },
            ));
        }
        const ux: u32 = @intCast(pt.x);
        const uy: u32 = @intCast(pt.y);
        const off = (@as(usize, uy) * @as(usize, decoded.w) + @as(usize, ux)) * 4;
        const r = decoded.rgba[off + 0];
        const g = decoded.rgba[off + 1];
        const b = decoded.rgba[off + 2];
        const a = decoded.rgba[off + 3];
        const hex = try ev.arena.print("#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b });

        const s_tbl = try new_obj_table(ev);
        try set_int(ev, s_tbl, "x", ux);
        try set_int(ev, s_tbl, "y", uy);
        try set_str(ev, s_tbl, "hex", hex);
        try set_int(ev, s_tbl, "r", r);
        try set_int(ev, s_tbl, "g", g);
        try set_int(ev, s_tbl, "b", b);
        try set_int(ev, s_tbl, "a", a);
        try set_idx(ev, samples_tbl, i + 1, table_val(s_tbl));

        try text_buf.appendSlice(ev.arena, try ev.arena.print(
            " ({d},{d})={s}",
            .{ ux, uy, hex },
        ));
    }
    try set_val(ev, res, "samples", table_val(samples_tbl));
}
fn srgb_channel_linear(c: u8) f64 {
    const v = @as(f64, @floatFromInt(c)) / 255.0;
    if (v <= 0.04045) return v / 12.92;
    return std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

pub fn wcag_contrast_ratio(fg_r: u8, fg_g: u8, fg_b: u8, bg_r: u8, bg_g: u8, bg_b: u8) f64 {
    const l_fg = 0.2126 * srgb_channel_linear(fg_r) +
        0.7152 * srgb_channel_linear(fg_g) +
        0.0722 * srgb_channel_linear(fg_b);
    const l_bg = 0.2126 * srgb_channel_linear(bg_r) +
        0.7152 * srgb_channel_linear(bg_g) +
        0.0722 * srgb_channel_linear(bg_b);
    const hi = @max(l_fg, l_bg);
    const lo = @min(l_fg, l_bg);
    return (hi + 0.05) / (lo + 0.05);
}
fn composite_over(fg: u8, bg: u8, alpha: u8) u8 {
    if (alpha == 255) return fg;
    const a: u32 = alpha;
    const inv: u32 = 255 - a;
    return @intCast((@as(u32, fg) * a + @as(u32, bg) * inv + 127) / 255);
}

fn read_sample_pixel(
    ev: *Eval,
    decoded: DecodedImage,
    pt: SamplePoint,
    ctx_label: []const u8,
) LuaFailure!struct { x: u32, y: u32, r: u8, g: u8, b: u8, a: u8, hex: []const u8 } {
    if (pt.x < 0 or pt.y < 0 or pt.x >= decoded.w or pt.y >= decoded.h) {
        return eval.throw(ev, try ev.arena.print(
            "{s} ({d},{d}) out of bounds for {d}x{d} image",
            .{ ctx_label, pt.x, pt.y, decoded.w, decoded.h },
        ));
    }
    const ux: u32 = @intCast(pt.x);
    const uy: u32 = @intCast(pt.y);
    const off = (@as(usize, uy) * @as(usize, decoded.w) + @as(usize, ux)) * 4;
    const r = decoded.rgba[off + 0];
    const g = decoded.rgba[off + 1];
    const b = decoded.rgba[off + 2];
    const a = decoded.rgba[off + 3];
    const hex = try ev.arena.print("#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b });
    return .{ .x = ux, .y = uy, .r = r, .g = g, .b = b, .a = a, .hex = hex };
}

fn append_contrasts(
    ev: *Eval,
    decoded: DecodedImage,
    raw_path: []const u8,
    contrasts: []const ContrastPair,
    res: TableId,
    text_buf: *std.ArrayList(u8),
) LuaFailure!void {
    const out_tbl = try new_arr_table(ev, contrasts.len);
    if (text_buf.items.len > 0 and text_buf.items[text_buf.items.len - 1] != '\n') {
        try text_buf.append(ev.arena, '\n');
    }
    try text_buf.appendSlice(ev.arena, try ev.arena.print(
        "Contrast ({s}, {d}x{d}):",
        .{ raw_path, decoded.w, decoded.h },
    ));
    for (contrasts, 0..) |pair, i| {
        const fg_lbl = try ev.arena.print("img.contrast[{d}].fg", .{i + 1});
        const bg_lbl = try ev.arena.print("img.contrast[{d}].bg", .{i + 1});
        const fg = try read_sample_pixel(ev, decoded, pair.fg, fg_lbl);
        const bg = try read_sample_pixel(ev, decoded, pair.bg, bg_lbl);
        const eff_r = composite_over(fg.r, bg.r, fg.a);
        const eff_g = composite_over(fg.g, bg.g, fg.a);
        const eff_b = composite_over(fg.b, bg.b, fg.a);
        const ratio = wcag_contrast_ratio(eff_r, eff_g, eff_b, bg.r, bg.g, bg.b);
        const aa = ratio >= 4.5;
        const aa_large = ratio >= 3.0;
        const aaa = ratio >= 7.0;

        const fg_tbl = try new_obj_table(ev);
        try set_int(ev, fg_tbl, "x", fg.x);
        try set_int(ev, fg_tbl, "y", fg.y);
        try set_str(ev, fg_tbl, "hex", fg.hex);
        try set_int(ev, fg_tbl, "r", fg.r);
        try set_int(ev, fg_tbl, "g", fg.g);
        try set_int(ev, fg_tbl, "b", fg.b);
        try set_int(ev, fg_tbl, "a", fg.a);

        const bg_tbl = try new_obj_table(ev);
        try set_int(ev, bg_tbl, "x", bg.x);
        try set_int(ev, bg_tbl, "y", bg.y);
        try set_str(ev, bg_tbl, "hex", bg.hex);
        try set_int(ev, bg_tbl, "r", bg.r);
        try set_int(ev, bg_tbl, "g", bg.g);
        try set_int(ev, bg_tbl, "b", bg.b);
        try set_int(ev, bg_tbl, "a", bg.a);

        const entry = try new_obj_table(ev);
        if (pair.label.len > 0) try set_str(ev, entry, "label", pair.label);
        try set_val(ev, entry, "fg", table_val(fg_tbl));
        try set_val(ev, entry, "bg", table_val(bg_tbl));
        try set_float(ev, entry, "ratio", ratio);
        try set_bool(ev, entry, "aa", aa);
        try set_bool(ev, entry, "aa_large", aa_large);
        try set_bool(ev, entry, "aaa", aaa);
        try set_idx(ev, out_tbl, i + 1, table_val(entry));

        if (i > 0) try text_buf.append(ev.arena, ';');
        if (pair.label.len > 0) {
            try text_buf.appendSlice(ev.arena, try ev.arena.print(" [{s}]", .{pair.label}));
        }
        try text_buf.appendSlice(ev.arena, try ev.arena.print(
            " fg({d},{d})={s} vs bg({d},{d})={s} -> {d:.2}:1 (AA={s}, AA_large={s}, AAA={s})",
            .{
                fg.x,
                fg.y,
                fg.hex,
                bg.x,
                bg.y,
                bg.hex,
                ratio,
                if (aa) "PASS" else "FAIL",
                if (aa_large) "PASS" else "FAIL",
                if (aaa) "PASS" else "FAIL",
            },
        ));
    }
    try set_val(ev, res, "contrast", table_val(out_tbl));
}

fn append_palette(
    ev: *Eval,
    decoded: DecodedImage,
    raw_path: []const u8,
    pal: PaletteSpec,
    default_region: PixelRect,
    res: TableId,
    text_buf: *std.ArrayList(u8),
) LuaFailure!void {
    const region: PixelRect = if (pal.rect) |r|
        resolve_rect(r, decoded.w, decoded.h)
    else
        default_region;

    var counts: std.hash_map.Auto(u24, u64) = .empty;
    var opaque_total: u64 = 0;
    var y: u32 = region.y;
    while (y < region.y + region.h) : (y += 1) {
        const row_base = @as(usize, y) * @as(usize, decoded.w) * 4;
        var x: u32 = region.x;
        while (x < region.x + region.w) : (x += 1) {
            const off = row_base + @as(usize, x) * 4;
            if (decoded.rgba[off + 3] == 0) continue;
            const rgb: u24 = (@as(u24, decoded.rgba[off + 0]) << 16) |
                (@as(u24, decoded.rgba[off + 1]) << 8) |
                @as(u24, decoded.rgba[off + 2]);
            const gop = try counts.getOrPut(ev.arena, rgb);
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
            opaque_total += 1;
        }
    }
    var total_px = opaque_total;
    if (total_px == 0) {
        y = region.y;
        while (y < region.y + region.h) : (y += 1) {
            const row_base = @as(usize, y) * @as(usize, decoded.w) * 4;
            var x: u32 = region.x;
            while (x < region.x + region.w) : (x += 1) {
                const off = row_base + @as(usize, x) * 4;
                const rgb: u24 = (@as(u24, decoded.rgba[off + 0]) << 16) |
                    (@as(u24, decoded.rgba[off + 1]) << 8) |
                    @as(u24, decoded.rgba[off + 2]);
                const gop = try counts.getOrPut(ev.arena, rgb);
                if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
                total_px += 1;
            }
        }
    }

    const list = try ev.arena.alloc(ColorCount, counts.count());
    var ci: usize = 0;
    var it = counts.iterator();
    while (it.next()) |e| {
        list[ci] = .{ .rgb = e.key_ptr.*, .count = e.value_ptr.* };
        ci += 1;
    }
    std.mem.sort(ColorCount, list, {}, color_count_desc);

    const keep = @min(list.len, @as(usize, pal.top));
    const pal_tbl = try new_arr_table(ev, keep);
    if (text_buf.items.len > 0 and text_buf.items[text_buf.items.len - 1] != '\n') {
        try text_buf.append(ev.arena, '\n');
    }
    try text_buf.appendSlice(ev.arena, try ev.arena.print(
        "Palette ({s} @{d},{d} {d}x{d}):",
        .{ raw_path, region.x, region.y, region.w, region.h },
    ));
    for (list[0..keep], 0..) |cc, idx| {
        const r: u8 = @intCast((cc.rgb >> 16) & 0xFF);
        const g: u8 = @intCast((cc.rgb >> 8) & 0xFF);
        const b: u8 = @intCast(cc.rgb & 0xFF);
        const hex = try ev.arena.print("#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b });
        const count_f = @as(f64, @floatFromInt(cc.count));
        const total_f = @as(f64, @floatFromInt(total_px));
        const raw_pct = (100.0 * count_f) / total_f;
        const pct = @round(raw_pct * 10.0) / 10.0;

        const entry_tbl = try new_obj_table(ev);
        try set_str(ev, entry_tbl, "hex", hex);
        try set_float(ev, entry_tbl, "pct", pct);
        try set_idx(ev, pal_tbl, idx + 1, table_val(entry_tbl));

        try text_buf.appendSlice(ev.arena, try ev.arena.print(" {s} ({d:.1}%)", .{ hex, pct }));
    }
    try set_val(ev, res, "palette", table_val(pal_tbl));
}

// ---------------------------------------------------------------------------
// Lua table helpers
// ---------------------------------------------------------------------------

fn table_val(t: TableId) Value {
    return .{ .kind = .table, .u = .{ .t = t } };
}

fn set_val(ev: *Eval, tbl: TableId, key: []const u8, v: Value) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, v);
}

fn set_str(ev: *Eval, tbl: TableId, key: []const u8, s: []const u8) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, try value.str_copy(&ev.o, ev.arena, s));
}

fn set_int(ev: *Eval, tbl: TableId, key: []const u8, n: anytype) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, .{ .kind = .int, .u = .{ .i = @intCast(n) } });
}

fn set_float(ev: *Eval, tbl: TableId, key: []const u8, f: f64) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, .{ .kind = .float, .u = .{ .f = f } });
}

fn set_bool(ev: *Eval, tbl: TableId, key: []const u8, b: bool) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, if (b) value.TRUE else value.FALSE);
}

fn set_idx(ev: *Eval, tbl: TableId, idx: usize, v: Value) LuaFailure!void {
    try value.raw_set(&ev.o, ev.arena, tbl, .{ .kind = .int, .u = .{ .i = @intCast(idx) } }, v);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const catalog_module = @import("catalog.zig");

const EmptyCatalog = struct {
    fn catalog(self: *EmptyCatalog) catalog_module.Catalog {
        return .{ .context = self, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }
    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }
    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }
    fn wait(_: *anyopaque, _: catalog_module.CallId, _: Allocator) error{OutOfMemory}!catalog_module.Result {
        return .{ .text = "" };
    }
};

fn test_make_png(
    arena: Allocator,
    w: u32,
    h: u32,
    fill_rgba: [4]u8,
    patch: ?struct { x: u32, y: u32, w: u32, h: u32, rgba: [4]u8 },
) ![]u8 {
    const buf = try arena.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    var i: usize = 0;
    while (i < buf.len) : (i += 4) {
        buf[i + 0] = fill_rgba[0];
        buf[i + 1] = fill_rgba[1];
        buf[i + 2] = fill_rgba[2];
        buf[i + 3] = fill_rgba[3];
    }
    if (patch) |p| {
        var y: u32 = p.y;
        while (y < p.y + p.h and y < h) : (y += 1) {
            var x: u32 = p.x;
            while (x < p.x + p.w and x < w) : (x += 1) {
                const off = (@as(usize, y) * @as(usize, w) + @as(usize, x)) * 4;
                buf[off + 0] = p.rgba[0];
                buf[off + 1] = p.rgba[1];
                buf[off + 2] = p.rgba[2];
                buf[off + 3] = p.rgba[3];
            }
        }
    }
    const enc = (try encode_png_scaled(arena, buf, w, h, MAX_SIDE_CAP)).?;
    return enc.png;
}

/// Minimal valid 1x1 red GIF89a image.
const MINIMAL_GIF = [_]u8{
    'G',  'I',  'F',  '8',  '9',  'a',
    0x01, 0x00, 0x01, 0x00, 0x80, 0x00,
    0x00, 0xFF, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x2C, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x01, 0x00, 0x00, 0x02,
    0x02, 0x44, 0x01, 0x00, 0x3B,
};

/// Minimal valid WebP VP8L header (16x8).
const MINIMAL_WEBP = blk: {
    // VP8L bitstream header: signature 0x2f, then 14-bit (w-1)=15, 14-bit (h-1)=7.
    const bits: u32 = 15 | (7 << 14);
    break :blk [_]u8{
        'R',                           'I', 'F', 'F', 22,   0,                     0,                            0,
        'W',                           'E', 'B', 'P', 'V',  'P',                   '8',                          'L',
        10,                            0,   0,   0,   0x2f, @intCast(bits & 0xFF), @intCast((bits >> 8) & 0xFF), @intCast((bits >> 16) & 0xFF),
        @intCast((bits >> 24) & 0xFF), 0,   0,   0,   0,    0,
    };
};

fn run_img_script(
    arena: Allocator,
    root: []const u8,
    script: []const u8,
    takes_images: bool,
    gate: ?codemode.Gate,
) !codemode.Result {
    var cat: EmptyCatalog = .{};
    var stop = std.atomic.Value(bool).init(false);
    return codemode.run(testing.allocator, arena, cat.catalog(), script, .{
        .stop = &stop,
        .io = testing.io,
        .root = root,
        .takes_images = takes_images,
        .gate = gate,
    });
}

test "img{}: view single/multi PNG, GIF, and WebP with positional labels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const png_a = try test_make_png(arena, 20, 10, .{ 0x12, 0x34, 0x56, 0xFF }, null);
    const png_b = try test_make_png(arena, 30, 15, .{ 0xAA, 0xBB, 0xCC, 0xFF }, null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ref.png", .data = png_a });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "actual.png", .data = png_b });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dot.gif", .data = &MINIMAL_GIF });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.webp", .data = &MINIMAL_WEBP });

    const res = try run_img_script(arena, root,
        \\local v = img{paths={"ref.png", "actual.png"}, labels={"REF", "ACTUAL"}}
        \\local g = img{path="dot.gif", label="ANIM"}
        \\local w = img{path="shot.webp", label="RAW_WEBP"}
        \\return {v = v, g = g, w = w}
    , true, null);
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 4), res.images.len);
    try testing.expectEqualStrings("image/png", res.images[0].media_type);
    try testing.expectEqualStrings("REF", res.images[0].label);
    try testing.expectEqualStrings("image/png", res.images[1].media_type);
    try testing.expectEqualStrings("ACTUAL", res.images[1].label);
    try testing.expectEqualStrings("image/gif", res.images[2].media_type);
    try testing.expectEqualStrings("ANIM", res.images[2].label);
    try testing.expectEqualStrings("image/webp", res.images[3].media_type);
    try testing.expectEqualStrings("RAW_WEBP", res.images[3].label);
    try testing.expect(std.mem.find(u8, res.text, "[1] REF (ref.png, 20x10)") != null);
    try testing.expect(std.mem.find(u8, res.text, "[2] ACTUAL (actual.png, 30x15)") != null);
    try testing.expect(std.mem.find(u8, res.text, "[3] ANIM (dot.gif, 1x1)") != null);
    try testing.expect(std.mem.find(u8, res.text, "[4] RAW_WEBP (shot.webp, 16x8)") != null);

    // WebP pixel op gives a clean error (does not crash).
    const webp_err = try run_img_script(arena, root,
        \\local r = try(img{path="shot.webp", sample={{x=0, y=0}}})
        \\return {ok = r.ok, err = r.error}
    , true, null);
    try testing.expect(!webp_err.failed);
    try testing.expect(std.mem.find(u8, webp_err.text, "do not support image/webp") != null);
}

test "img{}: crop integer pixels and normalized 0..1 coordinates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const png = try test_make_png(arena, 40, 20, .{ 10, 20, 30, 255 }, .{
        .x = 20,
        .y = 10,
        .w = 20,
        .h = 10,
        .rgba = .{ 200, 100, 50, 255 },
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "grid.png", .data = png });

    const res = try run_img_script(arena, root,
        \\local c1 = img{path="grid.png", crop={x=0, y=0, w=10, h=10, label="TOP_LEFT"}}
        \\local c2 = img{path="grid.png", crops={{label="NORM_BR", x=0.5, y=0.5, w=0.5, h=0.5}}}
        \\return {c1 = c1, c2 = c2}
    , true, null);
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.images.len);
    try testing.expectEqualStrings("TOP_LEFT", res.images[0].label);
    try testing.expectEqualStrings("NORM_BR", res.images[1].label);
    try testing.expect(std.mem.find(u8, res.text, "@0,0 10x10") != null);
    try testing.expect(std.mem.find(u8, res.text, "@20,10 20x10") != null);
}

test "img{}: compare metrics, side_by_side, diff, both, identical, and size mismatch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const ref_png = try test_make_png(arena, 20, 20, .{ 10, 10, 10, 255 }, null);
    // 10x10 changed quadrant = 25% of 20x20 pixels.
    const act_png = try test_make_png(arena, 20, 20, .{ 10, 10, 10, 255 }, .{
        .x = 10,
        .y = 10,
        .w = 10,
        .h = 10,
        .rgba = .{ 210, 10, 10, 255 },
    });
    const big_png = try test_make_png(arena, 30, 25, .{ 10, 10, 10, 255 }, null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ref.png", .data = ref_png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "act.png", .data = act_png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.png", .data = big_png });

    // metrics mode: 0 vision tokens, exact diff_pct=25, changed_bbox=(10,10,10,10).
    const r_metrics = try run_img_script(arena, root,
        \\local m = img{compare={ref="ref.png", actual="act.png"}, mode="metrics", threshold=8}
        \\local same = img{compare={ref="ref.png", actual="ref.png"}, mode="metrics"}
        \\return {
        \\  diff_pct = m.diff_pct,
        \\  attached = m.attached,
        \\  bx = m.changed_bbox.x,
        \\  by = m.changed_bbox.y,
        \\  bw = m.changed_bbox.w,
        \\  bh = m.changed_bbox.h,
        \\  same_bbox_nil = (same.changed_bbox == nil),
        \\}
    , true, null);
    try testing.expect(!r_metrics.failed);
    try testing.expectEqual(@as(usize, 0), r_metrics.images.len);
    try testing.expect(std.mem.find(u8, r_metrics.text, "diff_pct: 25") != null);
    try testing.expect(std.mem.find(u8, r_metrics.text, "same_bbox_nil: true") != null);

    // both mode: 2 PNG images attached ([1] SIDE-BY-SIDE, [2] DIFF HEATMAP).
    const r_both = try run_img_script(arena, root,
        \\return {c = img{compare={ref="ref.png", actual="act.png"}, mode="both"}}
    , true, null);
    try testing.expect(!r_both.failed);
    try testing.expectEqual(@as(usize, 2), r_both.images.len);
    try testing.expect(std.mem.startsWith(u8, r_both.images[0].label, "SIDE-BY-SIDE"));
    try testing.expect(std.mem.startsWith(u8, r_both.images[1].label, "DIFF HEATMAP"));

    // side_by_side alone -> 1 image; diff alone -> 1 image.
    const r_sbs = try run_img_script(arena, root,
        \\return {c = img{compare={ref="ref.png", actual="act.png"}, mode="side_by_side"}}
    , true, null);
    try testing.expect(!r_sbs.failed);
    try testing.expectEqual(@as(usize, 1), r_sbs.images.len);
    try testing.expect(std.mem.startsWith(u8, r_sbs.images[0].label, "SIDE-BY-SIDE"));

    const r_diff = try run_img_script(arena, root,
        \\return {c = img{compare={ref="ref.png", actual="act.png"}, mode="diff"}}
    , true, null);
    try testing.expect(!r_diff.failed);
    try testing.expectEqual(@as(usize, 1), r_diff.images.len);
    try testing.expect(std.mem.startsWith(u8, r_diff.images[0].label, "DIFF HEATMAP"));

    // Size mismatch reports ref_size, actual_size, and states mismatch clearly.
    const r_sz = try run_img_script(arena, root,
        \\local c = img{compare={ref="ref.png", actual="big.png"}, mode="metrics"}
        \\return {rw = c.ref_size.w, aw = c.actual_size.w, ah = c.actual_size.h, txt = c.text}
    , true, null);
    try testing.expect(!r_sz.failed);
    try testing.expect(std.mem.find(u8, r_sz.text, "Size mismatch: ref=20x20 vs actual=30x25") != null);
}

test "img{}: sample eyedropper and exact palette default attach=false" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // 10x10 image: 75% #121112, 25% #ff8040 (5x5 top-right patch).
    const png = try test_make_png(arena, 10, 10, .{ 0x12, 0x11, 0x12, 0xFF }, .{
        .x = 5,
        .y = 0,
        .w = 5,
        .h = 5,
        .rgba = .{ 0xFF, 0x80, 0x40, 0xFF },
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ui.png", .data = png });

    const res = try run_img_script(arena, root,
        \\local s = img{path="ui.png", sample={{x=0, y=0}, {x=7, y=2}}}
        \\local p = img{path="ui.png", palette={x=0, y=0, w=10, h=10, top=2}}
        \\return {
        \\  s_attached = s.attached,
        \\  p_attached = p.attached,
        \\  h1 = s.samples[1].hex,
        \\  h2 = s.samples[2].hex,
        \\  r1 = s.samples[1].r,
        \\  top1_hex = p.palette[1].hex,
        \\  top1_pct = p.palette[1].pct,
        \\  top2_hex = p.palette[2].hex,
        \\  top2_pct = p.palette[2].pct,
        \\}
    , true, null);
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 0), res.images.len);
    try testing.expect(std.mem.find(u8, res.text, "h1: \"#121112\"") != null or std.mem.find(u8, res.text, "h1: #121112") != null);
    try testing.expect(std.mem.find(u8, res.text, "#ff8040") != null);
    try testing.expect(std.mem.find(u8, res.text, "top1_pct: 75") != null);
    try testing.expect(std.mem.find(u8, res.text, "top2_pct: 25") != null);
}

test "img{}: policy gate refusal, IMAGES_MAX cap, closed-world validation, and text-only fallback" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const png = try test_make_png(arena, 8, 8, .{ 0x22, 0x33, 0x44, 0xFF }, null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.png", .data = png });

    // 1. Policy gate refusal blocks read before touching disk.
    const DenyGate = struct {
        fn check(
            _: *anyopaque,
            _: Allocator,
            tool: []const u8,
            _: []const u8,
            _: u32,
        ) Allocator.Error!codemode.GateCheck {
            if (std.mem.eql(u8, tool, "read")) {
                return .{ .refused = "policy denied image read" };
            }
            return .{};
        }
    };
    var dummy: u8 = 0;
    const gate: codemode.Gate = .{ .context = &dummy, .check = DenyGate.check };
    const r_denied = try run_img_script(arena, root,
        \\return img{path="a.png"}
    , true, gate);
    try testing.expect(r_denied.failed);
    try testing.expect(std.mem.find(u8, r_denied.text, "policy denied image read") != null);
    try testing.expectEqual(@as(usize, 0), r_denied.images.len);

    // 2. IMAGES_MAX (6) enforcement: 7th image fails cleanly.
    const r_max = try run_img_script(arena, root,
        \\return img{paths={"a.png","a.png","a.png","a.png","a.png","a.png","a.png"}}
    , true, null);
    try testing.expect(r_max.failed);
    try testing.expect(std.mem.find(u8, r_max.text, "exceed limit of 6 images") != null);

    // 3. Closed-world static check (schema_check) catches unknown field and invalid mode.
    const r_bad_field = try run_img_script(arena, root,
        \\return img{path="a.png", bogus=123}
    , true, null);
    try testing.expect(r_bad_field.failed);
    try testing.expect(std.mem.find(u8, r_bad_field.text, "unknown field \"bogus\"") != null);

    const r_bad_mode = try run_img_script(arena, root,
        \\return img{compare={ref="a.png", actual="a.png"}, mode="invalid_mode"}
    , true, null);
    try testing.expect(r_bad_mode.failed);
    try testing.expect(std.mem.find(u8, r_bad_mode.text, "invalid mode \"invalid_mode\"") != null);

    // 4. Text-only model (takes_images=false): never fails, attached=0, notice + metrics intact.
    const r_text_only = try run_img_script(arena, root,
        \\local v = img{path="a.png", label="REF"}
        \\local c = img{compare={ref="a.png", actual="a.png"}, mode="both"}
        \\return {v_att = v.attached, v_w = v.images[1].width, c_att = c.attached, v_txt = v.text}
    , false, null);
    try testing.expect(!r_text_only.failed);
    try testing.expectEqual(@as(usize, 0), r_text_only.images.len);
    try testing.expect(std.mem.find(u8, r_text_only.text, "does not accept images") != null);
    try testing.expect(std.mem.find(u8, r_text_only.text, "v_w: 8") != null);

    // 5. signature("img"), contract("img"), help("img") all resolve cleanly.
    const r_disc = try run_img_script(arena, root,
        \\return {sig = signature("img"), con = contract("img"), h = help("img")}
    , true, null);
    try testing.expect(!r_disc.failed);
    try testing.expect(std.mem.find(u8, r_disc.text, "side_by_side") != null);
}

test "img{}: 12 MiB total base64 payload cap enforced" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const b64_one = std.base64.standard.Encoder.calcSize(3_500_000);
    try testing.expect(b64_one * 2 <= TOTAL_BASE64_MAX);
    try testing.expect(b64_one * 3 > TOTAL_BASE64_MAX);

    // Exercise the real codemode path using 3 large WebP files (~3.5 MiB each).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const big_webp = try arena.alloc(u8, 3_500_000);
    @memset(big_webp, 0x55);
    @memcpy(big_webp[0..MINIMAL_WEBP.len], &MINIMAL_WEBP);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.webp", .data = big_webp });

    const r_cap = try run_img_script(arena, root,
        \\return img{paths={"big.webp", "big.webp", "big.webp"}}
    , true, null);
    try testing.expect(r_cap.failed);
    try testing.expect(std.mem.find(u8, r_cap.text, "12 MiB cap") != null);
    try testing.expectEqual(@as(usize, 0), r_cap.images.len);
}

test "img{}: extreme float bounds clamp safely and failed calls roll back partial attachments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Direct resolve_rect handles huge finite floats without float-to-int overflow.
    const clamped = resolve_rect(.{ .x = 1e20, .y = 1e308, .w = 1e20, .h = 1e308 }, 16, 12);
    try testing.expectEqual(PixelRect{ .x = 15, .y = 11, .w = 1, .h = 1 }, clamped);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const png = try test_make_png(arena, 8, 8, .{ 0x11, 0x22, 0x33, 0xFF }, null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.png", .data = png });

    // 2. Lua crop with huge coordinates clamps cleanly; sample with 2^63 float fails cleanly (no panic).
    const r_bounds = try run_img_script(arena, root,
        \\local c = img{path="a.png", crop={x=1e20, y=0, w=1e20, h=10}, attach=false}
        \\local bad = try(img{path="a.png", sample={{x=9223372036854775808.0, y=0}}})
        \\return {cw = c.images[1].width, ch = c.images[1].height, bad_ok = bad.ok, bad_err = bad.error}
    , true, null);
    try testing.expect(!r_bounds.failed);
    try testing.expectEqual(@as(usize, 0), r_bounds.images.len);
    try testing.expect(std.mem.find(u8, r_bounds.text, "cw: 1") != null);
    try testing.expect(std.mem.find(u8, r_bounds.text, "ch: 8") != null);
    try testing.expect(std.mem.find(u8, r_bounds.text, "bad_ok: false") != null);
    try testing.expect(std.mem.find(u8, r_bounds.text, "integer out of range") != null);

    // 3. Partial attachment rollback across view, inspect, and compare when caught with try().
    const r_rollback = try run_img_script(arena, root,
        \\local ok1 = img{path="a.png", label="KEEP"}
        \\local bad_view = try(img{paths={"a.png", "missing.png"}})
        \\local bad_sample = try(img{path="a.png", sample={{x=99, y=99}}, attach=true})
        \\local fill = img{paths={"a.png", "a.png", "a.png", "a.png"}}
        \\local bad_cmp = try(img{compare={ref="a.png", actual="a.png"}, mode="both"})
        \\local ok6 = img{path="a.png", label="SIXTH"}
        \\return {
        \\  ok1 = ok1.attached,
        \\  bv = bad_view.ok,
        \\  bs = bad_sample.ok,
        \\  fill = fill.attached,
        \\  bc = bad_cmp.ok,
        \\  ok6 = ok6.attached,
        \\}
    , true, null);
    try testing.expect(!r_rollback.failed);
    try testing.expectEqual(@as(usize, 6), r_rollback.images.len);
    try testing.expectEqualStrings("KEEP", r_rollback.images[0].label);
    try testing.expectEqualStrings("SIXTH", r_rollback.images[5].label);
    try testing.expect(std.mem.find(u8, r_rollback.text, "bv: false") != null);
    try testing.expect(std.mem.find(u8, r_rollback.text, "bs: false") != null);
    try testing.expect(std.mem.find(u8, r_rollback.text, "bc: false") != null);
}
test "img{}: backend max_image_bytes fits large PNGs into <=9KB JPEG/tiled blocks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // Build a high-entropy 640x400 RGBA image whose lossless PNG is well above 9_000 bytes.
    const w: u32 = 640;
    const h: u32 = 400;
    const rgba = try arena.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rand = prng.random();
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const off = (@as(usize, y) * @as(usize, w) + @as(usize, x)) * 4;
            rgba[off + 0] = @intCast((x * 3 + y * 5 + rand.int(u8)) & 0xFF);
            rgba[off + 1] = @intCast((x * 7 + y * 2 + rand.int(u8)) & 0xFF);
            rgba[off + 2] = @intCast((x * 11 + y * 13 + rand.int(u8)) & 0xFF);
            rgba[off + 3] = 255;
        }
    }
    const big_png = (try encode_png(arena, rgba, w, h)).?;
    try testing.expect(big_png.len > 50_000);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noisy.png", .data = big_png });

    const small_png = try test_make_png(arena, 16, 16, .{ 0xAA, 0x55, 0x22, 0xFF }, null);
    try testing.expect(small_png.len < 9_000);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tiny.png", .data = small_png });

    // Under Antigravity's 9_000-byte per-block cap:
    // 1. Small PNG stays lossless PNG in 1 block.
    // 2. Large noisy PNG splits into <=6 tiles, every decoded block <= 9_000 bytes.
    const guard = codemode.ImageBudgetGuard.enter(9_000);
    defer guard.exit();

    const r_small = try run_img_script(arena, root,
        \\return img{path="tiny.png"}
    , true, null);
    try testing.expect(!r_small.failed);
    try testing.expectEqual(@as(usize, 1), r_small.images.len);
    try testing.expectEqualStrings("image/png", r_small.images[0].media_type);

    const r_big = try run_img_script(arena, root,
        \\return img{path="noisy.png", label="NOISY"}
    , true, null);
    try testing.expect(!r_big.failed);
    try testing.expect(r_big.images.len >= 2 and r_big.images.len <= IMAGES_MAX);
    const dec = std.base64.standard.Decoder;
    for (r_big.images) |attached_img| {
        const raw_len = try dec.calcSizeForSlice(attached_img.data);
        try testing.expect(raw_len > 0 and raw_len <= 9_000);
        try testing.expect(
            std.mem.eql(u8, attached_img.media_type, "image/jpeg") or
                std.mem.eql(u8, attached_img.media_type, "image/png"),
        );
        try testing.expect(std.mem.find(u8, attached_img.label, "[tile ") != null);
    }

    // 3. Compare mode="both" respects both IMAGES_MAX and the 9_000-byte per-block cap.
    const r_cmp = try run_img_script(arena, root,
        \\return img{compare={ref="noisy.png", actual="noisy.png"}, mode="both"}
    , true, null);
    try testing.expect(!r_cmp.failed);
    try testing.expect(r_cmp.images.len >= 2 and r_cmp.images.len <= IMAGES_MAX);
    for (r_cmp.images) |attached_img| {
        const raw_len = try dec.calcSizeForSlice(attached_img.data);
        try testing.expect(raw_len > 0 and raw_len <= 9_000);
    }
}

test "img{}: top-level width/height, palette=N shorthand, crop+palette/sample, and tile control" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // 40x20 image: left half #102030, right half #aa5522.
    const split_png = try test_make_png(arena, 40, 20, .{ 0x10, 0x20, 0x30, 0xFF }, .{
        .x = 20,
        .y = 0,
        .w = 20,
        .h = 20,
        .rgba = .{ 0xAA, 0x55, 0x22, 0xFF },
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "split.png", .data = split_png });

    // 1. Single-image view (attach=false and attach=true) exposes top-level width/height.
    // 2. palette = N shorthand returns top-N colors.
    // 3. crop + palette (no rect) scopes palette to the crop region; crop + sample also works.
    const r_erg = try run_img_script(arena, root,
        \\local meta = img{path="split.png", attach=false}
        \\local pal_n = img{path="split.png", palette=1}
        \\local combo = img{
        \\  path="split.png",
        \\  crop={x=20, y=0, w=20, h=20, label="RIGHT"},
        \\  palette=2,
        \\  sample={{x=5, y=5}, {x=25, y=5}},
        \\}
        \\local combo_noatt = img{
        \\  path="split.png",
        \\  crop={x=0, y=0, w=20, h=20},
        \\  palette=2,
        \\  attach=false,
        \\}
        \\return {
        \\  mw = meta.width,
        \\  mh = meta.height,
        \\  pal_n_len = #pal_n.palette,
        \\  combo_att = combo.attached,
        \\  combo_w = combo.width,
        \\  combo_h = combo.height,
        \\  combo_pal_len = #combo.palette,
        \\  combo_pal_hex = combo.palette[1].hex,
        \\  combo_s1 = combo.samples[1].hex,
        \\  combo_s2 = combo.samples[2].hex,
        \\  noatt = combo_noatt.attached,
        \\  noatt_hex = combo_noatt.palette[1].hex,
        \\}
    , true, null);
    try testing.expect(!r_erg.failed);
    try testing.expectEqual(@as(usize, 1), r_erg.images.len);
    try testing.expectEqualStrings("RIGHT", r_erg.images[0].label);
    try testing.expect(std.mem.find(u8, r_erg.text, "mw: 40") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "mh: 20") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "pal_n_len: 1") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_att: 1") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_w: 40") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_h: 20") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_pal_len: 1") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_pal_hex: \"#aa5522\"") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_s1: \"#102030\"") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "combo_s2: \"#aa5522\"") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "noatt: 0") != null);
    try testing.expect(std.mem.find(u8, r_erg.text, "noatt_hex: \"#102030\"") != null);

    // 4. tile=false forces 1 block under 9KB cap; tile=2 caps at 2 blocks so multiple calls fit.
    const w: u32 = 640;
    const h: u32 = 400;
    const rgba = try arena.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    var prng = std.Random.DefaultPrng.init(0x1337c0de);
    const rand = prng.random();
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const off = (@as(usize, y) * @as(usize, w) + @as(usize, x)) * 4;
            rgba[off + 0] = @intCast((x * 5 + y * 3 + rand.int(u8)) & 0xFF);
            rgba[off + 1] = @intCast((x * 2 + y * 7 + rand.int(u8)) & 0xFF);
            rgba[off + 2] = @intCast((x * 13 + y * 11 + rand.int(u8)) & 0xFF);
            rgba[off + 3] = 255;
        }
    }
    const noisy_png = (try encode_png(arena, rgba, w, h)).?;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noisy.png", .data = noisy_png });

    const guard = codemode.ImageBudgetGuard.enter(9_000);
    defer guard.exit();

    const r_tile = try run_img_script(arena, root,
        \\local a = img{path="noisy.png", crop={x=0, y=0, w=640, h=200, label="TOP"}, tile=false}
        \\local b = img{path="noisy.png", crop={x=0, y=200, w=640, h=200, label="BOT"}, tile=2}
        \\return {a_att = a.attached, b_att = b.attached, aw = a.width, ah = a.height}
    , true, null);
    try testing.expect(!r_tile.failed);
    try testing.expectEqual(@as(usize, 3), r_tile.images.len);
    try testing.expectEqualStrings("TOP", r_tile.images[0].label);
    try testing.expect(std.mem.find(u8, r_tile.text, "a_att: 1") != null);
    try testing.expect(std.mem.find(u8, r_tile.text, "b_att: 2") != null);
    try testing.expect(std.mem.find(u8, r_tile.text, "aw: 640") != null);
    try testing.expect(std.mem.find(u8, r_tile.text, "ah: 400") != null);
    const dec = std.base64.standard.Decoder;
    for (r_tile.images) |attached_img| {
        const raw_len = try dec.calcSizeForSlice(attached_img.data);
        try testing.expect(raw_len > 0 and raw_len <= 9_000);
    }
}
test "img{}: sample tuple shorthand, WCAG contrast, compare ROI crop, and changed_regions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // Build a 128x128 reference PNG (dark bg #121112) and an actual PNG with 2 disjoint changed boxes:
    // box A (top-left): (8, 8, 24x16) white #ffffff -> 384 px
    // box B (bottom-right): (96, 96, 16x16) pink #d499b9 -> 256 px
    const w: u32 = 128;
    const h: u32 = 128;
    const ref_rgba = try arena.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    const act_rgba = try arena.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    var py: u32 = 0;
    while (py < h) : (py += 1) {
        var px: u32 = 0;
        while (px < w) : (px += 1) {
            const off = (@as(usize, py) * @as(usize, w) + @as(usize, px)) * 4;
            ref_rgba[off + 0] = 0x12;
            ref_rgba[off + 1] = 0x11;
            ref_rgba[off + 2] = 0x12;
            ref_rgba[off + 3] = 0xFF;

            var r: u8 = 0x12;
            var g: u8 = 0x11;
            var b: u8 = 0x12;
            if (px >= 8 and px < 32 and py >= 8 and py < 24) {
                r = 0xFF;
                g = 0xFF;
                b = 0xFF;
            } else if (px >= 96 and px < 112 and py >= 96 and py < 112) {
                r = 0xD4;
                g = 0x99;
                b = 0xB9;
            }
            act_rgba[off + 0] = r;
            act_rgba[off + 1] = g;
            act_rgba[off + 2] = b;
            act_rgba[off + 3] = 0xFF;
        }
    }
    const ref_png = (try encode_png(arena, ref_rgba, w, h)).?;
    const act_png = (try encode_png(arena, act_rgba, w, h)).?;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ref.png", .data = ref_png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "act.png", .data = act_png });

    const r = try run_img_script(arena, root,
        \\local s = img{path="act.png", sample={{10, 10}, {x=100, y=100}}}
        \\local c_single = img{path="act.png", contrast={fg={10, 10}, bg={0, 0}, label="white-on-dark"}}
        \\local c_list = img{path="act.png", contrast={
        \\  {fg={x=10, y=10}, bg={x=100, y=100}, label="white-on-pink"},
        \\  {fg={10, 10}, bg={0, 0}},
        \\}}
        \\local cmp_full = img{compare={ref="ref.png", actual="act.png"}, mode="metrics"}
        \\local cmp_clean = img{compare={ref="ref.png", actual="act.png"}, crop={x=40, y=40, w=40, h=40}, mode="metrics"}
        \\local cmp_roi = img{compare={ref="ref.png", actual="act.png", ref_crop={x=0, y=0, w=40, h=40}, actual_crop={x=0, y=0, w=40, h=40}}, mode="metrics"}
        \\local bad_mix = try(img{path="act.png", sample={{10, y=10}}})
        \\return {
        \\  s1 = s.samples[1].hex,
        \\  s2 = s.samples[2].hex,
        \\  cs_att = c_single.attached,
        \\  cs_aa = c_single.contrast[1].aa,
        \\  cs_aaa = c_single.contrast[1].aaa,
        \\  cl_aa1 = c_list.contrast[1].aa,
        \\  cl_aa2 = c_list.contrast[2].aa,
        \\  reg_n = #cmp_full.changed_regions,
        \\  reg1_x = cmp_full.changed_regions[1].x,
        \\  reg1_w = cmp_full.changed_regions[1].w,
        \\  reg1_px = cmp_full.changed_regions[1].pixels,
        \\  reg2_x = cmp_full.changed_regions[2].x,
        \\  reg2_px = cmp_full.changed_regions[2].pixels,
        \\  clean_pct = cmp_clean.diff_pct,
        \\  roi_rw = cmp_roi.ref_size.w,
        \\  roi_reg_n = #cmp_roi.changed_regions,
        \\  bad_ok = bad_mix.ok,
        \\}
    , true, null);
    try testing.expect(!r.failed);
    try testing.expectEqual(@as(usize, 0), r.images.len);
    try testing.expect(std.mem.find(u8, r.text, "s1: \"#ffffff\"") != null);
    try testing.expect(std.mem.find(u8, r.text, "s2: \"#d499b9\"") != null);
    try testing.expect(std.mem.find(u8, r.text, "cs_att: 0") != null);
    try testing.expect(std.mem.find(u8, r.text, "cs_aa: true") != null);
    try testing.expect(std.mem.find(u8, r.text, "cs_aaa: true") != null);
    try testing.expect(std.mem.find(u8, r.text, "cl_aa1: false") != null);
    try testing.expect(std.mem.find(u8, r.text, "cl_aa2: true") != null);
    try testing.expect(std.mem.find(u8, r.text, "reg_n: 2") != null);
    try testing.expect(std.mem.find(u8, r.text, "reg1_x: 8") != null);
    try testing.expect(std.mem.find(u8, r.text, "reg1_w: 24") != null);
    try testing.expect(std.mem.find(u8, r.text, "reg1_px: 384") != null);
    try testing.expect(std.mem.find(u8, r.text, "reg2_x: 96") != null);
    try testing.expect(std.mem.find(u8, r.text, "reg2_px: 256") != null);
    try testing.expect(std.mem.find(u8, r.text, "clean_pct: 0") != null);
    try testing.expect(std.mem.find(u8, r.text, "roi_rw: 40") != null);
    try testing.expect(std.mem.find(u8, r.text, "roi_reg_n: 1") != null);
    try testing.expect(std.mem.find(u8, r.text, "bad_ok: false") != null);

    // Multi-path orig_width/orig_height + multi-pair contrast ';' separator + alpha compositing.
    const r_extra = try run_img_script(arena, root,
        \\local mp = img{paths={"ref.png", "act.png"}, attach=false}
        \\local cl = img{path="act.png", contrast={{fg={10, 10}, bg={0, 0}, label="a"}, {fg={100, 100}, bg={0, 0}, label="b"}}}
        \\return {ow = mp.images[1].orig_width, oh = mp.images[1].orig_height, sep = cl.text:find(";", 1, true) ~= nil}
    , true, null);
    try testing.expect(!r_extra.failed);
    try testing.expect(std.mem.find(u8, r_extra.text, "ow: 128") != null);
    try testing.expect(std.mem.find(u8, r_extra.text, "oh: 128") != null);
    try testing.expect(std.mem.find(u8, r_extra.text, "sep: true") != null);

    // Direct WCAG ratio sanity: black vs white == 21.0, and 50% alpha white over black composites to mid-gray.
    const bw = wcag_contrast_ratio(0, 0, 0, 255, 255, 255);
    try testing.expectApproxEqAbs(@as(f64, 21.0), bw, 0.01);
    const half_w = composite_over(255, 0, 128);
    try testing.expectEqual(@as(u8, 128), half_w);
    const semi_ratio = wcag_contrast_ratio(half_w, half_w, half_w, 0, 0, 0);
    try testing.expect(semi_ratio > 5.0 and semi_ratio < 6.0);
}
