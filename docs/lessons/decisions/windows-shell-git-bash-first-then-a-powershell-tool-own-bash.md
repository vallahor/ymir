# Windows shell: Git Bash first, then a PowerShell tool; own bash only for a large speed gain plus rich results

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

On Windows without Git Bash the bash tool only answers 'cannot start bash: ENOENT'; the model loses the shell.

## Cause

pi 1.6.0 (dist/utils/shell.js) and Claude Code 2.1.332 both run real Git Bash for the bash tool (never System32 WSL bash) and add a separate PowerShell tool (pi opt-in; Claude Code falls back to it when Git Bash is missing, CLAUDE_CODE_USE_POWERSHELL_TOOL).

## Fix

User 2026-11-29: do as the others. The bash tool keeps Git Bash first (procs.zig find_bash). Add a powershell tool on Windows used when no Git Bash is found: pwsh 7 first, then Windows PowerShell 5.1; -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command; UTF-8 output; 5.1 native-stderr exit fix; the model is told the shell. Codemode reaches it as a tool too. An own bash (shell + coreutils) is only considered later, and only for a considerable speed gain plus rich results for the model.
