# First model requests

The reference at `a0301b53d` sent these Responses request bodies to a loopback provider.
The host used a clean environment, a private home and state, and a Git project with a
tracked Lua file. There was one instruction file in the project and one in its parent
(the private home). The prompt was `Reply with Done.`.

The capture replaced the private folder path with `@FIXTURE@` and wrapped the raw JSON
at no more than 96 bytes per line. Remove those line breaks before use. JSON escaping, field order, and white
space within each request remain as received. The test uses the captured date and the
actual private folder path. It compares only the instructions and raw tools array;
model identity, input history and cache identity are outside the comparison.
