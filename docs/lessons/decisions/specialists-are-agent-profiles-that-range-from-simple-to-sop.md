# Specialists are agent profiles that range from simple to sophisticated

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Specialty (general, implementation, review, exploration) is only a GUI tag; an agent gets no prompt, skills or context from it.

## Cause

Roles and specialties were labels, not profiles that steer the model.

## Fix

User 2026-12-06 approved: a specialist is a profile (name, role, prompt addendum, skills, context sources, model/effort, policy narrowing, default strategy), simple or sophisticated as the context needs. agent{action=start, specialist=NAME}; the start contract lists them. Baked defaults + project.db + plugins; no .ymir folder. Slices after the rename (RENAME-DESIGN section 6).
