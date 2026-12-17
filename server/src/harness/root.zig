//! The harness tools: read, write, edit, bash, grep, find and ls, their result shaping, the
//! warm shells and the background jobs. Callers reach them through `catalog.Catalog`.

pub const catalog = @import("catalog.zig");
pub const model_text = @import("model_text.zig");
pub const files = @import("files.zig");
pub const read_defs = @import("read_defs.zig");
pub const outcome = @import("outcome.zig");
pub const outcome_pieces = @import("outcome_pieces.zig");
pub const cap = @import("cap.zig");
pub const spill = @import("spill.zig");
pub const Procs = @import("procs.zig");
pub const bash = @import("bash.zig");
pub const agent_tools = @import("agent_tools.zig");
pub const project_notes = @import("project_notes.zig");
pub const shell_hints = @import("shell_hints.zig");
pub const Harness = @import("harness.zig");

test {
    _ = Harness;
    _ = catalog;
    _ = model_text;
    _ = files;
    _ = @import("files_test.zig");
    _ = read_defs;
    _ = @import("read_defs_test.zig");
    _ = @import("defs_cache.zig");
    _ = @import("file_cache.zig");
    _ = outcome;
    _ = outcome_pieces;
    _ = cap;
    _ = spill;
    _ = Procs;
    _ = bash;
    _ = @import("bash_facts.zig");
    _ = @import("changed_files.zig");
    _ = project_notes;
    _ = shell_hints;
    _ = @import("missing.zig");
    _ = @import("edit_match.zig");
    _ = @import("line_diff.zig");
    _ = @import("explore.zig");
    _ = @import("hit_role.zig");
    _ = @import("procs_test.zig");
    _ = @import("harness_test.zig");
    _ = @import("library_roots_test.zig");
    _ = @import("bash_known.zig");
    _ = @import("build_gate.zig");
    _ = @import("failure_lines.zig");
    _ = @import("zig_build_noise.zig");
}
