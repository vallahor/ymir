# Claude native plugin install stays outside the ymir repo

- Created: 2026-12-01
- Updated: 2026-12-01
- Verified: not yet

## Symptom

The claude-subscription provider plugin needs manual install, trust and enable for each project.

## Cause

User 2026-12-01: the plugin must be installed and enabled after the definitive build, but it is a separate plugin, only for the user: it stays out of the ymir project and its git.

## Fix

The build and install script lives in /Users/vallahor/projects/ymir_third_party_providers (not in ymir). ymir itself gets only generic plugin features (no claude-specific code or script in the ymir repo). User 2026-12-01: plugins can be enabled globally (every project) or per project; the claude-subscription plugin is enabled globally.
