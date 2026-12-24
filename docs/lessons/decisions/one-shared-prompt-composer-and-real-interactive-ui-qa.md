# One shared prompt composer and real interactive UI QA

- Created: 2026-12-24
- Updated: 2026-12-24
- Verified: 2026-12-24

## Symptom

1. On the Home Hub screen, typing a prompt and pressing `Shift+Enter` submitted the half-written
   message and switched to the chat screen with trailing text cut off; multiline paste flattened
   newlines into spaces; large prompts stayed trapped on one fixed-height line.
2. An earlier UI/UX audit compared screens against an older client by reading code, missing both
   the Home Hub prompt defects and several live accessibility, tooltip, and keyboard-focus bugs.

## Cause

1. The Home Hub implemented a second prompt box with a single-line `titan.TextField` and a separate
   `draft_bytes` buffer (`ui/app/pages/start/start_view.zig`) instead of reusing the shared
   `Composer` (`ui/app/pages/chat/composer/composer.zig`). Single-line `TextField` treats
   `Shift+Enter` as submit and collapses pasted newlines.
2. Auditing by code diff against a prior UI leaves every new screen in a blind spot and never
   exercises real hover tooltips, accessible names, `Tab` focus walks, or keyboard/IME input.

## Fix

User decisions (2026-12-24):

1. **One shared prompt composer primitive everywhere:** Every surface where the user writes a
   prompt (main chat, side chat/`btw`, Home Hub, and any future prompt surface) MUST render the
   same shared `Composer` component decoupled from whether a session is open. Never build a
   parallel `TextField` + draft buffer for a second prompt location.
2. **Audit every live screen interactively (hover everything, click everything):** UI/UX and QA
   audits MUST drive the real `ymir-gui --headless` runner across every live screen and overlay
   (Home Hub, Chat, Side chat, Sidebar, Subagent/Workflow, Right Dock tabs, Settings tabs, Usage,
   Command Palette, Quick Switcher, Ask/Confirm dialogs) and verify:
   - Hover tooltips on every icon-only button and truncation-only tooltips on text rows;
   - Non-empty accessible names (`dump-roles`) on every interactive control;
   - Complete `Tab`/`Shift+Tab` focus walks (`expect-tab-walk`) and `Esc` focus return;
   - Full input matrix (`Enter`, `Shift+Enter`, `Alt+Enter`, multiline paste, large-prompt grow
     and scroll, IME composition/commit) on every prompt surface.
3. **Permanent UI testing specification:** Enforce these contracts in `docs/titan/testing.md`
   and extend `ui/app/qa_fuzz_test.zig` (`zig build gui_qa`) so regressions fail automatically.
