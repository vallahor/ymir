//! The grammar tables: the grammars built into the binary (build.zig compiles their pinned
//! `parser.c` and `scanner.c`) and the grammars ymir downloads and compiles on demand, each with
//! its outline query and the file extensions it reads. MANIFEST lists the sha256 of every source.
const std = @import("std");
const assert = std.debug.assert;
const ts = @import("ts.zig");
const DefKind = @import("../scout/finder.zig").DefKind;

/// The grammars compiled into the binary. build.zig lists the same ids (`BUILTIN_GRAMMARS`).
pub const Builtin = enum { lua, go, rust, cpp, java, csharp, ruby, php, zig, yaml, odin };

/// The grammars ymir downloads and compiles when a file needs one.
pub const Download = enum { c, python, javascript, json };

extern fn tree_sitter_odin() *const ts.Language;
extern fn tree_sitter_lua() *const ts.Language;
extern fn tree_sitter_go() *const ts.Language;
extern fn tree_sitter_rust() *const ts.Language;
extern fn tree_sitter_cpp() *const ts.Language;
extern fn tree_sitter_java() *const ts.Language;
extern fn tree_sitter_c_sharp() *const ts.Language;
extern fn tree_sitter_ruby() *const ts.Language;
extern fn tree_sitter_php() *const ts.Language;
extern fn tree_sitter_zig() *const ts.Language;
extern fn tree_sitter_yaml() *const ts.Language;

/// Which of two highlight patterns that capture the same node wins: the first one in the
/// query (the tree-sitter CLI convention) or the last one (the queries that list a general
/// pattern first and its special cases after it).
pub const Precedence = enum { first, last };

pub const BuiltinEntry = struct {
    language: *const fn () callconv(.c) *const ts.Language,
    /// The outline query (Zed's `outline.scm` captures: @item, @name, @context).
    outline: []const u8,
    extensions: []const []const u8,
    /// The pinned highlight query (build.zig embeds it as `<dependency>_highlights`).
    highlights: []const u8,
    precedence: Precedence = .first,
};

pub const BUILTINS = std.EnumArray(Builtin, BuiltinEntry).init(.{
    .odin = .{
        .language = tree_sitter_odin,
        .outline = @embedFile("queries/odin/outline.scm"),
        .extensions = &.{"odin"},
        .highlights = @embedFile("grammar_odin_highlights"),
        .precedence = .last,
    },
    .lua = .{
        .language = tree_sitter_lua,
        .outline = @embedFile("queries/lua/outline.scm"),
        .extensions = &.{ "lua", "luau", "rockspec" },
        .highlights = @embedFile("grammar_lua_highlights"),
        .precedence = .last,
    },
    .go = .{
        .language = tree_sitter_go,
        .outline = @embedFile("queries/go/outline.scm"),
        .extensions = &.{"go"},
        .highlights = @embedFile("grammar_go_highlights"),
    },
    .rust = .{
        .language = tree_sitter_rust,
        .outline = @embedFile("queries/rust/outline.scm"),
        .extensions = &.{"rs"},
        .highlights = @embedFile("grammar_rust_highlights"),
    },
    .cpp = .{
        .language = tree_sitter_cpp,
        .outline = @embedFile("queries/cpp/outline.scm"),
        .extensions = &.{ "cc", "cpp", "cxx", "hpp", "hh", "hxx" },
        .highlights = @embedFile("grammar_cpp_highlights"),
    },
    .java = .{
        .language = tree_sitter_java,
        .outline = @embedFile("queries/java/outline.scm"),
        .extensions = &.{"java"},
        .highlights = @embedFile("grammar_java_highlights"),
    },
    .csharp = .{
        .language = tree_sitter_c_sharp,
        .outline = @embedFile("queries/csharp/outline.scm"),
        .extensions = &.{"cs"},
        .highlights = @embedFile("grammar_csharp_highlights"),
    },
    .ruby = .{
        .language = tree_sitter_ruby,
        .outline = @embedFile("queries/ruby/outline.scm"),
        .extensions = &.{ "rb", "rake", "gemspec" },
        .highlights = @embedFile("grammar_ruby_highlights"),
    },
    .php = .{
        .language = tree_sitter_php,
        .outline = @embedFile("queries/php/outline.scm"),
        .extensions = &.{"php"},
        .highlights = @embedFile("grammar_php_highlights"),
    },
    .zig = .{
        .language = tree_sitter_zig,
        .outline = @embedFile("queries/zig/outline.scm"),
        .extensions = &.{"zig"},
        .highlights = @embedFile("grammar_zig_highlights"),
        .precedence = .last,
    },
    .yaml = .{
        .language = tree_sitter_yaml,
        .outline = @embedFile("queries/yaml/outline.scm"),
        .extensions = &.{ "yaml", "yml" },
        .highlights = @embedFile("grammar_yaml_highlights"),
    },
});

/// One source build.zig compiles into the binary: its package (build.zig.zon), its path in the
/// package and its sha256. The package hash pins the whole tree; this list names each compiled
/// file, so a reviewer can check a file against its upstream copy.
pub const ManifestEntry = struct { package: []const u8, path: []const u8, sha256: []const u8 };

pub const MANIFEST = [_]ManifestEntry{
    .{
        .package = "tree_sitter",
        .path = "src/lib.c",
        .sha256 = "a9830f5a1e72db564afef45f690510cf0aa751075ed855789e26c9f25f087b80",
    },
    .{
        .package = "grammar_lua",
        .path = "src/parser.c",
        .sha256 = "933206d96a78f7785c13b2600182f1527dcd755c200b1271bb5bc4d8da4b17b3",
    },
    .{
        .package = "grammar_lua",
        .path = "src/scanner.c",
        .sha256 = "35bbd630b5a7421d46d2e91185eeea09bf78565d44cb676b63ca20d0f1b54bbd",
    },
    .{
        .package = "grammar_odin",
        .path = "src/parser.c",
        .sha256 = "f868d2f5d30ce78764b9476a76f07be4d425cb2ac9740c7bde84501281adc332",
    },
    .{
        .package = "grammar_odin",
        .path = "src/scanner.c",
        .sha256 = "e342d07d3e35c3865a6bda0587f3a3b46a7b2411fd93cbee01dc40ab7631c93b",
    },
    .{
        .package = "grammar_go",
        .path = "src/parser.c",
        .sha256 = "3dbf6ed1238b5dfcf2be4d2f2d4cb27a14d34f34d7784eccccbfd532fd4a6d85",
    },
    .{
        .package = "grammar_rust",
        .path = "src/parser.c",
        .sha256 = "9602518f9e57919910bf0e777e52f6bfc9325d4c182e998bdb4efd5682b76e4a",
    },
    .{
        .package = "grammar_rust",
        .path = "src/scanner.c",
        .sha256 = "9609a2f92dbb7c32bc056fd8fb94e5478428f04496696aa08b048a9b66caf283",
    },
    .{
        .package = "grammar_cpp",
        .path = "src/parser.c",
        .sha256 = "2a35a43b4af6c9f7b69624ac00c2c50808912591450dc79c05dea03ac1bae814",
    },
    .{
        .package = "grammar_cpp",
        .path = "src/scanner.c",
        .sha256 = "cf60387d290271f4d2fb558d0569b2b9ef879cb72206a9df5cc73b0b1a4b20ff",
    },
    .{
        .package = "grammar_java",
        .path = "src/parser.c",
        .sha256 = "4add5150cf4531eb5dd97f3343dcf65cd11704c84711348b328582b83424a0e4",
    },
    .{
        .package = "grammar_csharp",
        .path = "src/parser.c",
        .sha256 = "6a6c7fc492b13581067ce15295a4da9531a3195b4098f1b35c26dee71a17107f",
    },
    .{
        .package = "grammar_csharp",
        .path = "src/scanner.c",
        .sha256 = "00920daa0fdf3050d441475e8effe996b60ee8acc1bdbcbbc4c83d56a6987705",
    },
    .{
        .package = "grammar_ruby",
        .path = "src/parser.c",
        .sha256 = "4ce468358b6f4e25a35c8cf6bc0eaf60665bc22d602f8c939323c2347255cd15",
    },
    .{
        .package = "grammar_ruby",
        .path = "src/scanner.c",
        .sha256 = "e7a6196d6e78bf4c6728502e924c867dee5d851c6253e43fcdb8ba169009bc58",
    },
    .{
        .package = "grammar_php",
        .path = "php/src/parser.c",
        .sha256 = "59ad8e5e4fde3fe60687a488ab8420612840cc966b83739af1b3a4317ed27ec6",
    },
    .{
        .package = "grammar_php",
        .path = "php/src/scanner.c",
        .sha256 = "58c92cafe4ebda509c3ad3864fa6fc0e9877bbac26e17a03d23ea2101c291ad5",
    },
    .{
        .package = "grammar_zig",
        .path = "src/parser.c",
        .sha256 = "5449f98eb876939fcb12be76891ecb0c99b78be3bfe843e140d64c680b66ae63",
    },
    .{
        .package = "grammar_yaml",
        .path = "src/parser.c",
        .sha256 = "8a3baaab33fb63cf9a89f97ec61dbb3ab0d4ef69be9f0f229092c79d129617c9",
    },
    .{
        .package = "grammar_yaml",
        .path = "src/scanner.c",
        .sha256 = "9cd962f7c7541247cfc7ebf661abaa5d9b642d27de16575c87093496557aae59",
    },
};

/// One pinned file of a downloaded grammar: its path in the repository at `rev`.
pub const PinnedFile = struct { path: []const u8, sha256: []const u8 };

pub const DownloadEntry = struct {
    repo: []const u8,
    rev: []const u8,
    /// The grammar's name: the library exports `tree_sitter_<grammar>`.
    grammar: []const u8,
    outline: []const u8,
    extensions: []const []const u8,
    /// The sources (`src/*.c` are compiled), their headers and the licence.
    files: []const PinnedFile,
    /// The grammar's own queries (`queries/*.scm`): the highlight query (HIGHLIGHTS_PATH) and
    /// the tags and locals queries. They install next to the library, in `<rev>/queries/`.
    queries: []const PinnedFile,
    /// The bytes of `files` and `queries` together: the size a client shows before an install.
    bytes: u32,
    precedence: Precedence = .first,
};

/// The highlight query of a grammar folder: a pinned file of each download, and the file of a
/// user grammar's `local/` folder.
pub const HIGHLIGHTS_PATH = "queries/highlights.scm";

const PARSER_H = "180b893c8734778fd32f372dfbc27bd6ad1cd2221f26150b31256ff6716320d2";
const ALLOC_H = "b29c1c9fb7cc82f58c84b376df1297d6e2737a1d655fd356db0859e3c29c2fea";
const MIT = "2e0110e07abef7c2548b26ec9d6969775617ca539a0dc8dbeeb14d6452c711d1";

pub const DOWNLOADS = std.EnumArray(Download, DownloadEntry).init(.{
    .c = .{
        .repo = "tree-sitter/tree-sitter-c",
        .rev = "b780e47fc780ddc8da13afa35a3f4ed5c157823d",
        .grammar = "c",
        .outline = @embedFile("queries/c/outline.scm"),
        .extensions = &.{ "c", "h" },
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "f2883ff9b21f4a5bd5553c1b10366c418947d17a7bc6bf256124a7542f079dd2",
            },
            .{ .path = "src/tree_sitter/parser.h", .sha256 = PARSER_H },
            .{ .path = "src/tree_sitter/alloc.h", .sha256 = ALLOC_H },
            .{
                .path = "src/tree_sitter/array.h",
                .sha256 = "31e60a1bff6f715afacce03b5b70efe42b58371b4f9595dd4af52a577ff9608c",
            },
            .{ .path = "LICENSE", .sha256 = MIT },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "3378d854dda695b2b282b9468247524ed4271ef74af691033d2e36883379409c",
            },
            .{
                .path = "queries/tags.scm",
                .sha256 = "774ca67cfe23b0e0d1d3a4f01788049a822beb1311feee72b20a595a37be1e28",
            },
        },
        .bytes = 3_896_777,
    },
    .python = .{
        .repo = "tree-sitter/tree-sitter-python",
        .rev = "293fdc02038ee2bf0e2e206711b69c90ac0d413f",
        .grammar = "python",
        .outline = @embedFile("queries/python/outline.scm"),
        .extensions = &.{ "py", "pyi" },
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "a895f10b3cf7b2608f3283b43cd5cfed70971c7ee4a0136abbaaccbc4a7a25e0",
            },
            .{
                .path = "src/scanner.c",
                .sha256 = "6db82134ac2d4c90a1a1475487a625cface02662ebda9b7478cad9c7147e9afe",
            },
            .{ .path = "src/tree_sitter/parser.h", .sha256 = PARSER_H },
            .{ .path = "src/tree_sitter/alloc.h", .sha256 = ALLOC_H },
            .{
                .path = "src/tree_sitter/array.h",
                .sha256 = "5bdf6ed1a78e3409fd443e085ca967a64c188a5d082aaf7f819bccd53a471c94",
            },
            .{
                .path = "LICENSE",
                .sha256 = "d724405ce238a22c0d35769c5a36b386ad5958192efe8bbb304fb2896254575f",
            },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "a6708f209381618e2b398972c8f1ccd892f0c064eab35a2a3f911c3e22e79a7e",
            },
            .{
                .path = "queries/tags.scm",
                .sha256 = "d0f3e577878167bfabc30e526e497bce58d1699b9bcabf8ab3a50698efb5ca3e",
            },
        },
        .bytes = 3_477_543,
    },
    .javascript = .{
        .repo = "tree-sitter/tree-sitter-javascript",
        .rev = "58404d8cf191d69f2674a8fd507bd5776f46cb11",
        .grammar = "javascript",
        .outline = @embedFile("queries/javascript/outline.scm"),
        .extensions = &.{ "js", "mjs", "cjs", "jsx" },
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "67209ca7ef6e1a4f74e29e48b5928455f892fe1821a3960fbcd62f4e972f7384",
            },
            .{
                .path = "src/scanner.c",
                .sha256 = "b3d3f64284d97bf80749c026862427782cf7ecc0b7dc094e6698ab311c9a42c7",
            },
            .{ .path = "src/tree_sitter/parser.h", .sha256 = PARSER_H },
            .{ .path = "src/tree_sitter/alloc.h", .sha256 = ALLOC_H },
            .{ .path = "src/tree_sitter/array.h", .sha256 = "5bdf6ed1a78e3409fd443e085ca967a64c1" ++
                "88a5d082aaf7f819bccd53a471c94" },
            .{ .path = "LICENSE", .sha256 = MIT },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "d3630ae6dc9b2b27b230b5f8bb92b05cd491fb12bff353dae62a0a6d780461ee",
            },
            .{
                .path = "queries/locals.scm",
                .sha256 = "c1dd2cfa1400d397fa974208fc9edfe817be4a3c8b42bb99af5c8d193b1bb753",
            },
            .{
                .path = "queries/tags.scm",
                .sha256 = "6ef988cce5a428a15b5460e3ee96f1478705f965fc6e848a91a18bfa6c6f0212",
            },
        },
        .bytes = 2_891_923,
    },
    .json = .{
        .repo = "tree-sitter/tree-sitter-json",
        .rev = "254c42a6476413b776221e03982ac8ae159eeb72",
        .grammar = "json",
        .outline = @embedFile("queries/json/outline.scm"),
        .extensions = &.{"json"},
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "9a266ae4a0305b8a2769bee90a14ac06914bdc83a509f16428311eac2845637e",
            },
            .{
                .path = "src/tree_sitter/parser.h",
                .sha256 = "a1f6ef161fbaf48a0e10fca90ef5290a062462b307b3898aa562993853b9f80a",
            },
            .{ .path = "src/tree_sitter/alloc.h", .sha256 = ALLOC_H },
            .{
                .path = "src/tree_sitter/array.h",
                .sha256 = "4ff743903dc46f5db6aa54f31c6b4d160a8a9779e5b2ab1ee59ae7ebcd850ea1",
            },
            .{ .path = "LICENSE", .sha256 = MIT },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "0511524465b56aed122580792254e68b6abbbfde7119f1d02b135acbe278233f",
            },
        },
        .bytes = 47_396,
    },
});

/// A grammar ready to parse: its id (a store folder name), its language, its outline query and
/// its highlight query ("": none, so no span).
pub const Grammar = struct {
    name: []const u8,
    language: *const ts.Language,
    outline: []const u8,
    highlights: []const u8 = "",
    precedence: Precedence = .first,
};

pub fn builtin_grammar(builtin: Builtin) Grammar {
    const entry = BUILTINS.get(builtin);
    return .{
        .name = @tagName(builtin),
        .language = entry.language(),
        .outline = entry.outline,
        .highlights = entry.highlights,
        .precedence = entry.precedence,
    };
}

pub fn precedence_of(known: Known) Precedence {
    return switch (known) {
        .builtin => |builtin| BUILTINS.get(builtin).precedence,
        .download => |download| DOWNLOADS.get(download).precedence,
    };
}

/// The id of a known grammar: built in or downloaded.
pub const Known = union(enum) { builtin: Builtin, download: Download };

/// The known grammar of an id (a folder name of the store), or null.
pub fn known_of_id(id: []const u8) ?Known {
    if (std.meta.stringToEnum(Builtin, id)) |builtin| return .{ .builtin = builtin };
    if (std.meta.stringToEnum(Download, id)) |download| return .{ .download = download };
    return null;
}

pub fn id_of(known: Known) []const u8 {
    return switch (known) {
        inline else => |tag| @tagName(tag),
    };
}

/// The extension of a path without its dot ("" for none).
pub fn extension_of(path: []const u8) []const u8 {
    const base = if (std.mem.findLastAny(u8, path, "/\\")) |cut| path[cut + 1 ..] else path;
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "";
    assert(std.mem.findAny(u8, base, "/\\") == null);
    return base[dot + 1 ..];
}

/// The longest extension a grammar reads; a longer one is no grammar's.
pub const EXTENSION_BYTES_MAX = 16;

/// The one table from a file extension (lower case) to its grammar, built from the extensions
/// of BUILTINS and DOWNLOADS: the tools and the project census read the same map.
const BY_EXTENSION = blk: {
    var count: usize = 0;
    for (std.enums.values(Builtin)) |builtin| count += BUILTINS.get(builtin).extensions.len;
    for (std.enums.values(Download)) |download| count += DOWNLOADS.get(download).extensions.len;
    var pairs: [count]struct { []const u8, Known } = undefined;
    var index: usize = 0;
    for (std.enums.values(Builtin)) |builtin| {
        for (BUILTINS.get(builtin).extensions) |extension| {
            pairs[index] = .{ extension, .{ .builtin = builtin } };
            index += 1;
        }
    }
    for (std.enums.values(Download)) |download| {
        for (DOWNLOADS.get(download).extensions) |extension| {
            pairs[index] = .{ extension, .{ .download = download } };
            index += 1;
        }
    }
    for (pairs) |pair| {
        if (pair[0].len > EXTENSION_BYTES_MAX) @compileError("extension too long: " ++ pair[0]);
    }
    break :blk std.StaticStringMap(Known).initComptime(pairs);
};

/// The known grammar that reads a file with this extension (any case), or null.
pub fn known_of_extension(extension: []const u8) ?Known {
    if (extension.len == 0 or extension.len > EXTENSION_BYTES_MAX) return null;
    var buffer: [EXTENSION_BYTES_MAX]u8 = undefined;
    assert(extension.len <= buffer.len);
    return BY_EXTENSION.get(std.ascii.lowerString(&buffer, extension));
}

pub fn extensions_of(known: Known) []const []const u8 {
    return switch (known) {
        .builtin => |builtin| BUILTINS.get(builtin).extensions,
        .download => |download| DOWNLOADS.get(download).extensions,
    };
}

pub fn outline_of(known: Known) []const u8 {
    return switch (known) {
        .builtin => |builtin| BUILTINS.get(builtin).outline,
        .download => |download| DOWNLOADS.get(download).outline,
    };
}

/// The kind of an outline item from the type name of its declaration node (an open set: each
/// grammar names its nodes). `method_declaration` gives method, `class_specifier` class.
pub fn kind_of_node_type(node_type: []const u8) DefKind {
    const has = struct {
        fn f(haystack: []const u8, needle: []const u8) bool {
            return std.mem.find(u8, haystack, needle) != null;
        }
    }.f;
    if (std.mem.eql(u8, node_type, "test_declaration")) return .@"test";
    if (has(node_type, "method") or has(node_type, "constructor") or std.mem.eql(
        u8,
        node_type,
        "init_declaration",
    ) or
        std.mem.eql(u8, node_type, "deinit_declaration")) return .method;
    if (has(node_type, "enum_constant") or has(node_type, "enum_entry") or has(
        node_type,
        "enum_member",
    )) return .constant;
    if (has(node_type, "function") or has(node_type, "procedure") or has(
        node_type,
        "subroutine",
    )) return .function;
    if (has(node_type, "interface") or has(node_type, "protocol") or has(node_type, "trait") or has(
        node_type,
        "annotation_type",
    )) return .interface;
    if (has(node_type, "struct") or has(node_type, "record")) return .@"struct";
    if (has(node_type, "enum")) return .@"enum";
    if (has(node_type, "union")) return .@"union";
    if (has(node_type, "class") or has(node_type, "object")) return .class;
    if (has(node_type, "module") or has(node_type, "namespace") or has(
        node_type,
        "package",
    )) return .module;
    if (has(node_type, "type") or has(node_type, "opaque")) return .type;
    if (has(node_type, "const")) return .constant;
    if (has(node_type, "field") or has(node_type, "propert") or has(node_type, "variable") or has(
        node_type,
        "assignment",
    ) or
        has(node_type, "binding") or std.mem.eql(u8, node_type, "pair")) return .variable;
    // An HTML element, a Ruby DSL call (`describe "x" do`), a YAML key.
    return .section;
}

const testing = std.testing;

test "syntax grammars: ids, extensions and node kinds" {
    try testing.expectEqual(Known{ .builtin = .rust }, known_of_extension("rs").?);
    try testing.expectEqual(Known{ .download = .python }, known_of_extension("py").?);
    try testing.expectEqual(Known{ .builtin = .odin }, known_of_extension("odin").?);
    try testing.expectEqual(Known{ .download = .c }, known_of_extension("H").?);
    try testing.expectEqual(@as(?Known, null), known_of_extension("a_very_long_extension_name"));
    // Each extension of a grammar maps back to it.
    for (std.enums.values(Builtin)) |builtin| {
        for (BUILTINS.get(builtin).extensions) |extension| {
            try testing.expectEqual(Known{ .builtin = builtin }, known_of_extension(extension).?);
        }
    }
    for (std.enums.values(Download)) |download| {
        for (DOWNLOADS.get(download).extensions) |extension| {
            try testing.expectEqual(Known{ .download = download }, known_of_extension(extension).?);
        }
        try testing.expect(DOWNLOADS.get(download).queries.len > 0);
    }
    try testing.expectEqual(Known{ .builtin = .csharp }, known_of_id("csharp").?);
    try testing.expectEqualStrings("rs", extension_of("src/a.b/main.rs"));
    try testing.expectEqualStrings("", extension_of("src/a.b/Makefile"));
    try testing.expectEqual(DefKind.method, kind_of_node_type("method_declaration"));
    try testing.expectEqual(DefKind.@"struct", kind_of_node_type("struct_item"));
    try testing.expectEqual(DefKind.section, kind_of_node_type("block_mapping_pair"));
}
