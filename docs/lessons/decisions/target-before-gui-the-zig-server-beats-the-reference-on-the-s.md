# Target before GUI: the Zig server beats the reference on the same-task bench

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Same-task bench bbed27b8 (Opus 5.5 high): reference best row 114 s, 12 model calls, $0.48; Zig 666c4924 230 s, 24 calls, $0.98 (one run, tests pass).

## Cause

User order 2026-11-26: 'corrija o ymir zig ate ele ficar muito melhor que essa run. so assim o server sera 100%. nao precisa considerar mcp e nem sandbox por agora. primeiro temos que otimizar pra ser melhor que o ymir odin.'

## Fix

Order of work: (1) make the Zig server better than the reference row on the same-task bench (fewer model calls, less wall time, tests pass), measured with reference and Zig on the same clone the same day; (2) MCP and sandbox lanes stay deferred; (3) after that: GUI, or fine tuning (better answers with tree-sitter and structured results) when it shows a gain.
