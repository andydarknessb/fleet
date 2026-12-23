---
status: accepted
---

# Control-plane sessions have bounded lifetimes

A standing Claude session re-reads its whole accumulated context on every tool
call. Measured on the 2026-08-25..09-01 project lead: about 530,000 cache-read
tokens per assistant message across 9,667 messages - 5.12 billion cache-read
tokens on one incarnation, and all project-lead jobs together are about 81% of
the fleet's cache-read volume. The transcript had become the coordination
state, and the fleet paid rent on all of it, every turn.

Control-plane sessions therefore rotate: the project lead retires at the first
of five merges, 24 hours, or 250,000 cumulative job tokens; the Dispatcher
rotates daily until its standing session retires entirely (amendments
2026-09-01). Rotation happens only at a turn boundary with no active mutation,
through `launch.ps1`, and the replacement reconstructs its position from
canonical state - roster, Work records, issues, skip file - never from its
predecessor's transcript. A respawn is not a rotation: it re-pins the old
flags and keeps the old transcript.

We accept a cold-start cost per rotation (roughly 50K tokens of first-turn
cache creation at today's context weight, falling as ticket 06's scoped
context lands) in exchange for capping the growth term. The 2026-09-01
relaunch already proved the model: a project lead cold-started from external
state alone and ran the day correctly.

The alternative - a context diet inside one immortal session - was rejected:
discipline erodes, and the 2026-08-30 baseline shows it (226 forced
continuation turns, 350 check polls). ICs had bounded lifetimes by design;
this ADR extends the property to the control plane.

## Status note - WS5 (2026-10-09)

The standing Dispatcher session retired through `bin/cutover-dispatcher.ps1` behind `state/flags/dispatcher-off` (spec #194, ticket #82). Its duties moved to pages and the 08:00 daily summary; Cory now talks to the fleet by attaching to a tenant's project lead. The rollback window closed after one release (fleet #303 deleted the roster entry, role file and rollback script); rollback is a git revert.

## Status note - #311 (2026-10-09)

The project lead's 24-hour limit is off (`config/cycle.json` `rotation.project-lead.maxAgeHours: null`). Every watchdog wake already rotates the lead, so the age limit only relaunched idle leads: 6 of the 22 lead sessions that did nothing in 2026-10-02..09, a third of their tokens. Five merges and 125K job tokens still bound a lead's transcript; the Principal, the Arbiter and the Dispatcher keep 24 hours.

## Amendment 2026-11-06 - a Dormant tenant's control plane is not relaunched (fleet #382, owner ruling)

Cory ruled, 2026-11-06: a Dormant tenant (CONTEXT.md) spends nothing on its
control plane while it waits. While a tenant is dormant, Rotation retires a
project lead, Principal or Arbiter that reaches its boundary without launching
a replacement, and no respawn relaunches them. When work appears, the Watchdog
Wakes all three through the one door within one tick; a delay of up to fifteen
minutes on the first new piece of work is accepted.

The owner session ruled two more conditions that keep a tenant awake, so that
no work strands: a Unit of work in flight, because an IC can stall before it
opens a pull request and only a running project lead hears that stall; and an
undelivered wake for its project lead, because a Resolution is new work for the
lead. Any fact the evaluation cannot read counts as awake, and nothing is
evaluated while a Pause stands.

The audit behind it: in the week to 2026-11-06, endzone and nidus spent about a
tenth of the fleet's control-plane usage on 3 Units of work, and their
Principals and Arbiters rotated on age 43 times in two weeks whether or not
there was work. Implemented by fleet #386.

## Amendment 2026-11-10 - a ready ticket behind a skip-file hold keeps a tenant awake (fleet #406)

On 2026-11-07 endzone went dormant with two ready tickets held by skip-file
entries marked "REMOVE WHEN: #2683 merges". #2683 had merged, nothing releases
a skip-file entry, and dormancy is not an Escalation, so the tickets sat for
five and a half hours until a Cory session lifted the holds by hand.

One more condition keeps a tenant awake: a ready Unit of work held only by a
skip-file entry with no active Frontier exclusion beside it. The planner's
frontier answer warns about every such entry, and the Watchdog wakes the
project lead naming the hold, at most once per hold per 24 hours. An exclusion
can release itself (an expiry, a ledger event, or the issue it waits on
closing); a skip-file entry cannot, so the lead is told. Implemented by fleet
#406.

## Amendment 2026-12-23 - only a Work record's pull request keeps a tenant awake (fleet #468)

The open-pull-request condition counted every open pull request on a `fleet/`
branch. The owner's own PR on such a branch, with no Work record, kept statelite
awake from 2026-11-19 to 2026-12-23. The condition now counts a pull request
only when the tenant has a Work record for it: the record's `github.prNumber`,
or the record's issue in the branch name. A record in flight is already counted
by its own condition, so this one adds the pull requests of records on hold. A
pull request whose record was abandoned no longer keeps the tenant awake; the
lead closes it when it abandons the record. Implemented by fleet #468.
