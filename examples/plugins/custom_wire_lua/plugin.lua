-- No I/O or wire-byte buffering: the host owns HTTP and frames complete lines.
local json = ymir.json

local function descriptor(config)
  return {
    kind = "provider", id = "custom-wire", wire = "custom", provider_api = 1,
    framing = "ndjson", base = config.base or "http://127.0.0.1:8787/infer",
    models = config.models or json.array({{id = "custom-chat", name = "Custom Chat", window = 64000}})
  }
end

local function request(input, config)
  assert(input.version == 1, "custom-wire: unsupported request version")
  local dialog = json.array()
  for _, message in ipairs(input.messages) do
    assert(message.role == "user" or message.role == "assistant" or message.role == "toolResult",
      "custom-wire: unsupported message role")
    for _, block in ipairs(message.content) do
      assert(block.type == "text" or block.type == "thinking" or block.type == "toolCall",
        "custom-wire: supports text, thinking and tool calls only; unsupported content block")
    end
    dialog[#dialog + 1] = {
      speaker = message.role, segments = message.content,
      call_id = message.toolCallId, ["function"] = message.toolName,
      failed = message.isError or false
    }
  end
  return {
    url = config.base or input.base,
    headers = json.array({
      {name = "Content-Type", value = "application/json"},
      {name = "Accept", value = "application/x-ndjson"}
    }),
    body = json.encode({
      model_key = input.model, instruction = input.system, dialog = dialog,
      functions = input.tools, live = true, output_limit = input.max_tokens
    })
  }
end

local max_exact_json_integer = 9007199254740991
local function nonnegative_integer(value)
  return type(value) == "number" and value >= 0 and value <= max_exact_json_integer and value % 1 == 0
end

local function stream(input, config)
  assert(input.version == 1, "custom-wire: unsupported stream version")
  local state = input.state
  if state == json.null then state = {next_tool = 0, stopped = false} end
  assert(type(state) == "table" and nonnegative_integer(state.next_tool) and
    type(state.stopped) == "boolean", "custom-wire: invalid request-owned stream state")
  local events = json.array()
  for _, frame in ipairs(input.frames) do
    assert(not state.stopped, "custom-wire: record after terminal event")
    local record = json.decode(frame)
    assert(type(record) == "table" and record ~= json.null,
      "custom-wire: NDJSON record must be an object")
    local kind = record.kind
    if kind == "text" or kind == "thinking" or kind == "signature" or kind == "error" then
      assert(type(record.value) == "string", "custom-wire: " .. kind .. " value must be a string")
      events[#events + 1] = {type = kind, delta = record.value}
      if kind == "error" then state.stopped = true end
    elseif kind == "usage" then
      assert(nonnegative_integer(record.input) and nonnegative_integer(record.output),
        "custom-wire: usage input and output must be nonnegative integers")
      events[#events + 1] = {type = "usage", usage = {input = record.input, output = record.output}}
    elseif kind == "tool" then
      assert(type(record.id) == "string" and record.id ~= "" and
        type(record.name) == "string" and record.name ~= "",
        "custom-wire: tool id and name must be strings")
      local arguments = json.encode(record.arguments)
      assert(type(record.arguments) == "table" and arguments:sub(1, 1) == "{",
        "custom-wire: tool arguments must be an object")
      local index = state.next_tool
      events[#events + 1] = {type = "tool_start", index = index, id = record.id, name = record.name}
      events[#events + 1] = {type = "tool_args", index = index, delta = arguments}
      state.next_tool = index + 1
    elseif kind == "done" then
      events[#events + 1] = {type = "stop", delta = state.next_tool > 0 and "toolUse" or "stop"}
      state.stopped = true
    else
      error("custom-wire: unknown NDJSON record kind " .. (kind or "nil"))
    end
  end
  assert(not input.final or state.stopped, "custom-wire: stream ended without a terminal record")
  return {state = state, events = events}
end

return ymir.provider(descriptor, request, stream)
