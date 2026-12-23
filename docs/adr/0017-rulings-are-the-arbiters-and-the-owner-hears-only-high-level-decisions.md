---
status: accepted
---

# Rulings are the Arbiter's, and the owner hears only high-level decisions

ADR 0011 made the Principal advisory: every Triage proposal waited for Cory's
`Approved`, and the Bounded-authority door of 2026-09-29 was the one way a
ticket could be routed without him. By 2026-10-08 the ledger held 236 Endzone
proposals (194 approved unchanged, 14 with edits, none rejected) and 43 Nidus
proposals (37 unchanged, 2 with edits, none rejected); the median wait for an
Approval was 0.5 hours on Endzone and 3.1 hours on Nidus, with 25 proposals
open. The Bounded-authority door had never been called once in seven days
behind its flag: the five newest proposals all carried prose under
`Open for Cory` and four said `Repro: none`, so nothing qualified. The owner
was approving nearly everything unchanged and still had to be there for each
one. The 2026-10-08 grill (two rounds, every recommendation approved) moves
the decision into the fleet.

## Decision

1. **A second seat decides.** The **Arbiter** (`ar-<tenant>`, one standing
   session per tenant, both tenants) reads each Triage proposal, re-reads
   every cited premise at the stamped sha through the haiku researcher, may
   run the one named test file, and posts one `## Verdict` comment. The
   Principal keeps proposing; the Arbiter decides; neither applies a label.
2. **An Endorsement is a Ruling the moment it is posted.** The verdict opens
   `Endorsed`, `Endorsed with: <edits or answer>` or `Returned`. There is no
   shadow window, no Veto window and no page per Endorsement. An exact
   `Endorsed` on a self-contained proposal is finalized by script within a
   tick, as an exact `Approved` is; `Endorsed with:` is finalized by the
   Principal, as `Approved with:` is. The ledger records `endorsed`,
   `endorsed-with-edits` and `returned` beside the owner's kinds, so machine
   and owner decisions stay countable.
3. **The Arbiter decides what is high-level.** The proposal's `Open for Cory:`
   field becomes `Open:`. The Arbiter answers the question itself inside
   `Endorsed with:` when the fleet can (naming an owner, confirming an option,
   a merge order, a scope cut) and escalates to the owner only when the answer
   needs product intent, money, a user-facing promise, or a rule change to the
   fleet or a tenant's `CLAUDE.md`. When in doubt it escalates. Every
   escalation is recorded with its reason and listed in the daily summary.
4. **What reaches the owner, and nothing else:** an escalation under
   decision 3; `wontfix`, `duplicate`, closing an issue and `spec` parents
   (his hands in every mode, ADR 0011); a ticket Returned twice; and an
   Arbiter suspension. Everything else, every Endorsement included, is in the
   daily summary only.
5. **A Return is one round.** `Returned` with numbered reasons makes the
   Principal supersede its proposal and post one new proposal answering each
   reason. A second `Returned` on the same body parks the ticket for the owner
   with both verdicts linked. The Arbiter never applies a label on a Return.
6. **The owner's words stay his.** `Approved`, `Re-propose` and `Veto` keep
   their shapes, their author lock and their guard-hook refusal to every fleet
   role, and still work: the ledger's first-writer claim decides when an
   Approval and an Endorsement both land. `Endorsed`, `Returned`,
   `Escalated:` and a `## Verdict` heading are refused by the guard hook to
   every role but `arbiter`, which is what makes a Verdict the Arbiter's; the
   Arbiter itself posts only through the door.
7. **The Arbiter suspends itself.** An escaped defect traced to an endorsed
   ticket, or a send-back or escalation on one marked `criteria-defect`,
   writes `state/flags/arbiter-suspended-<tenant>` and pages the owner once.
   While the flag stands the Arbiter posts no verdict and proposals wait for
   an Approval as before. Only Cory deletes the flag. There is no daily cap:
   `maxIcs` already bounds how much endorsed work can be in flight.
8. **Bounded authority is retired.** The door, its flag and its Veto window
   stay in the tree as history; the Principal's role no longer names them and
   the Arbiter decides the class they covered.
9. **Model seats.** The Arbiter is the fleet's one Fable seat
   (`claude-fable-5-1`, pinned in the launch door). The Principal moves to
   `claude-opus-5-5`, the project lead's tier. Both at effort high, both
   outside the IC cap, both rotated and ceilinged as the Principal is today.

## Why

A verdict with its own word, rather than the Arbiter writing `Approved`, was
chosen so that the ledger can always say which decisions were the owner's and
which the fleet's, and so that `Veto` and `Approved` keep meaning what ADR 0011
made them mean. Letting the Arbiter decide what is high-level, rather than the
Principal's `Open for Cory` line, was chosen because the Principal writes prose
there on nearly every ticket; under the old rule the owner would have heard
about everything, which is the state this ADR replaces. One Return round rather
than unbounded re-proposal was chosen because two top-tier sessions disagreeing
is exactly the case a human should see. Shadowing first, the pattern ADR 0011
used, was offered and declined: the owner ruled approved decisions final and
asked to hear only high-level decisions.

## Consequences

- `agents/arbiter.md` (model `fable`, effort high, user-scope memory);
  `agents/principal.md` moves to `claude-opus-5-5` and loses the Bounded
  door; `_common.ps1` defaults `arbiter` to `fable` and `principal` to
  `opus-5.5`; `launch.ps1` admits `arbiter` to the standing-role list with the
  `ar-<tenant>` name rule; `config/cycle.json` gains the Arbiter's first-turn
  ceiling, rotation entry and `ar-` cap exemption; the session-start,
  research-gate, stop and guard hooks gain an `arbiter` branch.
- `bin/triage.js` recognises the Verdict shapes, records the new kinds, gives
  the Arbiter a frontier (proposals carrying `triage-proposed` with no
  verdict) and the Principal a `returned` item, finalizes an exact `Endorsed`,
  and refuses a second `Returned` into an owner page. The watchdog wakes
  `ar-<tenant>` as it wakes `pe-<tenant>`. The daily summary gains an Arbiter
  section: endorsed, endorsed with edits, returned, escalated with reasons,
  suspended.
- `hooks/principal-guard.ps1` refuses `Endorsed` and `Returned` to every role
  but `arbiter`, and bounds the Arbiter's writes as it bounds the Principal's.
- Each tenant repository's `triage-labels.md` and `issue-tracker.md` describe
  the Verdict and the `Open:` field.
- ADR 0011 is amended, not superseded: its decisions 1, 3 and 4 and the
  2026-09-29 amendment are history; decision 2 stands with "an Endorsement or
  an Approval" in place of "an Approval"; decisions 5 and 6 and the two
  2026-09-12 amendments stand.
- Delivery is by hand per ADR 0008: fleet PR A (this ADR, glossary, role
  files, launch door, config, hook role lists), PR B (`triage.js`, watchdog,
  daily summary, Principal frontier), PR C (guard hook, suspension scan), and
  one docs PR per tenant.

## Amendment 2026-10-09 - an exact Endorsed on an escalation ruling is the script's (fleet #305)

Endzone #2139, an escalation ruling (the Principal's proposal answering
`pl-endzone`'s `decision-needed` wake), was Endorsed exactly at 15:06Z and
ruled only at 15:36Z, by the Principal's hand. Decision 2 says an exact
`Endorsed` is finalized by script within a tick; the finalize gate's clause 7
(#207) refused every escalation ruling, and the Principal's frontier treated
the refusal as a script that had died, returning the item only after the
30-minute claim expiry. Clause 7 guarded the one step the script cannot take
on the owner's `Approved`: waking the lead. On an Endorsement the Arbiter sends
that wake itself after its Verdict (`agents/arbiter.md`), so nothing is left to
judgment.

Decided:

- An exact `Endorsed` on an escalation ruling recorded against its wake
  (`--record-id`, the flag the Arbiter's frontier shows as `escalation: true`;
  a stale-premise restatement also shows it, fleet #362,
  and sends the lead's line on) is finalized by script. For the `endorsed`
  branch alone, clause 7 does not refuse such a proposal, and clause 9 accepts
  the ready label and the escalation label on it (the ticket is mid-work by
  design); every other clause stands. An escalation ruling the wake checks
  flag without a record id still fails closed to the Principal, who wakes the
  lead. The owner's exact `Approved` on an escalation ruling is unchanged.
- An exact Endorsement the script declines (a gate clause fails, or the owner
  spoke after the Verdict) is the Principal's at once: the frontier serves the
  `endorsement` item naming the clause, unless the ticket is on hold, which
  waits on Cory. A Verdict not yet posted, a cap, and a Ruling already posted
  wait their tick or the 30-minute return as before. A Ruling newer than the
  Verdict that the script did not write is the Principal's: the script leaves
  it.
- A hold on a ticket after its Endorsement (`held`, `haiku-rehearsal`, a
  frontier exclusion) is Cory's; the Principal does not finalize over it. A
  lead's lift-only exclusion older than an open proposal, or any lead's
  exclusion older than a stale-premise restatement, is a launch hold only: the
  Principal and the Arbiter still see the proposal (fleet #362, #366). The
  record id must name the issue it is recorded on; one naming another issue
  answers nothing and fails closed.

## Amendment 2026-10-20 - the Arbiter on Opus at xhigh, role efforts, six ICs (owner ruling)

Cory ruled, 2026-10-20, from a Nidus owner session: more ICs, cheaper efforts
where judgment is light, and the most effort where a ruling is final.

Decided:

- Decision 9 is superseded. The Arbiter runs `claude-opus-5-5` at effort
  xhigh; the fleet has no Fable seat. `_common.ps1` defaults `arbiter` to
  `opus-5.5`; the `fable` pin stays so an explicit `-Model fable` still
  resolves.
- Role efforts, set in each role file and passed by the launch door with
  `--effort`: researcher low, IC medium (haiku or sonnet alike), project lead
  medium, Principal high, Arbiter xhigh. The qa-reviewer worker stays Opus at
  high.
- Six ICs. Each tenant's `maxIcs` is 6 and the static roster cap is 8, so the
  two project leads and six ICs fit fleet-wide; the Principal and Arbiter stay
  outside the cap. ADR 0006's ceiling of three concurrent assignments per
  tenant becomes the tenant's `maxIcs`: every assignment past the second still
  carries the independence proof over the whole set, and `reserveAssignment`
  refuses one at the ceiling `MAX_ICS_REACHED`. `config/cycle.json`
  `scorecard.icCap` (the fallback when the roster is unreadable) is 6.

## Amendment 2026-10-26 - the project lead on Sonnet 5.5, ICs on DeepSeek V4.1 Flash, both at high (owner ruling)

Cory ruled, 2026-10-26: the project lead moves to Sonnet 5.5 at effort high,
and the IC's default model becomes DeepSeek V4.1 Flash at effort high, with
sonnet and haiku kept as fallbacks.

Decided:

- The project lead runs `claude-sonnet-5-5` at effort high. `_common.ps1`
  defaults `project-lead` to the new `sonnet-5.5` token; `opus-5.5` stays the
  Principal's and the Arbiter's. A running lead moves at its next relaunch
  through the door with no `-Model` (every rotation is one); a live-roster row
  that still names `opus-5.5` keeps Opus on a sentinel relaunch until then.
- Role efforts: IC high on every tier, project lead high. Researcher low,
  Principal high, Arbiter xhigh and the qa-reviewer worker at high stand.
- ICs gain the `deepseek` tier, the lead's default pick: DeepSeek V4.1 Flash
  through DeepSeek's Anthropic-format API, under the allowlist profile only
  (ADR 0016 Amendment 4), and closed until its rehearsal passes. The lead falls
  back to haiku or sonnet, by the role file's existing ticket types, only when
  the launch refuses the deepseek tier. Amendment 14's "never opus" stands.
  (ADR 0016 Amendment 6, 2026-10-27, moved deepseek to the auto profile.)
- Every worker a deepseek IC starts shares its API: DeepSeek serves the
  qa-reviewer's `claude-opus-5-5` pin on its Pro model and the researcher on
  Flash. The owner accepted this; the lead's formal review stays the one
  Claude read of every PR.
- Anthropic does not support Claude Code on non-Claude models. The fleet
  carries that risk; the rehearsal gate is the check, and sonnet is the way
  back.

## Amendment 2026-10-30 - ICs run Haiku 5.5 only, at effort xhigh or max (fleet #350, owner ruling)

Cory ruled, 2026-10-30, in an owner session: the IC runs `claude-haiku-5-5`
and nothing else. This supersedes the IC part of the 2026-10-26 amendment. Its
project-lead part stands.

Decided:

- ICs run on Haiku 5.5 only. The DeepSeek and Sonnet IC tiers are retired, in
  code, config, tests, the canary and docs. Opus never.
- The lead picks effort, not a model. `assignment.js assign --effort xhigh|max`:
  `xhigh` is the default and the code fallback, and `max` is for a ticket the
  lead judges too hard for xhigh. `--model` other than `haiku` is refused. No other effort is given
  to an IC.
- A ticket a max IC cannot finish goes up the existing escalation path
  (`fleet-escalation`, the lead, then Cory). It never goes to a bigger model.
- ICs run under the auto profile (ADR 0016 Amendment 10). The allowlist profile
  stays as the rollback. The fallback to haiku or sonnet in the 2026-10-26
  amendment goes with the tiers.
- The project lead stays on `claude-sonnet-5-5` at effort high. Workers keep
  their own definitions: `qa-reviewer` on Opus 5.5 at high, `researcher` on
  Haiku 5.5.

## Amendment 2026-11-01 - the qa-reviewer on Sonnet 5.5 at high (fleet #363, owner ruling)

The `qa-reviewer` worker moves from Opus 5.5 to Sonnet 5.5, still at effort
high. This replaces the worker lines in the amendments of 2026-10-20 and
2026-10-30. An IC still spawns it only when a configured risk trigger fires,
and the lead's formal review is unchanged.

`bin/second-read.js` keeps its explicit `model: "opus"`: the weekly reviewer
audit is a separate ruling (2026-09-24) and passes its own override.

## Amendment 2026-11-02 - six ICs on statelite, roster cap 9 (fleet #370, owner ruling)

Cory ruled, 2026-11-02: the IC limit goes from three to six. statelite was the
one tenant still at 3 (fleet #354), so its `maxIcs` becomes 6.

The owner session ruled the consequence. The 2026-10-20 arithmetic counted two
project leads, and statelite brought a third (fleet #351), which left the cap of
8 with room for five ICs. The static roster cap becomes 9: three project leads
and six ICs. The Principal and Arbiter stay outside the cap. `scorecard.icCap`
stays 6, and `icCapOf` now derives the same number from the roster. The
fallbacks of 3 for a tenant with no `maxIcs` are unchanged, since every tenant
sets it.

## Amendment 2026-11-06 - the Principal on Sonnet 5.5, the risk reviewer at xhigh (fleet #382, owner ruling)

Cory ruled, 2026-11-06: the Principal moves from Opus 5.5 to Sonnet 5.5 at high
(ADR 0011, amendment of the same date), and the qa-reviewer, the risk reviewer,
moves from high to xhigh on Sonnet 5.5. Every other role keeps its model and
effort: ICs Haiku 5.5 at xhigh or max, project leads Sonnet 5.5 at high, the
Arbiter Opus 5.5 at xhigh, the Researcher Haiku 5.5 at low.

The audit priced the week to 2026-11-06 at about 60% of a weekly Usage limit,
88% of it control plane; the Principal was a quarter of the total. Implemented
by fleet #385.

## Amendment 2026-11-10 - the IC cap and roster cap removed (owner ruling)

Cory ruled, 2026-11-10: no cap on concurrent ICs. Each tenant's `maxIcs`, the
static roster `cap`, and `scorecard.icCap` are set to 999, which no fleet reaches,
so the existing checks (`MAX_ICS_REACHED`, launch's cap refusal, the Stop hook's
`capFree`/`icFree`) never fire. Independence proof past the second assignment
still applies. The fallbacks of 3 for a tenant with no `maxIcs` are unchanged.
Supersedes the six-IC and cap-9 rulings above; usage is now bounded only by the
weekly limit.

## Amendment 2026-12-23 - triage is one pass and the Principal is retired (fleet #442, #471, owner ruling)

Cory ruled on 2026-11-12 (fleet #442): if under 30% of the Arbiter's Verdicts in
the week 2026-11-16 to 2026-11-22 were Plain endorsements, triage becomes one
pass, the Arbiter triaging on Opus and the Principal retired. The count was 0 of
22 (21 endorsed with edits, 1 escalated), and 22 of 170 in the month after. The
second seat was rewriting nearly every proposal, so the first pass bought little.
On 2026-12-23 he ruled to build it.

- The Arbiter is the tenant's one triage seat. It reads the tickets and the
  leads' escalations, writes the Triage proposal, and decides it at once through
  the verdict door. Decision 1 ("A second seat decides") is superseded: one seat
  proposes and decides. Decision 2 stands: an Endorsement is a Ruling the moment
  it is posted.
- The Principal role is retired. No roster row launches it, and
  `agents/principal.md` is a retirement note.
- The ledger kinds, the proposal's shape, the verdict door, the finalize script
  and the owner's `Approved`, `Approved with:` and `Re-propose` are unchanged.
  A proposal and its Verdict stay two comments, so each of those works as it did.
- The Arbiter writes three kinds: `endorsed` for a self-contained proposal the
  script finishes, `endorsed-with-edits` for one it finishes by hand in the same
  turn, and `escalated` for the owner. Decision 5 (a Return is one round) no
  longer applies: `returned` stays a valid kind for the history, and nothing
  writes it.
- A suspended Arbiter still proposes. Its proposals wait for the owner's
  `Approved`.
- The guard hook gives the Arbiter the write boundary the Principal had. A
  Verdict by hand is refused in every role, the Arbiter included.
- Tiers: the Arbiter stays on Opus at xhigh (which Opus is the next amendment's). The Principal tier of the
  2026-11-06 amendment and its return-or-edit revert trigger are void, and the
  scorecard row that carried the trigger is removed.

Left for later (fleet #472): the inert `principal` branches in the launch door,
the rotation policy and the tests, and the tenants' docs that name the Principal.

## Amendment 2026-12-23 - the Arbiter on Opus 5.6, the project lead and the reviewers on Sonnet 5.6 (owner ruling)

Cory ruled on 2026-12-23: the fleet's defaults move one release up. The Arbiter
runs `claude-opus-5-6` at effort xhigh. The project lead, the code-reviewer and
the qa-reviewer run `claude-sonnet-5-6` at their role-file efforts, and the
Principal's default follows. ICs and the researcher stay on Haiku 5.5: a Haiku
change needs the allowlist rehearsal of ADR 0016. Both ids were probed through
CLI 2.1.312 before the pins moved.

The launch door gains the tokens `opus-5.6` and `sonnet-5.6`. `opus-5.5` and
`sonnet-5.5` remain valid explicit overrides, pinned to their own ids. The pins
stay exact ids: a new release reaches the fleet by a ruling and a pin change,
never by an alias. A running session picks the new model up at its next launch
or rotation.

## Amendment 2026-12-23 - one index for the Opus and Sonnet defaults, and a canary that proposes the next (owner ruling, fleet #477)

Cory ruled on 2026-12-23: the fleet learns of a newer Opus or Sonnet and proposes
it itself.

- `config/models.json` is the single source of the two defaults. The launch door
  reads it, `node bin/models.js sync` writes it into the `model:` line of each role
  file of that family, and a test fails when the two disagree. Haiku is not in it:
  its pin stays with the allowlist rehearsal of ADR 0016.
- The model canary (`bin/model-canary.ps1`, daily) reads the public models page.
  For a newer Opus or Sonnet id it runs a probe through the fleet's CLI at each
  effort that family's roles use. A pass opens a pull request that changes the
  index and those `model:` lines and nothing else. A fail files an issue. It
  proposes an id once: a closed pull request is the owner declining.
- The canary never merges. A bump is still a pull request the owner merges, so the
  rule of the amendment above stands: exact ids, and each change on the record. A
  later bump needs no amendment; its pull request is the record.
- The probe proves that the id answers on this account, under its own name, at
  those efforts. It judges neither cost nor quality, and the pull request says so.
