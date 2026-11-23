//! Which draft key the composer's text belongs to, and when that is known. The app calls leave
//! when the view resets (a session switch started) and state_answered for each get_state answer,
//! and asks step each frame. Pure, so the order (leave, the switch's answer, get_state, arrive)
//! is tested without an App.

const std = @import("std");
const drafts = @import("drafts.zig");

const Allocator = std.mem.Allocator;

pub const BindStep = enum(u8) {
    /// The session on screen is not known yet: touch nothing.
    wait,
    /// The composer still belongs to the key.
    keep,
    /// The composer was nobody's: it now belongs to the key.
    arrive,
    /// "new:<cwd>" got its session file: the same composer, a new key.
    rename,
    /// Another session than the composer's (without a reset): leave, then arrive.
    switch_session,
};

pub const Bound = struct {
    step: BindStep,
    /// The key of the session on screen ("" with wait); the caller frees it.
    key: []const u8,
};

pub const Binding = struct {
    /// Owned. "": a switch is pending and the composer belongs to nobody.
    key: []const u8 = "",
    /// get_state was answered since the last switch started: session_file names the session
    /// on screen.
    ready: bool = false,

    pub fn deinit(binding: *Binding, gpa: Allocator) void {
        if (binding.key.len > 0) gpa.free(binding.key);
        binding.* = undefined;
    }

    pub fn set(binding: *Binding, gpa: Allocator, key: []const u8) Allocator.Error!void {
        const owned: []const u8 = if (key.len > 0) try gpa.dupe(u8, key) else "";
        if (binding.key.len > 0) gpa.free(binding.key);
        binding.key = owned;
    }

    /// The session is left: nothing is known until the next get_state.
    pub fn leave(binding: *Binding, gpa: Allocator) void {
        if (binding.key.len > 0) gpa.free(binding.key);
        binding.key = "";
        binding.ready = false;
    }

    /// A get_state answer. One that came while a switch was pending was asked before it (the
    /// agent answers in order): it still names the old session.
    pub fn state_answered(binding: *Binding, switch_wait: bool) void {
        if (!switch_wait) binding.ready = true;
    }

    /// switching: the switch (and its get_messages) is not answered yet. ymir_exited: no agent
    /// will answer, and the app's own cwd names the session.
    pub fn step(
        binding: *const Binding,
        gpa: Allocator,
        session_file: []const u8,
        cwd: []const u8,
        switching: bool,
        ymir_exited: bool,
    ) Allocator.Error!Bound {
        if (switching or (!binding.ready and !ymir_exited)) return .{ .step = .wait, .key = "" };
        const key = try drafts.key_of(gpa, session_file, cwd);
        const kind: BindStep = if (std.mem.eql(u8, key, binding.key))
            .keep
        else if (binding.key.len == 0)
            .arrive
        else if (drafts.is_new_key(binding.key) and !drafts.is_new_key(key))
            .rename
        else
            .switch_session;
        return .{ .step = kind, .key = key };
    }
};
