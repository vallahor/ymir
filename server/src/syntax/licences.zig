//! The licences of the grammars built into the server, for a client's About page
//! (`server_info.grammars` of the initialize reply). The revisions are the pins of build.zig.zon
//! and of server/vendor/tree_sitter/*/ORIGIN.md; the licences are the ones THIRD_PARTY.md names.
const std = @import("std");
const protocol = @import("../wire/protocol.zig");

pub const Builtin = @import("grammars.zig").Builtin;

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

/// Each built-in grammar, then the query files with their own licence (THIRD_PARTY.md: the
/// Zed queries of the odin grammar). reference: src/syntax_tree/licences.odin:67.
pub const GRAMMARS: [std.enums.values(Builtin).len + 1]protocol.GrammarLicence = list: {
    var out: [std.enums.values(Builtin).len + 1]protocol.GrammarLicence = undefined;
    for (std.enums.values(Builtin), 0..) |builtin, index| {
        const source = SOURCES.get(builtin);
        out[index] = .{
            .name = @tagName(builtin),
            .version = version_of(source.revision),
            .licence = source.licence,
            .repo = "github.com/" ++ source.repo,
        };
    }
    out[out.len - 1] = .{
        .name = "odin queries",
        .version = "0.3.16",
        .licence = "MIT",
        .repo = "github.com/zed-extensions/odin",
    };
    break :list out;
};
