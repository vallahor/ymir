-- A recording fake of the Anthropic Messages wire for tools/payload_parity.lua.
--
--   ymir-server script tools/payload_anthropic_fake.lua PORT ANSWERS OUT
--
-- ANSWERS is a JSON file {answers = [...], text = DEFAULT, main = TURN}: answer N goes to request N, each an object with the
-- optional parts thinking (with signature), text and tool (with args, a JSON value or text). A request after the
-- last answer gets DEFAULT as text. Every answer is one SSE stream with Content-Length and Connection: close.
-- OUT gets one JSON line per request in the order the requests came (not the order their connections closed):
-- {n, answer, want, head = {request line, header lines}, body}. The fake writes OUT.ready when it listens and stops
-- when OUT.stop exists.
--
-- The script evaluator cannot listen, so each connection is one `/usr/bin/nc -l` listener with its answer on stdin.
-- nc writes its stdin to the connection when it accepts it, before the request comes, so the answer of a connection
-- is fixed when its listener starts. The listeners share the port (nc sets SO_REUSEPORT); the listener that bound
-- last takes the next connection, and nc closes its listening socket when it accepts. So every answer listens from
-- the start, the last one first, on top of one default listener, and each spawn waits until the listener before it
-- has bound: requests in sequence get the answers in order, one listener at a time. After the last answer two
-- default listeners stay ready (a worker and its parent can call at the same time). A script holds 8 handles at
-- most: 7 answers at most.
-- With `lazy = true` in ANSWERS (a replay of one session, one request at a time) only answer 1
-- listens at the start, and answer N + 1 starts to listen when answer N takes its connection; there
-- is no bound on the count of answers. A lazy listener also holds its answer until the request has
-- come: nc runs behind a shell that sends the answer only when the listener's gate file exists,
-- and the fake writes the gate GATE_WAIT after the blank line that ends the request head. An answer
-- sent before the body ends makes curl stop the upload of a body over 64 KiB, and the record holds
-- only its first part.
--
-- `want` is the answer that the request's own content asks for: a request of the main session (its first message
-- holds TURN, the text of the first turn) with K assistant messages wants answer K + 1, any other request (a worker,
-- or a request after the last answer) wants 0, the default. The driver voids a run where `answer` and `want` differ.

local PORT, ANSWERS, OUT = arg[1], arg[2], arg[3]
if not OUT then
  io.stderr:write('usage: payload_anthropic_fake.lua PORT ANSWERS OUT\n')
  os.exit(2)
end
local spec = json.decode(assert(fs.read(ANSWERS), 'no ' .. ANSWERS))
local answers = spec.answers or {}
local LAZY = spec.lazy
if #answers > 7 and not LAZY then
  io.stderr:write('payload_anthropic_fake: 7 answers at most\n')
  os.exit(2)
end
local DEFAULT = type(spec.text) == 'table' and spec.text or {text = spec.text or 'TURN-DONE'}
local MAIN = spec.main
-- The time a new nc listener takes to bind, with a margin: listeners bind in this order.
local BIND_WAIT = 0.2
-- The time from the end of a request head to its answer in lazy mode: the body follows the head
-- at once.
local GATE_WAIT = 0.3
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
    .. (a.stop or (a.tool and 'tool_use' or 'end_turn'))
    .. '","stop_sequence":null},"usage":{"output_tokens":5}}')
  out[#out + 1] = event('message_stop', '{"type":"message_stop"}')
  return table.concat(out)
end

local function reply(n, a)
  local body = stream(n, a)
  return 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ' .. #body
    .. '\r\nConnection: close\r\n\r\n' .. body
end

-- live: the listeners, oldest first: {h, n (answer index, 0 the default), lines, got, seq}.
-- The listener that bound last takes the next connection, and the loop reads the newest listener first, so the
-- order in which the loop sees the first line of each request is the order of the connections.
local live, records, count, listeners = {}, {}, 0, 0

local function listen(n)
  local text = reply(n, n > 0 and answers[n] or DEFAULT)
  if LAZY then
    listeners = listeners + 1
    local gate, file = OUT .. '.go' .. listeners, OUT .. '.answer' .. listeners
    assert(fs.write(file, text))
    local h = assert(proc.spawn({'/bin/sh', '-c',
      '(while [ ! -e "$1" ]; do sleep 0.02; done; cat "$2") | exec /usr/bin/nc -l 127.0.0.1 "$3"',
      'sh', gate, file, PORT}))
    live[#live + 1] = {h = h, n = n, lines = {}, got = false, gate = gate}
    return
  end
  local h = assert(proc.spawn({'/usr/bin/nc', '-l', '127.0.0.1', PORT}, {stdin = text}))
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
  if LAZY and e.n > 0 and e.n < #answers then listen(e.n + 1) end
  if e.n == 0 or e.n == #answers then defaults() end
end

-- The answer that a request body asks for (see `want` above); -1 when the body is not a Messages request.
local function want_of(body)
  local ok, b = pcall(json.decode, body)
  if not ok or type(b) ~= 'table' or type(b.messages) ~= 'table' or type(b.messages[1]) ~= 'table' then return -1 end
  if MAIN and not json.encode(b.messages[1].content):find(MAIN, 1, true) then return 0 end
  local k = 0
  for _, m in ipairs(b.messages) do
    if type(m) == 'table' and m.role == 'assistant' then k = k + 1 end
  end
  return k < #answers and k + 1 or 0
end

local function record(e)
  local head, body, in_body = {}, {}, false
  for _, l in ipairs(e.lines) do
    if in_body then body[#body + 1] = l elseif l == '' then in_body = true else head[#head + 1] = l end
  end
  body = table.concat(body, '\n')
  records[e.seq] = json.encode({n = e.seq, answer = e.n, want = want_of(body), head = head, body = body})
  local lines = {}
  for n = 1, count do
    if records[n] then lines[#lines + 1] = records[n] end
  end
  fs.write(OUT, table.concat(lines, '\n') .. '\n')
end

if #answers > 0 then
  listen(0)
  for n = LAZY and 1 or #answers, 1, -1 do
    time.sleep(BIND_WAIT)
    listen(n)
  end
else
  defaults()
end
time.sleep(BIND_WAIT)
fs.write(OUT .. '.ready', '')
local stop = OUT .. '.stop'
while not fs.exists(stop) do
  for i = #live, 1, -1 do
    local e = live[i]
    local line, err = e.h:read_line(i == #live and 50 or 1)
    if line then
      if not e.got then
        e.got = true
        count = count + 1
        e.seq = count
        advance(e)
      end
      e.lines[#e.lines + 1] = line
      for _ = 1, 100000 do
        local more = e.h:read_line(1)
        if not more then break end
        e.lines[#e.lines + 1] = more
      end
      if e.gate and not e.go_at then
        for _, l in ipairs(e.lines) do
          if l == '' then e.go_at = time.now() + GATE_WAIT end
        end
      end
    elseif err == 'closed' then
      if e.got then record(e) end
      pcall(function() e.h:wait(1000) end)
      table.remove(live, i)
    end
    if e.go_at and not e.gone and time.now() >= e.go_at then
      e.gone = true
      fs.write(e.gate, '')
    end
  end
end
for _, e in ipairs(live) do
  if e.got then record(e) end
  pcall(function() e.h:kill() end)
end
