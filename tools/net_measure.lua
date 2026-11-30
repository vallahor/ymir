-- Measures what a durable net could run without the model in stored sessions:
--
--   ymir-server script tools/net_measure.lua SESSION_DB [MORE_DB...]
--
-- It reads the agent_message table of each session.db, opened read-only, with no model and no
-- server. It finds the assistant turns whose tool calls only wait, read a status, reread a log,
-- merge after a green result or run again a command of an earlier turn. A durable net fires
-- these steps without a model call, so the tokens of these turns are an upper bound of the
-- gain. The script prints each rule next to its counts, so a reader can check it.

local USAGE = "usage: ymir-server script tools/net_measure.lua SESSION_DB [MORE_DB...]"

-- The categories in priority order: a turn takes the first category of its lines.
local CATEGORIES = { "merge", "wait", "log", "status", "repeat" }
local PRIORITY = {}
for i, name in ipairs(CATEGORIES) do PRIORITY[name] = i end

-- Green and red lines of the tool results before a merge (Lua patterns, on lower-case text).
local GREEN = { "exit[ =:]*0%f[%D]", "%d+ passed", "%f[%w]green%f[%W]" }
local RED = { "exit[ =:]*[1-9]", "[1-9]%d* failed", "%f[%w]fail%f[%W]", "%f[%w]error%f[%W]" }

local RULES = {
  { "turn", "an assistant turn with tool calls counts when each effect line matches a rule;" ..
    " it takes the first category in the order merge, wait, log, status, repeat" },
  { "effect", "a statement of the code (split at newlines and ';'; a line with an open" ..
    " bracket takes the next lines up to the closing one; long strings that are not a" ..
    " command and '--' comments removed) that calls tools.X, a harness helper (read_all," ..
    " wait, query, ...) or has a bash command; other tools than codemode and bash count as" ..
    " one effect line" },
  { "bash", "a command splits at ';', '&&', '||' and newlines; each part counts by its first" ..
    " program (pipe filters after it are ignored); 'cd' and 'echo' parts are neutral" },
  { "merge", "a bash part 'git merge --ff-only' when the tool results just before the turn" ..
    " are not errors, have a GREEN line and no RED line" },
  { "wait", "wait{, wait_for{ or job= (a background job poll); a bash part 'sleep N'" },
  { "log", "tail{, steps.log or a .log path; a bash part 'tail', or 'cat', 'grep' or 'wc' of" ..
    " a .log file" },
  { "status", "query{, worker{ without brief=, model= or cancel=, procs{, plan{}, git{} or" ..
    " git{log=; a bash part 'git log', 'git status', 'git rev-parse'," ..
    " 'git branch --show-current', 'git diff --stat', 'git diff --name-only', 'ps' or" ..
    " 'pgrep'" },
  { "repeat", "a line that matches no rule above and, with its strings and spaces" ..
    " collapsed, is a statement of an earlier turn of the session; and each other statement" ..
    " of the turn (also a plain assignment) is one of an earlier turn, so the input is the same" },
  { "GREEN", table.concat(GREEN, "  ") },
  { "RED", table.concat(RED, "  ") },
  { "tokens", "context = input + cacheRead + cacheWrite of the turn's usage; output = output;" ..
    " share = of all assistant turns of the session" },
}

local HELPERS = {}
for name in ([[read_all read_lines region refs where check claim git git_data search stacks
  replace_all tail wait_for procs outline around edit_files steps tests query wait worker msg
  plan start done close review db transcript lesson lessons consult ask_user checkpoint rewind
  scout pick]]):gmatch("%S+") do HELPERS[name] = true end

-- Reads a quoted string that starts at code[i]; returns its text and the index after it.
local function scan_string(code, i)
  local quote, out, j = code:sub(i, i), {}, i + 1
  while j <= #code do
    local c = code:sub(j, j)
    if c == "\\" then
      local d = code:sub(j + 1, j + 1)
      out[#out + 1] = (d == "n" and "\n") or (d == "t" and "\t") or d
      j = j + 2
    elseif c == quote then
      return table.concat(out), j + 1
    else
      out[#out + 1] = c
      j = j + 1
    end
  end
  return table.concat(out), j
end

-- Replaces each `command = <string>` by `command=<CMDn>`; returns the code and the commands.
local function extract_commands(code)
  local cmds, parts, pos = {}, {}, 1
  for _ = 1, #code + 1 do
    local s, e = code:find("command%s*=%s*", pos)
    if not s then break end
    local c, text, after = code:sub(e + 1, e + 1), nil, nil
    if c == '"' or c == "'" then
      text, after = scan_string(code, e + 1)
    else
      local eq, open_end = code:match("^%[(=*)%[()", e + 1)
      if eq then
        local close_s, close_e = code:find("]" .. eq .. "]", open_end, true)
        text = code:sub(open_end, (close_s or #code + 1) - 1)
        after = (close_e or #code) + 1
      end
    end
    if text then
      cmds[#cmds + 1] = text
      parts[#parts + 1] = code:sub(pos, s - 1) .. "command=<CMD" .. #cmds .. ">"
      pos = after
    else
      parts[#parts + 1] = code:sub(pos, e)
      pos = e + 1
    end
  end
  parts[#parts + 1] = code:sub(pos)
  return table.concat(parts), cmds
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function collapse(s) return trim((s:gsub("%s+", " "))) end

local function any_match(text, patterns)
  for _, p in ipairs(patterns) do if text:find(p) then return true end end
  return false
end

local function better(a, b)
  if not a then return b end
  if not b then return a end
  return PRIORITY[a] <= PRIORITY[b] and a or b
end

-- The category of one bash part, "neutral", or nil when it is not deterministic.
local function part_category(part, green)
  local first = trim(part:match("^[^|]*"))
  first = first:gsub("^git %-C %S+ ", "git ")
  if first == "" or first:find("^cd%f[%s]") or first:find("^echo%f[%s]") then return "neutral" end
  if first:find("^sleep %d") then return "wait" end
  if first:find("^git merge %-%-ff%-only") then return green and "merge" or nil end
  if first:find("^git log%f[%W]") or first:find("^git status%f[%W]")
    or first:find("^git rev%-parse%f[%W]") or first:find("^git branch %-%-show%-current")
    or first:find("^git diff %-%-stat") or first:find("^git diff %-%-name%-only")
    or first:find("^ps%f[%W]") or first:find("^pgrep%f[%W]") then return "status" end
  if first:find("^tail%f[%s]") then return "log" end
  if (first:find("^cat%f[%s]") or first:find("^grep%f[%s]") or first:find("^wc%f[%s]"))
    and first:find("%.log%f[%W]") then return "log" end
  return nil
end

local function command_category(cmd, green)
  local text = cmd:gsub("&&", "\n"):gsub("||", "\n"):gsub(";", "\n")
  local best = nil
  for part in (text .. "\n"):gmatch("([^\n]*)\n") do
    local c = part_category(part, green)
    if not c then return nil end
    if c ~= "neutral" then best = better(best, c) end
  end
  return best
end

local function is_effect(line)
  if line:find("tools%.[%a_]") or line:find("<CMD%d") then return true end
  for name in line:gmatch("([%a_][%w_]*)%s*[{(]") do
    if HELPERS[name] then return true end
  end
  return false
end

-- The rule category of one effect line, or nil.
local function line_category(line, cmds, green)
  if line:find("<CMD%d") then
    local best = nil
    for n in line:gmatch("<CMD(%d+)>") do
      local c = command_category(cmds[tonumber(n)], green)
      if not c then return nil end
      best = better(best, c)
    end
    return best
  end
  if line:find("%f[%w_]wait%s*[{(]") or line:find("%f[%w_]wait_for%s*[{(]")
    or line:find("%f[%w_]job%s*=") then return "wait" end
  if line:find("%f[%w_]tail%s*[{(]") or line:find("steps%.log")
    or line:find("%.log[\"'%]]") then return "log" end
  if line:find("%f[%w_]query%s*[{(]") or line:find("%f[%w_]procs%s*[{(]")
    or line:find("%f[%w_]plan%s*{%s*}") or line:find("%f[%w_]git%s*{%s*}")
    or line:find("%f[%w_]git%s*{%s*log%s*=") then return "status" end
  if line:find("%f[%w_]worker%s*{") and not line:find("brief%s*=")
    and not line:find("model%s*=") and not line:find("cancel%s*=") then return "status" end
  return nil
end

-- The code text of one tool call.
local function call_code(call)
  local args = type(call.arguments) == "table" and call.arguments or {}
  if call.name == "codemode" then return type(args.code) == "string" and args.code or "" end
  if call.name == "bash" then
    return "tools.bash{command=" .. string.format("%q", tostring(args.command or "")) .. "}"
  end
  return "tools." .. tostring(call.name) .. "{" .. json.encode(args) .. "}"
end

-- The statements of code: its lines without comments, where a line with an open bracket
-- takes the next lines up to the closing one.
local function statements(code)
  local out, buffer, depth = {}, {}, 0
  for raw in (code .. "\n"):gmatch("([^\n]*)\n") do
    local line = trim((raw:gsub("%-%-.*$", "")))
    if line ~= "" then
      buffer[#buffer + 1] = line
      local _, open = line:gsub("[{(]", "")
      local _, shut = line:gsub("[})]", "")
      depth = depth + open - shut
      if depth <= 0 then
        out[#out + 1] = table.concat(buffer, " ")
        buffer, depth = {}, 0
      end
    end
  end
  if #buffer > 0 then out[#out + 1] = table.concat(buffer, " ") end
  return out
end

-- The category of an assistant turn, or nil. Adds its statements to seen.
local function turn_category(calls, green, seen)
  local best, all, keys, fresh, repeats = nil, true, {}, false, 0
  for _, call in ipairs(calls) do
    local code, cmds = extract_commands(call_code(call))
    local strs = {}
    code = code:gsub("(%[(=*)%[.-%]%2%])", function(s)
      strs[#strs + 1] = s
      return "<STR" .. #strs .. ">"
    end):gsub(";", "\n")
    for _, line in ipairs(statements(code)) do
      local key = line:gsub("<CMD(%d+)>", function(n) return cmds[tonumber(n)] end)
      key = collapse(key:gsub("<STR(%d+)>", function(n) return strs[tonumber(n)] end))
      keys[#keys + 1] = key
      if is_effect(line) then
        local c = line_category(line, cmds, green)
        if not c and seen[key] then
          c = "repeat"
          repeats = repeats + 1
        end
        if not c then all = false end
        best = better(best, c)
      elseif not seen[key] then
        fresh = true
      end
    end
  end
  for _, key in ipairs(keys) do seen[key] = true end
  -- A repeated line with new input (a new statement elsewhere in the turn) is no repeat.
  if repeats > 0 and fresh then return nil end
  if all and best then return best end
  return nil
end

local function result_text(content)
  if type(content) == "string" then return content end
  local parts = {}
  if type(content) == "table" then
    for _, part in ipairs(content) do
      if type(part) == "table" and type(part.text) == "string" then
        parts[#parts + 1] = part.text
      end
    end
  end
  return table.concat(parts, "\n")
end

local function is_green(texts, failed)
  if failed or #texts == 0 then return false end
  local text = table.concat(texts, "\n"):lower()
  return any_match(text, GREEN) and not any_match(text, RED)
end

local SQL = [[SELECT n, json_extract(data, '$.role'), json_extract(data, '$.usage.input'),
  json_extract(data, '$.usage.output'), json_extract(data, '$.usage.cacheRead'),
  json_extract(data, '$.usage.cacheWrite'), json_extract(data, '$.content'),
  json_extract(data, '$.isError') FROM agent_message ORDER BY n]]

local function new_totals()
  local t = { messages = 0, turns = 0, tool_turns = 0, context = 0, output = 0, cat = {} }
  for _, name in ipairs(CATEGORIES) do t.cat[name] = { turns = 0, context = 0, output = 0 } end
  return t
end

local function measure(file)
  local rows, err = sqlite.read(file, SQL)
  if not rows then return nil, err end
  local t, seen, sequences = new_totals(), {}, {}
  local current, results, result_error = nil, {}, false
  for _, row in ipairs(rows) do
    t.messages = t.messages + 1
    local n, role = row[1], row[2]
    if role == "assistant" then
      local context = (row[3] or 0) + (row[5] or 0) + (row[6] or 0)
      local output = row[4] or 0
      t.turns, t.context, t.output = t.turns + 1, t.context + context, t.output + output
      local ok, content = pcall(json.decode, row[7] or "[]")
      local calls = {}
      if ok and type(content) == "table" then
        for _, part in ipairs(content) do
          if type(part) == "table" and part.type == "toolCall" then calls[#calls + 1] = part end
        end
      end
      local c = nil
      if #calls > 0 then
        t.tool_turns = t.tool_turns + 1
        c = turn_category(calls, is_green(results, result_error), seen)
      end
      if c then
        local cat = t.cat[c]
        cat.turns, cat.context, cat.output = cat.turns + 1, cat.context + context,
          cat.output + output
        if not current then
          current = { turns = {}, context = 0, output = 0 }
          sequences[#sequences + 1] = current
        end
        current.turns[#current.turns + 1] = n .. " " .. c
        current.context, current.output = current.context + context, current.output + output
      else
        current = nil
      end
      results, result_error = {}, false
    elseif role == "toolResult" then
      local ok, content = pcall(json.decode, row[7] or "")
      results[#results + 1] = result_text(ok and content or row[7])
      if row[8] == 1 or row[8] == true then result_error = true end
    else
      current, results, result_error = nil, {}, false
    end
  end
  t.sequences = sequences
  return t
end

local function share(part, whole)
  if whole == 0 then return 0 end
  return 100 * part / whole
end

local function print_table(t)
  print("  category    turns    context  share   output  share")
  local all = { turns = 0, context = 0, output = 0 }
  for _, name in ipairs(CATEGORIES) do
    local c = t.cat[name]
    all.turns, all.context, all.output = all.turns + c.turns, all.context + c.context,
      all.output + c.output
    print(string.format("  %-9s %6d %10d %5.1f%% %8d %5.1f%%", name, c.turns, c.context,
      share(c.context, t.context), c.output, share(c.output, t.output)))
  end
  print(string.format("  %-9s %6d %10d %5.1f%% %8d %5.1f%%", "all", all.turns, all.context,
    share(all.context, t.context), all.output, share(all.output, t.output)))
end

local function print_session(file, t)
  print("session " .. file)
  print(string.format("  messages %d, assistant turns %d (%d with tool calls)," ..
    " context tokens %d, output tokens %d", t.messages, t.turns, t.tool_turns, t.context, t.output))
  print_table(t)
  local seqs = {}
  for i, s in ipairs(t.sequences) do seqs[i] = s end
  table.sort(seqs, function(a, b)
    if a.context ~= b.context then return a.context > b.context end
    return tonumber(a.turns[1]:match("^%d+")) < tonumber(b.turns[1]:match("^%d+"))
  end)
  print(string.format("  sequences %d; top %d by context (message number and category):", #seqs,
    math.min(#seqs, 10)))
  for i = 1, math.min(#seqs, 10) do
    local s = seqs[i]
    print(string.format("  %2d. context %d (%.1f%%), output %d, turns %d: %s", i, s.context,
      share(s.context, t.context), s.output, #s.turns, table.concat(s.turns, ", ")))
  end
end

if #arg < 1 then
  io.stderr:write(USAGE .. "\n")
  os.exit(2)
end
print("rules:")
for _, rule in ipairs(RULES) do print(string.format("  %-7s %s", rule[1], rule[2])) end
local sum = new_totals()
for i = 1, #arg do
  local t, err = measure(arg[i])
  if not t then
    io.stderr:write("net_measure: " .. tostring(err) .. "\n")
    os.exit(1)
  end
  print_session(arg[i], t)
  for _, key in ipairs({ "messages", "turns", "tool_turns", "context", "output" }) do
    sum[key] = sum[key] + t[key]
  end
  for _, name in ipairs(CATEGORIES) do
    for _, key in ipairs({ "turns", "context", "output" }) do
      sum.cat[name][key] = sum.cat[name][key] + t.cat[name][key]
    end
  end
end
if #arg > 1 then
  print(string.format("all %d files: messages %d, assistant turns %d, context tokens %d," ..
    " output tokens %d", #arg, sum.messages, sum.turns, sum.context, sum.output))
  print_table(sum)
end
