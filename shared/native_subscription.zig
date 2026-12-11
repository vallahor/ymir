//! Identity of the built-in native Claude subscription. The Providers page can name it
//! before the host replies. Only the host's list authorizes key controls.
pub const NATIVE_SUBSCRIPTION = .{
    .id = "claude-subscription",
    .name = "Claude Subscription (native)",
    .key_env = "YMIR_CLAUDE_ACCESS_TOKEN",
};
