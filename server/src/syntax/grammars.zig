//! The grammar tables: the grammars built into the binary (build.zig compiles their pinned
//! `parser.c` and `scanner.c`) and the grammars ymir can download and compile on demand, each
//! with its outline query and the file extensions it reads. MANIFEST lists the sha256 of every
//! source.
const std = @import("std");
const assert = std.debug.assert;
const ts = @import("ts.zig");
const cut_text = @import("cut_text.zig");
const TestBlocks = @import("test_blocks.zig");
const DefKind = @import("../scout/finder.zig").DefKind;

/// The grammars compiled into the binary. build.zig lists the same ids (`BUILTIN_GRAMMARS`).
pub const Builtin = enum {
    lua,
    go,
    rust,
    cpp,
    java,
    csharp,
    ruby,
    php,
    zig,
    yaml,
    odin,
    javascript,
    typescript,
    c,
    python,
    json,
    markdown,
    bash,
    tsx,
    toml,
    html,
    css,
    dockerfile,
    make,
    gitignore,
    gitattributes,
    gitconfig,
};

/// The grammars ymir downloads and compiles after the user's consent (the Install notice) or
/// with `auto_download` on.
pub const Download = enum { perl, kotlin, swift };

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
extern fn tree_sitter_javascript() *const ts.Language;
extern fn tree_sitter_typescript() *const ts.Language;
extern fn tree_sitter_c() *const ts.Language;
extern fn tree_sitter_python() *const ts.Language;
extern fn tree_sitter_json() *const ts.Language;
extern fn tree_sitter_markdown() *const ts.Language;
extern fn tree_sitter_bash() *const ts.Language;
extern fn tree_sitter_tsx() *const ts.Language;
extern fn tree_sitter_toml() *const ts.Language;
extern fn tree_sitter_html() *const ts.Language;
extern fn tree_sitter_css() *const ts.Language;
extern fn tree_sitter_dockerfile() *const ts.Language;
extern fn tree_sitter_make() *const ts.Language;
extern fn tree_sitter_gitignore() *const ts.Language;
extern fn tree_sitter_gitattributes() *const ts.Language;
extern fn tree_sitter_git_config() *const ts.Language;

/// Which of two highlight patterns that capture the same node wins: the first one in the
/// query (the tree-sitter CLI convention) or the last one (the queries that list a general
/// pattern first and its special cases after it).
pub const Precedence = enum { first, last };

pub const BuiltinEntry = struct {
    language: *const fn () callconv(.c) *const ts.Language,
    /// The outline query (Zed's `outline.scm` captures: @item, @name, @context). "": the
    /// grammar has no pinned outline, so the line finder gives the definitions.
    outline: []const u8,
    extensions: []const []const u8,
    /// The file names the grammar reads whatever their extension (`Makefile`, `.gitignore`).
    names: []const []const u8 = &.{},
    /// The pinned highlight query (build.zig embeds it as `<dependency>_highlights`).
    highlights: []const u8,
    precedence: Precedence = .first,
    cut: ?cut_text.Rule = null,
    /// What the tree calls a test. Null: the language has no test form inside a source file.
    tests: ?TestBlocks.Form = null,
};

pub const BUILTINS = std.EnumArray(Builtin, BuiltinEntry).init(.{
    .odin = .{
        .language = tree_sitter_odin,
        .outline = @embedFile("queries/odin/outline.scm"),
        .extensions = &.{"odin"},
        .highlights = @embedFile("grammar_odin_highlights"),
        .cut = cut_text.ODIN,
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
        .cut = cut_text.GO,
    },
    .rust = .{
        .language = tree_sitter_rust,
        .outline = @embedFile("queries/rust/outline.scm"),
        .extensions = &.{"rs"},
        .highlights = @embedFile("grammar_rust_highlights"),
        .cut = cut_text.RUST,
        .tests = .{
            .word = "test",
            .attribute = .{
                .before = &.{"attribute_item"},
                .inside = &.{"inner_attribute_item"},
                .between = &.{ "line_comment", "block_comment" },
                .name = "test",
                .separator = "::",
                .condition = "cfg",
                .condition_all = "all",
            },
        },
    },
    .cpp = .{
        .language = tree_sitter_cpp,
        .outline = @embedFile("queries/cpp/outline.scm"),
        .extensions = &.{
            "cc", "cpp", "cxx", "c++", "hpp", "hh", "hxx", "h++", "ipp", "tpp", "inl",
        },
        .highlights = @embedFile("grammar_cpp_highlights"),
        .cut = cut_text.CPP,
    },
    .java = .{
        .language = tree_sitter_java,
        .outline = @embedFile("queries/java/outline.scm"),
        .extensions = &.{"java"},
        .highlights = @embedFile("grammar_java_highlights"),
        .cut = cut_text.CLASSES,
    },
    .csharp = .{
        .language = tree_sitter_c_sharp,
        .outline = @embedFile("queries/csharp/outline.scm"),
        .extensions = &.{ "cs", "csx" },
        .highlights = @embedFile("grammar_csharp_highlights"),
        .cut = cut_text.CLASSES,
    },
    .ruby = .{
        .language = tree_sitter_ruby,
        .outline = @embedFile("queries/ruby/outline.scm"),
        .extensions = &.{
            "rb", "rbi", "rake", "ru", "thor", "gemspec", "jbuilder", "rabl", "rxml", "builder",
        },
        .highlights = @embedFile("grammar_ruby_highlights"),
    },
    .php = .{
        .language = tree_sitter_php,
        .outline = @embedFile("queries/php/outline.scm"),
        .extensions = &.{ "php", "phtml", "phpt" },
        .highlights = @embedFile("grammar_php_highlights"),
    },
    .zig = .{
        .language = tree_sitter_zig,
        .outline = @embedFile("queries/zig/outline.scm"),
        .extensions = &.{ "zig", "zon" },
        .highlights = @embedFile("grammar_zig_highlights"),
        .cut = cut_text.ZIG,
        .tests = .{ .word = "test", .blocks = &.{"test_declaration"} },
        .precedence = .last,
    },
    .javascript = .{
        .language = tree_sitter_javascript,
        .outline = @embedFile("queries/javascript/outline.scm"),
        .extensions = &.{ "js", "mjs", "cjs", "jsx" },
        .highlights = @embedFile("grammar_javascript_highlights"),
        .cut = cut_text.SCRIPT,
    },
    .typescript = .{
        .language = tree_sitter_typescript,
        .outline = @embedFile("queries/typescript/outline.scm"),
        .extensions = &.{ "ts", "mts", "cts" },
        .highlights = @embedFile("grammar_typescript_highlights"),
        .cut = cut_text.SCRIPT,
    },
    .yaml = .{
        .language = tree_sitter_yaml,
        .outline = @embedFile("queries/yaml/outline.scm"),
        .extensions = &.{ "yaml", "yml" },
        .highlights = @embedFile("grammar_yaml_highlights"),
    },
    .c = .{
        .language = tree_sitter_c,
        .outline = @embedFile("queries/c/outline.scm"),
        .extensions = &.{ "c", "h" },
        .highlights = @embedFile("grammar_c_highlights"),
        .cut = cut_text.C,
    },
    .python = .{
        .language = tree_sitter_python,
        .outline = @embedFile("queries/python/outline.scm"),
        .extensions = &.{ "py", "pyi", "pyw" },
        .highlights = @embedFile("grammar_python_highlights"),
    },
    .json = .{
        .language = tree_sitter_json,
        .outline = @embedFile("queries/json/outline.scm"),
        .extensions = &.{ "json", "jsonc", "json5", "jsonl", "ndjson", "geojson" },
        .highlights = @embedFile("grammar_json_highlights"),
        .cut = cut_text.JSON,
    },
    .markdown = .{
        .language = tree_sitter_markdown,
        .outline = @embedFile("queries/markdown/outline.scm"),
        .extensions = &.{ "md", "markdown", "mdx" },
        .highlights = @embedFile("grammar_markdown_highlights"),
    },
    .bash = .{
        .language = tree_sitter_bash,
        .outline = "",
        .extensions = &.{
            "sh", "bash", "zsh", "bats", "command", "bashrc", "zshrc", "profile", "envrc",
        },
        .highlights = @embedFile("grammar_bash_highlights"),
    },
    .tsx = .{
        .language = tree_sitter_tsx,
        .outline = @embedFile("queries/typescript/outline.scm"),
        .extensions = &.{"tsx"},
        .highlights = @embedFile("grammar_tsx_highlights"),
        .cut = cut_text.SCRIPT,
    },
    .toml = .{
        .language = tree_sitter_toml,
        .outline = "",
        .extensions = &.{"toml"},
        .names = &.{ "Cargo.lock", "Pipfile", "uv.lock", "poetry.lock" },
        .highlights = @embedFile("grammar_toml_highlights"),
    },
    .html = .{
        .language = tree_sitter_html,
        .outline = @embedFile("queries/html/outline.scm"),
        .extensions = &.{ "html", "htm", "shtml" },
        .highlights = @embedFile("grammar_html_highlights"),
    },
    .css = .{
        .language = tree_sitter_css,
        .outline = @embedFile("queries/css/outline.scm"),
        .extensions = &.{"css"},
        .highlights = @embedFile("grammar_css_highlights"),
        .cut = cut_text.CSS,
    },
    .dockerfile = .{
        .language = tree_sitter_dockerfile,
        .outline = "",
        .extensions = &.{},
        .names = &.{ "Dockerfile", "Containerfile" },
        .highlights = @embedFile("grammar_dockerfile_highlights"),
    },
    .make = .{
        .language = tree_sitter_make,
        .outline = "",
        .extensions = &.{ "mk", "mak" },
        .names = &.{ "Makefile", "makefile", "GNUmakefile" },
        .highlights = @embedFile("grammar_make_highlights"),
    },
    .gitignore = .{
        .language = tree_sitter_gitignore,
        .outline = "",
        .extensions = &.{},
        .names = &.{
            ".gitignore", ".dockerignore",   ".containerignore", ".cursorignore",
            ".npmignore", ".prettierignore", ".eslintignore",
        },
        .highlights = @embedFile("grammar_gitignore_highlights"),
    },
    .gitattributes = .{
        .language = tree_sitter_gitattributes,
        .outline = "",
        .extensions = &.{},
        .names = &.{".gitattributes"},
        .highlights = @embedFile("grammar_gitattributes_highlights"),
    },
    .gitconfig = .{
        .language = tree_sitter_git_config,
        .outline = "",
        .extensions = &.{},
        .names = &.{ ".gitconfig", ".gitmodules", "config.worktree" },
        .highlights = @embedFile("grammar_gitconfig_highlights"),
    },
});

/// One source build.zig compiles into the binary: its package (build.zig.zon) or its vendored
/// folder, its path there and its sha256. The package hash pins the whole tree; this list names each compiled
/// file, so a reviewer can check a file against its upstream copy.
pub const ManifestEntry = struct { package: []const u8, path: []const u8, sha256: []const u8 };

pub const MANIFEST = [_]ManifestEntry{
    .{
        .package = "grammar_javascript",
        .path = "src/parser.c",
        .sha256 = "67209ca7ef6e1a4f74e29e48b5928455f892fe1821a3960fbcd62f4e972f7384",
    },
    .{
        .package = "grammar_javascript",
        .path = "src/scanner.c",
        .sha256 = "b3d3f64284d97bf80749c026862427782cf7ecc0b7dc094e6698ab311c9a42c7",
    },
    .{
        .package = "grammar_typescript",
        .path = "typescript/src/parser.c",
        .sha256 = "74fe453edd70f4eae9af0a1050cbd7943d8971d59165b6aaebbaa0a0b716d1aa",
    },
    .{
        .package = "grammar_typescript",
        .path = "typescript/src/scanner.c",
        .sha256 = "9125013b42cb888379d9be909f1d73dfb75a37626c2cdbf4122718a2b431a6d3",
    },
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
    .{
        .package = "server/vendor/tree_sitter/c",
        .path = "src/parser.c",
        .sha256 = "f2883ff9b21f4a5bd5553c1b10366c418947d17a7bc6bf256124a7542f079dd2",
    },
    .{
        .package = "grammar_python",
        .path = "src/parser.c",
        .sha256 = "a895f10b3cf7b2608f3283b43cd5cfed70971c7ee4a0136abbaaccbc4a7a25e0",
    },
    .{
        .package = "grammar_python",
        .path = "src/scanner.c",
        .sha256 = "6db82134ac2d4c90a1a1475487a625cface02662ebda9b7478cad9c7147e9afe",
    },
    .{
        .package = "grammar_json",
        .path = "src/parser.c",
        .sha256 = "9a266ae4a0305b8a2769bee90a14ac06914bdc83a509f16428311eac2845637e",
    },
    .{
        .package = "grammar_markdown",
        .path = "tree-sitter-markdown/src/parser.c",
        .sha256 = "65f50b1ecda5978d4926690cf69a2b655d53b2523de2cc4d98ff11c3e0831dd9",
    },
    .{
        .package = "grammar_markdown",
        .path = "tree-sitter-markdown/src/scanner.c",
        .sha256 = "b4db01bb55acba0c1ccacf78450d1f58cde4a1bcbf4de0ea0afe64c39fc6b311",
    },
    .{
        .package = "grammar_bash",
        .path = "src/parser.c",
        .sha256 = "5ad30bb1a260c76df5397490b8bd97e272e62ed9c99be36fa53da959d7667e7f",
    },
    .{
        .package = "grammar_bash",
        .path = "src/scanner.c",
        .sha256 = "7cc25d70626f8939b35ecd504bf724e2001b817412aa29bceb4c4955a91558a9",
    },
    .{
        .package = "server/vendor/tree_sitter/typescript",
        .path = "tsx/src/parser.c",
        .sha256 = "1902cb53fa7ff5179df89b2eea863165e84c8cc866226419dc26921d8c055885",
    },
    .{
        .package = "server/vendor/tree_sitter/typescript",
        .path = "tsx/src/scanner.c",
        .sha256 = "d563cd30b2f39718c9ae4292795c5ce03a2ad01954ba3a86ef84c2781a736673",
    },
    .{
        .package = "grammar_toml",
        .path = "src/parser.c",
        .sha256 = "ad4d8d34ff35537ce029565132b97e04d3f77b4219b443fea5072965314193cc",
    },
    .{
        .package = "grammar_toml",
        .path = "src/scanner.c",
        .sha256 = "59dcf6a51db3b53e4c33ac268221ce4e228c6855ca89d1e3f81786112120766f",
    },
    .{
        .package = "grammar_html",
        .path = "src/parser.c",
        .sha256 = "75aea73263a2828ca4ac6b4dc572e9c062d66d7821c79f0d6e54447816f125f3",
    },
    .{
        .package = "grammar_html",
        .path = "src/scanner.c",
        .sha256 = "fef80b4f34828718a8c72a7e42de3670e85402456e4cbe146915c83a6bac2b89",
    },
    .{
        .package = "grammar_css",
        .path = "src/parser.c",
        .sha256 = "2e5150071220012ee635ac9e2119f4f3a93e0b51a7a3b69ab0cd87c18cf5e51e",
    },
    .{
        .package = "grammar_css",
        .path = "src/scanner.c",
        .sha256 = "18dae8c8c4f515f28a3dc7ffb5bda259b06013a752921dc411a2fad8ecf78988",
    },
    .{
        .package = "grammar_dockerfile",
        .path = "src/parser.c",
        .sha256 = "5ed4ed9ede55fbf4c3764419fdad6cbe6422547f398c1a01377dfbfacd3fadd2",
    },
    .{
        .package = "grammar_dockerfile",
        .path = "src/scanner.c",
        .sha256 = "1080c2eb2ac41f102974e009cb62f644d9d638dd2468d0a700674d07d346fde7",
    },
    .{
        .package = "grammar_make",
        .path = "src/parser.c",
        .sha256 = "659bb2a3712bc6ecf77a96c82de2bc3062141f405c96d52582b2e01bd8722152",
    },
    .{
        .package = "grammar_gitignore",
        .path = "src/parser.c",
        .sha256 = "1fa0b00d83a6b489aee4ff95a734e75a8576c8020c2f35d02f909d8b9f00c897",
    },
    .{
        .package = "grammar_gitattributes",
        .path = "src/parser.c",
        .sha256 = "c5ba37c47927b884d2716f572ee2ffd976b95456506ec5994e65d0d6df32ebbc",
    },
    .{
        .package = "grammar_gitconfig",
        .path = "src/parser.c",
        .sha256 = "7b2a8d3f9f23f5b8500c62d2d82b443ef9021f93c9e79891e2b9f2328dc09452",
    },
};

/// One pinned file of a downloaded grammar: its path in the repository at `rev`.
pub const PinnedFile = struct { path: []const u8, sha256: []const u8 };

pub const DownloadEntry = struct {
    repo: []const u8,
    rev: []const u8,
    /// The grammar's name: the library exports `tree_sitter_<grammar>`.
    grammar: []const u8,
    /// The outline query; "": none is pinned, so the line finder gives the definitions.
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
const ARRAY_H = "5bdf6ed1a78e3409fd443e085ca967a64c188a5d082aaf7f819bccd53a471c94";

pub const DownloadTable = std.EnumArray(Download, DownloadEntry);

pub const DOWNLOADS: DownloadTable = .init(.{
    .perl = .{
        .repo = "tree-sitter-perl/tree-sitter-perl",
        .rev = "f48744e7ff7ae60b633fed4edf48151309901f3a",
        .grammar = "perl",
        .outline = "",
        .extensions = &.{ "pl", "pm", "t" },
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "7b1a7fed2836aa87813d215915d5807edb38c8033b8ee05bf9a5d11ad968c621",
            },
            .{
                .path = "src/scanner.c",
                .sha256 = "4c4c0bf82965a196079f8f4bce54589c92abaceff6801227bde4fe82e5e03694",
            },
            .{
                .path = "src/bsearch.h",
                .sha256 = "6f953a91955c72b1b6b063c34fa877c8b36f5b43c320083ad7361256e67b9484",
            },
            .{
                .path = "src/tsp_intuit_keywords.h",
                .sha256 = "e65b7139547077b59ad62cb109efcf73d420311706c9dc7b6f9831cb246f2c61",
            },
            .{
                .path = "src/tsp_intuit_more.h",
                .sha256 = "45ada959185bb4b15f4fe702d52f0aeb5cd992b64cb129248aa843644e6026a2",
            },
            .{
                .path = "src/tsp_intuit_readline.h",
                .sha256 = "9504b2ef7cce98bd3b22e2226ca05c1b63fd17b56ed3375bf72c4e429af42180",
            },
            .{
                .path = "src/tsp_keywords.h",
                .sha256 = "8d10471c477755b43d95dd200c1ba65c7ce626d092ac88317a0279900ef918c5",
            },
            .{
                .path = "src/tsp_unicode.h",
                .sha256 = "1c81d6e72511578b6ebcafc3e9002427207f5167a7d916b92e34b5f1c36fa01c",
            },
            .{ .path = "src/tree_sitter/parser.h", .sha256 = PARSER_H },
            .{ .path = "src/tree_sitter/alloc.h", .sha256 = ALLOC_H },
            .{
                .path = "src/tree_sitter/array.h",
                .sha256 = "31e60a1bff6f715afacce03b5b70efe42b58371b4f9595dd4af52a577ff9608c",
            },
            .{
                .path = "LICENSE",
                .sha256 = "68a9a526ae357ed5a2f8ca5dabb14131b283554b69639bb04816088d4b1f2fa0",
            },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "dfb82d2cff0cf6eb3e229da9cea3c2f85d09f083971e2822e6321bc15fbe4bf2",
            },
        },
        .bytes = 29_313_654,
    },
    .kotlin = .{
        .repo = "fwcd/tree-sitter-kotlin",
        .rev = "1852ea17b7f60fb3f9d84e0b1555d56b46b39fb1",
        .grammar = "kotlin",
        .outline = @embedFile("queries/kotlin/outline.scm"),
        .extensions = &.{ "kt", "kts" },
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "70f193db454cfb1315d17d2d85879619e4b62295325bc4cbd4fe0f9fb96098e1",
            },
            .{
                .path = "src/scanner.c",
                .sha256 = "8a300c7da25290d5de076605fb46cc6b53b188d99aa9e8f34e928dbb7191935f",
            },
            .{
                .path = "src/tree_sitter/parser.h",
                .sha256 = "a1f6ef161fbaf48a0e10fca90ef5290a062462b307b3898aa562993853b9f80a",
            },
            .{ .path = "src/tree_sitter/alloc.h", .sha256 = ALLOC_H },
            .{ .path = "src/tree_sitter/array.h", .sha256 = ARRAY_H },
            .{
                .path = "LICENSE",
                .sha256 = "948495f61768f7de26bcc61113d8cd95f50bbc15adb678c28c941c6c8fcd5903",
            },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "34523c8d1508a3932095f1e591aa866c1abc0a046bcc569f9d92642327d9c152",
            },
            .{
                .path = "queries/tags.scm",
                .sha256 = "8e7a33f68e154cfff250089e2a6984c42e0c421f55d5d024a647058fe676e7f8",
            },
        },
        .bytes = 33_779_505,
    },
    .swift = .{
        .repo = "alex-pinkus/tree-sitter-swift",
        .rev = "33e56e4e2a6455f3fd4e04cfe5c7a314d498612d",
        .grammar = "swift",
        .outline = @embedFile("queries/swift/outline.scm"),
        .extensions = &.{ "swift", "swiftinterface" },
        .files = &.{
            .{
                .path = "src/parser.c",
                .sha256 = "9cd5e4b6914909cbd88bec5820ae9d681a762ac5e842c6102ae1c209a4a30622",
            },
            .{
                .path = "src/scanner.c",
                .sha256 = "9a09cf1de5ade5b1e3a21eed69b8fa4ddecbfbe52c373c64e28b0dffe1bf803e",
            },
            .{
                .path = "src/tree_sitter/parser.h",
                .sha256 = "a3eb18ef034b3f4255b965a26caa276f9cfe13a79573b402f1a12dc5018052aa",
            },
            .{
                .path = "src/tree_sitter/alloc.h",
                .sha256 = "253b44a7b4313a7afd0c505c2fc6e7ce4b8e78955ebf4be3ea000532ec060673",
            },
            .{
                .path = "src/tree_sitter/array.h",
                .sha256 = "4ff743903dc46f5db6aa54f31c6b4d160a8a9779e5b2ab1ee59ae7ebcd850ea1",
            },
            .{
                .path = "LICENSE",
                .sha256 = "3533cec129bb4bba015c0d61d86dd7c3b7e82110e4d2ff7837a01eff5bad5ccc",
            },
        },
        .queries = &.{
            .{
                .path = HIGHLIGHTS_PATH,
                .sha256 = "9aa851c43d1285b91fb46e7f17837d3a33064554e046ecdc56a94cc33f01f863",
            },
            .{
                .path = "queries/tags.scm",
                .sha256 = "6d3884e3f785d621128356a23ac81dfc438d9a853b8ee24b8070dc2caaf631ca",
            },
            .{
                .path = "queries/locals.scm",
                .sha256 = "0b1b3fc9f66cdd44bbc266777a2d2a249236a795abcb5a965a520e1a4cd11f38",
            },
        },
        .bytes = 16_391_435,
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
    /// How to read a cut part of a file; null: the part is read as it is.
    cut: ?cut_text.Rule = null,
    invalid_custom_outline: bool = false,
};

pub fn builtin_grammar(builtin: Builtin) Grammar {
    const entry = BUILTINS.get(builtin);
    return .{
        .name = @tagName(builtin),
        .language = entry.language(),
        .outline = entry.outline,
        .highlights = entry.highlights,
        .precedence = entry.precedence,
        .cut = entry.cut,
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

/// The file name of a path: the part after its last separator.
fn base_name_of(path: []const u8) []const u8 {
    return if (std.mem.findLastAny(u8, path, "/\\")) |cut| path[cut + 1 ..] else path;
}

/// The extension of a path without its dot ("" for none).
pub fn extension_of(path: []const u8) []const u8 {
    const base = base_name_of(path);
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
    const lower = buffer[0..extension.len];
    std.ascii.lowerString(lower, extension);
    return BY_EXTENSION.get(lower);
}

/// The table from a file name (exact case) to its built-in grammar, built from the names of
/// BUILTINS: files such as `Makefile` or `.gitignore`, whose extension names no grammar.
const BY_NAME = blk: {
    var count: usize = 0;
    for (std.enums.values(Builtin)) |builtin| count += BUILTINS.get(builtin).names.len;
    var pairs: [count]struct { []const u8, Known } = undefined;
    var index: usize = 0;
    for (std.enums.values(Builtin)) |builtin| {
        for (BUILTINS.get(builtin).names) |name| {
            pairs[index] = .{ name, .{ .builtin = builtin } };
            index += 1;
        }
    }
    break :blk std.StaticStringMap(Known).initComptime(pairs);
};

/// The known grammar of a file: its file name first (`Makefile`, `.gitignore`), then its
/// extension. The census, the tree finder and the highlighter read files through this one
/// lookup.
pub fn known_of_path(path: []const u8) ?Known {
    if (BY_NAME.get(base_name_of(path))) |known| return known;
    return known_of_extension(extension_of(path));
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

/// The hint of a downloaded grammar with an outline query that is not installed, or null for a
/// grammar with no outline query (reference: code_tags/outline_support.odin:65, Missing_Install).
pub fn missing_install_hint(download: Download) ?[]const u8 {
    switch (download) {
        inline else => |tag| {
            if (comptime DOWNLOADS.get(tag).outline.len == 0) return null;
            return comptime std.fmt.comptimePrint(
                "{s} grammar is not installed; fix: ask the user to press Install for {s} on " ++
                    "the grammar notice above the composer; line-based guesses do not establish " ++
                    "symbol absence",
                .{ @tagName(tag), @tagName(tag) },
            );
        },
    }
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
    if (has(node_type, "macro")) return .macro;
    if (has(node_type, "method") or has(node_type, "constructor") or std.mem.eql(
        u8,
        node_type,
        "init_declaration",
    ) or
        std.mem.eql(u8, node_type, "deinit_declaration")) return .method;
    // One member of an enumeration; the names of its node differ by grammar.
    for ([_][]const u8{
        "enum_constant", "enum_entry", "enum_member", "enum_variant", "enum_case", "enumerator",
    }) |member| {
        if (has(node_type, member)) return .constant;
    }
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
    ) or std.mem.eql(u8, node_type, "mod_item")) return .module;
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
    try testing.expectEqual(Known{ .builtin = .python }, known_of_extension("py").?);
    try testing.expectEqual(Known{ .builtin = .odin }, known_of_extension("odin").?);
    try testing.expectEqual(Known{ .builtin = .c }, known_of_extension("H").?);
    try testing.expectEqual(Known{ .builtin = .json }, known_of_extension("json").?);
    try testing.expectEqual(Known{ .builtin = .json }, known_of_extension("jsonl").?);
    // The extensions of the reference (a0301b53d, languages.json), one per grammar group.
    try testing.expectEqual(Known{ .builtin = .cpp }, known_of_extension("inl").?);
    try testing.expectEqual(Known{ .builtin = .csharp }, known_of_extension("csx").?);
    try testing.expectEqual(Known{ .builtin = .ruby }, known_of_extension("jbuilder").?);
    try testing.expectEqual(Known{ .builtin = .php }, known_of_extension("phtml").?);
    try testing.expectEqual(Known{ .builtin = .zig }, known_of_extension("zon").?);
    try testing.expectEqual(Known{ .builtin = .python }, known_of_extension("pyw").?);
    try testing.expectEqual(Known{ .builtin = .markdown }, known_of_extension("md").?);
    try testing.expectEqual(Known{ .builtin = .bash }, known_of_extension("sh").?);
    try testing.expectEqual(Known{ .builtin = .bash }, known_of_extension("bashrc").?);
    try testing.expectEqual(@as(?Known, null), known_of_extension("a_very_long_extension_name"));
    // Each extension of a grammar maps back to it.
    for (std.enums.values(Builtin)) |builtin| {
        for (BUILTINS.get(builtin).extensions) |extension| {
            try testing.expectEqual(Known{ .builtin = builtin }, known_of_extension(extension).?);
        }
    }
    try testing.expectEqual(Known{ .builtin = .csharp }, known_of_id("csharp").?);
    try testing.expectEqualStrings("rs", extension_of("src/a.b/main.rs"));
    try testing.expectEqualStrings("", extension_of("src/a.b/Makefile"));
    try testing.expectEqual(DefKind.method, kind_of_node_type("method_declaration"));
    try testing.expectEqual(DefKind.@"struct", kind_of_node_type("struct_item"));
    try testing.expectEqual(DefKind.section, kind_of_node_type("block_mapping_pair"));
}
