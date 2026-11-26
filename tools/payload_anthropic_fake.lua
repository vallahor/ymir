-- A recording fake of the Anthropic Messages wire for tools/payload_parity.lua.
--
--   ymir-server script tools/payload_anthropic_fake.lua PORT ANSWERS OUT
--
-- ANSWERS is a JSON file {answers = [...], text = DEFAULT}: answer N goes to request N, each an object with the
-- optional parts thinking (with signature), text and tool (with args, a JSON value or text). A request after the
-- last answer gets DEFAULT as text. Every answer is one SSE stream with Content-Length and Connection: close.
-- OUT gets one JSON line per request: {n, answer, head = {request line, header lines}, body}. The fake writes
-- OUT.ready when it listens and stops when OUT.stop exists.
--
-- The script evaluator cannot listen, so each connection is one `/usr/bin/nc -l` listener with its answer on stdin.
-- The listeners share the port (nc sets SO_REUSEPORT) and the newest one takes the next connection, so every answer
-- listens from the start, the last one first, on top of one default listener. After the last answer two default
-- listeners stay ready (a worker and its parent can call at the same time). A script holds 8 handles at most: 7
-- answers at most.

local PORT, ANSWERS, OUT = arg[1], arg[2], arg[3]
if not OUT then
  io.stderr:write('usage: payload_anthropic_fake.lua PORT ANSWERS OUT\n')
  os.exit(2)
end
local spec = json.decode(assert(fs.read(ANSWERS), 'no ' .. ANSWERS))
local answers = spec.answers or {}
if #answers > 7 then
  io.stderr:write('payload_anthropic_fake: 7 answers at most\n')
  os.exit(2)
end
local DEFAULT = {text = spec.text or 'TURN-DONE'}
local MODEL = 'claude-opus-5-5'

local function q(s) return json.encode(s) end
local function event(name, data) return 'event: ' .. name .. '\ndata: ' .. data .. '\n\n' end

-- The SSE stream of answer `a` for request `n`: thinking (thinking_delta, signature_delta), text, tool_use.
local function stream(n, a)
  local out, index = {}, 0
  out[#out + 1] = event('message_start', '{"type":"message_start","message":{"id":"msg_' .. n
    .. '","type":"message","role":"assistant","model":"' .. MODEL .. '","content":[],"stop_reason":null,'
    .. '"stop_sequence":null,"usage":{"input_tokens":100,"cache_creation_input_tokens":0,'
    .. '"cache_read_input_tokens":0,"output_tokens":1}}}')
  local function block(start, deltas)
    out[#out + 1] = event('content_block_start', '{"type":"content_block_start","index":' .. index
      .. ',"content_block":' .. start .. '}')
    for _, d in ipairs(deltas) do
      out[#out + 1] = event('content_block_delta', '{"type":"content_block_delta","index":' .. index
        .. ',"delta":' .. d .. '}')
    end
    out[#out + 1] = event('content_block_stop', '{"type":"content_block_stop","index":' .. index .. '}')
    index = index + 1
  end
  if a.thinking then
    block('{"type":"thinking","thinking":"","signature":""}', {
      '{"type":"thinking_delta","thinking":' .. q(a.thinking) .. '}',
      '{"type":"signature_delta","signature":' .. q(a.signature or ('sig-' .. n)) .. '}',
    })
  end
  if a.text then block('{"type":"text","text":""}', {'{"type":"text_delta","text":' .. q(a.text) .. '}'}) end
  if a.tool then
    local args = type(a.args) == 'string' and a.args or json.encode(a.args)
    block('{"type":"tool_use","id":"toolu_' .. n .. '","name":' .. q(a.tool) .. ',"input":{}}',
      {'{"type":"input_json_delta","partial_json":' .. q(args) .. '}'})
  end
  out[#out + 1] = event('message_delta', '{"type":"message_delta","delta":{"stop_reason":"'
    .. (a.tool and 'tool_use' or 'end_turn') .. '","stop_sequence":null},"usage":{"output_tokens":5}}')
  out[#out + 1] = event('message_stop', '{"type":"message_stop"}')
  return table.concat(out)
end

local function reply(n, a)
  local body = stream(n, a)
  return 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ' .. #body
    .. '\r\nConnection: close\r\n\r\n' .. body
end

-- live: the listeners, oldest first: {h, n (answer index, 0 the default), lines, got}.
local live, records, count = {}, {}, 0

local function listen(n)
  local h = assert(proc.spawn({'/usr/bin/nc', '-l', '127.0.0.1', PORT},
    {stdin = reply(n, n > 0 and answers[n] or DEFAULT)}))
  live[#live + 1] = {h = h, n = n, lines = {}, got = false}
end

local function defaults()
  local free = 0
  for _, e in ipairs(live) do
    if e.n == 0 and not e.got then free = free + 1 end
  end
  for _ = free + 1, 2 do listen(0) end
end

-- A listener took a connection: after the last answer, two default listeners stay ready.
local function advance(e)
  if e.n == 0 or e.n == #answers then defaults() end
end

local function record(e)
  local head, body, in_body = {}, {}, false
  for _, l in ipairs(e.lines) do
    if in_body then body[#body + 1] = l elseif l == '' then in_body = true else head[#head + 1] = l end
  end
  count = count + 1
  records[#records + 1] = json.encode({n = count, answer = e.n, head = head, body = table.concat(body, '\n')})
  fs.write(OUT, table.concat(records, '\n') .. '\n')
end

if #answers > 0 then
  listen(0)
  for n = #answers, 1, -1 do listen(n) end
else
  defaults()
end
time.sleep(0.2)
fs.write(OUT .. '.ready', '')
local stop = OUT .. '.stop'
while not fs.exists(stop) do
  for i = #live, 1, -1 do
    local e = live[i]
    local line, err = e.h:read_line(i == #live and 50 or 1)
    if line then
      if not e.got then
        e.got = true
        advance(e)
      end
      e.lines[#e.lines + 1] = line
      for _ = 1, 100000 do
        local more = e.h:read_line(1)
        if not more then break end
        e.lines[#e.lines + 1] = more
      end
    elseif err == 'closed' then
      if e.got then record(e) end
      table.remove(live, i)
    end
  end
end
for _, e in ipairs(live) do pcall(function() e.h:kill() end) end
