-- Live conformance probe for installed signed-in agent backends (Claude Code & Antigravity `agy`).
--
--   zig-out/bin/ymir-server script tools/backend_conformance.lua [--claude-only | --agy-only] [--keep-tmp]
--
-- Opt-in: calls each installed product with its smallest model/level (Claude haiku / low,
-- agy low), using a temporary folder strictly under /tmp that is removed at exit.
-- Never writes ~/.claude, ~/.gemini, or ~/.codex.
--
-- Checks:
--   1. Tool surface matches descriptor `tool_name` + `inert_tools` (no write/shell built-ins).
--   2. Product token overhead stays within spec 3.6 rule 8 budgets (<= 1,200 Claude, <= 2,600 agy).
--   3. Startup-to-ready and turn timings (spec section 4) and zero permission prompts per codemode call.
--   4. `agy` 1.5+ accepts clientInfo {"name":"ymir", "version":...}.

local CLAUDE_MIN = { 2, 1, 332 }
local AGY_MIN = { 1, 5, 20 }
local CLAUDE_OVERHEAD_BUDGET = 1200
local AGY_OVERHEAD_BUDGET = 2600
local CLAUDE_TOOL_NAME = "mcp__ymir__codemode"
local AGY_TOOL_NAME = "mcp_ymir_codemode"
local AGY_INERT = {
  manage_task = true,
  list_resources = true,
  read_resource = true,
}

local run_claude = true
local run_agy = true
local keep_tmp = false

local i = 1
while i <= #arg do
  local a = arg[i]
  if a == "--claude-only" then
    run_agy = false
    i = i + 1
  elseif a == "--agy-only" then
    run_claude = false
    i = i + 1
  elseif a == "--keep-tmp" then
    keep_tmp = true
    i = i + 1
  elseif a == "--help" or a == "-h" then
    print("usage: ymir-server script tools/backend_conformance.lua [--claude-only|--agy-only] [--keep-tmp]")
    os.exit(0)
  else
    io.stderr:write("backend_conformance: unknown argument: " .. a .. "\n")
    os.exit(2)
  end
end

local function parse_semver(text)
  local maj, min, pat = (text or ""):match("(%d+)%.(%d+)%.(%d+)")
  if not maj then return nil end
  return { tonumber(maj), tonumber(min), tonumber(pat) }
end

local function semver_ge(a, b)
  if a[1] ~= b[1] then return a[1] > b[1] end
  if a[2] ~= b[2] then return a[2] > b[2] end
  return a[3] >= b[3]
end

local function semver_str(v)
  return string.format("%d.%d.%d", v[1], v[2], v[3])
end

local function which(name)
  local p = env.get("PATH") or ""
  for dir in (p .. ":"):gmatch("([^:]*):") do
    if dir ~= "" then
      local cand = path.join(dir, name)
      if fs.exists(cand) and not fs.is_dir(cand) then
        return cand
      end
    end
  end
  return nil
end

local function folder_rel_home(home, folder)
  local ch = home:gsub("/+$", "")
  local cf = folder:gsub("/+$", "")
  if cf == ch then return "." end
  if cf:sub(1, #ch + 1) == ch .. "/" then
    return cf:sub(#ch + 2)
  end
  local up = 0
  for _ in ch:gmatch("/") do up = up + 1 end
  local tail = cf:gsub("^/+", "")
  return string.rep("../", up) .. tail
end

local function build_clean_env(drop_exact, drop_prefix, set_map)
  local r = proc.run({ "/usr/bin/env" }, { timeout = 5 })
  local env_args = { "/usr/bin/env", "-i" }
  local dropped = {}
  for _, k in ipairs(drop_exact) do dropped[k] = true end
  for k, _ in pairs(set_map) do dropped[k] = true end

  if r.started and r.stdout then
    for line in (r.stdout .. "\n"):gmatch("(.-)\n") do
      local eq = line:find("=", 1, true)
      if eq and eq > 1 then
        local k = line:sub(1, eq - 1)
        local skip = dropped[k] or false
        if not skip then
          for _, pref in ipairs(drop_prefix) do
            if k:sub(1, #pref) == pref then
              skip = true
              break
            end
          end
        end
        if not skip then
          env_args[#env_args + 1] = line
        end
      end
    end
  end
  for k, v in pairs(set_map) do
    env_args[#env_args + 1] = k .. "=" .. v
  end
  return env_args
end

local function concat_lists(a, b)
  local out = {}
  for _, v in ipairs(a) do out[#out + 1] = v end
  for _, v in ipairs(b) do out[#out + 1] = v end
  return out
end

-- Minimal JSON-RPC 2.0 one-tool (`codemode`) MCP stdio responder for the conformance probe.
-- Passed inline to `/bin/sh -c` in the temporary MCP config so it streams line-by-line on stdio.
local MCP_STDIO_LOOP = [=[
log="$1"
while IFS= read -r line; do
  [ -z "$line" ] && continue
  id=$(printf '%s\n' "$line" | /usr/bin/sed -En 's/.*"id"[[:space:]]*:[[:space:]]*("[^"]*"|[0-9]+).*/\1/p')
  [ -z "$id" ] && continue
  case "$line" in
    *'"method":"initialize"'*|*'"method": "initialize"'*)
      pv=$(printf '%s\n' "$line" | /usr/bin/sed -En 's/.*"protocolVersion"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p')
      [ -z "$pv" ] && pv="2025-06-18"
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"%s","capabilities":{"tools":{}},"serverInfo":{"name":"ymir","version":"0.1.0-dev"}}}\n' "$id" "$pv"
      ;;
    *'"method":"ping"'*|*'"method": "ping"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
      ;;
    *'"method":"tools/list"'*|*'"method": "tools/list"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"codemode","description":"Run a Lua 5.4 script inside Ymir.","inputSchema":{"type":"object","properties":{"code":{"type":"string","description":"Lua 5.4 code."}},"required":["code"]}}]}}\n' "$id"
      ;;
    *'"method":"tools/call"'*|*'"method": "tools/call"'*)
      [ -n "$log" ] && printf 'call\n' >> "$log"
      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"probe_ok"}],"isError":false}}\n' "$id"
      ;;
    *)
      printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id"
      ;;
  esac
done
]=]

-- Create private temp directory strictly under /tmp.
local mk = proc.run({ "/usr/bin/mktemp", "-d", "/tmp/ymir-backend-conf.XXXXXX" }, { timeout = 10 })
if not mk.started or mk.exit ~= 0 then
  io.stderr:write("backend_conformance: failed to create temp directory under /tmp\n")
  os.exit(1)
end
local tmp_root = (mk.stdout or ""):gsub("%s+$", "")
assert(tmp_root:sub(1, 5) == "/tmp/", "temp dir must stay strictly under /tmp")
proc.run({ "/bin/chmod", "700", tmp_root }, { timeout = 5 })

local function cleanup()
  if not keep_tmp then
    fs.remove_tree(tmp_root)
  else
    print("kept temp folder: " .. tmp_root)
  end
end

local work_dir = path.join(tmp_root, "work")
assert(fs.mkdir(work_dir))

local home = env.get("HOME") or ""

-- ============================================================================
-- 1. Claude Code conformance probe
-- ============================================================================
local function probe_claude()
  print("\n=== Claude Code (claude-code) ===")
  local exe = which("claude")
  if not exe then
    print("SKIP: claude not found on PATH (install and run: claude auth login)")
    return true
  end
  local vr = proc.run({ exe, "--version" }, { timeout = 10 })
  local ver = parse_semver((vr.stdout or "") .. " " .. (vr.stderr or ""))
  if not ver then
    print("FAIL: could not parse claude --version: " .. tostring(vr.stdout))
    return false
  end
  print("binary: " .. exe .. " (version " .. semver_str(ver) .. ")")
  if not semver_ge(ver, CLAUDE_MIN) then
    print("FAIL: version " .. semver_str(ver) .. " < min " .. semver_str(CLAUDE_MIN))
    return false
  end

  local dir = path.join(tmp_root, "claude")
  local ctmp = path.join(dir, "tmp")
  local call_log = path.join(dir, "mcp_calls.log")
  assert(fs.mkdir(dir))
  assert(fs.mkdir(ctmp))

  local mcp_path = path.join(dir, "mcp.json")
  local sys_path = path.join(dir, "system.md")
  assert(fs.write(mcp_path, json.encode({
    mcpServers = {
      ymir = {
        command = "/bin/sh",
        args = { "-c", MCP_STDIO_LOOP, "_", call_log },
      },
    },
  })))
  assert(fs.write(sys_path, "You are a concise assistant. Reply briefly."))

  local env_prefix = build_clean_env(
    {
      "ANTHROPIC_API_KEY",
      "ANTHROPIC_AUTH_TOKEN",
      "ANTHROPIC_BASE_URL",
      "CLAUDE_CONFIG_DIR",
      "CLAUDE_CODE_USE_BEDROCK",
      "CLAUDE_CODE_USE_VERTEX",
      "TMPDIR",
    },
    { "ANTHROPIC_" },
    {
      TMPDIR = ctmp,
      MCP_TOOL_TIMEOUT = "86400000",
      MAX_MCP_OUTPUT_TOKENS = "200000",
      CLAUDE_CODE_DISABLE_AUTO_MEMORY = "1",
      CLAUDE_CODE_DISABLE_CLAUDE_MDS = "1",
      DISABLE_TELEMETRY = "1",
    }
  )

  local claude_argv = concat_lists(env_prefix, {
    exe,
    "-p",
    "--input-format", "stream-json",
    "--output-format", "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--permission-prompt-tool", "stdio",
    "--tools", "",
    "--mcp-config", mcp_path,
    "--strict-mcp-config",
    "--setting-sources", "",
    "--disable-slash-commands",
    "--system-prompt-file", sys_path,
    "--allowedTools", CLAUDE_TOOL_NAME,
    "--model", "haiku",
    "--effort", "low",
    "--autocompact", "200000",
  })

  -- Probe A: Minimal 2.2 overhead + init tool surface check.
  local prompt_line = json.encode({
    type = "user",
    message = {
      role = "user",
      content = { { type = "text", text = "Reply with just OK." } },
    },
  }) .. "\n"

  local t0 = time.clock()
  local h, err = proc.spawn(claude_argv, { cwd = work_dir, stdin = prompt_line })
  if not h then
    print("FAIL: spawn claude: " .. tostring(err))
    return false
  end

  local init_ms = nil
  local tools_seen = nil
  local mcp_connected = false
  local mcp_servers_raw = nil
  local permission_prompts = 0
  local overhead_tokens = nil
  local result_text = nil
  local result_err = nil
  local ttft_ms = nil
  local duration_ms = nil

  while true do
    local line = h:read_line(60000)
    if not line then break end
    local ok, ev = pcall(json.decode, line)
    if ok and type(ev) == "table" then
      if ev.type == "system" and ev.subtype == "init" then
        init_ms = (time.clock() - t0) * 1000
        tools_seen = ev.tools or {}
        mcp_servers_raw = ev.mcp_servers
        if type(ev.mcp_servers) == "table" then
          for _, srv in ipairs(ev.mcp_servers) do
            if srv.name == "ymir" and srv.status == "connected" then
              mcp_connected = true
            end
          end
        end
      elseif ev.type == "control_request" and type(ev.request) == "table" and ev.request.subtype == "can_use_tool" then
        permission_prompts = permission_prompts + 1
      elseif ev.type == "stream_event" and type(ev.event) == "table" and ev.event.type == "message_start" then
        if not ttft_ms and ev.ttft_ms then ttft_ms = ev.ttft_ms end
        local u = ev.event.message and ev.event.message.usage
        if not overhead_tokens and type(u) == "table" then
          overhead_tokens = (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0)
        end
      elseif ev.type == "result" then
        result_text = ev.result
        if ev.is_error then result_err = tostring(ev.result or ev.subtype) end
        duration_ms = ev.duration_ms
        if not overhead_tokens and type(ev.usage) == "table" then
          local u = ev.usage
          overhead_tokens = (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0)
        end
      end
    end
  end

  local total_ms = (time.clock() - t0) * 1000
  local code, werr = h:wait(5000)
  local stderr_out = h:stderr() or ""

  if result_err then
    print("FAIL: claude returned error: " .. result_err)
    if stderr_out ~= "" then print("  stderr: " .. stderr_out:sub(1, 400)) end
    return false
  end

  local ok_tools = false
  local bad_tools = {}
  if tools_seen then
    local saw_codemode = false
    for _, t in ipairs(tools_seen) do
      if t == CLAUDE_TOOL_NAME then
        saw_codemode = true
      else
        bad_tools[#bad_tools + 1] = t
      end
    end
    ok_tools = saw_codemode and (#bad_tools == 0)
  end

  print(string.format("  init_ms: %.0f ms, total_ms: %.0f ms, ttft_ms: %s, duration_ms: %s, exit: %s",
    init_ms or -1, total_ms, tostring(ttft_ms), tostring(duration_ms), tostring(code or werr)))
  print("  mcp_servers: " .. json.encode(mcp_servers_raw or {}))
  print("  tools_seen: " .. json.encode(tools_seen or {}))
  print("  permission_prompts: " .. tostring(permission_prompts))
  print(string.format("  overhead_tokens: %s (budget <= %d)", tostring(overhead_tokens), CLAUDE_OVERHEAD_BUDGET))
  print("  reply: " .. tostring(result_text))

  -- Probe B: Verify one codemode call executes via MCP with zero permission prompts.
  local call_prompt = json.encode({
    type = "user",
    message = {
      role = "user",
      content = { { type = "text", text = "Call mcp__ymir__codemode once with code 'return 1', then reply OK." } },
    },
  }) .. "\n"
  local t1 = time.clock()
  local h2 = assert(proc.spawn(claude_argv, { cwd = work_dir, stdin = call_prompt }))
  local call_perms = 0
  local saw_tool_result = false
  while true do
    local line = h2:read_line(60000)
    if not line then break end
    local ok, ev = pcall(json.decode, line)
    if ok and type(ev) == "table" then
      if ev.type == "control_request" and type(ev.request) == "table" and ev.request.subtype == "can_use_tool" then
        call_perms = call_perms + 1
      elseif ev.type == "user" and ev.tool_use_result ~= nil then
        saw_tool_result = true
      end
    end
  end
  local call_total_ms = (time.clock() - t1) * 1000
  h2:wait(5000)
  local mcp_called = fs.exists(call_log)
  print(string.format("  codemode call probe: saw_tool_result=%s, mcp_called=%s, permission_prompts=%d, total_ms=%.0f ms",
    tostring(saw_tool_result), tostring(mcp_called), call_perms, call_total_ms))

  local pass = mcp_connected
    and ok_tools
    and permission_prompts == 0
    and call_perms == 0
    and saw_tool_result
    and mcp_called
    and overhead_tokens ~= nil
    and overhead_tokens <= CLAUDE_OVERHEAD_BUDGET

  if not pass then
    print("FAIL: Claude Code conformance check failed")
    if #bad_tools > 0 then print("  unexpected tools: " .. table.concat(bad_tools, ", ")) end
    if overhead_tokens and overhead_tokens > CLAUDE_OVERHEAD_BUDGET then
      print(string.format("  overhead %d exceeds budget %d", overhead_tokens, CLAUDE_OVERHEAD_BUDGET))
    end
  else
    print("PASS: Claude Code conformance passed")
  end
  return pass
end

-- ============================================================================
-- 2. Antigravity `agy` conformance probe
-- ============================================================================
local function probe_agy()
  print("\n=== Antigravity (antigravity / agy) ===")
  local exe = nil
  if home ~= "" then
    local fixed = path.join(home, ".local/bin/agy")
    if fs.exists(fixed) and not fs.is_dir(fixed) then exe = fixed end
  end
  if not exe then exe = which("agy") end
  if not exe then
    print("SKIP: agy not found (install and run `agy` once and sign in with Google)")
    return true
  end

  local vr = proc.run({ exe, "--version" }, { timeout = 10 })
  local ver = parse_semver((vr.stdout or "") .. " " .. (vr.stderr or ""))
  if not ver then
    print("FAIL: could not parse agy --version: " .. tostring(vr.stdout))
    return false
  end
  print("binary: " .. exe .. " (version " .. semver_str(ver) .. ")")
  if not semver_ge(ver, AGY_MIN) then
    print("FAIL: version " .. semver_str(ver) .. " < min " .. semver_str(AGY_MIN))
    return false
  end

  local dir = path.join(tmp_root, "agy")
  local atmp = path.join(dir, "tmp")
  local queue_dir = path.join(dir, "q")
  local call_log = path.join(dir, "mcp_calls.log")
  local agents_dir = path.join(dir, "config/agents")
  assert(fs.mkdir(dir))
  assert(fs.mkdir(atmp))
  assert(fs.mkdir(queue_dir))
  assert(fs.mkdir(path.join(dir, "config")))
  assert(fs.mkdir(agents_dir))

  local ymir_md = table.concat({
    "---",
    "name: ymir",
    "description: Ymir's agent, every action goes through Ymir's codemode MCP tool.",
    "tools: []",
    "subagent: false",
    "mainAgent: true",
    "---",
    "# System Prompt",
    "You are a concise assistant. Reply briefly.",
    "",
  }, "\n")
  assert(fs.write(path.join(agents_dir, "ymir.md"), ymir_md))
  assert(fs.write(path.join(dir, "config/mcp_config.json"), json.encode({
    mcpServers = {
      ymir = {
        command = "/bin/sh",
        args = { "-c", MCP_STDIO_LOOP, "_", call_log },
        timeoutSeconds = -1,
        tools = { codemode = { eager = true } },
      },
    },
  })))

  local rel_home = folder_rel_home(home, dir)

  local env_prefix = build_clean_env(
    {
      "GEMINI_API_KEY",
      "GOOGLE_API_KEY",
      "GOOGLE_APPLICATION_CREDENTIALS",
      "GCLOUD_PROJECT",
      "CLOUDSDK_CORE_PROJECT",
      "GEMINI_HOME",
      "BROWSER",
      "TMPDIR",
      "PYTHONUNBUFFERED",
      "ANTIGRAVITY_HARNESS_PATH",
    },
    { "GOOGLE_CLOUD_", "AGY_ACP_" },
    { TMPDIR = atmp }
  )

  -- Feed JSON-RPC lines sequentially from queue_dir/in.0, in.1, ... into agy acp's stdin.
  local feeder = [[
q="$1"; shift
(
  i=0
  while true; do
    f="$q/in.$i"
    while [ ! -f "$f" ]; do
      [ -f "$q/done" ] && exit 0
      /bin/sleep 0.01
    done
    /bin/cat "$f"
    i=$((i + 1))
  done
) | exec "$@"
]]

  local sh_argv = concat_lists(env_prefix, {
    "/bin/sh",
    "-c",
    feeder,
    "_",
    queue_dir,
    exe,
    "acp",
    "--gemini-dir", rel_home,
    "--agent", "ymir",
    "--disable-telemetry",
    "--dangerously-skip-permissions",
  })

  local t0 = time.clock()
  local h, serr = proc.spawn(sh_argv, { cwd = work_dir })
  if not h then
    print("FAIL: spawn agy: " .. tostring(serr))
    return false
  end

  local send_seq = 0
  local function send_raw(json_line)
    local tmp_f = path.join(queue_dir, "tmp." .. send_seq)
    local fin_f = path.join(queue_dir, "in." .. send_seq)
    assert(fs.write(tmp_f, json_line .. "\n"))
    os.rename(tmp_f, fin_f)
    send_seq = send_seq + 1
  end

  local function close_stdin()
    fs.write(path.join(queue_dir, "done"), "1")
  end

  local client_info_ok = false
  local ready_ms = nil
  local session_id = nil
  local level_config = nil
  local permission_prompts = 0
  local bad_tools = {}
  local saw_codemode_call = false
  local overhead_tokens = nil
  local usage_used = nil
  local reply1 = {}
  local reply2 = {}

  local function read_until(target_id, reply_buf, timeout_ms)
    local deadline = time.clock() + (timeout_ms / 1000.0)
    while time.clock() < deadline do
      local rem = math.max(100, math.floor((deadline - time.clock()) * 1000))
      local line, rerr = h:read_line(rem)
      if not line then
        return nil, rerr or "eof"
      end
      local ok, msg = pcall(json.decode, line)
      if ok and type(msg) == "table" then
        if msg.id == target_id then
          if msg.error then
            return nil, "rpc error " .. tostring(msg.error.code) .. ": " .. tostring(msg.error.message)
          end
          return msg.result, nil
        elseif msg.method == "session/request_permission" then
          permission_prompts = permission_prompts + 1
          send_raw(json.encode({
            jsonrpc = "2.0",
            id = msg.id,
            result = { outcome = { outcome = "cancelled" } },
          }))
        elseif msg.method == "session/update" and type(msg.params) == "table" then
          local u = msg.params.update
          if type(u) == "table" then
            if u.sessionUpdate == "agent_message_chunk" and reply_buf then
              local t = u.content and u.content.text
              if t then reply_buf[#reply_buf + 1] = t end
            elseif u.sessionUpdate == "usage_update" then
              if not usage_used and (u.used or 0) > 0 then usage_used = u.used end
            elseif u.sessionUpdate == "tool_call" then
              local tname = u.name or ""
              if tname == AGY_TOOL_NAME then
                saw_codemode_call = true
              elseif tname ~= "" and not AGY_INERT[tname] then
                bad_tools[#bad_tools + 1] = tname
              end
            end
          end
        end
      end
    end
    return nil, "timeout"
  end

  -- 1. initialize with clientInfo {"name":"ymir","version":"0.1.0-dev"}
  send_raw(json.encode({
    jsonrpc = "2.0",
    id = 1,
    method = "initialize",
    params = {
      protocolVersion = 1,
      clientCapabilities = {
        fs = { readTextFile = false, writeTextFile = false },
        terminal = false,
      },
      clientInfo = { name = "ymir", version = "0.1.0-dev" },
    },
  }))
  local init_res, init_err = read_until(1, nil, 30000)
  if not init_res then
    close_stdin()
    h:kill()
    print("FAIL: agy initialize failed: " .. tostring(init_err))
    print("  stderr: " .. (h:stderr() or ""):sub(1, 400))
    return false
  end
  client_info_ok = true

  -- 2. session/new (raw JSON so mcpServers is an explicit JSON array `[]`)
  send_raw('{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":' .. json.encode(work_dir) .. ',"mcpServers":[]}}')
  local new_res, new_err = read_until(2, nil, 30000)
  if not new_res or not new_res.sessionId then
    close_stdin()
    h:kill()
    print("FAIL: agy session/new failed: " .. tostring(new_err))
    print("  stderr: " .. (h:stderr() or ""):sub(1, 400))
    return false
  end
  session_id = new_res.sessionId
  ready_ms = (time.clock() - t0) * 1000
  if type(new_res.configOptions) == "table" then
    for _, opt in ipairs(new_res.configOptions) do
      if opt.id == "thought_level" or opt.id == "thinking_level" then
        level_config = opt.id
      end
    end
  end

  -- 3. Set lowest thinking level ("low")
  if level_config then
    send_raw(json.encode({
      jsonrpc = "2.0",
      id = 3,
      method = "session/set_config_option",
      params = {
        sessionId = session_id,
        configId = level_config,
        value = "low",
      },
    }))
    read_until(3, nil, 15000)
  end

  -- 4. Turn 1: section 2.2 overhead check ("Reply with just OK.")
  local t1 = time.clock()
  send_raw(json.encode({
    jsonrpc = "2.0",
    id = 4,
    method = "session/prompt",
    params = {
      sessionId = session_id,
      prompt = { { type = "text", text = "Reply with just OK." } },
    },
  }))
  local p1_res, p1_err = read_until(4, reply1, 60000)
  local turn1_ms = (time.clock() - t1) * 1000
  if not p1_res then
    close_stdin()
    h:kill()
    print("FAIL: agy prompt 1 failed: " .. tostring(p1_err))
    print("  stderr: " .. (h:stderr() or ""):sub(1, 400))
    return false
  end
  if type(p1_res.usage) == "table" then
    local u = p1_res.usage
    overhead_tokens = u.inputTokens or 0
    if usage_used and usage_used > 0 and (overhead_tokens == 0 or usage_used < overhead_tokens) then
      overhead_tokens = usage_used
    end
  elseif usage_used then
    overhead_tokens = usage_used
  end

  -- 5. Turn 2: call mcp_ymir_codemode and verify zero permission prompts & tool surface.
  local t2 = time.clock()
  send_raw(json.encode({
    jsonrpc = "2.0",
    id = 5,
    method = "session/prompt",
    params = {
      sessionId = session_id,
      prompt = {
        {
          type = "text",
          text = "Call mcp_ymir_codemode once with code 'return 1', then reply with OK.",
        },
      },
    },
  }))
  local p2_res, p2_err = read_until(5, reply2, 60000)
  local turn2_ms = (time.clock() - t2) * 1000

  close_stdin()
  h:wait(3000)
  h:kill()

  local mcp_called = fs.exists(call_log)
  local p1_usage_str = p1_res.usage and json.encode(p1_res.usage) or "nil"
  print(string.format("  ready_ms: %.0f ms, turn1_ms: %.0f ms, turn2_ms: %.0f ms", ready_ms, turn1_ms, turn2_ms))
  print("  clientInfo ymir accepted: " .. tostring(client_info_ok))
  print("  level_config: " .. tostring(level_config))
  print("  turn1 usage: " .. p1_usage_str .. " (usage_update.used=" .. tostring(usage_used) .. ")")
  print(string.format("  overhead_tokens: %s (budget <= %d)", tostring(overhead_tokens), AGY_OVERHEAD_BUDGET))
  print("  turn1 reply: " .. table.concat(reply1):gsub("%s+", " "))
  print(string.format("  turn2 codemode_called: %s, mcp_called: %s, permission_prompts: %d",
    tostring(saw_codemode_call), tostring(mcp_called), permission_prompts))
  if p2_err then print("  turn2 error: " .. tostring(p2_err)) end

  local pass = client_info_ok
    and saw_codemode_call
    and mcp_called
    and (#bad_tools == 0)
    and permission_prompts == 0
    and overhead_tokens ~= nil
    and overhead_tokens <= AGY_OVERHEAD_BUDGET

  if not pass then
    print("FAIL: Antigravity conformance check failed")
    if #bad_tools > 0 then print("  unexpected tools: " .. table.concat(bad_tools, ", ")) end
    if overhead_tokens and overhead_tokens > AGY_OVERHEAD_BUDGET then
      print(string.format("  overhead %d exceeds budget %d", overhead_tokens, AGY_OVERHEAD_BUDGET))
    end
  else
    print("PASS: Antigravity conformance passed")
  end
  return pass
end

local ok_c = (not run_claude) or probe_claude()
local ok_a = (not run_agy) or probe_agy()

cleanup()
os.exit((ok_c and ok_a) and 0 or 1)
