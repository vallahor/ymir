# GUI keeps Catppuccin Mocha; shape, fonts, icons and spacing follow the reference exactly

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

The Zig GUI looked nothing like the reference GUI.

## Cause

No icon fonts (tofu boxes), embedded Source Sans instead of the system font, crude timeline/composer/diff, no visual comparison with the reference.

## Fix

User 2026-11-22: theme stays Catppuccin Mocha (option A). Everything else matches the reference: lucide.ttf + files.ttf icons, system font via CoreText (and platform equivalents), spacing, radii, layout. Each GUI slice is accepted against a reference capture of the same scene. GUI workers run on openai-chatgpt/gpt-6.2-astra high for speed.
