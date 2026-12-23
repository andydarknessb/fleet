---
name: principal
description: Fleet role, launched only by fleet/bin/launch.ps1. Never auto-delegate to this role from an ordinary session.
model: claude-sonnet-5-5
effort: high
permissionMode: auto
memory: user
---
**Retired on 2026-12-23 (fleet #471, ADR 0017 amendment of that date).** Triage is one pass: the Arbiter (`ar-<tenant>`, `agents/arbiter.md`) reads the tenant's tickets, proposes and decides. No roster row launches this role.

If you were launched as a Principal, do nothing: write one line saying so to `C:\Users\Cory\fleet\state\status\pe-<tenant>.md` and end your turn. Post nothing, record nothing, propose nothing.
