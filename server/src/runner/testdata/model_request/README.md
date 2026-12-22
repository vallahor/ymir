# First model requests

The request files hold the prompt and the tools of the current host: when one of them changes on
purpose, record the bodies that the `bench request` tests receive again, in the form below. The
text below tells how the first recording was made.

The reference at `a0301b53d` sent these Responses request bodies to a loopback provider.
The host used a clean environment, a private home and state, and a Git project with a
tracked Lua file. There was one instruction file in the project and one in its parent
(the private home). The prompt was `Reply with Done.`.

The capture replaced the private folder path with `@FIXTURE@` and wrapped the raw JSON
at no more than 96 bytes per line. Remove those line breaks before use. JSON escaping, field
order, and white space within each request remain as received. The test uses the date and the
actual private folder path. It compares only the instructions and raw tools array;
model identity, input history and cache identity are outside the comparison.

The `chat_` files contain complete Chat Completions requests. The fake provider recorded
both tool modes from the same private tree. The launch directory is `h/repo/src`.
The tree has a user rule, a parent rule, a preferred project rule, a shadowed rule,
a duplicate rule, one Lua file, and one installed skill. The test asserts all request
bytes, including JSON field order and placement of the skill catalog and tooling block.
`chat_context` adds one trusted plugin with a `before_request` context hook. Its text
comes after the whole system prompt, including the tooling block.
`chat_plugin` instead adds one trusted plugin tool. The tool uses its short name and
comes after the built-in tools. `chat_mcp` lists one tool from a fixture server over
stdio and pins the tool-data warning in the description.

`chat_guide` holds the scripts, check settings and exact guide suffixes from
paired loopback captures. It does not pin the preceding codemode result.

`chat_subagent` pins the first request of a subagent started with `query_skip`.
The checkout root and subagent ID are the only replacements. The test checks
out the fixture commit, discovers its instructions and skill, and sends the
subagent brief and the checkout notice to the loopback receiver.
