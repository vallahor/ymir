# Plugin manager UI: install from a folder or file, enable each plugin

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

How users add and turn on native and Lua plugins.

## Cause

User 2026-11-22: share loadable plugins without compiling; one UI.

## Fix

Folders: ~/.ymir/plugins/native/ and ~/.ymir/plugins/lua/scripts/. A Plugins screen: the user picks a folder or file, Install copies it into the right folder and finds the entry (native: manifest entry or the exported init symbol; Lua: manifest or scripts). Installed is disabled; each plugin has its own enable switch (consent stays in plugins.db).
