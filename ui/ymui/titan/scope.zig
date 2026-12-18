//! Scoped overrides and the frame-pinned theme registry.
//!
//! `OverrideStack` is a fixed array of frames; each push copies its parent and applies the
//! override, so every read (density, size, variant, text style, disabled, provider) is one
//! look at the top frame. Design-system values live in slots tagged with the design-system
//! type id, so two design systems in one tree never read each other's variant or theme.
//!
//! `ThemeRegistry` keeps `THEME_SLOTS_BUILT` compiled themes. A slot used in the current frame is
//! pinned: the least-recently-used choice never takes it, so a theme read in this frame stays
//! valid until the frame ends.

const std = @import("std");
const tokens = @import("tokens/tokens.zig");
const state = @import("state.zig");
const recipe = @import("recipe.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const MAX_OVERRIDE_DEPTH: u32 = 32;
pub const MAX_PROVIDERS: u32 = 16;
pub const MAX_DS_SLOTS: u32 = 4;
pub const THEME_SLOTS_BUILT: u32 = 8;

pub const Error = error{ OverrideStackFull, ProviderStackFull, DesignSystemSlotsFull };

pub const TextStyleOverride = struct {
    color: ?tokens.ColorRole = null,
    literal: ?tokens.Rgba = null,
    role: ?tokens.TypeRole = null,
    weight: ?tokens.FontWeight = null,
    decor: ?tokens.TextDecor = null,
    opacity: ?f32 = null,

    pub fn merge(base: TextStyleOverride, top: TextStyleOverride) TextStyleOverride {
        var out = base;
        inline for (@typeInfo(TextStyleOverride).@"struct".field_names) |name| {
            if (@field(top, name)) |v| @field(out, name) = v;
        }
        return out;
    }
};

/// Values that belong to one design system: its theme slot and its default variant index.
pub const DsOverride = struct {
    ds_id: state.TypeId,
    theme_slot: ?u8 = null,
    default_variant: ?u16 = null,
};

pub const Override = struct {
    density: ?tokens.Density = null,
    default_size: ?tokens.ControlSize = null,
    disabled: ?bool = null,
    text_style: TextStyleOverride = .{},
    ds: ?DsOverride = null,
};

pub const ScopeFrame = struct {
    density: tokens.Density = .default,
    default_size: ?tokens.ControlSize = null,
    disabled: bool = false,
    text_style: TextStyleOverride = .{},
    ds: [MAX_DS_SLOTS]DsOverride = undefined,
    ds_len: u8 = 0,
    provider_len: u8 = 0,

    fn ds_slot(frame: *const ScopeFrame, ds_id: state.TypeId) ?*const DsOverride {
        for (frame.ds[0..frame.ds_len]) |*slot| {
            if (slot.ds_id == ds_id) return slot;
        }
        return null;
    }
};

pub const Guard = struct { depth: u8 };
pub const ProviderGuard = struct { len: u8 };

const Provider = struct {
    type_id: state.TypeId,
    /// Borrowed for the scope between `push_provider` and `pop_provider`.
    ptr: *const anyopaque,
};

pub const OverrideStack = struct {
    frames: [MAX_OVERRIDE_DEPTH + 1]ScopeFrame = undefined,
    depth: u8 = 0,
    providers: [MAX_PROVIDERS]Provider = undefined,
    provider_len: u8 = 0,

    pub fn init(root: ScopeFrame) OverrideStack {
        var stack: OverrideStack = .{};
        stack.frames[0] = root;
        stack.frames[0].ds_len = 0;
        stack.frames[0].provider_len = 0;
        return stack;
    }

    /// Clears every scope at the start of a frame; the root frame stays.
    pub fn reset(stack: *OverrideStack) void {
        stack.depth = 0;
        stack.provider_len = 0;
    }

    pub fn top(stack: *const OverrideStack) *const ScopeFrame {
        return &stack.frames[stack.depth];
    }

    pub fn push(stack: *OverrideStack, override: Override) Error!Guard {
        if (stack.depth >= MAX_OVERRIDE_DEPTH) return error.OverrideStackFull;
        const parent = stack.frames[stack.depth];
        var frame = parent;
        if (override.density) |v| frame.density = v;
        if (override.default_size) |v| frame.default_size = v;
        if (override.disabled) |v| frame.disabled = parent.disabled or v;
        frame.text_style = parent.text_style.merge(override.text_style);
        frame.provider_len = stack.provider_len;
        if (override.ds) |ds| {
            const index = for (frame.ds[0..frame.ds_len], 0..) |slot, i| {
                if (slot.ds_id == ds.ds_id) break i;
            } else blk: {
                if (frame.ds_len >= MAX_DS_SLOTS) return error.DesignSystemSlotsFull;
                frame.ds[frame.ds_len] = .{ .ds_id = ds.ds_id };
                frame.ds_len += 1;
                break :blk frame.ds_len - 1;
            };
            if (ds.theme_slot) |v| frame.ds[index].theme_slot = v;
            if (ds.default_variant) |v| frame.ds[index].default_variant = v;
        }
        stack.depth += 1;
        stack.frames[stack.depth] = frame;
        return .{ .depth = stack.depth };
    }

    pub fn pop(stack: *OverrideStack, guard: Guard) void {
        assert(guard.depth == stack.depth);
        assert(stack.depth > 0);
        stack.depth -= 1;
    }

    pub fn density(stack: *const OverrideStack) tokens.Density {
        return stack.top().density;
    }

    pub fn default_size(stack: *const OverrideStack) ?tokens.ControlSize {
        return stack.top().default_size;
    }

    pub fn disabled(stack: *const OverrideStack) bool {
        return stack.top().disabled;
    }

    pub fn text_style(stack: *const OverrideStack) TextStyleOverride {
        return stack.top().text_style;
    }

    pub fn theme_slot(stack: *const OverrideStack, ds_id: state.TypeId) ?u8 {
        const slot = stack.top().ds_slot(ds_id) orelse return null;
        return slot.theme_slot;
    }

    pub fn default_variant(stack: *const OverrideStack, ds_id: state.TypeId) ?u16 {
        const slot = stack.top().ds_slot(ds_id) orelse return null;
        return slot.default_variant;
    }

    pub fn push_provider(
        stack: *OverrideStack,
        comptime T: type,
        ptr: *const T,
    ) Error!ProviderGuard {
        if (stack.provider_len >= MAX_PROVIDERS) return error.ProviderStackFull;
        stack.providers[stack.provider_len] = .{ .type_id = state.type_id(T), .ptr = ptr };
        stack.provider_len += 1;
        return .{ .len = stack.provider_len };
    }

    pub fn pop_provider(stack: *OverrideStack, guard: ProviderGuard) void {
        assert(guard.len == stack.provider_len);
        stack.provider_len -= 1;
    }

    /// The innermost provider of type `T`, or null.
    pub fn get_provider(stack: *const OverrideStack, comptime T: type) ?*const T {
        const wanted = state.type_id(T);
        var i: u8 = stack.provider_len;
        while (i > 0) {
            i -= 1;
            if (stack.providers[i].type_id == wanted) {
                return @ptrCast(@alignCast(stack.providers[i].ptr));
            }
        }
        return null;
    }
};

/// A cache of `THEME_SLOTS_BUILT` compiled themes of type `Theme`, made from `Source`.
/// `Theme.compile_into(theme: *Theme, source: *const Source, env: tokens.ThemeEnv)` fills one.
pub fn ThemeRegistry(comptime Theme: type, comptime Source: type) type {
    return struct {
        slots: *[THEME_SLOTS_BUILT]Slot,
        frame: u64,

        const Registry = @This();
        pub const CompileError = Theme.CompileError;
        pub const AcquireError = CompileError || error{ThemeCacheFull};

        pub const Key = struct {
            source_id: u32,
            source_version: u32,
            env: tokens.ThemeEnv,

            fn eql(a: Key, b: Key) bool {
                return a.source_id == b.source_id and
                    a.source_version == b.source_version and
                    a.env.eql(b.env);
            }
        };

        pub const Slot = struct {
            theme: Theme,
            key: Key,
            valid: bool,
            pinned_frame: u64,
            last_used: u64,
        };

        pub fn init(gpa: Allocator) Allocator.Error!Registry {
            const slots = try gpa.create([THEME_SLOTS_BUILT]Slot);
            for (slots) |*slot| {
                slot.valid = false;
                slot.pinned_frame = 0;
                slot.last_used = 0;
            }
            return .{ .slots = slots, .frame = 1 };
        }

        pub fn deinit(registry: *Registry, gpa: Allocator) void {
            gpa.destroy(registry.slots);
            registry.* = undefined;
        }

        /// Starts a frame: the pins of the last frame end.
        pub fn begin_frame(registry: *Registry) void {
            registry.frame += 1;
        }

        /// The slot of the theme for (`source`, `env`), compiled on a miss, and pinned for the
        /// frame.
        pub fn acquire(
            registry: *Registry,
            source: *const Source,
            key: Key,
            metrics: *recipe.RecipeMetrics,
        ) AcquireError!u8 {
            for (registry.slots, 0..) |*slot, i| {
                if (slot.valid and slot.key.eql(key)) {
                    slot.pinned_frame = registry.frame;
                    slot.last_used = registry.frame;
                    return @intCast(i);
                }
            }
            var victim: ?u8 = null;
            for (registry.slots, 0..) |*slot, i| {
                if (!slot.valid) {
                    victim = @intCast(i);
                    break;
                }
                if (slot.pinned_frame == registry.frame) continue;
                const older = victim == null or slot.last_used < registry.slots[victim.?].last_used;
                if (older) victim = @intCast(i);
            }
            const index = victim orelse {
                metrics.theme_cache_overflow += 1;
                return error.ThemeCacheFull;
            };
            const slot = &registry.slots[index];
            slot.valid = false;
            try Theme.compile_into(&slot.theme, source, key.env);
            slot.key = key;
            slot.valid = true;
            slot.pinned_frame = registry.frame;
            slot.last_used = registry.frame;
            metrics.theme_compiles += 1;
            return index;
        }

        pub fn get(registry: *const Registry, index: u8) *const Theme {
            assert(index < THEME_SLOTS_BUILT);
            assert(registry.slots[index].valid);
            return &registry.slots[index].theme;
        }

        pub fn is_pinned(registry: *const Registry, index: u8) bool {
            return registry.slots[index].pinned_frame == registry.frame;
        }
    };
}

test "titan: override stack reads the top frame and keeps design systems apart" {
    const DsA = struct {};
    const DsB = struct {};
    var stack: OverrideStack = .init(.{});
    const outer = try stack.push(.{
        .density = .compact,
        .ds = .{ .ds_id = state.type_id(DsA), .default_variant = 2 },
    });
    const inner = try stack.push(.{
        .disabled = true,
        .ds = .{ .ds_id = state.type_id(DsB), .default_variant = 5 },
    });
    try std.testing.expectEqual(tokens.Density.compact, stack.density());
    try std.testing.expect(stack.disabled());
    try std.testing.expectEqual(2, stack.default_variant(state.type_id(DsA)).?);
    try std.testing.expectEqual(5, stack.default_variant(state.type_id(DsB)).?);
    stack.pop(inner);
    try std.testing.expect(!stack.disabled());
    try std.testing.expectEqual(null, stack.default_variant(state.type_id(DsB)));
    stack.pop(outer);
    try std.testing.expectEqual(tokens.Density.default, stack.density());
}

test "titan: override stack providers and limits" {
    const Locale = struct { code: u16 };
    var stack: OverrideStack = .init(.{});
    try std.testing.expectEqual(null, stack.get_provider(Locale));
    const outer_value: Locale = .{ .code = 1 };
    const inner_value: Locale = .{ .code = 2 };
    const g1 = try stack.push_provider(Locale, &outer_value);
    const g2 = try stack.push_provider(Locale, &inner_value);
    try std.testing.expectEqual(2, stack.get_provider(Locale).?.code);
    stack.pop_provider(g2);
    try std.testing.expectEqual(1, stack.get_provider(Locale).?.code);
    stack.pop_provider(g1);
    var guards: [MAX_OVERRIDE_DEPTH]Guard = undefined;
    for (&guards) |*g| g.* = try stack.push(.{});
    try std.testing.expectError(error.OverrideStackFull, stack.push(.{}));
}

const TestTheme = struct {
    value: u32,
    pub const CompileError = error{};
    pub fn compile_into(
        theme: *TestTheme,
        source: *const u32,
        env: tokens.ThemeEnv,
    ) CompileError!void {
        theme.value = source.* + @backingInt(env.mode);
    }
};

test "titan: theme registry pins slots used in the frame" {
    const Registry = ThemeRegistry(TestTheme, u32);
    var registry: Registry = try .init(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);
    var metrics: recipe.RecipeMetrics = .{};
    const source: u32 = 10;
    registry.begin_frame();
    var held: [THEME_SLOTS_BUILT]u8 = undefined;
    for (&held, 0..) |*h, i| {
        h.* = try registry.acquire(
            &source,
            .{ .source_id = @intCast(i), .source_version = 0, .env = .{} },
            &metrics,
        );
    }
    try std.testing.expectEqual(THEME_SLOTS_BUILT, metrics.theme_compiles);
    // Every slot is pinned in this frame: a ninth theme may not evict one.
    try std.testing.expectError(
        error.ThemeCacheFull,
        registry.acquire(&source, .{ .source_id = 99, .source_version = 0, .env = .{} }, &metrics),
    );
    try std.testing.expectEqual(1, metrics.theme_cache_overflow);
    // A hit compiles nothing.
    _ = try registry.acquire(
        &source,
        .{ .source_id = 0, .source_version = 0, .env = .{} },
        &metrics,
    );
    try std.testing.expectEqual(THEME_SLOTS_BUILT, metrics.theme_compiles);
    registry.begin_frame();
    const fresh = try registry.acquire(
        &source,
        .{ .source_id = 99, .source_version = 0, .env = .{} },
        &metrics,
    );
    try std.testing.expect(registry.is_pinned(fresh));
    try std.testing.expectEqual(10, registry.get(fresh).value);
}
