-- The codemode case generator: the cases of the parity run's registry set, from the reference's helper registry.
--
--   ymir-server script tools/codemode_cases.lua REPO REV [OUT]
--
-- REPO is the reference checkout and REV its commit. The script reads two files of REV with `git show`: the helper
-- registry (src/cm_lib/help.odin: the HELP texts that signature() gives, and HELPER_ARGS_JSON, the argument variants
-- that contract() gives) and the codemode tool description (src/agent_core/codemode.odin). It writes OUT (default
-- tools/codemode_cases.jsonl), one JSON case per line, in a fixed order:
--   sig/NAME          signature("NAME") for each HELP entry
--   contract/NAME     contract("NAME") for each HELP entry
--   call/NAME/vK      variant K with its required fields only (the normal form)
--   call/NAME/vK+F    variant K with its required fields and the optional field F
--   err/NAME/unknown  an unknown field (zz)
--   err/NAME/vK-F     variant K without the required field F
--   err/NAME/type-F   the first required field F with a value of a wrong type
-- The file starts with one line per helper: helper, help (the HELP text: the description line of the helper) and desc
-- (the first line of the codemode tool description that names the helper, or ""). Each case line has id, helper,
-- form, field (or "") and code. A field "seconds" is always 1 and in each form of a helper that has it, so that no
-- wait is longer than one second.

local REPO, REV, OUT = arg[1], arg[2], arg[3] or "tools/codemode_cases.jsonl"
if not REPO or not REV then
  io.stderr:write("usage: ymir-server script tools/codemode_cases.lua REPO REV [OUT]\n")
  os.exit(2)
end

local function show(file)
  local r = proc.run({ "git", "-C", REPO, "show", REV .. ":" .. file }, { timeout = 60 })
  assert(r.ok, "git show " .. file .. ": " .. tostring(r.stderr))
  return r.stdout
end
local help_src, desc_src = show("src/cm_lib/help.odin"), show("src/agent_core/codemode.odin")

-- The HELP entries in order: { name, text } from lines `\t{"NAME", "TEXT"},` (TEXT is an escaped string).
local function unescape(s)
  return (s:gsub("\\(.)", { n = "\n", t = "\t", ['"'] = '"', ["\\"] = "\\" }))
end
local helps = {}
local block = assert(help_src:match("\nHELP := %[%?%]Help {\n(.-)\n}\n"), "no HELP block")
for line in block:gmatch("[^\n]+") do
  local name, text = line:match('^\t{"([^"]+)", "(.*)"},$')
  if name then helps[#helps + 1] = { name = name, text = unescape(text) } end
end
assert(#helps > 0, "no HELP entry")
local args = json.decode(assert(help_src:match("\nHELPER_ARGS_JSON :: `(.-)`"), "no HELPER_ARGS_JSON"))

-- The description lines: the raw strings of the description's parts (a part can join several raw strings).
local desc_lines = {}
for _, part in ipairs({ "CODEMODE_DESC_HEAD", "CODEMODE_LSP_LINE", "CODEMODE_TS_LINE", "CODEMODE_DELEGATE",
  "CODEMODE_DESC_TAIL" }) do
  -- The definition is a sum of raw strings, quoted strings and names; only the raw strings hold lines.
  local _, head_end = desc_src:find("\n" .. part .. " :: ", 1, true)
  assert(head_end, "no " .. part)
  local at = head_end + 1
  for _ = 1, 100 do
    local c = desc_src:sub(at, at)
    if c == "`" or c == '"' then
      local close = assert(desc_src:find(c, at + 1, true), "no end of a string in " .. part)
      if c == "`" then
        for line in desc_src:sub(at + 1, close - 1):gmatch("[^\n]+") do desc_lines[#desc_lines + 1] = line end
      end
      at = close + 1
    else
      at = assert(desc_src:match("^[%w_]+()", at), "no term in " .. part)
    end
    local next_at = desc_src:match("^ %+%s*()", at)
    if not next_at then break end
    at = next_at
  end
end
-- The first line with a call of the helper, else the first line that names it as a word.
local function desc_of(name)
  for _, line in ipairs(desc_lines) do
    if line:find(name .. "{", 1, true) or line:find(name .. "(", 1, true) then return line end
  end
  local word = "%f[%w_.]" .. name:gsub("%p", "%%%0") .. "%f[^%w_]"
  for _, line in ipairs(desc_lines) do
    if line:find(word) then return line end
  end
  return ""
end

-- The value of a field: by its name, else by its type in the HELP text, else a string.
local BY_NAME = {
  path = '"src/a.go"', paths = '{"src/a.go"}', from = '"runs"', sql = '"SELECT 1"', name = '"Add"', pid = "1",
  verdict = '"approve"', status = '"pass"', seconds = "1", wait = "1", lines = "{1}", ids = '{"w0"}', id = '"w0"',
  steps = '{"one"}', step = "1", plan = "1", text = '"parity"', task = '"parity task"', title = '"parity"',
  summary = '"parity"', where = '{state="running"}', select = '{"id"}', order = '"id"', limit = "1", group = '"state"',
  of = '"session"', mail = "true", checks = '"claimed"', state = '"todo"', match = '"x"', sql_args = "{}",
}
local function type_of(help, field)
  local f = field:gsub("%p", "%%%0")
  return help:match("[{,%s]" .. f .. "%??:([%w_%[%]]+)")
end
local function value_of(help, field)
  if BY_NAME[field] then return BY_NAME[field] end
  local t = type_of(help, field) or "string"
  local elem = t:match("^(.-)%[%]$")
  local base = elem or t
  local v = (base == "integer" or base == "number") and "1" or base == "boolean" and "true" or '"x"'
  return elem and ("{" .. v .. "}") or v
end
local function wrong_value(help, field)
  local v = value_of(help, field)
  return (v:sub(1, 1) == "{" or v == "true") and '"x"' or "{}"
end

-- The code of a call: pcall, then each of its first three values on its own line.
local function call_code(name, fields)
  return "local function show(v)\n  if type(v) == \"table\" or type(v) == \"string\" then text(v) else text(tostring(v)) end\nend\n" ..
    ("local a, b, c = pcall(%s, {%s})\nshow(a)\nshow(b)\nshow(c)"):format(name, table.concat(fields, ", "))
end

local out, heads, described = {}, {}, {}
local function emit(id, helper, form, field, help, code)
  if not described[helper] then
    described[helper] = true
    heads[#heads + 1] = ('{"helper":%s,"help":%s,"desc":%s}'):format(json.encode(helper), json.encode(help),
      json.encode(desc_of(helper)))
  end
  out[#out + 1] = ('{"id":%s,"helper":%s,"form":%s,"field":%s,"code":%s}'):format(
    json.encode(id), json.encode(helper), json.encode(form), json.encode(field or ""), json.encode(code))
end
for _, h in ipairs(helps) do emit("sig/" .. h.name, h.name, "signature", "", h.text, ("text(signature(%q))"):format(h.name)) end
for _, h in ipairs(helps) do
  emit("contract/" .. h.name, h.name, "contract", "", h.text, ("text(tostring(contract(%q)))"):format(h.name))
end
-- The helpers with an argument contract and no HELP text come after the HELP entries, by name.
local calls, in_help, extra = {}, {}, {}
for _, h in ipairs(helps) do
  calls[#calls + 1] = h
  in_help[h.name] = true
end
for name in pairs(args) do
  if not in_help[name] then extra[#extra + 1] = name end
end
table.sort(extra)
for _, name in ipairs(extra) do calls[#calls + 1] = { name = name, text = "" } end
for _, h in ipairs(calls) do
  local a = args[h.name]
  if a then
    for k, v in ipairs(a.variants) do
      local required = v.required or { v.fields[1] }
      local has = {}
      for _, f in ipairs(v.fields) do has[f] = true end
      local function with(list)
        local fields = {}
        for _, f in ipairs(list) do fields[#fields + 1] = ("%s = %s"):format(f, value_of(h.text, f)) end
        if has.seconds and not list.seconds then fields[#fields + 1] = "seconds = 1" end
        return fields
      end
      local base = with(required)
      local vk = ("v%d"):format(k)
      emit(("call/%s/%s"):format(h.name, vk), h.name, "call", "", h.text, call_code(h.name, base))
      local req = {}
      for _, f in ipairs(required) do req[f] = true end
      for _, f in ipairs(v.fields) do
        if not req[f] and f ~= "seconds" then
          local list = { table.unpack(required) }
          list[#list + 1] = f
          emit(("call/%s/%s+%s"):format(h.name, vk, f), h.name, "optional", f, h.text, call_code(h.name, with(list)))
        end
      end
      for i, f in ipairs(v.required or {}) do
        local list = {}
        for j, g in ipairs(required) do if j ~= i then list[#list + 1] = g end end
        emit(("err/%s/%s-%s"):format(h.name, vk, f), h.name, "missing", f, h.text, call_code(h.name, with(list)))
      end
    end
    local first = a.variants[1].required and a.variants[1].required[1]
    local base = {}
    for _, f in ipairs(a.variants[1].required or {}) do base[#base + 1] = ("%s = %s"):format(f, value_of(h.text, f)) end
    local unknown = { table.unpack(base) }
    unknown[#unknown + 1] = "zz = 1"
    emit(("err/%s/unknown"):format(h.name), h.name, "unknown", "zz", h.text, call_code(h.name, unknown))
    if first then
      base[1] = ("%s = %s"):format(first, wrong_value(h.text, first))
      emit(("err/%s/type-%s"):format(h.name, first), h.name, "type", first, h.text, call_code(h.name, base))
    end
  end
end
-- The scout probe cases (id scout/PROBE, with their own tree) are not in the registry: the block at the end of OUT
-- stays as it is.
local kept = {}
if fs.exists(OUT) then
  for line in (fs.read(OUT) .. "\n"):gmatch("(.-)\n") do
    if line:find('"id":"scout/', 1, true) then kept[#kept + 1] = line end
  end
end
for _, line in ipairs(kept) do out[#out + 1] = line end
assert(fs.write(OUT, table.concat(heads, "\n") .. "\n" .. table.concat(out, "\n") .. "\n"))
print(("codemode_cases: %d cases from %d helpers to %s"):format(#out, #helps, OUT))
