# Subscription providers are native provider plugins in ~/.ymir/plugins

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

How the Claude native subscription and ChatGPT Subscription (direct API) reach the Zig ymir.

## Cause

User 2026-11-22: they are provider plugins, as 08-plugins.md designs.

## Fix

Zig source in /Users/vallahor/projects/ymir_third_party_providers, built as native plugins (runtime native, C ABI, manifest) and installed in ~/.ymir/plugins/. The user enables them; each registers a provider descriptor (08 5.1) with its models, so the model picker lists them under the provider heading. Not linked into the ymir build.
