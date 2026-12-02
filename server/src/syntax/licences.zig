//! The licences of the grammars built into the server, for a client's About page
//! (`server_info.grammars` of the initialize reply). The revisions are the pins of build.zig.zon
//! and of server/vendor/tree_sitter/*/ORIGIN.md; the licences are the ones THIRD_PARTY.md names.
const std = @import("std");
const grammars = @import("grammars.zig");
const protocol = @import("../wire/protocol.zig");

pub const Builtin = grammars.Builtin;

const Source = struct {
    /// owner/name on github.com.
    repo: []const u8,
    /// A 40-character commit, or a release version.
    revision: []const u8,
    licence: []const u8 = "MIT",
};

const SOURCES = std.EnumArray(Builtin, Source).init(.{
    .lua = .{
        .repo = "tree-sitter-grammars/tree-sitter-lua",
        .revision = "10fe0054734eec83049514ea2e718b2a56acd0c9",
    },
    .go = .{
        .repo = "tree-sitter/tree-sitter-go",
        .revision = "1547678a9da59885853f5f5cc8a99cc203fa2e2c",
    },
    .rust = .{
        .repo = "tree-sitter/tree-sitter-rust",
        .revision = "77a3747266f4d621d0757825e6b11edcbf991ca5",
    },
    .cpp = .{
        .repo = "tree-sitter/tree-sitter-cpp",
        .revision = "f41e1a044c8a84ea9fa8577fdd2eab92ec96de02",
    },
    .java = .{
        .repo = "tree-sitter/tree-sitter-java",
        .revision = "94703d5a6bed02b98e438d7cad1136c01a60ba2c",
    },
    .csharp = .{
        .repo = "tree-sitter/tree-sitter-c-sharp",
        .revision = "485f0bae0274ac9114797fc10db6f7034e4086e3",
    },
    .ruby = .{
        .repo = "tree-sitter/tree-sitter-ruby",
        .revision = "71bd32fb7607035768799732addba884a37a6210",
    },
    .php = .{
        .repo = "tree-sitter/tree-sitter-php",
        .revision = "5b5627faaa290d89eb3d01b9bf47c3bb9e797dea",
    },
    // The crate tree-sitter-zig 1.1.2 of build.zig.zon.
    .zig = .{ .repo = "tree-sitter-grammars/tree-sitter-zig", .revision = "1.1.2" },
    .yaml = .{
        .repo = "tree-sitter-grammars/tree-sitter-yaml",
        .revision = "7708026449bed86239b1cd5bce6e3c34dbca6415",
    },
    .odin = .{
        .repo = "tree-sitter-grammars/tree-sitter-odin",
        .revision = "d2ca8efb4487e156a60d5bd6db2598b872629403",
    },
    .javascript = .{
        .repo = "tree-sitter/tree-sitter-javascript",
        .revision = "58404d8cf191d69f2674a8fd507bd5776f46cb11",
    },
    .typescript = .{
        .repo = "tree-sitter/tree-sitter-typescript",
        .revision = "75b3874edb2dc714fb1fd77a32013d0f8699989f",
    },
    .c = .{
        .repo = "tree-sitter/tree-sitter-c",
        .revision = "b780e47fc780ddc8da13afa35a3f4ed5c157823d",
    },
    .python = .{
        .repo = "tree-sitter/tree-sitter-python",
        .revision = "293fdc02038ee2bf0e2e206711b69c90ac0d413f",
    },
    .json = .{
        .repo = "tree-sitter/tree-sitter-json",
        .revision = "254c42a6476413b776221e03982ac8ae159eeb72",
    },
    .markdown = .{
        .repo = "tree-sitter-grammars/tree-sitter-markdown",
        .revision = "41ff24a6c775492c543b09228aeb98d1cd2b3a0f",
    },
    .bash = .{
        .repo = "tree-sitter/tree-sitter-bash",
        .revision = "a06c2e4415e9bc0346c6b86d401879ffb44058f7",
    },
    .tsx = .{
        .repo = "tree-sitter/tree-sitter-typescript",
        .revision = "75b3874edb2dc714fb1fd77a32013d0f8699989f",
    },
    .toml = .{
        .repo = "tree-sitter/tree-sitter-toml",
        .revision = "342d9be207c2dba869b9967124c679b5e6fd0ebe",
    },
    .html = .{
        .repo = "tree-sitter/tree-sitter-html",
        .revision = "bfa075d83c6b97cd48440b3829ab8d24a2319809",
    },
    .css = .{
        .repo = "tree-sitter/tree-sitter-css",
        .revision = "dda5cfc5722c429eaba1c910ca32c2c0c5bb1a3f",
    },
    .dockerfile = .{
        .repo = "camdencheek/tree-sitter-dockerfile",
        .revision = "868e44ce378deb68aac902a9db68ff82d2299dd0",
    },
    .make = .{
        .repo = "tree-sitter-grammars/tree-sitter-make",
        .revision = "5e9e8f8ff3387b0edcaa90f46ddf3629f4cfeb1d",
    },
    .gitignore = .{
        .repo = "shunsambongi/tree-sitter-gitignore",
        .revision = "f4685bf11ac466dd278449bcfe5fd014e94aa504",
    },
    .gitattributes = .{
        .repo = "tree-sitter-grammars/tree-sitter-gitattributes",
        .revision = "1b7af09d45b579f9f288453b95ad555f1f431645",
    },
    .gitconfig = .{
        .repo = "the-mikedavis/tree-sitter-git-config",
        .revision = "3a61756a81a86291a0f48e3eeeaa0692b9981aa9",
    },
});

const COMMIT_BYTES = 40;

/// A commit shows as its first 8 characters, a release version whole.
/// reference: src/syntax_tree/licences.odin:60.
fn version_of(revision: []const u8) []const u8 {
    return if (revision.len == COMMIT_BYTES) revision[0..8] else revision;
}

const ZED_CORE_REV = "125ca867";
const ZED_CORE_REPO = "github.com/zed-industries/zed";

fn zed_core_query(comptime name: []const u8) protocol.GrammarLicence {
    return .{
        .name = name ++ " queries",
        .version = ZED_CORE_REV,
        .licence = "GPL-3.0",
        .repo = ZED_CORE_REPO,
    };
}

/// Every query file shipped under server/src/syntax/queries/ with its own source, version and
/// licence (separate from linked parser code). reference: src/syntax_tree/licences.odin:63-75.
pub const QUERIES = [_]protocol.GrammarLicence{
    zed_core_query("c"),
    zed_core_query("cpp"),
    zed_core_query("css"),
    zed_core_query("go"),
    .{
        .name = "html queries",
        .version = "0.3.2",
        .licence = "GPL-3.0",
        .repo = "github.com/zed-extensions/html",
    },
    zed_core_query("javascript"),
    zed_core_query("json"),
    zed_core_query("markdown"),
    zed_core_query("python"),
    zed_core_query("rust"),
    zed_core_query("typescript"),
    zed_core_query("yaml"),
    .{
        .name = "csharp queries",
        .version = "1.2.2",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/csharp",
    },
    .{
        .name = "java queries",
        .version = "6.8.30",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/java",
    },
    .{
        .name = "kotlin queries",
        .version = "0.3.4",
        .licence = "MIT",
        .repo = "github.com/zed-extensions/kotlin",
    },
    .{
        .name = "lua queries",
        .version = "0.1.11",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/lua",
    },
    .{
        .name = "odin queries",
        .version = "0.3.16",
        .licence = "MIT",
        .repo = "github.com/zed-extensions/odin",
    },
    .{
        .name = "php queries",
        .version = "0.5.4",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/php",
    },
    .{
        .name = "ruby queries",
        .version = "0.16.22",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/ruby",
    },
    .{
        .name = "swift queries",
        .version = "0.4.11",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/swift",
    },
    .{
        .name = "zig queries",
        .version = "0.4.2",
        .licence = "Apache-2.0",
        .repo = "github.com/zed-extensions/zig",
    },
    .{
        .name = "gitignore queries",
        .version = "c63c6c02",
        .licence = "Apache-2.0",
        .repo = "github.com/d1y/git_firefly",
    },
};

/// Each built-in grammar, then each shipped query with its own licence.
/// reference: src/syntax_tree/licences.odin:55-75.
pub const GRAMMARS: [std.enums.values(Builtin).len + QUERIES.len]protocol.GrammarLicence = list: {
    var out: [std.enums.values(Builtin).len + QUERIES.len]protocol.GrammarLicence = undefined;
    for (std.enums.values(Builtin), 0..) |builtin, index| {
        const source = SOURCES.get(builtin);
        out[index] = .{
            .name = @tagName(builtin),
            .version = version_of(source.revision),
            .licence = source.licence,
            .repo = "github.com/" ++ source.repo,
        };
    }
    const base = std.enums.values(Builtin).len;
    for (QUERIES, 0..) |q, qi| out[base + qi] = q;
    break :list out;
};

const DownloadSource = struct {
    name: []const u8,
    repo: []const u8,
    licence: []const u8,
    queries_licence: []const u8,
};

const DOWNLOAD_SOURCES = std.EnumArray(grammars.Download, DownloadSource).init(.{
    .perl = .{
        .name = "Perl",
        .repo = "tree-sitter-perl/tree-sitter-perl",
        .licence = "MIT",
        .queries_licence = "MIT",
    },
    .kotlin = .{
        .name = "Kotlin",
        .repo = "fwcd/tree-sitter-kotlin",
        .licence = "MIT",
        .queries_licence = "MIT",
    },
    .swift = .{
        .name = "Swift",
        .repo = "alex-pinkus/tree-sitter-swift",
        .licence = "MIT",
        .queries_licence = "Apache-2.0",
    },
});

const LOCAL_DIR = "local";
const INDEX_FILE = "index.json";
const META_FILE = "meta.json";
const INSTALLED_MAX = 128;
const ENTRIES_MAX = 256;
const META_BYTES_MAX = 64 * 1024;

const LocalMeta = struct {
    name: []const u8 = "",
    licence: []const u8 = "",
    repo: []const u8 = "",
};

const StoreMeta = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    licence: []const u8 = "",
    queries_licence: []const u8 = "",
    repo: []const u8 = "",
};

const IndexEntry = struct { version: []const u8 = "" };
const Index = struct { langs: std.json.ArrayHashMap(IndexEntry) = .{} };

fn trim_scheme(url: []const u8) []const u8 {
    if (std.mem.startsWith(u8, url, "https://")) return url["https://".len..];
    if (std.mem.startsWith(u8, url, "http://")) return url["http://".len..];
    return url;
}

fn combine_licence(
    arena: std.mem.Allocator,
    parser: []const u8,
    queries: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (queries.len == 0) return parser;
    return std.fmt.allocPrint(arena, "{s} (parser); {s} (queries)", .{ parser, queries });
}

fn less_by_name(_: void, a: protocol.GrammarLicence, b: protocol.GrammarLicence) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Reads local and store-installed grammars under `grammar_root`, sorted by name.
/// Local grammars (`<id>/local`) take precedence over `index.json` entries for the same id.
/// reference: src/syntax_tree/licences.odin:78-102.
pub fn read_installed(
    arena: std.mem.Allocator,
    io: std.Io,
    grammar_root: []const u8,
) std.mem.Allocator.Error![]const protocol.GrammarLicence {
    if (grammar_root.len == 0) return &.{};
    const cwd = std.Io.Dir.cwd();
    var out: std.ArrayList(protocol.GrammarLicence) = .empty;
    var local_ids: std.ArrayList([]const u8) = .empty;

    if (cwd.openDir(io, grammar_root, .{ .iterate = true })) |dir_val| {
        var dir = dir_val;
        defer dir.close(io);
        var it = dir.iterate();
        var seen: u32 = 0;
        while (seen < ENTRIES_MAX and out.items.len < INSTALLED_MAX) : (seen += 1) {
            const entry = (it.next(io) catch break) orelse break;
            if (entry.kind != .directory) continue;
            const local_dir = try std.fs.path.join(
                arena,
                &.{ grammar_root, entry.name, LOCAL_DIR },
            );
            cwd.access(io, local_dir, .{}) catch continue;
            const id = try arena.dupe(u8, entry.name);
            try local_ids.append(arena, id);
            var meta: LocalMeta = .{};
            const mpath = try std.fs.path.join(arena, &.{ local_dir, META_FILE });
            if (cwd.readFileAlloc(io, mpath, arena, .limited(META_BYTES_MAX))) |data| {
                meta = std.json.parseFromSliceLeaky(
                    LocalMeta,
                    arena,
                    data,
                    .{ .ignore_unknown_fields = true },
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => .{},
                };
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
            const name = if (meta.name.len > 0) meta.name else id;
            try out.append(arena, .{
                .name = name,
                .version = LOCAL_DIR,
                .licence = meta.licence,
                .repo = trim_scheme(meta.repo),
                .installed = true,
                .local = true,
            });
        }
    } else |_| {}

    const index_path = try std.fs.path.join(arena, &.{ grammar_root, INDEX_FILE });
    if (cwd.readFileAlloc(io, index_path, arena, .limited(META_BYTES_MAX))) |index_data| {
        const index = std.json.parseFromSliceLeaky(
            Index,
            arena,
            index_data,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Index{},
        };
        var it = index.langs.map.iterator();
        while (it.next()) |kv| {
            if (out.items.len >= INSTALLED_MAX) break;
            const id = kv.key_ptr.*;
            const entry = kv.value_ptr.*;
            if (entry.version.len == 0) continue;
            var is_local = false;
            for (local_ids.items) |lid| {
                if (std.mem.eql(u8, lid, id)) {
                    is_local = true;
                    break;
                }
            }
            if (is_local) continue;

            const mpath = try std.fs.path.join(
                arena,
                &.{ grammar_root, id, entry.version, META_FILE },
            );
            if (cwd.readFileAlloc(io, mpath, arena, .limited(META_BYTES_MAX))) |mdata| {
                const meta = std.json.parseFromSliceLeaky(
                    StoreMeta,
                    arena,
                    mdata,
                    .{ .ignore_unknown_fields = true },
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const name = if (meta.name.len > 0)
                    meta.name
                else if (grammars.known_of_id(id)) |k| switch (k) {
                    .download => |dl| DOWNLOAD_SOURCES.get(dl).name,
                    .builtin => id,
                } else id;
                const ver = if (meta.version.len > 0) meta.version else version_of(entry.version);
                const lic = try combine_licence(arena, meta.licence, meta.queries_licence);
                try out.append(arena, .{
                    .name = name,
                    .version = ver,
                    .licence = lic,
                    .repo = trim_scheme(meta.repo),
                    .installed = true,
                    .local = false,
                });
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const known = grammars.known_of_id(id) orelse continue;
                    switch (known) {
                        .download => |dl| {
                            const src = DOWNLOAD_SOURCES.get(dl);
                            const lic = try combine_licence(
                                arena,
                                src.licence,
                                src.queries_licence,
                            );
                            const repo = try std.fmt.allocPrint(
                                arena,
                                "github.com/{s}",
                                .{src.repo},
                            );
                            try out.append(arena, .{
                                .name = src.name,
                                .version = version_of(entry.version),
                                .licence = lic,
                                .repo = repo,
                                .installed = true,
                                .local = false,
                            });
                        },
                        .builtin => continue,
                    }
                },
            }
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    std.mem.sort(protocol.GrammarLicence, out.items, {}, less_by_name);
    return out.items;
}

// reference: src/syntax_tree/licences.odin:63-75 (query rows have their own version, licence and
// repository, separate from the linked parser code).
test "licences: GRAMMARS lists every built-in grammar and every shipped query" {
    const expected = [_]protocol.GrammarLicence{
        .{
            .name = "c queries",
            .version = "125ca867",
            .licence = "GPL-3.0",
            .repo = "github.com/zed-industries/zed",
        },
        .{
            .name = "lua queries",
            .version = "0.1.11",
            .licence = "Apache-2.0",
            .repo = "github.com/zed-extensions/lua",
        },
        .{
            .name = "odin queries",
            .version = "0.3.16",
            .licence = "MIT",
            .repo = "github.com/zed-extensions/odin",
        },
        .{
            .name = "zig queries",
            .version = "0.4.2",
            .licence = "Apache-2.0",
            .repo = "github.com/zed-extensions/zig",
        },
        .{
            .name = "gitignore queries",
            .version = "c63c6c02",
            .licence = "Apache-2.0",
            .repo = "github.com/d1y/git_firefly",
        },
        .{
            .name = "kotlin queries",
            .version = "0.3.4",
            .licence = "MIT",
            .repo = "github.com/zed-extensions/kotlin",
        },
        .{
            .name = "swift queries",
            .version = "0.4.11",
            .licence = "Apache-2.0",
            .repo = "github.com/zed-extensions/swift",
        },
    };
    try std.testing.expectEqual(std.enums.values(Builtin).len + 22, GRAMMARS.len);
    for (expected) |want| {
        var found = false;
        for (GRAMMARS) |got| {
            if (!std.mem.eql(u8, got.name, want.name)) continue;
            try std.testing.expectEqualStrings(want.version, got.version);
            try std.testing.expectEqualStrings(want.licence, got.licence);
            try std.testing.expectEqualStrings(want.repo, got.repo);
            found = true;
            break;
        }
        try std.testing.expect(found);
    }
}
