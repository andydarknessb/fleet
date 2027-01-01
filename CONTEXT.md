# Fleet

The standing crew of Claude Code processes that runs Cory's projects between
prompts: a small hierarchy of long-lived sessions that hand work down, report
up, and restart one another. The fleet spans projects; each project is a tenant
with its own repository and issue tracker, never the other way round.

## Language

### Running things

**Session**:
One running Claude Code process, interactive or background, with a name. The
thing that can be listed, messaged, attached to, and respawned. A session
outlives any single task it is given.
_Avoid_: agent, instance, process

**Worker**:
A subagent spawned inside a session for a bounded job. It has no name on the
fleet roster, is not listed or respawned, and is resumable only by the session
that spawned it. A worker's work is attributed to its parent session.
_Avoid_: agent, subagent, helper

**Role**:
A definition file that gives a session or worker its model, tool set, and
standing instructions. Roles are templates; sessions are the things running
them. Several sessions may run one role.
_Avoid_: agent, persona, profile

### Job titles

**Lead**:
A session with no tenant of its own. There were two, the Dispatcher and the
Sentinel, and both are retired (the Sentinel at the 08b cutover, 2026-09-04;
the Dispatcher at the WS5 cutover, 2026-10-09). The Watchdog task supervises
and pages; Cory talks to the fleet by attaching to a tenant's project lead.
_Avoid_: orchestrator, manager, supervisor (the supervisor is the daemon
until the 08b cutover, then the Watchdog task; a lead is never one)

**Dispatcher**:
The retired lead that was Cory's interface to the fleet until the WS5 cutover
(2026-10-09, spec #194): it relayed escalations upward and wrote the 07:57
digest. Pages (ADR 0012) carry escalations now and the 08:00 daily summary
carries the digest. Its roster entry, role file and rollback script were
deleted after one release (fleet #303); rollback is a git revert.
_Avoid_: lead A, main agent, coordinator

**Sentinel**:
The retired lead that kept the fleet alive and within its cap as a rostered
session until the 08b cutover (2026-09-04); the Watchdog task now does that
work. Its roster entry, role file and rollback script were deleted by ticket
89 after one release.
_Avoid_: watchdog (the task), monitor, health checker

**Project lead**:
A session that owns exactly one project: it turns the project's issues into
work for ICs, reviews what comes back, and reports to a lead. One role covers
both the "tech lead" and "PM" emphases; the difference is prompt, not
machinery.
_Avoid_: PM, tech lead, agent

**IC**:
A session that does one unit of work for one project and reports to that
project's project lead. It never talks to a lead or to Cory directly.
_Avoid_: agent, worker (a worker is a subagent; an IC is a session)

**Principal**:
Retired on 2026-12-23 (fleet #471, ADR 0017 as amended that day): the
Arbiter does its work, and no `pe-<tenant>` session is rostered. The role's
plumbing (the launch door, the rotation policy, their tests) stays inert until
a follow-up removes it. Before that date its Triage proposals became Rulings on
the Arbiter's Endorsement or on the tenant owner's Approval, whichever landed
first, and it wrote no product code, merged nothing, and closed nothing.
_Avoid_: architect, staff engineer, triage bot, PE (in prose; `pe-<tenant>`
is only the session name)

**Arbiter**:
The session that triages a tenant's tickets and its leads' escalations: it
writes the Triage proposal, re-checks the premises it cites, and decides it at
once with a Verdict. One per tenant, standing, and the fleet's one triage seat,
on the top model tier (ADR 0017). It decides what is a High-level decision and
what is not. The Verdict door applies no label. It writes no product code,
merges nothing, and closes nothing.
_Avoid_: judge, reviewer (a review is of a pull request), approver, AR (in
prose; `ar-<tenant>` is only the session name)

### Keeping it alive

**Roster**:
The fleet's list of sessions that are supposed to exist: name, role, tenant,
and who each reports to. The Sentinel compares the roster against what is
actually running; anything on the roster and not running is a fault.
_Avoid_: fleet config, session list, org chart

**Heartbeat**:
A timestamp a session records every time it finishes a turn. A stale heartbeat
on a session that claims to be working is the signal for "alive but stuck".
A session with nothing to do takes no turns, so a stale heartbeat alone is not
a fault: the fleet is dead only when every static heartbeat is stale and work
is waiting. Stale with nothing waiting is idle, recorded and never paged.
_Avoid_: ping, keepalive, health check

**Turn boundary**:
The point between two turns of a session, where it can be woken, rotated or
respawned without losing work. The daemon's `idle` is one. So is `busy` when
everything in flight is a background task the session started (a shell loop,
a Monitor) and the job has reported nothing for a while: the turn is over,
and a leaked task would otherwise hold the session busy forever. A busy
session with a subagent in flight, or one that reported recently, is mid-turn.
_Avoid_: idle (for the busy-between-turns case), safe point

**Reaped**:
A session whose process the daemon ended while it sat at a turn boundary; its
job and transcript remain. Reaping is not a fault and loses no work.
_Avoid_: died, down, retired (the fleet ending a session on purpose)

**Stall**:
A Work record in `implementing` or `revision` whose IC has sat at a turn boundary, idle or reaped, for two hours. It wakes the project lead; a stall that outlasts that wake by two more hours is an escalation.
_Avoid_: stuck (a busy session making no progress), hung

**Page**:
One off-host push to Cory. In-fleet condition pages come from a decision event
(through the Notifier) or a Watchdog condition and share one delivery function;
the off-host dead-man service pages when Watchdog pings stop. A wake of a
session is not a page and never reaches Cory's phone, and neither is a fault
the fleet healed by itself. A condition page never repeats, with two
exceptions: a dead fleet that self-healing could not revive pages once more at
higher urgency, and one scheduled daily Page lists the decisions still waiting
on Cory with their ages. The Usage limit Page fires at most once per weekly
window (ADR 0018): a new window is a new condition, not a repeat.
_Avoid_: alert, notification, toast (the on-host echo of a page), ping

**Cap**:
The maximum number of fleet sessions allowed to exist at once. Workers do not
count. Launching past the cap is refused, never queued.
_Avoid_: limit (unqualified), quota, concurrency

**Escalation**:
A condition an IC or project lead may not resolve on its own, handed one level
up the reporting line until it reaches Cory: a permission prompt, red CI twice
on one PR, scope drift, a day without a commit, or a question only Cory can
answer. A session that needs Cory escalates and ends its turn idle; it never
ends a turn waiting on him. Escalations are the only events that page
Cory, through the one page door (ADR 0012). While the rostered Sentinel
is enabled the Watchdog's out-of-band page exists solely for when that line
itself is down; after the 08b cutover the Watchdog is the top of the
mechanical line and files the check's escalations itself, one page per new
one, never a repeat.
_Avoid_: alert, error, blocker, "off the rails", hold or holding (a parked PR)

**Resolution**:
A Work record leaving `escalated` or `hold`. It wakes the project lead, who
carries it down the reporting line, except that a resolution raised by a `pe-`
session wakes the triage seat instead, and a move into `ci-wait` wakes no lead.
The Arbiter raises no Work-record escalation: its escalation is a Verdict
(`triage.js verdict --kind escalated`), and the owner's answer puts the ticket
back on the triage frontier only as an `Approved` or `Re-propose` comment, or a
changed body. Any other comment does not.
_Avoid_: unblock, release

**Reporting line**:
The fixed path a message takes: IC to project lead; project lead to Cory
through the state door, as an Escalation or a Hold that pages him once, never
as a message. A respawned session is told what it was doing by its parent on
this line. Nobody skips a level.
_Avoid_: chain of command, hierarchy, org chart

**Pause**:
The fleet-wide switch that stops every launch and every project lead's loop
until it is cleared. Set by Cory by hand or by the Sentinel on a rate-limit
signal; sessions finish their current turn and go idle. It is the only way to
stop the fleet without hunting sessions.
_Avoid_: kill switch, freeze, stop-the-world, maintenance mode

**Usage limit**:
The account-wide ceiling on Claude use set by Cory's subscription, measured
over a five-hour window and a weekly window and shared by the fleet and Cory's
own sessions. Reaching it raises the rate-limit signal that sets a Pause. It is
not the Cap, which counts sessions, nor a Budget, which measures one Unit of
work.
_Avoid_: quota, rate limit (the signal, not the ceiling), budget, cap

**Notice**:
One paragraph of operator instruction on a scoped board -
`state/notices/all.md`, `<role>.md`, or `tenant-<tenant>.md` - injected at
session start only for the sessions its scope names. A notice carries its own
end: `[until YYYY-MM-DD]`, `[cleared-by <work-record-id> <state>]`, or Cory's
hand. The retired global board `state/NOTICE.md` is injected only under the
rollback flag `state/flags/legacy-notice`; a standing rule belongs in a role
file, not on a board.
_Avoid_: broadcast, announcement, memo

**Rotation**:
The bounded lifetime of a control-plane session: at a set boundary (merges
delivered, hours alive, or cumulative job tokens) it retires and a replacement
launches through the one door, reconstructing its position from canonical
state - the roster, Work records, issues, and the skip file - never from its
predecessor's transcript. The handoff reaches the replacement by its session
id, or, because its start hook can run before the launch returns that id, by a
same-name startup within 120 s of the launch beginning. A respawn is not a
rotation: it re-pins the old flags and keeps the old transcript.
_Avoid_: restart, refresh, recycle

**Wake**:
The Watchdog's relaunch, through the one door and with a brief naming what
changed, of a project lead or Arbiter that is idle at its turn
boundary, or of a Dormant tenant's retired sessions when work appears. Never a
page; a message between sessions is not a wake.
_Avoid_: nudge, ping, poke

**Watchdog**:
The scheduled task, never a session, that runs the mechanical check every
fifteen minutes. While the rostered Sentinel is enabled it shadows: it keeps
the parity log and pages Cory out of band - a Pushover page by priority, with
a toast as the on-host echo and the red banner in the status view unchanged -
only when self-healing is the casualty (the check cannot run,
the Sentinel is stale, every static heartbeat is stale, or launches of one
name keep failing), and acts on nothing. After cutover
(`state/flags/sentinel-off`) it is the supervisor: the check applies and a
missing static session launches through the one door. A fault healed by a
respawn or Rotation is logged and never paged; a paging condition leaves one
escalation file and pages only after self-healing fails. `blocked` alone is
recorded; after sixty stale minutes with work waiting and an absent or
whitespace-only `needs`, it enters that self-heal path. A permission prompt
(`^approve `) still only pages, at high priority, never healed; any other
non-empty `needs` is a session asking a human, and pages once, at normal
priority, instead of healing. Two actors never run: a Sentinel session alive
under the flag is the double-actor condition, and the Watchdog stays in shadow
until it is gone.
_Avoid_: sentinel (a session), monitor, health checker

**Live ref**:
The `live` branch the running fleet's checkout sits on, and the only way code
reaches it (ADR 0013). Each tick the Watchdog fast-forwards it to `master`
when `master`'s CI is green; it never moves it any other way. Nobody commits
on it. A red `master` stops deploys and nothing else: the fleet keeps running
the last commit that passed. Rolling back is moving `live` back, together
with a Deploy hold.
_Avoid_: prod branch, release (the tenant's release branch is a different thing), deployed master

**Deploy hold**:
The flag `state/flags/deploy-hold`: while it stands the Watchdog does not
advance the Live ref, however green `master` is. Set with every rollback, or
the next green tick moves the fleet forward again.
_Avoid_: freeze, pause (Pause stops launches, not deploys)

### Work

**Fleet cycle**:
The path one ready unit of work takes through assignment, implementation,
review, merge or hold, and IC retirement. It excludes keeping sessions alive,
respawning them, and reboot recovery.
_Avoid_: dynamic workflow, workflow (unqualified)

**Work record**:
The fleet-owned coordination state for one unit of work: its current state in
the Fleet cycle, owning session, reservations, review progress, token budget
and pending decisions. GitHub remains authoritative for the issue and pull
request. A Work record is terminally archived after IC retirement; an
assignment returned before implementation is stored as a reusable release. A
touched attempt that cannot continue is stored as a reusable abandonment with
its reason. The next reservation continues the record's revision and event
sequence in either reusable case.
_Avoid_: status file, task record, issue record

**Fleet event**:
An immutable statement that one Work record changed, naming the event type,
actor, time and evidence pointer. Messages announce Fleet events but never
replace them as state.
_Avoid_: update, message, log entry

**Control plane**:
The project lead, Arbiter and notifier work that routes, observes,
or reports Fleet cycles rather than implementing a Unit of work (and the
Principal until 2026-12-23, and the Dispatcher and Sentinel while they were
rostered). Its token usage is measured separately from IC delivery work.
_Avoid_: management work, overhead (when the measured category is meant)

**Tenant**:
A project the fleet runs: one repository, one issue tracker, one project lead.
_Avoid_: project (when the distinction from the fleet itself matters), workspace

**Dormant tenant**:
A Tenant none of whose roles has anything to do: nothing on its Frontier, no
ticket awaiting Triage, no Triage proposal awaiting a Verdict, no open pull
request of a Work record, no Escalation pending, no Unit of work in flight, no
undelivered wake for its project lead, and no ready Unit of work held only by
a skip-file entry with no Frontier exclusion beside it. While it is dormant, neither Rotation
nor respawn relaunches its control-plane sessions; the first new piece of work
brings them back by Wake.
_Avoid_: idle (a session with nothing waiting), paused (the fleet-wide Pause),
parked

**Unit of work**:
A GitHub Issue carrying the tenant's ready-for-agent label. The only thing an
IC may be assigned. Project leads may file and spec issues; only Cory applies
the label.
_Avoid_: task, ticket, job

**Carve-out**:
A change that alters production when it merges (migrations, deploy hooks,
environment and secrets), and so never merges without Cory, however green it
is. Each tenant lists its own; the list decides, never a session's judgement.
_Avoid_: protected change, sensitive PR, exception

**Watched check**:
A tenant CI check whose executed failure the project lead must inspect and
report as a finding, but which never satisfies or blocks a merge gate. Passing,
pending, skipped, and missing watched checks have no gate effect. A check not
listed as a gate, watched check, or ignored check is unclassified, not watched.
_Avoid_: optional gate, ignored check, non-required check

**Code reviewer**:
An ephemeral, read-only `code-reviewer` worker the project lead spawns once per
fleet PR in `review`, and once per re-review round. It reads the whole diff at
the Standards and Spec angles and returns findings; the lead verifies every
claim, decides, and records the one formal review. It never merges, sends a PR
back, posts or edits.
_Avoid_: finder, QA, risk reviewer

**Risk reviewer**:
An ephemeral, read-only `qa-reviewer` worker added to a Unit of work only when
a configured risk trigger fires (carve-out, auth, security, data integrity,
concurrency, destructive behavior, material accessibility). The IC hosts it
pre-PR-ready; its findings land once, in the unit's review artifact, the
spawning session verifies every claim, and the project lead's formal review
resolves each of them on record. Every PR still gets the project lead's
one formal Standards and Spec review; a diff without a trigger never gets a
risk reviewer.
_Avoid_: second reviewer, QA pass, extra review angle

**Review gate**:
The `fleet-review` commit status (the tenant file's `reviewStatus`) that a pull
request into the tenant's default branch must carry green on its head before
GitHub lets it merge (ADR 0014). Recording a formal review posts it for the
head that was reviewed: green when no open finding is a blocker or major, red
otherwise. A pull request with no Work record gets it from an attestation. A
new push moves the head, so the new head needs its own review. The status says
a review was recorded for that commit, not that the review was good. It is
never one of the CI gates: review waits for the gates, so a gate that waited
for the review would deadlock.
_Avoid_: approval, review check, merge check

**Ruled finding**:
A real finding that a Ruling keeps as it stands. It is settled without being
fixed, so it is no longer open and no longer blocks the Review gate. The Ruling
is the tenant owner's or an Endorsement, never the reviewer's own, and raising
the finding again needs a new Ruling.
_Avoid_: accepted risk, waived finding, won't fix

**Researcher**:
A Worker spawned to find facts and report them: documentation, how a thing
works, where it is called, what a log or thread says. It edits nothing and
decides nothing, and it runs on the cheapest tier that can read. Reading what
was handed to a session is that session's own job; going to find something out
is a Researcher's. It is the fleet's official researcher (ADR 0010): the
research-gate hook refuses a session's own repo sweeps, history reads, CI log
reads and web fetches. Authoring and judgment never delegate to one.
_Avoid_: explorer, lookup agent, research sub-agent

**Budget**:
The token line a Unit of work is measured against: job tokens (input plus
output, never cache fields) over the IC session's transcript, counted once per
model response however many transcript rows repeat it. The
Work record gets one warning event at the warning threshold and is escalated
at the escalation threshold unless an approved extension, granted by Cory
through the state command with an amount and a reason, raises the line. The
escalation threshold is a runaway guard, set where few units reach it; what a
unit is expected to cost is a tracked median per model, never a line that
escalates. The measurement is a projection (`state/budget/last.json`); only the crossings are
Fleet events. Live behind `state/flags/budget-live`; with the escalation
threshold set to null it is warning-only (the soak ruled 2026-09-09), and
`state/budget/summary.md` is the one place to read it.
_Avoid_: quota, allowance, token limit (unqualified), cost

**Blocker**:
An open issue named by another issue's GitHub "blocked by" link. Only that link
makes an issue blocked; a "Blocked by #N" line in a ticket body is commentary,
and the fleet flags one that has no matching link. A finding's `blocker`
severity is a different thing.
_Avoid_: dependency (unqualified), prerequisite, blocked (for an Escalation or
a Hold)

**Frontier**:
The ordered set of ready Units of work the fleet may launch next: open,
carrying the tenant's ready label, unassigned, with no open blockers, not a
spec parent, not labelled `spec` (fleet #260: `spec-uncut` with no sub-issues,
`spec-done` with every sub-issue closed), not marked ready for human work, not
held for a haiku rehearsal (`haiku-rehearsal`, fleet #182, unless that is the
ready label), not reserved by an active Work record, and not under a Frontier
exclusion; oldest first. The assignment
planner (`bin/assignment.js`) computes it from GitHub facts, and the project
lead's Stop hook decides from the planner's answer alone; the hook's own
legacy computation and the parity observation it recorded beside the
planner's (`bin/assignment-parity.js`) were retired for good by ticket 89
after one release (ADR 0006).
_Avoid_: queue, backlog, ready list

**Assignment manifest**:
The immutable, compact record of one reserved assignment: issue URL and body
hash, base SHA resolved from the fetched remote ref, branch, tenant, model,
risk class, token budget, the CONTEXT.md headings and ADR paths the IC must
read, the test plan and CI gates, and the reservations. Its Work record starts
`assigned` and becomes `implementing` when the IC acknowledges it; a changed
issue body or base before acknowledgment invalidates it. It points at the
issue and never restates the acceptance criteria.
_Avoid_: brief (the legacy prompt payload), assignment prompt, ticket copy

**Frontier exclusion**:
A ready Unit of work the fleet must not launch because an exceptional fleet
fact that GitHub cannot express keeps it outside the assignment frontier. The
exclusion is structured and names a reason, evidence pointer, owner, and
recheck event or expiry; it lives in the tenant's exclusion ledger
(`state/exclusions/<tenant>.jsonl`, append-only) and leaves the frontier by
its owner's lift, its expiry, or the named Fleet event, keeping its history.
The fleet records one itself when it observes a merged PR whose linkage is an
explained `Refs` (prose after it on the line, or on the next non-empty line): owned by the fleet, its recheck event is the issue closing,
which the watcher observes and lifts.
A lead's lift-only exclusion older than an open proposal, or any lead's exclusion older than a stale-premise restatement, blocks the launch and nothing more: the Arbiter still sees the proposal (fleet #362, #366).
A lead's exclusion that only a lift releases (`exclusion-lifted`) and that still stands 24 hours after a finalize newer than it pages once from the daily run; the lead lifts it, or the PR watcher once its issue is closed (fleet #450). One rechecked on an issue closing is the watcher's to lift and never pages (fleet #406).
GitHub labels, assignees, dependencies, and sub-issue structure take
precedence whenever they can express the condition.
_Avoid_: hold (a reviewed PR waiting for Cory), skip, blocked

**Notifier**:
The ephemeral process launched for one decision event (a Work record entering
`escalated` or `hold`). It claims the event through the state command, sends
one push, records the delivery as a Fleet event, and exits. A failed delivery
is visible delivery state, not a reason to page again: only a retry
authorization or a materially new decision event creates another attempt. Its
message is a typed pointer (record id, revision, event sequence, artifact
locations) with the one-line question and a link to where Cory rules, never a
copy of the issue, criteria, or findings.
_Avoid_: pager, alerter, notification session, reminder

**Digest**:
The script projection of Work records, the event ledger, and the exclusion
ledgers at a named offset: decisions needing Cory with their delivery state,
active work, merges, frontier exclusions, and Cory's authority. Rebuilding the
same offset gives the same bytes; nothing model-authored is appended to it.
_Avoid_: status report (when the projection is meant), summary, board

**Hold**:
A pull request reviewed clean and parked for Cory's merge, recorded under
`prs` in `state/skip/<tenant>.json` with its reason. A hold pages Cory once,
through an escalation, and then waits; the IC that opened it waits with it
and is neither retried nor respawned for being idle; a reaped one is respawned only to stay reachable. Lifting the hold is
Cory's merge, or Cory's instruction to the project lead. The Watchdog also
holds an issue under `issues` in the same file after repeated failed launches
of its IC, with a reason of the form `launch-failed: <n> consecutive failed launches (watchdog <time>); latest job <job>: <detail>. Fix the cause, then lift this hold.`, and pages Cory once. A Frontier exclusion is never called a hold.
_Avoid_: blocked (a GitHub issue dependency), escalation (the page, not the
state), parked

**Hold comment**:
The Tenant owner's comment, beginning `Hold`, that pauses an untriaged ticket:
it stays off the triage frontier until a later comment of the owner's begins
`Re-propose`. The same word from the fleet's own identity does nothing. It is
not a Hold, which parks a reviewed pull request: no pull request exists yet,
nothing is recorded in the skip file, and nobody is paged.
_Avoid_: hold on its own (a reviewed PR parked for Cory's merge), Veto

**Reconcile PR**:
A pull request that merges a tenant's main branch into the integration branch
the fleet works on, so integration carries everything main has. The fleet
merges one itself, as a merge commit, when it has no conflicts and its checks
are green; one with conflicts goes to Cory.
_Avoid_: sync PR, back-merge, catch-up

**Triage**:
Classifying a ticket and deciding what it needs before it can be worked: a
Ruling, more information, a human, or nothing. An unrouted ticket (one that
carries no routing label at all) needs triage as much as one labelled for it.
_Avoid_: grooming, review (a review is of a pull request), prioritisation

**Ruling**:
A decision recorded on a ticket that settles a question the ticket's work
depends on. A ruling is precedent for later tickets until it is explicitly
overruled; whoever overrules one quotes it and says why.
_Avoid_: decision (unqualified), call

**Premise**:
A fact about the tenant's code that a ticket's criteria depend on, stated with
the commit it was read at. A false premise was never true and needs a Ruling
to restate the ticket. A ticket states its premises in the issue body (never a
comment) under the heading `## Premises`: one line per premise,
`<path>: <claim> @<sha>`, where the sha is the full 40 hex or a prefix of 7 or
more, or the single word `none` when no criterion depends on the code. A line
may be a `- ` list item and its path may be fenced in backticks; a line suffix
(`path.js:53`) belongs to the path. Nothing else goes in the section. `assign`
pins the parsed list in the manifest and refuses a section that does not parse
(`PREMISES_MALFORMED`, quoting the line); a ticket with no section is still
assignable until the backfill (fleet #146) and pins `premises: null`.
_Avoid_: assumption, precondition, "mis-specified ticket"

**Stale premise**:
A Premise that was true at the commit it names and is false at assignment,
because a later merge moved the code. Unlike a false premise it can be found
mechanically, by re-reading the named paths that changed since that commit.
_Avoid_: drift, outdated ticket

**Triage proposal**:
The Arbiter's triage of one ticket, posted on the ticket in a fixed shape and
decided at once by its own Verdict, or by the tenant owner's Approval. It is
not a Ruling, and nobody acts on it before one of those two lands.
_Avoid_: recommendation, draft ruling, suggestion

**Verdict**:
The Arbiter's one comment on a Triage proposal, opening with its outcome:
Endorsed, Endorsed with edits or an answer, Returned, or Escalated with the
class of the question and the question itself. Only the Arbiter may write one,
which is what makes it the Arbiter's. Under one-pass triage (since 2026-12-23)
it decides the Arbiter's own proposal. It is not a Ruling until it is an
Endorsement.
_Avoid_: ruling, approval (the owner's word), review, grade

**Endorsement**:
A Verdict that adopts the Arbiter's own Triage proposal, as it stands or with
the Arbiter's edits, and so turns it into a Ruling at once. It has no waiting period, no
Veto window and no page of its own; it appears in the daily summary only.
_Avoid_: approval (the owner's word), sign-off, auto-approval

**Plain endorsement**:
History of two-pass triage, until 2026-12-23: an Endorsement of the Principal's
proposal as it stood, with no Arbiter edits. Its Verdict was Endorsed, not
Endorsed with edits or an answer. Under one-pass triage an exact Endorsed on the
Arbiter's own proposal is an Endorsement, and this term is no longer used.
_Avoid_: clean endorsement, unedited endorsement

**Return**:
A Verdict that sends a Triage proposal back with numbered reasons; its proposer
answers with one new proposal, and a second Return on the same proposal parks
the ticket for the tenant owner. History of two-pass triage, until 2026-12-23,
when the Arbiter returned the Principal's proposal. The `returned` kind stays in
the ledger and the door for the history, and the one-pass role file no longer
uses it.
_Avoid_: rejection, veto (the owner's word), send-back (a reviewed PR)

**High-level decision**:
A question only the tenant owner can answer: it needs product intent, money, a
user-facing promise, or a change to the fleet's or a tenant's rules. The
Arbiter escalates these and answers every other open question itself. The
tenant owner hears of nothing else but a closing, a `wontfix` or `duplicate`,
a `spec` parent, a double Return, and an Arbiter suspension.
_Avoid_: big decision, important decision, escalation (a record on a Work
record)

**Approval**:
The tenant owner's comment adopting a Triage proposal, with or without edits,
which turns it into a Ruling. Only the tenant owner's login approves; the same
word from anyone else, including the fleet's own identity, is not one. It is
still the owner's override: it wins when it lands before a Verdict. A ticket
routed under Bounded authority (retired) has no Approval.
_Avoid_: sign-off, LGTM, ack

**Bounded authority**:
Retired by ADR 0017: the Arbiter decides the class it covered. It was the
Principal's standing permission, in a tenant whose proposals have earned it
(ADR 0011), to route one narrow class of ticket to ready itself, with no
Approval: a bug with a reproducible red-tell that needs no Ruling and touches
no carve-out or risk-trigger path. It is capped per day, and it suspends itself
on evidence that the class is failing: criteria that sent work back or
escalated it, or a defect that escaped (a bug filed from a formal or risk review of its own escaped-from PR is a review follow-up, not an escape; ruled 2026-10-09). Only Cory lifts a suspension.
_Avoid_: auto-approval, self-approval, graduation (the event that grants it)

**Veto window**:
The time after a Bounded-authority ready during which no assignment may take
the ticket, long enough for the Tenant owner to see it and Veto it. A ready
made overnight keeps its window open until the morning's daily Page has listed
it. Retired with Bounded authority by ADR 0017; an Endorsement has none.
_Avoid_: grace period, cooling-off, delay

**Veto**:
The Tenant owner's comment, beginning `Veto`, that withdraws a Bounded-authority
ready inside its Veto window; the ticket goes back to awaiting Approval. Like
an Approval, no fleet session may write one. A Veto withdraws one ticket and
suspends nothing.
_Avoid_: hold (a reviewed PR parked for Cory's merge), block, reject

**Tenant owner**:
The person a tenant's work is for, named by the tenant file's `ownerLogin`.
Only this login approves, assigns work away from the fleet, or asks for a
re-proposal. For both tenants it is Cory (`andydarknessb`).
_Avoid_: admin, maintainer, user

**Fleet identity**:
The GitHub login the fleet itself acts as, named by the tenant file's
`fleetIdentity` and distinct from the Tenant owner's. Every fleet session
and the Watchdog push, open pull requests, post the review status, comment
and merge under it; Cory's own shell never does (ADR 0015). A comment,
assignment or merge by this login is the fleet's, never the owner's.
_Avoid_: bot, service account, the fleet's token
