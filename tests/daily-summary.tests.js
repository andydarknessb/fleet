'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { makeTempDir } = require('./temp-dir');
const test = require('node:test');

const summaryModule = require('../bin/daily-summary');
const { formatAge, buildSummary, waitingRows, cli, exitCodeFor, DAILY_SUMMARY_FLAGS, DailySummaryError } = summaryModule;
// bin/arbiter.js (PR C) is in the tree: every run here injects a null scan so no test reaches gh; the ADR 0017 cases inject their own.
const runDailySummary = (options) => summaryModule.runDailySummary({ arbiterScan: () => null, ...options });
const workState = require('../bin/work-state');

function rootDir() {
  const root = makeTempDir('fleet-daily-summary-');
  fs.mkdirSync(path.join(root, 'tenants'), { recursive: true });
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', github: 'owner/repo', readyLabel: 'ready-for-agent', defaultBranch: 'integration', releaseBranch: 'main' }));
  return root;
}

// work-state.js's event ledger is partitioned by day (`state/events/<date>.jsonl`)
// and read back in filename (date) order, then append order within a file - not
// insertion order across files. So one record's own event timestamps must be
// non-decreasing, or a later hop dated on an earlier calendar day would be
// folded BEFORE an earlier hop dated later, and the fold would land on the
// wrong state. Every hop here is anchored to `enteredAt` itself (minutes
// earlier, one per hop before the last) so a chain always increases in step
// with real time, however far back `enteredAt` is from `NOW`.
function minutesBefore(iso, minutes) { return new Date(new Date(iso).getTime() - minutes * 60000).toISOString(); }

// Walks a fresh record to a decision state (escalated or hold). Only the LAST
// hop's `now` reaches `enteredStateAt` in the fold (every earlier state- event
// is overwritten by the next), so `enteredAt` pins exactly the timestamp the
// summary ages against; the hops before it just need to be legal and ordered.
function seedDecision(root, { issue, to = 'escalated', enteredAt, tenant = 'endzone' } = {}) {
  const id = `${tenant}:issue-${issue}`;
  const hops = to === 'hold' ? ['pr-open', 'ci-wait', 'review', 'hold'] : ['pr-open', 'ci-wait', 'escalated'];
  workState.createRecord({
    root, id, tenant, issue, state: 'implementing',
    github: { issueNumber: issue, prNumber: issue + 1000 },
    actor: 'test', idempotencyKey: `c-${issue}`, now: minutesBefore(enteredAt, hops.length + 1),
  });
  let revision = 1;
  let last = null;
  hops.forEach((state, index) => {
    const isLast = index === hops.length - 1;
    const evidence = (state === 'escalated' || state === 'hold') ? `wake:decision-needed; #${issue} needs a call` : `to ${state}`;
    last = workState.transitionRecord({
      root, id, to: state, expectedRevision: revision, idempotencyKey: `t-${issue}-${state}`,
      actor: 'pr-watch', evidence, now: isLast ? enteredAt : minutesBefore(enteredAt, hops.length - index),
    });
    revision = last.revision;
  });
  return { id, revision };
}

function sender() {
  const calls = [];
  const send = (message) => { calls.push(message); return { ok: true, detail: 'pushover delivered' }; };
  send.calls = calls;
  return send;
}

const NOW = '2026-09-17T20:00:00.000Z';
function hoursAgo(hours) { return new Date(new Date(NOW).getTime() - hours * 3600 * 1000).toISOString(); }
function minutesAgo(minutes) { return new Date(new Date(NOW).getTime() - minutes * 60 * 1000).toISOString(); }

test('formatAge: minutes under an hour, hours (with minutes) under a day, days (with hours) at or beyond a day', () => {
  assert.equal(formatAge(45 * 60 * 1000), '45m');
  assert.equal(formatAge(0), '0m');
  assert.equal(formatAge(3 * 3600 * 1000), '3h');
  assert.equal(formatAge((3 * 3600 + 25 * 60) * 1000), '3h 25m');
  assert.equal(formatAge(26 * 3600 * 1000), '1d 2h');
  assert.equal(formatAge(24 * 3600 * 1000), '1d');
});

// Red-tell: a fixture ledger with two decision records 3h and 26h old lists the
// 26h one first with "1d 2h". Before daily-summary.js exists this throws
// MODULE_NOT_FOUND; once it exists but ages nothing, the order/format assertions fail.
test('the summary lists decision rows oldest first, formatted with age, computed from the ledger fold', () => {
  const root = rootDir();
  seedDecision(root, { issue: 1, to: 'escalated', enteredAt: hoursAgo(3) });
  seedDecision(root, { issue: 2, to: 'hold', enteredAt: hoursAgo(26) });
  const summary = buildSummary({ root, now: NOW });
  assert.equal(summary.priority, 'normal');
  const lines = summary.body.split('\n');
  assert.deepEqual(lines, ['#2 hold 1d 2h', '#1 escalated 3h']);
  assert.equal(summary.count, 2);
});

test('nothing waiting sends nothing: no page, no toast', () => {
  const root = rootDir();
  assert.equal(buildSummary({ root, now: NOW }), null);
  const send = sender();
  const result = runDailySummary({ root, now: NOW, send });
  assert.deepEqual(result, { sent: false, attempted: false, count: 0 });
  assert.equal(send.calls.length, 0, 'an empty ledger must never call the sender');
  assert.equal(exitCodeFor(result), 0, 'nothing waiting is always a clean exit');
});

test('a resolved decision (no longer hold/escalated) does not page; only current decision rows count', () => {
  const root = rootDir();
  const { id, revision } = seedDecision(root, { issue: 3, to: 'escalated', enteredAt: hoursAgo(5) });
  workState.transitionRecord({ root, id, to: 'ci-wait', expectedRevision: revision, idempotencyKey: 'resolve-3', actor: 'pr-watch', evidence: 'linkage restored', now: hoursAgo(4) });
  assert.equal(buildSummary({ root, now: NOW }), null);
});

test('capped at 10 rows, oldest first, with "and N more" for the rest', () => {
  const root = rootDir();
  for (let i = 1; i <= 12; i += 1) {
    seedDecision(root, { issue: i, to: i % 2 === 0 ? 'hold' : 'escalated', enteredAt: hoursAgo(i) });
  }
  const summary = buildSummary({ root, now: NOW });
  const lines = summary.body.split('\n');
  assert.equal(lines.length, 11);
  // Oldest (largest hoursAgo) first: issue 12 was seeded hoursAgo(12), the oldest.
  assert.equal(lines[0], `#12 hold ${formatAge(12 * 3600 * 1000)}`);
  assert.equal(lines[9], `#3 escalated ${formatAge(3 * 3600 * 1000)}`);
  assert.equal(lines[10], 'and 2 more');
  assert.equal(summary.count, 12);
});

test('runDailySummary sends the summary through the injected sender at normal priority, never shelling out', () => {
  const root = rootDir();
  seedDecision(root, { issue: 5, to: 'hold', enteredAt: hoursAgo(1) });
  const send = sender();
  const result = runDailySummary({ root, now: NOW, send });
  assert.equal(result.sent, true);
  assert.equal(result.count, 1);
  assert.equal(send.calls.length, 1);
  assert.equal(send.calls[0].priority, 'normal');
  assert.match(send.calls[0].body, /^#5 hold 1h$/);
});

test('the default sender is pageSender (never called when nothing is waiting)', () => {
  const { pageSender } = require('../bin/notify');
  const root = rootDir();
  // Nothing waiting: runDailySummary must return before ever building or calling
  // the default sender, so this never shells out even though no `send` is injected.
  const result = runDailySummary({ root, now: NOW });
  assert.deepEqual(result, { sent: false, attempted: false, count: 0 });
  assert.equal(typeof pageSender, 'function');
});

// fleet#79 QA round 1, item 7: a failed send used to report sent:true anyway
// (result.ok was never checked), so a dead 08:00 page would log INFO exit=0
// the way run-daily-summary.ps1 grades its wrapped node call.
test('a failed send reports sent:false with the detail, and the exit-code contract goes non-zero', () => {
  const root = rootDir();
  seedDecision(root, { issue: 30, to: 'escalated', enteredAt: hoursAgo(1) });
  const failingSend = () => ({ ok: false, detail: 'pushover unconfigured' });
  const result = runDailySummary({ root, now: NOW, send: failingSend });
  assert.deepEqual(result, { sent: false, attempted: true, count: 1, detail: 'pushover unconfigured' });
  assert.equal(exitCodeFor(result), 1, 'something was waiting and the send failed: main() must exit non-zero');
});

test('a sender that returns no result (or throws) is treated as a failed send, not a silent success', () => {
  const root = rootDir();
  seedDecision(root, { issue: 31, to: 'hold', enteredAt: hoursAgo(1) });
  const result = runDailySummary({ root, now: NOW, send: () => undefined });
  assert.equal(result.sent, false);
  assert.equal(exitCodeFor(result), 1);
});

// --- fleet#2/#4 schema: unknown flags are refused -------------------------
test('daily-summary: cli() refuses an unknown flag rather than silently ignoring it', () => {
  assert.throws(() => cli(['--root', rootDir(), '--nope', 'x']), (error) => {
    assert.ok(error instanceof DailySummaryError);
    assert.equal(error.code, 'USAGE');
    for (const flag of DAILY_SUMMARY_FLAGS) assert.match(error.message, new RegExp(`--${flag}\\b`));
    return true;
  });
});

test('daily-summary: cli() --dry-run computes the summary and never sends', () => {
  const root = rootDir();
  seedDecision(root, { issue: 6, to: 'escalated', enteredAt: hoursAgo(2) });
  const result = cli(['--root', root, '--now', NOW, '--dry-run']);
  assert.equal(result.sent, false);
  assert.equal(result.dryRun, true);
  assert.equal(result.count, 1);
});

test('waitingRows exposes the raw fold rows the summary is built from', () => {
  const root = rootDir();
  seedDecision(root, { issue: 7, to: 'escalated', enteredAt: hoursAgo(4) });
  const rows = waitingRows({ root, now: NOW });
  assert.equal(rows.length, 1);
  assert.equal(rows[0].issue, 7);
  assert.equal(rows[0].state, 'escalated');
  assert.equal(rows[0].ageMs, 4 * 3600 * 1000);
});

// fleet#79 QA round 1, item 8: the ticket's own "#issue state age" format
// holds only while every waiting row is one tenant; once the fold spans more
// than one, each row names its tenant, decided from the FULL waiting set
// (before the cap) so the format never shifts with how many rows are shown.
test('rows are prefixed with their tenant once the waiting set spans more than one', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'tenants', 'otherco.json'), JSON.stringify({ name: 'otherco', github: 'owner/other' }));
  seedDecision(root, { issue: 10, to: 'escalated', enteredAt: hoursAgo(5), tenant: 'endzone' });
  seedDecision(root, { issue: 20, to: 'hold', enteredAt: hoursAgo(3), tenant: 'otherco' });
  const summary = buildSummary({ root, now: NOW });
  assert.deepEqual(summary.body.split('\n'), ['endzone #10 escalated 5h', 'otherco #20 hold 3h']);
});

test('a single-tenant ledger keeps the ticket\'s plain "#issue state age" format even with a second tenant configured but idle', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'tenants', 'otherco.json'), JSON.stringify({ name: 'otherco', github: 'owner/other' }));
  seedDecision(root, { issue: 11, to: 'escalated', enteredAt: hoursAgo(5), tenant: 'endzone' });
  const summary = buildSummary({ root, now: NOW });
  assert.deepEqual(summary.body.split('\n'), ['#11 escalated 5h']);
});

// fleet#79 QA round 1, item 9: formatAge(NaN) used to render "NaNm". A row
// with an unparseable enteredStateAt (a corrupted or legacy ledger line -
// isoNow() itself refuses to write one through the normal API, so this is
// hand-appended, the only way to reach the case at all) must render "unknown"
// and sort FIRST, not be silently treated as "just happened" and buried past
// the cap by every genuinely-aged row.
test('a row with an unparseable enteredStateAt renders age "unknown" and sorts first', () => {
  assert.equal(formatAge(NaN), 'unknown');
  const root = rootDir();
  seedDecision(root, { issue: 8, to: 'escalated', enteredAt: hoursAgo(2) });
  const eventsDir = path.join(root, 'state', 'events');
  fs.mkdirSync(eventsDir, { recursive: true });
  fs.appendFileSync(path.join(eventsDir, '2026-01-01.jsonl'), `${JSON.stringify({
    recordId: 'endzone:issue-999', type: 'state-escalated', at: 'not-a-real-date', sequence: 1, revision: 1, actor: 'test', evidence: null, changes: {},
  })}\n`, 'utf8');
  const rows = waitingRows({ root, now: NOW });
  assert.equal(rows.length, 2);
  assert.equal(rows[0].issue, 999, 'the unparseable row sorts FIRST, never hidden behind a genuinely-aged one');
  assert.ok(Number.isNaN(rows[0].ageMs));
  const summary = buildSummary({ root, now: NOW });
  assert.deepEqual(summary.body.split('\n'), ['#999 escalated unknown', '#8 escalated 2h']);
});

// --- #131: the weekly scorecard's headline rides the daily page ----------------------
// Red-tell: before the change the page carries the waiting rows only.
function writeCard(root, monday, headline) {
  const dir = path.join(root, 'state', 'metrics');
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, `scorecard-${monday}.json`), JSON.stringify({ week: { label: `${monday}..x` }, headline }));
}

test('#131: the page carries the latest scorecard headline when one exists', () => {
  const root = rootDir();
  seedDecision(root, { issue: 1, to: 'escalated', enteredAt: hoursAgo(3) });
  writeCard(root, '2026-09-07', { area: 'Throughput', status: 'weak', result: 'old' });
  writeCard(root, '2026-09-14', { area: 'Review gate', status: 'weak', result: '1 merge without a formal review' });
  const summary = buildSummary({ root, now: NOW });
  assert.deepEqual(summary.body.split('\n'), ['#1 escalated 3h', 'Scorecard 2026-09-14..x: weakest row Review gate (weak): 1 merge without a formal review']);
  assert.equal(summary.count, 1, 'the headline is not a waiting row');
});

test('#131: with no scorecard file the headline line is omitted, never faked', () => {
  const root = rootDir();
  seedDecision(root, { issue: 1, to: 'escalated', enteredAt: hoursAgo(3) });
  assert.deepEqual(buildSummary({ root, now: NOW }).body.split('\n'), ['#1 escalated 3h']);
});

test('#131: a scorecard alone never turns a quiet day into a page', () => {
  const root = rootDir();
  writeCard(root, '2026-09-14', { area: 'Review gate', status: 'weak', result: 'x' });
  assert.equal(buildSummary({ root, now: NOW }), null);
});

// Spec fleet #92 / #148: the daily run fires the stale-premise revisit notice once
// it is due, through the same sender, even on a quiet day; a failed send exits non-zero.
test('#148: the daily run pages the due stale-premise notice once, quiet day or not', () => {
  const root = rootDir();
  const { recordEntry } = require('../bin/triage');
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 12, bodyHash: 'h', commentUrl: 'https://x/12', model: 'fable', reason: 'stale-premise', premise: 'src/b.js: b @0123456', now: '2026-09-01T00:00:00.000Z' });
  // Spec fleet #194 (#299): a proposal still awaiting Approval pages the summary, so this quiet-day fixture's is decided.
  recordEntry({ root, tenant: 'endzone', kind: 'rejected', issue: 12, by: 'cory', now: '2026-09-01T01:00:00.000Z' });
  const sent = [];
  const send = (message) => { sent.push(message); return { ok: true }; };
  const early = runDailySummary({ root, now: '2026-09-30T08:00:00.000Z', send });
  assert.equal(early.staleNotice.due, false);
  assert.equal(sent.length, 0);
  const due = runDailySummary({ root, now: '2026-10-01T08:00:00.000Z', send });
  assert.equal(due.attempted, false, 'nothing waiting: no summary page');
  assert.equal(due.staleNotice.sent, true);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].kind, 'dated');
  runDailySummary({ root, now: '2026-10-02T08:00:00.000Z', send });
  assert.equal(sent.length, 1, 'never twice');
  const failingRoot = rootDir();
  recordEntry({ root: failingRoot, tenant: 'endzone', kind: 'proposed', issue: 12, bodyHash: 'h', commentUrl: 'https://x/12', model: 'fable', reason: 'stale-premise', premise: 'src/b.js: b @0123456', now: '2026-09-01T00:00:00.000Z' });
  const failed = runDailySummary({ root: failingRoot, now: '2026-10-01T08:00:00.000Z', send: () => ({ ok: false, detail: 'down' }) });
  assert.equal(exitCodeFor(failed), 1);
  const dry = cli(['--root', failingRoot, '--now', '2026-10-01T08:00:00.000Z', '--dry-run']);
  assert.equal(dry.staleNotice.dryRun, true);
});

// fleet #367: a lead's lift-only hold standing a day after its finalize pages on the daily run, quiet day or not, under `leadHoldNotice`;
// a failed page exits non-zero (cli() takes no injected sender, so the exit decision is tested through exitCodeFor, as above).
test('#367: the daily run pages a lead hold a day after its finalize on a quiet day, reports it, and a failed page exits non-zero', () => {
  const { recordEntry } = require('../bin/triage');
  const { addExclusion } = require('../bin/exclusions');
  const DUE = '2026-09-13T02:00:00.000Z';
  const leadHeldRoot = () => {
    const root = rootDir();
    recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: 'h', commentUrl: 'https://x/40', model: 'fable', now: '2026-09-12T00:00:00.000Z' });
    recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 40, by: 'cory', now: '2026-09-12T01:00:00.000Z' });
    recordEntry({ root, tenant: 'endzone', kind: 'finalized', issue: 40, labels: 'ready-for-agent', now: '2026-09-12T02:00:00.000Z' });
    addExclusion({ root, tenant: 'endzone', issue: 40, reason: 'waiting on a restated premise', evidence: 'lead note', owner: 'pl-endzone', recheck: { event: { type: 'exclusion-lifted' } }, actor: 'pl-endzone', now: '2026-09-01T00:00:00.000Z' });
    return root;
  };
  const root = leadHeldRoot();
  const sent = [];
  const send = (message) => { sent.push(message); return { ok: true }; };
  const result = runDailySummary({ root, now: DUE, send });
  assert.equal(result.attempted, false, 'a quiet day: no summary page');
  assert.equal(result.leadHoldNotice.flagged, 1);
  assert.deepEqual(result.leadHoldNotice.sent, ['endzone:excl-40-1']);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].kind, 'dated');
  assert.equal(exitCodeFor(result), 0);
  assert.equal(runDailySummary({ root, now: '2026-09-14T02:00:00.000Z', send }).leadHoldNotice.sent.length, 0);
  assert.equal(sent.length, 1, 'never twice');
  const failing = runDailySummary({ root: leadHeldRoot(), now: DUE, send: () => ({ ok: false, detail: 'down' }) });
  assert.equal(failing.leadHoldNotice.failed.length, 1);
  assert.equal(exitCodeFor(failing), 1, 'a failed lead-hold page exits non-zero');
  assert.equal(cli(['--root', leadHeldRoot(), '--now', DUE, '--dry-run']).leadHoldNotice.messages.length, 1);
});

// fleet #367 (QA): a lead-hold scan that throws costs that notice, never the summary; the run exits non-zero for it.
test('#367: a lead-hold scan that throws still sends the summary, reports the error, and exits non-zero', () => {
  const root = rootDir();
  seedDecision(root, { issue: 33, to: 'escalated', enteredAt: hoursAgo(1) });
  // state/triage as a file, not a directory: the tenant listing itself throws (ENOTDIR), outside the per-tenant catch.
  fs.mkdirSync(path.join(root, 'state'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'triage'), 'not a directory');
  const send = sender();
  const result = runDailySummary({ root, now: NOW, send });
  assert.equal(result.sent, true);
  assert.equal(send.calls.length, 1, 'the summary still pages');
  assert.equal(result.leadHoldNotice.errors.length, 1);
  assert.equal(exitCodeFor(result), 1, 'a notice error is a failed notice: non-zero');
});

// Spec fleet #193 (#211): the daily summary shows a standing Bounded-authority suspension
// until Cory removes its flag, and runs the suspension scan first so the morning page is
// current. A standing suspension is a reason to page even on a day nothing else waits.
const SUSPENSION_FLAG = (root) => path.join(root, 'state', 'flags', 'bounded-authority-suspended-endzone');
function standSuspension(root, extra = {}) {
  fs.mkdirSync(path.join(root, 'state', 'flags'), { recursive: true });
  fs.writeFileSync(SUSPENSION_FLAG(root), JSON.stringify({ schemaVersion: 1, tenant: 'endzone', at: '2026-09-16T18:05:00.000Z', cause: 'escalation', issue: 7, detail: 'endzone:issue-7 escalated with reason criteria-defect', ...extra }));
}

test('#211: a standing suspension is the first line of the summary, alone on a quiet day, and gone when the flag is removed', () => {
  const root = rootDir();
  standSuspension(root);
  const summary = buildSummary({ root, now: NOW });
  assert.equal(summary.priority, 'normal');
  const lines = summary.body.split('\n');
  assert.equal(lines.length, 1);
  assert.match(lines[0], /^Bounded authority is suspended for endzone since 2026-09-16/);
  assert.match(lines[0], /escalated with reason criteria-defect/);
  assert.match(lines[0], /state\/flags\/bounded-authority-suspended-endzone/);
  assert.equal(summary.count, 0);
  assert.equal(summary.suspensions, 1);
  seedDecision(root, { issue: 4, to: 'escalated', enteredAt: hoursAgo(2) });
  assert.deepEqual(buildSummary({ root, now: NOW }).body.split('\n').slice(1), ['#4 escalated 2h'], 'the waiting rows follow');
  fs.rmSync(SUSPENSION_FLAG(root));
  assert.deepEqual(buildSummary({ root, now: NOW }).body.split('\n'), ['#4 escalated 2h']);
});

test('#211: the daily run pages a standing suspension every day until the flag is removed', () => {
  const root = rootDir();
  standSuspension(root);
  const send = sender();
  const first = runDailySummary({ root, now: NOW, send });
  assert.equal(first.sent, true);
  assert.equal(send.calls.length, 1);
  assert.match(send.calls[0].body, /Bounded authority is suspended for endzone/);
  runDailySummary({ root, now: '2026-09-18T20:00:00.000Z', send });
  assert.equal(send.calls.length, 2);
  fs.rmSync(SUSPENSION_FLAG(root));
  runDailySummary({ root, now: '2026-09-19T20:00:00.000Z', send });
  assert.equal(send.calls.length, 2, 'lifted: a quiet day pages nobody again');
});

// A bounded ticket whose record escalated with the named reason after its ready.
function failedBoundedTicket(root) {
  fs.mkdirSync(path.join(root, 'state', 'flags'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'flags', 'bounded-authority-endzone'), '');
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${JSON.stringify({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', issue: 7, at: hoursAgo(30), actor: 'principal', bodyHash: 'h7' })}\n`);
  workState.createRecord({ root, id: 'endzone:issue-7', tenant: 'endzone', issue: 7, state: 'implementing', github: { issueNumber: 7, prNumber: 1007 }, actor: 'test', idempotencyKey: 'c-7', now: hoursAgo(26) });
  workState.transitionRecord({ root, id: 'endzone:issue-7', to: 'escalated', expectedRevision: 1, evidence: 'wake:decision-needed; the criteria contradict each other', reason: 'criteria-defect', idempotencyKey: 'esc-7', actor: 'pl-endzone', now: hoursAgo(20) });
}

test('#211: the daily run scans for suspension evidence first, so the morning page shows a suspension the scan just wrote', () => {
  const root = rootDir();
  failedBoundedTicket(root);
  const send = sender();
  const dry = runDailySummary({ root, now: NOW, send, dryRun: true, loadTenantIssues: () => [] });
  assert.ok(!fs.existsSync(SUSPENSION_FLAG(root)), 'a dry run writes no flag');
  assert.equal(dry.boundedScan, undefined);
  const result = runDailySummary({ root, now: NOW, send, loadTenantIssues: () => [] });
  assert.ok(fs.existsSync(SUSPENSION_FLAG(root)));
  assert.equal(result.boundedScan[0].wrote, true);
  assert.equal(send.calls.length, 1);
  assert.match(send.calls[0].body, /^Bounded authority is suspended for endzone/);
});

test('#211: a failed GitHub read in the daily scan falls back to the local evidence and never stops the summary', () => {
  const root = rootDir();
  failedBoundedTicket(root);
  seedDecision(root, { issue: 5, to: 'hold', enteredAt: hoursAgo(1) });
  const send = sender();
  const result = runDailySummary({ root, now: NOW, send, loadTenantIssues: () => { throw new Error('HTTP 502'); } });
  assert.equal(result.boundedScan[0].issuesError, 'HTTP 502');
  assert.ok(fs.existsSync(SUSPENSION_FLAG(root)), 'the local evidence still suspended it');
  assert.match(send.calls[0].body, /suspended for endzone[\s\S]*#5 hold 1h/);
  const corrupt = rootDir();
  failedBoundedTicket(corrupt);
  fs.appendFileSync(path.join(corrupt, 'state', 'triage', 'endzone.jsonl'), 'not json\n{"kind":"x"}\n');
  seedDecision(corrupt, { issue: 6, to: 'hold', enteredAt: hoursAgo(1) });
  const survived = runDailySummary({ root: corrupt, now: NOW, send: sender(), loadTenantIssues: () => [] });
  assert.equal(survived.sent, true, 'an unreadable ledger fails the scan, not the summary');
  assert.ok(survived.boundedScan[0].error);
});

// Spec fleet #193 (#209): the 08:00 page lists a bounded ready still inside its Veto window,
// which is why a ready made overnight waits until 09:00 Central.
test('#209: the summary lists a bounded ready while its Veto window is open, alone on a quiet day, and not after', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  // 2026-09-17T05:00Z is 00:00 CDT: an overnight ready, open until 09:00 CDT (14:00Z).
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${JSON.stringify({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', issue: 7, at: '2026-09-17T05:00:00.000Z', actor: 'principal', bodyHash: 'h' })}\n`);
  const eight = buildSummary({ root, now: '2026-09-17T13:00:00.000Z' });
  assert.equal(eight.windowed, 1);
  assert.match(eight.body, /^Bounded ready in its Veto window: endzone #7, readied 2026-09-17 00:00 Central, assignable from 2026-09-17 09:00 Central/);
  assert.equal(buildSummary({ root, now: '2026-09-17T14:00:00.000Z' }), null, 'the window is closed at 09:00 Central');
  const vetoed = rootDir();
  fs.mkdirSync(path.join(vetoed, 'state', 'triage'), { recursive: true });
  fs.writeFileSync(path.join(vetoed, 'state', 'triage', 'endzone.jsonl'), `${JSON.stringify({ kind: 'bounded-ready', issue: 7, at: '2026-09-17T05:00:00.000Z' })}\n${JSON.stringify({ kind: 'veto', issue: 7, at: '2026-09-17T06:00:00.000Z' })}\n`);
  assert.equal(buildSummary({ root: vetoed, now: '2026-09-17T13:00:00.000Z' }), null, 'a vetoed ready is not listed');
});

// ADR 0017: the Arbiter section. Endorsements reach the owner only here, but Arbiter activity alone does not
// page: it rides the next summary that sends. A standing suspension is a decision only he can make, so it pages;
// an escalation lists its class and question.
test('ADR 0017: the summary reports the Arbiter\'s last 24 hours, each escalation, and a standing suspension', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  const row = (kind, issue, at, extra = {}) => JSON.stringify({ schemaVersion: 1, kind, tenant: 'endzone', issue, at, actor: 'arbiter', bodyHash: 'h', commentUrl: 'https://x/1', ...extra });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), [
    row('endorsed', 1, hoursAgo(2)),
    row('endorsed', 2, hoursAgo(5)),
    row('endorsed-with-edits', 3, hoursAgo(6), { edits: 'tier haiku' }),
    row('returned', 4, hoursAgo(7), { reasons: '1. no' }),
    row('escalated', 5, hoursAgo(8), { reason: 'money', question: 'Buy the\n  plan?' }),
    row('endorsed', 6, hoursAgo(30)),   // older than 24 h: not counted
  ].join('\n') + '\n');
  // Activity alone is content, never a page: a quiet day stays quiet.
  assert.equal(buildSummary({ root, now: NOW }), null, 'Arbiter activity alone does not page');
  const idle = sender();
  const quietRun = runDailySummary({ root, now: NOW, send: idle });
  assert.deepEqual([quietRun.sent, quietRun.attempted, idle.calls.length], [false, false, 0]);
  // On a day something else pages, the section rides along.
  seedDecision(root, { issue: 9, to: 'hold', enteredAt: hoursAgo(1) });
  const summary = buildSummary({ root, now: NOW });
  assert.equal(summary.arbiter, 2, 'the tenant line and the escalation line');
  assert.match(summary.body, /^Arbiter endzone, last 24 h: 2 endorsed, 1 endorsed with edits, 1 returned, 1 escalated\.\nArbiter escalated endzone #5 \(money\): Buy the plan\?\n#9 hold 1h$/);
  const send = sender();
  const result = runDailySummary({ root, now: NOW, send });
  assert.equal(result.sent, true);
  assert.match(send.calls[0].body, /Arbiter endzone, last 24 h[\s\S]*#9 hold 1h/);
  assert.equal(result.arbiterScan, undefined, 'a null scan reports nothing');

  // The suspension flag stands until Cory removes it: it is a decision only he can make, so it pages on its own.
  const quiet = rootDir();
  assert.equal(buildSummary({ root: quiet, now: NOW }), null, 'no Arbiter activity and no flag: a quiet day');
  fs.mkdirSync(path.join(quiet, 'state', 'flags'), { recursive: true });
  fs.writeFileSync(path.join(quiet, 'state', 'flags', 'arbiter-suspended-endzone'), '');
  assert.match(buildSummary({ root: quiet, now: NOW }).body, /^Arbiter endzone, last 24 h: 0 endorsed, 0 endorsed with edits, 0 returned, 0 escalated\.\nArbiter is suspended for endzone:.*arbiter-suspended-endzone lifts it\.$/);

  // PR C's scan is called per tenant when present (injected here), and its failure never stops the summary.
  const scanned = [];
  const withScan = runDailySummary({ root: quiet, now: NOW, send: sender(), arbiterScan: ({ tenant }) => { scanned.push(tenant); return { suspended: true }; } });
  assert.deepEqual(scanned, ['endzone']);
  assert.deepEqual(withScan.arbiterScan, [{ tenant: 'endzone', result: { suspended: true } }]);
  const failing = runDailySummary({ root: quiet, now: NOW, send: sender(), arbiterScan: () => { throw new Error('boom\nsecond line'); } });
  assert.equal(failing.sent, true);
  assert.deepEqual(failing.arbiterScan, [{ tenant: 'endzone', error: 'boom' }]);
});

// ADR 0017 (review): the Arbiter section covers activity since the last summary that was SENT, so activity on a
// quiet day (which does not page) appears in the next summary that does.
test('ADR 0017: the Arbiter section runs from the last sent summary, not a fixed 24 hours', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  const row = (kind, issue, at) => JSON.stringify({ schemaVersion: 1, kind, tenant: 'endzone', issue, at, actor: 'arbiter', bodyHash: 'h', commentUrl: 'https://x/1' });
  // A summary sent 3 days ago; an Endorsement 2 days ago (quiet day, nothing paged), one 5 days ago (already reported).
  fs.mkdirSync(path.join(root, 'state', 'notify'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'notify', 'daily-summary.json'), JSON.stringify({ lastSentAt: hoursAgo(72) }));
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), [row('endorsed', 1, hoursAgo(120)), row('endorsed', 2, hoursAgo(48))].join('\n') + '\n');
  assert.equal(runDailySummary({ root, now: NOW, send: sender() }).attempted, false, 'activity alone sends nothing');
  assert.equal(JSON.parse(fs.readFileSync(path.join(root, 'state', 'notify', 'daily-summary.json'), 'utf8')).lastSentAt, hoursAgo(72), 'nothing sent: the marker stands');
  seedDecision(root, { issue: 9, to: 'hold', enteredAt: hoursAgo(1) });
  const send = sender();
  assert.equal(runDailySummary({ root, now: NOW, send }).sent, true);
  assert.match(send.calls[0].body, /^Arbiter endzone, since the last summary: 1 endorsed, 0 endorsed with edits, 0 returned, 0 escalated./);
  assert.equal(JSON.parse(fs.readFileSync(path.join(root, 'state', 'notify', 'daily-summary.json'), 'utf8')).lastSentAt, NOW, 'a sent summary moves the marker');
  // The next day's summary does not repeat it.
  const later = new Date(new Date(NOW).getTime() + 86400000).toISOString();
  const next = sender();
  runDailySummary({ root, now: later, send: next });
  assert.doesNotMatch(next.calls[0].body, /Arbiter endzone/);
});

// Spec fleet #194 (WS5, #299): the summary carries what the dispatcher's digest did, plus pending
// proposals and open waits. Proposals and waits are Cory's to answer, so each alone sends; counts never do.
function seedToState(root, { issue, hops, enteredAt, tenant = 'endzone' }) {
  const id = `${tenant}:issue-${issue}`;
  workState.createRecord({ root, id, tenant, issue, state: 'implementing', github: { issueNumber: issue, prNumber: issue + 1000 }, actor: 'test', idempotencyKey: `c-${issue}`, now: minutesBefore(enteredAt, hops.length + 1) });
  let revision = 1;
  hops.forEach((state, index) => {
    revision = workState.transitionRecord({ root, id, to: state, expectedRevision: revision, idempotencyKey: `t-${issue}-${state}`, actor: 'pr-watch', evidence: `to ${state}`, now: index === hops.length - 1 ? enteredAt : minutesBefore(enteredAt, hops.length - index), ...(state === 'merged' ? { testOnly: true, githubState: 'MERGED', githubMergedAt: enteredAt, githubEvidence: 'test' } : {}) }).revision;
  });
}

test('#299: a proposal with no outcome is listed oldest first and sends on a quiet day', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  const proposed = (issue, at) => JSON.stringify({ schemaVersion: 1, kind: 'proposed', tenant: 'endzone', issue, at, bodyHash: 'h', commentUrl: 'u' });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${[proposed(15, minutesAgo(20)), proposed(12, hoursAgo(3))].join('\n')}\n`);
  const send = sender();
  const result = runDailySummary({ root, now: NOW, send });
  assert.equal(result.sent, true);
  assert.equal(result.count, 0, 'count stays the number of waiting rows');
  assert.match(send.calls[0].body, /^Proposals awaiting Approval, endzone: #12 \(since 3h\), #15 \(since 20m\)$/m);
  // ADR 0017: while the Arbiter is live only a proposal it escalated waits on Cory.
  fs.mkdirSync(path.join(root, 'state', 'flags'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'flags', 'arbiter-live'), 'on');
  fs.appendFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${JSON.stringify({ schemaVersion: 1, kind: 'escalated', tenant: 'endzone', issue: 12, at: hoursAgo(2), reason: 'money', question: 'which?' })}\n`);
  const live = buildSummary({ root, now: NOW });
  assert.match(live.body, /^Proposals awaiting your ruling, endzone: #12 \(since 3h\)$/m, 'only the escalated proposal is listed while the Arbiter is live');
  fs.unlinkSync(path.join(root, 'state', 'flags', 'arbiter-live'));
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${Array.from({ length: 12 }, (_, i) => proposed(100 + i, hoursAgo(12 - i))).join('\n')}\n`);
  assert.match(buildSummary({ root, now: NOW }).body, /^Proposals awaiting Approval, endzone: #100 \(since 12h\), .* and 2 more$/m, 'the line names at most ten issues');
});

// #451: a proposal on an issue the Watchdog's last open-issue read no longer shows, and proposed before that read, is closed and
// not listed; one proposed after the read stays. A missing shadow file, or an errored tenant entry, lists everything as before.
test('#451: a proposal on an issue closed before the Watchdog\'s last read is not listed; a missing or errored read lists it', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  const proposed = (issue, at) => JSON.stringify({ schemaVersion: 1, kind: 'proposed', tenant: 'endzone', issue, at, bodyHash: 'h', commentUrl: 'u' });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${[proposed(12, hoursAgo(3)), proposed(15, hoursAgo(3)), proposed(16, minutesAgo(5))].join('\n')}\n`);
  const shadow = path.join(root, 'state', 'watchdog', 'triage-frontier.json');
  fs.mkdirSync(path.dirname(shadow), { recursive: true });
  fs.writeFileSync(shadow, JSON.stringify({ at: hoursAgo(1), tenants: [{ tenant: 'endzone', skipped: [{ number: 12, reason: 'awaiting approval' }], eligible: [] }] }));
  assert.match(buildSummary({ root, now: NOW }).body, /^Proposals awaiting Approval, endzone: #12 \(since 3h\), #16 \(since 5m\)$/m, 'issue 15 is closed and not listed; 16 opened after the read stays');
  fs.writeFileSync(shadow, JSON.stringify({ at: hoursAgo(1), tenants: [{ tenant: 'endzone', error: 'triage.js timed out' }] }));
  assert.match(buildSummary({ root, now: NOW }).body, /#15 \(since 3h\)/, 'an errored read lists everything');
  fs.unlinkSync(shadow);
  assert.match(buildSummary({ root, now: NOW }).body, /#12 \(since 3h\).*#15 \(since 3h\).*#16 \(since 5m\)/, 'no read lists everything');
});

test('#299: a human-wait condition with its paged detail sends one "Waiting on you" line; a missing paged entry costs the detail only', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'watchdog'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'watchdog', 'last-run.json'), JSON.stringify({ at: NOW, mode: 'tick', conditions: ['human-wait:pl-endzone', 'human-wait:pl-other', 'stalled:x'] }));
  fs.writeFileSync(path.join(root, 'state', 'watchdog', 'paged.json'), JSON.stringify({ 'human-wait:pl-endzone': { firstSeen: hoursAgo(2), lastSeen: NOW, detail: 'pl-endzone asked which branch to cut', deliveredAt: NOW } }));
  const send = sender();
  assert.equal(runDailySummary({ root, now: NOW, send }).sent, true);
  const lines = send.calls[0].body.split('\n');
  assert.deepEqual(lines, ['Waiting on you: pl-endzone (2h): pl-endzone asked which branch to cut', 'Waiting on you: pl-other (unknown): no detail recorded']);
  const empty = rootDir();
  fs.mkdirSync(path.join(empty, 'state', 'watchdog'), { recursive: true });
  fs.writeFileSync(path.join(empty, 'state', 'watchdog', 'last-run.json'), 'not json');
  assert.equal(buildSummary({ root: empty, now: NOW }), null, 'a torn watchdog file costs the line, never the summary');
});

test('#299: per-tenant in-flight and merged-in-24h counts ride the page but never send a quiet day', () => {
  const root = rootDir();
  seedToState(root, { issue: 21, hops: ['pr-open', 'ci-wait', 'review'], enteredAt: hoursAgo(5) });
  // A merged record moves on to retired within minutes; it still counts as merged in the last 24 h.
  seedToState(root, { issue: 22, hops: ['pr-open', 'ci-wait', 'review', 'merged', 'retiring', 'retired'], enteredAt: hoursAgo(2) });
  seedToState(root, { issue: 23, hops: ['pr-open', 'ci-wait', 'review', 'merged'], enteredAt: hoursAgo(30) });
  assert.equal(buildSummary({ root, now: NOW }), null, 'counts alone send nothing');
  seedDecision(root, { issue: 9, to: 'hold', enteredAt: hoursAgo(1) });
  const summary = buildSummary({ root, now: NOW });
  assert.equal(summary.count, 1);
  assert.match(summary.body, /^endzone: 1 in flight, 1 merged in the last 24 h$/m);
});

// fleet #471 (QA ruling 7): while the Arbiter is suspended for a tenant it posts no verdict, so every open proposal with no
// outcome waits for the owner's Approved. The live triage line lists only escalated proposals, so the summary names these.
test('QA ruling 7: while the Arbiter is suspended for a tenant, its open proposals with no outcome are listed oldest first as waiting for the owner\'s Approved', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  fs.mkdirSync(path.join(root, 'state', 'flags'), { recursive: true });
  const proposed = (issue, at) => JSON.stringify({ schemaVersion: 1, kind: 'proposed', tenant: 'endzone', issue, at, bodyHash: 'h', commentUrl: 'u' });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${[proposed(3467, hoursAgo(5)), proposed(3464, hoursAgo(9)), proposed(3470, minutesAgo(40))].join('\n')}\n`);
  fs.writeFileSync(path.join(root, 'state', 'flags', 'arbiter-live'), 'on');
  fs.writeFileSync(path.join(root, 'state', 'flags', 'arbiter-suspended-endzone'), '');
  assert.match(buildSummary({ root, now: NOW }).body, /^The Arbiter is suspended for endzone: it posts no verdict, so these 3 open proposal\(s\) wait for the owner's Approved, oldest first: #3464 \(since 9h\), #3467 \(since 5h\), #3470 \(since 40m\)$/m);
});

test('QA ruling 7: suspended with no open proposal waiting, the line is omitted, as the other proposal lines are when empty', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  fs.mkdirSync(path.join(root, 'state', 'flags'), { recursive: true });
  // Issue 12 is escalated (its outcome is recorded): it is listed as awaiting Cory's ruling, not as waiting for an Approval.
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${[JSON.stringify({ schemaVersion: 1, kind: 'proposed', tenant: 'endzone', issue: 12, at: hoursAgo(3), bodyHash: 'h', commentUrl: 'u' }), JSON.stringify({ schemaVersion: 1, kind: 'escalated', tenant: 'endzone', issue: 12, at: hoursAgo(2), reason: 'money', question: 'which?', bodyHash: 'h', commentUrl: 'u' })].join('\n')}\n`);
  fs.writeFileSync(path.join(root, 'state', 'flags', 'arbiter-live'), 'on');
  fs.writeFileSync(path.join(root, 'state', 'flags', 'arbiter-suspended-endzone'), '');
  const body = buildSummary({ root, now: NOW }).body;
  assert.doesNotMatch(body, /wait for the owner's Approved/, 'no line when none waits');
  assert.match(body, /^Proposals awaiting your ruling, endzone: #12 \(since 3h\)$/m, 'the escalated proposal is still listed for Cory');
});

test('QA ruling 7: with the Arbiter not suspended, the summary is unchanged byte for byte', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  const proposed = (issue, at) => JSON.stringify({ schemaVersion: 1, kind: 'proposed', tenant: 'endzone', issue, at, bodyHash: 'h', commentUrl: 'u' });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), `${[proposed(15, minutesAgo(20)), proposed(12, hoursAgo(3))].join('\n')}\n`);
  assert.equal(buildSummary({ root, now: NOW }).body, 'Proposals awaiting Approval, endzone: #12 (since 3h), #15 (since 20m)');
});
