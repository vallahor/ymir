
local function contains(s, v) return string.find(s,v,1,true) ~= nil end
local function packet(v) return json.encode(v) end
local sig=signature('scout')
for _,v in ipairs({'orient','files','symbols','body','occurrences','references','definition','from?:string','target?:','result_id:','investigation.id','no_match'}) do assert(contains(sig,v),sig) end
assert(not contains(sig,'queries?:({})[]'),sig)
local c=contract('scout')
assert(c.args.types.queries:find('id:string',1,true),tostring(c))
assert(c.returns[2].fields.queries.item.required[1]=='id',tostring(c))
assert(contains(tostring(c),'partial=true is not absence'),tostring(c))
local baseline={}
baseline[#baseline+1]=tools.ls{path='.'}
for _,p in ipairs({'README.md','AGENTS.md','Makefile','build.sh'}) do baseline[#baseline+1]=tools.read{path=p} end
baseline[#baseline+1]=tools.read{path='src/pricing/pricing.odin',symbol='price_total'}
baseline[#baseline+1]=tools.read{path='services/reporting/reporting.odin',symbol='format_report'}
baseline[#baseline+1]=tools.grep{path='src/pricing',pattern='price_total'}
local manual=packet(baseline)
assert(contains(manual,'negative input') and contains(manual,'empty report'),manual)
local orient=tools.scout({path='.'},{structured=true})
local orientation=packet(orient)
assert(contains(orientation,'BILLING_ORACLE') and contains(orientation,'Makefile'),orientation)
local nested=tools.scout({path='services/reporting'},{structured=true})
assert(contains(packet(nested),'REPORT_ORACLE'),packet(nested))
local r=tools.scout({path='.',view='full',queries={
 {id='price',op='symbols',path='src/pricing/pricing.odin',symbol='price_total'},
 {id='price_body',op='body',from='price'},
 {id='price_refs',op='occurrences',from='price'},
 {id='report',op='symbols',path='services/reporting/reporting.odin',symbol='format_report'},
 {id='report_body',op='body',from='report'}
}},{structured=true})
local full=packet(r)
for _,k in ipairs(c.returns[2].required) do assert(r[k]~=nil,k..': '..full) end
for _,query in ipairs(r.queries) do for _,k in ipairs(c.returns[2].fields.queries.item.required) do assert(query[k]~=nil,k..': '..packet(query)) end end
assert(contains(full,'negative input') and contains(full,'empty report'),full)
local price_span=r.queries[2].groups[1].ranges[1]
local report_span=r.queries[5].groups[1].ranges[1]
assert(price_span.first==3 and price_span.last==8 and contains(price_span.text,'negative input') and contains(price_span.text,'return amount * 3'),packet(r.queries[2]))
assert(report_span.first==3 and report_span.last==8 and contains(report_span.text,'empty report') and contains(report_span.text,'return "total: " + value'),packet(r.queries[5]))
local grouped=false
for _,g in ipairs(r.queries[3].groups) do
 if contains(g.path,'src/pricing/callers.odin') then
  local four,eight=false,false
  for _,v in ipairs(g.ranges) do four=four or v.first==4; eight=eight or v.first==8 end
  grouped=four and eight
 end
end
assert(grouped,'missing separate caller ranges: '..full)
assert(r.retention.status=='available',full)
local chosen
for _,target in ipairs(r.retention.targets) do if target.name=='price_total' and contains(target.path,'src/pricing/pricing.odin') then chosen=target.id end end
assert(chosen,full)
local expanded=tools.scout({path='.',expand={result_id=r.retention.result_id,targets={chosen},op='body'},view='full'},{structured=true})
local expanded_text=packet(expanded)
assert(contains(expanded_text,'negative input'),expanded_text)
assert(not contains(expanded_text,'format_report') and not contains(expanded_text,'empty report'),expanded_text)
local compact=tools.scout({path='.',view='compact',queries={
 {id='price',op='symbols',path='src/pricing/pricing.odin',symbol='price_total'},
 {id='price_body',op='body',from='price'},
 {id='report',op='symbols',path='services/reporting/reporting.odin',symbol='format_report'}
}},{structured=true})
assert(not contains(packet(compact),'negative input'),packet(compact))
local compact_target
for _,target in ipairs(compact.retention.targets) do if target.name=='price_total' then compact_target=target.id; assert(contains(target.body,'omitted'),packet(compact)) end end
local compact_expanded=tools.scout({path='.',expand={result_id=compact.retention.result_id,targets={compact_target},op='body'},view='full'},{structured=true})
assert(contains(packet(compact_expanded),'negative input') and not contains(packet(compact_expanded),'format_report'),packet(compact_expanded))
local duplicate=tools.scout({path='.',queries={{id='duplicate',op='symbols',symbol='price_total'},{id='body',op='body',from='duplicate'}}},{structured=true})
assert(duplicate.queries[2].status=='ambiguous',packet(duplicate))
text({manual_calls=#baseline,manual_bytes=#manual,orientation_bytes=#orientation,composed_bytes=#full,expanded_bytes=#expanded_text,coverage=r.queries[3].coverage})
local registry=tools.scout({path='.',queries={
 {id='price',op='symbols',path='src/pricing/pricing.odin',symbol='price_total',target={path='src/pricing/pricing.odin',name='price_total',first=3},offset=0,limit=1},
 {id='body',op='body',from='price',offset=0,limit=1}
},run={'body'},view='full'},{structured=true})
assert(registry.investigation.status=='available',packet(registry))
local investigation=registry.investigation.id
local updated=tools.scout({path='.',investigation_id=investigation,queries={
 {id='report',op='symbols',path='services/reporting/reporting.odin',symbol='format_report'},
 {id='report_body',op='body',from='report'}
},run={'report_body'},view='full'},{structured=true})
assert(updated.investigation.id==investigation,packet(updated))
assert(#updated.queries==1 and updated.queries[1].id=='report_body' and not contains(packet(updated),'negative input'),packet(updated))
for i=1,16 do
 local replay=tools.scout({path='.',investigation_id=investigation,run={'body'},view='full'},{structured=true})
 assert(replay.investigation.id==investigation and #replay.queries==1 and contains(packet(replay),'negative input'),packet(replay))
end
local listed=tools.scout({path='.',investigation_id=investigation,run=json.array{}},{structured=true})
assert(#listed.investigation.queries==4 and listed.investigation.queries[1].target.first==3,packet(listed))
assert(not contains(packet(listed),'negative input') and not contains(packet(listed),'empty report'),packet(listed))
local uses=tools.scout({path='.',investigation_id=investigation,queries={{id='uses',op='occurrences',from='body',limit=1}},run={'uses'},view='full'},{structured=true})
assert(#uses.queries==1 and uses.queries[1].id=='uses' and not contains(packet(uses),'negative input'),packet(uses))
tools.edit{path='src/pricing/pricing.odin',oldText='negative input',newText='negative amount'}
local fresh=tools.scout({path='.',investigation_id=investigation,run={'body'},view='full'},{structured=true})
assert(contains(packet(fresh),'negative amount') and not contains(packet(fresh),'negative input'),packet(fresh))
text({manual=baseline,orientation=orient,nested=nested,composed=r,expanded=expanded,compact=compact,compact_expanded=compact_expanded,registry=registry,updated=updated,listed=listed,uses=uses,fresh=fresh})
text('scout-query-normal-acceptance')
