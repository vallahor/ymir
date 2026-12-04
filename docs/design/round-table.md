# Measure provider responses

Paste this block into **one codemode call**. Replace `RUN` with the run IDs. Use only the
message projection that the host permits. On a host that predates the five telemetry fields,
set `legacy = true`. Do not use that switch to retry a scope refusal. A refused query or an
incomplete page sequence stops the report. Use completed runs for before/after comparisons.

```lua
local runs = {"RUN"} -- replace with distinct completed runs in your subtree
local legacy = false -- true only on hosts without the five projection fields
local fields = {"n","at","role","stop","tool","error","input","output","cache_read"}
if not legacy then
  for _,k in ipairs({"ops","ops_dropped","request_start_ms","request_end_ms","first_token_ms"}) do
    fields[#fields+1] = k
  end
end
local read, edit, build = "read / explore", "edit / commit", "build / test"
local poll, mail, report = "poll / wait", "coordination mail", "report / answer"
local after, mixed = "after tool error / refusal", "unresolved / mixed"
local classes = {read,edit,build,poll,mail,report,after,mixed,"total"}
local category = {read=read,grep=read,ls=read,find=read,scout=read,lsp=read,
  write=edit,edit=edit,tests=build,check=build,wait=poll,msg=mail,done=report}
local sums = {}
for _,c in ipairs(classes) do
  sums[c] = {rounds=0,input=0,output=0,cache_read=0,ms=0,timed=0,gap=0}
end
local function count(c,r,gap)
  local s = sums[c]
  s.rounds = s.rounds+1
  for _,k in ipairs({"input","output","cache_read"}) do
    if s[k] and type(r[k])=='number' then s[k]=s[k]+r[k] else s[k]=nil end
  end
  if s.gap and gap then s.gap=s.gap+gap else s.gap=nil end
  local a,b = r.request_start_ms,r.request_end_ms
  if type(a)=='number' and type(b)=='number' and a>0 and b>=a then
    s.ms=s.ms+b-a; s.timed=s.timed+1
  end
end
local seen = {}
for _,id in ipairs(runs) do
  assert(not seen[id], 'duplicate run'); seen[id]=true
  local n,prev,pending,label,gap,post_error = 0
  local function signal(c)
    if label and label~=c then label=mixed else label=c end
  end
  local function finish()
    if not pending then return end
    local c = label or mixed
    if not label and pending.stop=='stop' then c=report
    elseif post_error then c=after end
    count(c,pending,gap); count('total',pending,gap); pending=nil
  end
  for page=1,100 do
    local q=query{from='messages',of=id,order='n',where={n={gt=n}},limit=100,select=fields}
    for _,r in ipairs(q.rows) do
      assert(r.n>n,'unordered projection'); n=r.n
      if r.role=='toolResult' and pending then
        if type(r.ops)=='string' then
          local ok,ops=pcall(json.decode,r.ops); r.ops=ok and ops or nil
        end
        if r.tool~='codemode' then signal(category[r.tool] or mixed)
        elseif (r.ops_dropped or 0)~=0 or type(r.ops)~='table' or #r.ops==0 then signal(mixed)
        else for _,op in ipairs(r.ops) do signal(category[op.tool] or mixed) end end
      else
        finish()
        if r.role=='assistant' then
          pending=r; label=nil; gap=nil
          post_error=prev and prev.role=='toolResult' and (prev.error==1 or prev.error==true)
          if prev and prev.at and r.at and r.at>=prev.at then gap=r.at-prev.at end
        end
      end
      prev=r
    end
    if not q.more then break end
    assert(page<100 and #q.rows>0,'incomplete projection')
  end
  finish()
end
local total=sums.total
local lines={'class | rounds | share % | input | output | cache read | model min | timed | time % | gap min'}
local function minutes(ms) return ms and string.format('%.2f',ms/60000) or '-' end
for _,c in ipairs(classes) do
  local s=sums[c]
  if s.rounds>0 or c=='total' then
    lines[#lines+1]=table.concat({c,s.rounds,
      total.rounds>0 and string.format('%.1f',100*s.rounds/total.rounds) or '-',
      s.input or '-',s.output or '-',s.cache_read or '-',minutes(s.timed>0 and s.ms),s.timed,
      s.timed>0 and total.ms>0 and string.format('%.1f',100*s.ms/total.ms) or '-',minutes(s.gap)},' | ')
  end
end
return table.concat(lines,'\n')
```

Each assistant row contributes its usage **once**. Attach subsequent consecutive tool results
to that row, even across page boundaries. A tool-free stop is a report. Next, a response
immediately after a tool error is “after error,” not proof of a retry. Otherwise, use the
class shared by all recorded operations. Different classes, dropped or unknown operations,
bare codemode calls and ambiguous commands (`bash`, for example) stay unresolved. The name
identifies an attempted activity, not its success. Do not infer design, disk work or merges
from prose, bytes, elapsed time or the worker's name. Classes with no responses are omitted.

Model minutes sum request end minus request start, including time before first token. Neither
tool durations nor gaps are added to that interval. **Timed** counts valid intervals; time
share uses only those measured milliseconds. A dash means unavailable, not zero. Gaps run
from the immediately preceding message timestamp to the assistant timestamp, never across runs.
A missing token field or gap makes that subtotal unavailable. Cache reads are separate from input.

The assistant fields measure the final native HTTP attempt. End time uses monotonic elapsed
time from the start; `first_token_ms` is the first decoded output delta when available.
Session table `provider_request` also includes retries, failed attempts, folds and keepwarm
pings, even if no assistant row follows. For an authorized run use:

```
db{name=RUN, sql="SELECT kind,count(*),sum(request_end_ms-request_start_ms) FROM provider_request GROUP BY kind"}
```

Do not add those intervals to the assistant total: that would count final attempts twice.
Older databases can lack this table. External processes that own their provider connection
do not expose native HTTP attempt times.

## Three-run sample on the legacy host

The parent queried its three direct children in ascending `n` order. These are prefixes of
active runs, not a speed comparison: `yw_5460156032580693` through 40, `yw_621ea09ff0c21929`
through 40 and `yw_bf304cc24a1af98d` through 50. All 53 responses used tools. No nested ops
or request clocks were projected. Eight responses immediately followed a tool error.

| Class | Rounds | Share % | Input | Output | Cache read | Model min | Timed | Time % | Gap min |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| After tool error / refusal | 8 | 15.1 | 58947 | 1054 | 284928 | — | 0 | — | 0.83 |
| Unresolved / mixed | 45 | 84.9 | 397207 | 10120 | 1517696 | — | 0 | — | 6.77 |
| Total | 53 | 100.0 | 456154 | 11174 | 1802624 | — | 0 | — | 7.60 |
