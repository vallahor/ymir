//! The policy: actions, rules, layers and the floor; one check for every route; the codemode
//! pre-run check; the bash parse for intent; the audit log; the policy block of the payload.

pub const action = @import("action.zig");
pub const rules = @import("rules.zig");
pub const layers = @import("layers.zig");
pub const audit = @import("audit.zig");
pub const shell_hygiene = @import("shell_hygiene.zig");
pub const shell_redirect = @import("shell_redirect.zig");
pub const bash = @import("bash.zig");
pub const inline_code = @import("inline_code.zig");
pub const check = @import("check.zig");
pub const prerun = @import("prerun.zig");
pub const section = @import("section.zig");
pub const toon_context = @import("toon_context.zig");
pub const PolicyGate = @import("gate.zig");
pub const approval = @import("approval.zig");
pub const peer = @import("peer.zig");
pub const Kind = action.Kind;
pub const Action = action.Action;
pub const Decision = action.Decision;
pub const Layer = action.Layer;
pub const Roots = action.Roots;
pub const Policy = layers.Policy;
pub const Verdict = layers.Verdict;
pub const DenyPath = layers.DenyPath;
pub const FloorPath = layers.FloorPath;
pub const Mode = layers.Mode;
pub const Role = layers.Role;
pub const PolicySwitch = layers.PolicySwitch;
pub const PolicyDefault = layers.PolicyDefault;
pub const Capability = layers.Capability;
pub const CapabilitySet = layers.CapabilitySet;
pub const SimpleRuleList = layers.SimpleRuleList;
pub const floor_paths = layers.floor_paths;

test {
    _ = action;
    _ = rules;
    _ = layers;
    _ = audit;
    _ = shell_hygiene;
    _ = shell_redirect;
    _ = bash;
    _ = inline_code;
    _ = check;
    _ = @import("check_test.zig");
    _ = prerun;
    _ = section;
    _ = toon_context;
    _ = PolicyGate;
    _ = @import("gate_test.zig");
    _ = approval;
    _ = peer;
    _ = @import("policy_test.zig");
}
