local function show(ok, v)
  if not ok then return 'error: '..tostring(v) end
  if type(v) == 'table' then
    local m, im = getmetatable(v), v.items and getmetatable(v.items)
    local head = type(m) == 'string' and m or (m and tostring(v) or 'plain')
    return head..' | '..tostring(im)..' | '..json.encode(v)
  end
  return type(v)..' '..tostring(v)
end
local cases = {
  function() local r = pick({items={{path='a',line=1,text='x',col=3},{path='b',text='y'}}, total=9}, {'text','col'}); return r end,
  function() local r = pick({{path='a',line=2,n=1.5,t={1,2},o={k='v'}}}, {'n','t','o'}, 1); return r end,
  function() local r = pick({ok=true, passed=3, leaks={}}, {'ok','passed'}); return r end,
  function() local r = pick({items={}, truncated=true}, {'path','line'}); return r end,
  function() local r = pick({items={{a=1},{a=2},{a=3}}}, 'a', 2); return r end,
  function() local r = pick({items={{path='p',line=3,a=json.null,b=false}}, more=false, partial=true, path='r'}, {'a','b'}); return r end,
  function() local r = pick({items={{line=4, a=2^53}}, total=false}, {'a'}); return r end,
  function() local r = pick({items={{path='q', a='s'}}, more=1}, {'a', 'path'}); return r end,
  function() local r = pick({}, {'path'}); return r end,
  function() local r = pick('x', {'a'}); return r end,
  function() local r = pick({items={}}, {}); return r end,
  function() local r = pick({items={}}, 5); return r end,
  function() local r = pick({items={}}, {'a'}, 0); return r end,
  function() local r = pick({items={}}, {'a'}, 1.5); return r end,
  function() local r = pick({items={{a=1}}}, {'zz', 'yy'}); return r end,
  function() local r = pick({items={5}}, {'a'}); return r end,
  function() local r = json.encode(nil); return r end,
  function() local r = json.encode({b=1,a={1,2,json.null},c=json.array{},d=json.object{}}); return r end,
  function() local r = json.encode(function() end); return r end,
  function() local r = json.encode('s'); return r end,
  function() local r = json.decode('{"a":[1,2.5,null],"b":true}'); return r end,
  function() local r = json.decode('[1,2\n[ymir: output cut here; this text is incomplete: 4 of 9 bytes]\nmore'); return r end,
  function() local r = json.decode('{"a":"x\u{2026} (5000 bytes; substr(col, 4001, N) reads on)'); return r end,
  function() local r = json.decode('[1]\n[exit 0 · 3 ms]\n'); return r end,
  function() local r = json.decode('[1,\n[exit 0 · 3 ms]\n'); return r end,
  function() local r = json.decode('     1\t{"a":1}'); return r end,
  function() local r = json.decode('nope'); return r end,
  function() local r = json.decode(nil); return r end,
  function() local r = json.decode(5); return r end,
  function() local r = json.decode({}); return r end,
}
local out = {}
for i, f in ipairs(cases) do out[#out+1] = i..' '..show(pcall(f)) end
return table.concat(out, '\n')
