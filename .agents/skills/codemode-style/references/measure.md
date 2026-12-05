# Measure codemode adoption

Read this when you compare runs with and without the `codemode-style` skill. The numbers come
from `query{from="messages"}`: each `toolResult` row of a codemode call has `ops`, a list of
`{tool, bytes_in, bytes_out, duration_ms, outcome}`, one item per op of the script.

## Columns

| Column | Meaning | Rule | Wanted |
|---|---|---|---|
| responses | assistant messages that end in a tool call | all | down for the same task |
| codemode calls, direct calls | tool results by tool | all | direct stays 0 |
| ops per call | ops / codemode calls | CM1 | up |
| batched % | calls with 2 or more ops / codemode calls | CM1 | up |
| batched % of calls with ops | the same, without the zero-op calls | CM1 | up |
| zero-op calls | calls whose `ops` list is empty | | read the limits below |
| single-read calls | calls with one op that is a read | CM1, CM3 | down |
| read-after-read calls | read-only calls directly after a read-only call | CM1, CM4 | down |
| bash ops | `bash` ops | CM11 | down |
| short bash ops | `bash` ops under 1000 ms in a call with no edit | CM11 | down |
| scout ops, grep ops | by tool | CM2 | scout up against grep |
| edit calls | calls with an edit, write, edit_files or replace_all op | | |
| edit calls with no check or tests | no `check`, `tests` or `headless` op in the call | CM8 | down |
| edit calls with nothing after the edit | no op of another kind after the first edit | CM8 | down |
| tests before check | a `tests` op after an edit with no `check` op between | CM8 | 0 |
| error % | tool results with an error / all tool results | CM7, CM9, CM12 | down |
| out bytes p50 | median of the bytes that a call's ops returned | CM5 | not up |
| calls over 16 KB | calls whose ops returned more than 16,384 bytes | CM5, CM6 | down |
| ops dropped | ops that the server did not record | | 0 |

## Baseline: the 2 days before 2026-12-05

Run by the main session on 2026-12-05 with version 1 of the script (the first 19 columns), on
the newest 80 finished runs of 2 days. 0 runs refused.

| Model | Runs | Responses | Calls | Ops per call | Batched % | Single-read | Read-after-read | Bash ops | Short bash | Scout | Grep | Edit calls | Edit, no check or tests | Error % | Over 16 KB |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| claude-subscription/claude-opus-5-5 | 34 | 2159 | 2169 | 1.01 | 29 | 93 | 189 | 752 | 348 | 27 | 364 | 196 | 194 | 5 | 77 |
| openai-chatgpt/gpt-6.2-astra | 39 | 1930 | 1930 | 0.00 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 20 | 0 |
| claude-code/claude-fable-5-2 | 4 | 0 | 0 | | | | | | | | | | | | |
| antigravity/gemini-4-neon | 3 | 0 | 0 | | | | | | | | | | | | |

Limits of this baseline:

- Only claude-opus-5-5 has op data. The gpt-6.2-astra rows have an empty `ops` field, so only
  its responses, calls and error % mean something. The claude-code and antigravity runs have
  no rows in the messages table.
- Many claude-opus-5-5 calls have an empty `ops` list: at least 560 of the 2169 (29 % of the
  calls hold 2 or more ops, and the mean is 1.01), and the median of "out bytes" is 0. The cause
  is not known. The ratios over all calls (ops per call, batched %) are therefore too low.
  Version 2 prints the zero-op calls and "batched % of calls with ops".
- "Edit, no check or tests" does not see a build that runs through `bash` in the same call.
  Version 2 adds "edit calls with nothing after the edit".
- A worker reads only its own session tree: `query{from="messages", of=<other run>}` answers
  "is not of your session tree". The main session or the supervisor runs the script.
- The runs are different tasks. The baseline shows habits; it is not a speed measurement.

Ratios that do not depend on the zero-op calls, claude-opus-5-5: 1 scout op for 13.5 grep ops;
46 % of the bash ops are short and in a call with no edit (348 of 752); 189 read-only calls
directly after a read-only call; 77 calls over 16 KB.

One run with this guide in context (the run that wrote it, claude-fable-5-2, 53 calls, version
2): 3.04 ops per call, 64 % batched of the calls with ops, 6 single-read calls, 2
read-after-read calls, 1 scout op for 29 grep ops, 13 short bash ops of 34, error 15 %, 18 calls
over 16 KB. It is one run of a writing task, not a comparison.

## Compare after the skill is selected

1. Before: run the script with `MODEL` set and `UNTIL=<the time of the selection, in ms>`
   (`runs.created` of the first run that has the skill). Version 2 then gives all columns for
   the 2 days before the selection.
2. Select `codemode-style` for the workers of one model. Change nothing else that week: no
   prompt text, no guide hint, no tool description.
3. After 2 days with at least 30 finished runs of that model: run the script with the default
   window and the same `MODEL`.
4. Compare, per model: read-after-read calls per 100 calls, single-read calls per 100 calls,
   short bash ops per 100 calls, scout ops per grep op, "edit calls with nothing after the
   edit" per edit call, calls over 16 KB per 100 calls, error %. Use the calls with ops as the
   base (calls minus zero-op calls).
5. A habit moved when its rate changes by more than the spread between the two halves of the
   "before" window (run the script with `DAYS=1` twice, with two `UNTIL` values, to get it).
6. A habit that does not move after the skill is selected is a candidate for a text of the
   harness (the proposals of 2026-12-05), measured with a same-task bench: one task, one
   pinned model, at least 3 alternating pairs, and the calls, the cost and the wall time of
   each run.

Not measured by this script: the time and the cost of a task. Only a same-task bench gives
those.

## Script

One codemode call. It only reads.

```lua
-- Codemode adoption numbers (v2). One codemode call; it only reads. Paste the whole block.
-- Optional globals, set before the block: RUNS = {"yw_..."} (run ids of your session tree),
-- DAYS (2), UNTIL (ms, default: the newest run), RUNS_MAX (80), MODEL ("provider/model").
local DAYS, RUNS_MAX = DAYS or 2, RUNS_MAX or 80
local model_of = {}
if not RUNS then
  RUNS = {}
  local to = UNTIL
  if not to then
    to = query{from="runs", order="-created", limit=1, select={"created"}}.rows[1].created
  end
  local where = {state="done", created={gt=to - DAYS*24*3600*1000, le=to}}
  if MODEL then where.model = MODEL end
  local q = query{from="runs", where=where, order="-created", limit=RUNS_MAX, select={"id","model"}}
  for _,r in ipairs(q.rows) do RUNS[#RUNS+1]=r.id; model_of[r.id]=r.model end
else
  local q = query{from="runs", where={id={["in"]=RUNS}}, limit=200, select={"id","model"}}
  for _,r in ipairs(q.rows) do model_of[r.id]=r.model end
end
local READ = {read=1,grep=1,find=1,ls=1,scout=1,lsp=1,git=1,search=1,read_lines=1,around=1,
  outline=1,region=1,refs=1,where=1,query=1,lessons=1,read_json=1,jsonl=1,tail=1}
local EDIT = {edit=1,write=1,edit_files=1,replace_all=1}
local VERIFY = {check=1,tests=1,headless=1}
local KEYS = {"resp","cm","direct","ops","batched","zero","single_read","read_streak","bash",
  "short_bash","scout","grep","edit_calls","edit_no_verify","edit_last","tests_no_check","errors",
  "big_out","dropped"}
local function new() local t={} for _,k in ipairs(KEYS) do t[k]=0 end t.outs={} return t end
local function measure(id)
  local s, n, prev_read, checked = new(), 0, false, true
  for _=1,100 do
    local q = query{from="messages", of=id, order="n", where={n={gt=n}}, limit=200,
      select={"n","role","tool","error","stop","ops","ops_dropped"}}
    for _,r in ipairs(q.rows) do
      n = r.n
      if r.role=="assistant" and r.stop=="toolUse" then s.resp=s.resp+1 end
      if r.role=="toolResult" then
        if r.error==1 or r.error==true then s.errors=s.errors+1 end
        if r.tool~="codemode" then s.direct=s.direct+1; prev_read=false
        else
          s.cm=s.cm+1
          local ops = r.ops
          if type(ops)=="string" then local ok,v=pcall(json.decode,ops); ops=ok and v or {} end
          if type(ops)~="table" then ops={} end
          s.dropped=s.dropped+(r.ops_dropped or 0)
          local reads, edits, verifies, out, after_edit = 0, 0, 0, 0, false
          for _,op in ipairs(ops) do
            out = out + (op.bytes_out or 0)
            if READ[op.tool] then reads=reads+1 end
            if EDIT[op.tool] then edits=edits+1; checked=false
            elseif edits>0 then after_edit=true end
            if op.tool=="check" then checked=true end
            if op.tool=="tests" and not checked then s.tests_no_check=s.tests_no_check+1 end
            if VERIFY[op.tool] then verifies=verifies+1 end
            if op.tool=="scout" then s.scout=s.scout+1 end
            if op.tool=="grep" then s.grep=s.grep+1 end
            if op.tool=="bash" then s.bash=s.bash+1 end
          end
          if edits==0 then for _,op in ipairs(ops) do
            if op.tool=="bash" and (op.duration_ms or 0)<1000 then s.short_bash=s.short_bash+1 end
          end end
          s.ops=s.ops+#ops
          if #ops>=2 then s.batched=s.batched+1 end
          if #ops==0 then s.zero=s.zero+1 end
          local read_only = #ops>0 and reads==#ops
          if read_only and #ops==1 then s.single_read=s.single_read+1 end
          if read_only and prev_read then s.read_streak=s.read_streak+1 end
          prev_read = read_only
          if edits>0 then s.edit_calls=s.edit_calls+1
            if verifies==0 then s.edit_no_verify=s.edit_no_verify+1 end
            if not after_edit then s.edit_last=s.edit_last+1 end end
          if out>16384 then s.big_out=s.big_out+1 end
          s.outs[#s.outs+1]=out
        end
      end
    end
    if not q.more then break end
  end
  return s
end
local function pct(a,b) return b>0 and string.format("%.0f",100*a/b) or "-" end
local function line(name,s)
  table.sort(s.outs)
  local p50 = #s.outs>0 and s.outs[(#s.outs+1)//2] or 0
  return table.concat({name,s.resp,s.cm,s.direct,string.format("%.2f",s.cm>0 and s.ops/s.cm or 0),
    pct(s.batched,s.cm),s.single_read,s.read_streak,s.bash,s.short_bash,s.scout,s.grep,
    s.edit_calls,s.edit_no_verify,s.tests_no_check,pct(s.errors,s.cm+s.direct),p50,s.big_out,
    s.dropped,s.zero,pct(s.batched,s.cm-s.zero),s.edit_last}," | ")
end
local total, refused, models, order = new(), 0, {}, {}
local function add(to, s)
  for _,k in ipairs(KEYS) do to[k]=to[k]+s[k] end
  for _,o in ipairs(s.outs) do to.outs[#to.outs+1]=o end
end
local lines = {"run | responses | codemode calls | direct calls | ops per call | batched % | " ..
  "single-read calls | read-after-read calls | bash ops | short bash ops | scout ops | " ..
  "grep ops | " ..
  "edit calls | edit calls with no check or tests | tests before check | error % | " ..
  "out bytes p50 | calls over 16 KB | ops dropped | zero-op calls | " ..
  "batched % of calls with ops | edit calls with nothing after the edit"}
for _,id in ipairs(RUNS) do
  local ok, s = pcall(measure, id)
  if not ok then refused=refused+1
  else
    if #RUNS<=10 then lines[#lines+1]=line(id,s) end
    local m = model_of[id] or "?"
    if not models[m] then models[m]={s=new(),n=0}; order[#order+1]=m end
    models[m].n=models[m].n+1
    add(models[m].s, s); add(total, s)
  end
end
for _,m in ipairs(order) do lines[#lines+1]=line(m.." ("..models[m].n.." runs)",models[m].s) end
lines[#lines+1]=line("total ("..(#RUNS-refused).." runs, "..refused.." refused)",total)
text(table.concat(lines,"\n"))
```
