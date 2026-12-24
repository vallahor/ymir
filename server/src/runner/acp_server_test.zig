//! Pure protocol unit tests and end-to-end stdio integration tests for `ymir-server acp`.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const acp = @import("acp_server.zig");
const Runner = @import("runner.zig");
const wire = @import("../backend/wire.zig");
const frame = @import("../wire/frame.zig");
const safe_root = @import("safe_root");

const AcpTranslator = acp.AcpTranslator;

fn parse_json(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
    return parsed.value;
}

test "acp_server: parse_args validates flags and backends" {
    const def = acp.parse_args(&.{}).?;
    try testing.expectEqual(acp.BackendArg.ymir, def.backend);
    try testing.expectEqualStrings("", def.state_dir);
    try testing.expect(!def.help);

    const fake = acp.parse_args(&.{ "--state", "/tmp/st", "--backend", "fake" }).?;
    try testing.expectEqual(acp.BackendArg.fake, fake.backend);
    try testing.expectEqualStrings("/tmp/st", fake.state_dir);

    const help = acp.parse_args(&.{"--help"}).?;
    try testing.expect(help.help);

    try testing.expect(acp.parse_args(&.{"--unknown"}) == null);
    try testing.expect(acp.parse_args(&.{"--state"}) == null);
    try testing.expect(acp.parse_args(&.{ "--backend", "bogus" }) == null);
    try testing.expect(acp.parse_args(&.{ "--state", "" }) == null);
}

test "acp_server: generate_session_id produces valid s_<16 hex> ids" {
    var buf1: [18]u8 = undefined;
    var buf2: [18]u8 = undefined;
    const id1 = acp.generate_session_id(testing.io, &buf1);
    const id2 = acp.generate_session_id(testing.io, &buf2);
    try testing.expectEqual(@as(usize, 18), id1.len);
    try testing.expect(std.mem.startsWith(u8, id1, "s_"));
    try testing.expect(Runner.valid_session_id(id1));
    try testing.expect(Runner.valid_session_id(id2));
    try testing.expect(!std.mem.eql(u8, id1, id2));
}

test "acp_server: initialize responds with protocolVersion, agentInfo, and capabilities" {
    var tr = AcpTranslator.init(testing.allocator, "1.2.3-test");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const act = try tr.handle_acp_line(arena,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}
    );
    const reply = switch (act) {
        .reply_client => |r| r,
        else => return error.UnexpectedAction,
    };

    const root = try parse_json(arena, reply);
    try testing.expectEqual(@as(i64, 1), wire.json_i64(root, "id"));
    const res = wire.json_field(root, "result").?;
    try testing.expectEqual(@as(i64, 1), wire.json_i64(res, "protocolVersion"));
    const info = wire.json_field(res, "agentInfo").?;
    try testing.expectEqualStrings("ymir", wire.json_str(info, "name"));
    try testing.expectEqualStrings("1.2.3-test", wire.json_str(info, "version"));
    const caps = wire.json_field(res, "agentCapabilities").?;
    try testing.expect(wire.json_bool(caps, "loadSession"));
    const pcaps = wire.json_field(caps, "promptCapabilities").?;
    try testing.expect(!wire.json_bool(pcaps, "image"));
    try testing.expect(!wire.json_bool(pcaps, "audio"));
    try testing.expect(!wire.json_bool(pcaps, "embeddedContext"));
}

test "acp_server: JSON-RPC error codes for parse error, unknown method, and invalid params" {
    var tr = AcpTranslator.init(testing.allocator, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Parse error (-32700)
    {
        const act = try tr.handle_acp_line(arena, "{not json");
        const root = try parse_json(arena, act.reply_client);
        const err_obj = wire.json_field(root, "error").?;
        try testing.expectEqual(acp.JSONRPC_PARSE_ERROR, wire.json_i64(err_obj, "code"));
    }

    // Method not found (-32601)
    {
        const act = try tr.handle_acp_line(arena,
            \\{"jsonrpc":"2.0","id":"req-9","method":"session/does_not_exist","params":{}}
        );
        const root = try parse_json(arena, act.reply_client);
        try testing.expectEqualStrings("req-9", wire.json_str(root, "id"));
        const err_obj = wire.json_field(root, "error").?;
        try testing.expectEqual(acp.JSONRPC_METHOD_NOT_FOUND, wire.json_i64(err_obj, "code"));
    }

    // Unknown notification gets no reply
    {
        const act = try tr.handle_acp_line(arena,
            \\{"jsonrpc":"2.0","method":"unknown/notification","params":{}}
        );
        try testing.expectEqual(std.meta.Tag(acp.AcpAction).none, std.meta.activeTag(act));
    }

    // Invalid params (-32602): missing cwd, bad sessionId, bad configId, missing modelId
    const bad_requests = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/load\"," ++
            "\"params\":{\"sessionId\":\"bad/id\",\"cwd\":\"/tmp\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\"," ++
            "\"params\":{\"sessionId\":\"s_1\",\"prompt\":\"not-array\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/set_config_option\"," ++
            "\"params\":{\"sessionId\":\"s_1\",\"configId\":\"bogus\",\"value\":\"x\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/set_model\"," ++
            "\"params\":{\"sessionId\":\"s_1\"}}",
    };
    for (bad_requests) |line| {
        const act = try tr.handle_acp_line(arena, line);
        const root = try parse_json(arena, act.reply_client);
        const err_obj = wire.json_field(root, "error").?;
        try testing.expectEqual(acp.JSONRPC_INVALID_PARAMS, wire.json_i64(err_obj, "code"));
    }
}

test "acp_server: translates message chunks, thought chunks, tool calls, usage, and stopReason" {
    var tr = AcpTranslator.init(testing.allocator, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Start prompt
    const prompt_act = try tr.handle_acp_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"session/prompt\"," ++
            "\"params\":{\"sessionId\":\"s_abc\",\"prompt\":" ++
            "[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"text\",\"text\":\"there\"}]}}",
    );
    const req = prompt_act.session_prompt;
    try testing.expectEqualStrings("hi\nthere", req.prompt_text);
    try tr.begin_prompt(req.rpc_id_raw, req.session_id, req.runner_rpc_id);

    // 1. Reasoning item started + delta -> agent_thought_chunk
    _ = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":1,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.started\",\"at\":\"T\",\"data\":{\"id\":\"r1\"," ++
            "\"turn\":\"t1\",\"kind\":\"reasoning\",\"status\":\"running\",\"at\":\"T\"," ++
            "\"data\":{\"text\":\"\"}}}}",
    );
    const r_delta = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.delta\",\"at\":\"T\"," ++
            "\"data\":{\"item\":\"r1\",\"field\":\"text\",\"offset\":0,\"text\":\"thinking...\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), r_delta.acp_lines.len);
    {
        const root = try parse_json(arena, r_delta.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("agent_thought_chunk", wire.json_str(upd, "sessionUpdate"));
        const content = wire.json_field(upd, "content");
        try testing.expectEqualStrings("thinking...", wire.json_str(content, "text"));
    }

    // 2. Tool call started (pending -> running -> progress -> completed)
    const tc_pending = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":2,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.started\",\"at\":\"T\",\"data\":{\"id\":\"tc1\"," ++
            "\"turn\":\"t1\",\"kind\":\"tool_call\",\"status\":\"running\",\"at\":\"T\"," ++
            "\"data\":{\"tool\":\"codemode\",\"args\":{\"code\":\"return 1\"}," ++
            "\"x-ymir/pending\":true}}}}",
    );
    try testing.expectEqual(@as(usize, 1), tc_pending.acp_lines.len);
    {
        const root = try parse_json(arena, tc_pending.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("tool_call", wire.json_str(upd, "sessionUpdate"));
        try testing.expectEqualStrings("tc1", wire.json_str(upd, "toolCallId"));
        try testing.expectEqualStrings("codemode", wire.json_str(upd, "name"));
        try testing.expectEqualStrings("pending", wire.json_str(upd, "status"));
    }

    const tc_running = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":3,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.started\",\"at\":\"T\",\"data\":{\"id\":\"tc1\"," ++
            "\"turn\":\"t1\",\"kind\":\"tool_call\",\"status\":\"running\",\"at\":\"T\"," ++
            "\"data\":{\"tool\":\"codemode\",\"args\":{\"code\":\"return 1\"}," ++
            "\"x-ymir/pending\":false}}}}",
    );
    try testing.expectEqual(@as(usize, 1), tc_running.acp_lines.len);
    {
        const root = try parse_json(arena, tc_running.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("tool_call_update", wire.json_str(upd, "sessionUpdate"));
        try testing.expectEqualStrings("in_progress", wire.json_str(upd, "status"));
    }

    const tc_prog = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.updated\",\"at\":\"T\"," ++
            "\"data\":{\"item\":\"tc1\",\"status_text\":\"running lua\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), tc_prog.acp_lines.len);
    {
        const root = try parse_json(arena, tc_prog.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("tool_call_update", wire.json_str(upd, "sessionUpdate"));
        try testing.expectEqualStrings("running lua", wire.json_str(upd, "title"));
    }

    const tc_done = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":4,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.completed\",\"at\":\"T\",\"data\":{\"id\":\"tc1\"," ++
            "\"turn\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"at\":\"T\"," ++
            "\"data\":{\"tool\":\"codemode\",\"args\":{\"code\":\"return 1\"}," ++
            "\"output\":\"ok 1\",\"result\":{\"ok\":true}}}}}",
    );
    try testing.expectEqual(@as(usize, 1), tc_done.acp_lines.len);
    {
        const root = try parse_json(arena, tc_done.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("tool_call_update", wire.json_str(upd, "sessionUpdate"));
        try testing.expectEqualStrings("completed", wire.json_str(upd, "status"));
        const content = wire.json_field(upd, "content").?.array.items;
        const inner = wire.json_field(content[0], "content").?;
        try testing.expectEqualStrings("ok 1", wire.json_str(inner, "text"));
    }

    // 3. Agent message started + delta -> agent_message_chunk
    _ = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":5,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.started\",\"at\":\"T\",\"data\":{\"id\":\"a1\"," ++
            "\"turn\":\"t1\",\"kind\":\"agent_message\",\"status\":\"running\",\"at\":\"T\"," ++
            "\"data\":{\"text\":\"\"}}}}",
    );
    const m_delta = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.delta\",\"at\":\"T\"," ++
            "\"data\":{\"item\":\"a1\",\"field\":\"text\",\"offset\":0,\"text\":\"Hello world\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), m_delta.acp_lines.len);
    {
        const root = try parse_json(arena, m_delta.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("agent_message_chunk", wire.json_str(upd, "sessionUpdate"));
        const content = wire.json_field(upd, "content");
        try testing.expectEqualStrings("Hello world", wire.json_str(content, "text"));
    }

    // 4. Stats/usage -> usage_update
    const stats_out = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_abc\"," ++
            "\"type\":\"stats.updated\",\"at\":\"T\"," ++
            "\"data\":{\"context_tokens\":1500,\"context_window\":200000,\"cost\":0.02}}}",
    );
    try testing.expectEqual(@as(usize, 1), stats_out.acp_lines.len);
    {
        const root = try parse_json(arena, stats_out.acp_lines[0]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings("usage_update", wire.json_str(upd, "sessionUpdate"));
        try testing.expectEqual(@as(u64, 1500), wire.json_u64(upd, "used"));
        try testing.expectEqual(@as(u64, 200000), wire.json_u64(upd, "size"));
    }

    // 5. turn.completed -> prompt result with stopReason: end_turn & usage
    const done = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":6,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"turn.completed\",\"at\":\"T\"," ++
            "\"data\":{\"status\":\"completed\",\"usage\":{\"input\":100,\"output\":25," ++
            "\"cache_read\":10,\"cache_write\":0,\"cost\":0.01}}}}",
    );
    try testing.expect(done.prompt_done);
    try testing.expectEqual(@as(usize, 1), done.acp_lines.len);
    {
        const root = try parse_json(arena, done.acp_lines[0]);
        try testing.expectEqual(@as(i64, 42), wire.json_i64(root, "id"));
        const res = wire.json_field(root, "result").?;
        try testing.expectEqualStrings("end_turn", wire.json_str(res, "stopReason"));
        const u = wire.json_field(res, "usage").?;
        try testing.expectEqual(@as(u64, 100), wire.json_u64(u, "inputTokens"));
        try testing.expectEqual(@as(u64, 25), wire.json_u64(u, "outputTokens"));
    }
}

test "acp_server: map_stop_reason covers end_turn, cancelled, max_tokens, and refusal" {
    try testing.expectEqual(acp.StopReason.end_turn, acp.map_stop_reason(.completed, false, ""));
    try testing.expectEqual(acp.StopReason.cancelled, acp.map_stop_reason(.completed, true, ""));
    try testing.expectEqual(acp.StopReason.cancelled, acp.map_stop_reason(.interrupted, false, ""));
    try testing.expectEqual(
        acp.StopReason.max_tokens,
        acp.map_stop_reason(.failed, false, "stop reason: max_tokens reached"),
    );
    try testing.expectEqual(
        acp.StopReason.refusal,
        acp.map_stop_reason(.failed, false, "policy refusal"),
    );
}

test "acp_server: permission request deduplication and round-trip outcomes" {
    var tr = AcpTranslator.init(testing.allocator, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Runner emits request.opened followed by request/approval for the same request id.
    const opened = try tr.handle_runner_line(
        arena,
        "s_perm",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":1,\"session\":\"s_perm\"," ++
            "\"type\":\"request.opened\",\"at\":\"T\",\"data\":{\"request\":\"rq1\"," ++
            "\"session\":\"s_perm\",\"item\":\"tc9\",\"kind\":\"command\"," ++
            "\"command\":\"rm -rf build\",\"reason\":\"run command\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), opened.acp_lines.len);

    const dup_rpc = try tr.handle_runner_line(
        arena,
        "s_perm",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"request/approval\"," ++
            "\"params\":{\"request\":\"rq1\",\"session\":\"s_perm\",\"item\":\"tc9\"," ++
            "\"kind\":\"command\",\"command\":\"rm -rf build\",\"reason\":\"run command\"}}",
    );
    // Deduplicated: no second outbound permission request!
    try testing.expectEqual(@as(usize, 0), dup_rpc.acp_lines.len);

    const ask = try parse_json(arena, opened.acp_lines[0]);
    const acp_req_id = wire.json_u64(ask, "id");
    try testing.expectEqualStrings("session/request_permission", wire.json_str(ask, "method"));
    const params = wire.json_field(ask, "params").?;
    try testing.expectEqualStrings("s_perm", wire.json_str(params, "sessionId"));
    try testing.expectEqual(@as(usize, 4), wire.json_field(params, "options").?.array.items.len);

    // Client answers allow_once -> request/respond with decision "once"
    const client_reply = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"outcome\":" ++
            "{{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}}}}}",
        .{acp_req_id},
    );
    const act = try tr.handle_acp_line(arena, client_reply);
    const perm = act.permission_reply;
    const respond_json = try parse_json(arena, perm.runner_line);
    try testing.expectEqualStrings("request/respond", wire.json_str(respond_json, "method"));
    const rparams = wire.json_field(respond_json, "params").?;
    try testing.expectEqualStrings("rq1", wire.json_str(rparams, "request"));
    try testing.expectEqualStrings("once", wire.json_str(rparams, "decision"));

    // Policy dialog with allow_always -> "session"; reject -> "deny"; cancelled -> "cancel".
    const dialog_req = try tr.handle_runner_line(
        arena,
        "s_perm",
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"request/dialog\"," ++
            "\"params\":{\"request\":\"rq2\",\"session\":\"s_perm\",\"kind\":\"select\"," ++
            "\"title\":\"Approve\",\"options\":[{\"id\":\"once\",\"label\":\"Once\"}," ++
            "{\"id\":\"session\",\"label\":\"Session\"},{\"id\":\"deny\",\"label\":\"Deny\"}]}}",
    );
    try testing.expectEqual(@as(usize, 1), dialog_req.acp_lines.len);
    const ask2_id = wire.json_u64(try parse_json(arena, dialog_req.acp_lines[0]), "id");
    const allow_always_reply = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"outcome\":" ++
            "{{\"outcome\":\"selected\",\"optionId\":\"allow_always\"}}}}}}",
        .{ask2_id},
    );
    const act2 = try tr.handle_acp_line(arena, allow_always_reply);
    const r2 = try parse_json(arena, act2.permission_reply.runner_line);
    const r2_params = wire.json_field(r2, "params");
    try testing.expectEqualStrings("session", wire.json_str(r2_params, "decision"));

    const deny_val = try parse_json(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"outcome\":" ++
            "{\"outcome\":\"selected\",\"optionId\":\"reject_always\"}}}",
    );
    try testing.expectEqual(.deny, acp.decode_permission_reply(deny_val, true));
    const cancel_val = try parse_json(arena,
        \\{"jsonrpc":"2.0","id":99,"result":{"outcome":{"outcome":"cancelled"}}}
    );
    try testing.expectEqual(.cancel, acp.decode_permission_reply(cancel_val, false));
}

test "acp_server: config option mapping for model, thought_level, thinking_level, and set_model" {
    var tr = AcpTranslator.init(testing.allocator, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tr.apply_settings_read(
        arena,
        "{\"settings\":[{\"key\":\"model\",\"value\":\"test-provider/model-a\"," ++
            "\"scope\":\"session\"},{\"key\":\"thinking\",\"value\":\"medium\"," ++
            "\"scope\":\"session\"}]}",
    );
    try tr.apply_model_list(
        arena,
        "{\"current\":\"test-provider/model-a\",\"models\":" ++
            "[{\"provider\":\"test-provider\",\"id\":\"model-a\",\"name\":\"Model A\"}]}",
    );

    const set_thought = try tr.handle_acp_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/set_config_option\"," ++
            "\"params\":{\"sessionId\":\"s_1\",\"configId\":\"thought_level\",\"value\":\"high\"}}",
    );
    const sc1 = set_thought.set_config;
    try testing.expectEqual(acp.ConfigOptionId.thought_level, sc1.config_id);
    const sw1 = try parse_json(arena, sc1.runner_line);
    try testing.expectEqualStrings("settings/write", wire.json_str(sw1, "method"));
    const p1 = wire.json_field(sw1, "params").?;
    try testing.expectEqualStrings("thinking", wire.json_str(p1, "key"));
    try testing.expectEqualStrings("high", wire.json_str(p1, "value"));

    const set_thinking = try tr.handle_acp_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"session/set_config_option\"," ++
            "\"params\":{\"sessionId\":\"s_1\",\"configId\":\"thinking_level\",\"value\":\"low\"}}",
    );
    try testing.expectEqual(acp.ConfigOptionId.thinking_level, set_thinking.set_config.config_id);
    const sw2 = try parse_json(arena, set_thinking.set_config.runner_line);
    const p2 = wire.json_field(sw2, "params").?;
    try testing.expectEqualStrings("thinking", wire.json_str(p2, "key"));

    const set_model = try tr.handle_acp_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"session/set_model\"," ++
            "\"params\":{\"sessionId\":\"s_1\",\"modelId\":\"test-provider/model-b\"}}",
    );
    const sw3 = try parse_json(arena, set_model.set_config.runner_line);
    const p3 = wire.json_field(sw3, "params").?;
    try testing.expectEqualStrings("model", wire.json_str(p3, "key"));
    try testing.expectEqualStrings("test-provider/model-b", wire.json_str(p3, "value"));

    try tr.apply_config_change(.thought_level, "high");
    try tr.apply_config_change(.model, "test-provider/model-b");
    const cfg_res = try tr.format_config_options_result(arena, "12");
    const cfg_root = try parse_json(arena, cfg_res);
    const cfg_result = wire.json_field(cfg_root, "result");
    const opts = wire.json_field(cfg_result, "configOptions").?.array.items;
    try testing.expectEqual(@as(usize, 2), opts.len);
    try testing.expectEqualStrings("model", wire.json_str(opts[0], "id"));
    try testing.expectEqualStrings("test-provider/model-b", wire.json_str(opts[0], "currentValue"));
    try testing.expectEqualStrings("thought_level", wire.json_str(opts[1], "id"));
    try testing.expectEqualStrings("high", wire.json_str(opts[1], "currentValue"));
}

test "acp_server: replay items translate user, agent, reasoning, and tool calls" {
    var tr = AcpTranslator.init(testing.allocator, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const items_json =
        "[" ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\",\"at\":\"T\"," ++
        "\"data\":{\"text\":\"hello\",\"mode\":\"queue\",\"client\":\"c\"}}," ++
        "{\"id\":\"r1\",\"kind\":\"reasoning\",\"status\":\"completed\",\"at\":\"T\"," ++
        "\"data\":{\"text\":\"plan\"}}," ++
        "{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"at\":\"T\"," ++
        "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"a.zig\"}," ++
        "\"output\":\"const x = 1;\"}}," ++
        "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\",\"at\":\"T\"," ++
        "\"data\":{\"text\":\"done\"}}" ++
        "]";
    const updates = try tr.translate_replay_items(arena, "s_r", items_json);
    try testing.expectEqual(@as(usize, 5), updates.len);

    const expected_kinds = [_][]const u8{
        "user_message_chunk",
        "agent_thought_chunk",
        "tool_call",
        "tool_call_update",
        "agent_message_chunk",
    };
    for (expected_kinds, 0..) |want, i| {
        const root = try parse_json(arena, updates[i]);
        const upd = wire.json_field(wire.json_field(root, "params"), "update").?;
        try testing.expectEqualStrings(want, wire.json_str(upd, "sessionUpdate"));
    }
}

test "acp_server: session/cancel emits turn/interrupt and marks active prompt cancelled" {
    var tr = AcpTranslator.init(testing.allocator, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prompt_act = try tr.handle_acp_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"session/prompt\"," ++
            "\"params\":{\"sessionId\":\"s_cancel\"," ++
            "\"prompt\":[{\"type\":\"text\",\"text\":\"work\"}]}}",
    );
    try tr.begin_prompt(
        prompt_act.session_prompt.rpc_id_raw,
        prompt_act.session_prompt.session_id,
        prompt_act.session_prompt.runner_rpc_id,
    );

    const cancel_act = try tr.handle_acp_line(arena,
        \\{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s_cancel"}}
    );
    const cancel_req = cancel_act.session_cancel;
    const cancel_json = try parse_json(arena, cancel_req.runner_line);
    try testing.expectEqualStrings("turn/interrupt", wire.json_str(cancel_json, "method"));
    const cancel_params = wire.json_field(cancel_json, "params");
    try testing.expectEqualStrings("s_cancel", wire.json_str(cancel_params, "session"));

    const done = try tr.handle_runner_line(
        arena,
        "s_cancel",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":2," ++
            "\"session\":\"s_cancel\"," ++
            "\"turn\":\"t1\",\"type\":\"turn.completed\",\"at\":\"T\"," ++
            "\"data\":{\"status\":\"interrupted\",\"usage\":{\"input\":0,\"output\":0," ++
            "\"cache_read\":0,\"cache_write\":0,\"cost\":0}}}}",
    );
    try testing.expect(done.prompt_done);
    try testing.expectEqual(@as(usize, 1), done.acp_lines.len);
    const reply = try parse_json(arena, done.acp_lines[0]);
    try testing.expectEqual(@as(i64, 77), wire.json_i64(reply, "id"));
    const res = wire.json_field(reply, "result");
    try testing.expectEqualStrings("cancelled", wire.json_str(res, "stopReason"));
}

fn read_child_line(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    reader: *frame.LineReader,
    file: std.Io.File,
) ![]const u8 {
    const deadline: std.Io.Timeout = .{
        .deadline = .fromNow(io, .{ .raw = .fromSeconds(20), .clock = .awake }),
    };
    while (true) {
        const next = reader.next();
        switch (next.status) {
            .line => return arena.dupe(u8, next.line),
            .too_long => continue,
            .more => {},
        }
        const buf = try reader.writable(gpa);
        var vectors = [_][]u8{buf};
        const op = try io.operateTimeout(.{
            .file_read_streaming = .{ .file = file, .data = &vectors },
        }, deadline);
        const n = try op.file_read_streaming;
        if (n == 0) return error.EndOfStream;
        reader.commit(n);
    }
}

test "acp_server: end-to-end stdio lifecycle, replay, and EOF shutdown" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;

    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{
        .sub_path = "state/settings.json",
        .data = "{\"sandbox\":\"off\"}",
    });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var iso = try safe_root.IsolatedRoot.create(gpa, io);
    defer iso.deinit(gpa, io);
    const env_cfg = iso.env();

    const abs_exe = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const repo_dir = try std.fs.path.join(arena, &.{ base, "repo" });
    const state_dir = try std.fs.path.join(arena, &.{ base, "state" });

    var child = try safe_root.spawn_isolated(gpa, io, env_cfg, .{
        .argv = &.{ abs_exe, "acp", "--backend", "fake", "--state", state_dir },
        .cwd = .{ .path = repo_dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    var reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
    defer reader.deinit(gpa);

    const stdin_f = child.stdin.?;
    const stdout_f = child.stdout.?;

    // 1. initialize
    try stdin_f.writeStreamingAll(
        io,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
            "\"params\":{\"protocolVersion\":1}}\n",
    );
    const init_line = try read_child_line(io, gpa, arena, &reader, stdout_f);
    const init_json = try parse_json(arena, init_line);
    try testing.expectEqual(@as(i64, 1), wire.json_i64(init_json, "id"));
    const init_res = wire.json_field(init_json, "result").?;
    try testing.expectEqual(@as(i64, 1), wire.json_i64(init_res, "protocolVersion"));
    const agent_info = wire.json_field(init_res, "agentInfo");
    try testing.expectEqualStrings("ymir", wire.json_str(agent_info, "name"));
    const agent_caps = wire.json_field(init_res, "agentCapabilities");
    try testing.expect(wire.json_bool(agent_caps, "loadSession"));

    // 2. session/new
    var new_req: std.ArrayList(u8) = .empty;
    try new_req.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":",
    );
    try wire.append_json_string(&new_req, arena, repo_dir);
    try new_req.appendSlice(arena, "}}\n");
    try stdin_f.writeStreamingAll(io, new_req.items);

    const new_line = try read_child_line(io, gpa, arena, &reader, stdout_f);
    const new_json = try parse_json(arena, new_line);
    try testing.expectEqual(@as(i64, 2), wire.json_i64(new_json, "id"));
    const new_res = wire.json_field(new_json, "result").?;
    const session_id = try arena.dupe(u8, wire.json_str(new_res, "sessionId"));
    try testing.expect(std.mem.startsWith(u8, session_id, "s_"));
    try testing.expect(Runner.valid_session_id(session_id));

    // 3. session/prompt -> expect streaming agent_message_chunk + end_turn response
    var prompt_req: std.ArrayList(u8) = .empty;
    try prompt_req.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&prompt_req, arena, session_id);
    try prompt_req.appendSlice(
        arena,
        ",\"prompt\":[{\"type\":\"text\",\"text\":\"hello acp\"}]}}\n",
    );
    try stdin_f.writeStreamingAll(io, prompt_req.items);

    var streamed_text: std.ArrayList(u8) = .empty;
    var got_prompt_reply = false;
    var guard: usize = 0;
    while (!got_prompt_reply and guard < 64) : (guard += 1) {
        const line = try read_child_line(io, gpa, arena, &reader, stdout_f);
        const msg = try parse_json(arena, line);
        if (wire.json_field(msg, "id")) |id_val| {
            if (id_val == .integer and id_val.integer == 3) {
                const res = wire.json_field(msg, "result").?;
                try testing.expectEqualStrings("end_turn", wire.json_str(res, "stopReason"));
                got_prompt_reply = true;
            }
        } else if (std.mem.eql(u8, wire.json_str(msg, "method"), "session/update")) {
            const upd = wire.json_field(wire.json_field(msg, "params"), "update").?;
            if (std.mem.eql(u8, wire.json_str(upd, "sessionUpdate"), "agent_message_chunk")) {
                const content = wire.json_field(upd, "content");
                try streamed_text.appendSlice(arena, wire.json_str(content, "text"));
            }
        }
    }
    try testing.expect(got_prompt_reply);
    try testing.expect(std.mem.indexOf(u8, streamed_text.items, "fake reply: hello acp") != null);

    // 4. session/set_config_option (thought_level = high)
    var cfg_req: std.ArrayList(u8) = .empty;
    try cfg_req.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/set_config_option\"," ++
            "\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&cfg_req, arena, session_id);
    try cfg_req.appendSlice(arena, ",\"configId\":\"thought_level\",\"value\":\"high\"}}\n");
    try stdin_f.writeStreamingAll(io, cfg_req.items);

    const cfg_line = try read_child_line(io, gpa, arena, &reader, stdout_f);
    const cfg_json = try parse_json(arena, cfg_line);
    try testing.expectEqual(@as(i64, 4), wire.json_i64(cfg_json, "id"));
    const cfg_result = wire.json_field(cfg_json, "result");
    const cfg_opts = wire.json_field(cfg_result, "configOptions").?.array.items;
    var found_high = false;
    for (cfg_opts) |opt| {
        if (std.mem.eql(u8, wire.json_str(opt, "id"), "thought_level") and
            std.mem.eql(u8, wire.json_str(opt, "currentValue"), "high"))
        {
            found_high = true;
        }
    }
    try testing.expect(found_high);

    // 5. session/cancel notification (idle) + session/load replay check
    var cancel_req: std.ArrayList(u8) = .empty;
    try cancel_req.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&cancel_req, arena, session_id);
    try cancel_req.appendSlice(arena, "}}\n");
    try stdin_f.writeStreamingAll(io, cancel_req.items);

    var load_req: std.ArrayList(u8) = .empty;
    try load_req.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/load\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&load_req, arena, session_id);
    try load_req.appendSlice(arena, ",\"cwd\":");
    try wire.append_json_string(&load_req, arena, repo_dir);
    try load_req.appendSlice(arena, "}}\n");
    try stdin_f.writeStreamingAll(io, load_req.items);

    var replayed_user = false;
    var replayed_agent = false;
    var got_load_reply = false;
    guard = 0;
    while (!got_load_reply and guard < 64) : (guard += 1) {
        const line = try read_child_line(io, gpa, arena, &reader, stdout_f);
        const msg = try parse_json(arena, line);
        if (wire.json_field(msg, "id")) |id_val| {
            if (id_val == .integer and id_val.integer == 5) {
                try testing.expect(wire.json_field(msg, "result") != null);
                got_load_reply = true;
            }
        } else if (std.mem.eql(u8, wire.json_str(msg, "method"), "session/update")) {
            const upd = wire.json_field(wire.json_field(msg, "params"), "update").?;
            const kind = wire.json_str(upd, "sessionUpdate");
            const txt = wire.json_str(wire.json_field(upd, "content"), "text");
            if (std.mem.eql(u8, kind, "user_message_chunk") and
                std.mem.indexOf(u8, txt, "hello acp") != null)
            {
                replayed_user = true;
            }
            if (std.mem.eql(u8, kind, "agent_message_chunk") and
                std.mem.indexOf(u8, txt, "fake reply: hello acp") != null)
            {
                replayed_agent = true;
            }
        }
    }
    try testing.expect(got_load_reply);
    try testing.expect(replayed_user);
    try testing.expect(replayed_agent);

    // 6. Clean EOF shutdown: close stdin and verify exit code 0.
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);

    // 7. Cold session/load in a fresh ephemeral process replays persisted history.
    var child2 = try safe_root.spawn_isolated(gpa, io, env_cfg, .{
        .argv = &.{ abs_exe, "acp", "--backend", "fake", "--state", state_dir },
        .cwd = .{ .path = repo_dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    var reader2 = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
    defer reader2.deinit(gpa);

    try child2.stdin.?.writeStreamingAll(io, load_req.items);
    var cold_user = false;
    var cold_agent = false;
    var cold_done = false;
    guard = 0;
    while (!cold_done and guard < 64) : (guard += 1) {
        const line = try read_child_line(io, gpa, arena, &reader2, child2.stdout.?);
        const msg = try parse_json(arena, line);
        if (wire.json_field(msg, "id")) |id_val| {
            if (id_val == .integer and id_val.integer == 5) {
                try testing.expect(wire.json_field(msg, "result") != null);
                cold_done = true;
            }
        } else if (std.mem.eql(u8, wire.json_str(msg, "method"), "session/update")) {
            const upd = wire.json_field(wire.json_field(msg, "params"), "update").?;
            const kind = wire.json_str(upd, "sessionUpdate");
            const txt = wire.json_str(wire.json_field(upd, "content"), "text");
            if (std.mem.eql(u8, kind, "user_message_chunk") and
                std.mem.indexOf(u8, txt, "hello acp") != null)
            {
                cold_user = true;
            }
            if (std.mem.eql(u8, kind, "agent_message_chunk") and
                std.mem.indexOf(u8, txt, "fake reply: hello acp") != null)
            {
                cold_agent = true;
            }
        }
    }
    try testing.expect(cold_done);
    try testing.expect(cold_user);
    try testing.expect(cold_agent);

    child2.stdin.?.close(io);
    child2.stdin = null;
    const term2 = try child2.wait(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term2);
}
test "acp translator ignores tool argument deltas for tracked and untracked items" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tr = AcpTranslator.init(testing.allocator, "0.0.0");
    defer tr.deinit();

    // Tracked tool_call: field="args" delta must not emit tool output or mark emitted_delta.
    _ = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":1,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.started\",\"at\":\"T\"," ++
            "\"data\":{\"id\":\"tc_args\"," ++
            "\"turn\":\"t1\",\"kind\":\"tool_call\",\"status\":\"running\",\"at\":\"T\"," ++
            "\"data\":{\"tool\":\"read\",\"args\":{},\"x-ymir/pending\":true}}}}",
    );
    const tracked = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":2,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.delta\",\"at\":\"T\"," ++
            "\"data\":{\"item\":\"tc_args\",\"field\":\"args\",\"offset\":0," ++
            "\"text\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}}",
    );
    try testing.expectEqual(@as(usize, 0), tracked.acp_lines.len);
    try testing.expect(!tr.items.get("tc_args").?.emitted_delta);

    // Untracked item: field="args" delta must not leak as agent_message_chunk.
    const untracked = try tr.handle_runner_line(
        arena,
        "s_abc",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":3,\"session\":\"s_abc\"," ++
            "\"turn\":\"t1\",\"type\":\"item.delta\",\"at\":\"T\"," ++
            "\"data\":{\"item\":\"tc_missing\",\"field\":\"args\",\"offset\":0," ++
            "\"text\":\"{\\\"k\\\":1}\"}}}",
    );
    try testing.expectEqual(@as(usize, 0), untracked.acp_lines.len);
}
