-- Public tab identities are distinct from private execution instructions.
WITH labels(id, title, position) AS (VALUES
  ('ui_alpha', 'Alpha task that runs long', 1),
  ('ui_bravo', 'Bravo task that runs long', 2),
  ('ui_charlie', 'Charlie task that runs long', 3),
  ('ui_delta', 'Delta task that runs long', 4)
)
INSERT INTO run(id,parent,name,state,created,data)
SELECT id, parent, id, 'running', position,
  json_object('id',id,'parent',parent,'name',id,'cwd',cwd,'agent','reviewer',
    'display_title',title,'task','PRIVATE TAB INSTRUCTIONS ' || id,
    'state','running','created_ms',position,'started_ms',position,'attempts',1)
FROM labels CROSS JOIN fixture_context;
