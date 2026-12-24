# Prototype new UI designs in interactive HTML before implementing

- Created: 2026-12-24
- Updated: 2026-12-24
- Verified: 2026-12-24

## Symptom

Implementing a new UI idea or screen redesign directly in native code makes visual, layout,
animation, and interaction problems expensive to discover and slow to iterate on.

## Cause

Jumping straight from prose or static ASCII mockups to compiled UI code forces slow
compile-capture-review cycles before the interaction model and visual hierarchy are validated.

## Fix

User decision (2026-12-24):

- Whenever designing a new UI idea or screen redesign, build a standalone **interactive HTML +
  CSS + JavaScript prototype** first (under an untracked local folder such as
  `.ymir/local/prototypes/<name>.html`), simulating real states, controls, hover tooltips,
  transitions, keyboard flows, and edge cases.
- Present the interactive prototype to the user for review and iteration, and start native Zig
  implementation only after the user approves the design.
- Keep prototypes untracked under `.ymir/local/prototypes/` so no scratch HTML/JS files enter git.
