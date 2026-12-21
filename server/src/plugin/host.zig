//! The plugins of one working tree: install, trust, enable, discovery, reload and calls.
//!
//! New native packages live in `<state>/plugins/native/<id>/`. Flat packages still load.
//! Install copies a package and runs none of its code. The user's `plugins.db` (consent.zig)
//! keys it by the working-tree root and the plugin id. Trust names the fingerprint of the
//! installed content (the manifest, the entry and the modules); enable needs the trust of the
//! current content. Only trusted and enabled server plugins load.
//!
//! A reload loads, registers and publishes every selected plugin as one set: when one step
//! fails, the old set and its loaded plugins stay. Inspect and disable run no plugin code.

const Host = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const consent = @import("consent.zig");
const manifest_module = @import("manifest.zig");
const Package = @import("package.zig");
const Registry = @import("registry.zig");
const descriptor_module = @import("descriptor.zig");
const Plugin = @import("invoke.zig");
const LuaPlugin = @import("lua_plugin.zig");
const NativePlugin = @import("native_plugin.zig");
const service_module = @import("service.zig");
const Outcome = Plugin.Outcome;
const provider_hook = @import("provider_hook.zig");

gpa: Allocator,
io: Io,
plugins_dir: []u8,
store_path: [:0]u8,
root: []u8,
/// The harness a Lua plugin's `ymir.call` reaches; null: the call is refused.
harness: ?LuaPlugin.Harness = null,
services: ?service_module.Services,
registry: Registry,
/// The loaded packages of the published set, in plugin id order. The slice never moves
/// while it is published: a reload makes a new one.
active: []Package = &.{},
/// Active plugins the user disabled since the last reload: their calls are refused.
revoked: std.bit_set.Static(PLUGINS_MAX) = .empty,
/// Calls, controls and reloads take turns: a plugin's evaluator runs one call at a time.
mutex: Io.Mutex = .init,
/// The native instances of the reloads so far, in load order; they end with the host.
pins: [NATIVE_PINS_MAX]Pin = undefined,
pin_count: u32 = 0,

pub const PLUGINS_FOLDER = "plugins";
const NATIVE_FOLDER = manifest_module.NATIVE_FOLDER;
const PLUGINS_MAX = Registry.PLUGINS_MAX;
const DIR_ENTRIES_MAX = PLUGINS_MAX * 8;
const Location = enum { flat, native };
pub const FILE_BYTES_MAX = Package.FILE_BYTES_MAX;
pub const Fingerprint = Package.Fingerprint;
/// The most native instances a host makes: a library may have run code when it loaded, so
/// it is never unloaded, and a reload of the same content uses its instance again.
const NATIVE_PINS_MAX: u32 = 16;
const CacheKey = Package.CacheKey;

/// The native instance of one package id and fingerprint, or the memory that its library
/// loaded and then failed.
const Pin = struct {
    id: [manifest_module.ID_BYTES_MAX]u8,
    id_len: u8,
    fingerprint: Fingerprint,
    /// Content-addressed key under `<state>/plugin-cache/<key>/` the library loaded from.
    cache_key: CacheKey,
    state: union(enum) { ready: NativePlugin, failed },

    fn id_text(pin: *const Pin) []const u8 {
        return pin.id[0..pin.id_len];
    }
};

pub const Options = struct {
    /// `<state>/plugins`: the installed packages.
    plugins_dir: []const u8,
    /// `<state>/plugins.db`: the consent store.
    store_path: []const u8,
    /// The canonical working-tree root: the key of the consent.
    root: []const u8,
    built_in_providers: []const []const u8 = &.{},
    /// The transport and credentials of service tools; null: a service tool call fails.
    services: ?service_module.Services = null,
};

/// One installed package as the discovery saw it.
pub const Found = struct {
    id: []const u8,
    version: []const u8 = "",
    runtime: ?manifest_module.Runtime = null,
    roles: ?manifest_module.Roles = null,
    /// Trusted for the current content.
    trusted: bool = false,
    enabled: bool = false,
    active: bool = false,
    config: []const u8 = "{}",
    location: Location = .flat,
    /// The fingerprint of the content; null when it was not read.
    fingerprint: ?Fingerprint = null,
    /// The consent row in force (consent.effective); null: none.
    scope: ?consent.Scope = null,
    /// Why the package cannot load ("" for none).
    @"error": []const u8 = "",

    fn selected(found: Found) bool {
        return found.@"error".len == 0 and found.trusted and found.enabled and
            found.roles.? != .client;
    }
};

pub const Change = enum { trust, enable, disable };

/// Why an install is refused.
pub const InstallError = error{
    SourceOpen,
    SourceRefused,
    FolderMake,
    FolderRead,
    FolderNotFolder,
    FolderOpen,
    AlreadyInstalled,
    StageMake,
    StageOpen,
    ManifestWrite,
    FileRead,
    FileFolder,
    FileWrite,
    PackagePublish,
};
/// Why a trust, enable, disable or configuration change is refused.
pub const ChangeError = error{
    ConfigInvalid,
    IdInvalid,
    StoreOpen,
    StoreBusy,
    StoreRead,
    PluginUnusable,
    ContentUnreadable,
    TrustMissing,
    ConsentWrite,
    ConsentCommit,
};
/// Why a reload is refused: a step of one plugin, or the publish of the set.
pub const ReloadError = error{
    PluginFolderOpen,
    RegisterRefused,
    NativeFailedBefore,
    NativePinsMax,
} || Package.LoadError || Registry.PublishError;
pub const Error = InstallError || ChangeError || ReloadError;

/// The detail of a refusal.
pub const Diagnostics = struct {
    /// The plugin id, the folder or the file the refusal names.
    subject: []const u8 = "",
    /// The refusal line of a step below: the manifest, the package state or the registration;
    /// or the error name of a store that does not open.
    cause: []const u8 = "",
    package: Package.Diagnostics = .{},
    publish: Registry.Diagnostics = .{},
};

/// The refusal line of `err`, in `arena`.
pub fn describe(arena: Allocator, err: Error, diagnostics: Diagnostics) Allocator.Error![]const u8 {
    const d = diagnostics;
    return switch (err) {
        error.SourceOpen => arena.print("{s}: the folder does not open", .{d.subject}),
        error.SourceRefused, error.PluginUnusable => d.cause,
        error.FolderMake => "the plugin folder cannot be made",
        error.FolderRead => "the plugin folder cannot be read",
        error.FolderNotFolder => arena.print(
            "{s} is not a folder (a link is refused)",
            .{d.subject},
        ),
        error.FolderOpen => "the plugin folder does not open",
        error.AlreadyInstalled => arena.print("the plugin {s} is already installed", .{d.subject}),
        error.StageMake => "the install stage cannot be made",
        error.StageOpen => "the install stage does not open",
        error.ManifestWrite => "the manifest cannot be written",
        error.FileRead => arena.print("{s} is not readable or over 256 MiB", .{d.subject}),
        error.FileFolder => arena.print("{s} cannot be made", .{d.subject}),
        error.FileWrite => arena.print("{s} cannot be written", .{d.subject}),
        error.PackagePublish => "the package cannot be published",
        error.ConfigInvalid => "the configuration is not one JSON object of at most 1 MiB",
        error.IdInvalid => "the plugin id is not valid",
        error.StoreOpen => arena.print("the plugin consent store does not open: {s}", .{d.cause}),
        error.StoreBusy => "the plugin consent store is busy",
        error.StoreRead => "the plugin consent store cannot be read",
        error.ContentUnreadable => "the package content cannot be read",
        error.TrustMissing => "enable needs the trust of the current plugin content",
        error.ConsentWrite => "the plugin consent cannot be written",
        error.ConsentCommit => "the plugin consent cannot be committed",
        error.PluginFolderOpen => arena.print("plugin {s}: the folder does not open", .{d.subject}),
        error.RegisterRefused => arena.print("plugin {s}: {s}", .{ d.subject, d.cause }),
        error.NativeFailedBefore => arena.print("plugin {s}: native plugin previously failed " ++
            "validation or create; fix content and retrust", .{d.subject}),
        error.NativePinsMax => arena.print(
            "plugin {s}: native generation limit reached; restart required",
            .{d.subject},
        ),
        error.PluginsMax,
        error.DescriptorsMax,
        error.PluginTwice,
        error.ToolNameSpace,
        error.ProviderBuiltIn,
        error.ProviderTwice,
        error.DescriptorTwice,
        => |publish_error| Registry.describe(arena, publish_error, d.publish),
        else => |load_error| arena.print(
            "plugin {s}: {s}",
            .{ d.subject, try Package.describe(arena, load_error, d.package) },
        ),
    };
}

/// Fills `diagnostics` with `detail` and gives `err` back.
fn refuse(
    comptime Failure: type,
    diagnostics: ?*Diagnostics,
    detail: Diagnostics,
    err: Failure,
) Failure {
    if (diagnostics) |out| out.* = detail;
    return err;
}

pub fn init(gpa: Allocator, io: Io, options: Options) Allocator.Error!Host {
    const plugins_dir = try gpa.dupe(u8, options.plugins_dir);
    errdefer gpa.free(plugins_dir);
    const store_path = try gpa.dupeSentinel(u8, options.store_path, 0);
    errdefer gpa.free(store_path);
    const root = try gpa.dupe(u8, options.root);
    if (std.fs.path.dirname(plugins_dir)) |state_path| {
        Package.sweep_stale_snapshots(io, state_path);
    }
    return .{
        .gpa = gpa,
        .io = io,
        .plugins_dir = plugins_dir,
        .store_path = store_path,
        .root = root,
        .services = options.services,
        .registry = .init(gpa, options.built_in_providers),
    };
}

pub fn deinit(host: *Host) void {
    unload(host.gpa, host.io, host.active);
    for (host.pins[0..host.pin_count]) |*pin| {
        switch (pin.state) {
            .ready => |*native| native.deinit(),
            .failed => {},
        }
    }
    host.registry.deinit();
    host.gpa.free(host.root);
    host.gpa.free(host.store_path);
    host.gpa.free(host.plugins_dir);
    host.* = undefined;
}

/// Copies the package in `source` to `<plugins>/<id>/`: the manifest, the entry and the
/// modules only. Runs no plugin code and enables nothing. On a refusal `diagnostics` gets
/// the detail (texts in `scratch` and `source`).
pub fn install(
    host: *Host,
    scratch: Allocator,
    source: []const u8,
    diagnostics: ?*Diagnostics,
) (InstallError || Allocator.Error)!void {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    const io = host.io;
    var source_dir = Io.Dir.cwd().openDir(io, source, .{}) catch return refuse(
        InstallError,
        diagnostics,
        .{ .subject = source },
        error.SourceOpen,
    );
    defer source_dir.close(io);
    const read = switch (try Package.admit(
        scratch,
        scratch,
        io,
        source_dir,
        source,
        .install,
    )) {
        .admitted => |admitted| admitted,
        .refused => |why| return refuse(
            InstallError,
            diagnostics,
            .{ .cause = why },
            error.SourceRefused,
        ),
    };
    const id = read.manifest.id;
    Io.Dir.cwd().createDirPath(io, host.plugins_dir) catch return error.FolderMake;
    const stat = Io.Dir.cwd().statFile(
        io,
        host.plugins_dir,
        .{ .follow_symlinks = false },
    ) catch return error.FolderRead;
    if (stat.kind != .directory) return refuse(
        InstallError,
        diagnostics,
        .{ .subject = host.plugins_dir },
        error.FolderNotFolder,
    );
    var plugins = Package.open_folder(io, Io.Dir.cwd(), host.plugins_dir, .{}) catch
        return error.FolderOpen;
    defer plugins.close(io);
    var native = try open_native(plugins, io, read.manifest.runtime == .native);
    defer if (native) |*folder| folder.close(io);
    if (try has_entry(plugins, io, id)) return already_installed(diagnostics, id);
    if (native) |folder| {
        if (try has_entry(folder, io, id)) return already_installed(diagnostics, id);
    }
    const destination = switch (read.manifest.runtime) {
        .native => native orelse return error.FolderOpen,
        .lua => plugins,
    };
    var tag: [8]u8 = undefined;
    io.random(&tag);
    for (&tag) |*c| c.* = 'a' + c.* % 26;
    const stage = try scratch.print(".install-{s}", .{&tag});
    plugins.createDir(io, stage, .default_dir) catch return error.StageMake;
    errdefer plugins.deleteTree(io, stage) catch |err| std.log.debug(
        "plugin install: stage cleanup: {t}",
        .{err},
    );
    {
        var stage_dir = plugins.openDir(io, stage, .{}) catch return error.StageOpen;
        defer stage_dir.close(io);
        stage_dir.writeFile(io, .{
            .sub_path = Package.MANIFEST_NAME,
            .data = read.text,
        }) catch return error.ManifestWrite;
        try copy_file(scratch, io, source_dir, stage_dir, read.manifest.entry, diagnostics);
        for (read.manifest.modules) |module| {
            try copy_file(scratch, io, source_dir, stage_dir, module, diagnostics);
        }
    }
    plugins.renamePreserve(stage, destination, id, io) catch |err| switch (err) {
        error.PathAlreadyExists => return already_installed(diagnostics, id),
        else => return error.PackagePublish,
    };
}

fn already_installed(diagnostics: ?*Diagnostics, id: []const u8) InstallError {
    return refuse(InstallError, diagnostics, .{ .subject = id }, error.AlreadyInstalled);
}

fn has_entry(dir: Io.Dir, io: Io, name: []const u8) InstallError!bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return error.FolderRead,
    };
    return true;
}

/// An existing flat package named `native` is not the split package folder.
fn open_native(plugins: Io.Dir, io: Io, create: bool) InstallError!?Io.Dir {
    if (create) plugins.createDir(io, NATIVE_FOLDER, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.FolderMake,
    };
    var folder = Package.open_folder(io, plugins, NATIVE_FOLDER, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.FolderOpen,
    };
    errdefer folder.close(io);
    if (try has_entry(folder, io, Package.MANIFEST_NAME)) {
        if (create) return error.FolderNotFolder;
        folder.close(io);
        return null;
    }
    return folder;
}

/// Trusts the installed content of `id`, enables it, or disables it for this root. Enable
/// needs the trust of the current content. Disable stops the active plugin's calls at once
/// and runs no plugin code. On a refusal `diagnostics` gets the detail.
pub fn set(
    host: *Host,
    scratch: Allocator,
    id: []const u8,
    change: Change,
    diagnostics: ?*Diagnostics,
) (ChangeError || Allocator.Error)!void {
    return host.set_in(scratch, id, change, .project, diagnostics);
}

/// `set` in `scope`: `.global` changes the row of every root (consent.zig), `.project` the row
/// of this root, which wins over the global row. Enable needs the trust of the current content
/// in the same row.
pub fn set_in(
    host: *Host,
    scratch: Allocator,
    id: []const u8,
    change: Change,
    scope: consent.Scope,
    diagnostics: ?*Diagnostics,
) (ChangeError || Allocator.Error)!void {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    return host.policy_change(scratch, id, .{ .flag = change }, scope, diagnostics);
}

/// Sets the configuration object of `id` for this root; the next reload passes it.
pub fn configure(
    host: *Host,
    scratch: Allocator,
    id: []const u8,
    config: []const u8,
    diagnostics: ?*Diagnostics,
) (ChangeError || Allocator.Error)!void {
    if (!try consent.valid_config(scratch, config)) return error.ConfigInvalid;
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    return host.policy_change(scratch, id, .{ .config = config }, .project, diagnostics);
}

const Edit = union(enum) { flag: Change, config: []const u8 };

fn policy_change(
    host: *Host,
    scratch: Allocator,
    id: []const u8,
    edit: Edit,
    scope: consent.Scope,
    diagnostics: ?*Diagnostics,
) (ChangeError || Allocator.Error)!void {
    if (!manifest_module.valid_id(id)) return error.IdInvalid;
    const key = switch (scope) {
        .project => host.root,
        .global => consent.GLOBAL_ROOT,
    };
    var refusal: store.Refusal = .{};
    var db = consent.open_store(host.store_path, &refusal) catch |err|
        return refuse(ChangeError, diagnostics, .{ .cause = @errorName(err) }, error.StoreOpen);
    defer db.close();
    db.begin_immediate() catch return error.StoreBusy;
    var committed = false;
    defer if (!committed) db.rollback();
    var policy = switch (scope) {
        // A first row of this root starts from the global row: a project disable keeps the
        // trust and the configuration, so a later project enable needs no new trust.
        .project => (consent.effective(scratch, db, host.root, id) catch
            return error.StoreRead).policy,
        .global => consent.read(scratch, db, key, id) catch return error.StoreRead,
    };
    switch (edit) {
        .config => |config| policy.config = config,
        .flag => |change| switch (change) {
            .disable => policy.enabled = false,
            .trust, .enable => {
                const found = try host.find(scratch, id);
                if (found.@"error".len > 0) return refuse(
                    ChangeError,
                    diagnostics,
                    .{ .cause = found.@"error" },
                    error.PluginUnusable,
                );
                const print = try host.fingerprint_of(scratch, found) orelse
                    return error.ContentUnreadable;
                if (change == .trust) {
                    policy.trusted = try scratch.dupe(u8, &print);
                } else {
                    if (!std.mem.eql(u8, policy.trusted, &print)) return error.TrustMissing;
                    policy.enabled = true;
                }
            },
        },
    }
    consent.write(scratch, db, key, id, policy) catch return error.ConsentWrite;
    // A global disable does not reach a root whose own row still enables the plugin.
    const after = consent.effective(scratch, db, host.root, id) catch return error.StoreRead;
    db.commit() catch return error.ConsentCommit;
    committed = true;
    if (edit == .flag and edit.flag == .disable and !after.policy.enabled) {
        if (host.active_index(id)) |index| host.revoked.set(index);
    }
}

/// Every installed package with its consent, in id order. Runs no plugin code and makes no
/// consent store.
pub fn discover(host: *Host, arena: Allocator) Allocator.Error![]Found {
    return host.scan(arena, .inspect);
}

/// What a scan is for: inspect reads every package; a reload reads only enabled ones.
const Purpose = enum { inspect, reload };

fn scan(host: *Host, arena: Allocator, purpose: Purpose) Allocator.Error![]Found {
    const io = host.io;
    var plugins = Package.open_folder(
        io,
        Io.Dir.cwd(),
        host.plugins_dir,
        .{ .iterate = true },
    ) catch return &.{};
    defer plugins.close(io);
    var native = open_native(plugins, io, false) catch |err| {
        std.log.debug("plugins: the native plugin folder does not open: {t}", .{err});
        return &.{};
    };
    defer if (native) |*folder| folder.close(io);
    var ids: std.ArrayList([]const u8) = .empty;
    try gather_ids(arena, io, plugins, native != null, &ids);
    if (native) |folder| try gather_ids(arena, io, folder, false, &ids);
    std.mem.sortUnstable([]const u8, ids.items, {}, less);
    const found = try arena.alloc(Found, ids.items.len);
    var db: ?sqlite.Db = null;
    var store_error: []const u8 = "";
    if (host.store_path.len > 0) {
        var refusal: store.Refusal = .{};
        db = consent.open_read_only(host.store_path, &refusal) catch |err| switch (err) {
            error.FileNotFound => null,
            else => blk: {
                store_error = try arena.print(
                    "the plugin consent store is not used: {t}",
                    .{err},
                );
                break :blk null;
            },
        };
    }
    defer if (db) |*open| open.close();
    for (ids.items, found) |id, *slot| {
        var policy: ?consent.Effective = null;
        switch (purpose) {
            .inspect => {},
            .reload => {
                // A reload skips a disabled package before it reads or hashes its content.
                slot.* = .{ .id = id };
                if (store_error.len > 0) continue;
                const open = db orelse continue;
                policy = consent.effective(arena, open, host.root, id) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                if (!policy.?.policy.enabled) continue;
            },
        }
        slot.* = try host.find_at(arena, plugins, native, id);
        slot.active = host.active_index(id) != null;
        if (slot.@"error".len > 0) continue;
        if (store_error.len > 0) {
            slot.@"error" = store_error;
            continue;
        }
        const open = db orelse continue;
        const read = (policy orelse consent.effective(arena, open, host.root, id)) catch {
            slot.@"error" = "the plugin consent store cannot be read";
            continue;
        };
        const print = try host.fingerprint_of(arena, slot.*) orelse {
            slot.@"error" = "the package content cannot be read";
            continue;
        };
        slot.fingerprint = print;
        slot.trusted = std.mem.eql(u8, read.policy.trusted, &print);
        slot.enabled = read.policy.enabled;
        slot.config = read.policy.config;
        slot.scope = read.scope;
    }
    return found;
}

fn gather_ids(
    arena: Allocator,
    io: Io,
    folder: Io.Dir,
    skip_container: bool,
    ids: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var it = folder.iterate();
    entries: for (0..DIR_ENTRIES_MAX) |_| {
        if (ids.items.len >= PLUGINS_MAX) break;
        const entry = (it.next(io) catch |err| {
            std.log.debug("plugins: the plugin folder list stops: {t}", .{err});
            break;
        }) orelse break;
        if (entry.kind != .directory or !manifest_module.valid_id(entry.name)) continue;
        if (skip_container and std.mem.eql(u8, entry.name, NATIVE_FOLDER)) continue;
        for (ids.items) |id| {
            if (std.mem.eql(u8, id, entry.name)) continue :entries;
        }
        try ids.append(arena, try arena.dupe(u8, entry.name));
    }
}

/// The installed package `id`: its manifest, or why it cannot load.
fn find(host: *Host, arena: Allocator, id: []const u8) Allocator.Error!Found {
    const io = host.io;
    var plugins = Package.open_folder(io, Io.Dir.cwd(), host.plugins_dir, .{}) catch
        return .{ .id = id, .@"error" = "the plugin is not installed" };
    defer plugins.close(io);
    var native = open_native(plugins, io, false) catch
        return .{ .id = id, .@"error" = "the native plugin folder does not open" };
    defer if (native) |*folder| folder.close(io);
    return host.find_at(arena, plugins, native, id);
}

fn find_at(
    host: *Host,
    arena: Allocator,
    plugins: Io.Dir,
    native: ?Io.Dir,
    id: []const u8,
) Allocator.Error!Found {
    const io = host.io;
    const split = if (native) |folder| has_entry(folder, io, id) catch
        return .{ .id = id, .@"error" = "the native plugin folder cannot be read" } else false;
    const flat = if (native != null and std.mem.eql(u8, id, NATIVE_FOLDER)) false else has_entry(plugins, io, id) catch
        return .{ .id = id, .@"error" = "the plugin folder cannot be read" };
    if (split and flat) return .{ .id = id, .@"error" = "the plugin id has two packages" };
    const location: Location = if (split) .native else .flat;
    const parent = if (split) native.? else plugins;
    var dir = Package.open_folder(io, parent, id, .{}) catch return .{
        .id = id,
        .@"error" = "the plugin is not installed or its folder does not open",
    };
    defer dir.close(io);
    const path = try host.package_path(arena, id, location);
    const read = switch (try Package.admit(arena, arena, io, dir, path, .install)) {
        .admitted => |admitted| admitted,
        .refused => |why| return .{ .id = id, .@"error" = why },
    };
    const manifest = read.manifest;
    var found: Found = .{
        .id = id,
        .version = manifest.version,
        .runtime = manifest.runtime,
        .roles = manifest.roles,
        .location = location,
    };
    if (location == .native and manifest.runtime != .native) {
        found.@"error" = "the native plugin folder accepts only native packages";
        return found;
    }
    if (!std.mem.eql(
        u8,
        manifest.id,
        id,
    )) found.@"error" = "the manifest id is not the folder name";
    return found;
}

fn package_path(
    host: *const Host,
    arena: Allocator,
    id: []const u8,
    location: Location,
) Allocator.Error![]const u8 {
    return switch (location) {
        .flat => std.fs.path.join(arena, &.{ host.plugins_dir, id }),
        .native => std.fs.path.join(arena, &.{ host.plugins_dir, NATIVE_FOLDER, id }),
    };
}

fn open_package(host: *const Host, found: Found) Io.Dir.OpenError!Io.Dir {
    const io = host.io;
    var root = try Package.open_folder(io, Io.Dir.cwd(), host.plugins_dir, .{});
    defer root.close(io);
    switch (found.location) {
        .flat => return Package.open_folder(io, root, found.id, .{}),
        .native => {
            var folder = try Package.open_folder(io, root, NATIVE_FOLDER, .{});
            defer folder.close(io);
            return Package.open_folder(io, folder, found.id, .{});
        },
    }
}

/// The fingerprint of a package, or null when a file does not read.
fn fingerprint_of(host: *Host, scratch: Allocator, found: Found) Allocator.Error!?Fingerprint {
    const io = host.io;
    const path = try host.package_path(scratch, found.id, found.location);
    var dir = host.open_package(found) catch return null;
    defer dir.close(io);
    const read = switch (try Package.admit(scratch, scratch, io, dir, path, .install)) {
        .admitted => |admitted| admitted,
        .refused => return null,
    };
    return Package.content_fingerprint(io, dir, read.text, read.manifest, null);
}

/// Loads, registers and publishes every trusted and enabled server plugin as one set. On a
/// refusal the old set stays in force, and `diagnostics` gets the detail.
pub fn reload(
    host: *Host,
    scratch: Allocator,
    diagnostics: ?*Diagnostics,
) (ReloadError || Allocator.Error)!void {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    const found = try host.scan(scratch, .reload);
    var count: usize = 0;
    for (found) |item| {
        if (item.selected()) count += 1;
    }
    const next = try host.gpa.alloc(Package, count);
    var loaded: usize = 0;
    errdefer {
        for (next[0..loaded]) |*package| package.deinit(host.io);
        host.gpa.free(next);
    }
    const batches = try scratch.alloc(Registry.Batch, count);
    for (found) |item| {
        if (!item.selected()) continue;
        const path = try host.package_path(scratch, item.id, item.location);
        var dir = host.open_package(item) catch return refuse(
            ReloadError,
            diagnostics,
            .{ .subject = item.id },
            error.PluginFolderOpen,
        );
        defer dir.close(host.io);
        const admitted = switch (try Package.admit(
            scratch,
            scratch,
            host.io,
            dir,
            path,
            .{ .execute = .{ .store_path = host.store_path, .root = host.root } },
        )) {
            .admitted => |admitted| admitted,
            .refused => |why| return refuse(
                ReloadError,
                diagnostics,
                .{ .subject = item.id, .package = .{ .manifest = why } },
                error.ManifestRefused,
            ),
        };
        const trust = admitted.trust.?;
        if (!std.mem.eql(u8, trust.id, item.id) or
            trust.runtime != item.runtime.? or
            !std.mem.eql(u8, &trust.fingerprint, &item.fingerprint.?))
        {
            return refuse(
                ReloadError,
                diagnostics,
                .{ .subject = item.id },
                error.ContentChanged,
            );
        }
        const package_diagnostics = if (diagnostics) |out| &out.package else null;
        const result: (ReloadError || Allocator.Error)!void = switch (trust.runtime) {
            .lua => host.load_lua(
                &next[loaded],
                scratch,
                dir,
                path,
                item,
                trust,
                package_diagnostics,
            ),
            .native => host.load_native(
                &next[loaded],
                scratch,
                dir,
                path,
                item,
                trust,
                package_diagnostics,
            ),
        };
        result catch |err| {
            if (diagnostics) |out| out.subject = item.id;
            return err;
        };
        loaded += 1;
        const descriptors = switch (try Package.register(
            scratch,
            next[loaded - 1].as_plugin(),
        )) {
            .descriptors => |descriptors| descriptors,
            .refused => |why| return refuse(
                ReloadError,
                diagnostics,
                .{ .subject = item.id, .cause = why },
                error.RegisterRefused,
            ),
        };
        batches[loaded - 1] = .{ .plugin = item.id, .descriptors = descriptors };
    }
    assert(loaded == count);
    try host.registry.publish(scratch, batches, if (diagnostics) |out| &out.publish else null);
    errdefer comptime unreachable;
    unload(host.gpa, host.io, host.active);
    host.active = next;
    host.revoked = .empty;
}

/// Loads the Lua package `item` in `dir` into `package`, only with the admitted `trust`.
fn load_lua(
    host: *Host,
    package: *Package,
    scratch: Allocator,
    dir: Io.Dir,
    root: []const u8,
    item: Found,
    trust: Package.Trust,
    diagnostics: ?*Package.Diagnostics,
) (ReloadError || Allocator.Error)!void {
    assert(trust.runtime == .lua);
    return package.load(
        host.gpa,
        scratch,
        host.io,
        dir,
        root,
        item.config,
        host.harness,
        trust,
        "",
        diagnostics,
    );
}

/// Loads the native package `item` in `dir` into `package`, only with the admitted `trust`.
/// The instance of one id and fingerprint is made once and serves every later reload; a
/// library that loaded and then failed does not load again. On a refusal `diagnostics` gets
/// the detail.
fn load_native(
    host: *Host,
    package: *Package,
    scratch: Allocator,
    dir: Io.Dir,
    root: []const u8,
    item: Found,
    trust: Package.Trust,
    diagnostics: ?*Package.Diagnostics,
) (ReloadError || Allocator.Error)!void {
    assert(trust.runtime == .native);
    package.arena = .init(host.gpa);
    errdefer package.arena.deinit();
    package.cache = null;
    const arena = package.arena.allocator();
    const read = switch (try Package.admit(arena, scratch, host.io, dir, root, .install)) {
        .admitted => |admitted| admitted,
        .refused => |why| {
            if (diagnostics) |out| out.* = .{ .manifest = why };
            return error.ManifestRefused;
        },
    };
    const manifest = read.manifest;
    if (!std.mem.eql(u8, manifest.id, trust.id) or manifest.runtime != trust.runtime) {
        return error.ContentChanged;
    }
    const index = host.pin_index(trust.id, trust.fingerprint) orelse index: {
        // Only the bytes with the trusted fingerprint load: content that changed after the
        // admission check is refused before any of its code runs.
        const entry = try Package.read_entry(scratch, host.io, dir, manifest.entry) orelse
            return error.ContentChanged;
        const now = Package.content_fingerprint(host.io, dir, read.text, manifest, entry) orelse
            return error.ContentChanged;
        if (!std.mem.eql(u8, &now, &trust.fingerprint)) return error.ContentChanged;
        break :index try host.make_pin(
            scratch,
            root,
            manifest.entry,
            entry,
            item.config,
            trust,
            diagnostics,
        );
    };
    const native = switch (host.pins[index].state) {
        .ready => |*ready| ready,
        .failed => return error.NativeFailedBefore,
    };
    package.runtime = .{ .native = try native.borrow(host.gpa, item.config) };
    package.manifest = manifest;
}

fn pin_index(host: *const Host, id: []const u8, fingerprint: Fingerprint) ?u32 {
    for (host.pins[0..host.pin_count], 0..) |*pin, index| {
        if (!std.mem.eql(u8, pin.id_text(), id)) continue;
        if (std.mem.eql(u8, &pin.fingerprint, &fingerprint)) return @intCast(index);
    }
    return null;
}

/// Loads the library of `trust` from a private copy of `bytes`, the hashed content of its
/// `entry`, and keeps its instance, or its failure once it loaded. The copy stays while the
/// library is loaded, so the trusted fingerprint names the bytes that run.
fn make_pin(
    host: *Host,
    scratch: Allocator,
    root: []const u8,
    entry: []const u8,
    bytes: []const u8,
    config: []const u8,
    trust: Package.Trust,
    diagnostics: ?*Package.Diagnostics,
) (ReloadError || Allocator.Error)!u32 {
    if (host.pin_count == NATIVE_PINS_MAX) return error.NativePinsMax;
    assert(host.pin_count < NATIVE_PINS_MAX);
    assert(trust.id.len <= manifest_module.ID_BYTES_MAX);
    const slot = &host.pins[host.pin_count];
    slot.id_len = @intCast(trust.id.len);
    @memcpy(slot.id[0..trust.id.len], trust.id);
    slot.fingerprint = trust.fingerprint;
    const state_path = std.fs.path.dirname(host.plugins_dir) orelse
        return error.NativeSnapshotCreate;
    var cache_entry: ?Package.CacheEntry = null;
    var refused: NativePlugin.Diagnostics = .{};
    var native: NativePlugin = undefined;
    Package.load_native_snapshot(
        &native,
        host.gpa,
        scratch,
        host.io,
        state_path,
        root,
        entry,
        bytes,
        config,
        &cache_entry,
        &refused,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LibraryOpen,
        error.NativeSnapshotCreate,
        error.NativeSnapshotMode,
        error.NativeSnapshotWrite,
        => |open_err| {
            // The library did not load, so none of its code ran: a later reload tries again,
            // and no pin keeps the copy.
            if (diagnostics) |out| out.* = .{ .native = refused };
            return open_err;
        },
        else => |failure| {
            slot.cache_key = cache_entry.?.key;
            slot.state = .failed;
            host.pin_count += 1;
            if (diagnostics) |out| out.* = .{ .native = refused };
            return failure;
        },
    };
    slot.cache_key = cache_entry.?.key;
    slot.state = .{ .ready = native };
    host.pin_count += 1;
    return host.pin_count - 1;
}

/// The installed plugins and the published set as JSON:
/// `{"generation":N,"plugins":[{id,version,runtime,roles,trusted,enabled,active,error,
/// scope}]}`; `scope` names the consent row in force (`project`, `global` or null).
/// Runs no plugin code.
pub fn inspect(host: *Host, arena: Allocator) Allocator.Error![]const u8 {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    const found = try host.discover(arena);
    const Item = struct {
        id: []const u8,
        version: []const u8,
        runtime: ?manifest_module.Runtime,
        roles: ?manifest_module.Roles,
        trusted: bool,
        enabled: bool,
        active: bool,
        @"error": []const u8,
        scope: ?consent.Scope,
    };
    const items = try arena.alloc(Item, found.len);
    for (found, items) |item, *out| out.* = .{
        .id = item.id,
        .version = item.version,
        .runtime = item.runtime,
        .roles = item.roles,
        .trusted = item.trusted,
        .enabled = item.enabled,
        .active = item.active,
        .@"error" = item.@"error",
        .scope = item.scope,
    };
    return std.json.Stringify.valueAlloc(arena, .{
        .generation = host.registry.generation,
        .plugins = items,
    }, .{});
}

/// Called on the runner thread with an index from the current publication.
pub fn provider_link(host: *Host, index: usize) provider_hook.Link {
    return .{
        .context = host,
        .owner = .{
            .entry = @fromBackingInt(@as(u32, @intCast(index))),
            .generation = host.registry.generation,
        },
        .invoke_fn = invoke_provider,
    };
}

/// A provider hook waits this long behind another plugin call, then it is `busy`.
const HOOK_LOCK_WAIT_MS = 30_000;
/// Availability and usage reads run for a model list or a status line: they wait less.
const QUERY_LOCK_WAIT_MS = 500;

/// `Io.Mutex.lockUncancelable` with a deadline: a stuck plugin call cannot hold a caller
/// forever. A cancel in the wait stays armed for the next cancelation point.
fn lock_within(host: *Host, wait_ms: u32) error{Timeout}!void {
    const mutex = &host.mutex;
    if (mutex.tryLock()) return;
    const deadline: Io.Clock.Timestamp = .fromNow(host.io, .{
        .raw = .fromMilliseconds(wait_ms),
        .clock = .awake,
    });
    while (mutex.state.swap(.contended, .acquire) != .unlocked) {
        if (deadline.durationFromNow(host.io).raw.nanoseconds <= 0) return error.Timeout;
        host.io.futexWaitTimeout(Io.Mutex.State, &mutex.state.raw, .contended, .{
            .deadline = deadline,
        }) catch |err| switch (err) {
            error.Canceled => {
                // The wait may have taken the wake of an unlock: pass it on, or a thread
                // parked in `lockUncancelable` can sleep forever.
                host.io.futexWake(Io.Mutex.State, &mutex.state.raw, 1);
                host.io.recancel();
                return error.Timeout;
            },
        };
    }
}

fn invoke_provider(
    context: *anyopaque,
    arena: Allocator,
    owner: provider_hook.Owner,
    phase: provider_hook.Phase,
    input: []const u8,
) provider_hook.Error![]const u8 {
    const host: *Host = @ptrCast(@alignCast(context));
    // The model phases run on the runner thread for a model list: they wait less.
    const wait_ms: u32 = switch (phase) {
        .request, .response => HOOK_LOCK_WAIT_MS,
        .models_request, .models_response => QUERY_LOCK_WAIT_MS,
    };
    host.lock_within(wait_ms) catch return error.HookBusy;
    defer host.mutex.unlock(host.io);
    const entry = host.provider_entry(owner) orelse return error.HookStaleGeneration;
    const provider = entry.descriptor.provider;
    const active = host.active_index(entry.plugin) orelse return error.HookInactive;
    if (host.revoked.isSet(active)) return error.HookRevoked;
    const operation = switch (phase) {
        .request, .response => operation: {
            if (provider.hook != .response or provider.wire == .custom)
                return error.HookWrongHook;
            break :operation @tagName(phase);
        },
        .models_request, .models_response => operation: {
            if (provider.models_origin == null or host.active[active].runtime != .native)
                return error.HookWrongHook;
            break :operation if (phase == .models_request) "models.request" else "models.response";
        },
    };
    const name = try arena.print("provider.{s}.{s}", .{ provider.id, operation });
    const payload = provider_hook.payload_of(phase);
    const plugin = host.active[active].as_plugin();
    const outcome = try plugin.invoke_payload(arena, name, input, payload);
    if (outcome.is_error) return error.HookPluginError;
    if (outcome.text.len > payload.bytes_max()) return error.HookTooLarge;
    return outcome.text;
}

pub fn provider_available(host: *Host, owner: provider_hook.Owner) bool {
    host.lock_within(QUERY_LOCK_WAIT_MS) catch return false;
    defer host.mutex.unlock(host.io);
    const entry = host.provider_entry(owner) orelse return false;
    const active = host.active_index(entry.plugin) orelse return false;
    return !host.revoked.isSet(active);
}

fn provider_entry(host: *const Host, owner: provider_hook.Owner) ?Registry.Entry {
    if (owner.generation != host.registry.generation) return null;
    const index = @backingInt(owner.entry);
    if (index >= host.registry.entries.len) return null;
    const entry = host.registry.entries[index];
    return if (entry.descriptor == .provider) entry else null;
}

pub const UsageEntry = enum(u32) { _ };
pub const UsageOwner = struct { entry: UsageEntry, generation: u32 };
pub const UsageSource = union(enum) { builtin, blocked, plugin: UsageOwner };
pub const UsageError = error{Unavailable};
pub const UsageCredentials = struct {
    environment: service_module.Credentials,
    claude_login: service_module.Credentials,
};
pub const UsageRequest = struct {
    origin: []const u8,
    path: []const u8,
    credential: []const u8,
    headers: []const service_module.Header = &.{},
};
pub const USAGE_PATH_BYTES_MAX = 2048;
const UsagePhase = enum { request, response };
const UsageOperation = struct { provider: descriptor_module.Provider, native: Plugin };

/// Wait at most `QUERY_LOCK_WAIT_MS` behind a tool or a reload. A published override does not
/// fall back to the built-in account even when it is revoked or does not support usage.
pub fn usage_source(
    host: *Host,
    id: []const u8,
    credentials: UsageCredentials,
) UsageSource {
    host.lock_within(QUERY_LOCK_WAIT_MS) catch return .blocked;
    defer host.mutex.unlock(host.io);
    for (host.registry.entries, 0..) |entry, index| {
        if (entry.descriptor != .provider) continue;
        if (!std.mem.eql(u8, entry.descriptor.provider.id, id)) continue;
        const owner: UsageOwner = .{
            .entry = @fromBackingInt(@as(u32, @intCast(index))),
            .generation = host.registry.generation,
        };
        const operation = host.usage_operation(owner) orelse return .blocked;
        _ = usage_credential(operation.provider, credentials) orelse return .blocked;
        return .{ .plugin = owner };
    }
    return .builtin;
}

/// Only the published, enabled native owner can construct the request. No registry or
/// package memory is borrowed across HTTP, and no credential is an operation argument.
pub fn construct_usage(
    host: *Host,
    arena: Allocator,
    owner: UsageOwner,
    credentials: UsageCredentials,
) UsageError!UsageRequest {
    host.lock_within(QUERY_LOCK_WAIT_MS) catch return error.Unavailable;
    defer host.mutex.unlock(host.io);
    const operation = host.usage_operation(owner) orelse return error.Unavailable;
    const credential = usage_credential(operation.provider, credentials) orelse
        return error.Unavailable;
    const result = try invoke_usage(arena, operation, .request, "{\"version\":1}");
    if (result.len > 2 * USAGE_PATH_BYTES_MAX + 128) return error.Unavailable;
    const Request = struct { method: []const u8, path: []const u8 };
    const request = std.json.parseFromSliceLeaky(Request, arena, result, .{}) catch
        return error.Unavailable;
    const method = std.meta.stringToEnum(enum { GET }, request.method) orelse
        return error.Unavailable;
    switch (method) {
        .GET => {},
    }
    if (request.path.len > USAGE_PATH_BYTES_MAX) return error.Unavailable;
    if (operation.provider.credential_strategy == .@"claude-subscription") {
        if (!std.mem.eql(u8, request.path, "/api/oauth/usage")) return error.Unavailable;
    }
    service_module.check_path(request.path) catch return error.Unavailable;
    return .{
        .origin = arena.dupe(u8, operation.provider.usage_origin.?) catch
            return error.Unavailable,
        .path = request.path,
        .credential = credential,
        .headers = if (operation.provider.credential_strategy == .@"claude-subscription")
            &.{.{ .name = "anthropic-beta", .value = "oauth-2025-04-20" }}
        else
            &.{},
    };
}

/// Recheck the publication and consent before letting the owner see the HTTP response.
pub fn map_usage(
    host: *Host,
    arena: Allocator,
    owner: UsageOwner,
    input: []const u8,
) UsageError![]const u8 {
    host.lock_within(QUERY_LOCK_WAIT_MS) catch return error.Unavailable;
    defer host.mutex.unlock(host.io);
    const operation = host.usage_operation(owner) orelse return error.Unavailable;
    return invoke_usage(arena, operation, .response, input);
}

fn usage_operation(host: *Host, owner: UsageOwner) ?UsageOperation {
    if (owner.generation != host.registry.generation) return null;
    const index = @backingInt(owner.entry);
    if (index >= host.registry.entries.len) return null;
    const entry = host.registry.entries[index];
    if (entry.descriptor != .provider) return null;
    const provider = entry.descriptor.provider;
    const origin = provider.usage_origin orelse return null;
    if (provider.credential_strategy) |strategy| switch (strategy) {
        .@"claude-subscription" => {
            if (!std.mem.eql(u8, origin, "https://api.anthropic.com")) return null;
        },
        .@"chatgpt-oauth", .@"codex-oauth" => return null,
    };
    const active = host.active_index(entry.plugin) orelse return null;
    if (host.revoked.isSet(active)) return null;
    const package = &host.active[active];
    return switch (package.runtime) {
        .lua => null,
        .native => |*native| .{ .provider = provider, .native = native.as_plugin() },
    };
}

fn usage_credential(
    provider: descriptor_module.Provider,
    credentials: UsageCredentials,
) ?[]const u8 {
    // Only the host can resolve account usage credentials. Direct grants have no quota.
    const secret = if (provider.credential_strategy) |strategy| switch (strategy) {
        .@"claude-subscription" => credentials.claude_login.get("YMIR_CLAUDE_ACCESS_TOKEN"),
        .@"chatgpt-oauth", .@"codex-oauth" => return null,
    } else ordinary: {
        if (!service_module.valid_key_env(provider.key_env)) return null;
        break :ordinary credentials.environment.get(provider.key_env);
    };
    const value = secret orelse return null;
    service_module.check_credential(value) catch return null;
    return value;
}

fn invoke_usage(
    arena: Allocator,
    operation: UsageOperation,
    phase: UsagePhase,
    input: []const u8,
) UsageError![]const u8 {
    const name = arena.print("provider.{s}.usage.{t}", .{ operation.provider.id, phase }) catch
        return error.Unavailable;
    const outcome = operation.native.invoke(arena, name, input) catch return error.Unavailable;
    if (outcome.is_error) return error.Unavailable;
    return outcome.text;
}

pub const ToolCallOptions = struct {
    stop: ?*const std.atomic.Value(bool) = null,
};

/// Calls the published tool `plugin__<plugin>__<tool>` with its final arguments. The
/// caller has passed the policy gate. A service tool's requests go out here, and only here;
/// other calls wait for them.
pub fn call_tool(
    host: *Host,
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
    options: ToolCallOptions,
) Allocator.Error!Outcome {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    if (options.stop) |stop| {
        if (stop.load(.acquire)) return .{
            .is_error = true,
            .text = "plugin tool cancelled before dispatch",
        };
    }
    const inactive: Outcome = .{ .is_error = true, .text = "plugin tool is not active" };
    const entry = host.registry.find_tool(name) orelse return inactive;
    const plugin = host.active_plugin(entry.plugin) orelse return inactive;
    const tool = entry.descriptor.tool;
    if (tool.service) |service| {
        const services = host.services orelse return .{
            .is_error = true,
            .text = "this server sends no service requests for plugin tools",
        };
        return service_module.call(
            arena,
            plugin,
            tool.id,
            service,
            args_json,
            services,
            options.stop,
        );
    }
    const operation = try arena.print("tool.{s}", .{tool.id});
    var outcome = try host.call(arena, entry.plugin, operation, args_json);
    if (outcome.is_error) {
        outcome.text = try arena.print("plugin {s}: {s}", .{ entry.plugin, outcome.text });
    }
    return outcome;
}

pub const CONTEXT_BYTES_MAX = 64 * 1024;
pub const ContextHook = descriptor_module.ContextHook;
pub const FoldPhase = enum { before_fold, after_fold };

/// Tests the published set under the same lock as the invocation.
pub fn has_fold_hook(host: *Host, phase: FoldPhase) bool {
    return host.has_context_hook(fold_hook(phase));
}

pub fn has_context_hook(host: *Host, hook: ContextHook) bool {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    for (host.registry.entries) |entry| {
        if (is_context_hook(entry, hook)) return true;
    }
    return false;
}

/// An active provider or context plugin owns the answer; do not ask it to fill an empty stop.
pub fn owns_answer(host: *Host, provider: []const u8) bool {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    for (host.registry.entries) |entry| switch (entry.descriptor) {
        .provider => |registered| if (std.mem.eql(u8, registered.id, provider)) return true,
        .context => return true,
        .tool, .command, .limit => {},
    };
    return false;
}

/// Invokes the phase in plugin id order. On success, `text` is the joined note.
pub fn fold_context(
    host: *Host,
    arena: Allocator,
    phase: FoldPhase,
    snapshot: []const u8,
) Allocator.Error!Outcome {
    return host.invoke_context(arena, fold_hook(phase), snapshot);
}

/// Invokes one kind of context hook in plugin ID order.
pub fn invoke_context(
    host: *Host,
    arena: Allocator,
    hook: ContextHook,
    snapshot: []const u8,
) Allocator.Error!Outcome {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    var notes: std.ArrayList(u8) = .empty;
    var size: usize = 0;
    const operation = switch (hook) {
        .before_request => "context.before_request",
        .before_fold => "context.before_fold",
        .after_fold => "context.after_fold",
    };
    const field = switch (hook) {
        .before_request => "append_system",
        .before_fold, .after_fold => "note",
    };
    for (host.registry.entries) |entry| {
        if (!is_context_hook(entry, hook)) continue;
        const outcome = try host.call(arena, entry.plugin, operation, snapshot);
        if (outcome.is_error) return outcome;
        const result = std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.text, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .is_error = true, .text = "invalid plugin context JSON" },
            };
        const note = if (result == .object) result.object.get(field) else null;
        if (note == null or note.? != .string) return .{
            .is_error = true,
            .text = try arena.print("plugin context {t} requires {s}", .{ hook, field }),
        };
        const text = note.?.string;
        size += text.len + 2;
        if (size > CONTEXT_BYTES_MAX) return .{
            .is_error = true,
            .text = "plugin context contributions exceed 64 KiB",
        };
        if (text.len == 0) continue;
        if (notes.items.len > 0) try notes.appendSlice(arena, "\n\n");
        try notes.appendSlice(arena, text);
    }
    return .{ .is_error = false, .text = notes.items };
}

fn is_context_hook(entry: Registry.Entry, hook: ContextHook) bool {
    return entry.descriptor == .context and entry.descriptor.context.hook == hook;
}

fn fold_hook(phase: FoldPhase) ContextHook {
    return switch (phase) {
        .before_fold => .before_fold,
        .after_fold => .after_fold,
    };
}

/// Runs the published command `command` of `plugin` with `args`.
pub fn command(
    host: *Host,
    arena: Allocator,
    plugin: []const u8,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!Outcome {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    for (host.registry.entries) |entry| {
        if (entry.descriptor != .command) continue;
        if (!std.mem.eql(u8, entry.plugin, plugin) or !std.mem.eql(
            u8,
            entry.descriptor.command.id,
            name,
        )) continue;
        const operation = try arena.print("command.{s}", .{name});
        return host.call(arena, plugin, operation, args_json);
    }
    return .{ .is_error = true, .text = try arena.print(
        "the plugin {s} has no command {s}",
        .{ plugin, name },
    ) };
}

fn call(
    host: *Host,
    arena: Allocator,
    plugin: []const u8,
    operation: []const u8,
    input: []const u8,
) Allocator.Error!Outcome {
    if (!try Plugin.bounded_json(arena, input)) return .{
        .is_error = true,
        .text = "plugin input is invalid or oversized JSON",
    };
    const active = host.active_plugin(plugin) orelse return .{
        .is_error = true,
        .text = "plugin is not active",
    };
    if (!host.registered_operation(plugin, operation)) return .{
        .is_error = true,
        .text = "plugin operation is not registered",
    };
    const outcome = try active.invoke(arena, operation, input);
    if (outcome.is_error) return outcome;
    if (!try Plugin.bounded_json(arena, outcome.text)) return .{
        .is_error = true,
        .text = "plugin output is not valid JSON",
        .log = outcome.log,
    };
    return outcome;
}

// Only these operations use this invocation path. A provider and a service response
// run with their own published descriptor in the provider or service driver.
fn registered_operation(host: *const Host, plugin: []const u8, operation: []const u8) bool {
    const raw_kind, const id = std.mem.cutScalar(u8, operation, '.') orelse return false;
    const kind = std.meta.stringToEnum(descriptor_module.Kind, raw_kind) orelse return false;
    switch (kind) {
        .tool, .context, .command => {},
        .provider, .limit => return false,
    }
    for (host.registry.entries) |entry| {
        if (entry.descriptor != kind) continue;
        if (!std.mem.eql(u8, entry.plugin, plugin)) continue;
        if (std.mem.eql(u8, entry.descriptor.id(), id)) return true;
    }
    return false;
}

fn active_plugin(host: *Host, plugin: []const u8) ?Plugin {
    const index = host.active_index(plugin) orelse return null;
    if (host.revoked.isSet(index)) return null;
    return host.active[index].as_plugin();
}

/// The published tools: the entries of kind tool, in plugin id order.
pub fn tool_entries(host: *Host) []const Registry.Entry {
    return host.registry.entries;
}

fn active_index(host: *const Host, id: []const u8) ?usize {
    for (host.active, 0..) |*package, index| {
        if (std.mem.eql(u8, package.manifest.id, id)) return index;
    }
    return null;
}

fn unload(gpa: Allocator, io: Io, packages: []Package) void {
    for (packages) |*package| package.deinit(io);
    gpa.free(packages);
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const CopyError = error{ FileRead, FileFolder, FileWrite };

/// Copies the bytes of `path` of the package into a new file of the stage, with its folders:
/// a copy, never a link. The source opens one checked part at a time (Package.open_file).
fn copy_file(
    scratch: Allocator,
    io: Io,
    from: Io.Dir,
    to: Io.Dir,
    path: []const u8,
    diagnostics: ?*Diagnostics,
) (CopyError || Allocator.Error)!void {
    const file = Package.open_file(io, from, path) catch
        return refuse(CopyError, diagnostics, .{ .subject = path }, error.FileRead);
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(
        scratch,
        .limited(FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed,
        error.StreamTooLong,
        => return refuse(CopyError, diagnostics, .{ .subject = path }, error.FileRead),
    };
    if (std.fs.path.dirname(path)) |folder| {
        to.createDirPath(io, folder) catch
            return refuse(CopyError, diagnostics, .{ .subject = folder }, error.FileFolder);
    }
    to.writeFile(io, .{ .sub_path = path, .data = bytes }) catch
        return refuse(CopyError, diagnostics, .{ .subject = path }, error.FileWrite);
}

const testing = std.testing;

const MANIFEST = "{\"id\":\"demo\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
    "\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";
const ENTRY =
    \\return function(operation, input, config)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({
    \\      {kind = "tool", id = "greet", description = "Greets", input_schema = "{}"},
    \\      {kind = "command", id = "hello", description = "Says hello"}}))
    \\  end
    \\  local args = ymir.json.decode(input)
    \\  return ymir.json.encode({text = operation .. " " .. (args.name or "") .. " " .. config})
    \\end
;
/// Registers a tool twice: the batch is refused.
const BAD_ENTRY =
    \\return function()
    \\  return ymir.json.encode(ymir.json.array({
    \\    {kind = "tool", id = "greet", description = "", input_schema = "{}"},
    \\    {kind = "tool", id = "greet", description = "", input_schema = "{}"}}))
    \\end
;

/// A private state folder, a package source and a scratch arena.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,

    fn init(fixture: *Fixture) !void {
        fixture.tmp = testing.tmpDir(.{});
        fixture.arena_state = .init(testing.allocator);
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const length = try fixture.tmp.dir.realPath(testing.io, &real);
        fixture.base = try fixture.arena().dupe(u8, real[0..length]);
        try fixture.tmp.dir.createDirPath(testing.io, "state");
        try fixture.tmp.dir.createDirPath(testing.io, "source");
        try fixture.write_source(MANIFEST, ENTRY);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn arena(fixture: *Fixture) Allocator {
        return fixture.arena_state.allocator();
    }

    fn write_source(fixture: *Fixture, manifest: []const u8, entry: []const u8) !void {
        try fixture.tmp.dir.writeFile(
            testing.io,
            .{ .sub_path = "source/plugin.json", .data = manifest },
        );
        try fixture.tmp.dir.writeFile(
            testing.io,
            .{ .sub_path = "source/plugin.lua", .data = entry },
        );
    }

    fn path(fixture: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(fixture.arena(), &.{ fixture.base, name });
    }

    fn host(fixture: *Fixture, root: []const u8) !Host {
        return fixture.host_with(root, null);
    }

    fn host_with(fixture: *Fixture, root: []const u8, services: ?service_module.Services) !Host {
        return .init(testing.allocator, testing.io, .{
            .plugins_dir = try fixture.path("state/plugins"),
            .store_path = try fixture.path("state/plugins.db"),
            .root = root,
            .services = services,
        });
    }

    /// Installs the source, trusts and enables it, and reloads.
    fn activate(fixture: *Fixture, host_state: *Host) !void {
        try host_state.install(fixture.arena(), try fixture.path("source"), null);
        try host_state.set(fixture.arena(), "demo", .trust, null);
        try host_state.set(fixture.arena(), "demo", .enable, null);
        try host_state.reload(fixture.arena(), null);
    }
};

const AnyError = Error || Allocator.Error;

fn expect_refused(
    arena: Allocator,
    result: AnyError!void,
    diagnostics: *const Diagnostics,
    part: []const u8,
) !void {
    result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| {
            const text = try describe(arena, refusal, diagnostics.*);
            if (std.mem.find(u8, text, part) == null) {
                std.debug.print("expected \"{s}\" in: {s}\n", .{ part, text });
                return error.TestUnexpectedResult;
            }
            return;
        },
    };
    return error.TestUnexpectedResult;
}

fn skip_on_windows() !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
}

test "plugin host: install copies the package and enables nothing" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    try host.reload(fixture.arena(), null);
    try testing.expectEqual(@as(usize, 0), host.tool_entries().len);
}

const NATIVE_MANIFEST = "{\"id\":\"hello-c\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
    "\"runtime\":\"native\",\"entry\":\"plugin.so\",\"roles\":\"server\"}";

fn write_native_fixture(fixture: *Fixture, folder: []const u8) !void {
    try write_native_package(fixture, folder, NATIVE_MANIFEST, @import("test_options").hello_c);
}

/// A native package in `folder`: `manifest` and a copy of the library at `library`.
fn write_native_package(
    fixture: *Fixture,
    folder: []const u8,
    manifest: []const u8,
    library: []const u8,
) !void {
    const io = testing.io;
    const dir = fixture.tmp.dir;
    const arena = fixture.arena();
    try dir.createDirPath(io, folder);
    try dir.writeFile(io, .{
        .sub_path = try arena.print("{s}/plugin.json", .{folder}),
        .data = manifest,
    });
    try Io.Dir.cwd().copyFile(
        library,
        dir,
        try arena.print("{s}/plugin.so", .{folder}),
        io,
        .{},
    );
}

test "plugin host: a new native install uses the split location and needs consent" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try write_native_fixture(&fixture, "source");
    try host.install(arena, try fixture.path("source"), null);
    try fixture.tmp.dir.access(testing.io, "state/plugins/native/hello-c/plugin.so", .{});
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "state/plugins/hello-c", .{}),
    );
    const found = try host.discover(arena);
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(Location.native, found[0].location);
    try testing.expect(!found[0].trusted);
    try testing.expect(!found[0].enabled);
    try host.reload(arena, null);
    try testing.expectEqual(0, host.tool_entries().len);
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    try host.reload(arena, null);
    const outcome = try host.call_tool(arena, "plugin__hello-c__greet", "{}", .{});
    try testing.expect(!outcome.is_error);
}

test "plugin host: legacy native loads in place and a duplicate id cannot load" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try write_native_fixture(&fixture, "state/plugins/hello-c");
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    try host.reload(arena, null);
    try testing.expectEqual(1, host.tool_entries().len);
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "state/plugins/native", .{}),
    );
    try write_native_fixture(&fixture, "source");
    try testing.expectError(error.AlreadyInstalled, host.install(
        arena,
        try fixture.path("source"),
        null,
    ));
    try write_native_fixture(&fixture, "state/plugins/native/hello-c");
    const found = try host.discover(arena);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("the plugin id has two packages", found[0].@"error");
    try testing.expectError(error.PluginUnusable, host.set(arena, "hello-c", .trust, null));
    try testing.expectError(error.PluginUnusable, host.set(arena, "hello-c", .enable, null));
    try host.reload(arena, null);
    try testing.expectEqual(0, host.tool_entries().len);
}

test "plugin host: a linked split folder cannot install or load native packages" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    const arena = fixture.arena();
    try dir.createDirPath(io, "state/plugins");
    try write_native_fixture(&fixture, "outside/hello-c");
    try write_native_fixture(&fixture, "source");
    try dir.symLink(io, "../../outside", "state/plugins/native", .{ .is_directory = true });
    try testing.expectError(error.FolderOpen, host.install(
        arena,
        try fixture.path("source"),
        null,
    ));
    try testing.expectError(error.PluginUnusable, host.set(arena, "hello-c", .trust, null));
    try host.reload(arena, null);
    try testing.expectEqual(0, host.tool_entries().len);
}

test "plugin host: an installed package is a copy in the plugin folder" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    const copied = try fixture.tmp.dir.readFileAlloc(
        testing.io,
        "state/plugins/demo/plugin.lua",
        fixture.arena(),
        .limited(1 << 16),
    );
    try testing.expectEqualStrings(ENTRY, copied);
}

test "plugin host: a manifest with an unknown field does not install" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.write_source("{\"id\":\"demo\",\"version\":\"1\",\"contract\":1," ++
        "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server" ++
        "\",\"extra\":1}", ENTRY);
    var refused: Diagnostics = .{};
    try expect_refused(
        fixture.arena(),
        host.install(fixture.arena(), try fixture.path("source"), &refused),
        &refused,
        "unknown field",
    );
}

test "plugin host: an entry behind a symbolic link does not install" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.lua", .data = ENTRY });
    try fixture.tmp.dir.deleteFile(testing.io, "source/plugin.lua");
    try fixture.tmp.dir.symLink(testing.io, "../outside.lua", "source/plugin.lua", .{});
    var refused: Diagnostics = .{};
    try expect_refused(
        fixture.arena(),
        host.install(fixture.arena(), try fixture.path("source"), &refused),
        &refused,
        "symbolic link",
    );
}

test "plugin host: a second install of one id is refused" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    var refused: Diagnostics = .{};
    try expect_refused(
        fixture.arena(),
        host.install(fixture.arena(), try fixture.path("source"), &refused),
        &refused,
        "already installed",
    );
}

test "plugin host: enable needs trust" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    var refused: Diagnostics = .{};
    try expect_refused(
        fixture.arena(),
        host.set(fixture.arena(), "demo", .enable, &refused),
        &refused,
        "needs the trust",
    );
}

test "plugin host: a trusted and enabled plugin loads and its tool runs" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    const outcome = try host.call_tool(
        fixture.arena(),
        "plugin__demo__greet",
        "{\"name\":\"Ada\"}",
        .{},
    );
    try testing.expectEqualStrings("{\"text\":\"tool.greet Ada {}\"}", outcome.text);
}

test "plugin host: a command runs command.<id> with its arguments" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    const outcome = try host.command(fixture.arena(), "demo", "hello", "{\"name\":\"Bo\"}");
    try testing.expectEqualStrings("{\"text\":\"command.hello Bo {}\"}", outcome.text);
}

test "plugin host: an invocation refuses unregistered operations and inactive plugins" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    const arena = fixture.arena();
    {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        const unregistered = try host.call(arena, "demo", "tool.hello", "{}");
        try testing.expect(unregistered.is_error);
        try testing.expectEqualStrings("plugin operation is not registered", unregistered.text);
        const absent = try host.call(arena, "gone", "tool.greet", "{}");
        try testing.expect(absent.is_error);
        try testing.expectEqualStrings("plugin is not active", absent.text);
    }
    try host.set(arena, "demo", .disable, null);
    const revoked = try host.command(arena, "demo", "hello", "{}");
    try testing.expect(revoked.is_error);
    try testing.expectEqualStrings("plugin is not active", revoked.text);
}

test "plugin host: the configuration goes to each call" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    try host.configure(fixture.arena(), "demo", "{\"k\":1}", null);
    try host.set(fixture.arena(), "demo", .trust, null);
    try host.set(fixture.arena(), "demo", .enable, null);
    try host.reload(fixture.arena(), null);
    const outcome = try host.call_tool(fixture.arena(), "plugin__demo__greet", "{}", .{});
    try testing.expectEqualStrings("{\"text\":\"tool.greet  {\\\"k\\\":1}\"}", outcome.text);
}

test "plugin host: a configuration that is not an object is refused" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    var refused: Diagnostics = .{};
    try expect_refused(
        fixture.arena(),
        host.configure(fixture.arena(), "demo", "[1]", &refused),
        &refused,
        "JSON object",
    );
}

test "plugin host: a content change drops the trust" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    try host.set(fixture.arena(), "demo", .trust, null);
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "state/plugins/demo/plugin.lua", .data = ENTRY ++ "\n" },
    );
    var refused: Diagnostics = .{};
    try expect_refused(
        fixture.arena(),
        host.set(fixture.arena(), "demo", .enable, &refused),
        &refused,
        "needs the trust",
    );
}

test "plugin host: a changed package does not load at the next reload" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "state/plugins/demo/plugin.lua", .data = ENTRY ++ "\n" },
    );
    try host.reload(fixture.arena(), null);
    try testing.expectEqual(@as(usize, 0), host.tool_entries().len);
}

test "plugin host: consent is kept for each working-tree root" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    var other = try fixture.host("/p/linked");
    defer other.deinit();
    try other.reload(fixture.arena(), null);
    try testing.expectEqual(@as(usize, 0), other.tool_entries().len);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: a global trust and enable load the plugin in every root" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(arena, try fixture.path("source"), null);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    try host.reload(arena, null);
    try testing.expectEqual(2, host.tool_entries().len);
    var other = try fixture.host("/q");
    defer other.deinit();
    try other.reload(arena, null);
    try testing.expectEqual(2, other.tool_entries().len);
    const report = try other.inspect(arena);
    try testing.expect(std.mem.find(u8, report, "\"trusted\":true,\"enabled\":true," ++
        "\"active\":true,\"error\":\"\",\"scope\":\"global\"") != null);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: a project disable beats a global enable and keeps the trust" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(arena, try fixture.path("source"), null);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    var other = try fixture.host("/q");
    defer other.deinit();
    try other.reload(arena, null);
    try other.set(arena, "demo", .disable, null);
    // The active plugin of that root stops at once; the other root keeps it.
    const stopped = try other.call_tool(arena, "plugin__demo__greet", "{}", .{});
    try testing.expectEqualStrings("plugin tool is not active", stopped.text);
    try other.reload(arena, null);
    try testing.expectEqual(0, other.tool_entries().len);
    try testing.expect(std.mem.find(u8, try other.inspect(arena), "\"trusted\":true," ++
        "\"enabled\":false,\"active\":false,\"error\":\"\",\"scope\":\"project\"") != null);
    try host.reload(arena, null);
    try testing.expectEqual(2, host.tool_entries().len);
    // The project row kept the global trust: a project enable needs no new trust.
    try other.set(arena, "demo", .enable, null);
    try other.reload(arena, null);
    try testing.expectEqual(2, other.tool_entries().len);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: a global disable leaves a root whose own row enables the plugin" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    try host.set_in(arena, "demo", .disable, .global, null);
    const kept = try host.call_tool(arena, "plugin__demo__greet", "{}", .{});
    try testing.expect(!kept.is_error);
    var other = try fixture.host("/q");
    defer other.deinit();
    try other.reload(arena, null);
    try testing.expectEqual(0, other.tool_entries().len);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: a global disable stops the active plugin of a root with no own row" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(arena, try fixture.path("source"), null);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    try host.reload(arena, null);
    try testing.expectEqual(2, host.tool_entries().len);
    try host.set_in(arena, "demo", .disable, .global, null);
    const stopped = try host.call_tool(arena, "plugin__demo__greet", "{}", .{});
    try testing.expectEqualStrings("plugin tool is not active", stopped.text);
    try host.reload(arena, null);
    try testing.expectEqual(0, host.tool_entries().len);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: the first own row copies the global configuration" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(arena, try fixture.path("source"), null);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    {
        // No command sets a global configuration; the store can hold one.
        var refusal: store.Refusal = .{};
        var db = try consent.open_store(host.store_path, &refusal);
        defer db.close();
        var global = try consent.read(arena, db, consent.GLOBAL_ROOT, "demo");
        global.config = "{\"k\":1}";
        try consent.write(arena, db, consent.GLOBAL_ROOT, "demo", global);
    }
    try host.set(arena, "demo", .disable, null);
    try host.set(arena, "demo", .enable, null);
    try host.reload(arena, null);
    const outcome = try host.call_tool(arena, "plugin__demo__greet", "{}", .{});
    try testing.expectEqualStrings("{\"text\":\"tool.greet  {\\\"k\\\":1}\"}", outcome.text);
    try testing.expect(std.mem.find(u8, try host.inspect(arena), "\"scope\":\"project\"") != null);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: a row made by plugin config ignores later global changes" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(arena, try fixture.path("source"), null);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    try host.configure(arena, "demo", "{\"k\":2}", null);
    try host.set_in(arena, "demo", .disable, .global, null);
    try host.reload(arena, null);
    try testing.expectEqual(2, host.tool_entries().len);
    const outcome = try host.call_tool(arena, "plugin__demo__greet", "{}", .{});
    try testing.expectEqualStrings("{\"text\":\"tool.greet  {\\\"k\\\":2}\"}", outcome.text);
    var other = try fixture.host("/q");
    defer other.deinit();
    try other.reload(arena, null);
    try testing.expectEqual(0, other.tool_entries().len);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: a changed package is trusted in neither scope" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    try host.set_in(arena, "demo", .trust, .global, null);
    try host.set_in(arena, "demo", .enable, .global, null);
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "state/plugins/demo/plugin.lua", .data = ENTRY ++ "\n" },
    );
    try host.reload(arena, null);
    try testing.expectEqual(0, host.tool_entries().len);
    var other = try fixture.host("/q");
    defer other.deinit();
    try other.reload(arena, null);
    try testing.expectEqual(0, other.tool_entries().len);
    var refused: Diagnostics = .{};
    try expect_refused(
        arena,
        host.set_in(arena, "demo", .enable, .global, &refused),
        &refused,
        "needs the trust",
    );
    try expect_refused(
        arena,
        other.set(arena, "demo", .enable, &refused),
        &refused,
        "needs the trust",
    );
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "plugin host: an untrusted global row runs nothing" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(arena, try fixture.path("source"), null);
    // A project trust is not a global trust: the global enable is refused.
    try host.set(arena, "demo", .trust, null);
    var refused: Diagnostics = .{};
    try expect_refused(
        arena,
        host.set_in(arena, "demo", .enable, .global, &refused),
        &refused,
        "needs the trust",
    );
    // A global row that enables with no trust of this content loads nowhere.
    {
        var refusal: store.Refusal = .{};
        var db = try consent.open_store(host.store_path, &refusal);
        defer db.close();
        try consent.write(arena, db, consent.GLOBAL_ROOT, "demo", .{
            .trusted = "00",
            .enabled = true,
        });
    }
    var other = try fixture.host("/q");
    defer other.deinit();
    try other.reload(arena, null);
    try testing.expectEqual(0, other.tool_entries().len);
    try testing.expect(std.mem.find(u8, try other.inspect(arena), "\"trusted\":false," ++
        "\"enabled\":true,\"active\":false,\"error\":\"\",\"scope\":\"global\"") != null);
}

test "plugin host: a failed reload keeps the old set and its plugins" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "state/plugins/demo/plugin.lua", .data = BAD_ENTRY },
    );
    try host.set(fixture.arena(), "demo", .trust, null);
    var refused: Diagnostics = .{};
    try expect_refused(fixture.arena(), host.reload(fixture.arena(), &refused), &refused, "twice");
    const outcome = try host.call_tool(
        fixture.arena(),
        "plugin__demo__greet",
        "{\"name\":\"Ada\"}",
        .{},
    );
    try testing.expect(!outcome.is_error);
}

test "plugin host: a disabled plugin's tool runs no more" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    try host.set(fixture.arena(), "demo", .disable, null);
    const outcome = try host.call_tool(fixture.arena(), "plugin__demo__greet", "{}", .{});
    try testing.expectEqualStrings("plugin tool is not active", outcome.text);
}

test "plugin host: a reload reads no content of a disabled package" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    try host.set(fixture.arena(), "demo", .disable, null);
    const inspected = try host.scan(fixture.arena(), .inspect);
    try testing.expectEqual(1, inspected.len);
    try testing.expectEqual(manifest_module.Runtime.lua, inspected[0].runtime.?);
    // The runtime comes only from the manifest: none means the reload did not read it.
    const reloaded = try host.scan(fixture.arena(), .reload);
    try testing.expectEqual(1, reloaded.len);
    try testing.expectEqual(@as(?manifest_module.Runtime, null), reloaded[0].runtime);
    try testing.expectEqualStrings("", reloaded[0].@"error");
    try host.reload(fixture.arena(), null);
    try testing.expectEqual(0, host.tool_entries().len);
}

test "plugin host: a reload of an unchanged native package loads its library once" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try write_native_fixture(&fixture, "state/plugins/hello-c");
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    for (0..3) |_| try host.reload(arena, null);
    // Each library load makes one instance: the later reloads use the first one.
    try testing.expectEqual(1, host.pin_count);
    const outcome = try host.call_tool(arena, "plugin__hello-c__greet", "{\"name\":\"Ada\"}", .{});
    try testing.expectEqualStrings("{\"text\":\"hello, Ada\"}", outcome.text);
}

test "plugin host: a native library that failed after its load does not load again" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    // A library with no plugin entry: it loads, then fails the handshake.
    const library = @import("test_options").fake_fff;
    try write_native_package(&fixture, "state/plugins/hello-c", NATIVE_MANIFEST, library);
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    var refused: Diagnostics = .{};
    const missing = "exports no ymir_plugin_entry";
    try expect_refused(arena, host.reload(arena, &refused), &refused, missing);
    refused = .{};
    try expect_refused(
        arena,
        host.reload(arena, &refused),
        &refused,
        "plugin hello-c: native plugin previously failed validation or create; " ++
            "fix content and retrust",
    );
    try testing.expectEqual(1, host.pin_count);
}

// no reference test: git grep -n snapshot a0301b53d -- src/plugin_host (host.odin:517-525
// loads a private copy of the hashed bytes; native_test.odin:85 only reopens that copy)
test "plugin host: a native library changed after its trust check does not load" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try write_native_fixture(&fixture, "state/plugins/hello-c");
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    const found = try host.scan(arena, .reload);
    try testing.expectEqual(1, found.len);
    try testing.expect(found[0].selected());
    // Another library takes the place of the trusted one after the check of the scan.
    const other = @import("test_options").fake_fff;
    try write_native_package(&fixture, "state/plugins/hello-c", NATIVE_MANIFEST, other);
    const root = try host.package_path(arena, found[0].id, found[0].location);
    var dir = try host.open_package(found[0]);
    defer dir.close(testing.io);
    const trust: Package.Trust = .{
        .id = found[0].id,
        .runtime = found[0].runtime.?,
        .fingerprint = found[0].fingerprint.?,
    };
    var package: Package = undefined;
    try testing.expectError(
        error.ContentChanged,
        host.load_native(&package, arena, dir, root, found[0], trust, null),
    );
    try testing.expectEqual(0, host.pin_count);
}

// no reference test: git grep -n source a0301b53d -- src/plugin_host/host.odin (host.odin:275,
// 280, 326 read the package once; no reference test changes it between the check and the load)
test "plugin host: a trusted Lua plugin whose manifest turns native after the check does not load" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try host.install(arena, try fixture.path("source"), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    const found = try host.scan(arena, .reload);
    try testing.expectEqual(1, found.len);
    try testing.expect(found[0].selected());
    // The manifest now names a native library in the same folder.
    const manifest = "{\"id\":\"demo\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
        "\"runtime\":\"native\",\"entry\":\"plugin.so\",\"roles\":\"server\"}";
    const library = @import("test_options").hello_c;
    try write_native_package(&fixture, "state/plugins/demo", manifest, library);
    const root = try host.package_path(arena, found[0].id, found[0].location);
    var dir = try host.open_package(found[0]);
    defer dir.close(testing.io);
    const trust: Package.Trust = .{
        .id = found[0].id,
        .runtime = found[0].runtime.?,
        .fingerprint = found[0].fingerprint.?,
    };
    var package: Package = undefined;
    try testing.expectError(
        error.ContentChanged,
        host.load_lua(&package, arena, dir, root, found[0], trust, null),
    );
}

// no reference test: git grep -n source a0301b53d -- src/plugin_host/host.odin (host.odin:275,
// 280, 326 read the package once; no reference test changes it between the check and the load)
test "plugin host: a trusted Lua plugin whose entry changed after the check does not load" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try host.install(arena, try fixture.path("source"), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    const found = try host.scan(arena, .reload);
    try testing.expectEqual(1, found.len);
    try testing.expect(found[0].selected());
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "state/plugins/demo/plugin.lua",
        .data = ENTRY ++ "\n-- changed after the trust check\n",
    });
    const root = try host.package_path(arena, found[0].id, found[0].location);
    var dir = try host.open_package(found[0]);
    defer dir.close(testing.io);
    const trust: Package.Trust = .{
        .id = found[0].id,
        .runtime = found[0].runtime.?,
        .fingerprint = found[0].fingerprint.?,
    };
    var package: Package = undefined;
    try testing.expectError(
        error.ContentChanged,
        host.load_lua(&package, arena, dir, root, found[0], trust, null),
    );
}

// no reference test: git grep -n snapshot a0301b53d -- src/plugin_host (host.odin:517-525
// writes the copy in a 0700 folder; host.odin:145 removes it on destroy)
test "plugin host: a native library loads from a private copy of the hashed bytes" {
    // A comptime skip: Windows file permissions have no toMode, so the body must not compile there.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    var host_live = true;
    defer if (host_live) host.deinit();
    const io = testing.io;
    const arena = fixture.arena();
    try write_native_fixture(&fixture, "state/plugins/hello-c");
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    try host.reload(arena, null);
    try testing.expectEqual(1, host.pin_count);
    const folder = try arena.print("state/{s}/{s}", .{
        Package.CACHE_FOLDER,
        &host.pins[0].cache_key,
    });
    const folder_stat = try fixture.tmp.dir.statFile(io, folder, .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.directory, folder_stat.kind);
    try testing.expectEqual(0o700, folder_stat.permissions.toMode() & 0o777);
    const cached_path = try arena.print("{s}/plugin.so", .{folder});
    const file_stat = try fixture.tmp.dir.statFile(io, cached_path, .{ .follow_symlinks = false });
    try testing.expectEqual(0o500, file_stat.permissions.toMode() & 0o777);
    const library = @import("test_options").hello_c;
    const expected = try Io.Dir.cwd().readFileAlloc(io, library, arena, .limited(FILE_BYTES_MAX));
    const copied = try fixture.tmp.dir.readFileAlloc(
        io,
        cached_path,
        arena,
        .limited(FILE_BYTES_MAX),
    );
    try testing.expectEqualSlices(u8, expected, copied);
    // The installed file goes; the loaded copy still answers.
    try fixture.tmp.dir.deleteFile(io, "state/plugins/hello-c/plugin.so");
    const outcome = try host.call_tool(arena, "plugin__hello-c__greet", "{\"name\":\"Ada\"}", .{});
    try testing.expectEqualStrings("{\"text\":\"hello, Ada\"}", outcome.text);
    host_live = false;
    host.deinit();
    // Content-addressed cache entry stays for reuse across restarts.
    try fixture.tmp.dir.access(io, cached_path, .{});
}

test "plugin host: native instances limit: a seventeenth content needs a restart" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    const library = @import("test_options").hello_c;
    for (0..NATIVE_PINS_MAX + 1) |version| {
        // The version is in the manifest, so each pass has another fingerprint.
        const manifest = try arena.print("{{\"id\":\"hello-c\",\"version\":\"{d}\"," ++
            "\"contract\":1,\"experimental\":true,\"runtime\":\"native\"," ++
            "\"entry\":\"plugin.so\",\"roles\":\"server\"}}", .{version});
        try write_native_package(&fixture, "state/plugins/hello-c", manifest, library);
        try host.set(arena, "hello-c", .trust, null);
        try host.set(arena, "hello-c", .enable, null);
        if (version < NATIVE_PINS_MAX) {
            try host.reload(arena, null);
            continue;
        }
        var refused: Diagnostics = .{};
        try expect_refused(
            arena,
            host.reload(arena, &refused),
            &refused,
            "plugin hello-c: native generation limit reached; restart required",
        );
    }
    try testing.expectEqual(NATIVE_PINS_MAX, host.pin_count);
    try testing.expectEqual(1, host.tool_entries().len);
}

const NativeTest = struct {
    const Native = @import("native_plugin.zig");

    const api: Native.Api = .{
        .struct_size = @sizeOf(Native.Api),
        .abi_major = Native.ABI_MAJOR,
        .abi_minor = Native.ABI_MINOR,
        .contract_major = Native.CONTRACT_MAJOR,
        .create = create,
        .invoke = invoke,
        .destroy = destroy,
    };

    fn entry(_: u32, _: u32) callconv(.c) ?*const Native.Api {
        return &api;
    }

    fn create(_: Native.String, context: ?*?*anyopaque) callconv(.c) i32 {
        context.?.* = null;
        return 0;
    }

    fn destroy(_: ?*anyopaque) callconv(.c) void {}

    fn invoke(
        _: ?*anyopaque,
        _: Native.String,
        input: Native.String,
        _: Native.String,
        emit: @import("ymir_plugin_h").ymir_plugin_emit,
        receiver: ?*anyopaque,
    ) callconv(.c) i32 {
        const json: Native.String = .{ .data = "{}", .len = 2 };
        switch (input.data[0]) {
            '0' => return 0,
            '1' => {
                emit.?(receiver, 0, json);
                return 5;
            },
            '2' => {
                emit.?(receiver, 0, json);
                emit.?(receiver, 0, json);
            },
            '3' => emit.?(receiver, 0, .{ .data = null, .len = 1 }),
            '4' => emit.?(receiver, 0, .{ .data = json.data, .len = Plugin.PAYLOAD_BYTES_MAX + 1 }),
            '5' => {
                emit.?(receiver, 1, .{ .data = "refused", .len = 7 });
                return 5;
            },
            else => emit.?(receiver, 0, json),
        }
        return 0;
    }
};

test "plugin host: a tool reports the native call result and never reads an invalid value" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    {
        const packages = try host.gpa.alloc(Package, 1);
        errdefer host.gpa.free(packages);
        var native: NativeTest.Native = undefined;
        try native.start(host.gpa, NativeTest.entry, "{}", null);
        packages[0] = .{
            .arena = .init(host.gpa),
            .manifest = .{
                .id = "demo",
                .version = "1",
                .runtime = .native,
                .entry = "unused",
                .roles = .server,
            },
            .runtime = .{ .native = native },
        };
        host.active = packages;
    }
    try host.registry.publish(arena, &.{.{
        .plugin = "demo",
        .descriptors = &.{.{ .tool = .{
            .id = "result",
            .description = "Gets the result.",
            .input_schema = "{}",
        } }},
    }}, null);
    const expected = [_][]const u8{
        "plugin demo: plugin must emit exactly one synchronous result",
        "plugin demo: native plugin returned status 5",
        "plugin demo: plugin must emit exactly one synchronous result",
        "plugin demo: plugin result pointer or length invalid",
        "plugin demo: plugin result pointer or length invalid",
        "plugin demo: refused",
    };
    for (expected, 0..) |message, input| {
        const outcome = try host.call_tool(
            arena,
            "plugin__demo__result",
            try arena.print("{d}", .{input}),
            .{},
        );
        try testing.expect(outcome.is_error);
        try testing.expectEqualStrings(message, outcome.text);
    }
    const valid = try host.call_tool(arena, "plugin__demo__result", "6", .{});
    try testing.expect(!valid.is_error);
    try testing.expectEqualStrings("{}", valid.text);
}

/// A native request hook: the body it returns is the built body with one more field, padded
/// with spaces to `pad_to` bytes.
const ProviderTest = struct {
    const Native = @import("native_plugin.zig");
    const MARK = "{\"mapped\":true,";
    var pad_to: usize = 0;

    const api: Native.Api = .{
        .struct_size = @sizeOf(Native.Api),
        .abi_major = Native.ABI_MAJOR,
        .abi_minor = Native.ABI_MINOR,
        .contract_major = Native.CONTRACT_MAJOR,
        .create = NativeTest.create,
        .invoke = invoke,
        .destroy = NativeTest.destroy,
    };

    fn entry(_: u32, _: u32) callconv(.c) ?*const Native.Api {
        return &api;
    }

    fn invoke(
        _: ?*anyopaque,
        _: Native.String,
        input: Native.String,
        _: Native.String,
        emit: @import("ymir_plugin_h").ymir_plugin_emit,
        receiver: ?*anyopaque,
    ) callconv(.c) i32 {
        const gpa = testing.allocator;
        const Built = struct { url: []const u8, body: []const u8 };
        const parsed = std.json.parseFromSlice(Built, gpa, input.data[0..@intCast(input.len)], .{
            .ignore_unknown_fields = true,
        }) catch return 1;
        defer parsed.deinit();
        const rest = parsed.value.body[1..];
        const body = gpa.alloc(u8, @max(pad_to, MARK.len + rest.len)) catch return 1;
        defer gpa.free(body);
        @memcpy(body[0..MARK.len], MARK);
        @memcpy(body[MARK.len..][0..rest.len], rest);
        @memset(body[MARK.len + rest.len ..], ' ');
        const Header = struct { name: []const u8, value: []const u8 };
        const output = std.json.Stringify.valueAlloc(gpa, .{
            .url = parsed.value.url,
            .headers = &[_]Header{},
            .body = body,
        }, .{}) catch return 1;
        defer gpa.free(output);
        emit.?(receiver, 0, .{ .data = output.ptr, .len = output.len });
        return 0;
    }
};

/// Activates the native `ProviderTest` plugin and publishes its provider `big` as entry 0.
fn publish_provider_test(host: *Host, arena: Allocator) !void {
    {
        const packages = try host.gpa.alloc(Package, 1);
        errdefer host.gpa.free(packages);
        var native: ProviderTest.Native = undefined;
        try native.start(host.gpa, ProviderTest.entry, "{}", null);
        packages[0] = .{
            .arena = .init(host.gpa),
            .manifest = .{
                .id = "demo",
                .version = "1",
                .runtime = .native,
                .entry = "unused",
                .roles = .server,
            },
            .runtime = .{ .native = native },
        };
        host.active = packages;
    }
    try host.registry.publish(arena, &.{.{
        .plugin = "demo",
        .descriptors = &.{.{ .provider = .{
            .id = "big",
            .wire = .anthropic,
            .base = "http://x",
            .hook = .response,
        } }},
    }}, null);
}

test "plugin host: a provider hook waits for another plugin call and is not refused" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try publish_provider_test(&host, fixture.arena());
    const Caller = struct {
        host: *Host,
        arena: Allocator,
        result: provider_hook.RequestError!@import("custom_wire.zig").Request = undefined,
        done: std.atomic.Value(bool) = .init(false),

        fn run(caller: *@This()) void {
            caller.result = provider_hook.request(caller.host.provider_link(0), caller.arena, .{
                .url = "https://x/v1/messages",
                .headers = &.{},
                .body = "{}",
                .model = "m",
                .credential = "k",
            });
            caller.done.store(true, .release);
        }
    };
    // Another plugin call holds the host while the hook call starts.
    host.mutex.lockUncancelable(host.io);
    var caller: Caller = .{ .host = &host, .arena = fixture.arena() };
    const thread = try std.Thread.spawn(.{}, Caller.run, .{&caller});
    // Let go when the hook call waits on the lock (`contended`) or has returned without it.
    // A futex wait here gets no wake: the waiter's swap to `contended` wakes nobody.
    const spins_max: u64 = 1 << 34;
    var spins: u64 = 0;
    while (host.mutex.state.load(.acquire) == .locked_once and !caller.done.load(.acquire)) {
        spins += 1;
        if (spins == spins_max) break;
        std.atomic.spinLoopHint();
    }
    host.mutex.unlock(host.io);
    thread.join();
    const mapped = try caller.result;
    try testing.expectEqualStrings(ProviderTest.MARK ++ "}", mapped.body);
}

test "plugin host: a native request hook maps a body over 1 MiB and refuses one over 32 MiB" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try publish_provider_test(&host, arena);
    const link = host.provider_link(0);
    const limit = Plugin.REQUEST_BODY_BYTES_MAX;
    var built: @import("custom_wire.zig").Built = .{
        .url = "https://x/v1/messages",
        .headers = &.{},
        .body = "{}",
        .model = "m",
        .credential = "k",
    };
    // 3 MiB, 12 MiB and a body that the plugin grows to the limit itself pass.
    for ([_]u32{ 3 << 20, 12 << 20, limit - (ProviderTest.MARK.len - 1) }) |size| {
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const body = try memory.allocator().alloc(u8, size);
        @memset(body, 'a');
        body[0] = '{';
        built.body = body;
        const mapped = try provider_hook.request(link, memory.allocator(), built);
        if (size > 12 << 20) try testing.expectEqual(limit, mapped.body.len);
        try testing.expectEqual(size - 1 + ProviderTest.MARK.len, mapped.body.len);
        try testing.expect(std.mem.startsWith(u8, mapped.body, ProviderTest.MARK));
        try testing.expect(std.mem.eql(u8, body[1..], mapped.body[ProviderTest.MARK.len..]));
    }
    // A built body over the limit does not reach the plugin.
    const over = try arena.alloc(u8, limit + 1);
    @memset(over, 'a');
    over[0] = '{';
    built.body = over;
    try testing.expectError(error.RequestTooLarge, provider_hook.request(link, arena, built));
    // A body over the limit from the plugin is refused too.
    built.body = "{}";
    ProviderTest.pad_to = limit + 1;
    defer ProviderTest.pad_to = 0;
    try testing.expectError(error.RequestTooLarge, provider_hook.request(link, arena, built));
}

test "plugin host: a response hook gets an answer over 1 MiB" {
    const Fake = struct {
        input_bytes: usize = 0,

        fn invoke(
            context: *anyopaque,
            _: Allocator,
            _: provider_hook.Owner,
            phase: provider_hook.Phase,
            input: []const u8,
        ) provider_hook.Error![]const u8 {
            const fake: *@This() = @ptrCast(@alignCast(context));
            if (phase != .response) return error.HookWrongHook;
            fake.input_bytes = input.len;
            return "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\"}]}";
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try arena.alloc(u8, 2 << 20);
    @memset(text, 'a');
    var blocks = [_]@import("../providers/types.zig").Block{.{ .text = text }};
    var fake: Fake = .{};
    const link: provider_hook.Link = .{
        .context = &fake,
        .owner = .{ .entry = @fromBackingInt(0), .generation = 0 },
        .invoke_fn = Fake.invoke,
    };
    try provider_hook.response(link, arena, &blocks, &.{});
    try testing.expect(fake.input_bytes > text.len);
}

test "plugin host: inspect lists the consent and makes no consent store" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try host.install(fixture.arena(), try fixture.path("source"), null);
    const report = try host.inspect(fixture.arena());
    try testing.expect(std.mem.find(u8, report, "\"id\":\"demo\",\"version\":\"1\"," ++
        "\"runtime\":\"lua\",\"roles\":\"server\",\"trusted\":false,\"enabled\":false," ++
        "\"active\":false") != null);
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "state/plugins.db", .{}),
    );
}

test "plugin host: inspect shows an active plugin" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    try fixture.activate(&host);
    const report = try host.inspect(fixture.arena());
    try testing.expect(
        std.mem.find(u8, report, "\"trusted\":true,\"enabled\":true,\"active\":true") != null,
    );
}
/// A service tool: `tool.search` builds two GET requests from the arguments, and
/// `tool.search.response` returns what it got.
const SERVICE_ENTRY =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({
    \\      {kind = "tool", id = "search", description = "Searches", input_schema = "{}",
    \\       service_version = 1, base = "https://jira.example/", key_env = "YMIR_TEST_KEY"},
    \\      {kind = "tool", id = "bad", description = "Escapes", input_schema = "{}",
    \\       service_version = 1, base = "https://jira.example", key_env = "YMIR_TEST_KEY"}}))
    \\  end
    \\  if operation == "tool.search" then
    \\    local q = ymir.json.decode(input).q
    \\    return ymir.json.encode({kind = "http", timeout_ms = 5000, requests = ymir.json.array({
    \\      {method = "GET", path = "/rest/search?q=" .. q},
    \\      {method = "POST", path = "/rest/issue", body = "{}", headers = ymir.json.array({{name = "Content-Type", value = "application/json"}})}})})
    \\  end
    \\  if operation == "tool.bad" then
    \\    return ymir.json.encode({kind = "http", requests = ymir.json.array({{method = "GET", path = "//evil.example/x"}})})
    \\  end
    \\  if operation == "tool.search.response" then return ymir.json.encode({got = input}) end
    \\  error("no operation " .. operation)
    \\end
;

/// Records each send and answers 200 with the request path, or fails every send.
const FakeTransport = struct {
    sends: u32 = 0,
    fail: bool = false,
    url: [128]u8 = undefined,
    url_len: u8 = 0,
    authorization: [64]u8 = undefined,
    authorization_len: u8 = 0,

    fn transport(fake: *FakeTransport) service_module.Transport {
        return .{ .context = fake, .send_fn = send, .exchange_fn = exchange };
    }

    fn exchange(
        _: *anyopaque,
        _: Allocator,
        _: service_module.WebSocket,
    ) service_module.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }

    fn send(
        context: *anyopaque,
        arena: Allocator,
        request: service_module.Send,
    ) service_module.Transport.Error!service_module.Response {
        const fake: *FakeTransport = @ptrCast(@alignCast(context));
        fake.sends += 1;
        if (fake.fail) return error.Transport;
        fake.url_len = @intCast(@min(request.url.len, fake.url.len));
        @memcpy(fake.url[0..fake.url_len], request.url[0..fake.url_len]);
        fake.authorization_len = @intCast(@min(request.authorization.len, fake.authorization.len));
        @memcpy(
            fake.authorization[0..fake.authorization_len],
            request.authorization[0..fake.authorization_len],
        );
        return .{ .status = if (request.method == .POST)
            201
        else
            200, .body = try arena.dupe(u8, request.url[request.origin.len..]) };
    }
};

/// The credential `YMIR_TEST_KEY`, or none.
fn test_credential(context: *const anyopaque, name: []const u8) ?[]const u8 {
    const present: *const bool = @ptrCast(@alignCast(context));
    if (!present.* or !std.mem.eql(u8, name, "YMIR_TEST_KEY")) return null;
    return "secret-token";
}

const CREDENTIAL_SET: bool = true;
const CREDENTIAL_UNSET: bool = false;

fn service_host(fixture: *Fixture, fake: *FakeTransport, credential: *const bool) !Host {
    try fixture.write_source(MANIFEST, SERVICE_ENTRY);
    var host_state = try fixture.host_with(fixture.base, .{
        .transport = fake.transport(),
        .credentials = .{ .context = credential, .get_fn = test_credential },
    });
    errdefer host_state.deinit();
    try fixture.activate(&host_state);
    return host_state;
}

test "plugin host: a service tool sends its requests with the credential and maps the responses" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: FakeTransport = .{};
    var host_state = try service_host(&fixture, &fake, &CREDENTIAL_SET);
    defer host_state.deinit();
    const outcome = try host_state.call_tool(
        fixture.arena(),
        "plugin__demo__search",
        "{\"q\":\"a%20b\"}",
        .{},
    );
    try testing.expect(!outcome.is_error);
    try testing.expectEqual(@as(u32, 2), fake.sends);
    try testing.expectEqualStrings("https://jira.example/rest/issue", fake.url[0..fake.url_len]);
    try testing.expectEqualStrings(
        "Bearer secret-token",
        fake.authorization[0..fake.authorization_len],
    );
    // The response callback gets the statuses and bodies in request order, never the credential.
    try testing.expect(std.mem.find(
        u8,
        outcome.text,
        "{\\\"status\\\":200,\\\"body\\\":\\\"/rest/search?q=a%20b\\\"},{\\\"status\\\":201",
    ) != null);
    try testing.expect(std.mem.find(u8, outcome.text, "secret-token") == null);
}

test "plugin host: a service envelope that leaves the origin sends nothing" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: FakeTransport = .{};
    var host_state = try service_host(&fixture, &fake, &CREDENTIAL_SET);
    defer host_state.deinit();
    const outcome = try host_state.call_tool(fixture.arena(), "plugin__demo__bad", "{}", .{});
    try testing.expect(outcome.is_error);
    try testing.expectEqualStrings("plugin service: invalid service request", outcome.text);
    try testing.expectEqual(@as(u32, 0), fake.sends);
}

test "plugin host: a service tool with no credential sends nothing" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: FakeTransport = .{};
    var host_state = try service_host(&fixture, &fake, &CREDENTIAL_UNSET);
    defer host_state.deinit();
    const outcome = try host_state.call_tool(
        fixture.arena(),
        "plugin__demo__search",
        "{\"q\":\"a\"}",
        .{},
    );
    try testing.expect(outcome.is_error);
    try testing.expectEqualStrings(service_module.Failure.no_credential.text(), outcome.text);
    try testing.expectEqual(@as(u32, 0), fake.sends);
}

test "plugin host: a failed service request stops the operation and is not sent again" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: FakeTransport = .{ .fail = true };
    var host_state = try service_host(&fixture, &fake, &CREDENTIAL_SET);
    defer host_state.deinit();
    const outcome = try host_state.call_tool(
        fixture.arena(),
        "plugin__demo__search",
        "{\"q\":\"a\"}",
        .{},
    );
    try testing.expect(outcome.is_error);
    try testing.expectEqualStrings("plugin service: service transport failed", outcome.text);
    try testing.expectEqual(@as(u32, 1), fake.sends);
}

test "plugin host: a command call of a service plugin sends nothing" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: FakeTransport = .{};
    var host_state = try service_host(&fixture, &fake, &CREDENTIAL_SET);
    defer host_state.deinit();
    _ = try host_state.command(fixture.arena(), "demo", "search", "{}");
    try testing.expectEqual(@as(u32, 0), fake.sends);
}

test "plugin host: install and policy changes refuse reserved Windows ids and native" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    for ([_][]const u8{ "con", "CON", "nul", "com1", "lpt1", "aux", "prn", "native" }) |id| {
        const manifest = try arena.print(
            "{{\"id\":\"{s}\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
                "\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}}",
            .{id},
        );
        try fixture.write_source(manifest, ENTRY);
        try testing.expectError(
            error.SourceRefused,
            host.install(arena, try fixture.path("source"), null),
        );
        try testing.expectError(error.IdInvalid, host.set(arena, id, .trust, null));
    }
}

test "plugin host: a pinned native plugin with a tampered manifest does not load" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try write_native_fixture(&fixture, "state/plugins/hello-c");
    try host.set(arena, "hello-c", .trust, null);
    try host.set(arena, "hello-c", .enable, null);
    try host.reload(arena, null);
    try testing.expectEqual(1, host.pin_count);
    const found = try host.scan(arena, .reload);
    try testing.expectEqual(1, found.len);
    const tampered = "{\"id\":\"other-id\",\"version\":\"1\",\"contract\":1," ++
        "\"experimental\":true,\"runtime\":\"native\",\"entry\":\"plugin.so\"," ++
        "\"roles\":\"server\"}";
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "state/plugins/hello-c/plugin.json", .data = tampered },
    );
    const root = try host.package_path(arena, found[0].id, found[0].location);
    var dir = try host.open_package(found[0]);
    defer dir.close(testing.io);
    const trust: Package.Trust = .{
        .id = found[0].id,
        .runtime = found[0].runtime.?,
        .fingerprint = found[0].fingerprint.?,
    };
    var package: Package = undefined;
    try testing.expectError(
        error.ContentChanged,
        host.load_native(&package, arena, dir, root, found[0], trust, null),
    );
}

test "plugin host: a service tool on a host with no service I/O fails" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write_source(MANIFEST, SERVICE_ENTRY);
    var host_state = try fixture.host(fixture.base);
    defer host_state.deinit();
    try fixture.activate(&host_state);
    const outcome = try host_state.call_tool(
        fixture.arena(),
        "plugin__demo__search",
        "{\"q\":\"a\"}",
        .{},
    );
    try testing.expect(outcome.is_error);
    try testing.expectEqualStrings(
        "this server sends no service requests for plugin tools",
        outcome.text,
    );
}

test "plugin host: reload waits out a brief exclusive lock on plugins.db" {
    try skip_on_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var host = try fixture.host("/p");
    defer host.deinit();
    const arena = fixture.arena();
    try fixture.activate(&host);
    try testing.expect(host.active_index("demo") != null);
    var refusal: store.Refusal = .{};
    var writer = try consent.open_store(host.store_path, &refusal);
    defer writer.close();
    // Hold an exclusive lock (blocking readers too) longer than the 50 ms read-only timeout.
    try writer.exec("PRAGMA locking_mode = EXCLUSIVE");
    try writer.exec("BEGIN EXCLUSIVE");
    try writer.exec("DELETE FROM plugin_policy WHERE plugin_id = '__lock_test__'");
    const Holder = struct {
        db: *sqlite.Db,
        fn release(self: *@This()) void {
            testing.io.sleep(.fromMilliseconds(150), .awake) catch |err| {
                std.log.warn("plugin lock sleep: {t}", .{err});
                return;
            };
            self.db.exec("COMMIT") catch |err|
                std.log.warn("plugin lock commit: {t}", .{err});
            self.db.exec("PRAGMA locking_mode = NORMAL") catch |err|
                std.log.warn("plugin lock mode: {t}", .{err});
            self.db.exec("SELECT 1 FROM plugin_policy LIMIT 1") catch |err|
                std.log.warn("plugin lock read: {t}", .{err});
        }
    };
    var holder: Holder = .{ .db = &writer };
    const thread = try std.Thread.spawn(.{}, Holder.release, .{&holder});
    defer thread.join();
    try host.reload(arena, null);
    try testing.expect(host.active_index("demo") != null);
}
