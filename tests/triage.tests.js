'use strict';
// ADR 0011: the Principal's frontier is computed from GitHub facts, the outbox and
// the triage ledger; the ledger is append-only and typed; the projection yields the
// graduation metric. Fail closed on an unset owner, an unreadable GitHub, a typo'd flag.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { makeTempDir } = require('./temp-dir');
const { execFileSync } = require('node:child_process');
const test = require('node:test');

const triage = require('../bin/triage');
const { selectTriageFrontier, recordEntry, projectTriage, readLedger, cli, computeFrontier, DEFAULT_CONFIG, TRIAGE_FLAGS } = triage;

const OWNER = 'cory-owner';
const FLEET = 'fleet-bot';
const NOW = '2026-09-12T12:00:00.000Z';

function rootDir({ ownerLogin = OWNER } = {}) {
  const root = makeTempDir('fleet-triage-');
  fs.mkdirSync(path.join(root, 'tenants'), { recursive: true });
  fs.mkdirSync(path.join(root, 'config'), { recursive: true });
  fs.mkdirSync(path.join(root, 'state', 'watch'), { recursive: true });
  const tenant = { name: 'endzone', github: 'owner/repo', readyLabel: 'ready-for-agent', fleetIdentity: FLEET, escalationLabel: 'fleet-escalation' };
  if (ownerLogin) tenant.ownerLogin = ownerLogin;
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify(tenant));
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ triage: { maxProposalsPerTurn: 2 } }));
  return root;
}

function issue(number, { labels = [], assignees = [], comments = [], body = `Body of #${number}`, createdAt = `2026-09-0${Math.min(9, number % 9 + 1)}T00:00:00.000Z`, lastEditedAt, openSubIssues = 0 } = {}) {
  return {
    number, title: `Issue ${number}`, url: `https://github.com/owner/repo/issues/${number}`, body, createdAt, lastEditedAt: lastEditedAt || createdAt,
    labels, assignees, comments, subIssues: Array.from({ length: openSubIssues }, (_, index) => ({ number: 900 + index, state: 'OPEN' })),
  };
}

function comment(author, body, createdAt, id = `${author}-${createdAt}`) {
  return { id, url: `https://github.com/owner/repo/issues/1#issuecomment-${id}`, author, body, createdAt };
}

function frontier(issues, extra = {}) {
  return selectTriageFrontier({ issues, ownerLogin: OWNER, readyLabel: 'ready-for-agent', config: { ...DEFAULT_CONFIG, maxProposalsPerTurn: 2 }, tenant: 'endzone', now: NOW, ...extra });
}

test('unrouted and triage-labelled issues are tickets; routed, spec-parent, owner-assigned and held ones are skipped, oldest first', () => {
  const held = new Map([[7, 'skip file: parked']]);
  const result = frontier([
    issue(3, { createdAt: '2026-09-03T00:00:00.000Z' }),
    issue(1, { labels: ['needs-triage'], createdAt: '2026-09-01T00:00:00.000Z' }),
    issue(2, { labels: ['question', 'bug'], createdAt: '2026-09-02T00:00:00.000Z' }),
    issue(4, { labels: ['ready-for-agent'] }),
    issue(5, { labels: ['ready-for-human', 'question'] }),
    issue(6, { labels: ['spec'] }),
    issue(7, { labels: ['bug'] }),
    issue(8, { assignees: [OWNER] }),
    issue(9, { openSubIssues: 2 }),
    issue(10, { labels: ['bug', 'enhancement'], createdAt: '2026-09-10T00:00:00.000Z' }),
  ], { held });
  assert.deepEqual(result.eligible.map((entry) => entry.number), [1, 2, 3, 10]);
  assert.ok(result.eligible.every((entry) => entry.kind === 'ticket'));
  assert.equal(result.eligible[0].reason, 'labelled needs-triage');
  assert.equal(result.eligible[2].reason, 'unrouted');
  assert.deepEqual(result.proposeNow, [1, 2], 'the per-turn cap comes from config');
  const skippedReasons = Object.fromEntries(result.skipped.map((entry) => [entry.number, entry.reason]));
  assert.match(skippedReasons[4], /routed/);
  assert.match(skippedReasons[5], /routed/);
  assert.match(skippedReasons[6], /routed/);
  assert.match(skippedReasons[7], /held/);
  assert.match(skippedReasons[8], /assigned to the owner/);
  assert.match(skippedReasons[9], /spec parent/);
  assert.equal(result.counts.tickets, 4);
});

// fleet #260: the assignment planner was blind to the spec label; the Principal's frontier is not.
// A spec with no sub-issues, and one carrying any other label beside it, is routed, never a ticket.
test('a spec-labelled issue is routed even with no sub-issues and with other labels beside it (fleet #260)', () => {
  const result = frontier([
    issue(30, { labels: ['spec'] }),
    issue(31, { labels: ['spec', 'bug'] }),
    issue(32, { labels: ['spec', 'needs-triage'] }),
  ]);
  assert.deepEqual(result.eligible, []);
  for (const entry of result.skipped) assert.match(entry.reason, /routed/);
  assert.equal(result.skipped.length, 3);
});

// fleet#55: every fleet session posts under the tenant's ownerLogin, so "the owner has
// the newest comment" was true of every fleet comment and could not mean "Cory is in
// conversation". Two companion tickets left the frontier on the strength of the lead's
// own cross-link comments, with no releasing event. Authorship never decides; structure
// does: an Approval and a re-proposal ask are comments no fleet role may write (the
// guard hook refuses both), so they are the owner's by construction.
test('fleet#55: a newest comment under the owner login keeps the issue on the frontier; nothing infers a conversation from authorship', () => {
  const crossLinked = frontier([issue(1298, { labels: ['needs-triage'], comments: [comment(OWNER, 'Companion: #1299.', '2026-09-12T17:01:05.000Z')] })]);
  assert.equal(crossLinked.eligible.length, 1);
  assert.deepEqual(crossLinked.skipped, []);
  const replied = frontier([issue(2, { labels: ['question'], comments: [comment('someone', 'why?', '2026-09-02T00:00:00.000Z'), comment(OWNER, 'because', '2026-09-03T00:00:00.000Z')] })]);
  assert.equal(replied.eligible.length, 1, 'a reply under the owner login is not a reason to drop a triage item');
  assert.ok(!JSON.stringify(replied.skipped).includes('conversation'));
});

test('fleet#55: a re-proposal ask is a comment that BEGINS "Re-propose"; the word mid-body from the owner login is not one', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 3, bodyHash: triage.normalizeIssue(issue(3)).bodyHash, commentUrl: 'https://github.com/owner/repo/issues/3#issuecomment-1', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  const entries = readLedger(root, 'endzone');
  const midBody = frontier([issue(3, { labels: ['needs-triage', 'triage-proposed'], comments: [comment(OWNER, 'The lead will re-propose the scope on #4 once #3 lands.', '2026-09-11T00:00:00.000Z')] })], { entries });
  assert.equal(midBody.eligible.length, 0);
  assert.match(midBody.skipped[0].reason, /awaiting approval/);
  const asked = frontier([issue(3, { labels: ['needs-triage', 'triage-proposed'], comments: [comment(OWNER, 'Re-propose: the caption is out of scope now.', '2026-09-11T00:00:00.000Z')] })], { entries });
  assert.equal(asked.eligible.length, 1);
  assert.equal(asked.eligible[0].kind, 'reproposal');
  assert.match(asked.eligible[0].reason, /asked for a new proposal/);
  const other = frontier([issue(3, { labels: ['needs-triage', 'triage-proposed'], comments: [comment('someone', 'Re-propose please', '2026-09-11T00:00:00.000Z')] })], { entries });
  assert.equal(other.eligible.length, 0, 'an ask from another account is not the owner\'s');
});

test('the marker waits unless the body changed or the owner asks again; a marker with no ledger record is left alone', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'hash-a', commentUrl: 'https://x/1', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  const entries = readLedger(root, 'endzone');
  const waiting = frontier([{ ...issue(1, { labels: ['needs-triage', 'triage-proposed'] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(waiting.eligible.length, 0);
  assert.match(waiting.skipped[0].reason, /awaiting approval/);
  const changed = frontier([{ ...issue(1, { labels: ['needs-triage', 'triage-proposed'] }), bodyHash: 'hash-b' }], { entries });
  assert.equal(changed.eligible[0].kind, 'reproposal');
  assert.match(changed.eligible[0].reason, /body changed/);
  const asked = frontier([{ ...issue(1, { labels: ['triage-proposed'], comments: [comment(OWNER, 'Re-propose with the new constraint.', '2026-09-11T00:00:00.000Z')] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(asked.eligible[0].kind, 'reproposal');
  assert.match(asked.eligible[0].reason, /owner asked/);
  const orphan = frontier([issue(2, { labels: ['triage-proposed'] })], { entries });
  assert.equal(orphan.eligible.length, 0);
  assert.match(orphan.skipped[0].reason, /no ledger record/);
});

test('an Approved comment from the owner after the proposal is an approval; the same word from the fleet identity or before the proposal is not', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'hash-a', commentUrl: 'https://x/1', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  const entries = readLedger(root, 'endzone');
  const base = { labels: ['triage-proposed'] };
  const byFleet = frontier([{ ...issue(1, { ...base, comments: [comment(FLEET, 'Approved', '2026-09-11T00:00:00.000Z')] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(byFleet.counts.approvals, 0, 'the fleet identity cannot approve');
  const early = frontier([{ ...issue(1, { ...base, comments: [comment(OWNER, 'Approved', '2026-09-09T00:00:00.000Z')] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(early.counts.approvals, 0, 'an approval older than the proposal does not count');
  const chatter = frontier([{ ...issue(1, { ...base, comments: [comment(OWNER, 'Not approved, rethink the scope', '2026-09-11T00:00:00.000Z')] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(chatter.counts.approvals, 0, 'a reply that is not Approved is a conversation');
  const approved = frontier([{ ...issue(1, { ...base, comments: [comment(OWNER, 'Approved', '2026-09-11T00:00:00.000Z')] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(approved.eligible[0].kind, 'approval');
  assert.equal(approved.eligible[0].withEdits, false);
  const edits = frontier([{ ...issue(1, { ...base, comments: [comment(OWNER, 'Approved with: tier sonnet, blocked_by #99', '2026-09-11T00:00:00.000Z')] }), bodyHash: 'hash-a' }], { entries });
  assert.equal(edits.eligible[0].withEdits, true);
  assert.equal(edits.eligible[0].by, OWNER);
});

// #451: an approval item says whether the issue body changed after the proposal, so the Principal restates against the body it will assign.
test('#451: an approval item carries bodyChanged, false at the proposal\'s body and true once it has changed, for a live Approval and for an expired claim', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'hash-a', commentUrl: 'https://x/1', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 2, bodyHash: 'hash-c', commentUrl: 'https://x/2', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 2, by: OWNER, actor: 'finalize-script', now: '2026-09-11T00:00:00.000Z' });
  const entries = readLedger(root, 'endzone');
  const approval = [comment(OWNER, 'Approved', '2026-09-11T00:00:00.000Z')];
  const same = frontier([{ ...issue(1, { labels: ['triage-proposed'], comments: approval }), bodyHash: 'hash-a' }], { entries });
  assert.equal(same.eligible[0].kind, 'approval');
  assert.equal(same.eligible[0].bodyChanged, false);
  const changed = frontier([{ ...issue(1, { labels: ['triage-proposed'], comments: approval }), bodyHash: 'hash-b' }], { entries });
  assert.equal(changed.eligible[0].kind, 'approval');
  assert.equal(changed.eligible[0].bodyChanged, true);
  const claim = frontier([{ ...issue(2, { labels: ['triage-proposed'] }), bodyHash: 'hash-z' }], { entries });
  assert.equal(claim.eligible[0].kind, 'approval');
  assert.match(claim.eligible[0].reason, /claim older than 30 minutes/);
  assert.equal(claim.eligible[0].bodyChanged, true);
});

test('decision-needed wakes are escalations only when newer than the consumed marker, newest per record, ordered after approvals and before tickets', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-05T00:00:00.000Z', now: '2026-09-05T00:00:01.000Z' });
  const entries = readLedger(root, 'endzone');
  const outbox = [
    { at: '2026-09-04T00:00:00.000Z', recordId: 'endzone:issue-601', wake: 'decision-needed', evidence: 'old' },
    { at: '2026-09-06T00:00:00.000Z', recordId: 'endzone:issue-602', wake: 'decision-needed', evidence: 'first' },
    { at: '2026-09-07T00:00:00.000Z', recordId: 'endzone:issue-602', wake: 'decision-needed', evidence: 'second' },
    { at: '2026-09-08T00:00:00.000Z', recordId: 'endzone:issue-603', wake: 'checks-settled', evidence: 'not a decision' },
    { at: '2026-09-08T00:00:00.000Z', recordId: 'other:issue-1', wake: 'decision-needed', evidence: 'another tenant' },
  ];
  const open602 = issue(602, { labels: ['ready-for-agent'], body: 'Body of #602 with a trailing newline\n' });
  const result = frontier([issue(1), open602], { entries, outbox });
  assert.deepEqual(result.eligible.map((entry) => entry.kind), ['escalation', 'ticket']);
  assert.equal(result.eligible[0].number, 602);
  assert.equal(result.eligible[0].evidence, 'second');
  // fleet#48: the escalation carries the issue's own hash, title and url; the
  // Principal copies bodyHash, never computes it. Absent issue: nulls, not undefined.
  assert.equal(result.eligible[0].bodyHash, triage.normalizeIssue(open602).bodyHash);
  assert.equal(result.eligible[0].title, 'Issue 602');
  assert.equal(result.eligible[0].url, 'https://github.com/owner/repo/issues/602');
  const absent = frontier([issue(1)], { entries, outbox }).eligible[0];
  assert.deepEqual([absent.bodyHash, absent.title, absent.url], [null, null, null]);
  assert.equal(result.consumedThrough, '2026-09-05T00:00:00.000Z');
  assert.deepEqual(result.proposeNow, [1], 'escalations do not spend the proposal cap');
});

// fleet #450: a corrupt wake outbox line is an error, not a dropped Wake; a torn final line is an unfinished append, not a wake.
test('#450: a corrupt wake outbox line fails the frontier naming the outbox, and a torn final line is read as no wake', () => {
  const root = rootDir();
  const outboxFile = path.join(root, 'state', 'watch', 'wake-outbox.jsonl');
  const wake = `${JSON.stringify({ at: '2026-09-06T00:00:00.000Z', recordId: 'endzone:issue-602', wake: 'decision-needed', evidence: 'first' })}\n`;
  fs.writeFileSync(outboxFile, `${wake}not json\n${wake}`);
  const fixture = writeFixture(root, [issue(1)]);
  assert.throws(() => computeFrontier({ root, tenant: 'endzone', fixture, now: NOW }), (error) => error.code === 'CORRUPT_WAKE_OUTBOX' && error.message.includes(outboxFile));
  fs.writeFileSync(outboxFile, `${wake}{"at":"2026-09-07`);
  assert.doesNotThrow(() => computeFrontier({ root, tenant: 'endzone', fixture, now: NOW }));
});

// fleet #450: a wake appended after a torn outbox tail is not glued onto it, so the frontier reads the new wake.
test('#450: a wake appended through the real door after a torn outbox fragment is read by the frontier, which does not throw', () => {
  const root = rootDir();
  const outboxFile = path.join(root, 'state', 'watch', 'wake-outbox.jsonl');
  fs.mkdirSync(path.dirname(outboxFile), { recursive: true });
  fs.writeFileSync(outboxFile, '{"at":"2026-09-06T00:00:00.000Z","recordId":"endzone:issue-6');
  require('../bin/work-state').appendWakeOutbox({ root, recordId: 'endzone:issue-602', revision: 1, eventSequence: 1, wake: 'decision-needed', idempotencyKey: 'k-602', evidence: 'stuck', now: '2026-09-06T00:00:00.000Z' });
  const result = computeFrontier({ root, tenant: 'endzone', fixture: writeFixture(root, [issue(602, { labels: ['ready-for-agent'] })]), now: NOW });
  assert.equal(result.eligible[0].kind, 'escalation');
  assert.equal(result.eligible[0].number, 602);
  assert.equal(result.eligible[0].evidence, 'stuck');
});

// fleet #450: an append after a torn tail reads back whole, with the new row in it (the same two cases as the exclusion ledger).
test('#450: an append after a torn triage fragment reads back whole: the fragment is cut and the new row is the last line', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-05T00:00:00.000Z', now: '2026-09-05T00:00:01.000Z' });
  const file = triage.ledgerPath(root, 'endzone');
  fs.appendFileSync(file, '{"schemaVersion":1,"tenant":"endzone","kind":"con');
  assert.equal(readLedger(root, 'endzone').length, 1, 'the torn tail is skipped by the reader');
  recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-06T00:00:00.000Z', now: '2026-09-06T00:00:01.000Z' });
  assert.deepEqual(readLedger(root, 'endzone').map((entry) => entry.through), ['2026-09-05T00:00:00.000Z', '2026-09-06T00:00:00.000Z']);
  assert.equal(fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).length, 2, 'the fragment is cut, not kept');
});

test('#450: an append after a whole triage row that lost only its newline keeps the row and starts the new one on its own line', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-05T00:00:00.000Z', now: '2026-09-05T00:00:01.000Z' });
  const file = triage.ledgerPath(root, 'endzone');
  fs.writeFileSync(file, fs.readFileSync(file, 'utf8').replace(/\n$/, ''));
  assert.deepEqual(readLedger(root, 'endzone').map((entry) => entry.through), ['2026-09-05T00:00:00.000Z'], 'the unterminated row reads as whole');
  recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-06T00:00:00.000Z', now: '2026-09-06T00:00:01.000Z' });
  assert.deepEqual(readLedger(root, 'endzone').map((entry) => entry.through), ['2026-09-05T00:00:00.000Z', '2026-09-06T00:00:00.000Z']);
});

test('the ledger is typed: proposals need hash, comment and model; outcomes need a proposal and are recorded once; finalizing needs an approval', () => {
  const root = rootDir();
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'ruled', issue: 1 }), { code: 'TRIAGE_INVALID' });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'h', model: 'fable' }), { code: 'TRIAGE_INVALID' });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 1, by: OWNER }), { code: 'TRIAGE_NO_PROPOSAL' });
  assert.equal(fs.existsSync(triage.ledgerPath(root, 'endzone')), false, 'a refused record writes nothing');
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'h', commentUrl: 'u', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'h2', commentUrl: 'u2', model: 'fable', now: '2026-09-10T01:00:00.000Z' }), { code: 'TRIAGE_PROPOSAL_OPEN' });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'finalized', issue: 1, labels: 'ready-for-agent', now: '2026-09-10T01:00:00.000Z' }), { code: 'TRIAGE_NOT_APPROVED' });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'approved-with-edits', issue: 1, by: OWNER, now: '2026-09-10T02:00:00.000Z' }), { code: 'TRIAGE_INVALID' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved-with-edits', issue: 1, by: OWNER, edits: 'tier sonnet', now: '2026-09-10T02:00:00.000Z' });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'rejected', issue: 1, by: OWNER, now: '2026-09-10T03:00:00.000Z' }), { code: "TRIAGE_ALREADY_DECIDED" });
  const finalized = recordEntry({ root, tenant: 'endzone', kind: 'finalized', issue: 1, labels: 'ready-for-agent', prUrl: 'https://github.com/owner/repo/pull/9', now: '2026-09-10T04:00:00.000Z' });
  assert.deepEqual(finalized.labels, ['ready-for-agent']);
  // fleet#49: a finalize that opened a docs PR names it, and the projection lists it for Cory's merge.
  assert.equal(finalized.prUrl, 'https://github.com/owner/repo/pull/9');
  assert.deepEqual(projectTriage({ entries: readLedger(root, 'endzone'), now: '2026-09-11T00:00:00.000Z' }).docsPrs, [{ issue: 1, prUrl: 'https://github.com/owner/repo/pull/9', since: '2026-09-10T04:00:00.000Z' }]);
  assert.deepEqual(projectTriage({ entries: readLedger(root, 'endzone'), now: '2026-10-11T00:00:00.000Z' }).docsPrs, [], 'outside the window it leaves the digest');
  // A superseded proposal reopens the issue for a new proposal.
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 2, bodyHash: 'h', commentUrl: 'u', model: 'fable', now: '2026-09-10T05:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'superseded', issue: 2, bodyHash: 'h3', now: '2026-09-10T06:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 2, bodyHash: 'h3', commentUrl: 'u3', model: 'fable', now: '2026-09-10T07:00:00.000Z' });
  assert.equal(readLedger(root, 'endzone').length, 6);
});

test('the projection reports pending, awaiting-finalize, the window ratio and the graduation gate', () => {
  const entries = [];
  let tick = 0;
  const at = (day, hour = 0) => new Date(Date.UTC(2026, 7, day, hour, 0, 0, tick += 1)).toISOString();
  for (let issueNumber = 1; issueNumber <= 32; issueNumber += 1) {
    entries.push({ kind: 'proposed', issue: issueNumber, at: at(1 + (issueNumber % 20)), bodyHash: 'h', commentUrl: 'u', model: 'fable' });
    if (issueNumber <= 29) entries.push({ kind: 'approved', issue: issueNumber, at: at(1 + (issueNumber % 20), 1), by: OWNER });
    else if (issueNumber === 30) entries.push({ kind: 'approved-with-edits', issue: issueNumber, at: at(25, 1), by: OWNER, edits: 'x' });
    else if (issueNumber === 31) entries.push({ kind: 'rejected', issue: issueNumber, at: at(25, 2), by: OWNER });
    // 32 stays pending
  }
  entries.push({ kind: 'finalized', issue: 1, at: at(26), labels: ['ready-for-agent'] });
  entries.push({ kind: 'consumed', through: '2026-08-20T00:00:00.000Z', at: at(20) });
  const projection = projectTriage({ entries, now: '2026-08-30T00:00:00.000Z', windowDays: 14 });
  assert.deepEqual(projection.pending.map((row) => row.issue), [32]);
  assert.equal(projection.awaitingFinalize.length, 29, 'approved but not finalized, minus the one finalized');
  assert.equal(projection.allTime.decided, 31);
  assert.equal(projection.allTime.unchanged, 29);
  assert.equal(projection.allTime.unchangedRatio, Number((29 / 31).toFixed(3)));
  assert.equal(projection.graduation.met, true, '31 decided over 29 days at 93.5%');
  assert.equal(projection.consumedThrough, '2026-08-20T00:00:00.000Z');
  assert.ok(projection.window.decided < projection.allTime.decided, 'the window is narrower than all time');
  const notYet = projectTriage({ entries: entries.slice(0, 10), now: '2026-08-30T00:00:00.000Z' });
  assert.equal(notYet.graduation.met, false);
});

// #451: a proposal on an issue the Watchdog's last open-issue read does not show is closed, and leaves the pending and
// awaiting-finalize counts when the proposal predates that read. One opened after the read stays. No open set: as before.
test('#451: pending and awaiting-finalize leave out a closed issue older than the read, and keep one opened after it', () => {
  const entries = [
    { kind: 'proposed', issue: 1, at: '2026-09-10T00:00:00.000Z', bodyHash: 'h', commentUrl: 'u1', model: 'fable' },
    { kind: 'proposed', issue: 2, at: '2026-09-10T00:00:00.000Z', bodyHash: 'h', commentUrl: 'u2', model: 'fable' },
    { kind: 'proposed', issue: 3, at: '2026-09-13T00:00:00.000Z', bodyHash: 'h', commentUrl: 'u3', model: 'fable' },
    { kind: 'proposed', issue: 4, at: '2026-09-10T00:00:00.000Z', bodyHash: 'h', commentUrl: 'u4', model: 'fable' },
    { kind: 'approved', issue: 4, at: '2026-09-10T01:00:00.000Z', by: OWNER },
  ];
  const openIssues = { at: '2026-09-12T00:00:00.000Z', numbers: new Set([2]) };
  const open = projectTriage({ entries, now: NOW, openIssues });
  assert.deepEqual(open.pending.map((row) => row.issue), [2, 3]);
  assert.deepEqual(open.awaitingFinalize, [], 'the approved closed issue is not awaiting finalizing');
  const counted = projectTriage({ entries, now: NOW });
  assert.deepEqual(counted.pending.map((row) => row.issue), [1, 2, 3], 'with no open set nothing is left out');
  assert.deepEqual(counted.awaitingFinalize.map((row) => row.issue), [4]);
});

// #451: the open set is the Watchdog's last read, from state/watchdog/triage-frontier.json. Every issue the frontier classified is
// open (skipped or eligible). A missing file, a missing or errored tenant entry or an unreadable file gives no open set at all.
test('#451: readOpenIssues reads the open issues of a tenant from the Watchdog shadow, and gives none when the shadow cannot say', () => {
  const root = rootDir();
  assert.equal(triage.readOpenIssues(root, 'endzone'), null, 'no file');
  const shadow = path.join(root, 'state', 'watchdog', 'triage-frontier.json');
  fs.mkdirSync(path.dirname(shadow), { recursive: true });
  const write = (body) => fs.writeFileSync(shadow, typeof body === 'string' ? body : JSON.stringify(body));
  write('{ not json');
  assert.equal(triage.readOpenIssues(root, 'endzone'), null, 'a torn file');
  write({ at: '2026-09-12T07:45:00.1234567Z', tenants: [{ tenant: 'endzone', error: 'triage.js timed out' }, { tenant: 'nidus', skipped: [], eligible: [] }] });
  assert.equal(triage.readOpenIssues(root, 'endzone'), null, 'an errored entry');
  write({ at: '2026-09-12T07:45:00.1234567Z', tenants: [{ tenant: 'endzone', premises: { ready: 1, missing: [], malformed: [] } }] });
  assert.equal(triage.readOpenIssues(root, 'endzone'), null, 'an entry with no classification');
  assert.equal(triage.readOpenIssues(root, 'missing'), null, 'no entry for the tenant');
  write({ at: '2026-09-12T07:45:00.1234567Z', tenants: [{ tenant: 'endzone', skipped: [{ number: 7, reason: 'held' }], eligible: [{ kind: 'ticket', number: 9, reason: 'unrouted' }] }] });
  const read = triage.readOpenIssues(root, 'endzone');
  assert.equal(read.at, '2026-09-12T07:45:00.123Z');
  assert.deepEqual([...read.numbers].sort((a, b) => a - b), [7, 9]);
});

// #451: readOpenIssues takes the open set from the frontier's skipped and eligible lists, so every open issue must appear in one.
test('#451: every open issue the frontier read is classified as skipped or eligible, so those numbers are the open set', () => {
  const issues = [
    issue(1, { labels: ['needs-triage'] }), issue(2, { labels: ['ready-for-agent'] }), issue(3, { labels: ['spec'] }),
    issue(4, { assignees: [OWNER] }), issue(5, { openSubIssues: 1 }), issue(6, { labels: ['triage-proposed'] }),
  ];
  const result = frontier(issues);
  assert.deepEqual([...result.eligible, ...result.skipped].map((row) => row.number).sort((a, b) => a - b), [1, 2, 3, 4, 5, 6]);
});

test('computeFrontier fails closed on an unset owner login and on an unreadable GitHub; a fixture stands in for GitHub', () => {
  const noOwner = rootDir({ ownerLogin: '' });
  assert.throws(() => computeFrontier({ root: noOwner, tenant: 'endzone', fixture: writeFixture(noOwner, [issue(1)]), now: NOW }), { code: 'TENANT_OWNER_UNSET' });
  const root = rootDir();
  assert.throws(() => computeFrontier({ root, tenant: 'endzone', now: NOW, runner: () => { const error = new Error('gh: rate limited'); error.stderr = 'API rate limit exceeded'; throw error; } }), { code: 'GITHUB_QUERY_FAILED' });
  const result = computeFrontier({ root, tenant: 'endzone', fixture: writeFixture(root, [issue(1), issue(2, { labels: ['ready-for-agent'] })]), now: NOW });
  assert.equal(result.source, 'fixture');
  assert.deepEqual(result.eligible.map((entry) => entry.number), [1]);
  assert.equal(result.ownerLogin, OWNER);
  assert.equal(result.cap, 2);
});

test('the frontier reads the skip file and active exclusions as held', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state', 'skip'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'skip', 'endzone.json'), JSON.stringify({ issues: { 2: 'parked for Cory' }, prs: {} }));
  const result = computeFrontier({ root, tenant: 'endzone', fixture: writeFixture(root, [issue(1), issue(2)]), now: NOW });
  assert.deepEqual(result.eligible.map((entry) => entry.number), [1]);
  assert.match(result.skipped.find((entry) => entry.number === 2).reason, /skip file/);
});

// fleet #450: a corrupt Frontier exclusion ledger fails the frontier and serves no ticket; it is never read as nothing excluded.
test('#450: a corrupt exclusion ledger fails the triage frontier, naming the ledger, and serves no ticket', () => {
  const root = rootDir();
  require('../bin/exclusions').addExclusion({ root, tenant: 'endzone', issue: 2, reason: 'parked', evidence: 'lead note', owner: 'cory', actor: 'test', recheck: { expiresAt: '2099-01-01T00:00:00.000Z' } });
  const ledger = path.join(root, 'state', 'exclusions', 'endzone.jsonl');
  fs.writeFileSync(ledger, `not json\n${fs.readFileSync(ledger, 'utf8')}`);
  const fixture = writeFixture(root, [issue(1), issue(2)]);
  assert.throws(() => computeFrontier({ root, tenant: 'endzone', fixture, now: NOW }), (error) => error.code === 'CORRUPT_EXCLUSION_LEDGER' && error.message.includes(ledger));
  const bin = path.join(__dirname, '..', 'bin', 'triage.js');
  let run;
  try { run = { status: 0, stdout: execFileSync(process.execPath, [bin, 'frontier', '--root', root, '--tenant', 'endzone', '--fixture', fixture, '--now', NOW], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }) }; } catch (error) { run = { status: error.status, stdout: String(error.stdout || ''), stderr: String(error.stderr || '') }; }
  assert.equal(run.status, 1);
  assert.equal(run.stdout, '', 'no frontier is printed');
  assert.ok(JSON.parse(run.stderr).message.includes(ledger), run.stderr);
});

test('the CLI refuses an unknown flag with exit 2 and a missing tenant as usage; a GitHub failure exits 1 with its code', () => {
  const root = rootDir();
  const bin = path.join(__dirname, '..', 'bin', 'triage.js');
  const run = (args) => {
    try { return { status: 0, stdout: execFileSync(process.execPath, [bin, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }) }; } catch (error) { return { status: error.status, stdout: String(error.stdout || ''), stderr: String(error.stderr || '') }; }
  };
  const typo = run(['frontier', '--root', root, '--tenant', 'endzone', '--fixtrue', 'x.json']);
  assert.equal(typo.status, 2);
  assert.match(typo.stderr, /unknown flag --fixtrue/);
  const noTenant = run(['state', '--root', root]);
  assert.equal(noTenant.status, 1);
  assert.match(noTenant.stderr, /--tenant is required/);
  const unknownCommand = run(['propose']);
  assert.equal(unknownCommand.status, 2);
  const fixture = writeFixture(root, [issue(1, { labels: ['needs-triage'] })]);
  const ok = run(['frontier', '--root', root, '--tenant', 'endzone', '--fixture', fixture, '--now', NOW]);
  assert.equal(ok.status, 0);
  const parsed = JSON.parse(ok.stdout.trim().split('\n').pop());
  assert.deepEqual(parsed.proposeNow, [1]);
  const recorded = run(['record', '--root', root, '--tenant', 'endzone', '--kind', 'proposed', '--issue', '1', '--body-hash', parsed.eligible[0].bodyHash, '--comment-url', 'https://x/1', '--model', 'fable', '--now', NOW]);
  assert.equal(recorded.status, 0, recorded.stderr);
  const state = JSON.parse(run(['state', '--root', root, '--tenant', 'endzone', '--now', NOW]).stdout.trim());
  assert.deepEqual(state.pending.map((row) => row.issue), [1]);
  assert.equal('byIssue' in state, false, 'the state command prints the summary, not the per-issue fold');
  assert.deepEqual(Object.keys(TRIAGE_FLAGS).slice(0, 5), ['frontier', 'record', 'state', 'hash', 'finalize']);
  for (const door of ['bounded-ready', 'veto', 'bounded-scan']) assert.ok(door in TRIAGE_FLAGS, door);   // #210, #211
  assert.equal(typeof cli, 'function');
});

function writeFixture(root, issues) {
  const file = path.join(root, `fixture-${Date.now()}-${Math.random().toString(16).slice(2)}.json`);
  fs.writeFileSync(file, JSON.stringify(issues));
  return file;
}

// Spec fleet #92 / #143: the frontier counts the open ready tickets whose body
// carries no `## Premises` section (and names malformed ones); the watchdog's
// shadow file carries the census to the digest.
test('#143: the frontier carries a premises census of the open ready tickets', () => {
  const sha = 'abcdef0123456789abcdef0123456789abcdef01';
  const result = frontier([
    issue(21, { labels: ['ready-for-agent'], body: 'No section here.' }),
    issue(22, { labels: ['ready-for-agent'], body: `## Premises\n\nsrc/a.js: exports a @${sha}\n` }),
    issue(23, { labels: ['ready-for-agent'], body: '## Premises\n\nnone\n' }),
    issue(24, { labels: ['ready-for-agent'], body: '## Premises\n\nhalf a premise\n' }),
    issue(25, { labels: ['needs-triage'], body: 'Not ready, not counted.' }),
  ]);
  assert.deepEqual(result.premises, { readyLabel: 'ready-for-agent', ready: 4, missing: [21], malformed: [24] });
});

// Spec fleet #92 / #145: the Principal stamps the sha it verified the premises at;
// a finalize that restates a false premise edits the body, and the ledger records
// the restated body's hash beside the proposal's.
test('#145: record --kind proposed --premises-sha stores premisesSha and refuses a malformed sha', () => {
  const root = rootDir();
  const sha = 'abcdef0123456789abcdef0123456789abcdef01';
  const base = { root, tenant: 'endzone', kind: 'proposed', bodyHash: 'hash-a', commentUrl: 'https://x/1', model: 'fable', now: '2026-09-24T00:00:00.000Z' };
  assert.throws(() => recordEntry({ ...base, issue: 1, premisesSha: 'abc12' }), (error) => error.code === 'TRIAGE_INVALID' && /premises-sha/.test(error.message));
  assert.throws(() => recordEntry({ ...base, issue: 1, premisesSha: 'not-a-sha' }), { code: 'TRIAGE_INVALID' });
  assert.equal(recordEntry({ ...base, issue: 1, premisesSha: sha.toUpperCase() }).premisesSha, sha);
  assert.equal(recordEntry({ ...base, issue: 2 }).premisesSha, undefined);
  assert.ok(TRIAGE_FLAGS.record.includes('premises-sha'));
  const viaCli = cli(['record', '--root', root, '--tenant', 'endzone', '--kind', 'proposed', '--issue', '3', '--body-hash', 'hash-c', '--comment-url', 'https://x/3', '--model', 'fable', '--premises-sha', sha.slice(0, 7), '--now', '2026-09-24T00:00:00.000Z']);
  assert.equal(viaCli.premisesSha, sha.slice(0, 7));
});

test('#145: a finalize that edits the body records the new hash; state shows both hashes and nothing is re-proposed', () => {
  const root = rootDir();
  const proposedBody = '## Premises\n\nsrc/a.js: exports a @abcdef1\n';
  const restatedBody = '## Premises\n\nsrc/a.js: exports b @1234567\n';
  const proposedHash = triage.normalizeIssue(issue(5, { body: proposedBody })).bodyHash;
  const restatedHash = triage.normalizeIssue(issue(5, { body: restatedBody })).bodyHash;
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 5, bodyHash: proposedHash, commentUrl: 'https://x/5', model: 'fable', premisesSha: '1234567', now: '2026-09-24T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 5, by: OWNER, now: '2026-09-24T01:00:00.000Z' });
  const finalized = cli(['record', '--root', root, '--tenant', 'endzone', '--kind', 'finalized', '--issue', '5', '--labels', 'ready-for-agent', '--body-hash', restatedHash, '--now', '2026-09-24T02:00:00.000Z']);
  assert.equal(finalized.bodyHash, restatedHash);
  const state = cli(['state', '--root', root, '--tenant', 'endzone', '--now', '2026-09-24T03:00:00.000Z']);
  assert.deepEqual(state.pending, []);
  assert.deepEqual(state.awaitingFinalize, []);
  assert.deepEqual(state.restated, [{ issue: 5, proposedBodyHash: proposedHash, finalizedBodyHash: restatedHash, finalizedAt: '2026-09-24T02:00:00.000Z' }]);
  const entries = readLedger(root, 'endzone');
  // Marker not yet removed, and after the ready label lands: neither is a re-proposal.
  for (const labels of [['triage-proposed'], ['ready-for-agent']]) {
    const result = frontier([issue(5, { body: restatedBody, labels })], { entries, now: '2026-09-24T03:00:00.000Z' });
    assert.deepEqual(result.eligible, [], `labels ${labels}`);
  }
});

test('a finalized issue whose body is unchanged is not re-proposed when the owner parks it under a label the frontier does not route', () => {
  // Live 2026-09-29: Endzone #1773 was finalized as ready-for-agent, then Cory swapped
  // that label for haiku-rehearsal to hold it for a rehearsal. The fresh-candidate
  // step saw an unrouted label, ignored the finalized record, and the Stop hook served
  // the Principal the same proposal 30 times.
  const root = rootDir();
  const body = '## What to build\n\nThe thing.\n';
  const hash = triage.normalizeIssue(issue(7, { body })).bodyHash;
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/7', model: 'fable', now: '2026-09-24T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 7, by: OWNER, now: '2026-09-24T01:00:00.000Z' });
  cli(['record', '--root', root, '--tenant', 'endzone', '--kind', 'finalized', '--issue', '7', '--labels', 'ready-for-agent', '--body-hash', hash, '--now', '2026-09-24T02:00:00.000Z']);
  const entries = readLedger(root, 'endzone');
  const at = { entries, now: '2026-09-24T03:00:00.000Z' };
  for (const labels of [['haiku-rehearsal'], ['bug', 'haiku-rehearsal'], []]) {
    const result = frontier([issue(7, { body, labels })], at);
    assert.deepEqual(result.eligible, [], `labels [${labels}] must not be re-proposed`);
    assert.match(result.skipped.find((row) => row.number === 7).reason, /finalized/, `labels [${labels}] must say why it was skipped`);
  }
  // What still re-opens it: a changed body, a triage label, or the owner asking again.
  assert.deepEqual(frontier([issue(7, { body: `${body}More.\n`, labels: ['haiku-rehearsal'] })], at).eligible.map((row) => row.number), [7]);
  assert.deepEqual(frontier([issue(7, { body, labels: ['needs-triage'] })], at).eligible.map((row) => row.number), [7]);
  const ask = comment(OWNER, 'Re-propose: scope moved.', '2026-09-24T02:30:00.000Z');
  assert.deepEqual(frontier([issue(7, { body, labels: ['haiku-rehearsal'], comments: [ask] })], at).eligible.map((row) => row.number), [7]);
  // Production config: the fleet has its own login, so the owner's newest comment normally reads as
  // a conversation. A Re-propose is the one such comment that still reopens a settled issue, and it
  // is a re-proposal, as it is under the marker.
  const split = frontier([issue(7, { body, labels: ['haiku-rehearsal'], comments: [ask] })], { ...at, fleetIdentity: FLEET });
  assert.deepEqual(split.eligible.map((row) => `${row.number}:${row.kind}`), ['7:reproposal']);
  const chat = comment(OWNER, 'Let us park this for now.', '2026-09-24T02:30:00.000Z');
  const parked = frontier([issue(7, { body, labels: ['haiku-rehearsal'], comments: [chat] })], { ...at, fleetIdentity: FLEET });
  assert.deepEqual(parked.eligible, [], 'any other owner comment is not an ask');
  // Never triaged at all: an unrouted label is still a fresh candidate.
  assert.deepEqual(frontier([issue(8, { labels: ['haiku-rehearsal'] })], at).eligible.map((row) => row.number), [8]);
});

test('a finalized row with no bodyHash (the finalize script) settles at the proposal hash; a restated body settles at the restated hash', () => {
  const root = rootDir();
  const body = '## What to build\n\nThe thing.\n';
  const restated = `${body}\n## Premises\n\nsrc/a.js: exports b @1234567\n`;
  const hash = triage.normalizeIssue(issue(7, { body })).bodyHash;
  const restatedHash = triage.normalizeIssue(issue(7, { body: restated })).bodyHash;
  const at = (entries) => ({ entries, now: '2026-09-24T03:00:00.000Z', fleetIdentity: FLEET });
  // Script finalize: the row carries no bodyHash, so the proposal's hash settles it.
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/7', model: 'fable', now: '2026-09-24T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 7, by: OWNER, actor: 'finalize-script', now: '2026-09-24T01:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'finalized', issue: 7, labels: 'ready-for-agent', actor: 'finalize-script', now: '2026-09-24T02:00:00.000Z' });
  const scripted = readLedger(root, 'endzone');
  assert.equal(scripted.find((entry) => entry.kind === 'finalized').bodyHash, undefined, 'the script-shaped row has no bodyHash');
  assert.deepEqual(frontier([issue(7, { body, labels: ['haiku-rehearsal'] })], at(scripted)).eligible, []);
  assert.deepEqual(frontier([issue(7, { body: restated, labels: ['haiku-rehearsal'] })], at(scripted)).eligible.map((row) => row.number), [7], 'a body that is not the proposal\'s is a change');
  // Hand finalize that restated the body: --body-hash names the body the issue now has.
  const other = rootDir();
  recordEntry({ root: other, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/7', model: 'fable', now: '2026-09-24T00:00:00.000Z' });
  recordEntry({ root: other, tenant: 'endzone', kind: 'approved', issue: 7, by: OWNER, now: '2026-09-24T01:00:00.000Z' });
  cli(['record', '--root', other, '--tenant', 'endzone', '--kind', 'finalized', '--issue', '7', '--labels', 'ready-for-agent', '--body-hash', restatedHash, '--now', '2026-09-24T02:00:00.000Z']);
  const hand = readLedger(other, 'endzone');
  assert.deepEqual(frontier([issue(7, { body: restated, labels: ['haiku-rehearsal'] })], at(hand)).eligible, []);
  assert.deepEqual(frontier([issue(7, { body, labels: ['haiku-rehearsal'] })], at(hand)).eligible.map((row) => row.number), [7], 'the pre-restatement body no longer matches');
});

test('a standing bounded ready settles the issue like a finalized row; a Veto still wins', () => {
  // bounded-ready writes no finalized row, so the same hold-label loop would follow it.
  const root = rootDir();
  const body = '## What to build\n\nThe thing.\n';
  const hash = triage.normalizeIssue(issue(7, { body })).bodyHash;
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/7', model: 'fable', now: '2026-09-24T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'bounded-ready', issue: 7, bodyHash: hash, commentUrl: 'https://x/7', fields: { paged: true }, now: '2026-09-24T00:05:00.000Z' });
  const entries = readLedger(root, 'endzone');
  const at = { entries, now: '2026-09-24T03:00:00.000Z', fleetIdentity: FLEET };
  for (const labels of [['bug', 'haiku-rehearsal'], ['haiku-rehearsal']]) {
    const result = frontier([issue(7, { body, labels })], at);
    assert.deepEqual(result.eligible, [], `labels [${labels}] must not be re-proposed`);
    assert.match(result.skipped.find((row) => row.number === 7).reason, /bounded ready/);
  }
  // No label at all is the failed label edit the repair item exists for (step 0b), not a hold.
  assert.deepEqual(frontier([issue(7, { body, labels: [] })], at).eligible.map((row) => row.kind), ['bounded-repair']);
  assert.deepEqual(frontier([issue(7, { body: `${body}More.\n`, labels: ['haiku-rehearsal'] })], at).eligible.map((row) => row.number), [7], 'a changed body reopens it');
  assert.deepEqual(frontier([issue(7, { body, labels: ['needs-triage'] })], at).eligible.map((row) => row.number), [7], 'a triage label reopens it');
  const veto = comment(OWNER, 'Veto: not like this.', '2026-09-24T00:30:00.000Z');
  assert.deepEqual(frontier([issue(7, { body, labels: ['haiku-rehearsal'], comments: [veto] })], at).eligible.map((row) => `${row.number}:${row.kind}`), ['7:veto']);
  // After the veto row is recorded the row is an open proposal again, not a settled one.
  recordEntry({ root, tenant: 'endzone', kind: 'veto', issue: 7, by: OWNER, now: '2026-09-24T00:31:00.000Z' });
  const vetoed = frontier([issue(7, { body, labels: ['haiku-rehearsal'], comments: [veto] })], { ...at, entries: readLedger(root, 'endzone') });
  assert.deepEqual(vetoed.eligible.map((row) => row.number), [], 'the vetoed proposal awaits Approval; it is not re-proposed under a hold label');
  // #263: the owner's Veto is newest above, which the conversation rule skips by itself. A fleet
  // comment after it (a lead's cross-link, a measurement) is what used to put it back as unrouted.
  const later = comment(FLEET, 'Companion: #1800.', '2026-09-24T00:45:00.000Z');
  const afterFleet = frontier([issue(7, { body, labels: ['haiku-rehearsal'], comments: [veto, later] })], { ...at, entries: readLedger(root, 'endzone') });
  assert.deepEqual(afterFleet.eligible.map((row) => row.number), [], 'a fleet comment after the Veto does not re-serve the vetoed proposal');
  assert.match(afterFleet.skipped.find((row) => row.number === 7).reason, /awaiting approval/);
});

// #263 (sibling of the #1773 loop #239 fixes for settled issues): an OPEN proposal (a ledger
// `proposed` row with no outcome) whose marker Cory swapped for a label the frontier does not route
// is still awaiting his Approval. Served as `ticket: unrouted`, the Principal's
// `record --kind proposed` is refused with TRIAGE_PROPOSAL_OPEN and the Stop hook loops.
const OPEN_BODY = '## What to build\n\nThe thing.\n';
const OPEN_AT = '2026-09-10T00:00:00.000Z';
function openProposalWorld() {
  const root = rootDir();
  const hash = triage.normalizeIssue(issue(7, { body: OPEN_BODY })).bodyHash;
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/7', model: 'fable', now: OPEN_AT });
  return { root, entries: readLedger(root, 'endzone') };
}
// What the Principal does with a frontier item, against a copy of the ledger (the real record path):
// a ticket is `record --kind proposed`; a reproposal, or an escalation carrying an openProposal (#268),
// supersedes the open proposal first, then proposes.
function principalCanRecord(world, item) {
  const copy = rootDir();
  fs.mkdirSync(path.dirname(triage.ledgerPath(copy, 'endzone')), { recursive: true });
  fs.copyFileSync(triage.ledgerPath(world.root, 'endzone'), triage.ledgerPath(copy, 'endzone'));
  const base = { root: copy, tenant: 'endzone', issue: item.number, now: '2026-09-25T00:00:00.000Z' };
  try {
    if (item.kind === 'reproposal' || item.openProposal) recordEntry({ ...base, kind: 'superseded', bodyHash: item.bodyHash });
    recordEntry({ ...base, kind: 'proposed', bodyHash: item.bodyHash, commentUrl: 'https://x/new', model: 'fable' });
    return true;
  } catch (error) {
    if (error.code === 'TRIAGE_PROPOSAL_OPEN') return false;
    throw error;
  }
}

test('#263: an open proposal whose marker became a hold label waits for Approval, whoever commented last', () => {
  const world = openProposalWorld();
  const at = { entries: world.entries, now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET };
  const veto = comment(OWNER, 'Veto: not like this.', '2026-09-11T00:00:00.000Z');
  const ownerChat = comment(OWNER, 'Let us park this behind the rehearsal.', '2026-09-11T00:00:00.000Z');
  const cross = comment(FLEET, 'Companion: #1800.', '2026-09-12T00:00:00.000Z');
  const fleetAsk = comment(FLEET, 'Re-propose: scope moved.', '2026-09-12T01:00:00.000Z');
  const cases = [
    [['haiku-rehearsal'], [veto, cross]],
    [['haiku-rehearsal'], [ownerChat, cross]],
    [['bug', 'haiku-rehearsal'], [cross]],
    [['haiku-rehearsal'], []],
    [['haiku-rehearsal'], [fleetAsk]],
    [['needs-triage'], [ownerChat, cross]],
    [[], [ownerChat, cross]],
    [['haiku-rehearsal'], [comment(OWNER, 'Re-propose: scope moved.', '2026-09-11T00:00:00.000Z'), cross]],
  ];
  for (const [labels, comments] of cases) {
    const result = frontier([issue(7, { body: OPEN_BODY, labels, comments })], at);
    const what = `labels [${labels}], comments [${comments.map((c) => `${c.author}: ${c.body.slice(0, 10)}`)}]`;
    assert.deepEqual(result.eligible, [], `${what} must not be served`);
    const reason = result.skipped.find((row) => row.number === 7).reason;
    assert.match(reason, /awaiting approval/, what);
    assert.ok(reason.includes(OPEN_AT), `${what}: the reason names the proposal time`);
    assert.match(reason, /until Cory comments Approved or Re-propose, or the body changes/, `${what}: the reason names the releasing events`);
    assert.ok(labels.every((label) => reason.includes(label)), `${what}: the reason names the labels it sits under`);
  }
  // Control: with no open proposal the same issue is a ticket, and with one open, record refuses it.
  const served = frontier([issue(7, { body: OPEN_BODY, labels: ['haiku-rehearsal'], comments: [cross] })], { ...at, entries: [] });
  assert.deepEqual(served.eligible.map((row) => row.kind), ['ticket']);
  assert.equal(principalCanRecord(world, served.eligible[0]), false, 'with the proposal open, record --kind proposed refuses it');
});

test('#263: the owner\'s Re-propose as the newest comment yields a reproposal under a hold label, and the Principal can record it', () => {
  const world = openProposalWorld();
  const at = { entries: world.entries, now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET };
  const cross = comment(FLEET, 'Companion: #1800.', '2026-09-11T00:00:00.000Z');
  const ask = comment(OWNER, 'Re-propose: scope moved.', '2026-09-12T00:00:00.000Z');
  const emitted = [];
  for (const labels of [['haiku-rehearsal'], ['bug', 'haiku-rehearsal'], ['needs-triage'], []]) {
    const result = frontier([issue(7, { body: OPEN_BODY, labels, comments: [cross, ask] })], at);
    assert.deepEqual(result.eligible.map((row) => `${row.number}:${row.kind}`), ['7:reproposal'], `labels [${labels}]`);
    assert.equal(result.eligible[0].reason, 'owner asked for a new proposal');
    emitted.push(...result.eligible);
  }
  // The same kind and shape the marked issue yields.
  const marked = frontier([issue(7, { body: OPEN_BODY, labels: ['triage-proposed'], comments: [cross, ask] })], at);
  assert.deepEqual(emitted[0], marked.eligible[0]);
  // A fleet comment after the ask buries it, as it does under the marker.
  const buried = frontier([issue(7, { body: OPEN_BODY, labels: ['haiku-rehearsal'], comments: [ask, comment(FLEET, 'Companion: #1801.', '2026-09-13T00:00:00.000Z')] })], at);
  assert.deepEqual(buried.eligible, []);
  for (const item of emitted) assert.equal(principalCanRecord(world, item), true, 'supersede then propose succeeds');
});

test('#263: a changed body reopens an unmarked open proposal as a reproposal, as it does under the marker; an unchanged body waits', () => {
  const world = openProposalWorld();
  const at = { entries: world.entries, now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET };
  const cross = comment(FLEET, 'Companion: #1800.', '2026-09-12T00:00:00.000Z');
  const changedBody = `${OPEN_BODY}More.
`;
  const marked = frontier([issue(7, { body: changedBody, labels: ['triage-proposed'], comments: [cross] })], at);
  assert.deepEqual(marked.eligible.map((row) => `${row.number}:${row.kind}`), ['7:reproposal']);
  assert.match(marked.eligible[0].reason, /body changed since the proposal/);
  for (const labels of [['haiku-rehearsal'], ['bug', 'haiku-rehearsal'], ['needs-triage'], []]) {
    const changed = frontier([issue(7, { body: changedBody, labels, comments: [cross] })], at);
    assert.deepEqual(changed.eligible, marked.eligible, `labels [${labels}]: the same item the marker path yields`);
    assert.equal(principalCanRecord(world, changed.eligible[0]), true, 'supersede then propose succeeds');
    const same = frontier([issue(7, { body: OPEN_BODY, labels, comments: [cross] })], at);
    assert.deepEqual(same.eligible, [], `labels [${labels}]: an unchanged body waits`);
  }
});

// #451: a superseded proposal with no successor is a session that died between its superseded row and its new proposal. It is
// served as a reproposal, marker or not; the Principal records its successor directly, since the superseded row already stands.
test('#451: a superseded proposal with no successor is served as a reproposal, marker or not, and its successor records directly', () => {
  const world = openProposalWorld();
  const hash = triage.normalizeIssue(issue(7, { body: OPEN_BODY })).bodyHash;
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'superseded', issue: 7, bodyHash: hash, now: '2026-09-25T00:00:00.000Z' });
  const entries = readLedger(world.root, 'endzone');
  for (const labels of [['needs-triage', 'triage-proposed'], ['triage-proposed'], ['needs-triage'], []]) {
    const served = frontier([issue(7, { body: OPEN_BODY, labels })], { entries, now: '2026-09-25T01:00:00.000Z' });
    assert.deepEqual(served.eligible.map((item) => [item.number, item.kind]), [[7, 'reproposal']], `labels [${labels}]`);
    assert.match(served.eligible[0].reason, /superseded at 2026-09-25T00:00:00.000Z with no newer proposal/);
    assert.equal(served.eligible[0].bodyHash, hash);
  }
  // A superseded issue meets the skips a ticket meets: owner-assigned, a spec parent, held under a Frontier exclusion, or paused by
  // the owner's Hold comment. None of them is served as a reproposal, marker or not.
  const guarded = [
    [{ assignees: [OWNER] }, {}, 'assigned to the owner'],
    [{ openSubIssues: 1 }, {}, 'spec parent'],
    [{}, { held: new Map([[7, 'frontier exclusion endzone:excl-7-1']]) }, 'held (frontier exclusion'],
    [{ comments: [comment(OWNER, 'Hold', '2026-09-25T00:30:00.000Z')] }, { fleetIdentity: FLEET }, 'on hold by the owner'],
  ];
  for (const [options, extra, reason] of guarded) {
    for (const labels of [[], ['triage-proposed']]) {
      const skipped = frontier([issue(7, { body: OPEN_BODY, labels, ...options })], { entries, now: '2026-09-25T01:00:00.000Z', ...extra });
      assert.deepEqual(skipped.eligible, [], `${reason} with labels [${labels}]`);
      assert.equal(skipped.skipped.length, 1, reason);
      assert.ok(skipped.skipped[0].reason.startsWith(reason), `${reason}: got "${skipped.skipped[0].reason}"`);
    }
  }
  assert.doesNotThrow(() => recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/new', model: 'fable', now: '2026-09-25T02:00:00.000Z' }), 'the successor is recorded without a second superseded row');
});

// #268: a decision-needed wake newer than the consumed marker is served as an escalation, open proposal or not
// (it is a decision the Principal must see). It carries the open proposal so the Principal supersedes it first.
const WAKE = { wake: 'decision-needed', recordId: 'endzone:issue-7', at: '2026-09-20T00:00:00.000Z', evidence: 'lead needs a ruling', reason: 'stale-premise', premise: 'src/a.js: x @abc1234' };

test('#268: an escalation on an issue with an open proposal is served carrying that proposal, under the marker or a hold label', () => {
  const world = openProposalWorld();
  const at = { entries: world.entries, now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET, outbox: [WAKE] };
  const cross = comment(FLEET, 'Companion: #1800.', '2026-09-12T00:00:00.000Z');
  const proposalHash = triage.normalizeIssue(issue(7, { body: OPEN_BODY })).bodyHash;
  for (const labels of [['triage-proposed'], ['haiku-rehearsal'], ['fleet-escalation'], ['needs-triage'], []]) {
    const result = frontier([issue(7, { body: OPEN_BODY, labels, comments: [cross] })], at);
    assert.deepEqual(result.eligible.map((row) => `${row.number}:${row.kind}`), ['7:escalation'], `labels [${labels}]`);
    assert.deepEqual(result.eligible[0].openProposal, { commentUrl: 'https://x/7', bodyHash: proposalHash, at: OPEN_AT });
    assert.equal(result.eligible[0].bodyHash, proposalHash);
    assert.equal(principalCanRecord(world, result.eligible[0]), true, 'supersede then propose succeeds');
  }
  // A changed body: the item carries the live hash and the proposal's own, so superseding uses the live one.
  const changed = frontier([issue(7, { body: `${OPEN_BODY}More.
`, labels: ['haiku-rehearsal'], comments: [cross] })], at);
  assert.notEqual(changed.eligible[0].bodyHash, changed.eligible[0].openProposal.bodyHash);
  // No open proposal: no openProposal, and record --kind proposed is accepted as it stands.
  const fresh = frontier([issue(7, { body: OPEN_BODY, labels: ['needs-triage'], comments: [cross] })], { ...at, entries: [] });
  const escalation = fresh.eligible.find((row) => row.kind === 'escalation');
  assert.equal('openProposal' in escalation, false);
  // An outcome recorded (approved, awaiting finalize) is not an open proposal either.
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 7, by: OWNER, now: '2026-09-21T00:00:00.000Z' });
  const decided = frontier([issue(7, { body: OPEN_BODY, labels: ['triage-proposed'], comments: [cross] })], { ...at, entries: readLedger(world.root, 'endzone') });
  assert.equal('openProposal' in decided.eligible.find((row) => row.kind === 'escalation'), false);
});

test('#268: an escalation the open proposal already answers is marked answered, not openProposal; the wake it never reached still carries openProposal', () => {
  const root = rootDir();
  const hash = triage.normalizeIssue(issue(7, { body: OPEN_BODY })).bodyHash;
  // Proposed after the wake (20th), recorded against it: the proposal IS the answer.
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/answer', model: 'fable', recordId: WAKE.recordId, now: '2026-09-21T00:00:00.000Z' });
  const at = { entries: readLedger(root, 'endzone'), now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET, outbox: [WAKE] };
  const cross = comment(FLEET, 'Companion: #1800.', '2026-09-22T00:00:00.000Z');
  for (const labels of [['triage-proposed'], ['haiku-rehearsal'], []]) {
    const result = frontier([issue(7, { body: OPEN_BODY, labels, comments: [cross] })], at);
    assert.deepEqual(result.eligible.map((row) => `${row.number}:${row.kind}`), ['7:escalation'], `labels [${labels}]`);
    assert.deepEqual(result.eligible[0].answered, { commentUrl: 'https://x/answer', at: '2026-09-21T00:00:00.000Z' });
    assert.equal('openProposal' in result.eligible[0], false);
  }
  // What the Principal does with an answered item: consumed through the wake, nothing else.
  recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: WAKE.at, recordId: WAKE.recordId, now: '2026-09-25T00:00:00.000Z' });
  assert.deepEqual(frontier([issue(7, { body: OPEN_BODY, labels: ['triage-proposed'], comments: [cross] })], { ...at, entries: readLedger(root, 'endzone') }).eligible, []);
  // An older proposal with the same constant recordId (the id is per issue) is not the answer to a newer wake.
  const old = rootDir();
  recordEntry({ root: old, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: hash, commentUrl: 'https://x/old', model: 'fable', recordId: WAKE.recordId, now: '2026-09-10T00:00:00.000Z' });
  const older = frontier([issue(7, { body: OPEN_BODY, labels: ['triage-proposed'] })], { ...at, entries: readLedger(old, 'endzone') });
  assert.equal(older.eligible[0].openProposal.commentUrl, 'https://x/old');
  assert.equal('answered' in older.eligible[0], false);
});

test('#268: an escalation for an issue replaces any ticket or reproposal for the same issue on the frontier', () => {
  const world = openProposalWorld();
  const at = { entries: world.entries, now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET, outbox: [WAKE] };
  const cross = comment(FLEET, 'Companion: #1800.', '2026-09-12T00:00:00.000Z');
  const ask = comment(OWNER, 'Re-propose: scope moved.', '2026-09-13T00:00:00.000Z');
  for (const [labels, body, comments] of [[['triage-proposed'], `${OPEN_BODY}More.
`, [cross]], [['haiku-rehearsal'], `${OPEN_BODY}More.
`, [cross]], [['haiku-rehearsal'], OPEN_BODY, [cross, ask]]]) {
    const result = frontier([issue(7, { body, labels, comments }), issue(8, { labels: ['needs-triage'] })], at);
    assert.deepEqual(result.eligible.map((row) => `${row.number}:${row.kind}`), ['7:escalation', '8:ticket'], `labels [${labels}]`);
    assert.deepEqual(result.proposeNow, [8], 'the dropped item does not spend the proposal cap');
    assert.equal(result.counts.tickets, 1);
    assert.equal(principalCanRecord(world, result.eligible[0]), true);
  }
});

test('#263/#268: no ticket, reproposal or escalation the frontier emits for an open-proposal issue is refused by record --kind proposed', () => {
  const world = openProposalWorld();
  const at = { entries: world.entries, now: '2026-09-25T00:00:00.000Z', fleetIdentity: FLEET };
  const singles = [comment(OWNER, 'Re-propose: again.', '2026-09-12T00:00:00.000Z'), comment(FLEET, 'note', '2026-09-12T00:00:00.000Z'), comment(OWNER, 'Veto', '2026-09-12T00:00:00.000Z')];
  for (const labels of [['haiku-rehearsal'], ['held'], ['needs-triage'], ['question'], [], ['triage-proposed']]) {
    for (const comments of [[], ...singles.map((one) => [one]), [singles[0], singles[1]], [singles[2], singles[1]]]) {
      for (const outbox of [[], [WAKE]]) {
      const result = frontier([issue(7, { body: OPEN_BODY, labels, comments })], { ...at, outbox });
      for (const item of result.eligible) {
        if (item.kind === 'approval') continue;   // an approval is recorded as an outcome, not a proposal
        assert.equal(principalCanRecord(world, item), true, `${item.kind} for labels [${labels}] comments [${comments.map((c) => c.body)}] outbox ${outbox.length}`);
      }
      }
    }
  }
});

test('#263: an exact Approved on a proposal parked under a hold label is left by the finalize script (labels) and shown to the Principal as an approval', () => {
  // Decision: no frontier change is needed. Step 1 of the frontier surfaces an owner Approved newer than
  // an open proposal before any label is read, and the finalize script refuses the issue on clause 9
  // (`labels`: the hold label itself is a blocking label for haiku-rehearsal and held; with a non-blocking
  // label the same clause fires on the missing triage-proposed marker), so the Principal, not the script,
  // finalizes it.
  for (const labels of [['haiku-rehearsal'], ['held']]) {
    const world = finalizeWorld({ each: () => ({ labels, thread: { extraComments: [comment(FLEET, 'Companion: #1800.', '2026-09-12T00:00:00.000Z')] } }) });
    const before = JSON.stringify(world.fixtureIssue());
    const result = world.finalize();
    assert.deepEqual(result.finalized, []);
    assert.equal(result.left.find((row) => row.issue === 40).reason, 'labels');
    assert.equal(JSON.stringify(world.fixtureIssue()), before, 'the script writes nothing');
    const shown = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW });
    assert.deepEqual(shown.eligible.map((row) => `${row.number}:${row.kind}`), ['40:approval'], `labels [${labels}]`);
    assert.equal(shown.eligible[0].withEdits, false);
    assert.equal(shown.eligible[0].commentUrl, approvalUrl(40));
  }
});

test('#145: hash prints the live body hash exactly as the frontier computes it', () => {
  const root = rootDir();
  const fixture = path.join(root, 'issues.json');
  const body = '## Premises' + String.fromCharCode(10) + 'none';
  fs.writeFileSync(fixture, JSON.stringify([issue(5, { body })]));
  const hashed = cli(['hash', '--root', root, '--tenant', 'endzone', '--issue', '5', '--fixture', fixture]);
  assert.equal(hashed.bodyHash, triage.normalizeIssue(issue(5, { body })).bodyHash);
  const viaGh = triage.issueBodyHash({ root, tenant: 'endzone', issue: 5, runner: (exe, args) => { assert.deepEqual(args.slice(0, 5), ['issue', 'view', '5', '-R', 'owner/repo']); return JSON.stringify({ body }); } });
  assert.equal(viaGh.bodyHash, hashed.bodyHash);
});

// Spec fleet #92 / #148: a stale-premise restatement is logged with Cory's verdict
// for a month, and a dated notice asks for the ruling on evidence.
const STALE_LINE = 'src/lib/b.js: exports 2 @0123456';

test('#148: record --kind proposed --reason stale-premise --premise stores both; any other reason is refused', () => {
  const root = rootDir();
  const base = { root, tenant: 'endzone', kind: 'proposed', bodyHash: 'hash-a', commentUrl: 'https://x/1', model: 'fable', now: '2026-09-24T00:00:00.000Z' };
  assert.throws(() => recordEntry({ ...base, issue: 1, reason: 'drift', premise: STALE_LINE }), (error) => error.code === 'TRIAGE_INVALID' && /stale-premise/.test(error.message));
  assert.throws(() => recordEntry({ ...base, issue: 1, reason: 'stale-premise' }), (error) => error.code === 'TRIAGE_INVALID' && /--premise/.test(error.message));
  assert.throws(() => recordEntry({ ...base, issue: 1, premise: STALE_LINE }), (error) => error.code === 'TRIAGE_INVALID' && /--reason/.test(error.message));
  const entry = cli(['record', '--root', root, '--tenant', 'endzone', '--kind', 'proposed', '--issue', '1', '--body-hash', 'hash-a', '--comment-url', 'https://x/1', '--model', 'fable', '--reason', 'stale-premise', '--premise', STALE_LINE, '--now', '2026-09-24T00:00:00.000Z']);
  assert.equal(entry.reason, 'stale-premise');
  assert.equal(entry.premise, STALE_LINE);
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 1, by: OWNER, reason: 'stale-premise', premise: STALE_LINE }), { code: 'TRIAGE_INVALID' });
});

test('#148: the projection lists 30 days of stale-premise restatements with verdict and age, counted by verdict', () => {
  const root = rootDir();
  const propose = (issue, at, extra = {}) => recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue, bodyHash: `h${issue}`, commentUrl: `https://x/${issue}`, model: 'fable', reason: 'stale-premise', premise: `${STALE_LINE} #${issue}`, now: at, ...extra });
  propose(1, '2026-08-01T00:00:00.000Z');   // outside the window
  propose(2, '2026-09-20T00:00:00.000Z');
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 2, by: OWNER, now: '2026-09-21T00:00:00.000Z' });
  propose(3, '2026-09-22T00:00:00.000Z');
  recordEntry({ root, tenant: 'endzone', kind: 'rejected', issue: 3, by: OWNER, now: '2026-09-22T12:00:00.000Z' });
  propose(4, '2026-09-23T12:00:00.000Z');
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 5, bodyHash: 'h5', commentUrl: 'https://x/5', model: 'fable', now: '2026-09-23T00:00:00.000Z' });   // not stale-premise
  const fold = projectTriage({ entries: readLedger(root, 'endzone'), now: '2026-09-24T00:00:00.000Z' });
  assert.deepEqual(fold.stalePremise.rows, [
    { issue: 2, premise: `${STALE_LINE} #2`, proposedAt: '2026-09-20T00:00:00.000Z', verdict: 'approved', ageDays: 4 },
    { issue: 3, premise: `${STALE_LINE} #3`, proposedAt: '2026-09-22T00:00:00.000Z', verdict: 'rejected', ageDays: 2 },
    { issue: 4, premise: `${STALE_LINE} #4`, proposedAt: '2026-09-23T12:00:00.000Z', verdict: 'pending', ageDays: 0.5 },
  ]);
  assert.deepEqual(fold.stalePremise.counts, { approved: 1, 'approved-with-edits': 0, rejected: 1, superseded: 0, endorsed: 0, 'endorsed-with-edits': 0, pending: 1 });
});

// #451: an Endorsement is a Ruling the moment it is posted (ADR 0017), so an Arbiter-endorsed stale-premise proposal is settled, not pending;
// an escalated one still waits on the owner.
test('#451: a stale-premise proposal the Arbiter endorsed is settled in the stale tally; the open one alone is pending', () => {
  const root = rootDir();
  const propose = (issue, at) => recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue, bodyHash: `h${issue}`, commentUrl: `https://x/${issue}`, model: 'fable', reason: 'stale-premise', premise: `${STALE_LINE} #${issue}`, now: at });
  propose(40, '2026-09-20T00:00:00.000Z');
  recordEntry({ root, tenant: 'endzone', kind: 'endorsed', issue: 40, bodyHash: 'h40', commentUrl: 'https://x/40', now: '2026-09-20T01:00:00.000Z' });
  propose(41, '2026-09-21T00:00:00.000Z');
  propose(42, '2026-09-22T00:00:00.000Z');
  recordEntry({ root, tenant: 'endzone', kind: 'endorsed-with-edits', issue: 42, bodyHash: 'h42', commentUrl: 'https://x/42', edits: 'tier haiku', now: '2026-09-22T01:00:00.000Z' });
  const fold = projectTriage({ entries: readLedger(root, 'endzone'), now: '2026-09-24T00:00:00.000Z' });
  assert.deepEqual(fold.stalePremise.rows.map((row) => [row.issue, row.verdict]), [[40, 'endorsed'], [41, 'pending'], [42, 'endorsed-with-edits']]);
  assert.deepEqual(fold.stalePremise.counts, { approved: 0, 'approved-with-edits': 0, rejected: 0, superseded: 0, endorsed: 1, 'endorsed-with-edits': 1, pending: 1 });
  assert.deepEqual(fold.pending.map((row) => row.issue), [41]);
  const notice = triage.runStalePremiseNotice({ root, now: '2026-10-21T00:00:00.000Z', dryRun: true });
  assert.match(notice.message.body, /3 stale-premise restatement\(s\) since 2026-09-20: 0 approved, 0 approved with edits, 0 rejected, 1 pending, 2 endorsed\./);
});

test('#148: the dated notice arms on the first stale-premise entry, pages once at 30 days with the tally, and never twice', () => {
  const root = rootDir();
  const noticeFile = path.join(root, 'state', 'triage', 'stale-premise-notice.json');
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: 'h7', commentUrl: 'https://x/7', model: 'fable', now: '2026-09-24T00:00:00.000Z' });
  assert.equal(fs.existsSync(noticeFile), false, 'an ordinary proposal arms nothing');
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 8, bodyHash: 'h8', commentUrl: 'https://x/8', model: 'fable', reason: 'stale-premise', premise: STALE_LINE, now: '2026-09-25T00:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 8, by: OWNER, now: '2026-09-25T02:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 9, bodyHash: 'h9', commentUrl: 'https://x/9', model: 'fable', reason: 'stale-premise', premise: STALE_LINE, now: '2026-10-01T00:00:00.000Z' });
  const armed = JSON.parse(fs.readFileSync(noticeFile, 'utf8'));
  assert.equal(armed.armedAt, '2026-09-25T00:00:00.000Z', 'armed by the first stale-premise entry, not re-armed by the second');
  assert.equal(armed.dueAt, '2026-10-25T00:00:00.000Z');

  const sent = [];
  const send = (message) => { sent.push(message); return { ok: true }; };
  assert.deepEqual(triage.runStalePremiseNotice({ root, now: '2026-10-24T23:59:00.000Z', send }).due, false);
  const failing = triage.runStalePremiseNotice({ root, now: '2026-10-25T08:00:00.000Z', send: () => ({ ok: false, detail: 'down' }) });
  assert.equal(failing.sent, false, 'a failed send is not a page: it stays armed');
  const fired = triage.runStalePremiseNotice({ root, now: '2026-10-26T08:00:00.000Z', send });
  assert.equal(fired.sent, true);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].kind, 'dated');
  assert.equal(sent[0].priority, 'normal');
  assert.match(sent[0].body, /rule whether stale-premise restatements may skip Approval/);
  assert.match(sent[0].body, /2 stale-premise restatement\(s\) since 2026-09-25: 1 approved, 0 approved with edits, 0 rejected, 1 pending/);
  const replay = triage.runStalePremiseNotice({ root, now: '2026-10-27T08:00:00.000Z', send });
  assert.equal(replay.sent, false);
  assert.equal(replay.firedAt, '2026-10-26T08:00:00.000Z');
  assert.equal(sent.length, 1, 'a replay never pages twice');
});

// ADR 0015 (Amendment 2026-12-29): only the owner's comment beginning Hold pauses an untriaged ticket, until his later Re-propose.
test('ADR 0015: a plain newest comment, by the fleet or the owner, keeps an untriaged ticket on the frontier', () => {
  for (const one of [comment(FLEET, 'Companion: #1401.', '2026-09-12T10:00:00.000Z'), comment(OWNER, 'QA note: the range also breaks at 320px. No need to hold.', '2026-09-12T10:00:00.000Z')]) {
    const result = frontier([issue(1400, { labels: ['needs-triage'], comments: [one] })], { fleetIdentity: FLEET });
    assert.deepEqual(result.eligible.map((item) => item.kind), ['ticket'], `${one.author}: ${one.body}`);
  }
});

test("ADR 0015: the owner's Hold pauses an untriaged ticket whatever is said after it, until his Re-propose", () => {
  const hold = comment(OWNER, 'Hold: waiting on the design.', '2026-09-12T09:00:00.000Z');
  const again = comment(OWNER, 'Re-propose', '2026-09-12T10:00:00.000Z');
  const serve = (comments) => frontier([issue(1402, { labels: ['needs-triage'], comments })], { fleetIdentity: FLEET });
  for (const [what, comments] of [
    ['Hold', [hold]],
    ['Hold, then a fleet comment', [hold, comment(FLEET, 'Companion: #1403.', '2026-09-12T10:00:00.000Z')]],
    ['Hold, then a fleet Re-propose', [hold, comment(FLEET, 'Re-propose', '2026-09-12T10:00:00.000Z')]],
    ['Hold, then a plain owner comment', [hold, comment(OWNER, 'The design lands Friday.', '2026-09-12T10:00:00.000Z')]],
    ['Hold, Re-propose, then Hold again', [hold, again, comment(OWNER, 'Hold', '2026-09-12T11:00:00.000Z')]],
  ]) {
    const result = serve(comments);
    assert.deepEqual(result.eligible, [], what);
    assert.match(result.skipped[0].reason, /on hold by the owner.*Re-propose lifts it/, what);
  }
  assert.deepEqual(serve([hold, again]).eligible.map((item) => item.number), [1402], 'Hold, then Re-propose');
  assert.deepEqual(serve([hold, again, comment(OWNER, 'Thanks.', '2026-09-12T11:00:00.000Z')]).eligible.map((item) => item.number), [1402], 'a plain comment after the Re-propose does not bring the Hold back');
});

test('ADR 0015: a fleet comment beginning Hold pauses nothing', () => {
  const result = frontier([issue(1405, { labels: ['needs-triage'], comments: [comment(FLEET, 'Hold', '2026-09-12T10:00:00.000Z')] })], { fleetIdentity: FLEET });
  assert.deepEqual(result.eligible.map((item) => item.number), [1405]);
});

test('#154: a fleet comment matching the re-propose pattern is not the owner asking again', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1404, bodyHash: triage.normalizeIssue(issue(1404)).bodyHash, commentUrl: 'https://github.com/owner/repo/issues/1404#issuecomment-1', model: 'fable', now: '2026-09-10T00:00:00.000Z' });
  const entries = readLedger(root, 'endzone');
  const fleetAsk = frontier([issue(1404, { labels: ['needs-triage', 'triage-proposed'], comments: [comment(FLEET, 'Re-propose: scope moved.', '2026-09-11T00:00:00.000Z')] })], { entries, fleetIdentity: FLEET });
  assert.equal(fleetAsk.eligible.length, 0);
  assert.match(fleetAsk.skipped[0].reason, /awaiting approval/);
  const ownerAsk = frontier([issue(1404, { labels: ['needs-triage', 'triage-proposed'], comments: [comment(OWNER, 'Re-propose: scope moved.', '2026-09-11T00:00:00.000Z')] })], { entries, fleetIdentity: FLEET });
  assert.equal(ownerAsk.eligible[0].kind, 'reproposal');
});

test('#154: the triage loader refuses a tenant whose fleetIdentity is its ownerLogin', () => {
  const root = rootDir({ ownerLogin: FLEET });
  assert.throws(() => triage.computeFrontier({ root, tenant: 'endzone', fixture: writeFixture(root, []), now: NOW }), { code: 'TENANT_IDENTITY_NOT_DISTINCT' });
});

// #207 (spec #193, scope ruled 2026-09-29 after QA): an exact `Approved` from the owner
// finalizes by script ONLY a self-contained proposal. Every clause that fails leaves the
// issue to the Principal, named in `left`. Anything qualified is an approval WITH edits.
const PROPOSAL = [
  '## Triage proposal (advisory)',
  'Classification: bug',
  'Root cause: the list drops the last row (src/list.js:12).',
  'Ruling: none needed',
  'Red-tell: tests/list.test.js "keeps the last row" is red today',
  'Repro: none',
  'Scope: lists exactly src/list.js and tests/list.test.js',
  'Premises:',
  '  src/list.js: slices one short @abcdef1 verified @abcdef2',
  'Blocked_by: none',
  'Tier: sonnet',
  'Precedent: none',
  'Open for Cory: none',
].join('\n');
const BODY = 'Body of #40\n\n## Premises\n\nsrc/list.js: slices one short @abcdef1\n';
const PROPOSED_AT = '2026-09-10T00:00:00.000Z';
const APPROVED_AT = '2026-09-11T00:00:00.000Z';
const proposalUrl = (n) => `https://github.com/owner/repo/issues/${n}#issuecomment-proposal-${n}`;
const approvalUrl = (n) => `https://github.com/owner/repo/issues/${n}#issuecomment-approval-${n}`;

// The proposal-and-approval thread of issue `number`, as GitHub would show it.
function thread(number, { approval = 'Approved', proposal = PROPOSAL, proposalEditedAt, approvalEditedAt, extraComments = [] } = {}) {
  const comments = [{ id: `proposal-${number}`, url: proposalUrl(number), author: FLEET, body: proposal, createdAt: PROPOSED_AT, lastEditedAt: proposalEditedAt }];
  if (approval !== null) comments.push({ id: `approval-${number}`, url: approvalUrl(number), author: OWNER, body: approval, createdAt: APPROVED_AT, lastEditedAt: approvalEditedAt });
  return [...comments, ...extraComments];
}

// Open proposals on issues `numbers` (default #40); per-issue options via `each(number)`.
function finalizeWorld({ numbers = [40], each = () => ({}), history, afterPropose, outbox, recordId } = {}) {
  const root = rootDir();
  if (history) history(root);
  const issues = numbers.map((number) => {
    const options = each(number);
    const body = options.body || BODY;
    recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: number, bodyHash: triage.normalizeIssue(issue(number, { body: options.proposedBody || body })).bodyHash, commentUrl: proposalUrl(number), model: 'fable', recordId: options.recordId || recordId, reason: options.reason, premise: options.premise, now: PROPOSED_AT });
    return issue(number, { body, labels: options.labels || ['needs-triage', 'triage-proposed'], comments: options.comments || thread(number, options.thread) });
  });
  if (afterPropose) afterPropose(root);
  const fixture = writeFixture(root, issues);
  if (outbox) fs.writeFileSync(path.join(root, 'state', 'watch', 'wake-outbox.jsonl'), `${outbox.map((row) => JSON.stringify(row)).join('\n')}\n`);
  const read = () => JSON.parse(fs.readFileSync(fixture, 'utf8'));
  const fixtureIssue = (number = numbers[0]) => read().find((entry) => entry.number === number);
  const finalize = (extra = {}) => triage.finalizeApprovals({ root, tenant: 'endzone', fixture, now: NOW, ...extra });
  return { root, fixture, fixtureIssue, finalize, ledger: () => readLedger(root, 'endzone') };
}

const rulingsOn = (fixtureIssue) => fixtureIssue.comments.filter((c) => /^## Ruling/.test(c.body));

// Fleet #350 (owner ruling 2026-10-30): the Tier line is retired (the lead picks effort at assign).
// A proposal with no Tier line finalizes, and a leftover Tier line is ignored, not refused.
test('fleet #350: a finalize takes a proposal with no Tier line, or a leftover one, and finalizes it', () => {
  for (const proposal of [PROPOSAL.replace('Tier: sonnet\n', ''), PROPOSAL.replace('Tier: sonnet', 'Tier: opus')]) {
    const world = finalizeWorld({ each: () => ({ thread: { approval: 'Approved', proposal } }) });
    const result = world.finalize();
    assert.deepEqual(result.left, [], 'nothing is left to the Principal over a Tier line');
    assert.deepEqual(result.finalized.map((row) => row.issue), [40]);
  }
});

test('#207: an eligible exact Approved is claimed, ruled, labelled and finalized', () => {
  const world = finalizeWorld({ each: () => ({ thread: { approval: '  Approved \n' } }) });
  const result = world.finalize();
  assert.deepEqual(result.finalized.map((row) => row.issue), [40]);
  assert.deepEqual(result.left, []);
  const after = world.fixtureIssue();
  assert.equal(rulingsOn(after).length, 1);
  const ruling = rulingsOn(after)[0].body;
  assert.equal(ruling, `## Ruling\nApproved without edits: ${approvalUrl(40)}. Finalized by script (fleet #207).\n\n${PROPOSAL.split('\n').slice(1).join('\n')}\n\nLabels: ready-for-agent, bug; triage-proposed removed.`);
  assert.deepEqual([...after.labels].sort(), ['bug', 'needs-triage', 'ready-for-agent']);
  const ledger = world.ledger();
  assert.deepEqual(ledger.slice(1).map((row) => [row.kind, row.actor]), [['approved', 'finalize-script'], ['finalized', 'finalize-script']]);
  assert.equal(ledger[1].by, OWNER);
  assert.equal(ledger[1].commentUrl, approvalUrl(40));
  assert.deepEqual(ledger[2].labels, ['ready-for-agent', 'bug']);
  assert.equal(ledger[2].bodyHash, undefined, 'the script never edits a body, so it records no body hash');
  assert.equal(projectTriage({ entries: ledger, now: NOW }).allTime.unchanged, 1);
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible, [], 'no Principal is woken for it');
  // A replay changes nothing: no second Ruling, no second ledger row.
  assert.deepEqual(world.finalize().finalized, []);
  assert.equal(rulingsOn(world.fixtureIssue()).length, 1);
  assert.equal(world.ledger().length, 3);
  // A feature is readied without the bug label.
  const feature = finalizeWorld({ each: () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: feature') } }) });
  feature.finalize();
  assert.deepEqual([...feature.fixtureIssue().labels].sort(), ['needs-triage', 'ready-for-agent']);
  assert.match(rulingsOn(feature.fixtureIssue())[0].body, /\nLabels: ready-for-agent; triage-proposed removed\.$/);
});

test('#207: a qualified approval is an approval with edits: the script leaves it and the frontier still shows it to the Principal', () => {
  for (const body of ['Approved with: tier sonnet', 'Approved, but skip the second premise', 'Approved. Also ping me first.', 'Approved!', 'Approved with']) {
    const world = finalizeWorld({ each: () => ({ thread: { approval: body } }) });
    const result = world.finalize();
    assert.deepEqual(result.finalized, [], body);
    assert.deepEqual(result.left, [{ issue: 40, reason: 'not-exact-approval' }], body);
    assert.equal(world.fixtureIssue().comments.length, 2, `${body}: nothing posted`);
    assert.equal(world.ledger().length, 1, `${body}: nothing recorded`);
    const item = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible[0];
    assert.equal(item.kind, 'approval', body);
    assert.equal(item.withEdits, true, `${body}: a qualified approval is with edits, never unchanged`);
  }
  const exact = finalizeWorld();
  assert.equal(computeFrontier({ root: exact.root, tenant: 'endzone', fixture: exact.fixture, now: NOW }).eligible[0].withEdits, false);
  assert.equal(triage.isExactApproval('Approved'), true);
  assert.equal(triage.isExactApproval('\r\napproved\r\n'), true);
  assert.equal(triage.isExactApproval('Approved, but skip X'), false);
  assert.equal(triage.isExactApproval('Not approved'), false);
});

// The footer Claude Code appends to a comment it posts for the owner, byte for byte as on Endzone-Empire #3744 (2026-12-31).
const CLAUDE_FOOTER = '\n\n\n---\n_Generated by [Claude Code](https://claude.ai/code)_';

test('an Approved followed only by the Claude Code footer is an exact approval: finalized by script and recorded approved', () => {
  const footed = `Approved${CLAUDE_FOOTER}`;
  for (const body of [footed, `${footed}\n`.replace(/\n/g, '\r\n')]) {
    const world = finalizeWorld({ each: () => ({ thread: { approval: body } }) });
    assert.equal(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible[0].withEdits, false);
    const result = world.finalize();
    assert.deepEqual(result.left, []);
    assert.deepEqual(result.finalized.map((row) => row.issue), [40]);
    assert.deepEqual(world.ledger().slice(1).map((row) => row.kind), ['approved', 'finalized']);
  }
});

test('any other text around the Claude Code footer keeps an approval with edits, left to the Principal', () => {
  for (const body of [
    `Approved, but skip X${CLAUDE_FOOTER}`,
    `Approved with: tier sonnet${CLAUDE_FOOTER}`,
    `Approved\n\nAlso ping me first.${CLAUDE_FOOTER}`,
    `Approved${CLAUDE_FOOTER}\n\nAlso ping me first.`,
    'Approved\n\n---\nSkip the second premise.',
  ]) {
    const world = finalizeWorld({ each: () => ({ thread: { approval: body } }) });
    assert.equal(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible[0].withEdits, true, body);
    const result = world.finalize();
    assert.deepEqual(result.finalized, [], body);
    assert.deepEqual(result.left, [{ issue: 40, reason: 'not-exact-approval' }], body);
  }
});

test('#207: each clause that fails leaves the issue to the Principal, named in left, with nothing posted, labelled or recorded', () => {
  const later = (createdAt, body = 'comment', author = OWNER) => ({ id: `x-${createdAt}`, url: 'https://x/x', author, body, createdAt });
  const otherProposal = { id: 'other', url: 'https://github.com/owner/repo/issues/40#issuecomment-other', author: FLEET, body: PROPOSAL, createdAt: '2026-09-10T12:00:00.000Z' };
  const cases = [
    // clause 2
    ['Approved with:', 'not-exact-approval', () => ({ thread: { approval: 'Approved with: tier haiku' } })],
    ['Approved, but', 'not-exact-approval', () => ({ thread: { approval: 'Approved, but skip X' } })],
    // clause 3
    ['a Ruling already posted after the approval', 'ruling-already-posted', () => ({ thread: { extraComments: [later('2026-09-11T00:01:00.000Z', '## Ruling\nby hand', FLEET)] } })],
    ['an owner comment after the approval', 'owner-commented-after-approval', () => ({ thread: { extraComments: [later('2026-09-11T01:00:00.000Z', 'Actually, hold on, what about the mobile view?')] } })],
    // clause 4
    ['a newer proposal than the ledger\'s', 'stale-proposal', () => ({ thread: { extraComments: [] }, comments: [thread(40)[0], otherProposal, thread(40)[1]] })],
    // clause 5
    ['a proposal edited after the approval', 'edited-after-approval', () => ({ thread: { proposalEditedAt: '2026-09-11T00:30:00.000Z' } })],
    ['an approval edited after it was made', 'edited-after-approval', () => ({ thread: { approvalEditedAt: '2026-09-11T00:30:00.000Z' } })],
    // clause 6
    ['a body hash changed since the proposal', 'body-changed', () => ({ body: `${BODY}Edited later.\n`, proposedBody: BODY })],
    ['a body lacking ## Premises', 'no-premises-heading', () => ({ body: 'Body of #40 with no section' })],
    // clause 7
    ['a proposal carrying a wake record id', 'escalation', () => ({ recordId: 'endzone:issue-40' })],
    // clause 8
    ['bug (ready-for-human: ...)', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: bug (ready-for-human: a human must run the migration)') } })],
    ['ready-for-human', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: ready-for-human') } })],
    ['question', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: question') } })],
    ['duplicate', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: duplicate of #12') } })],
    ['wontfix', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: wontfix') } })],
    ['no classification line', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug\n', '') } })],
    ['Open for Cory: none. On Approval ...', 'open-for-cory', () => ({ thread: { proposal: PROPOSAL.replace('Open for Cory: none', 'Open for Cory: none. On Approval, please also decide the caption.') } })],
    ['Open for Cory with a question', 'open-for-cory', () => ({ thread: { proposal: PROPOSAL.replace('Open for Cory: none', 'Open for Cory: is the caption in scope?') } })],
    ['Blocked_by: #N', 'blocked-by', () => ({ thread: { proposal: PROPOSAL.replace('Blocked_by: none', 'Blocked_by: #12') } })],
    ['no Ruling line', 'no-ruling-line', () => ({ thread: { proposal: PROPOSAL.replace('Ruling: none needed\n', '') } })],
    ['an unverified premise', 'premises', () => ({ thread: { proposal: PROPOSAL.replace(' verified @abcdef2', '') } })],
    ['a false premise', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('verified @abcdef2', 'false: the slice is already correct') } })],
    ['Premises: none stated', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('Premises:\n  src/list.js: slices one short @abcdef1 verified @abcdef2', 'Premises: none stated') } })],
    ['an empty Premises block', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('  src/list.js: slices one short @abcdef1 verified @abcdef2\n', '') } })],
    // clause 8, whole FIELD: a continuation line under an exact-valued field fails it
    ['Open for Cory: none with an indented question under it', 'open-for-cory', () => ({ thread: { proposal: PROPOSAL.replace('Open for Cory: none', 'Open for Cory: none\n  Is the caption in scope?') } })],
    ['Blocked_by: none with a continuation', 'blocked-by', () => ({ thread: { proposal: PROPOSAL.replace('Blocked_by: none', 'Blocked_by: none\n  once #12 lands') } })],
    ['Classification: bug with a continuation', 'classification', () => ({ thread: { proposal: PROPOSAL.replace('Classification: bug', 'Classification: bug\n  (ready-for-human: run the migration)') } })],
    // clause 8, premises: every line, no false, not stopped by a blank line
    ['a false premise that also says verified', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('slices one short @abcdef1 verified @abcdef2', 'slices one short @abcdef1 false: not so, verified @abcdef2') } })],
    ['two premises, one unverified', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('  src/list.js: slices one short @abcdef1 verified @abcdef2', '  src/list.js: slices one short @abcdef1 verified @abcdef2\n  src/util.js: exports pad @abcdef1') } })],
    ['an unverified premise after a blank line', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('  src/list.js: slices one short @abcdef1 verified @abcdef2', '  src/list.js: slices one short @abcdef1 verified @abcdef2\n\n  src/util.js: exports pad @abcdef1') } })],
    ['a premise with a trailing note after verified', 'premises', () => ({ thread: { proposal: PROPOSAL.replace('verified @abcdef2', 'verified @abcdef2 (re-read at head)') } })],
    // clause 6: the heading must be a heading on its own line
    ['a Premises heading split across lines', 'no-premises-heading', () => ({ body: 'Body of #40 ##\nPremises\n' })],
    // clause 9
    ['held', 'labels', () => ({ labels: ['needs-triage', 'triage-proposed', 'held'] })],
    ['haiku-rehearsal', 'labels', () => ({ labels: ['needs-triage', 'triage-proposed', 'haiku-rehearsal'] })],
    ['already routed', 'labels', () => ({ labels: ['needs-triage', 'triage-proposed', 'ready-for-human'] })],
    ['the marker gone', 'labels', () => ({ labels: ['needs-triage'] })],
    ['the tenant escalation label', 'labels', () => ({ labels: ['needs-triage', 'triage-proposed', 'fleet-escalation'] })],
  ];
  for (const [name, reason, options] of cases) {
    const world = finalizeWorld({ each: options });
    const before = JSON.stringify(world.fixtureIssue());
    const result = world.finalize();
    assert.deepEqual(result.finalized, [], name);
    assert.equal(result.left.length, 1, name);
    assert.equal(result.left[0].reason, reason, name);
    assert.equal(JSON.stringify(world.fixtureIssue()), before, `${name}: GitHub is untouched`);
    assert.equal(world.ledger().length, 1, `${name}: nothing recorded`);
  }
});

test('#207: only the owner login can approve, and an approval older than the proposal does not count', () => {
  const byFleet = finalizeWorld({ each: () => ({ comments: [thread(40, { approval: null })[0], { id: 'f', url: 'https://x/f', author: FLEET, body: 'Approved', createdAt: APPROVED_AT }] }) });
  assert.deepEqual(byFleet.finalize().finalized, []);
  const early = finalizeWorld({ each: () => ({ comments: [thread(40, { approval: null })[0], { id: 'e', url: 'https://x/e', author: OWNER, body: 'Approved', createdAt: '2026-09-09T00:00:00.000Z' }] }) });
  assert.deepEqual(early.finalize().finalized, []);
});

test('#207: an escalation is never finalized: a wake before the proposal (consumed or not), or one still unconsumed; a wake before the previous decision is not this one', () => {
  const wake = (issueNumber, at) => ({ at, recordId: `endzone:issue-${issueNumber}`, wake: 'decision-needed', evidence: 'stuck' });
  const before = finalizeWorld({ outbox: [wake(40, '2026-09-09T00:00:00.000Z')] });
  assert.equal(before.finalize().left[0].reason, 'escalation');
  const consumed = finalizeWorld({ outbox: [wake(40, '2026-09-09T00:00:00.000Z')], history: (root) => recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-09T12:00:00.000Z', now: '2026-09-09T12:00:01.000Z' }) });
  const two = consumed.finalize();
  assert.deepEqual(two.finalized, [], 'a consumed wake in the window before the proposal is still an escalation');
  assert.equal(two.left[0].reason, 'escalation');
  const after = finalizeWorld({ outbox: [wake(40, '2026-09-10T06:00:00.000Z')] });
  assert.equal(after.finalize().left[0].reason, 'escalation', 'a wake past the consumed marker is an open escalation');
  const other = finalizeWorld({ outbox: [wake(41, '2026-09-09T00:00:00.000Z')] });
  assert.equal(other.finalize().finalized.length, 1, 'a wake on another issue is not this one');
  // #40 was decided once before (proposed, approved, finalized in early September) and its wake was consumed then.
  const decidedBefore = finalizeWorld({
    outbox: [wake(40, '2026-09-01T12:00:00.000Z')],
    history: (root) => {
      recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: 'old', commentUrl: 'https://x/old', model: 'fable', now: '2026-09-01T00:00:00.000Z' });
      recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, now: '2026-09-02T00:00:00.000Z' });
      recordEntry({ root, tenant: 'endzone', kind: 'finalized', issue: 40, labels: 'ready-for-agent', now: '2026-09-03T00:00:00.000Z' });
      recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-04T00:00:00.000Z', now: '2026-09-04T00:00:01.000Z' });
    },
  });
  assert.equal(decidedBefore.finalize().finalized.length, 1, 'a wake that predates the previous decision was answered by it');
});

test('#207: at most five are finalized per run; the sixth is left with the reason cap', () => {
  const world = finalizeWorld({ numbers: [51, 52, 53, 54, 55, 56] });
  const result = world.finalize();
  assert.deepEqual(result.finalized.map((row) => row.issue), [51, 52, 53, 54, 55]);
  assert.deepEqual(result.left, [{ issue: 56, reason: 'cap' }]);
  assert.equal(world.ledger().filter((row) => row.kind === 'finalized').length, 5);
  assert.deepEqual(world.finalize().finalized.map((row) => row.issue), [56], 'the next run takes the rest');
});

test('#207: the claim is first-writer-wins: record --kind approved on a decided row throws, and finalize leaves an issue the Principal claimed meanwhile', () => {
  const root = rootDir();
  recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 1, bodyHash: 'h', commentUrl: 'u', model: 'fable', now: PROPOSED_AT });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 1, by: OWNER, actor: 'finalize-script', now: APPROVED_AT });
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'approved-with-edits', issue: 1, by: OWNER, edits: 'x', now: '2026-09-11T00:00:01.000Z' }), (error) => error.code === 'TRIAGE_ALREADY_DECIDED' && error.decidedBy === 'finalize-script');
  assert.throws(() => recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 1, by: OWNER, now: '2026-09-11T00:00:01.000Z' }), { code: 'TRIAGE_ALREADY_DECIDED' });
  assert.equal(readLedger(root, 'endzone').length, 2);
  // The Principal claims #40 while the script is loading GitHub: the script's claim collides.
  const world = finalizeWorld();
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const writes = [];
  const result = triage.finalizeApprovals({ root: world.root, tenant: 'endzone', now: NOW, runner: ghRunner(seed, (exe, args) => { writes.push(args); return ''; }, () => recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, now: '2026-09-11T00:00:02.000Z' })) });
  assert.deepEqual(result.finalized, []);
  assert.deepEqual(result.left, [{ issue: 40, reason: 'claimed by principal' }]);
  assert.deepEqual(writes, [], 'not one GitHub write');
});

// A runner that answers the issue query from `seed`, calling `onQuery` first, and hands every other gh call to `write`.
function ghRunner(seed, write, onQuery) {
  return (exe, args, options) => {
    if (args[0] === 'api') {
      if (onQuery) onQuery();
      return JSON.stringify({ data: { repository: { issues: { nodes: seed, pageInfo: { hasNextPage: false } } } } });
    }
    return write(exe, args, options);
  };
}

test('#207: a run cut short is finished by the next run: one Ruling, the labels, one finalized row', () => {
  // The Ruling the script posts carries its marker; a resumed claim with any other Ruling is the Principal's (#451).
  const ruling = { id: 'ruling', url: 'https://github.com/owner/repo/issues/40#issuecomment-ruling', author: FLEET, body: `## Ruling\nApproved without edits: ${approvalUrl(40)}. Finalized by script (fleet #207).`, createdAt: '2026-09-11T00:01:00.000Z' };
  for (const [name, extra, labels] of [
    ['claim with no Ruling', [], ['needs-triage', 'triage-proposed']],
    ['Ruling but no label', [ruling], ['needs-triage', 'triage-proposed']],
    ['labels but no finalized row', [ruling], ['needs-triage', 'ready-for-agent', 'bug']],
  ]) {
    const world = finalizeWorld({ each: () => ({ labels, comments: thread(40, { extraComments: extra }) }) });
    recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, commentUrl: approvalUrl(40), actor: 'finalize-script', now: '2026-09-11T00:00:30.000Z' });
    const result = world.finalize();
    assert.deepEqual(result.finalized.map((row) => row.issue), [40], name);
    assert.equal(rulingsOn(world.fixtureIssue()).length, 1, `${name}: one Ruling`);
    assert.deepEqual([...world.fixtureIssue().labels].sort(), ['bug', 'needs-triage', 'ready-for-agent'], name);
    assert.deepEqual(world.ledger().slice(1).map((row) => [row.kind, row.actor]), [['approved', 'finalize-script'], ['finalized', 'finalize-script']], name);
    assert.deepEqual(world.finalize().finalized, [], `${name}: and a rerun does nothing`);
    assert.equal(world.ledger().length, 3, name);
  }
});

// #451: a resumed claim runs the checks a first run makes (the proposal gate and the owner-commented check), unless a Ruling
// already stands; a refusal leaves the claim standing and GitHub untouched, as a first run's refusal does.
test('#451: a resumed claim is refused after the body was edited, the owner commented or a hold was put on, as a first run refuses it', () => {
  const claimed = (each) => {
    const world = finalizeWorld({ each });
    recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, commentUrl: approvalUrl(40), actor: 'finalize-script', now: '2026-09-11T00:00:30.000Z' });
    return world;
  };
  const cases = [
    ['the body edited', 'body-changed', () => ({ body: `${BODY}Edited later.\n`, proposedBody: BODY })],
    ['the owner commented', 'owner-commented-after-approval', () => ({ thread: { extraComments: [{ id: 'late', url: 'https://x/late', author: OWNER, body: 'Hold on, what about the mobile view?', createdAt: '2026-09-11T00:10:00.000Z' }] } })],
    ['the approval edited to a qualified one', 'not-exact-approval', () => ({ thread: { approval: 'Approved, but skip the second premise', approvalEditedAt: '2026-09-11T00:05:00.000Z' } })],
    ['held', 'labels', () => ({ labels: ['needs-triage', 'triage-proposed', 'held'] })],
  ];
  for (const [name, reason, each] of cases) {
    const world = claimed(each);
    const before = JSON.stringify(world.fixtureIssue());
    const result = world.finalize();
    assert.deepEqual(result.finalized, [], name);
    assert.deepEqual(result.left.map((entry) => [entry.issue, entry.reason]), [[40, reason]], name);
    assert.equal(JSON.stringify(world.fixtureIssue()), before, `${name}: GitHub is untouched`);
    assert.deepEqual(world.ledger().slice(1).map((row) => [row.kind, row.actor]), [['approved', 'finalize-script']], `${name}: the claim stands and nothing is finalized`);
  }
});

// #451: a Ruling the script did not post is the Principal's, and every fleet session posts under the owner's login, so the script
// must not finish a resumed claim over it: the first run would refuse it (clause 3), and so does the resume.
test('#451: a Ruling the script did not post leaves a resumed claim to the Principal: no ready label, nothing finalized', () => {
  const byHand = { id: 'hand', url: 'https://github.com/owner/repo/issues/40#issuecomment-hand', author: FLEET, body: '## Ruling\nRouted to needs-info: the caption is out of scope.', createdAt: '2026-09-11T00:01:00.000Z' };
  const world = finalizeWorld({ each: () => ({ labels: ['needs-triage', 'triage-proposed'], comments: thread(40, { extraComments: [byHand] }) }) });
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, commentUrl: approvalUrl(40), actor: 'finalize-script', now: '2026-09-11T00:00:30.000Z' });
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.deepEqual(result.left.map((entry) => [entry.issue, entry.reason]), [[40, 'ruling-already-posted']]);
  assert.deepEqual([...world.fixtureIssue().labels].sort(), ['needs-triage', 'triage-proposed'], 'no ready label');
  assert.equal(rulingsOn(world.fixtureIssue()).length, 1, 'only the Principal\'s Ruling; the script posts none');
  assert.deepEqual(world.ledger().slice(1).map((row) => row.kind), ['approved'], 'nothing finalized');
});

test('#207: a failed GitHub write after the claim is retried by the next run without a second Ruling', () => {
  const world = finalizeWorld();
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const writes = [];
  let failOnce = true;
  const write = (exe, args) => {
    writes.push(args.slice(0, 2).join(' '));
    if (args[1] === 'edit' && failOnce) { failOnce = false; throw Object.assign(new Error('gh: 502'), { stderr: 'HTTP 502' }); }
    return '';
  };
  const first = triage.finalizeApprovals({ root: world.root, tenant: 'endzone', now: NOW, runner: ghRunner(seed, write) });
  assert.deepEqual(first.finalized, []);
  assert.match(first.errors[0].message, /502/);
  assert.deepEqual(writes, ['issue comment', 'issue edit']);
  assert.deepEqual(world.ledger().slice(1).map((row) => row.kind), ['approved'], 'the claim stands, so the Principal cannot also rule');
  seed[0].comments.push({ id: 'ruling', url: 'https://github.com/owner/repo/issues/40#issuecomment-ruling', author: FLEET, body: `## Ruling\nApproved without edits: ${approvalUrl(40)}. Finalized by script (fleet #207).`, createdAt: '2026-09-11T00:01:00.000Z' });
  writes.length = 0;
  const second = triage.finalizeApprovals({ root: world.root, tenant: 'endzone', now: NOW, runner: ghRunner(seed, write) });
  assert.deepEqual(second.finalized.map((row) => row.issue), [40]);
  assert.deepEqual(writes, ['issue edit'], 'no second Ruling comment');
  assert.deepEqual(world.ledger().slice(1).map((row) => row.kind), ['approved', 'finalized']);
});

test('#207: against GitHub the writes are one gh comment (body on stdin) and one gh edit that adds ready-for-agent and bug and removes the marker', () => {
  const world = finalizeWorld();
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const calls = [];
  const result = triage.finalizeApprovals({ root: world.root, tenant: 'endzone', now: NOW, runner: ghRunner(seed, (exe, args, options) => { calls.push({ exe, args, input: options && options.input }); return ''; }) });
  assert.equal(result.finalized.length, 1);
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[0].args, ['issue', 'comment', '40', '-R', 'owner/repo', '--body-file', '-']);
  assert.match(calls[0].input, /^## Ruling\n/);
  assert.doesNotMatch(calls[0].input, /^\s*veto/i);
  assert.deepEqual(calls[1].args, ['issue', 'edit', '40', '-R', 'owner/repo', '--add-label', 'ready-for-agent', '--add-label', 'bug', '--remove-label', 'triage-proposed']);
});

test('#207: the frontier lists a finalize-script claim older than 30 minutes with no finalized row, and not a younger one', () => {
  const root = rootDir();
  for (const number of [60, 61]) recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: number, bodyHash: triage.normalizeIssue(issue(number)).bodyHash, commentUrl: proposalUrl(number), model: 'fable', now: '2026-09-12T10:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 60, by: OWNER, commentUrl: approvalUrl(60), actor: 'finalize-script', now: '2026-09-12T11:20:00.000Z' });   // 40 minutes before NOW
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 61, by: OWNER, commentUrl: approvalUrl(61), actor: 'finalize-script', now: '2026-09-12T11:50:00.000Z' });   // 10 minutes before NOW
  const entries = readLedger(root, 'endzone');
  const result = frontier([issue(60, { labels: ['triage-proposed'] }), issue(61, { labels: ['triage-proposed'] })], { entries });
  assert.deepEqual(result.eligible.map((item) => [item.kind, item.number, item.reason]), [['approval', 60, 'finalize-script claim older than 30 minutes without a finalized row']]);
  recordEntry({ root, tenant: 'endzone', kind: 'finalized', issue: 60, labels: 'ready-for-agent', actor: 'finalize-script', now: '2026-09-12T11:55:00.000Z' });
  assert.deepEqual(frontier([issue(60, { labels: ['ready-for-agent'] })], { entries: readLedger(root, 'endzone') }).eligible, [], 'a finalized row clears it');
});

test('#207: the finalize CLI runs against a fixture and prints what it finalized and what it left', () => {
  const world = finalizeWorld({ numbers: [40, 41], each: (n) => (n === 41 ? { thread: { approval: 'Approved with: tier haiku' } } : {}) });
  const out = cli(['finalize', '--root', world.root, '--tenant', 'endzone', '--fixture', world.fixture, '--now', NOW]);
  assert.deepEqual(out.finalized.map((row) => row.issue), [40]);
  assert.deepEqual(out.finalized[0].labels, ['ready-for-agent', 'bug']);
  assert.deepEqual(out.left, [{ issue: 41, reason: 'not-exact-approval' }]);
  assert.ok(TRIAGE_FLAGS.finalize.includes('fixture'));
  assert.throws(() => cli(['finalize', '--root', world.root, '--tenant', 'endzone', '--fixtrue', 'x']), (error) => /unknown flag/.test(error.message));
});

// #233: the triage block used to read a tenant's open issues twice per tick (finalize, then frontier).
// `triageTick` reads once, finalizes over that read, patches the read with what the finalize wrote to
// GitHub, and computes the frontier over the patched read.
function countingRunner(seed, write) {
  const counts = { queries: 0, writes: [] };
  const runner = ghRunner(seed, (exe, args, options) => { counts.writes.push(args.slice(0, 2).join(' ')); return write ? write(exe, args, options) : ''; }, () => { counts.queries += 1; });
  return { runner, counts };
}

test('#233: a tick reads the open issues once, and the frontier it returns shows the finalize (marker gone, ready label on, no approval)', () => {
  const world = finalizeWorld();
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const { runner, counts } = countingRunner(seed);
  const tick = triage.triageTick({ root: world.root, tenant: 'endzone', now: NOW, runner });
  assert.equal(counts.queries, 1, 'one GraphQL read for finalize and frontier together');
  assert.deepEqual(counts.writes, ['issue comment', 'issue edit']);
  assert.deepEqual(tick.finalize.finalized.map((row) => row.issue), [40]);
  assert.equal(tick.finalize.error, undefined);
  assert.deepEqual(tick.frontier.eligible, [], 'the finalized issue is neither an approval nor a ticket');
  assert.deepEqual(tick.frontier.skipped, [{ number: 40, reason: 'routed (ready-for-agent)' }], 'it is routed, which only the patched labels can say (unpatched: marker still on)');
  // What a second, standalone read after the finalize would say is the same.
  const seedAfter = JSON.parse(JSON.stringify(seed));
  seedAfter[0].labels = ['needs-triage', 'ready-for-agent', 'bug'];
  assert.deepEqual(tick.frontier.skipped, computeFrontier({ root: world.root, tenant: 'endzone', now: NOW, runner: ghRunner(seedAfter, () => '') }).skipped);
});

test('#233: a tick that finalizes nothing still reads once, and the frontier is the standalone frontier', () => {
  const root = rootDir();
  const seed = [issue(1, { labels: ['needs-triage'] }), issue(2, { labels: ['ready-for-agent'] })];
  const { runner, counts } = countingRunner(seed);
  const tick = triage.triageTick({ root, tenant: 'endzone', now: NOW, runner });
  assert.equal(counts.queries, 1);
  assert.deepEqual(counts.writes, []);
  assert.deepEqual(tick.finalize.finalized, []);
  const alone = computeFrontier({ root, tenant: 'endzone', now: NOW, runner: ghRunner(seed, () => '') });
  assert.deepEqual(tick.frontier, alone);
});

test('#233: a finalize write that FAILED on GitHub is not applied to the frontier read', () => {
  const world = finalizeWorld();
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const { runner, counts } = countingRunner(seed, (exe, args) => { if (args[1] === 'edit') throw Object.assign(new Error('gh: 502'), { stderr: 'HTTP 502' }); return ''; });
  const tick = triage.triageTick({ root: world.root, tenant: 'endzone', now: NOW, runner });
  assert.equal(counts.queries, 1);
  assert.deepEqual(tick.finalize.finalized, []);
  assert.match(tick.finalize.errors[0].message, /502/);
  // The claim stands on the ledger and the Ruling comment landed, but the labels did not change: the marker is still on.
  assert.deepEqual(tick.frontier.eligible, []);
  assert.deepEqual(tick.frontier.skipped, [{ number: 40, reason: 'outcome approved recorded, marker not yet removed' }]);
});

test('#233: a finalize that throws after the read is reported and the frontier still runs over the same read', () => {
  const world = finalizeWorld();
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const { runner, counts } = countingRunner(seed);
  const tick = triage.triageTick({ root: world.root, tenant: 'endzone', now: NOW, runner, finalizeImpl: () => { throw new Error('finalize blew up'); } });
  assert.equal(counts.queries, 1);
  assert.match(tick.finalize.error, /finalize blew up/);
  assert.deepEqual(tick.frontier.eligible.map((item) => [item.kind, item.number]), [['approval', 40]], 'the Principal still sees the approval');
  // An unreadable GitHub fails the tick closed: there is no frontier to hand back.
  assert.throws(() => triage.triageTick({ root: world.root, tenant: 'endzone', now: NOW, runner: () => { throw Object.assign(new Error('x'), { stderr: 'rate limited' }); } }), { code: 'GITHUB_QUERY_FAILED' });
});

test('#233: a frontier that throws after a completed finalize returns the finalize with a frontierError, not a failure', () => {
  const world = finalizeWorld();
  fs.mkdirSync(path.join(world.root, 'state', 'work'), { recursive: true });
  fs.writeFileSync(path.join(world.root, 'state', 'work', 'active.json'), '{not json');
  const seed = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const { runner, counts } = countingRunner(seed);
  assert.throws(() => computeFrontier({ root: world.root, tenant: 'endzone', now: NOW, runner: ghRunner(seed, () => '') }), 'the standalone frontier does throw on that state');
  const tick = triage.triageTick({ root: world.root, tenant: 'endzone', now: NOW, runner });
  assert.equal(counts.queries, 1);
  assert.deepEqual(tick.finalize.finalized.map((row) => row.issue), [40], 'the finalize result survives');
  assert.equal(tick.frontier, undefined);
  assert.equal(typeof tick.frontierError, 'string');
  assert.ok(tick.frontierError.length > 0);
  // Through the CLI the same result is printed with exit 0 (cli returns rather than throws).
  const world2 = finalizeWorld();
  fs.mkdirSync(path.join(world2.root, 'state', 'work'), { recursive: true });
  fs.writeFileSync(path.join(world2.root, 'state', 'work', 'active.json'), '{not json');
  const out = cli(['tick', '--root', world2.root, '--tenant', 'endzone', '--fixture', world2.fixture, '--now', NOW]);
  assert.deepEqual(out.finalize.finalized.map((row) => row.issue), [40]);
  assert.ok(out.frontierError);
});

test('#233: the tick CLI runs against a fixture: the fixture is edited as finalize edits it and the frontier omits the finalized issue', () => {
  const world = finalizeWorld({ numbers: [40, 41], each: (n) => (n === 41 ? { thread: { approval: 'Approved with: tier haiku' } } : {}) });
  const out = cli(['tick', '--root', world.root, '--tenant', 'endzone', '--fixture', world.fixture, '--now', NOW]);
  assert.deepEqual(out.finalize.finalized.map((row) => row.issue), [40]);
  assert.deepEqual(out.finalize.left, [{ issue: 41, reason: 'not-exact-approval' }]);
  assert.deepEqual(out.frontier.eligible.map((item) => [item.kind, item.number]), [['approval', 41]]);
  assert.equal(out.frontier.source, 'fixture');
  assert.deepEqual([...world.fixtureIssue(40).labels].sort(), ['bug', 'needs-triage', 'ready-for-agent']);
  assert.ok(TRIAGE_FLAGS.tick.includes('fixture'));
  assert.deepEqual(TRIAGE_FLAGS.tick, TRIAGE_FLAGS.finalize);
});

test('#207: a trailing full stop is allowed on an exact field, and a Premises heading may carry a parenthesis and a blank-separated verified block', () => {
  const dotted = PROPOSAL.replace('Open for Cory: none', 'Open for Cory: none.').replace('Blocked_by: none', 'Blocked_by: none.').replace('Tier: sonnet', 'Tier: sonnet.').replace('Classification: bug', 'Classification: bug.')
    .replace('  src/list.js: slices one short @abcdef1 verified @abcdef2', '  src/list.js: slices one short @abcdef1 verified @abcdef2\n\n  src/util.js: exports pad @abcdef1 verified @abcdef2');
  const world = finalizeWorld({ each: () => ({ body: 'Body of #40\n\n## Premises (re-read 2026-09-25)\n\nsrc/list.js: slices one short @abcdef1\n', thread: { proposal: dotted } }) });
  assert.deepEqual(world.finalize().finalized.map((row) => row.issue), [40]);
});

test('#207: escalation window: a wake, proposal A with a record id, consumed, A superseded, B without one: B is still an escalation', () => {
  const world = finalizeWorld({
    outbox: [{ at: '2026-09-01T00:00:00.000Z', recordId: 'endzone:issue-40', wake: 'decision-needed', evidence: 'stuck' }],
    history: (root) => {
      recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: 'a', commentUrl: 'https://x/a', model: 'fable', recordId: 'endzone:issue-40', now: '2026-09-02T00:00:00.000Z' });
      recordEntry({ root, tenant: 'endzone', kind: 'consumed', through: '2026-09-02T01:00:00.000Z', now: '2026-09-02T01:00:01.000Z' });
      recordEntry({ root, tenant: 'endzone', kind: 'superseded', issue: 40, bodyHash: 'b', now: '2026-09-03T00:00:00.000Z' });
    },
  });
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'escalation', 'a superseded proposal is not a decision that answers the wake');
});

test('#207: a standing bounded-ready row is not finalized by script (clause 1)', () => {
  const world = finalizeWorld({ afterPropose: (root) => fs.appendFileSync(triage.ledgerPath(root, 'endzone'), JSON.stringify({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', at: '2026-09-10T06:00:00.000Z', actor: 'principal', issue: 40 }) + '\n') });
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'decided');
});

test('#207: recovery of a claim with no comment url does not render an empty approval link', () => {
  const world = finalizeWorld();
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, actor: 'finalize-script', now: '2026-09-11T00:00:30.000Z' });
  assert.equal(world.finalize().finalized.length, 1);
  const ruling = rulingsOn(world.fixtureIssue())[0].body;
  assert.match(ruling, /^## Ruling\nApproved without edits\. Finalized by script \(fleet #207\)\.\n/);
});

test('#207: proposalGate is one pure predicate over clauses 1 and 4 to 9 and parseProposal is the one proposal parser', () => {
  const eligible = () => {
    const body = BODY;
    const proposed = { kind: 'proposed', at: PROPOSED_AT, commentUrl: proposalUrl(40), bodyHash: triage.normalizeIssue(issue(40, { body })).bodyHash };
    const normalized = triage.normalizeIssue(issue(40, { body, labels: ['needs-triage', 'triage-proposed'], comments: thread(40) }));
    return { issue: normalized, row: { proposed, outcome: null, history: [proposed] }, proposal: normalized.comments[0], approval: normalized.comments[1], config: DEFAULT_CONFIG, tenantConfig: { readyLabel: 'ready-for-agent', escalationLabel: 'fleet-escalation' }, outbox: [], consumedThrough: null, tenant: 'endzone' };
  };
  assert.equal(typeof triage.proposalGate, 'function');
  assert.deepEqual(triage.proposalGate(eligible()), []);
  const held = triage.proposalGate({ ...eligible(), holds: new Map([[40, 'skip file: parked']]) });
  assert.deepEqual(held.map((failure) => failure.code), ['held']);
  const noHold = triage.proposalGate({ ...eligible(), holds: new Map([[41, 'x']]) });
  assert.deepEqual(noHold, []);
  const failing = eligible();
  failing.proposal = { ...failing.proposal, body: PROPOSAL.replace('Tier: sonnet', 'Tier: opus').replace('Blocked_by: none', 'Blocked_by: #3') };
  assert.deepEqual(triage.proposalGate(failing).map((failure) => failure.code), ['blocked-by'], 'a leftover Tier: opus line is ignored (fleet #350)');
  const tierless = eligible();
  tierless.proposal = { ...tierless.proposal, body: PROPOSAL.replace('Tier: sonnet\n', '') };
  assert.deepEqual(triage.proposalGate(tierless), [], 'a proposal with no Tier line passes the gate');
  const parsed = triage.parseProposal(PROPOSAL.replace('Open for Cory: none', 'Open for Cory: none\n  and a second thought\n\n  after a blank'));
  assert.equal(parsed.fields['Open for Cory'], 'none\nand a second thought\nafter a blank');
  assert.equal(parsed.fields.Classification, 'bug');
  assert.equal(parsed.fields.Tier, 'sonnet');
  assert.deepEqual(parsed.premises, ['src/list.js: slices one short @abcdef1 verified @abcdef2']);
  assert.equal(triage.parseProposal('## Triage proposal (advisory)\nPremises: none stated\n').premises, null);
});

// A principal or script claim with no finalized row comes back on the frontier after 30 minutes.
test('#207: the frontier lists any actor\'s unfinished claim older than 30 minutes, carrying withEdits and edits, while the marker stands', () => {
  const root = rootDir();
  for (const number of [70, 71, 72, 73]) recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: number, bodyHash: triage.normalizeIssue(issue(number)).bodyHash, commentUrl: proposalUrl(number), model: 'fable', now: '2026-09-12T10:00:00.000Z' });
  recordEntry({ root, tenant: 'endzone', kind: 'approved-with-edits', issue: 70, by: OWNER, edits: 'tier sonnet', commentUrl: approvalUrl(70), now: '2026-09-12T11:00:00.000Z' });   // 60 minutes old
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 71, by: OWNER, commentUrl: approvalUrl(71), now: '2026-09-12T11:10:00.000Z' });   // 50 minutes old
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 72, by: OWNER, now: '2026-09-12T11:50:00.000Z' });   // 10 minutes old
  recordEntry({ root, tenant: 'endzone', kind: 'approved', issue: 73, by: OWNER, now: '2026-09-12T11:00:00.000Z' });   // old, but ruled by hand: marker gone
  const entries = readLedger(root, 'endzone');
  const result = frontier([issue(70, { labels: ['triage-proposed'] }), issue(71, { labels: ['triage-proposed'] }), issue(72, { labels: ['triage-proposed'] }), issue(73, { labels: ['ready-for-agent'] })], { entries });
  assert.deepEqual(result.eligible.map((item) => [item.kind, item.number, item.withEdits]), [['approval', 70, true], ['approval', 71, false]]);
  assert.equal(result.eligible[0].edits, 'tier sonnet');
  assert.match(result.eligible[0].reason, /claim older than 30 minutes without a finalized row/);
  assert.equal(result.eligible[0].commentUrl, approvalUrl(70));
});

// ---------------------------------------------------------------------------
// Spec fleet #193 (#210): Bounded authority. The Principal readies a bug of the
// bounded class itself through one door, behind a per-tenant flag Cory creates.
// The door acts with no word from Cory, so it is #207's finalize predicate
// (proposalGate) plus bounded-only clauses, never looser (Fable ruling on the QA,
// 2026-09-29). Tests drive it with a fixture issue, a fake tenant checkout and fake
// gh and page seams, and assert what it produces: ledger rows, gh label commands,
// pages, refusals with their codes.
// ---------------------------------------------------------------------------
const bounded = require('../bin/bounded-authority');
const { addExclusion } = require('../bin/exclusions');

const BNOW = '2026-09-29T15:00:00.000Z';   // 10:00 CDT, a Tuesday
const PREMISE_SHA = 'def5678';
const PROPOSAL_URL = 'https://github.com/owner/repo/issues/7#issuecomment-5001';
const B_PROPOSED_AT = '2026-09-29T09:00:01.000Z';
const B_BODY = 'The foo page crashes.\n\n## Premises\n\nserver/services/foo.js:10: foo reads a null @abc1234\n';
const PREMISE_LINE = `  server/services/foo.js:10: foo reads a null @abc1234 verified @${PREMISE_SHA}`;
const TREE = ['server', 'server/services', 'server/test', 'server/modules', 'server/db/migrations', '.github/workflows'];

function proposalBody(over = {}) {
  const fields = {
    Classification: 'bug',
    'Root cause': 'server/services/foo.js:10 reads a null.',
    Ruling: 'none needed',
    'Red-tell': 'server/test/foo.test.js fails today on the null read and passes when guarded',
    Repro: 'run node --test server/test/foo.test.js against a row with a null score',
    Scope: 'lists exactly `server/services/foo.js` and `server/test/foo.test.js`',
    Premises: [PREMISE_LINE],
    Blocked_by: 'none',
    Tier: 'sonnet',
    Precedent: 'none',
    'Open for Cory': 'none',
    ...over,
  };
  const lines = ['## Triage proposal (advisory)'];
  for (const [name, value] of Object.entries(fields)) {
    if (value === null) continue;
    if (Array.isArray(value)) { lines.push(`${name}:`, ...value); } else lines.push(`${name}: ${value}`);
  }
  return lines.join('\n');
}

const REAL_TENANT = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'tenants', 'endzone.json'), 'utf8'));

// A tenant root with the flag, an open proposal on issue 7 carrying the given fields, and a fake
// tenant checkout (`tree` directories, `files` contents) for the door to read Scope against.
function boundedRoot({ flag = true, suspended = false, tenant = 'endzone', tenantOver = {}, proposal = {}, recordOver = {}, issueOver = {}, extraComments = [], labels = ['bug', 'triage-proposed'], tree = TREE, files = {}, proposalOver = {}, seed, body = B_BODY } = {}) {
  const root = makeTempDir('fleet-bounded-');
  for (const dir of ['tenants', 'config', path.join('state', 'watch'), path.join('state', 'flags')]) fs.mkdirSync(path.join(root, dir), { recursive: true });
  fs.writeFileSync(path.join(root, 'tenants', `${tenant}.json`), JSON.stringify({ ...REAL_TENANT, name: tenant, github: 'owner/repo', repo: null, fleetIdentity: FLEET, ownerLogin: OWNER, ...tenantOver }));
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ triage: { maxProposalsPerTurn: 2 } }));
  if (flag) fs.writeFileSync(path.join(root, 'state', 'flags', `bounded-authority-${tenant}`), '');
  if (suspended) fs.writeFileSync(path.join(root, 'state', 'flags', `bounded-authority-suspended-${tenant}`), JSON.stringify({ cause: 'test' }));
  const proposalComment = { id: 'p1', url: PROPOSAL_URL, author: FLEET, createdAt: '2026-09-29T09:00:00.000Z', body: proposalBody(proposal), ...proposalOver };
  const bug = { ...issue(7, { labels, comments: [proposalComment, ...extraComments], body, createdAt: '2026-09-28T00:00:00.000Z', ...issueOver }), ...(issueOver.blockedBy !== undefined ? { blockedBy: issueOver.blockedBy } : {}) };
  const bodyHash = triage.normalizeIssue(issue(7, { body })).bodyHash;   // the body the proposal was written against
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  if (seed) seed(root);
  recordEntry({ root, tenant, kind: 'proposed', issue: 7, bodyHash, commentUrl: PROPOSAL_URL, model: 'fable', premisesSha: PREMISE_SHA, now: B_PROPOSED_AT, ...recordOver });
  const fixture = path.join(root, 'issues.json');
  fs.writeFileSync(fixture, JSON.stringify([bug]));
  const calls = [];
  const pages = [];
  const order = [];
  const runner = (exe, args) => { calls.push([exe, ...args]); order.push(`label:${readLedger(root, tenant).some((entry) => entry.kind === 'bounded-ready') ? 'row' : 'norow'}`); return ''; };
  const send = (message) => { pages.push(message); order.push(`page:${readLedger(root, tenant).some((entry) => entry.kind === 'bounded-ready') ? 'row' : 'norow'}`); return { ok: true, detail: 'pushover delivered' }; };
  const repo = { has: (dir) => tree.includes(dir), read: (file) => (Object.prototype.hasOwnProperty.call(files, file) ? files[file] : null), list: (dir) => Object.keys(files).filter((name) => name.slice(0, name.lastIndexOf('/')) === dir).map((name) => name.slice(name.lastIndexOf('/') + 1)) };
  const door = (extra = {}) => bounded.boundedReady({ root, tenant, issue: 7, fixture, now: BNOW, runner, send, repo, ...extra });
  return { root, tenant, fixture, calls, pages, order, door, bug, bodyHash, runner, send, repo };
}

function boundedRows(world) { return readLedger(world.root, world.tenant).filter((entry) => entry.kind === 'bounded-ready').length; }

function refusal(world, condition, pattern, extra = {}) {
  const before = boundedRows(world);
  assert.throws(() => world.door(extra), (error) => {
    assert.equal(error.code, 'BOUNDED_REFUSED');
    assert.equal(error.condition, condition, error.message);
    if (pattern) assert.match(error.message, pattern);
    return true;
  });
  assert.equal(world.calls.length, 0, 'a refusal changes nothing on GitHub');
  assert.equal(world.pages.length, 0, 'a refusal pages nobody');
  assert.equal(boundedRows(world), before, 'a refusal records nothing');
}

const codesOf = (world) => { try { world.door(); return []; } catch (error) { return (error.conditions || []).map((entry) => entry.code); } };

test('#210: a bounded bug is readied: the page goes first, then the ledger row, then the label; one page at normal priority with the link; the marker comes off', () => {
  const world = boundedRoot();
  const result = world.door();
  assert.equal(result.readied, true);
  assert.deepEqual(world.order, ['page:norow', 'label:row'], 'page, then row, then label');
  assert.deepEqual(world.calls, [['gh', 'issue', 'edit', '7', '-R', 'owner/repo', '--add-label', 'ready-for-agent', '--remove-label', 'triage-proposed']]);
  assert.equal(world.pages.length, 1);
  assert.equal(world.pages[0].priority, 'normal');
  assert.equal(world.pages[0].url, 'https://github.com/owner/repo/issues/7');
  assert.match(world.pages[0].body, /Veto/);
  assert.match(world.pages[0].body, /2026-09-29 12:00 Central/, 'the page text and the row share the door\'s at: 10:00 plus 2 hours');
  assert.ok(!/\u2014/.test(world.pages[0].title + world.pages[0].body), 'no em-dash in page text');
  const rows = readLedger(world.root, 'endzone').filter((entry) => entry.kind === 'bounded-ready');
  assert.equal(rows.length, 1);
  assert.equal(rows[0].issue, 7);
  assert.equal(rows[0].at, BNOW);
  assert.equal(rows[0].bodyHash, world.bodyHash);
  assert.equal(rows[0].commentUrl, PROPOSAL_URL);
  assert.equal(rows[0].proposalHash, require('../bin/assignment').sha256(world.bug.comments[0].body), 'the row records the proposal comment\'s hash for audit');
  assert.deepEqual(rows[0].scope, ['server/services/foo.js', 'server/test/foo.test.js']);
  const state = projectTriage({ entries: readLedger(world.root, 'endzone'), now: BNOW });
  assert.deepEqual(state.pending, []);
  assert.deepEqual(state.awaitingFinalize, []);
  const planned = require('../bin/assignment').plannerInputs({ root: world.root, tenant: 'endzone', tenantConfig: { ownerLogin: OWNER } });
  assert.deepEqual(planned.boundedReadies, [{ issue: 7, at: BNOW }]);
});

test('#210 m3: a page that fails records nothing and changes no label, so the next tick tries again', () => {
  const world = boundedRoot();
  refusal(world, 'page-failed', /pushover down/, { send: () => ({ ok: false, detail: 'pushover down' }) });
  refusal(world, 'page-failed', /send threw/, { send: () => { throw new Error('boom'); } });
  assert.equal(world.door().readied, true, 'the retry finds a clean slate');
});

test('#210 m2: a label that fails leaves the row and the page; the frontier lists bounded-repair; re-running applies the label with no new row and no page; an owner comment in between leaves it', () => {
  const world = boundedRoot();
  assert.throws(() => world.door({ runner: () => { throw new Error('gh 502'); } }), (error) => error.code === 'GITHUB_WRITE_FAILED' && /bounded-repair/.test(error.message));
  assert.equal(boundedRows(world), 1);
  assert.equal(world.pages.length, 1);
  const frontier = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:30:00.000Z' });
  assert.deepEqual(frontier.eligible.map((item) => [item.kind, item.number]), [['bounded-repair', 7]]);
  assert.equal(frontier.counts.repairs, 1);
  const repaired = world.door({ now: '2026-09-29T15:31:00.000Z' });
  assert.equal(repaired.repaired, true);
  assert.equal(repaired.readied, false);
  assert.deepEqual(world.calls, [['gh', 'issue', 'edit', '7', '-R', 'owner/repo', '--add-label', 'ready-for-agent', '--remove-label', 'triage-proposed']]);
  assert.equal(boundedRows(world), 1, 'no second row');
  assert.equal(world.pages.length, 1, 'no second page');
  // The owner spoke after the row: the repair is left, and nothing on the frontier offers it.
  const spoke = boundedRoot();
  assert.throws(() => spoke.door({ runner: () => { throw new Error('gh 502'); } }), (error) => error.code === 'GITHUB_WRITE_FAILED');
  fs.writeFileSync(spoke.fixture, JSON.stringify([{ ...spoke.bug, comments: [...spoke.bug.comments, comment(OWNER, 'hold on, a question', '2026-09-29T15:10:00.000Z')] }]));
  assert.throws(() => spoke.door(), (error) => error.condition === 'owner-spoke');
  assert.deepEqual(computeFrontier({ root: spoke.root, tenant: 'endzone', fixture: spoke.fixture, now: '2026-09-29T15:30:00.000Z' }).eligible, []);
  // A repair is only ever of the same ticket: a body changed since the row refuses too.
  const edited = boundedRoot();
  assert.throws(() => edited.door({ runner: () => { throw new Error('gh 502'); } }), (error) => error.code === 'GITHUB_WRITE_FAILED');
  fs.writeFileSync(edited.fixture, JSON.stringify([{ ...edited.bug, body: 'a different ticket now' }]));
  assert.throws(() => edited.door(), (error) => error.condition === 'body-changed');
});

test('#210: the CLI reads a fixture issue and records the ready; the fixture source touches neither GitHub nor the pager, and --now needs a fixture', () => {
  const world = boundedRoot();
  fs.writeFileSync(world.fixture, JSON.stringify({ issues: [world.bug], tree: TREE, files: {} }));
  const out = cli(['bounded-ready', '--root', world.root, '--tenant', 'endzone', '--issue', '7', '--fixture', world.fixture, '--now', BNOW]);
  assert.equal(out.readied, true);
  assert.equal(out.source, 'fixture');
  assert.equal(out.labelApplied, false);
  assert.equal(out.paged, false);
  assert.equal(out.recorded, false, 'a fixture run records nothing (QA B-1)');
  assert.equal(out.entry.kind, 'bounded-ready', 'the entry it would have recorded is returned');
  assert.equal(boundedRows(world), 0);
  for (const door of ['bounded-ready', 'veto']) {
    assert.throws(() => cli([door, '--root', world.root, '--tenant', 'endzone', '--issue', '7', '--now', BNOW]), (error) => error.code === 'USAGE' && /fixture/.test(error.message), door);
  }
  assert.throws(() => cli(['bounded-scan', '--root', world.root, '--tenant', 'endzone', '--now', BNOW]), (error) => error.code === 'USAGE');
});

test('#210: a fixture with no tenant checkout (no tree, no repo) cannot show a Scope path exists, so it refuses', () => {
  const world = boundedRoot();
  fs.writeFileSync(world.fixture, JSON.stringify([world.bug]));
  assert.throws(() => bounded.boundedReady({ root: world.root, tenant: 'endzone', issue: 7, fixture: world.fixture, now: BNOW, runner: world.runner, send: world.send, repo: null }), (error) => error.condition === 'scope-unresolved' && /no tenant checkout/.test(error.message));
});

// One fixture per leaf of the ruling (section 5): each refuses with its code, changes nothing, pages nobody.
const SKIP = (root) => { fs.mkdirSync(path.join(root, 'state', 'skip'), { recursive: true }); fs.writeFileSync(path.join(root, 'state', 'skip', 'endzone.json'), JSON.stringify({ issues: { 7: 'parked by the lead' } })); };
const LEAVES = [
  ['Classification with a parenthesis', { proposal: { Classification: 'bug (ready-for-human: needs a call)' } }, 'classification'],
  ['Classification feature', { proposal: { Classification: 'feature' } }, 'classification'],
  ['Ruling holding a fix sentence', { proposal: { Ruling: 'Guard the null read in foo.js and keep the column' } }, 'ruling-needed'],
  ['Ruling with a continuation line', { proposal: { Ruling: 'none needed\n  but the IC must also drop the legacy column' } }, 'ruling-needed'],
  ['Open for Cory continuation line', { proposal: { 'Open for Cory': 'none\n  On Approval I edit the body Premises to the three lines above.' } }, 'open-for-cory'],
  ['Open for Cory a question', { proposal: { 'Open for Cory': 'Should the foo page show ties?' } }, 'open-for-cory'],
  ['Blocked_by an issue', { proposal: { Blocked_by: '#1745' } }, 'blocked-by'],
  ['Repro a placeholder', { proposal: { Repro: 'none' } }, 'no-repro'],
  ['Repro missing', { proposal: { Repro: null } }, 'no-repro'],
  ['Red-tell a placeholder', { proposal: { 'Red-tell': 'n/a' } }, 'no-red-tell'],
  ['an owner comment after the proposal (an approval with edits)', { extraComments: [comment(OWNER, 'Approved with: tier haiku', '2026-09-29T10:00:00.000Z')] }, 'owner-spoke'],
  ['an owner comment after the proposal (a question)', { extraComments: [comment(OWNER, 'why sonnet?', '2026-09-29T10:00:00.000Z')] }, 'owner-spoke'],
  ['an open blocked-by edge', { issueOver: { blockedBy: [{ number: 1745, state: 'OPEN' }] } }, 'blocked'],
  ['a truncated blocked-by list', { issueOver: { blockedBy: { nodes: [], pageInfo: { hasNextPage: true } } } }, 'blocked'],
  ['the held label', { labels: ['bug', 'triage-proposed', 'held'] }, 'labels'],
  ['the haiku-rehearsal label', { labels: ['bug', 'triage-proposed', 'haiku-rehearsal'] }, 'labels'],
  ['a routing label', { labels: ['bug', 'triage-proposed', 'needs-info'] }, 'labels', /needs-info/],
  ['the ready label already on', { labels: ['bug', 'triage-proposed', 'ready-for-agent'] }, 'labels'],
  ['a skip-file entry', { seed: SKIP }, 'held', /parked/],
  ['an active exclusion', { seed: (root) => addExclusion({ root, tenant: 'endzone', issue: 7, reason: 'parked', evidence: 'lead note', owner: 'pl-endzone', recheck: { expiresAt: '2026-12-01T00:00:00.000Z' }, actor: 'pl-endzone', now: '2026-09-01T00:00:00.000Z' }) }, 'held'],
  ['a Work record of any state', { seed: (root) => { fs.mkdirSync(path.join(root, 'state', 'work'), { recursive: true }); fs.writeFileSync(path.join(root, 'state', 'work', 'active.json'), JSON.stringify({ records: { 'endzone:issue-7': { id: 'endzone:issue-7', state: 'retired' } } })); } }, 'live-work'],
  ['an earlier veto row under a newer proposal', { seed: (root) => fs.appendFileSync(triage.ledgerPath(root, 'endzone'), [{ kind: 'bounded-ready', issue: 7, at: '2026-09-20T10:00:00.000Z', bodyHash: 'old' }, { kind: 'veto', issue: 7, at: '2026-09-21T10:00:00.000Z', by: OWNER }].map((row) => `${JSON.stringify({ schemaVersion: 1, tenant: 'endzone', actor: 'principal', ...row })}\n`).join('')) }, 'bounded-once'],
  ['an earlier bounded-ready row under a newer proposal', { seed: (root) => fs.appendFileSync(triage.ledgerPath(root, 'endzone'), `${JSON.stringify({ schemaVersion: 1, tenant: 'endzone', actor: 'principal', kind: 'bounded-ready', issue: 7, at: '2026-09-20T10:00:00.000Z', bodyHash: 'old' })}\n`) }, 'bounded-once'],
  ['Scope in a directory that is not in the repository', { proposal: { Scope: 'lists exactly db/migrations/x.js' } }, 'scope-unresolved', /does not exist/],
  ['Scope an absolute path', { proposal: { Scope: 'lists exactly /etc/passwd.js' } }, 'scope-unresolved'],
  ['Scope a drive-letter path', { proposal: { Scope: 'lists exactly E:/Endzone-Empire/server/db/migrations/x.js' } }, 'scope-unresolved'],
  ['Scope a basename only', { proposal: { Scope: 'lists exactly `20260929000001_fix.js` and `foo.service.js`' } }, 'scope-unresolved', /names no directory/],
  ['Scope with a .. segment', { proposal: { Scope: 'lists exactly server/services/../db/migrations/x.js' } }, 'scope-unresolved'],
  ['Scope a directory', { proposal: { Scope: 'lists exactly `server/services/`' } }, 'scope-unresolved'],
  ['Scope with a line anchor (#L12) on a risk file', { proposal: { Scope: 'lists exactly `server/modules/auth.js#L12`' } }, 'scope-risk-path', /auth/],
  ['Scope with :12:5 on a risk file', { proposal: { Scope: 'lists exactly `server/modules/auth.js:12:5`' } }, 'scope-risk-path'],
  ['Scope with :L12 on a risk file', { proposal: { Scope: 'lists exactly `server/modules/auth.js:L12`' } }, 'scope-risk-path'],
  ['Scope with a line range on a risk file', { proposal: { Scope: 'lists exactly `server/modules/auth.js:12-30`' } }, 'scope-risk-path'],
  ['Scope with an @sha suffix', { proposal: { Scope: 'lists exactly `server/modules/auth.js@abc1234`' } }, 'scope-unresolved'],
  ['Scope with a doubled slash', { proposal: { Scope: 'lists exactly `server/modules//auth.js`' } }, 'scope-unresolved'],
  ['Scope with a dot segment', { proposal: { Scope: 'lists exactly `server/./modules/auth.js`' } }, 'scope-unresolved'],
  ['Scope a risk file in another case (Auth.js)', { proposal: { Scope: 'lists exactly `server/modules/Auth.js`' } }, 'scope-risk-path'],
  ['Scope a risk file in another case (auth.JS)', { proposal: { Scope: 'lists exactly `server/modules/auth.JS`' } }, 'scope-risk-path'],
  ['Scope a file that differs only in case from an existing one', { files: { 'server/services/Foo.js': 'x' }, proposal: { Scope: 'lists exactly `server/services/foo.js`' } }, 'scope-unresolved', /differs only in case/],
  ['Scope a markdown link', { proposal: { Scope: 'lists exactly [auth](server/services/foo.js)' } }, 'scope-unresolved'],
  ['Scope with a prose token (etc)', { proposal: { Scope: 'lists exactly `server/services/foo.js`, etc' } }, 'scope-unresolved', /not a path/],
  ['Scope with an ellipsis', { proposal: { Scope: 'lists exactly `server/services/foo.js` and ...' } }, 'scope-unresolved'],
  ['Scope with a trailing description', { proposal: { Scope: 'lists exactly `server/services/foo.js` and the pool module' } }, 'scope-unresolved'],
  ['Scope a pattern', { proposal: { Scope: 'lists exactly `server/services/*.js`' } }, 'scope-unresolved'],
  ['Scope no path at all', { proposal: { Scope: 'the foo service' } }, 'scope-unresolved'],
  ['Scope a migration (the real Endzone carve-out)', { proposal: { Scope: 'lists exactly `server/db/migrations/0099_fix.sql` and `server/test/foo.test.js`' } }, 'scope-carve-out', /server\/db\/migrations\/0099_fix\.sql/],
  ['Scope a knexfile', { proposal: { Scope: 'lists exactly `server/knexfile.js`' } }, 'scope-carve-out', /knexfile/],
  ['Scope a workflow', { proposal: { Scope: 'lists exactly `.github/workflows/ci.yml`' } }, 'scope-carve-out'],
  ['Scope the auth module (a real risk-trigger path)', { proposal: { Scope: 'lists exactly `server/modules/auth.js`' } }, 'scope-risk-path', /auth/],
  ['Scope the advisory lock (a real risk-trigger path)', { proposal: { Scope: 'lists exactly `server/modules/advisoryLock.js`' } }, 'scope-risk-path', /concurrency/],
  ['Scope the scoring engine (a real risk-trigger path)', { proposal: { Scope: 'lists exactly `server/services/matchupScoring.service.js`' } }, 'scope-risk-path', /data-integrity/],
  ['Scope a file whose content holds FOR UPDATE', { files: { 'server/services/foo.js': 'const rows = await db.raw("SELECT * FROM t FOR UPDATE");' } }, 'scope-risk-pattern', /FOR UPDATE/],
  ['a body with 2 premises and a proposal block with 1', { body: `${B_BODY}server/db/x.js:3: x is set @abc1234\n` }, 'premises-unverified', /states 2 premise/],
  ['a proposal block with 2 lines under a body with 1', { proposal: { Premises: [PREMISE_LINE, '  server/db/x.js:3: x is set @abc1234 verified @def5678'] } }, 'premises-unverified', /states 1 premise/],
  ['a body that lacks the Premises heading', { body: 'The foo page crashes.\n' }, 'no-premises-heading'],
  ['Premises none stated while the body states one', { proposal: { Premises: 'none stated' } }, 'premises-unverified', /states 1 premise/],
  ['a proposal premise the body never states', { proposal: { Premises: ['  server/services/bar.js:9: bar reads a null @abc1234 verified @def5678'] } }, 'premises-unverified', /matches no premise/],
  ['a false premise', { proposal: { Premises: ['  server/services/foo.js:10: foo reads a null @abc1234 false: the code guards it at line 9'] } }, 'premises-unverified'],
  ['an unstamped premise', { proposal: { Premises: ['  server/services/foo.js:10: foo reads a null @abc1234'] } }, 'premises-unverified'],
  ['a premise verified at another sha', { proposal: { Premises: ['  server/services/foo.js:10: foo reads a null @abc1234 verified @0123456'] } }, 'premises-unverified', /premises-sha/],
  ['a proposal recorded without --premises-sha', { recordOver: { premisesSha: undefined } }, 'premises-unverified', /premises-sha/],
  ['the proposal comment edited after it was recorded', { proposalOver: { lastEditedAt: '2026-09-29T09:30:00.000Z' } }, 'edited-after-approval', /proposal-edited/],
  ['the issue body changed since the proposal', { issueOver: { body: 'The body was edited after the proposal.' } }, 'body-changed'],
  ['the recorded proposal comment is not in the thread', { recordOver: { commentUrl: 'https://github.com/owner/repo/issues/7#issuecomment-9999' } }, 'stale-proposal'],
  ['a newer proposal in the thread than the ledger\'s', { extraComments: [{ ...comment(FLEET, '## Triage proposal (advisory)\nClassification: bug', '2026-09-29T09:10:00.000Z'), url: 'https://github.com/owner/repo/issues/7#issuecomment-5002' }] }, 'stale-proposal'],
  ['a proposal recorded against a wake (an escalation ruling)', { recordOver: { recordId: 'endzone:issue-7' } }, 'escalation', /wake/],
  ['a stale-premise restatement', { recordOver: { reason: 'stale-premise', premise: 'server/x.js:1: y @abc1234' } }, 'needs-approval', /stale-premise/],
  ['a tenant with no carve-outs and no risk triggers', { tenantOver: { carveOuts: [], riskTriggers: {} } }, 'tenant-no-carve-outs'],
];

test('#210: every leaf of the class is refused with its own code, and a refusal changes nothing', () => {
  for (const [name, options, code, pattern] of LEAVES) {
    const world = boundedRoot(options);
    try { refusal(world, code, pattern); } catch (error) { throw new Error(`${name}: ${error.message}`); }
  }
});

test('#210: a decision-needed wake that preceded the proposal, consumed or not, is an escalation ruling and is refused', () => {
  const world = boundedRoot();
  fs.writeFileSync(path.join(world.root, 'state', 'watch', 'wake-outbox.jsonl'), `${JSON.stringify({ at: '2026-09-29T08:00:00.000Z', recordId: 'endzone:issue-7', wake: 'decision-needed', evidence: 'x' })}\n`);
  refusal(world, 'escalation', /wake/);
});

test('#210: a ticket with a closed blocked-by edge, or a body whose Premises section says none, is readied', () => {
  const closed = boundedRoot({ issueOver: { blockedBy: [{ number: 1745, state: 'CLOSED' }] } });
  assert.equal(closed.door().readied, true);
  const none = boundedRoot({ body: 'The foo page crashes.\n\n## Premises\n\nnone\n', proposal: { Premises: 'none stated' } });
  assert.equal(none.door().readied, true);
  const withBlock = boundedRoot({ body: 'The foo page crashes.\n\n## Premises\n\nnone\n' });
  assert.throws(() => withBlock.door(), (error) => error.condition === 'premises-unverified' && /states no premises/.test(error.message));
});

test('#210: every refusal names all of its failing conditions, and the first is the machine-readable one', () => {
  const world = boundedRoot({ proposal: { Tier: 'opus', Repro: 'none' }, labels: ['bug', 'triage-proposed', 'held'] });
  const codes = codesOf(world);
  for (const code of ['labels', 'no-repro']) assert.ok(codes.includes(code), code);
  assert.equal(new Set(codes).size, codes.length, 'each listed once');
});

// Fleet #350: the Tier line is retired. A bounded ready does not need one, a leftover one is ignored,
// and the page and the ledger row carry no tier field.
test('fleet #350: a bounded ready takes a proposal with no Tier line or a leftover one, and records no tier', () => {
  for (const proposal of [{ Tier: null }, { Tier: 'opus' }]) {
    const world = boundedRoot({ proposal });
    assert.equal(world.door().readied, true, `Tier ${JSON.stringify(proposal)}`);
    const row = readLedger(world.root, world.tenant).find((entry) => entry.kind === 'bounded-ready');
    assert.equal(Object.prototype.hasOwnProperty.call(row, 'tier'), false, 'the row records no tier');
  }
});

test('#210: at most 5 bounded readies per tenant per Central day; the sixth is refused, and a vetoed one still counts', () => {
  const rowsAt = (times) => times.map((at, index) => ({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', issue: 101 + index, at, actor: 'principal' }));
  const seedRows = (times, extra = []) => (root) => fs.appendFileSync(triage.ledgerPath(root, 'endzone'), [...rowsAt(times), ...extra].map((row) => `${JSON.stringify(row)}\n`).join(''));
  const five = ['2026-09-29T05:30:00.000Z', '2026-09-29T08:00:00.000Z', '2026-09-29T13:00:00.000Z', '2026-09-29T14:00:00.000Z', '2026-09-29T14:30:00.000Z'];
  refusal(boundedRoot({ seed: seedRows(five, [{ schemaVersion: 1, kind: 'veto', tenant: 'endzone', issue: 105, at: '2026-09-29T14:40:00.000Z', actor: 'principal', by: OWNER }]) }), 'daily-cap', /5/);
  // 04:30Z on 09-29 is 23:30 CDT the day before: four on this Central day leave room for a fifth.
  const world = boundedRoot({ seed: seedRows(['2026-09-29T04:30:00.000Z', ...five.slice(1)]) });
  assert.equal(world.door().readied, true);
});

test('#210: no tenant flag, no bounded ready: Nidus and any tenant Cory has not enabled are refused without a GitHub read; a standing suspension refuses too', () => {
  const unflagged = boundedRoot({ flag: false });
  assert.throws(() => unflagged.door({ fixture: undefined, issues: undefined, runner: () => { throw new Error('no GitHub read may happen'); } }), (error) => error.code === 'BOUNDED_REFUSED' && error.condition === 'flag-absent');
  assert.equal(unflagged.pages.length, 0);
  refusal(boundedRoot({ flag: false }), 'flag-absent', /bounded-authority-endzone/);
  refusal(boundedRoot({ tenant: 'nidus', flag: false }), 'flag-absent');
  refusal(boundedRoot({ suspended: true }), 'suspended', /removing/);
  const world = boundedRoot({ flag: false });
  fs.writeFileSync(path.join(world.root, 'state', 'flags', 'bounded-authority-nidus'), '');
  refusal(world, 'flag-absent');
});

test('#210: a second ready on the same proposal, or a ready on an issue with no proposal, is refused', () => {
  const world = boundedRoot();
  world.door();
  world.calls.length = 0;
  world.pages.length = 0;
  // The standing row with its label present: nothing more to do (and the label in the fixture is what the door sees).
  fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, labels: ['bug', 'ready-for-agent'] }]));
  refusal(world, 'bounded-once', /already has its bounded ready/);
  const none = boundedRoot();
  assert.throws(() => bounded.boundedReady({ root: none.root, tenant: 'endzone', issue: 8, issues: [issue(8, { labels: ['bug'] })], now: BNOW, runner: none.runner, send: none.send, repo: none.repo }), (error) => error.condition === 'no-open-proposal');
});

test('#210: record cannot write a bounded ready, a veto or a suspension; only the doors can', () => {
  const world = boundedRoot();
  for (const kind of ['bounded-ready', 'veto', 'suspended']) {
    assert.throws(() => cli(['record', '--root', world.root, '--tenant', 'endzone', '--kind', kind, '--issue', '7', '--now', BNOW]), (error) => error.code === 'USAGE' && /door/.test(error.message), kind);
  }
});

test('#210: a bounded ready never enters the unchanged ratio that earned the authority', () => {
  const root = rootDir();
  const at = (day) => `2026-09-${String(day).padStart(2, '0')}T10:00:00.000Z`;
  for (let n = 1; n <= 10; n += 1) {
    recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: n, bodyHash: `h${n}`, commentUrl: `https://x/${n}`, model: 'fable', now: at(n) });
    recordEntry({ root, tenant: 'endzone', kind: n === 10 ? 'approved-with-edits' : 'approved', issue: n, by: OWNER, edits: n === 10 ? 'narrower scope' : undefined, now: `2026-09-${String(n).padStart(2, '0')}T11:00:00.000Z` });
  }
  const before = projectTriage({ entries: readLedger(root, 'endzone'), now: NOW });
  for (const n of [21, 22, 23]) {
    recordEntry({ root, tenant: 'endzone', kind: 'proposed', issue: n, bodyHash: `h${n}`, commentUrl: `https://x/${n}`, model: 'fable', now: '2026-09-11T10:00:00.000Z' });
    recordEntry({ root, tenant: 'endzone', kind: 'bounded-ready', issue: n, bodyHash: `h${n}`, now: '2026-09-11T10:05:00.000Z' });
  }
  recordEntry({ root, tenant: 'endzone', kind: 'veto', issue: 23, by: OWNER, now: '2026-09-11T11:00:00.000Z' });
  const after = projectTriage({ entries: readLedger(root, 'endzone'), now: NOW });
  assert.deepEqual(after.allTime, before.allTime);
  assert.deepEqual(after.window, before.window);
  assert.equal(after.graduation.decided, before.graduation.decided);
  assert.equal(after.graduation.unchangedRatio, 0.9);
  assert.deepEqual(after.pending.map((entry) => entry.issue), [23], 'the vetoed proposal is awaiting Approval again; the two standing bounded readies are not pending');
});

test('#210: an owner Veto is an item on the Principal\'s frontier; the veto door removes the ready label, records the veto and returns the proposal to awaiting Approval', () => {
  const world = boundedRoot();
  world.door();
  const readyLabelled = { ...world.bug, labels: ['bug', 'ready-for-agent'] };
  fs.writeFileSync(world.fixture, JSON.stringify([readyLabelled]));
  // Nothing to do while the owner has said nothing.
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:30:00.000Z' }).eligible, []);
  const vetoComment = { id: 'v1', url: 'https://github.com/owner/repo/issues/7#issuecomment-6001', author: OWNER, createdAt: '2026-09-29T15:20:00.000Z', body: 'Veto: this needs a design call first.' };
  fs.writeFileSync(world.fixture, JSON.stringify([{ ...readyLabelled, comments: [...world.bug.comments, vetoComment] }]));
  const frontier = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:30:00.000Z' });
  assert.equal(frontier.eligible.length, 1);
  assert.equal(frontier.eligible[0].kind, 'veto');
  assert.equal(frontier.eligible[0].number, 7);
  assert.equal(frontier.eligible[0].commentUrl, vetoComment.url);
  world.calls.length = 0;
  const vetoed = bounded.vetoReady({ root: world.root, tenant: 'endzone', issue: 7, fixture: world.fixture, now: '2026-09-29T15:31:00.000Z', runner: (exe, args) => { world.calls.push([exe, ...args]); return ''; } });
  assert.equal(vetoed.vetoed, true);
  assert.deepEqual(world.calls, [['gh', 'issue', 'edit', '7', '-R', 'owner/repo', '--remove-label', 'ready-for-agent', '--add-label', 'triage-proposed']]);
  const rows = readLedger(world.root, 'endzone');
  const veto = rows.find((entry) => entry.kind === 'veto');
  assert.equal(veto.issue, 7);
  assert.equal(veto.by, OWNER);
  assert.equal(veto.commentUrl, vetoComment.url);
  assert.deepEqual(projectTriage({ entries: rows, now: '2026-09-29T16:00:00.000Z' }).pending.map((entry) => entry.issue), [7], 'awaiting Approval again');
  assert.deepEqual(require('../bin/assignment').plannerInputs({ root: world.root, tenant: 'endzone', tenantConfig: {} }).boundedReadies, []);
  assert.ok(!fs.existsSync(path.join(world.root, 'state', 'flags', 'bounded-authority-suspended-endzone')), 'a Veto suspends nothing');
  // B1: the issue is Cory's now. The door will not ready it a second time, however the proposal reads.
  fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, comments: [...world.bug.comments, vetoComment] }]));
  assert.throws(() => world.door({ now: '2026-09-29T17:00:00.000Z' }), (error) => error.condition === 'bounded-once' || error.condition === 'owner-spoke');
});

test('#210 m4: an Approval said before a Veto does not finalize what the Veto withdrew; a newer one does', () => {
  const world = boundedRoot();
  world.door();
  const approved = comment(OWNER, 'Approved', '2026-09-29T15:10:00.000Z', 'appr1');
  const vetoComment = { id: 'v1', url: 'https://github.com/owner/repo/issues/7#issuecomment-6001', author: OWNER, createdAt: '2026-09-29T15:20:00.000Z', body: 'Veto' };
  const thread = (labels, more = []) => fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, labels, comments: [...world.bug.comments, approved, vetoComment, ...more] }]));
  // propose, bounded ready, Approved, Veto: the veto item is all there is.
  thread(['bug', 'ready-for-agent']);
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:30:00.000Z' }).eligible.map((item) => item.kind), ['veto']);
  const dry = bounded.vetoReady({ root: world.root, tenant: 'endzone', issue: 7, fixture: world.fixture, now: '2026-09-29T15:31:00.000Z', effects: false });
  assert.equal(dry.recorded, false);
  assert.ok(!readLedger(world.root, 'endzone').some((entry) => entry.kind === 'veto'), 'a dry veto records nothing');
  bounded.vetoReady({ root: world.root, tenant: 'endzone', issue: 7, fixture: world.fixture, now: '2026-09-29T15:31:00.000Z', runner: world.runner });
  thread(['bug', 'triage-proposed']);
  const after = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:40:00.000Z' });
  assert.deepEqual(after.eligible, [], 'the earlier Approved is older than the veto row');
  assert.deepEqual(triage.finalizeApprovals({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:40:00.000Z' }).finalized, []);
  // A fresh Approved after the veto is an ordinary Approval again.
  thread(['bug', 'triage-proposed'], [comment(OWNER, 'Approved', '2026-09-29T16:10:00.000Z', 'appr2')]);
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T16:20:00.000Z' }).eligible.map((item) => item.kind), ['approval']);
});

test('#210 (#207 clause 1): a standing bounded ready plus a later Approved: finalize leaves it decided and the frontier\'s approval step lists nothing', () => {
  const world = boundedRoot();
  world.door();
  fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, labels: ['bug', 'ready-for-agent'], comments: [...world.bug.comments, comment(OWNER, 'Approved', '2026-09-29T15:10:00.000Z')] }]));
  const result = triage.finalizeApprovals({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:20:00.000Z' });
  assert.deepEqual(result.finalized, []);
  assert.deepEqual(result.left.map((entry) => [entry.issue, entry.reason]), [[7, 'decided']]);
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:20:00.000Z' }).eligible, []);
});

test('#210: the veto door refuses when the owner has not vetoed, when only the fleet says Veto, and when there is no standing bounded ready', () => {
  const world = boundedRoot();
  world.door();
  const veto = (over = {}) => bounded.vetoReady({ root: world.root, tenant: 'endzone', issue: 7, fixture: world.fixture, now: '2026-09-29T15:31:00.000Z', runner: () => { throw new Error('no label change may happen'); }, ...over });
  assert.throws(() => veto(), (error) => error.code === 'TRIAGE_NO_VETO');
  const fleetOnly = { ...world.bug, labels: ['bug', 'ready-for-agent'], comments: [...world.bug.comments, { id: 'v1', url: 'https://x/v1', author: FLEET, createdAt: '2026-09-29T15:20:00.000Z', body: 'Veto: pretending to be the owner' }] };
  fs.writeFileSync(world.fixture, JSON.stringify([fleetOnly]));
  assert.throws(() => veto(), (error) => error.code === 'TRIAGE_NO_VETO');
  const early = { ...fleetOnly, comments: [{ id: 'v0', url: 'https://x/v0', author: OWNER, createdAt: '2026-09-29T14:00:00.000Z', body: 'Veto: before the ready' }, ...world.bug.comments] };
  fs.writeFileSync(world.fixture, JSON.stringify([early]));
  assert.throws(() => veto(), (error) => error.code === 'TRIAGE_NO_VETO', 'a Veto before the ready withdraws nothing');
  const unreadied = boundedRoot();
  assert.throws(() => bounded.vetoReady({ root: unreadied.root, tenant: 'endzone', issue: 7, fixture: unreadied.fixture, now: BNOW, runner: () => '' }), (error) => error.code === 'TRIAGE_NO_BOUNDED_READY');
});

// ---------------------------------------------------------------------------
// Spec fleet #193 (#211): Bounded authority suspends itself on failure evidence.
// The suspension scan (bin/bounded-authority.js, run by the bounded-ready door and by
// the daily summary) reads the triage ledger, the event ledger, the findings artifacts
// and the tenant's bugs, and writes the suspension flag on:
//   - an escalation or a send-back on a bounded ticket marked `criteria-defect`
//     (the escalation reason, or a finding category), never free text;
//   - a bug (open or closed) whose escape names a PR that delivered a bounded ticket.
// A Veto is not evidence. Only removing the flag lifts a suspension.
// ---------------------------------------------------------------------------
const workState = require('../bin/work-state');

const SUSPENDED_FLAG = (root) => path.join(root, 'state', 'flags', 'bounded-authority-suspended-endzone');
const AFTER_READY = '2026-09-29T17:05:00.000Z';   // past the 2 hour window that started at BNOW

// A bounded ready on issue 7 (through the door) and its Work record on PR 1007, implementing.
function readiedUnit(over = {}) {
  const world = boundedRoot(over);
  world.door();
  const id = 'endzone:issue-7';
  workState.createRecord({ root: world.root, id, tenant: 'endzone', issue: 7, state: 'implementing', github: { issueNumber: 7, prNumber: 1007 }, actor: 'test', idempotencyKey: 'c-7', now: AFTER_READY });
  return { ...world, id };
}

function escalate(world, { reason, now = '2026-09-29T18:00:00.000Z', id = world.id, key = 'esc-7', evidence = 'wake:decision-needed; the acceptance criteria contradict each other', revision = 1 } = {}) {
  return workState.transitionRecord({ root: world.root, id, to: 'escalated', expectedRevision: revision, evidence, ...(reason ? { reason } : {}), idempotencyKey: key, actor: 'pl-endzone', now });
}

// A record walked to review with a formal review whose artifact carries `category`, then sent back.
function sendBack(world, category, { now = '2026-09-29T19:00:00.000Z', from = 1, tag = '' } = {}) {
  const at = (minutes) => new Date(new Date(now).getTime() + minutes * 60000).toISOString();
  let revision = from;
  for (const [index, to] of ['pr-open', 'ci-wait', 'review'].entries()) {
    revision = workState.transitionRecord({ root: world.root, id: world.id, to, expectedRevision: revision, idempotencyKey: `s-${tag}${to}`, actor: 'pr-watch', evidence: to, now: at(index) }).revision;
  }
  const relative = 'state/reviews/endzone_issue-7/formal-001.json';
  fs.mkdirSync(path.join(world.root, 'state', 'reviews', 'endzone_issue-7'), { recursive: true });
  fs.writeFileSync(path.join(world.root, relative), JSON.stringify({ findings: [{ id: 'f1', severity: 'major', category, status: 'open', summary: 'the criterion cannot be met as written' }] }));
  revision = workState.recordReview({ root: world.root, id: world.id, expectedRevision: revision, actor: 'pl-endzone', idempotencyKey: `formal-${tag}7`, now: at(4), review: { kind: 'formal', headSha: (tag ? 'b' : 'a').repeat(40), artifact: relative } }).revision;
  return workState.transitionRecord({ root: world.root, id: world.id, to: 'revision', expectedRevision: revision, idempotencyKey: `back-${tag}7`, actor: 'pl-endzone', evidence: 'sent back with the findings artifact', now: at(6) });
}

function suspensionRows(world) { return readLedger(world.root, 'endzone').filter((entry) => entry.kind === 'suspended'); }

test('#211: an escalation marked criteria-defect on a bounded ticket writes the suspension flag and its ledger row; the door then refuses', () => {
  const world = readiedUnit();
  escalate(world, { reason: 'criteria-defect' });
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(world.root)));
  const scan = bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' });
  assert.equal(scan.suspended, true);
  assert.equal(scan.wrote, true);
  const flag = JSON.parse(fs.readFileSync(SUSPENDED_FLAG(world.root), 'utf8'));
  assert.equal(flag.tenant, 'endzone');
  assert.equal(flag.cause, 'escalation');
  assert.equal(flag.issue, 7);
  assert.equal(flag.at, '2026-09-29T18:05:00.000Z');
  const rows = suspensionRows(world);
  assert.equal(rows.length, 1);
  assert.equal(rows[0].cause, 'escalation');
  assert.equal(rows[0].standing, false);
  assert.deepEqual(rows[0].evidenceIds, ['escalation:endzone:issue-7:criteria-defect'], 'ids name the cause, not the event');
  const another = boundedRoot();
  fs.copyFileSync(SUSPENDED_FLAG(world.root), SUSPENDED_FLAG(another.root));
  refusal(another, 'suspended');
  const again = bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T18:10:00.000Z' });
  assert.equal(again.wrote, false);
  assert.equal(suspensionRows(world).length, 1);
});

test('#211: the bounded-ready door scans first, so evidence that arrived since the last scan stops the very next ready', () => {
  const world = readiedUnit();
  escalate(world, { reason: 'criteria-defect' });
  const other = issue(8, { labels: ['bug', 'triage-proposed'], body: B_BODY, comments: [{ id: 'p8', url: 'https://github.com/owner/repo/issues/8#issuecomment-8001', author: FLEET, createdAt: '2026-09-29T09:30:00.000Z', body: proposalBody() }] });
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 8, bodyHash: triage.normalizeIssue(other).bodyHash, commentUrl: 'https://github.com/owner/repo/issues/8#issuecomment-8001', model: 'fable', premisesSha: PREMISE_SHA, now: '2026-09-29T09:30:01.000Z' });
  fs.writeFileSync(world.fixture, JSON.stringify([world.bug, other]));
  assert.throws(() => bounded.boundedReady({ root: world.root, tenant: 'endzone', issue: 8, fixture: world.fixture, now: '2026-09-29T18:30:00.000Z', runner: world.runner, send: () => ({ ok: true }), repo: world.repo }), (error) => error.condition === 'suspended');
  assert.ok(fs.existsSync(SUSPENDED_FLAG(world.root)), 'the door wrote the flag it found evidence for');
});

test('#211: a send-back on a bounded ticket whose finding category is criteria-defect suspends; any other category does not', () => {
  const marked = readiedUnit();
  sendBack(marked, 'criteria-defect');
  assert.equal(bounded.scanSuspension({ root: marked.root, tenant: 'endzone', now: '2026-09-29T20:00:00.000Z' }).suspended, true);
  assert.equal(suspensionRows(marked)[0].cause, 'send-back');
  assert.match(suspensionRows(marked)[0].evidenceIds[0], /^send-back:endzone:issue-7:state\/reviews\/endzone_issue-7\/formal-001\.json$/);
  const ordinary = readiedUnit();
  sendBack(ordinary, 'correctness');
  const scan = bounded.scanSuspension({ root: ordinary.root, tenant: 'endzone', now: '2026-09-29T20:00:00.000Z' });
  assert.equal(scan.suspended, false);
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(ordinary.root)));
});

test('#211 m5: a walk-back that re-emits a send-back for the same artifact is the same evidence and does not re-suspend after the flag is removed', () => {
  const world = readiedUnit();
  sendBack(world, 'criteria-defect');
  bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T20:00:00.000Z' });
  fs.rmSync(SUSPENDED_FLAG(world.root));
  // pr-watch walks the record back to review and the lead sends it back again over the same artifact.
  const record = workState.getRecord({ root: world.root, id: world.id });
  sendBack(world, 'criteria-defect', { now: '2026-09-30T09:00:00.000Z', from: record.revision, tag: 'r2-' });
  const scan = bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-30T10:00:00.000Z' });
  assert.equal(scan.suspended, false, 'the same cause Cory already ruled on');
  assert.equal(suspensionRows(world).length, 1);
});

test('#211: an escalation without the named reason is not a criteria mark, whatever its free text says, and another named reason is not one either', () => {
  const world = readiedUnit();
  escalate(world, { evidence: 'wake:decision-needed; criteria-defect: the criteria were wrong' });
  const scan = bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' });
  assert.equal(scan.suspended, false);
  assert.deepEqual(scan.evidence, []);
  const stale = readiedUnit();
  workState.transitionRecord({ root: stale.root, id: stale.id, to: 'escalated', expectedRevision: 1, evidence: 'wake:decision-needed; a premise moved', reason: 'stale-premise', premise: 'server/x.js:1: y @abc1234', idempotencyKey: 'esc-stale', actor: 'pl-endzone', now: '2026-09-29T18:00:00.000Z' });
  assert.equal(bounded.scanSuspension({ root: stale.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' }).suspended, false, 'stale-premise is not a criteria mark');
});

test('#211: a criteria mark on a ticket that was not readied under Bounded authority, or before its ready, suspends nothing', () => {
  const world = boundedRoot();
  workState.createRecord({ root: world.root, id: 'endzone:issue-7', tenant: 'endzone', issue: 7, state: 'implementing', github: { issueNumber: 7, prNumber: 1007 }, actor: 'test', idempotencyKey: 'c-7', now: AFTER_READY });
  escalate({ ...world, id: 'endzone:issue-7' }, { reason: 'criteria-defect' });
  assert.equal(bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' }).suspended, false);
  const early = boundedRoot();
  workState.createRecord({ root: early.root, id: 'endzone:issue-7', tenant: 'endzone', issue: 7, state: 'implementing', github: { issueNumber: 7, prNumber: 1007 }, actor: 'test', idempotencyKey: 'c-7', now: '2026-09-29T08:00:00.000Z' });
  escalate({ ...early, id: 'endzone:issue-7' }, { reason: 'criteria-defect', now: '2026-09-29T08:30:00.000Z' });
  // The ready is recorded after the mark (a raw row: the door itself would refuse a ticket with a Work record).
  fs.appendFileSync(triage.ledgerPath(early.root, 'endzone'), `${JSON.stringify({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', issue: 7, at: BNOW, actor: 'principal', bodyHash: early.bodyHash })}
`);
  assert.equal(bounded.scanSuspension({ root: early.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' }).suspended, false);
});

function escapedBug({ number = 8, form = null, line = null, state = 'OPEN', createdAt = '2026-09-30T00:00:00.000Z', heading = '## Triage proposal (advisory)', comments } = {}) {
  const body = form === null ? 'Something broke after a fleet PR.' : `### What happened\n\nboom\n\n### Escaped from PR #\n\n${form}\n`;
  const proposal = line === null ? [] : [{ id: `p${number}`, url: `https://github.com/owner/repo/issues/${number}#issuecomment-${number}001`, author: FLEET, createdAt: '2026-09-30T09:00:00.000Z', body: `${heading}\nClassification: bug\nEscaped from: ${line}` }];
  return { ...issue(number, { labels: ['bug'], body, createdAt, comments: comments || proposal }), state };
}

test('#211: a bug, open or closed, whose escape names the PR that delivered a bounded ticket writes the suspension flag: the form field, or the proposal line read leniently', () => {
  for (const [label, bug] of [
    ['a closed bug with the form field 1007', escapedBug({ form: '1007', state: 'CLOSED' })],
    ['an open bug with the proposal line #1007', escapedBug({ line: '#1007' })],
    ['a proposal line "PR #1007"', escapedBug({ line: 'PR #1007' })],
    ['a proposal line "1007"', escapedBug({ line: '1007' })],
    ['a Ruling that restates it', escapedBug({ line: '#1007', heading: '## Ruling' })],
  ]) {
    const world = readiedUnit();
    const scan = bounded.scanSuspension({ root: world.root, tenant: 'endzone', issues: [world.bug, bug], now: '2026-09-30T10:00:00.000Z' });
    assert.equal(scan.suspended, true, label);
    const flag = JSON.parse(fs.readFileSync(SUSPENDED_FLAG(world.root), 'utf8'));
    assert.equal(flag.cause, 'escape');
    assert.equal(flag.issue, 7);
    assert.equal(flag.bug, 8);
    assert.equal(flag.pr, 1007);
    assert.deepEqual(suspensionRows(world)[0].evidenceIds, ['escape:8:1007']);
  }
});

test('#211: Escaped from another PR, none or unknown, a bug older than the ready, a non-bug, or bugs the scan was not shown, does not suspend', () => {
  for (const [label, bug] of [
    ['another PR', escapedBug({ line: '#999' })],
    ['none', escapedBug({ line: 'none' })],
    ['unknown', escapedBug({ line: 'unknown' })],
    ['a bug that predates the ready', escapedBug({ form: '1007', createdAt: '2026-09-20T00:00:00.000Z' })],
    ['an issue without the bug label', { ...escapedBug({ form: '1007' }), labels: ['question'] }],
  ]) {
    const world = readiedUnit();
    assert.equal(bounded.scanSuspension({ root: world.root, tenant: 'endzone', issues: [world.bug, bug], now: '2026-09-30T10:00:00.000Z' }).suspended, false, label);
  }
  const world = readiedUnit();
  assert.equal(bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-30T10:00:00.000Z' }).suspended, false, 'with no bugs to read the local evidence alone decides');
});

test('#211: a bug filed from the formal review of its own escaped-from PR is a review follow-up and does not suspend; without the citation it does (ruled 2026-10-09)', () => {
  const followUp = { ...escapedBug({ form: '1007' }), body: 'Follow-up from the formal review of PR #1007: the guard misses an empty list.\n\n### Escaped from PR #\n\n1007\n' };
  const held = readiedUnit();
  assert.equal(bounded.scanSuspension({ root: held.root, tenant: 'endzone', issues: [held.bug, followUp], now: '2026-09-30T10:00:00.000Z' }).suspended, false);
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(held.root)));
  const escaped = readiedUnit();
  assert.equal(bounded.scanSuspension({ root: escaped.root, tenant: 'endzone', issues: [escaped.bug, escapedBug({ form: '1007' })], now: '2026-09-30T10:00:00.000Z' }).suspended, true);
});

test('#211: a Veto does not suspend', () => {
  const world = readiedUnit();
  const vetoedIssue = { ...world.bug, labels: ['bug', 'ready-for-agent'], comments: [...world.bug.comments, { id: 'v1', url: 'https://github.com/owner/repo/issues/7#issuecomment-6001', author: OWNER, createdAt: '2026-09-29T15:20:00.000Z', body: 'Veto: not now.' }] };
  fs.writeFileSync(world.fixture, JSON.stringify([vetoedIssue]));
  bounded.vetoReady({ root: world.root, tenant: 'endzone', issue: 7, fixture: world.fixture, now: '2026-09-29T15:31:00.000Z', runner: world.runner });
  const scan = bounded.scanSuspension({ root: world.root, tenant: 'endzone', issues: [vetoedIssue], now: '2026-09-29T16:00:00.000Z' });
  assert.equal(scan.suspended, false);
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(world.root)));
  assert.equal(suspensionRows(world).length, 0);
});

test('#211: only removing the flag lifts a suspension, and the same evidence never suspends twice; new evidence does', () => {
  const world = readiedUnit();
  escalate(world, { reason: 'criteria-defect' });
  bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' });
  assert.equal(bounded.isSuspended(world.root, 'endzone'), true);
  bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-10-05T00:00:00.000Z' });
  assert.equal(bounded.isSuspended(world.root, 'endzone'), true);
  fs.rmSync(SUSPENDED_FLAG(world.root));
  const lifted = bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-10-05T00:00:00.000Z' });
  assert.equal(lifted.suspended, false, 'the evidence Cory already ruled on does not re-suspend');
  assert.equal(suspensionRows(world).length, 1);
  fs.appendFileSync(triage.ledgerPath(world.root, 'endzone'), `${JSON.stringify({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', issue: 12, at: '2026-10-05T01:00:00.000Z', actor: 'principal', bodyHash: 'h12' })}\n`);
  workState.createRecord({ root: world.root, id: 'endzone:issue-12', tenant: 'endzone', issue: 12, state: 'implementing', github: { issueNumber: 12, prNumber: 1012 }, actor: 'test', idempotencyKey: 'c-12', now: '2026-10-05T04:00:00.000Z' });
  escalate({ ...world, id: 'endzone:issue-12' }, { reason: 'criteria-defect', now: '2026-10-05T05:00:00.000Z', key: 'esc-12' });
  const again = bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-10-05T06:00:00.000Z' });
  assert.equal(again.suspended, true);
  assert.equal(suspensionRows(world).length, 2);
  assert.equal(suspensionRows(world)[1].issue, 12);
});

test('#211: evidence that arrives while a suspension stands is recorded once and does not re-suspend after the flag is removed', () => {
  const world = readiedUnit();
  escalate(world, { reason: 'criteria-defect' });
  bounded.scanSuspension({ root: world.root, tenant: 'endzone', now: '2026-09-29T18:05:00.000Z' });
  const bug = escapedBug({ line: '#1007' });
  const during = bounded.scanSuspension({ root: world.root, tenant: 'endzone', issues: [world.bug, bug], now: '2026-09-30T10:00:00.000Z' });
  assert.equal(during.wrote, false, 'the flag already stands');
  const rows = suspensionRows(world);
  assert.equal(rows.length, 2);
  assert.equal(rows[1].standing, true, 'logged as evidence, not counted as a second suspension');
  fs.rmSync(SUSPENDED_FLAG(world.root));
  assert.equal(bounded.scanSuspension({ root: world.root, tenant: 'endzone', issues: [world.bug, bug], now: '2026-09-30T11:00:00.000Z' }).suspended, false);
});

test('#211: bounded-scan is a triage door: it runs the scan from the CLI against a fixture', () => {
  const world = readiedUnit();
  escalate(world, { reason: 'criteria-defect' });
  const out = cli(['bounded-scan', '--root', world.root, '--tenant', 'endzone', '--fixture', world.fixture, '--now', '2026-09-29T18:05:00.000Z']);
  assert.equal(out.suspended, true, 'it reports what it would suspend on');
  assert.equal(out.dryRun, true);
  assert.equal(out.wrote, false);
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(world.root)), 'a fixture scan writes no flag (QA B-1)');
  assert.equal(suspensionRows(world).length, 0);
});

// ---------------------------------------------------------------------------
// Re-QA of the rework (2026-09-29): B-1, M-A and the minors.
// ---------------------------------------------------------------------------

test('#210 B-1: --fixture on the fleet\'s own root is refused before anything is read, on every bounded door', () => {
  const world = boundedRoot();
  for (const door of ['bounded-ready', 'veto']) {
    assert.throws(() => cli([door, '--tenant', 'endzone', '--issue', '7', '--fixture', world.fixture]), (error) => error.code === 'USAGE' && /own root/.test(error.message), `${door} with the default root`);
    assert.throws(() => cli([door, '--root', path.join(__dirname, '..'), '--tenant', 'endzone', '--issue', '7', '--fixture', world.fixture]), (error) => error.code === 'USAGE' && /own root/.test(error.message), `${door} with the root named`);
  }
  assert.throws(() => cli(['bounded-scan', '--tenant', 'endzone', '--fixture', world.fixture]), (error) => error.code === 'USAGE' && /own root/.test(error.message));
});

test('#210 B-1: the row records that Cory was paged; a repair refuses a row that did not page, and the frontier does not offer one', () => {
  const world = boundedRoot();
  world.door();
  const row = readLedger(world.root, 'endzone').find((entry) => entry.kind === 'bounded-ready');
  assert.equal(row.paged, true);
  assert.match(row.pageDetail, /pushover/);
  // A row with no paged flag (whatever wrote it) is never repaired into a ready label.
  const raw = boundedRoot();
  fs.appendFileSync(triage.ledgerPath(raw.root, 'endzone'), `${JSON.stringify({ schemaVersion: 1, kind: 'bounded-ready', tenant: 'endzone', issue: 7, at: BNOW, actor: 'principal', bodyHash: raw.bodyHash })}\n`);
  assert.deepEqual(computeFrontier({ root: raw.root, tenant: 'endzone', fixture: raw.fixture, now: '2026-09-29T15:30:00.000Z' }).eligible, []);
  assert.throws(() => raw.door({ now: '2026-09-29T15:31:00.000Z' }), (error) => error.condition === 'unpaged-ready');
  assert.equal(raw.calls.length, 0);
});

test('#210 B-1: a repair re-checks what the door checked: a held label, a hold, a Work record', () => {
  const failLabel = () => { const world = boundedRoot(); assert.throws(() => world.door({ runner: () => { throw new Error('gh 502'); } }), (error) => error.code === 'GITHUB_WRITE_FAILED'); return world; };
  const held = failLabel();
  fs.writeFileSync(held.fixture, JSON.stringify([{ ...held.bug, labels: ['bug', 'held'] }]));
  assert.throws(() => held.door(), (error) => error.condition === 'labels');
  assert.ok(!computeFrontier({ root: held.root, tenant: 'endzone', fixture: held.fixture, now: '2026-09-29T15:30:00.000Z' }).eligible.some((item) => item.kind === 'bounded-repair'), 'no repair is offered on a held issue');
  const skipped = failLabel();
  SKIP(skipped.root);
  assert.throws(() => skipped.door(), (error) => error.condition === 'held');
  const worked = failLabel();
  fs.mkdirSync(path.join(worked.root, 'state', 'work'), { recursive: true });
  fs.writeFileSync(path.join(worked.root, 'state', 'work', 'active.json'), JSON.stringify({ records: { 'endzone:issue-7': { id: 'endzone:issue-7', state: 'implementing' } } }));
  assert.throws(() => worked.door(), (error) => error.condition === 'live-work');
});

test('#210 minors: a proposal recorded in the door\'s future refuses, the owner-spoke floor is the earlier of the ledger time and the comment time, and the gate\'s edited code stays', () => {
  refusal(boundedRoot({ recordOver: { now: '2026-09-30T09:00:00.000Z' } }), 'proposal-in-future');
  // The ledger says the proposal was recorded tomorrow, but the comment is from this morning: the owner's later comment still counts.
  const spoke = boundedRoot({ recordOver: { now: '2026-09-30T09:00:00.000Z' }, extraComments: [comment(OWNER, 'No, do not ready this', '2026-09-29T10:00:00.000Z')] });
  assert.ok(codesOf(spoke).includes('owner-spoke'));
  const edited = boundedRoot({ proposalOver: { lastEditedAt: '2026-09-29T09:00:00.800Z' } });
  assert.ok(codesOf(edited).includes('edited-after-approval'), 'edited after it was posted, though before it was recorded');
  const world = boundedRoot();
  assert.throws(() => cli(['record', '--root', world.root, '--tenant', 'endzone', '--kind', 'proposed', '--issue', '9', '--body-hash', 'h', '--comment-url', 'https://x/9', '--model', 'fable', '--now', '2099-01-01T00:00:00.000Z']), (error) => error.code === 'USAGE' && /future/.test(error.message));
});

// ---------------------------------------------------------------------------
// Final QA pass: one repair predicate, the mutation survivors, the size cap.
// ---------------------------------------------------------------------------

test('#210 minor 6: the frontier\'s bounded-repair item and the door\'s repair are one predicate: whatever the door refuses, the frontier does not offer', () => {
  const failLabel = () => { const world = boundedRoot(); assert.throws(() => world.door({ runner: () => { throw new Error('gh 502'); } }), (error) => error.code === 'GITHUB_WRITE_FAILED'); return world; };
  const offered = (world) => computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-29T15:30:00.000Z' }).eligible.some((item) => item.kind === 'bounded-repair');
  // Control: nothing wrong, so both agree the label may be re-applied.
  const control = failLabel();
  assert.equal(offered(control), true);
  assert.equal(control.door({ now: '2026-09-29T15:31:00.000Z' }).repaired, true);
  const variations = [
    ['an owner comment in another case of the login', (world) => fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, comments: [...world.bug.comments, comment(OWNER.toUpperCase(), 'wait', '2026-09-29T15:10:00.000Z')] }])), 'owner-spoke'],
    ['a changed body', (world) => fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, body: 'a different ticket now' }])), 'body-changed'],
    ['a newer proposal', (world) => recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 7, bodyHash: world.bodyHash, commentUrl: PROPOSAL_URL, model: 'fable', now: '2026-09-29T16:00:00.000Z' }), 'bounded-once'],
    ['a held label', (world) => fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, labels: ['bug', 'held'] }])), 'labels'],
    ['a skip-file hold', (world) => SKIP(world.root), 'held'],
    ['a Work record', (world) => { fs.mkdirSync(path.join(world.root, 'state', 'work'), { recursive: true }); fs.writeFileSync(path.join(world.root, 'state', 'work', 'active.json'), JSON.stringify({ records: { 'endzone:issue-7': { id: 'endzone:issue-7', state: 'implementing' } } })); }, 'live-work'],
    ['the ready label already on', (world) => fs.writeFileSync(world.fixture, JSON.stringify([{ ...world.bug, labels: ['bug', 'ready-for-agent'] }])), 'bounded-once'],
  ];
  for (const [name, change, condition] of variations) {
    const world = failLabel();
    change(world);
    assert.equal(offered(world), false, 'the frontier offers no repair after ' + name);
    assert.throws(() => world.door({ now: '2026-09-29T15:31:00.000Z' }), (error) => error.condition === condition, 'the door refuses after ' + name);
  }
});

test('#210 minor 7: a fixture run that finds suspension evidence still refuses (a dry run reports what it would suspend on)', () => {
  const world = readiedUnit();
  escalate(world, { reason: 'criteria-defect' });
  // A second ticket's proposal, run as a dry fixture (effects off): no flag exists yet, the evidence alone refuses it.
  const other = issue(8, { labels: ['bug', 'triage-proposed'], body: B_BODY, comments: [{ id: 'p8', url: 'https://github.com/owner/repo/issues/8#issuecomment-8001', author: FLEET, createdAt: '2026-09-29T09:30:00.000Z', body: proposalBody() }] });
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 8, bodyHash: triage.normalizeIssue(other).bodyHash, commentUrl: 'https://github.com/owner/repo/issues/8#issuecomment-8001', model: 'fable', premisesSha: PREMISE_SHA, now: '2026-09-29T09:30:01.000Z' });
  fs.writeFileSync(world.fixture, JSON.stringify([world.bug, other]));
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(world.root)));
  assert.throws(() => bounded.boundedReady({ root: world.root, tenant: 'endzone', issue: 8, fixture: world.fixture, now: '2026-09-29T18:30:00.000Z', effects: false, repo: world.repo }), (error) => error.condition === 'suspended');
  assert.ok(!fs.existsSync(SUSPENDED_FLAG(world.root)), 'and the dry run wrote no flag');
});

test('#210 minor 7: a new file whose name differs only in case is judged against the carve-out and risk globs case-insensitively', () => {
  for (const [scope, code] of [
    ['lists exactly `server/modules/AUTH.js`', 'scope-risk-path'],
    ['lists exactly `server/db/migrations/0099_FIX.SQL`', 'scope-carve-out'],
    ['lists exactly `.GITHUB/workflows/ci.yml`', 'scope-unresolved'],
    ['lists exactly `server/services/WAIVER.service.js`', 'scope-risk-path'],
  ]) {
    refusal(boundedRoot({ proposal: { Scope: scope } }), code);
  }
});

test('#210 minor 8: a Scope of more than 25 paths refuses scope-unresolved, so a proposal cannot spend the door on git calls', () => {
  const many = Array.from({ length: 26 }, (_, index) => 'server/services/f' + index + '.js');
  refusal(boundedRoot({ proposal: { Scope: 'lists exactly ' + many.join(', ') } }), 'scope-unresolved', /more than 25/);
  const ok = Array.from({ length: 25 }, (_, index) => 'server/services/f' + index + '.js');
  const world = boundedRoot({ proposal: { Scope: 'lists exactly ' + ok.join(', ') } });
  assert.equal(world.door().readied, true);
});

// ADR 0017: the Arbiter's verdict door, ledger kinds, frontier, and the finalize of an exact Endorsed.
const OPEN_PROPOSAL = PROPOSAL.replace('Open for Cory: none', 'Open: none');
const VERDICT_AT = '2026-09-11T00:00:00.000Z';
const verdictUrl = (n) => `https://github.com/owner/repo/issues/${n}#issuecomment-verdict-${n}`;
const verdictComment = (n, body, createdAt = VERDICT_AT, author = FLEET) => ({ id: `verdict-${n}`, url: verdictUrl(n), author, body, createdAt });

function arbiterWorld({ numbers = [40], each = () => ({}), pause = false, suspended = false, ...rest } = {}) {
  const world = finalizeWorld({ numbers, each: (number) => ({ thread: { approval: null, proposal: OPEN_PROPOSAL }, ...each(number) }), ...rest });
  if (pause) { fs.mkdirSync(path.join(world.root, 'state'), { recursive: true }); fs.writeFileSync(path.join(world.root, 'state', 'PAUSE'), ''); }
  if (suspended) { fs.mkdirSync(path.join(world.root, 'state', 'flags'), { recursive: true }); fs.writeFileSync(path.join(world.root, 'state', 'flags', 'arbiter-suspended-endzone'), ''); }
  const sent = [];
  const door = (extra = {}) => triage.verdictDoor({ root: world.root, tenant: 'endzone', issue: 40, kind: 'endorsed', fixture: world.fixture, now: NOW, env: {}, send: (page) => { sent.push(page); return { ok: true, detail: 'sent' }; }, ...extra });
  const rows = () => world.ledger().filter((row) => triage.ARBITER_KINDS.includes(row.kind) || row.kind === 'finalized');
  return { ...world, door, sent, rows };
}

function refusedWith(fn, condition, pattern) {
  try { fn(); } catch (error) {
    assert.equal(error.code, 'VERDICT_REFUSED', `${condition}: ${error.message}`);
    assert.equal(error.condition, condition, error.message);
    if (pattern) assert.match(error.message, pattern);
    return error;
  }
  assert.fail(`expected a ${condition} refusal`);
}

test('ADR 0017 verdict regexes: the shapes, whitespace and case tolerance, and fleet-identity authorship', () => {
  assert.ok(triage.ENDORSED_RE.test('  endorsed'));
  assert.ok(triage.ENDORSED_RE.test('Endorsed with: tier sonnet'));
  assert.ok(triage.ENDORSED_RE.test('ENDORSED, but skip X'));
  assert.ok(!triage.ENDORSED_RE.test('Unendorsed'));
  assert.ok(triage.EXACT_ENDORSED_RE.test(' Endorsed \n'));
  assert.ok(!triage.EXACT_ENDORSED_RE.test('Endorsed with: x'));
  assert.ok(triage.RETURNED_RE.test('returned'));
  assert.ok(triage.ESCALATED_RE.test('Escalated: money - which plan?'));
  assert.ok(!triage.ESCALATED_RE.test('Escalated money'));
  const v = (body, author = FLEET) => triage.verdictOf({ author, body }, FLEET);
  assert.deepEqual(v('## Verdict\n\nEndorsed\nPremises:\n  x'), { kind: 'endorsed', exact: true });
  assert.deepEqual(v('## Verdict\nEndorsed with: tier sonnet'), { kind: 'endorsed-with-edits', exact: false });
  assert.deepEqual(v('## Verdict\nReturned\n1. no'), { kind: 'returned', exact: false });
  assert.deepEqual(v('## Verdict\nEscalated: money - q'), { kind: 'escalated', exact: false });
  assert.equal(v('## Verdict\nMaybe'), null);
  assert.equal(v('Endorsed'), null, 'a bare Endorsed with no heading is not a Verdict');
  assert.equal(v('## Verdict\nEndorsed', OWNER), null, 'only the fleet identity writes a Verdict');
  assert.equal(triage.verdictOf({ author: FLEET, body: '## Verdict\nEndorsed' }, null), null);
});

test('ADR 0017: record writes the four arbiter kinds with actor arbiter, and validates their fields', () => {
  const world = arbiterWorld();
  const base = { root: world.root, tenant: 'endzone', issue: 40, bodyHash: 'h', commentUrl: proposalUrl(40), now: NOW };
  assert.throws(() => recordEntry({ ...base, kind: 'endorsed-with-edits' }), { code: 'TRIAGE_INVALID', message: /edits/ });
  assert.throws(() => recordEntry({ ...base, kind: 'returned' }), { code: 'TRIAGE_INVALID', message: /reasons/ });
  assert.throws(() => recordEntry({ ...base, kind: 'escalated', reason: 'vibes', question: 'q' }), { code: 'TRIAGE_INVALID', message: /product-intent/ });
  assert.throws(() => recordEntry({ ...base, kind: 'escalated', reason: 'money' }), { code: 'TRIAGE_INVALID', message: /question/ });
  assert.throws(() => recordEntry({ ...base, kind: 'endorsed', commentUrl: undefined }), { code: 'TRIAGE_INVALID' });
  const returned = recordEntry({ ...base, kind: 'returned', reasons: '1. no premise' });
  assert.equal(returned.actor, 'arbiter');
  assert.equal(returned.reasons, '1. no premise');
  assert.equal(projectTriage({ entries: world.ledger(), now: NOW }).byIssue[40].outcome, null, 'a Return is not an outcome');
  const withEdits = recordEntry({ ...base, kind: 'endorsed-with-edits', edits: 'tier haiku' });
  assert.equal(withEdits.edits, 'tier haiku');
  const projection = projectTriage({ entries: world.ledger(), now: NOW });
  assert.equal(projection.allTime.decided, 0, 'an Endorsement is not one of the owner\'s outcomes');
  assert.deepEqual(projection.awaitingFinalize.map((row) => row.outcome), ['endorsed-with-edits']);
});

test('ADR 0017: the ledger claim is first-writer-wins between an Approval and an Endorsement, both orders', () => {
  const a = arbiterWorld();
  recordEntry({ root: a.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, commentUrl: approvalUrl(40), now: NOW });
  assert.throws(() => recordEntry({ root: a.root, tenant: 'endzone', kind: 'endorsed', issue: 40, bodyHash: 'h', commentUrl: proposalUrl(40), now: NOW }), { code: 'TRIAGE_ALREADY_DECIDED' });
  refusedWith(() => a.door(), 'no-open-proposal', /already recorded/);
  const b = arbiterWorld();
  b.door();
  assert.throws(() => recordEntry({ root: b.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, now: NOW }), { code: 'TRIAGE_ALREADY_DECIDED', decidedBy: 'arbiter' });
  assert.throws(() => recordEntry({ root: b.root, tenant: 'endzone', kind: 'escalated', issue: 40, bodyHash: 'h', commentUrl: proposalUrl(40), reason: 'money', question: 'q', now: NOW }), { code: 'TRIAGE_ALREADY_DECIDED' });
});

test('ADR 0017: the door records the claim, then posts the Verdict under the fleet identity, and applies no label', () => {
  const cases = [
    [{ kind: 'endorsed', text: 'Premises:\n  src/list.js: slices one short @abcdef1 verified @abcdef2' }, /^## Verdict\nEndorsed\nPremises:/],
    [{ kind: 'endorsed-with-edits', edits: 'tier haiku', text: '1. Owner: Andy\nPremises:\n  a' }, /^## Verdict\nEndorsed with: tier haiku\n1\. Owner: Andy/],
    [{ kind: 'returned', reasons: '1. Premise 2 is false.\n2. Scope too wide.', text: '1. Premise 2 is false.\n2. Scope too wide.' }, /^## Verdict\nReturned\n1\. Premise 2 is false\.\n2\. Scope too wide\.$/],
    [{ kind: 'escalated', reason: 'money', question: 'Which plan do we buy?', text: 'Premises:\n  b' }, /^## Verdict\nEscalated: money - Which plan do we buy\?\nPremises:/],
  ];
  for (const [options, shape] of cases) {
    const world = arbiterWorld();
    const result = world.door(options);
    assert.equal(result.recorded, true);
    assert.equal(result.commented, true);
    const verdict = world.fixtureIssue().comments.find((entry) => /^## Verdict/.test(entry.body));
    assert.match(verdict.body, shape, options.kind);
    assert.equal(verdict.author, FLEET);
    assert.deepEqual([...world.fixtureIssue().labels].sort(), ['needs-triage', 'triage-proposed'], 'the door applies no label');
    const row = world.rows().pop();
    assert.equal(row.kind, options.kind);
    assert.equal(row.actor, 'arbiter');
    assert.equal(row.issue, 40);
    assert.equal(row.commentUrl, proposalUrl(40));
    assert.equal(row.bodyHash, triage.normalizeIssue(world.fixtureIssue()).bodyHash);
    assert.equal(world.sent.length, options.kind === 'escalated' ? 1 : 0, 'only an escalation pages');
  }
});

test('ADR 0017: every door refusal code, each leaving the ledger and the thread untouched', () => {
  const check = (name, condition, make, doorOptions = {}, pattern) => {
    const world = make();
    const before = world.ledger().length;
    const comments = world.fixtureIssue().comments.length;
    refusedWith(() => world.door(doorOptions), condition, pattern);
    assert.equal(world.ledger().length, before, `${name}: no row`);
    assert.equal(world.fixtureIssue().comments.length, comments, `${name}: no comment`);
    assert.equal(world.sent.length, 0, `${name}: no page`);
  };
  check('flag', 'suspended', () => arbiterWorld({ suspended: true }), {}, /arbiter-suspended-endzone/);
  check('PAUSE', 'suspended', () => arbiterWorld({ pause: true }), {}, /PAUSE/);
  check('another role', 'role', () => arbiterWorld(), { env: { FLEET_ROLE: 'principal' } }, /principal/);
  check('no proposal', 'no-open-proposal', () => arbiterWorld(), { issue: 41 });
  check('no marker', 'labels', () => arbiterWorld({ each: () => ({ labels: ['needs-triage'] }) }));
  check('held label', 'held', () => arbiterWorld({ each: () => ({ labels: ['needs-triage', 'triage-proposed', 'held'] }) }));
  check('held by exclusion file', 'held', () => arbiterWorld({ afterPropose: (root) => { fs.mkdirSync(path.join(root, 'state', 'skip'), { recursive: true }); fs.writeFileSync(path.join(root, 'state', 'skip', 'endzone.json'), JSON.stringify({ issues: { 40: 'parked' } })); } }));
  check('body changed', 'body-changed', () => arbiterWorld({ each: () => ({ proposedBody: 'Body of #40 before the edit\n\n## Premises\n' }) }));
  for (const word of ['Approved', 'Re-propose: scope moved', 'Veto']) {
    check(`owner said ${word}`, 'owner-spoke', () => arbiterWorld({ each: () => ({ thread: { approval: word, proposal: OPEN_PROPOSAL } }) }));
  }
  check('escalation with no reason', 'reason', () => arbiterWorld(), { kind: 'escalated', question: 'q?' });
  check('escalation with an unknown reason', 'reason', () => arbiterWorld(), { kind: 'escalated', reason: 'vibes', question: 'q?' });
});

test('ADR 0017: a Return is one round: the Principal sees it, supersedes, proposes again, and a second Return is refused with the escalation instruction', () => {
  const world = arbiterWorld();
  world.door({ kind: 'returned', reasons: '1. Premise 2 is false.', text: '1. Premise 2 is false.' });
  // The proposal stays open, marked returned; the Arbiter's own frontier no longer lists it.
  assert.equal(projectTriage({ entries: world.ledger(), now: NOW }).byIssue[40].outcome, null);
  assert.deepEqual(computeFrontierArbiter(world).eligible, []);
  assert.match(computeFrontierArbiter(world).skipped[0].reason, /returned/);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'no-open-proposal', /returned/);
  // The Principal's frontier: a `returned` item carrying the Verdict and the reasons.
  const items = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible;
  assert.equal(items.length, 1);
  assert.equal(items[0].kind, 'returned');
  assert.equal(items[0].number, 40);
  assert.equal(items[0].reasons, '1. Premise 2 is false.');
  assert.match(items[0].commentUrl, /issuecomment-finalize-40-/, 'the fixture writer names the Verdict comment');
  // Before the proposal is superseded, the door refuses any verdict on it, and says who supersedes it.
  refusedWith(() => world.door({ kind: 'endorsed', now: '2026-09-12T12:00:30.000Z' }), 'no-open-proposal', /the Arbiter supersedes it and proposes again/);
  // The Principal supersedes and proposes again at the same body.
  const hash = triage.normalizeIssue(world.fixtureIssue()).bodyHash;
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'superseded', issue: 40, bodyHash: hash, now: '2026-09-12T12:01:00.000Z' });
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible.filter((item) => item.kind === 'returned'), []);
  const second = '2026-09-12T12:02:00.000Z';
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: hash, commentUrl: 'https://github.com/owner/repo/issues/40#issuecomment-second', model: 'opus-5.5', now: second });
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  issues[0].comments.push({ id: 'second', url: 'https://github.com/owner/repo/issues/40#issuecomment-second', author: FLEET, body: OPEN_PROPOSAL, createdAt: second });
  fs.writeFileSync(world.fixture, JSON.stringify(issues));
  const later = '2026-09-12T12:03:00.000Z';
  assert.deepEqual(computeFrontierArbiter(world, later).eligible.map((item) => item.commentUrl), ['https://github.com/owner/repo/issues/40#issuecomment-second'], 'the new proposal is the Arbiter\'s again');
  const error = refusedWith(() => world.door({ kind: 'returned', reasons: '1. still no', text: '1. still no', now: later }), 'returned-once', /--kind escalated --reason disagreement/);
  assert.equal(error.conditions[0].code, 'returned-once');
  // The same new proposal can be endorsed.
  assert.equal(world.door({ kind: 'endorsed', now: later }).recorded, true);
});

function computeFrontierArbiter(world, now = NOW) {
  return triage.computeArbiterFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now });
}

test('ADR 0017: an escalation pages once before anything is recorded; a failed page records and posts nothing', () => {
  const world = arbiterWorld();
  const failing = () => world.door({ kind: 'escalated', reason: 'product-intent', question: 'Should ties show?', send: () => ({ ok: false, detail: 'pushover down' }) });
  refusedWith(failing, 'page-failed', /pushover down/);
  assert.deepEqual(world.rows(), []);
  assert.equal(world.fixtureIssue().comments.filter((entry) => /^## Verdict/.test(entry.body)).length, 0);
  const result = world.door({ kind: 'escalated', reason: 'product-intent', question: 'Should ties show?' });
  assert.equal(result.paged, true);
  assert.equal(world.sent.length, 1);
  assert.equal(world.sent[0].priority, 'normal');
  assert.match(world.sent[0].body, /Should ties show\?/);
  assert.match(world.sent[0].title, /#40/);
  assert.equal(world.sent[0].url, 'https://github.com/owner/repo/issues/40');
  const row = world.rows().pop();
  assert.deepEqual([row.kind, row.reason, row.question], ['escalated', 'product-intent', 'Should ties show?']);
  // Off both frontiers until the owner speaks.
  assert.deepEqual(computeFrontierArbiter(world).eligible, []);
  assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible, []);
  // An Approval racing the page wins the claim: the escalation is refused and posts nothing.
  const race = arbiterWorld();
  assert.throws(() => race.door({ kind: 'escalated', reason: 'money', question: 'q?', send: () => { recordEntry({ root: race.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, now: NOW }); return { ok: true }; } }), { code: 'TRIAGE_ALREADY_DECIDED' });
  assert.equal(race.fixtureIssue().comments.filter((entry) => /^## Verdict/.test(entry.body)).length, 0);
});

test('ADR 0017: the owner answers an escalation with Approved, which reaches the Principal and records over the escalated claim', () => {
  const world = arbiterWorld();
  world.door({ kind: 'escalated', reason: 'money', question: 'Buy the plan?' });
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  issues[0].comments.push({ id: 'owner-yes', url: approvalUrl(40), author: OWNER, body: 'Approved', createdAt: '2026-09-12T13:00:00.000Z' });
  fs.writeFileSync(world.fixture, JSON.stringify(issues));
  const later = '2026-09-12T14:00:00.000Z';
  const items = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: later }).eligible;
  assert.deepEqual(items.map((item) => item.kind), ['approval']);
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'approved', issue: 40, by: OWNER, commentUrl: approvalUrl(40), now: later });
  assert.equal(projectTriage({ entries: world.ledger(), now: later }).allTime.unchanged, 1);
});

test('ADR 0017: an exact Endorsed Verdict is finalized by script as an exact Approved is, under either spelling of the Open field', () => {
  for (const [name, proposal] of [['Open:', OPEN_PROPOSAL], ['legacy Open for Cory:', PROPOSAL]]) {
    const world = arbiterWorld({ each: () => ({ thread: { approval: null, proposal } }) });
    world.door({ kind: 'endorsed', text: 'Premises:\n  src/list.js: slices one short @abcdef1 verified @abcdef2' });
    const result = world.finalize();
    assert.deepEqual(result.finalized.map((row) => row.issue), [40], name);
    assert.deepEqual(result.left, [], name);
    const after = world.fixtureIssue();
    const verdict = after.comments.find((entry) => /^## Verdict/.test(entry.body));
    assert.equal(rulingsOn(after).length, 1);
    assert.equal(rulingsOn(after)[0].body, `## Ruling\nEndorsed without edits: ${verdict.url}. Finalized by script (fleet #207).\n\n${proposal.split('\n').slice(1).join('\n')}\n\nLabels: ready-for-agent, bug; triage-proposed removed.`);
    assert.deepEqual([...after.labels].sort(), ['bug', 'needs-triage', 'ready-for-agent']);
    assert.deepEqual(world.ledger().slice(1).map((row) => [row.kind, row.actor]), [['endorsed', 'arbiter'], ['finalized', 'finalize-script']]);
    assert.deepEqual(world.finalize().finalized, [], 'a replay finalizes nothing');
    assert.equal(rulingsOn(world.fixtureIssue()).length, 1);
    assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible, []);
  }
});

test('ADR 0017: finalize leaves an Endorsement it cannot finish, naming the clause', () => {
  const left = (world) => world.finalize().left;
  const open = arbiterWorld({ each: () => ({ thread: { approval: null, proposal: OPEN_PROPOSAL.replace('Open: none', 'Open: should ties show?') } }) });
  open.door();
  assert.deepEqual(left(open), [{ issue: 40, reason: 'open-for-cory' }]);
  const notYet = arbiterWorld();
  recordEntry({ root: notYet.root, tenant: 'endzone', kind: 'endorsed', issue: 40, bodyHash: triage.normalizeIssue(notYet.fixtureIssue()).bodyHash, commentUrl: proposalUrl(40), now: NOW });
  assert.equal(left(notYet)[0].reason, 'no-verdict', 'a claim whose Verdict is not yet posted is retried next tick');
  const withEdits = arbiterWorld();
  withEdits.door({ kind: 'endorsed-with-edits', edits: 'tier haiku' });
  assert.deepEqual(withEdits.finalize(), { tenant: 'endzone', source: 'fixture', at: NOW, finalized: [], left: [], errors: [] }, 'Endorsed with: is the Principal\'s to finalize');
  const spoke = arbiterWorld();
  spoke.door();
  const issues = JSON.parse(fs.readFileSync(spoke.fixture, 'utf8'));
  issues[0].comments.push({ id: 'late', url: 'https://github.com/owner/repo/issues/40#issuecomment-late', author: OWNER, body: 'wait, hold on', createdAt: '2026-09-12T12:00:01.000Z' });
  fs.writeFileSync(spoke.fixture, JSON.stringify(issues));
  assert.equal(left(spoke)[0].reason, 'owner-commented-after-approval');
});

test('ADR 0017: the Principal frontier shows an endorsed-with-edits row at once and an endorsed row only after 30 minutes without finalizing', () => {
  const withEdits = arbiterWorld();
  withEdits.door({ kind: 'endorsed-with-edits', edits: 'tier haiku; owner Andy', now: '2026-09-12T11:59:00.000Z' });
  const [edits] = computeFrontier({ root: withEdits.root, tenant: 'endzone', fixture: withEdits.fixture, now: NOW }).eligible;
  assert.equal(edits.kind, 'endorsement');
  assert.equal(edits.withEdits, true);
  assert.equal(edits.startAt, 'ruling', 'the claim is the Arbiter row, so the seat starts at the Ruling');
  assert.match(edits.reason, /finalizing it by hand is the Arbiter's own next step \(fleet #471\)/);
  assert.doesNotMatch(edits.reason, /Principal/, 'a session is shown no Principal: the endorsement reason names the Arbiter');
  assert.equal(edits.edits, 'tier haiku; owner Andy');
  assert.match(edits.commentUrl, /issuecomment-finalize-40-/);
  // Finalized by the Principal: gone.
  recordEntry({ root: withEdits.root, tenant: 'endzone', kind: 'finalized', issue: 40, labels: 'ready-for-agent', now: NOW });
  assert.deepEqual(computeFrontier({ root: withEdits.root, tenant: 'endzone', fixture: withEdits.fixture, now: NOW }).eligible, []);

  const plain = arbiterWorld();
  plain.door({ now: '2026-09-12T11:50:00.000Z' });
  assert.deepEqual(computeFrontier({ root: plain.root, tenant: 'endzone', fixture: plain.fixture, now: '2026-09-12T12:10:00.000Z' }).eligible, [], '20 minutes: the script has time');
  const [stale] = computeFrontier({ root: plain.root, tenant: 'endzone', fixture: plain.fixture, now: '2026-09-12T12:30:00.000Z' }).eligible;
  assert.equal(stale.kind, 'endorsement');
  assert.equal(stale.withEdits, false);
  assert.match(stale.reason, /older than 30 minutes/);
});

// #451: an endorsement item says whether the body changed after the proposal, as an approval item does.
test('#451: an endorsement item carries bodyChanged, false at the proposal\'s body and true once the body has changed', () => {
  const world = arbiterWorld();
  world.door({ kind: 'endorsed-with-edits', edits: 'tier haiku; owner Andy', now: '2026-09-12T11:59:00.000Z' });
  const served = () => computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible;
  assert.equal(served()[0].kind, 'endorsement');
  assert.equal(served()[0].bodyChanged, false);
  editFixture(world, (target) => { target.body = `${BODY}Edited later.\n`; });
  assert.equal(served()[0].kind, 'endorsement');
  assert.equal(served()[0].bodyChanged, true);
});

test('ADR 0017: the arbiter frontier lists open proposals oldest first and drops each one that is decided, edited, held, spoken on or returned', () => {
  const hashOf = (body) => triage.normalizeIssue(issue(1, { body })).bodyHash;
  const world = arbiterWorld({
    numbers: [40, 41, 42, 43, 44, 45, 46],
    each: (number) => {
      const base = { thread: { approval: null, proposal: OPEN_PROPOSAL } };
      if (number === 41) return { ...base, recordId: 'endzone:issue-41' };
      if (number === 42) return { ...base, labels: ['needs-triage'] };
      if (number === 43) return { ...base, thread: { approval: 'Re-propose: smaller', proposal: OPEN_PROPOSAL } };
      if (number === 44) return { ...base, comments: [...thread(44, { approval: null, proposal: OPEN_PROPOSAL }), verdictComment(44, '## Verdict\nReturned\n1. no', '2026-09-10T12:00:00.000Z')] };
      if (number === 45) return { ...base, proposedBody: 'Body of #45 earlier\n\n## Premises\n' };
      return base;
    },
  });
  // #46 is the oldest proposal: re-stamp it.
  const ledgerFile = triage.ledgerPath(world.root, 'endzone');
  const rows = fs.readFileSync(ledgerFile, 'utf8').trim().split('\n').map((line) => JSON.parse(line));
  rows.find((row) => row.issue === 46).at = '2026-09-09T00:00:00.000Z';
  fs.writeFileSync(ledgerFile, `${rows.map((row) => JSON.stringify(row)).join('\n')}\n`);
  const result = computeFrontierArbiter(world);
  assert.equal(result.role, 'arbiter');
  assert.equal(result.suspended, false);
  assert.equal(result.paused, false);
  assert.deepEqual(result.eligible.map((item) => item.number), [46, 40, 41]);
  assert.deepEqual(result.eligible.map((item) => item.escalation), [false, false, true]);
  const first = result.eligible[1];
  assert.deepEqual([first.kind, first.bodyHash, first.commentUrl, first.proposedAt, first.issue], ['verdict', hashOf(BODY), proposalUrl(40), PROPOSED_AT, 40]);
  assert.deepEqual(result.counts, { proposals: 3, issues: 7 });
  const why = Object.fromEntries(result.skipped.map((entry) => [entry.number, entry.reason]));
  assert.match(why[42], /^labels:/);
  assert.match(why[43], /^owner-spoke:/);
  assert.match(why[44], /^verdict-posted:/);
  assert.match(why[45], /^body-changed:/);
  // A decided proposal is not the Arbiter's.
  world.door({ issue: 40 });
  assert.deepEqual(computeFrontierArbiter(world).eligible.map((item) => item.number), [46, 41]);
});

test('ADR 0017: the arbiter frontier is empty, and says why, under the suspension flag or PAUSE', () => {
  const suspended = arbiterWorld({ suspended: true });
  const stopped = computeFrontierArbiter(suspended);
  assert.deepEqual([stopped.eligible, stopped.suspended, stopped.paused], [[], true, false]);
  assert.match(stopped.reason, /arbiter-suspended-endzone/);
  const paused = computeFrontierArbiter(arbiterWorld({ pause: true }));
  assert.deepEqual([paused.eligible, paused.suspended, paused.paused], [[], false, true]);
  assert.match(paused.reason, /PAUSE/);
  // Fail closed on an unset owner, as the Principal's frontier is.
  const noOwner = rootDir({ ownerLogin: '' });
  assert.throws(() => triage.computeArbiterFrontier({ root: noOwner, tenant: 'endzone', fixture: writeFixture(noOwner, []), now: NOW }), { code: 'TENANT_OWNER_UNSET' });
});

test('ADR 0017 CLI: frontier --role arbiter and verdict run through cli(), principal stays the default role', () => {
  const world = arbiterWorld();
  const common = ['--root', world.root, '--tenant', 'endzone', '--fixture', world.fixture, '--now', NOW];
  const arbiter = cli(['frontier', ...common, '--role', 'arbiter']);
  assert.deepEqual(arbiter.eligible.map((item) => item.number), [40]);
  assert.deepEqual(cli(['frontier', ...common]).eligible, [], 'the Principal has nothing at an open proposal');
  assert.throws(() => cli(['frontier', ...common, '--role', 'lead']), { code: 'USAGE' });
  const reasons = path.join(world.root, 'reasons.md');
  fs.writeFileSync(reasons, '1. Premise 2 is false.\n2. Scope too wide.\n');
  const returned = cli(['verdict', ...common, '--issue', '40', '--kind', 'returned', '--reasons-file', reasons]);
  assert.equal(returned.kind, 'returned');
  const row = world.rows().pop();
  assert.equal(row.reasons, '1. Premise 2 is false.\n2. Scope too wide.');
  assert.match(world.fixtureIssue().comments.pop().body, /^## Verdict\nReturned\n1\. Premise 2 is false\./);
  assert.throws(() => cli(['verdict', ...common, '--issue', '40', '--kind', 'returned', '--reasons-file', reasons]), { code: 'VERDICT_REFUSED' });
  assert.throws(() => cli(['verdict', '--root', world.root, '--tenant', 'endzone', '--issue', '40', '--kind', 'endorsed', '--now', NOW]), { code: 'USAGE' });
  // Only the door writes a verdict kind: `record` refuses all four, as it refuses the bounded kinds.
  for (const kind of ['endorsed', 'endorsed-with-edits', 'returned', 'escalated']) {
    assert.throws(() => cli(['record', '--root', world.root, '--tenant', 'endzone', '--kind', kind, '--issue', '40', '--body-hash', 'h', '--comment-url', 'https://x/1', '--edits', 'e', '--reasons', 'r', '--reason', 'rule-change', '--question', 'Edit CLAUDE.md?']), { code: 'USAGE', message: /only by its door/ }, kind);
  }
});

// fleet #471 (one-pass triage, ruling 2026-12-23): the Arbiter is the one triage seat. It records its own proposal and decides
// it at once through the door, all through cli() as its session runs them. asRole sets FLEET_ROLE for one call and restores it.
function asRole(role, fn) {
  const before = process.env.FLEET_ROLE;
  if (role === undefined) delete process.env.FLEET_ROLE; else process.env.FLEET_ROLE = role;
  try { return fn(); } finally { if (before === undefined) delete process.env.FLEET_ROLE; else process.env.FLEET_ROLE = before; }
}

function onePassWorld() {
  const root = rootDir();
  const fixture = writeFixture(root, [issue(40, { body: BODY, labels: ['needs-triage', 'triage-proposed'], comments: thread(40, { approval: null, proposal: OPEN_PROPOSAL }) })]);
  const common = ['--root', root, '--tenant', 'endzone', '--now', NOW];
  const proposed = (role) => asRole(role, () => cli(['record', '--root', root, '--tenant', 'endzone', '--kind', 'proposed', '--issue', '40', '--body-hash', triage.normalizeIssue(issue(40, { body: BODY })).bodyHash, '--comment-url', proposalUrl(40), '--model', 'fable', '--now', PROPOSED_AT]));
  const verdict = (kind, extra = []) => asRole('arbiter', () => cli(['verdict', ...common, '--fixture', fixture, '--issue', '40', '--kind', kind, ...extra]));
  const frontier = () => cli(['frontier', ...common, '--fixture', fixture]).eligible;
  const rows = () => readLedger(root, 'endzone').map((row) => [row.kind, row.actor]);
  const comments = () => JSON.parse(fs.readFileSync(fixture, 'utf8'))[0].comments;
  return { root, fixture, common, proposed, verdict, frontier, rows, comments };
}

test('fleet #471 T1: record writes the actor the session runs as, arbiter under FLEET_ROLE=arbiter and principal when unset; an explicit --actor wins', () => {
  const actorOf = (role, extra = []) => {
    const root = rootDir();
    asRole(role, () => cli(['record', '--root', root, '--tenant', 'endzone', '--kind', 'proposed', '--issue', '40', '--body-hash', 'h', '--comment-url', proposalUrl(40), '--model', 'fable', '--now', PROPOSED_AT, ...extra]));
    return readLedger(root, 'endzone')[0].actor;
  };
  assert.equal(actorOf('arbiter'), 'arbiter');
  assert.equal(actorOf(undefined), 'principal');
  assert.equal(actorOf('arbiter', ['--actor', 'x']), 'x');
  assert.equal(actorOf(undefined, ['--actor', 'x']), 'x');
});

test('fleet #471 T2: one pass: the Arbiter records its proposal as arbiter, and the verdict door accepts Endorsed on it at once', () => {
  const world = onePassWorld();
  world.proposed('arbiter');
  assert.deepEqual(world.rows(), [['proposed', 'arbiter']]);
  const result = world.verdict('endorsed');
  assert.deepEqual([result.recorded, result.commented], [true, true]);
  assert.deepEqual(world.rows(), [['proposed', 'arbiter'], ['endorsed', 'arbiter']]);
  const verdict = world.comments().find((entry) => /^## Verdict/.test(entry.body));
  assert.equal(verdict.body, '## Verdict\nEndorsed');
  assert.equal(verdict.author, FLEET);
});

test('fleet #471 T3: one pass with edits: endorsed-with-edits is accepted, the triage frontier lists it to finalize, and the Arbiter\'s finalized row takes it off', () => {
  const world = onePassWorld();
  world.proposed('arbiter');
  assert.equal(world.verdict('endorsed-with-edits', ['--edits', 'appends the Premises section']).recorded, true);
  const [item] = world.frontier();
  assert.deepEqual([item.kind, item.number, item.withEdits, item.edits], ['endorsement', 40, true, 'appends the Premises section']);
  asRole('arbiter', () => cli(['record', '--root', world.root, '--tenant', 'endzone', '--kind', 'finalized', '--issue', '40', '--labels', 'ready-for-agent', '--now', NOW]));
  assert.deepEqual(world.frontier(), []);
  assert.deepEqual(world.rows(), [['proposed', 'arbiter'], ['endorsed-with-edits', 'arbiter'], ['finalized', 'arbiter']]);
});

test('fleet #471 T4: a suspended Arbiter still records its proposal, and the verdict door refuses its Verdict with suspended', () => {
  const world = onePassWorld();
  fs.mkdirSync(path.join(world.root, 'state', 'flags'), { recursive: true });
  fs.writeFileSync(path.join(world.root, 'state', 'flags', 'arbiter-suspended-endzone'), '');
  world.proposed('arbiter');
  assert.deepEqual(world.rows(), [['proposed', 'arbiter']]);
  refusedWith(() => world.verdict('endorsed'), 'suspended', /posts no verdict/);
  assert.deepEqual(world.rows(), [['proposed', 'arbiter']], 'the refused Verdict records nothing');
  assert.equal(world.comments().some((entry) => /^## Verdict/.test(entry.body)), false, 'and posts nothing');
});

test('boundedScan reads the bug list with a 64 MiB maxBuffer (spawnSync gh ENOBUFS at the 1 MiB default)', () => {
  const world = boundedRoot();
  const seen = [];
  const runner = (exe, args, options) => { seen.push({ exe, options }); return JSON.stringify({ data: { repository: { issues: { nodes: [] } } } }); };
  bounded.boundedScan({ root: world.root, tenant: world.tenant, now: BNOW, runner });
  assert.equal(seen.length, 1);
  assert.equal(seen[0].exe, 'gh');
  assert.ok(seen[0].options.maxBuffer >= 64 * 1024 * 1024, 'the gh call must raise maxBuffer');
});

// ADR 0017 (opus review of PR B).
const editFixture = (world, change) => {
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  change(issues[0]);
  fs.writeFileSync(world.fixture, JSON.stringify(issues));
};
const RULING_AT = '2026-09-12T12:00:30.000Z';
const earlyRuling = { id: 'ruling-first', url: 'https://github.com/owner/repo/issues/40#issuecomment-ruling-first', author: FLEET, body: '## Ruling\nEndorsed without edits. Finalized by script (fleet #207).', createdAt: RULING_AT };

test('review 1: a retried finalize of an exact Endorsed whose first run died after the Ruling posts no second Ruling and finishes', () => {
  const died = arbiterWorld();
  died.door({ kind: 'endorsed' });
  editFixture(died, (target) => target.comments.push(earlyRuling));
  const result = died.finalize();
  assert.deepEqual(result.finalized.map((row) => row.issue), [40]);
  assert.deepEqual(result.left, []);
  assert.equal(rulingsOn(died.fixtureIssue()).length, 1, 'no second Ruling');
  assert.deepEqual([...died.fixtureIssue().labels].sort(), ['bug', 'needs-triage', 'ready-for-agent']);
  assert.deepEqual(died.ledger().slice(1).map((row) => [row.kind, row.actor]), [['endorsed', 'arbiter'], ['finalized', 'finalize-script']]);
  // It died after the relabel too (marker already gone): only the finalized row is missing.
  const relabelled = arbiterWorld();
  relabelled.door({ kind: 'endorsed' });
  editFixture(relabelled, (target) => { target.comments.push(earlyRuling); target.labels = ['needs-triage', 'bug', 'ready-for-agent']; });
  assert.deepEqual(relabelled.finalize().finalized.map((row) => row.issue), [40]);
  assert.equal(rulingsOn(relabelled.fixtureIssue()).length, 1);
  assert.equal(relabelled.ledger().pop().kind, 'finalized');
  // The Principal's item says so.
  const stale = arbiterWorld();
  stale.door({ kind: 'endorsed', now: '2026-09-12T11:00:00.000Z' });
  const [item] = computeFrontier({ root: stale.root, tenant: 'endzone', fixture: stale.fixture, now: NOW }).eligible;
  assert.match(item.reason, /post the Ruling only if none is newer than the Verdict/);
});

test('review 2: record refuses the four verdict kinds from the CLI, but the door still writes them', () => {
  const world = arbiterWorld();
  const common = ['--root', world.root, '--tenant', 'endzone', '--issue', '40', '--body-hash', 'h', '--comment-url', 'https://x/1'];
  for (const kind of triage.ARBITER_KINDS) assert.throws(() => cli(['record', ...common, '--kind', kind, '--edits', 'e', '--reasons', 'r', '--reason', 'money', '--question', 'q']), { code: 'USAGE' }, kind);
  assert.deepEqual(world.rows(), []);
  assert.equal(world.door().recorded, true);
});

test('review 3: a retried verdict after a failed comment post posts the missing comment and records nothing twice', () => {
  const world = arbiterWorld();
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  const failing = (exe, args) => { if (args[0] === 'issue' && args[1] === 'comment') throw Object.assign(new Error('gh: 502'), { stderr: 'HTTP 502' }); return ''; };
  const live = { issues, runner: failing };   // no fixture: the comment goes through gh
  const error = (() => { try { world.door({ ...live, fixture: undefined }); } catch (e) { return e; } return null; })();
  assert.equal(error.code, 'GITHUB_WRITE_FAILED');
  assert.doesNotMatch(error.message, /by hand/);
  assert.match(error.message, /run the same verdict command again/);
  assert.equal(world.rows().length, 1, 'the row stands');
  const posted = [];
  const working = (exe, args, options) => { if (args[0] === 'issue' && args[1] === 'comment') posted.push(options.input); return ''; };
  const retried = world.door({ issues, runner: working, fixture: undefined, kind: 'endorsed', text: 'Premises:\n  x' });
  assert.equal(retried.recovered, true);
  assert.equal(posted.length, 1);
  assert.match(posted[0], /^## Verdict\nEndorsed\nPremises:/);
  assert.equal(world.rows().length, 1, 'no second row');
  // With the Verdict on the thread the same command is refused as decided.
  const withVerdict = issues.map((entry) => ({ ...entry, comments: [...entry.comments, verdictComment(40, '## Verdict\nEndorsed', '2026-09-12T12:00:00.000Z')] }));
  refusedWith(() => world.door({ issues: withVerdict, runner: working, fixture: undefined }), 'no-open-proposal');
  assert.equal(posted.length, 1);
});

test('review 4: returned-once counts only Returns at this proposal\'s body since the last finalize', () => {
  const world = arbiterWorld();
  world.door({ kind: 'returned', reasons: '1. no', text: '1. no' });
  const oldHash = triage.normalizeIssue(world.fixtureIssue()).bodyHash;
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'superseded', issue: 40, bodyHash: oldHash, now: '2026-09-12T12:01:00.000Z' });
  // The body changes, and the Principal proposes again at the new body.
  const newBody = 'Body of #40 rewritten\n\n## Premises\n\nsrc/list.js: slices one short @abcdef1\n';
  const second = '2026-09-12T12:02:00.000Z';
  editFixture(world, (target) => { target.body = newBody; target.comments.push({ id: 'second', url: 'https://github.com/owner/repo/issues/40#issuecomment-second', author: FLEET, body: OPEN_PROPOSAL, createdAt: second }); });
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: triage.normalizeIssue(world.fixtureIssue()).bodyHash, commentUrl: 'https://github.com/owner/repo/issues/40#issuecomment-second', model: 'opus-5.5', now: second });
  const later = '2026-09-12T12:03:00.000Z';
  assert.equal(world.door({ kind: 'returned', reasons: '1. still no', text: '1. still no', now: later }).recorded, true, 'a Return at a different body is a fresh round');
});

test('review 5: an endorsement item carries ownerCommentUrl when the owner commented after the Endorsement', () => {
  const world = arbiterWorld();
  world.door({ kind: 'endorsed-with-edits', edits: 'tier haiku', now: '2026-09-12T11:59:00.000Z' });
  const [plain] = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible;
  assert.equal(plain.ownerCommentUrl, undefined);
  editFixture(world, (target) => target.comments.push({ id: 'owner-late', url: 'https://github.com/owner/repo/issues/40#issuecomment-owner-late', author: OWNER, body: 'Also use the shared helper.', createdAt: '2026-09-12T12:00:05.000Z' }));
  const [spoke] = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible;
  assert.equal(spoke.kind, 'endorsement');
  assert.equal(spoke.ownerCommentUrl, 'https://github.com/owner/repo/issues/40#issuecomment-owner-late');
});

// fleet #305: an Arbiter-endorsed escalation ruling is finalized by the script, and a declined Endorsement reaches the Principal at once.
const ESCALATION_LABELS = ['needs-triage', 'triage-proposed', 'ready-for-agent', 'fleet-escalation'];
const ENDORSE_TEXT = 'Premises:\n  src/list.js: slices one short @abcdef1 verified @abcdef2';
const ESCALATION_WAKE = { at: '2026-09-09T00:00:00.000Z', recordId: 'endzone:issue-40', wake: 'decision-needed', evidence: 'stuck' };

test('fleet #305: an exact Endorsed on an escalation ruling recorded against its wake (recordId) is finalized by script', () => {
  for (const [name, options] of [['recordId', { each: () => ({ recordId: 'endzone:issue-40', labels: ESCALATION_LABELS }) }]]) {
    const world = arbiterWorld(options);
    world.door({ kind: 'endorsed', text: ENDORSE_TEXT });
    const result = world.finalize();
    assert.deepEqual(result.finalized.map((row) => row.issue), [40], name);
    assert.deepEqual(result.left, [], name);
    const after = world.fixtureIssue();
    const verdict = after.comments.find((entry) => /^## Verdict/.test(entry.body));
    assert.equal(rulingsOn(after).length, 1, name);
    assert.equal(rulingsOn(after)[0].body.split('\n')[0], '## Ruling', name);
    assert.equal(rulingsOn(after)[0].body.split('\n')[1], `Endorsed without edits: ${verdict.url}. Finalized by script (fleet #207).`, name);
    assert.deepEqual([...after.labels].sort(), ['bug', 'fleet-escalation', 'needs-triage', 'ready-for-agent'], name);
    assert.deepEqual(world.ledger().slice(1).map((row) => [row.kind, row.actor]), [['endorsed', 'arbiter'], ['finalized', 'finalize-script']], name);
    assert.deepEqual(world.finalize().finalized, [], `${name}: a replay finalizes nothing`);
    assert.equal(rulingsOn(world.fixtureIssue()).length, 1, name);
    // The unconsumed wake itself still surfaces as its own escalation item; the endorsement does not come back.
    assert.deepEqual(computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible.filter((item) => item.kind !== 'escalation'), [], name);
  }
});

test('fleet #305: an exact Endorsed on an escalation ruling the wake flags but that carries no recordId is left, and the frontier serves it at once', () => {
  const world = arbiterWorld({ each: () => ({ labels: ESCALATION_LABELS }), outbox: [ESCALATION_WAKE] });
  world.door({ kind: 'endorsed', text: ENDORSE_TEXT });
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'escalation');
  assert.equal(rulingsOn(world.fixtureIssue()).length, 0);
  const served = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible.filter((item) => item.kind === 'endorsement');
  assert.equal(served.length, 1);
  assert.match(served[0].reason, /finalize script declined \(escalation/);
});

test('fleet #305: a record id naming another issue does not answer this one: the Endorsement is left with reason escalation', () => {
  const world = arbiterWorld({ each: () => ({ recordId: 'endzone:issue-99', labels: ESCALATION_LABELS }) });
  world.door({ kind: 'endorsed', text: ENDORSE_TEXT });
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'escalation');
});

test("fleet #305: the owner's exact Approved on an escalation ruling is still left with reason escalation", () => {
  const world = finalizeWorld({ each: () => ({ recordId: 'endzone:issue-40' }) });
  assert.deepEqual(world.finalize().finalized, []);
  assert.equal(world.finalize().left[0].reason, 'escalation');
  const labelled = finalizeWorld({ each: () => ({ recordId: 'endzone:issue-40', labels: ESCALATION_LABELS }) });
  assert.equal(labelled.finalize().left[0].reason, 'escalation');
});

test('fleet #305: an endorsed non-escalation proposal already carrying ready-for-agent is still left with reason labels', () => {
  const world = arbiterWorld({ each: () => ({ labels: ['needs-triage', 'triage-proposed', 'ready-for-agent'] }) });
  world.door({ kind: 'endorsed', text: ENDORSE_TEXT });
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'labels');
  assert.match(result.left[0].detail, /ready-for-agent/);
});

test('fleet #305: an exact endorsed row the script declines appears to the Principal at once; one the gate passes still waits 30 minutes', () => {
  const frontier = (world, now = NOW) => computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now }).eligible;
  // (a) a routing label on the issue fails clause 9.
  const labelled = arbiterWorld({ each: () => ({ recordId: 'endzone:issue-40', labels: ['needs-triage', 'triage-proposed', 'needs-info'] }) });
  labelled.door({ kind: 'endorsed', text: ENDORSE_TEXT, now: '2026-09-12T11:59:00.000Z' });
  assert.equal(labelled.finalize().left[0].reason, 'labels');
  const [declined] = frontier(labelled);
  assert.equal(declined.kind, 'endorsement');
  assert.equal(declined.withEdits, false);
  assert.equal(declined.startAt, 'ruling');
  assert.match(declined.reason, /finalize script declined \(labels/);
  assert.match(declined.reason, /skip the claim step/);
  // (b) the owner commented after the Verdict with no Ruling.
  const spoke = arbiterWorld();
  spoke.door({ kind: 'endorsed', text: ENDORSE_TEXT, now: '2026-09-12T11:59:00.000Z' });
  const issues = JSON.parse(fs.readFileSync(spoke.fixture, 'utf8'));
  issues[0].comments.push({ id: 'late', url: 'https://github.com/owner/repo/issues/40#issuecomment-late', author: OWNER, body: 'wait, hold on', createdAt: '2026-09-12T12:00:01.000Z' });
  fs.writeFileSync(spoke.fixture, JSON.stringify(issues));
  const [late] = frontier(spoke, '2026-09-12T12:01:00.000Z');
  assert.equal(late.kind, 'endorsement');
  assert.equal(late.withEdits, false);
  assert.equal(late.startAt, 'ruling');
  assert.match(late.reason, /declined \(owner-commented-after-approval\)/);
  // The negative: a row the gate passes is the script's until it is 30 minutes old.
  const passing = arbiterWorld({ each: () => ({ recordId: 'endzone:issue-40', labels: ESCALATION_LABELS }) });
  passing.door({ kind: 'endorsed', text: ENDORSE_TEXT, now: '2026-09-12T11:50:00.000Z' });
  assert.deepEqual(frontier(passing, '2026-09-12T12:10:00.000Z'), [], '20 minutes: the script has time');
  assert.match(frontier(passing, '2026-09-12T12:30:00.000Z')[0].reason, /older than 30 minutes/);
});

test("fleet #305: the Principal's own Ruling after a declined Endorsement is left alone; a script-written one is finished", () => {
  const world = arbiterWorld({ each: () => ({ labels: ['needs-triage', 'triage-proposed', 'needs-info'] }) });
  world.door({ kind: 'endorsed', text: ENDORSE_TEXT });
  assert.equal(world.finalize().left[0].reason, 'labels');
  const verdict = world.fixtureIssue().comments.find((entry) => /^## Verdict/.test(entry.body));
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  issues[0].comments.push({ id: 'principal-ruling', url: 'https://github.com/owner/repo/issues/40#issuecomment-principal-ruling', author: FLEET, body: '## Ruling\nKept on needs-info.', createdAt: '2026-09-12T12:00:30.000Z' });
  fs.writeFileSync(world.fixture, JSON.stringify(issues));
  assert.ok('2026-09-12T12:00:30.000Z' > verdict.createdAt);
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'ruling-already-posted');
  const after = world.fixtureIssue();
  assert.ok(after.labels.includes('needs-info'));
  assert.ok(!after.labels.includes('ready-for-agent'));
  assert.ok(!after.labels.includes('bug'));
  assert.ok(!world.ledger().some((row) => row.kind === 'finalized'));
  // The positive: a Ruling the script wrote (it died before the relabel) is finished by the recovery path.
  const recovery = arbiterWorld();
  recovery.door({ kind: 'endorsed', text: ENDORSE_TEXT });
  const rows = JSON.parse(fs.readFileSync(recovery.fixture, 'utf8'));
  rows[0].comments.push({ id: 'script-ruling', url: 'https://github.com/owner/repo/issues/40#issuecomment-script-ruling', author: FLEET, body: '## Ruling\nEndorsed without edits. Finalized by script (fleet #207).\n\nbody', createdAt: '2026-09-12T12:00:30.000Z' });
  fs.writeFileSync(recovery.fixture, JSON.stringify(rows));
  assert.ok(recovery.fixtureIssue().labels.includes('triage-proposed'));
  const done = recovery.finalize();
  assert.deepEqual(done.finalized.map((row) => row.issue), [40]);
  assert.equal(rulingsOn(recovery.fixtureIssue()).length, 1);
  assert.ok(!recovery.fixtureIssue().labels.includes('triage-proposed'));
});

test('fleet #305: an exact Endorsed put on hold afterwards is not served to the Principal', () => {
  const world = arbiterWorld();
  world.door({ kind: 'endorsed', text: ENDORSE_TEXT });
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  issues[0].labels.push('haiku-rehearsal');
  fs.writeFileSync(world.fixture, JSON.stringify(issues));
  const result = world.finalize();
  assert.deepEqual(result.finalized, []);
  assert.equal(result.left[0].reason, 'labels');
  const frontier = computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: '2026-09-12T12:01:00.000Z' });
  assert.deepEqual(frontier.eligible, []);
  assert.ok(frontier.skipped.some((entry) => entry.number === 40 && /on hold/.test(entry.reason)));
});

// fleet #362: a lead's lift-only exclusion ("waiting on a restated Premises") holds the ticket from launch, not from triage.
// fleet #366: a lift-only hold is dropped for any open proposal, and any lead hold for a stale-premise restatement; state-merged and expiry holds still hold an ordinary proposal, and Cory's holds and later ones still hold.
const { activeExclusions } = require('../bin/exclusions');
const { selectFrontier: assignmentFrontier } = require('../bin/assignment');
const STALE = { reason: 'stale-premise', premise: 'src/list.js: slices one short @abcdef1' };
const leadHold = (root, { owner = 'pl-endzone', now = '2026-09-01T00:00:00.000Z', recheck = { event: { type: 'exclusion-lifted' } } } = {}) => addExclusion({ root, tenant: 'endzone', issue: 40, reason: 'waiting on a restated premise', evidence: 'lead note', owner, recheck, actor: owner, now });

test('fleet #362 A: a lead-owned lift-only exclusion older than a stale-premise restatement does not hold it from the Arbiter or the door', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  assert.deepEqual(computeFrontierArbiter(world).eligible.map((item) => [item.number, item.escalation]), [[40, true]]);
  assert.equal(world.door({ kind: 'endorsed' }).recorded, true);
});

test('fleet #362 B: a Cory-owned exclusion still holds a stale-premise restatement from the Arbiter and the door', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root, { owner: 'cory' }) });
  assert.deepEqual(computeFrontierArbiter(world).skipped.map((entry) => [entry.number, entry.reason.split(':')[0]]), [[40, 'held']]);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /frontier exclusion/);
});

test('fleet #362 C: a lead-owned exclusion added after the stale-premise restatement still holds it', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root, { now: '2026-09-11T00:00:00.000Z' }) });
  assert.deepEqual(computeFrontierArbiter(world).eligible, []);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /frontier exclusion/);
});

test('fleet #366 D: a lead-owned exclusion older than an ordinary proposal does not hold it from the Arbiter or the door', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root) });
  assert.deepEqual(computeFrontierArbiter(world).eligible.map((item) => [item.number, item.escalation]), [[40, true]]);
  assert.equal(world.door({ kind: 'endorsed' }).recorded, true);
});

test('fleet #366 Return: a stale-premise proposal under a lead hold, Returned, superseded and re-proposed with no reason, is the Arbiter\'s escalation', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  world.door({ kind: 'returned', reasons: '1. no', text: '1. no' });
  assert.match(computeFrontierArbiter(world).skipped[0].reason, /returned/);
  const hash = triage.normalizeIssue(world.fixtureIssue()).bodyHash;
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'superseded', issue: 40, bodyHash: hash, now: '2026-09-12T12:01:00.000Z' });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', '2026-09-12T12:01:00.000Z').get(40), 'frontier exclusion endzone:excl-40-1');
  const second = '2026-09-12T12:02:00.000Z';
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: hash, commentUrl: 'https://github.com/owner/repo/issues/40#issuecomment-second', model: 'opus-5.5', now: second });
  const issues = JSON.parse(fs.readFileSync(world.fixture, 'utf8'));
  issues[0].comments.push({ id: 'second', url: 'https://github.com/owner/repo/issues/40#issuecomment-second', author: FLEET, body: OPEN_PROPOSAL, createdAt: second });
  fs.writeFileSync(world.fixture, JSON.stringify(issues));
  assert.deepEqual(computeFrontierArbiter(world, '2026-09-12T12:03:00.000Z').eligible.map((item) => [item.commentUrl, item.escalation]), [['https://github.com/owner/repo/issues/40#issuecomment-second', true]]);
});

test('fleet #366 criteria-defect: an ordinary proposal answering a criteria-defect escalation under a lead hold is not held, and records no such reason', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root) });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).has(40), false);
  assert.deepEqual(computeFrontierArbiter(world).eligible.map((item) => [item.number, item.escalation]), [[40, true]]);
  assert.throws(() => recordEntry({ root: world.root, tenant: 'endzone', kind: 'proposed', issue: 40, bodyHash: triage.normalizeIssue(world.fixtureIssue()).bodyHash, commentUrl: proposalUrl(40), model: 'opus-5.5', reason: 'criteria-defect', now: NOW }), { code: 'TRIAGE_INVALID', message: /--reason must be one of stale-premise/ });
});

test('fleet #366 Cory: a Cory-owned exclusion still holds an ordinary proposal from the Arbiter and the door', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root, { owner: 'cory' }) });
  assert.deepEqual(computeFrontierArbiter(world).skipped.map((entry) => [entry.number, entry.reason.split(':')[0]]), [[40, 'held']]);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /frontier exclusion/);
});

test('fleet #366 skip: a skip-file entry still holds an ordinary proposal from the Arbiter and the door', () => {
  const world = arbiterWorld({ afterPropose: (root) => { fs.mkdirSync(path.join(root, 'state', 'skip'), { recursive: true }); fs.writeFileSync(path.join(root, 'state', 'skip', 'endzone.json'), '{ "issues": { "40": "reason" } }'); } });
  assert.deepEqual(computeFrontierArbiter(world).skipped.map((entry) => [entry.number, entry.reason.split(':')[0]]), [[40, 'held']]);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /skip file/);
});

test('fleet #366 newer: a lead-owned exclusion added after the ordinary proposal still holds it', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root, { now: '2026-09-11T00:00:00.000Z' }) });
  assert.deepEqual(computeFrontierArbiter(world).eligible, []);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /frontier exclusion/);
});

test('fleet #366 G: the launch frontier still excludes the issue under the lead-owned exclusion with an ordinary proposal', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root) });
  const active = activeExclusions({ root: world.root, tenant: 'endzone', now: NOW });
  assert.deepEqual(active.map((entry) => entry.issue), [40]);
  const launch = assignmentFrontier({ issues: [{ number: 40, state: 'OPEN', labels: ['ready-for-agent'], createdAt: '2026-09-01T00:00:00.000Z' }], readyLabel: 'ready-for-agent', exclusions: active });
  assert.deepEqual(launch.eligible, []);
  assert.equal(launch.excluded[0].reasons[0].code, 'frontier-exclusion');
});

test('fleet #366 plain: an ordinary proposal with no lead hold is eligible with escalation false', () => {
  const world = arbiterWorld();
  assert.deepEqual(computeFrontierArbiter(world).eligible.map((item) => [item.number, item.escalation]), [[40, false]]);
});

test('fleet #366 superseded: a superseded ordinary proposal with no successor holds the lead-owned exclusion again', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root) });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).has(40), false);
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'superseded', issue: 40, bodyHash: triage.normalizeIssue(world.fixtureIssue()).bodyHash, now: '2026-09-11T00:00:00.000Z' });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).get(40), 'frontier exclusion endzone:excl-40-1');
});

test('fleet #366 finalized: a finalized ordinary proposal holds the lead-owned exclusion again', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).has(40), false, 'an open proposal is not held');
  assert.deepEqual(world.finalize().finalized.map((row) => row.issue), [40]);
  assert.equal(triage.readHeldIssues(world.root, 'endzone', '2026-09-12T12:05:00.000Z').get(40), 'frontier exclusion endzone:excl-40-1');
});

test('fleet #366 state-merged: a lead-owned state-merged hold older than an ordinary proposal still holds it from the Arbiter and the door', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root, { recheck: { event: { type: 'state-merged', issue: 41 } } }) });
  assert.deepEqual(computeFrontierArbiter(world).skipped.map((entry) => [entry.number, entry.reason.split(':')[0]]), [[40, 'held']]);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /frontier exclusion/);
});

test('fleet #366 expiry: a lead-owned expiry hold older than an ordinary proposal still holds it from the Arbiter and the door', () => {
  const world = arbiterWorld({ afterPropose: (root) => leadHold(root, { recheck: { expiresAt: '2026-12-01T00:00:00.000Z' } }) });
  assert.deepEqual(computeFrontierArbiter(world).skipped.map((entry) => [entry.number, entry.reason.split(':')[0]]), [[40, 'held']]);
  refusedWith(() => world.door({ kind: 'endorsed' }), 'held', /frontier exclusion/);
});

test('fleet #366 restatement: a stale-premise restatement under a lead-owned state-merged hold is still dropped, as #362 has it', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root, { recheck: { event: { type: 'state-merged', issue: 41 } } }) });
  assert.deepEqual(computeFrontierArbiter(world).eligible.map((item) => [item.number, item.escalation]), [[40, true]]);
  assert.equal(world.door({ kind: 'endorsed' }).recorded, true);
});

test('fleet #366 bounded: the bounded door refuses an ordinary proposal under a lead-owned lift-only hold older than it, with held', () => {
  const world = boundedRoot({ seed: (root) => addExclusion({ root, tenant: 'endzone', issue: 7, reason: 'parked', evidence: 'lead note', owner: 'pl-endzone', recheck: { event: { type: 'exclusion-lifted' } }, actor: 'pl-endzone', now: '2026-09-01T00:00:00.000Z' }) });
  refusal(world, 'held', /frontier exclusion/);
});

test('fleet #362 E: a finalized row after the restatement holds the lead-owned exclusion again', () => {
  const world = finalizeWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).has(40), false, 'an open restatement is not held');
  assert.deepEqual(world.finalize().finalized.map((row) => row.issue), [40]);
  assert.equal(triage.readHeldIssues(world.root, 'endzone', '2026-09-12T12:05:00.000Z').get(40), 'frontier exclusion endzone:excl-40-1');
});

test('fleet #362 F: a declined Endorsement under the lead-owned exclusion reaches the Principal; under a Cory hold it still waits on Cory', () => {
  // The Endorsement is declined by its gate: the ready label is still on the issue (clause 9).
  const endorsedWorld = (owner) => {
    const world = arbiterWorld({ each: () => ({ ...STALE, labels: ['needs-triage', 'triage-proposed', 'ready-for-agent'], comments: [...thread(40, { approval: null, proposal: OPEN_PROPOSAL }), verdictComment(40, '## Verdict\nEndorsed', '2026-09-11T00:00:00.000Z')] }), afterPropose: (root) => leadHold(root, { owner }) });
    recordEntry({ root: world.root, tenant: 'endzone', kind: 'endorsed', issue: 40, bodyHash: triage.normalizeIssue(world.fixtureIssue()).bodyHash, commentUrl: proposalUrl(40), now: '2026-09-11T00:00:00.000Z' });
    return world;
  };
  const leadWorld = endorsedWorld('pl-endzone');
  const served = computeFrontier({ root: leadWorld.root, tenant: 'endzone', fixture: leadWorld.fixture, now: NOW });
  assert.deepEqual(served.eligible.map((item) => item.kind), ['endorsement']);
  assert.match(served.eligible[0].reason, /finalize script declined \(labels/);
  const ownerWorld = endorsedWorld('cory');
  const waiting = computeFrontier({ root: ownerWorld.root, tenant: 'endzone', fixture: ownerWorld.fixture, now: NOW });
  assert.deepEqual(waiting.eligible, []);
  assert.match(waiting.skipped.find((entry) => entry.number === 40).reason, /endorsed, then put on hold; waiting on Cory/);
});

test('fleet #362 G: the launch frontier still excludes the issue under the lead-owned exclusion', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  const active = activeExclusions({ root: world.root, tenant: 'endzone', now: NOW });
  assert.deepEqual(active.map((entry) => entry.issue), [40]);
  const launch = assignmentFrontier({ issues: [{ number: 40, state: 'OPEN', labels: ['ready-for-agent'], createdAt: '2026-09-01T00:00:00.000Z' }], readyLabel: 'ready-for-agent', exclusions: active });
  assert.deepEqual(launch.eligible, []);
  assert.equal(launch.excluded[0].reasons[0].code, 'frontier-exclusion');
});

test('fleet #362 H: a superseded stale-premise proposal with no successor holds the lead-owned exclusion again', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).has(40), false);
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'superseded', issue: 40, bodyHash: triage.normalizeIssue(world.fixtureIssue()).bodyHash, now: '2026-09-11T00:00:00.000Z' });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).get(40), 'frontier exclusion endzone:excl-40-1');
});

test('fleet #362 H2: a rejected stale-premise proposal holds the lead-owned exclusion again', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).has(40), false);
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'rejected', issue: 40, by: OWNER, now: '2026-09-11T00:00:00.000Z' });
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).get(40), 'frontier exclusion endzone:excl-40-1');
});

test('fleet #362 I: an unreadable triage ledger keeps the lead-owned exclusion holding', () => {
  const world = arbiterWorld({ each: () => ({ ...STALE }), afterPropose: (root) => leadHold(root) });
  const file = triage.ledgerPath(world.root, 'endzone');
  fs.writeFileSync(file, `not json\n${fs.readFileSync(file, 'utf8')}`);
  assert.equal(triage.readHeldIssues(world.root, 'endzone', NOW).get(40), 'frontier exclusion endzone:excl-40-1');
});

// fleet #367: a lead's lift-only hold still standing 24 hours after a finalize newer than it pages once from the daily run.
// The finalize runs at NOW, so the page is due a day later; the notice never lifts anything.
const { liftExclusion } = require('../bin/exclusions');
const LEAD_HOLD_DUE = '2026-09-13T12:00:00.000Z';
const holdSends = () => { const sent = []; return { sent, send: (message) => { sent.push(message); return { ok: true, detail: 'sent' }; } }; };
const holdWith = (root, recheck, owner = 'pl-endzone') => addExclusion({ root, tenant: 'endzone', issue: 40, reason: 'waiting on a restated premise', evidence: 'lead note', owner, recheck, actor: owner, now: '2026-09-01T00:00:00.000Z' });
const NOTHING = { flagged: 0, sent: [], failed: [], errors: [] };

test('fleet #367 1: a lead lift-only hold still standing 24 hours after its finalize pages once, names the exclusion and the lift, and is never lifted', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  assert.deepEqual(world.finalize().finalized.map((row) => row.issue), [40]);
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), { flagged: 1, sent: ['endzone:excl-40-1'], failed: [], errors: [] });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].kind, 'dated');
  assert.equal(sent[0].priority, 'normal');
  assert.equal(sent[0].title, 'Fleet: endzone #40 hold never lifted');
  assert.match(sent[0].body, /pl-endzone still holds endzone #40 under exclusion endzone:excl-40-1/);
  assert.match(sent[0].body, /finalized at 2026-09-12T12:00:00\.000Z/);
  assert.match(sent[0].body, /node C:\/Users\/Cory\/fleet\/bin\/exclusions\.js lift --tenant endzone --id endzone:excl-40-1 --actor pl-endzone --evidence "<why>"/);
  assert.deepEqual(activeExclusions({ root: world.root, tenant: 'endzone', now: LEAD_HOLD_DUE }).map((entry) => entry.id), ['endzone:excl-40-1'], 'the notice never lifts');
  assert.equal(JSON.parse(fs.readFileSync(triage.leadHoldNoticePath(world.root), 'utf8')).fired['endzone:excl-40-1'], LEAD_HOLD_DUE);
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: '2026-09-14T12:00:00.000Z', send }).sent, []);
  assert.equal(sent.length, 1, 'a second run never pages the same hold twice');
});

test('fleet #367 2: no page before 24 hours after the finalize, and nothing recorded', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  world.finalize();
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: '2026-09-13T11:59:00.000Z', send }), NOTHING);
  assert.equal(sent.length, 0);
  assert.equal(fs.existsSync(triage.leadHoldNoticePath(world.root)), false);
});

test('fleet #367 3: a refused or thrown page is reported as failed, records nothing, and the next run pages', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  world.finalize();
  const refused = triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send: () => ({ ok: false, detail: 'down' }) });
  assert.deepEqual(refused.failed, [{ id: 'endzone:excl-40-1', detail: 'down' }]);
  assert.deepEqual(refused.sent, []);
  const thrown = triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send: () => { throw new Error('boom'); } });
  assert.deepEqual(thrown.failed, [{ id: 'endzone:excl-40-1', detail: 'send threw: boom' }]);
  assert.equal(fs.existsSync(triage.leadHoldNoticePath(world.root)), false, 'a failed send records nothing');
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: '2026-09-14T08:00:00.000Z', send }).sent, ['endzone:excl-40-1']);
  assert.equal(sent.length, 1);
});

test('fleet #367 4: a hold with a state-merged recheck is not a lift-only hold and is not paged', () => {
  const world = finalizeWorld({ afterPropose: (root) => holdWith(root, { event: { type: 'state-merged', issue: 40 } }) });
  world.finalize();
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), NOTHING);
  assert.equal(sent.length, 0);
});

test('fleet #367 5: a hold with an expiry recheck is not a lift-only hold and is not paged', () => {
  const world = finalizeWorld({ afterPropose: (root) => holdWith(root, { expiresAt: '2026-12-01T00:00:00.000Z' }) });
  world.finalize();
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), NOTHING);
  assert.equal(sent.length, 0);
});

test('fleet #367 6: a hold Cory owns is not paged, even lift-only and finalized', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root, { owner: 'cory' }) });
  world.finalize();
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), NOTHING);
  assert.equal(sent.length, 0);
});

test('fleet #367 7: a hold added after the finalize it would be paged for is not paged', () => {
  const world = finalizeWorld();
  world.finalize();
  leadHold(world.root, { now: '2026-09-13T00:00:00.000Z' });
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), NOTHING);
  assert.equal(sent.length, 0);
});

test('fleet #367 8: a hold over an open proposal, with no finalized row, is not paged', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), NOTHING);
  assert.equal(sent.length, 0);
});

test('fleet #367 9: a lifted hold is not paged', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  world.finalize();
  liftExclusion({ root: world.root, tenant: 'endzone', id: 'endzone:excl-40-1', actor: 'pl-endzone', evidence: 'premise restated', now: '2026-09-12T13:00:00.000Z' });
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send }), NOTHING);
  assert.equal(sent.length, 0);
});

// fleet #406: an issue-closed hold is the PR watcher's to lift when the issue closes, so a lead's wait on one is not a lift-only hold.
test('fleet #406: a lead issue-closed hold older than a finalize more than 24 hours old is not paged; the lift-only hold still is', () => {
  const later = '2026-09-15T12:00:00.000Z';
  const { sent, send } = holdSends();
  const waiting = finalizeWorld({ afterPropose: (root) => holdWith(root, { event: { type: 'issue-closed', issue: 20 } }) });
  waiting.finalize();
  assert.deepEqual(triage.runLeadHoldNotice({ root: waiting.root, now: later, send }), NOTHING);
  assert.equal(sent.length, 0);
  const lifted = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  lifted.finalize();
  assert.equal(triage.runLeadHoldNotice({ root: lifted.root, now: later, send }).flagged, 1);
  assert.equal(sent.length, 1);
});

test('fleet #367 10: a dry run returns the page and sends and writes nothing', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  world.finalize();
  const { sent, send } = holdSends();
  const result = triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send, dryRun: true });
  assert.equal(result.flagged, 1);
  assert.deepEqual(result.sent, []);
  assert.equal(result.messages.length, 1);
  assert.match(result.messages[0].body, /endzone:excl-40-1/);
  assert.equal(sent.length, 0);
  assert.equal(fs.existsSync(triage.leadHoldNoticePath(world.root)), false);
});

test('fleet #367 11: an unreadable ledger for one tenant is reported and does not stop a hold on another tenant', () => {
  const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
  world.finalize();
  fs.writeFileSync(triage.ledgerPath(world.root, 'alpha'), 'not json\n{"kind":"proposed"}\n');
  const { sent, send } = holdSends();
  const result = triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send });
  assert.deepEqual(result.errors.map((error) => error.tenant), ['alpha'], 'alpha sorts first, so the hold on endzone is read after it');
  assert.match(result.errors[0].detail, /invalid triage JSON/);
  assert.deepEqual(result.sent, ['endzone:excl-40-1']);
  assert.equal(sent.length, 1);
});

test('fleet #367 12: a bad state file reads as empty, reports one error naming the file, pages the due hold once, and the repaired file never repeats it', () => {
  const bad = ['', '{"schemaVersion":1,"fired":{"endzone:excl-40-1":"2026-09-13T12:00:00.000Z"', '{}', '[]', 'null', '{"fired":null}', '{"fired":[]}'];
  for (const content of bad) {
    const world = finalizeWorld({ afterPropose: (root) => leadHold(root) });
    world.finalize();
    const file = triage.leadHoldNoticePath(world.root);
    fs.writeFileSync(file, content);
    const { sent, send } = holdSends();
    const first = triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send });
    assert.deepEqual(first.sent, ['endzone:excl-40-1'], `${JSON.stringify(content)}: the due hold pages`);
    assert.deepEqual(first.errors.map((error) => error.file), [file], `${JSON.stringify(content)}: one error, naming the file`);
    const second = triage.runLeadHoldNotice({ root: world.root, now: '2026-09-14T12:00:00.000Z', send });
    assert.deepEqual([second.sent, second.errors], [[], []], `${JSON.stringify(content)}: the repaired file pages nothing and reports nothing`);
    assert.equal(sent.length, 1, `${JSON.stringify(content)}: never twice`);
  }
});

test('fleet #367 13: a page that fails to send is not recorded, and only that hold pages on the next run', () => {
  const holdOn = (root, issue) => addExclusion({ root, tenant: 'endzone', issue, reason: 'waiting on a restated premise', evidence: 'lead note', owner: 'pl-endzone', recheck: { event: { type: 'exclusion-lifted' } }, actor: 'pl-endzone', now: '2026-09-01T00:00:00.000Z' });
  const world = finalizeWorld({ numbers: [40, 41, 42], afterPropose: (root) => [40, 41, 42].forEach((issue) => holdOn(root, issue)) });
  assert.deepEqual(world.finalize().finalized.map((row) => row.issue), [40, 41, 42]);
  const flaky = (message) => (message.title.includes(' #41 ') ? { ok: false, detail: 'down' } : { ok: true });
  const first = triage.runLeadHoldNotice({ root: world.root, now: LEAD_HOLD_DUE, send: flaky });
  assert.deepEqual(first.sent, ['endzone:excl-40-1', 'endzone:excl-42-1']);
  assert.deepEqual(first.failed, [{ id: 'endzone:excl-41-1', detail: 'down' }]);
  assert.deepEqual(first.errors, []);
  const { sent, send } = holdSends();
  assert.deepEqual(triage.runLeadHoldNotice({ root: world.root, now: '2026-09-14T08:00:00.000Z', send }).sent, ['endzone:excl-41-1']);
  assert.equal(sent.length, 1, 'only the failed hold pages again');
  assert.match(sent[0].title, / #41 /);
});

// fleet #471 (QA ruling 11): the Verdict that answers a proposal is matched by the thread, not by this host's clock. The
// proposed row's `at` is this host's time and a comment's createdAt is GitHub's; a host clock ahead of GitHub hid a Verdict
// posted seconds after its proposal, so finalize saw no Verdict and the door posted a second one.
const SKEW_PROPOSAL = { id: 'proposal-40', url: proposalUrl(40), author: FLEET, body: OPEN_PROPOSAL, createdAt: '2026-09-09T23:59:48.000Z' };
const skewThread = () => [SKEW_PROPOSAL, verdictComment(40, '## Verdict\nEndorsed', '2026-09-09T23:59:54.000Z')];

test('fleet #471 QA ruling 11 (a): a Verdict posted seconds after its proposal is found by the thread, so finalize finalizes it', () => {
  const world = finalizeWorld({ each: () => ({ comments: skewThread() }) });
  // The door records the endorsed claim before it posts the Verdict; the claim is the state finalize acts on.
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'endorsed', issue: 40, bodyHash: triage.normalizeIssue(world.fixtureIssue()).bodyHash, commentUrl: proposalUrl(40), now: '2026-09-10T00:00:01.000Z' });
  const result = world.finalize();
  assert.deepEqual(result.finalized.map((row) => row.issue), [40], 'the Endorsed Verdict finalizes');
  assert.deepEqual(result.left, [], 'nothing is left as no-verdict');
});

test('fleet #471 QA ruling 11 (b): with the endorsed row recorded, a second door run posts no second Verdict and is refused', () => {
  const world = finalizeWorld({ each: () => ({ comments: skewThread() }) });
  const hash = triage.normalizeIssue(world.fixtureIssue()).bodyHash;
  recordEntry({ root: world.root, tenant: 'endzone', kind: 'endorsed', issue: 40, bodyHash: hash, commentUrl: proposalUrl(40), now: '2026-09-10T00:00:01.000Z' });
  const verdicts = () => world.fixtureIssue().comments.filter((comment) => /^## Verdict/.test(comment.body)).length;
  const before = verdicts();
  let refusal = null;
  try { triage.verdictDoor({ root: world.root, tenant: 'endzone', issue: 40, kind: 'endorsed', fixture: world.fixture, now: '2026-09-10T00:00:02.000Z', env: {}, send: () => ({ ok: true }) }); } catch (error) { refusal = error; }
  assert.ok(refusal && refusal.code === 'VERDICT_REFUSED' && refusal.condition === 'no-open-proposal', `a second Verdict is refused (got ${refusal && refusal.message})`);
  assert.equal(verdicts(), before, 'and no second Verdict comment is posted');
});

test('fleet #471 QA ruling 11 (b): with no outcome recorded, the same skew does not put the ticket on the Arbiter frontier as awaiting a Verdict', () => {
  const world = finalizeWorld({ each: () => ({ comments: skewThread() }) });
  const frontier = triage.computeArbiterFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW });
  assert.deepEqual(frontier.eligible.map((item) => item.number), [], 'a posted Verdict is not awaited');
  assert.match(frontier.skipped.find((item) => item.number === 40).reason, /^verdict-posted/);
});

test('fleet #471 QA ruling 11 (c): an older Verdict before the current proposal\'s comment is a superseded proposal\'s, even when it is newer than the new row', () => {
  const oldProposal = { id: 'old-proposal', url: 'https://github.com/owner/repo/issues/40#issuecomment-old-proposal', author: FLEET, body: OPEN_PROPOSAL, createdAt: '2026-09-09T23:00:00.000Z' };
  const oldVerdict = { id: 'old-verdict', url: 'https://github.com/owner/repo/issues/40#issuecomment-old-verdict', author: FLEET, body: '## Verdict\nReturned\n1. superseded', createdAt: '2026-09-10T00:00:30.000Z' };
  const newProposal = { ...SKEW_PROPOSAL, createdAt: '2026-09-10T00:00:45.000Z' };
  const world = finalizeWorld({ each: () => ({ comments: [oldProposal, oldVerdict, newProposal] }) });
  const frontier = triage.computeArbiterFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW });
  assert.deepEqual(frontier.eligible.map((item) => item.number), [40], 'the new proposal still awaits its own Verdict');
});

test('fleet #471 QA ruling 11 (d): a proposal comment missing from the thread falls back to the time rule', () => {
  const after = finalizeWorld({ each: () => ({ comments: [verdictComment(40, '## Verdict\nEndorsed', '2026-09-10T00:00:05.000Z')] }) });
  const before = finalizeWorld({ each: () => ({ comments: [verdictComment(40, '## Verdict\nEndorsed', '2026-09-09T23:59:54.000Z')] }) });
  const frontierOf = (world) => triage.computeArbiterFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW });
  assert.match(frontierOf(after).skipped.find((item) => item.number === 40).reason, /^verdict-posted/, 'a Verdict newer than the row is the Verdict');
  assert.deepEqual(frontierOf(before).eligible.map((item) => item.number), [40], 'a Verdict older than the row is not');
});

test('fleet #471 QA ruling 11 (e): an owner Approved seconds after the proposal, before the proposed row\'s clock, still refuses the Verdict', () => {
  const approved = { id: 'owner-approved', url: 'https://github.com/owner/repo/issues/40#issuecomment-owner-approved', author: OWNER, body: 'Approved', createdAt: '2026-09-09T23:59:50.000Z' };
  const world = finalizeWorld({ each: () => ({ comments: [SKEW_PROPOSAL, approved] }) });
  let refusal = null;
  try { triage.verdictDoor({ root: world.root, tenant: 'endzone', issue: 40, kind: 'endorsed', fixture: world.fixture, now: NOW, env: {}, send: () => ({ ok: true }) }); } catch (error) { refusal = error; }
  assert.ok(refusal && refusal.condition === 'owner-spoke', `the owner's Approved refuses the Verdict (got ${refusal && refusal.message})`);
});

// fleet #471 (QA ruling 14): the owner's words are judged by their place in the thread, as the Verdict is (ruling 11). Here the
// host clock runs 10 minutes ahead of GitHub: the proposed row's `at` is 10 minutes after the proposal comment's createdAt.
const AHEAD_PROPOSAL = { id: 'proposal-40', url: proposalUrl(40), author: FLEET, body: OPEN_PROPOSAL, createdAt: '2026-09-09T23:50:00.000Z' };
const ownerWords = (body, createdAt = '2026-09-09T23:51:00.000Z') => ({ id: `owner-${createdAt}`, url: approvalUrl(40), author: OWNER, body, createdAt });
const aheadWorld = (extra) => finalizeWorld({ each: () => ({ comments: [AHEAD_PROPOSAL, ...extra] }) });
const frontierOf = (world) => computeFrontier({ root: world.root, tenant: 'endzone', fixture: world.fixture, now: NOW }).eligible;

test('fleet #471 QA ruling 14 (a): with the host clock ten minutes ahead, an exact Approved a minute after the proposal is finalized, and the frontier lists it as an approval', () => {
  assert.deepEqual(aheadWorld([ownerWords('Approved')]).finalize().finalized.map((row) => row.issue), [40], 'finalize takes the owner\'s Approved');
  const items = frontierOf(aheadWorld([ownerWords('Approved')]));
  assert.deepEqual(items.map((item) => [item.kind, item.number]), [['approval', 40]], 'the frontier serves the Approved, not "awaiting approval"');
});

test('fleet #471 QA ruling 14 (b): the same skew with Approved with: hands the approval, with its edits, to the frontier', () => {
  const items = frontierOf(aheadWorld([ownerWords('Approved with: tier sonnet')]));
  assert.deepEqual(items.map((item) => [item.kind, item.number, item.withEdits]), [['approval', 40, true]]);
});

test('fleet #471 QA ruling 14 (c): the same skew with Re-propose is served as a reproposal', () => {
  const items = frontierOf(aheadWorld([ownerWords('Re-propose: the scope changed')]));
  assert.deepEqual(items.map((item) => [item.kind, item.number]), [['reproposal', 40]]);
});

test('fleet #471 QA ruling 14 (d): an owner Approved that sits BEFORE the current proposal in the thread is ignored, even when its createdAt is later than the row (clock behind)', () => {
  // The thread is in GitHub's own order: the Approved was posted before the current proposal's comment, which the clock behind
  // (the row's at) would have put before it, but the Approved's createdAt (00:00:05) is still later than the row's (00:00:00).
  const world = finalizeWorld({ each: () => ({ comments: [ownerWords('Approved', '2026-09-10T00:00:05.000Z'), { ...AHEAD_PROPOSAL, createdAt: '2026-09-10T00:00:10.000Z' }] }) });
  assert.deepEqual(world.finalize().finalized, [], 'an older Approved finalizes nothing');
  assert.deepEqual(frontierOf(world).filter((item) => item.kind === 'approval'), [], 'and the frontier serves no approval from it');
});

test('fleet #471 QA ruling 14 (e): a proposal comment missing from the thread falls back to the time rule for the owner\'s words', () => {
  const after = finalizeWorld({ each: () => ({ comments: [ownerWords('Approved', '2026-09-10T00:00:30.000Z')] }) });
  assert.deepEqual(frontierOf(after).map((item) => [item.kind, item.number]), [['approval', 40]], 'an Approved newer than the row counts');
  const before = finalizeWorld({ each: () => ({ comments: [ownerWords('Approved', '2026-09-09T23:59:00.000Z')] }) });
  assert.deepEqual(frontierOf(before).filter((item) => item.kind === 'approval'), [], 'an Approved older than the row does not');
});
