-- Synthetic native subagents for both tab scrolling directions.
WITH RECURSIVE labels(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM labels WHERE n<7)
INSERT INTO run(id,parent,name,state,created,data)
SELECT 'del_'||n,parent,'del_'||n,'running',n,
 json_object('id','del_'||n,'parent',parent,'name','del_'||n,'cwd',cwd,'agent','reviewer',
 'display_title','Task number '||n||' for the strip','task','PRIVATE SCROLL INSTRUCTIONS '||n,
 'state','running','created_ms',n,'started_ms',n,'attempts',1)
FROM labels CROSS JOIN fixture_context;
