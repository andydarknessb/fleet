'use strict';
// #131 (spec #91): a weekly scorecard, the audit's eight rows, written each Monday for the
// previous Monday-to-Sunday week, with its headline riding the daily summary.
// Red-tell: before bin/weekly-scorecard.js nothing weekly exists.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { makeTempDir } = require('./temp-dir');
const test = require('node:test');
const workState = require('../bin/work-state');
const { buildScorecard, writeScorecard, parseEscapedFrom, isReviewFollowUp, renderScorecard, latestScorecard, headlineOf, cli, WEEKLY_SCORECARD_FLAGS, WeeklyScorecardError } = require('../bin/weekly-scorecard');

const NOW = '2026-09-28T12:40:00.000Z'; // Monday: the week is 2026-09-21..2026-09-27
const H = (n) => String(n).repeat(40).slice(0, 40);

function rootDir() {
  const root = makeTempDir('fleet-scorecard-');
  for (const dir of ['tenants', 'config', 'state/sentinel/shadow', 'state/verify']) fs.mkdirSync(path.join(root, dir), { recursive: true });
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', github: 'andydarknessb/Endzone-Empire', branchPrefix: 'fleet/' }));
  return root;
}

// One unit through the ledger. `steps` are [state, at] pairs after the reservation;
// `formal` records a formal review at that time (while in review).
function unit(root, issue, reservedAt, steps, { formal = null, risk = null, budget = null } = {}) {
  const id = `endzone:issue-${issue}`;
  let revision = workState.reserveRecord({ root, id, tenant: 'endzone', issue, idempotencyKey: `res-${issue}`, now: reservedAt }).revision;
  let riskDone = false;
  steps.forEach(([to, at, extra = {}], index) => {
    if (risk && !riskDone && to === 'pr-open') {
      riskDone = true;
      revision = workState.recordReview({ root, id, expectedRevision: revision, actor: `ic-${issue}`, idempotencyKey: `risk-${issue}`, now: risk, review: { kind: 'risk', headSha: H(issue), artifact: `state/reviews/endzone_issue-${issue}/risk-001.json` } }).revision;
    }
    revision = workState.transitionRecord({ root, id, expectedRevision: revision, to, idempotencyKey: `t-${issue}-${index}`, now: at, prNumber: 100 + issue, githubState: 'MERGED', githubMergedAt: at, testOnly: true, ...extra }).revision;
    if (budget && to === 'implementing') {
      revision = workState.recordBudget({ root, id, expectedRevision: revision, phase: 'warn', tokens: 61000, idempotencyKey: `w-${issue}`, now: budget }).revision;
    }
    if (formal && to === 'review' && !steps.slice(index + 1).some(([next]) => next === 'review')) {
      revision = workState.recordReview({ root, id, expectedRevision: revision, actor: 'pl-endzone', idempotencyKey: `formal-${issue}`, now: formal, review: { kind: 'formal', headSha: H(issue), artifact: `state/reviews/endzone_issue-${issue}/formal-001.json` } }).revision;
    }
  });
  return { id, revision };
}

function fixtureWeek() {
  const root = rootDir();
  // #11: 2 h reserve to merge, one formal review, a budget warning.
  unit(root, 11, '2026-09-22T00:00:00.000Z', [['implementing', '2026-09-22T00:10:00.000Z'], ['pr-open', '2026-09-22T00:30:00.000Z'], ['review', '2026-09-22T00:40:00.000Z'], ['merged', '2026-09-22T02:00:00.000Z']], { formal: '2026-09-22T01:00:00.000Z', budget: '2026-09-22T00:20:00.000Z' });
  // #12: sent back once, then merged 4 h after reservation, with a risk review.
  unit(root, 12, '2026-09-23T00:00:00.000Z', [['implementing', '2026-09-23T00:10:00.000Z'], ['pr-open', '2026-09-23T00:30:00.000Z'], ['review', '2026-09-23T00:40:00.000Z'], ['revision', '2026-09-23T01:00:00.000Z'], ['pr-open', '2026-09-23T02:00:00.000Z'], ['review', '2026-09-23T02:30:00.000Z'], ['merged', '2026-09-23T04:00:00.000Z']], { formal: '2026-09-23T03:00:00.000Z', risk: '2026-09-23T00:20:00.000Z' });
  // #13: reserved the week before, escalated on a budget for 72 h, merged with NO formal review.
  unit(root, 13, '2026-09-20T00:00:00.000Z', [['implementing', '2026-09-20T00:30:00.000Z'], ['escalated', '2026-09-21T01:00:00.000Z', { evidence: 'budget: 400000 job tokens >= 350000' }], ['implementing', '2026-09-24T01:00:00.000Z', { evidence: 'ruling: resume' }], ['pr-open', '2026-09-24T01:30:00.000Z'], ['review', '2026-09-24T02:00:00.000Z'], ['merged', '2026-09-24T03:00:00.000Z']]);
  // #14: merged without a formal review, acknowledged by a ruling.
  unit(root, 14, '2026-09-25T00:00:00.000Z', [['implementing', '2026-09-25T00:10:00.000Z'], ['pr-open', '2026-09-25T00:20:00.000Z'], ['review', '2026-09-25T00:30:00.000Z'], ['merged', '2026-09-25T01:00:00.000Z']]);
  fs.writeFileSync(path.join(root, 'config', 'review-exceptions.json'), JSON.stringify({ exceptions: [{ recordId: 'endzone:issue-14', head: 'unrecorded', ruling: 'test ruling' }] }));
  // #10: merged the week before; never counted.
  unit(root, 10, '2026-09-15T00:00:00.000Z', [['implementing', '2026-09-15T00:10:00.000Z'], ['pr-open', '2026-09-15T00:20:00.000Z'], ['review', '2026-09-15T00:30:00.000Z'], ['merged', '2026-09-15T01:00:00.000Z']], { formal: '2026-09-15T00:40:00.000Z' });
  // Watchdog shadow: 4 ticks in the week, 1 fleet-dead; the week before is ignored.
  const tick = (at, conditions) => JSON.stringify({ at, mode: 'live', conditions });
  fs.writeFileSync(path.join(root, 'state', 'sentinel', 'shadow', '20260922.jsonl'), [tick('2026-09-22T00:00:00Z', []), tick('2026-09-22T00:15:00Z', ['fleet-dead']), tick('2026-09-22T00:30:00Z', ['dated:x']), tick('2026-09-22T00:45:00Z', [])].join('\n'));
  fs.writeFileSync(path.join(root, 'state', 'sentinel', 'shadow', '20260915.jsonl'), [tick('2026-09-15T00:00:00Z', ['fleet-dead']), tick('2026-09-15T00:15:00Z', ['fleet-dead'])].join('\n'));
  // Ledger verification history: one fail and one pass in the week.
  fs.writeFileSync(path.join(root, 'state', 'verify', 'history.jsonl'), [
    { at: '2026-09-10T00:00:00Z', pass: true }, { at: '2026-09-22T00:00:00Z', pass: false, findingsByKind: { 'merged-without-review': 1 } }, { at: '2026-09-23T00:00:00Z', pass: true },
  ].map((l) => JSON.stringify(l)).join('\n'));
  return root;
}

function ghStub({ failIssues = false } = {}) {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    if (args[0] === 'issue' && args[1] === 'list') {
      if (failIssues) throw new Error('HTTP 502');
      return JSON.stringify([
        { number: 900, createdAt: '2026-09-24T00:00:00Z', body: '### What happened\n\nboom\n\n### Escaped from PR #\n\n112\n' },
        { number: 901, createdAt: '2026-09-24T00:00:00Z', body: '### What happened\n\nx\n\n### Escaped from PR #\n\n_No response_\n' },
        { number: 902, createdAt: '2026-09-25T00:00:00Z', body: 'filed by hand, no form' },
        { number: 903, createdAt: '2026-09-26T00:00:00Z', body: '### Escaped from PR #\n#77' },
      ]);
    }
    if (args[0] === 'pr' && args[1] === 'view') {
      const heads = { 112: 'fleet/12-thing', 77: 'feature/by-hand' };
      return JSON.stringify({ number: Number(args[2]), headRefName: heads[Number(args[2])] });
    }
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };
  return { gh, calls };
}

const collectorReport = () => ({
  period: { since: '2026-09-21T00:00:00.000Z', until: '2026-09-28T00:00:00.000Z' },
  unitMetrics: { completedUnits: 4, icJobTokensMedian: 50000, icJobTokensP90: 90000, icByModel: { haiku: { units: 1, jobTokensMedian: 30000, jobTokensP90: 30000, target: null, pass: null }, sonnet: { units: 3, jobTokensMedian: 60000, jobTokensP90: 90000, target: null, pass: null } } },
  riskReviewer: { runs: 2, jobTokens: 8000, freshTokens: 9000, byModel: { opus: { runs: 2, jobTokens: 8000 } } },
});

function build(root = fixtureWeek(), stub = ghStub()) {
  return buildScorecard({ root, now: NOW, gh: stub.gh, collect: () => collectorReport() });
}

test('#131: a fixture week produces every row in markdown and JSON', () => {
  const root = fixtureWeek();
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => collectorReport() });
  assert.equal(card.week.label, '2026-09-21..2026-09-27');
  const json = JSON.parse(fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.json'), 'utf8'));
  assert.deepEqual(json.rows.map((r) => r.key), ['throughput', 'cycleTime', 'issueToMergeTail', 'sentBack', 'reviewGate', 'escapedDefects', 'availability', 'waitingOnCory', 'icIdleShare', 'reviewPickup', 'icCost', 'boundedAuthority', 'usageLimit']);
  assert.equal(json.rows[json.rows.length - 1].key, 'usageLimit', 'fleet #388 adds the last row');
  const md = fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8');
  for (const area of ['Throughput', 'Cycle time', 'Issue-to-merge tail', 'Sent back at least once', 'Review gate', 'Escaped defects', 'Availability', 'Waiting on Cory', 'IC idle share', 'Review pickup latency', 'IC cost', 'Bounded authority', 'Weekly-limit points per unit']) {
    assert.match(md, new RegExp(`^\\| ${area.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')} \\|`, 'm'), area);
  }
});

test('#131: the ledger rows: throughput, cycle time, tail and sent back', () => {
  const card = build();
  const row = (key) => card.rows.find((r) => r.key === key);
  assert.equal(row('throughput').figures.merged, 4, '#10 merged the week before and is not counted');
  assert.deepEqual(row('cycleTime').figures, { units: 4, medianHours: 3, p90Hours: 99, maxHours: 99, maxIssue: 13 });
  assert.equal(row('cycleTime').status, 'watch');
  assert.deepEqual(row('issueToMergeTail').figures.units.map((u) => [u.issue, u.hours, u.decisionHours]), [[13, 99, 72]]);
  assert.deepEqual(row('sentBack').figures, { units: 1, of: 4, rate: 0.25, maxSendBacks: 1, maxIssue: 12 });
});

test('#131: the review gate counts formal and risk reviews and separates acknowledged merges', () => {
  const card = build();
  const gate = card.rows.find((r) => r.key === 'reviewGate');
  assert.equal(gate.figures.formal, 2);
  assert.equal(gate.figures.risk, 1);
  assert.deepEqual(gate.figures.mergedWithoutReview, [13]);
  assert.deepEqual(gate.figures.acknowledged, [14]);
  assert.equal(gate.status, 'weak');
});

test('#131: the escaped-defects row prints the classified and the unclassified count', () => {
  const card = build();
  const row = card.rows.find((r) => r.key === 'escapedDefects');
  assert.deepEqual(row.figures, { bugs: 4, escapedFromFleet: [{ issue: 900, pr: 112 }], reviewFollowUps: [], namedNonFleet: [{ issue: 903, pr: 77 }], none: [], unknown: 0, fromProposal: 0, unclassified: 2, merged: 4, rate: 0.25, ownerFiled: 0, fleetFiled: 0, otherFiled: 1 });
  assert.match(row.result, /1 escaped from a fleet PR/);
  assert.match(row.result, /2 unclassified/);
});

// Ruled 2026-10-09: a bug filed from a fleet review finding was caught by review, not escaped.
function followUpGhStub(issues) {
  return {
    gh: (args) => {
      if (args[0] === 'issue' && args[1] === 'list') return JSON.stringify(issues);
      if (args[0] === 'pr' && args[1] === 'view') return JSON.stringify({ number: Number(args[2]), headRefName: { 112: 'fleet/12-thing', 77: 'feature/by-hand' }[Number(args[2])] });
      throw new Error(`unexpected gh ${args.join(' ')}`);
    },
  };
}
const followUpBody = (pr) => `### Escaped from PR #\n\n${pr}\n\n### What happened\n\nFollow-up from the formal review of PR #${pr} (#12), artifact \`state/reviews/endzone_issue-12/formal-001.json\`, non-blocking.`;

test('2026-10-09: a fleet-PR bug citing a review artifact is a review follow-up, not an escape, and stays out of the rate', () => {
  const stub = followUpGhStub([
    { number: 920, createdAt: '2026-09-24T00:00:00Z', body: followUpBody(112) },
    { number: 921, createdAt: '2026-09-24T00:00:00Z', body: followUpBody(77) },
  ]);
  const row = build(fixtureWeek(), stub).rows.find((r) => r.key === 'escapedDefects');
  assert.deepEqual(row.figures.reviewFollowUps, [{ issue: 920, pr: 112 }]);
  assert.deepEqual(row.figures.escapedFromFleet, []);
  assert.deepEqual(row.figures.namedNonFleet, [{ issue: 921, pr: 77 }], 'a follow-up of a non-fleet PR is still another PR\'s');
  assert.equal(row.figures.rate, 0);
  assert.equal(row.status, 'good');
  assert.match(row.result, /0 escaped from a fleet PR, 1 review follow-up from a fleet PR \(#920 from PR #112\)/);
});

test('2026-10-09: a plain fleet-PR bug still escapes beside a review follow-up', () => {
  const stub = followUpGhStub([
    { number: 920, createdAt: '2026-09-24T00:00:00Z', body: followUpBody(112) },
    { number: 922, createdAt: '2026-09-24T00:00:00Z', body: '### Escaped from PR #\n\n112\n\n### What happened\n\nboom' },
  ]);
  const row = build(fixtureWeek(), stub).rows.find((r) => r.key === 'escapedDefects');
  assert.deepEqual(row.figures.escapedFromFleet, [{ issue: 922, pr: 112 }]);
  assert.deepEqual(row.figures.reviewFollowUps, [{ issue: 920, pr: 112 }]);
  assert.equal(row.figures.rate, 0.25, 'only the true escape is over the 4 merged');
  assert.notEqual(row.status, 'good');
  assert.match(row.result, /1 escaped from a fleet PR \(#922 from PR #112\), 0 filed by the owner, 0 by the fleet, 1 by neither, 1 review follow-up from a fleet PR \(#920 from PR #112\)/);
});

test('2026-10-09: isReviewFollowUp counts only a fleet review of the bug\'s own escaped-from PR', () => {
  assert.equal(isReviewFollowUp('Follow-up from the formal review of PR #1884 (#1883), artifact `state/reviews/endzone_issue-1883/formal-001.json` ...', 1884), true);
  assert.equal(isReviewFollowUp('From the formal review of PR #1871 (#1855), finding formal-001 f1 (minor). Fleet artifact: state/reviews/endzone_issue-1855/formal-001.json.', 1871), true);
  assert.equal(isReviewFollowUp('Escaped from PR #1786 (#1775). Formal review finding formal-001-f5, ruled 2026-10-01.', 1786), true);
  assert.equal(isReviewFollowUp('Escaped from PR #12. Risk finding risk-002 (minor).', 12), true);
  // #1842: escaped from PR #1837, found in the review of a different PR (#1838): an escape.
  assert.equal(isReviewFollowUp('Found in the formal review of PR #1838 (#1831): `state/reviews/endzone_issue-1831/formal-001.json`', 1837), false);
  assert.equal(isReviewFollowUp('Escaped from PR #200. Found in the formal review of PR #201 (#190), finding formal-001.', 200), false, 'a review of PR #B, escaped from #A');
  assert.equal(isReviewFollowUp('Found by qa-reviewer on #1201; the gap predates #1201. Escaped from PR #1100.', 1100), false);
  assert.equal(isReviewFollowUp('Review of PR #18840 (#1).', 1884), false, 'the PR number is a whole number');
  assert.equal(isReviewFollowUp('PR #1786 broke it.\n\nThe artifact is formal-001-f5 of another issue.', 1786), false, 'the finding id must follow on the same line');
  assert.equal(isReviewFollowUp('state/reviews/endzone_issue-9/risk-001.json', 9), false, 'a bare artifact path qualifies nothing');
  assert.equal(isReviewFollowUp('Risk review risk-002 flagged this.', 2), false, 'a bare finding id qualifies nothing');
  assert.equal(isReviewFollowUp('informal-001x and formal-12 after PR #5', 5), false);
  assert.equal(isReviewFollowUp('formal review of PR #5', null), false);
  assert.equal(isReviewFollowUp(null, 5), false);
});

// 2026-12-23 (fleet #469): "review of #N" is a review follow-up too, and the row says who filed its escapes.
const FILED = '2026-09-24T00:00:00Z';
const escapeGhStub = (issues, heads = { 112: 'fleet/12-thing', 77: 'feature/by-hand' }) => ({
  gh: (args) => {
    if (args[0] === 'issue' && args[1] === 'list') return JSON.stringify(issues);
    if (args[0] === 'pr' && args[1] === 'view') return JSON.stringify({ number: Number(args[2]), headRefName: heads[Number(args[2])] });
    throw new Error(`unexpected gh ${args.join(' ')}`);
  },
});
const rulingComment = (escaped) => ({ createdAt: '2026-09-25T00:00:00Z', body: `## Ruling\nEscaped from: ${escaped}\nRuling: none needed` });
const escapeFormBody = (pr) => `### Escaped from PR #\n\n${pr}\n\n### What happened\n\nboom`;
const withTenantLogins = (root) => fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', github: 'andydarknessb/Endzone-Empire', branchPrefix: 'fleet/', ownerLogin: 'andydarknessb', fleetIdentity: 'andydarknessb-fleet' }));
const escapedRowOf = (root, stub) => buildScorecard({ root, now: NOW, gh: stub.gh, collect: () => collectorReport() }).rows.find((r) => r.key === 'escapedDefects');

test('2026-12-23: "Follow-up from the formal review of #N" is a review follow-up of PR #N, not an escape', () => {
  const body = 'Follow-up from the formal review of #3469 (ticket #3421), findings in state/reviews/endzone_issue-3421/formal-001.json.';
  assert.equal(isReviewFollowUp(body, 3469), true);
  const row = escapedRowOf(fixtureWeek(), escapeGhStub([{ number: 930, createdAt: FILED, body, comments: [rulingComment('#3469')] }], { 3469: 'fleet/3421-x' }));
  assert.deepEqual(row.figures.reviewFollowUps, [{ issue: 930, pr: 3469 }]);
  assert.deepEqual(row.figures.escapedFromFleet, []);
  assert.equal(row.figures.rate, 0);
  assert.equal(row.status, 'good');
  assert.match(row.result, /0 escaped from a fleet PR, 1 review follow-up from a fleet PR \(#930 from PR #3469\)/);
});

test('2026-12-23: "Found in the formal review of #N" about another PR is still an escape', () => {
  const body = 'Found in the formal review of #3458 (pre-existing, not from this PR), state/reviews/endzone_issue-3458/formal-001.json.';
  assert.equal(isReviewFollowUp(body, 3457), false);
  const row = escapedRowOf(fixtureWeek(), escapeGhStub([{ number: 931, createdAt: FILED, body, comments: [rulingComment('#3457')] }], { 3457: 'fleet/3457-x' }));
  assert.deepEqual(row.figures.escapedFromFleet, [{ issue: 931, pr: 3457 }]);
  assert.deepEqual(row.figures.reviewFollowUps, []);
});

test('2026-12-23: "review of #N" matches only that whole number, and "review of PR #N" still matches', () => {
  assert.equal(isReviewFollowUp('review of #34690', 3469), false);
  assert.equal(isReviewFollowUp('review of PR #3469', 3469), true);
  assert.equal(isReviewFollowUp('review of #3469', 3469), false, 'a PR-less citation needs a filing word before it');
  assert.equal(isReviewFollowUp('Found in the review of #3469', 3469), true);
});

// 2026-12-23 (fleet #469 ruling 4): "review of #N" without "PR" counts only with a filing word before it on its line.
test('2026-12-23: a PR-less review citation is a follow-up only when a filing word precedes it on its line', () => {
  const followUps = [
    ['Follow-up from the formal review of #3469 (ticket #3421), findings in state/reviews/endzone_issue-3421/formal-001.json.', 3469],
    ['Found in the formal review of #63 (state/reviews/statelite_issue-63/formal-001.json), all minor', 63],
    ['Findings from the formal review of PR #3465 (#3409), all minor or nit:', 3465],
    ['review of PR #3469', 3469],
    ['Found in review of #3469', 3469],
    ['Findings from the formal review of #3469', 3469],
    ['Follow up from the formal review of #3469', 3469],
    ['Followup from the risk review of #3469', 3469],
  ];
  const escapes = [
    ['this escaped the formal review of #3469', 3469],
    ['not caught in review of #3469', 3469],
    ['the review of #3469 missed it', 3469],
    ['Escaped from PR #3469. A code review of #3469 found nothing.', 3469],
    ['review of #34690', 3469],
    ['Found in the formal review of #3458 (pre-existing, not from this PR)', 3457],
    ['Follow-up.\nthe review of #3469 missed it', 3469],
    // A filing word used in another sense is not a filing phrase.
    ['we found that the review of #3469 missed it', 3469],
    ['no findings; the review of #3469 was clean', 3469],
    ['found after the review of #3469', 3469],
    ['found during review of #3469', 3469],
    ['a finding was raised after the review of #3469 closed', 3469],
    ['this was found by users, the review of #3469 missed it', 3469],
    ['Follow-up needed: the review of #3469 passed this', 3469],
    ['Escaped from PR #3469. We found the bug in prod; the review of #3469 did not catch it.', 3469],
    // The phrase and the citation more than 30 characters apart.
    ['Follow-up from the Opus second read and the formal review of #3469', 3469],
    // A negated phrase, and a phrase that belongs to an earlier sentence.
    ['Not found in the formal review of #3469; it escaped.', 3469],
    ['Never found in the review of #3469', 3469],
    ['Found in production. The formal review of #3469 passed it.', 3469],
    ['Found in production; the review of #3469 passed it.', 3469],
    ['The bug was found after merge; the review of #3469 missed it.', 3469],
    ['No finding in the review of #3469 covered this.', 3469],
  ];
  for (const [body, pr] of followUps) assert.equal(isReviewFollowUp(body, pr), true, body);
  for (const [body, pr] of escapes) assert.equal(isReviewFollowUp(body, pr), false, body);
});

test('2026-12-23: the row says how many escapes the owner and the fleet account filed; a review follow-up is not counted', () => {
  const root = fixtureWeek();
  withTenantLogins(root);
  const row = escapedRowOf(root, escapeGhStub([
    { number: 930, createdAt: FILED, body: escapeFormBody(112), author: { login: 'andydarknessb' } },
    { number: 931, createdAt: FILED, body: escapeFormBody(112), author: { login: 'andydarknessb-fleet' } },
    { number: 932, createdAt: FILED, body: 'Follow-up from the formal review of PR #112 (#12), artifact state/reviews/endzone_issue-12/formal-001.json.', comments: [rulingComment('#112')], author: { login: 'andydarknessb' } },
  ]));
  assert.equal(row.figures.ownerFiled, 1);
  assert.equal(row.figures.fleetFiled, 1);
  assert.equal(row.figures.ownerFiled + row.figures.fleetFiled + row.figures.otherFiled, row.figures.escapedFromFleet.length, 'each escape is counted once');
  assert.match(row.result, /\(#930 from PR #112, #931 from PR #112\), 1 filed by the owner, 1 by the fleet, 1 review follow-up/);
});

test('2026-12-23: an escape by no author, or by a third login, is counted once, as filed by neither', () => {
  const root = fixtureWeek();
  withTenantLogins(root);
  const noAuthor = escapedRowOf(root, escapeGhStub([{ number: 933, createdAt: FILED, body: escapeFormBody(112) }]));
  assert.equal(noAuthor.figures.escapedFromFleet.length, 1);
  assert.equal(noAuthor.figures.otherFiled, 1);
  assert.match(noAuthor.result, /\(#933 from PR #112\), 0 filed by the owner, 0 by the fleet, 1 by neither, /);
  const thirdLogin = escapedRowOf(root, escapeGhStub([{ number: 934, createdAt: FILED, body: escapeFormBody(112), author: { login: 'someone-else' } }]));
  assert.equal(thirdLogin.figures.otherFiled, 1);
  assert.match(thirdLogin.result, /\(#934 from PR #112\), 0 filed by the owner, 0 by the fleet, 1 by neither, /);
});

test('2026-12-23: a tenant whose ownerLogin and fleetIdentity are one login cannot tell its filers apart, so its escapes count as filed by neither', () => {
  const root = fixtureWeek();
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', github: 'andydarknessb/Endzone-Empire', branchPrefix: 'fleet/', ownerLogin: 'andydarknessb', fleetIdentity: 'andydarknessb' }));
  const row = escapedRowOf(root, escapeGhStub([{ number: 936, createdAt: FILED, body: escapeFormBody(112), author: { login: 'andydarknessb' } }]));
  assert.equal(row.figures.escapedFromFleet.length, 1);
  assert.equal(row.figures.ownerFiled, 0);
  assert.equal(row.figures.fleetFiled, 0);
  assert.equal(row.figures.otherFiled, 1, 'counted once, in neither');
  assert.match(row.result, /\(#936 from PR #112\), 0 filed by the owner, 0 by the fleet, 1 by neither, /);
});

test('2026-12-23: a week with no escape has no "filed by" clause', () => {
  const root = fixtureWeek();
  withTenantLogins(root);
  const row = escapedRowOf(root, escapeGhStub([{ number: 935, createdAt: FILED, body: escapeFormBody(77), author: { login: 'andydarknessb' } }]));
  assert.deepEqual(row.figures.escapedFromFleet, []);
  assert.equal(row.figures.ownerFiled, 0);
  assert.equal(row.figures.fleetFiled, 0);
  assert.equal(row.figures.otherFiled, 0);
  assert.doesNotMatch(row.result, /filed by/);
});

test('#131: before the template lands the escaped row reads 0 classified with N unclassified', () => {
  const root = fixtureWeek();
  const stub = { gh: (args) => (args[1] === 'list' ? JSON.stringify([{ number: 1, body: 'plain' }, { number: 2, body: '' }]) : '{}') };
  const card = buildScorecard({ root, now: NOW, gh: stub.gh, collect: () => collectorReport() });
  const row = card.rows.find((r) => r.key === 'escapedDefects');
  assert.equal(row.figures.escapedFromFleet.length, 0);
  assert.equal(row.figures.unclassified, 2);
  assert.match(row.result, /0 escaped from a fleet PR.*2 unclassified/);
});

test('#131: a GitHub failure makes the escaped row unknown, never a fake zero', () => {
  const card = build(fixtureWeek(), ghStub({ failIssues: true }));
  const row = card.rows.find((r) => r.key === 'escapedDefects');
  assert.equal(row.status, 'unknown');
  assert.match(row.result, /unavailable: HTTP 502/);
});

test('#131: availability is fleet-dead ticks over total ticks in the week', () => {
  const row = build().rows.find((r) => r.key === 'availability');
  assert.deepEqual(row.figures, { ticks: 4, fleetDeadTicks: 1, rate: 0.25 });
  assert.equal(row.status, 'weak');
});

test('#131: IC cost shows the collector whole-life figures and the budget.js escalations as two separate lines', () => {
  const root = fixtureWeek();
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => collectorReport() });
  const row = card.rows.find((r) => r.key === 'icCost');
  assert.equal(row.figures.collector.byModel.sonnet.jobTokensMedian, 60000);
  assert.deepEqual(row.figures.budget, { warnings: 1, escalations: 1 });
  assert.equal(row.status, 'n/a', 'reported, not judged (#128)');
  const md = fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8');
  assert.match(md, /^- Whole-life \(cycle collector\): haiku median 30000, p90 30000 \(1 unit\); sonnet median 60000, p90 90000 \(3 units\); risk reviewer 2 run\(s\), 8000 job tokens$/m);
  assert.match(md, /^- budget\.js \(enforcement, spending states only\): 1 warning\(s\), 1 escalation\(s\)$/m);
});

// spec #382 ruling 7: the control-plane and project-lead verdicts come back on the IC cost row.
const withBudgets = (controlPlaneFresh, projectLeadFresh) => {
  const report = collectorReport();
  report.unitMetrics.budgets = {
    controlPlaneFreshPerCompletedUnit: { baseline: 468687, actual: controlPlaneFresh, change: Math.round((controlPlaneFresh / 468687 - 1) * 1000) / 1000, pass: controlPlaneFresh <= 468687 },
    projectLeadFreshPerMergedPr: { baseline: 238504, actual: projectLeadFresh, change: Math.round((projectLeadFresh / 238504 - 1) * 1000) / 1000, pass: projectLeadFresh <= 238504 },
    icJobTokensMedian: { reference: 59256, actual: 50000, pass: null, judged: false },
  };
  return report;
};

test('#382: under both baselines the IC cost row passes and each line shows its change', () => {
  const root = fixtureWeek();
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => withBudgets(400000, 200000) });
  const row = card.rows.find((r) => r.key === 'icCost');
  assert.equal(row.status, 'good');
  assert.match(row.result, /^control-plane fresh per completed unit 400000 vs baseline 468687 \(-14\.7%\) PASS; project-lead fresh per merged PR 200000 vs baseline 238504 \(-16\.1%\) PASS; whole-life: /);
  const md = fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8');
  assert.match(md, /^- Control-plane fresh per completed unit 400000 vs baseline 468687 \(-14\.7%\) PASS$/m);
  assert.match(md, /^- Project-lead fresh per merged PR 200000 vs baseline 238504 \(-16\.1%\) PASS$/m);
  assert.doesNotMatch(md, /void/i, 'no void text in the scorecard');
});

test('#382: a week above its control-plane baseline fails the IC cost row and says so', () => {
  const root = fixtureWeek();
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => withBudgets(500000, 200000) });
  const row = card.rows.find((r) => r.key === 'icCost');
  assert.equal(row.status, 'weak');
  assert.match(row.result, /^control-plane fresh per completed unit 500000 vs baseline 468687 \(\+6\.7%\) FAIL; /);
  const md = fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8');
  assert.match(md, /^- Control-plane fresh per completed unit 500000 vs baseline 468687 \(\+6\.7%\) FAIL$/m);
  assert.match(md, /^- Project-lead fresh per merged PR 200000 vs baseline 238504 \(-16\.1%\) PASS$/m);
});

test('#131: the week verification history is printed under the table', () => {
  const root = fixtureWeek();
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => collectorReport() });
  assert.deepEqual(card.verifyHistory, { runs: 2, pass: 1, fail: 1 });
  assert.match(fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8'), /^Ledger verification this week: 2 run\(s\), 1 pass, 1 fail\.$/m);
});

test('#131: the headline is the week and its weakest row', () => {
  const card = build();
  assert.equal(card.headline.area, 'Review gate');
  assert.equal(card.headline.status, 'weak');
  assert.match(headlineOf(card), /^Scorecard 2026-09-21\.\.2026-09-27: weakest row Review gate \(weak\): /);
});

test('#131: parseEscapedFrom reads the form heading and nothing else', () => {
  assert.equal(parseEscapedFrom('### Escaped from PR #\n\n1545\n\n### Other\n\n9'), 1545);
  assert.equal(parseEscapedFrom('### Escaped from PR #\n\n#1545'), 1545);
  assert.equal(parseEscapedFrom('### Escaped from PR #\n\n_No response_\n'), null);
  assert.equal(parseEscapedFrom('PR #1545 broke it'), null);
  assert.equal(parseEscapedFrom(null), null);
});

test('#427: the form field ends at the next heading of any level, so a body Ruling or Premises section is not read', () => {
  assert.equal(parseEscapedFrom('### Escaped from PR #\n\n_No response_\n\n## Premises\n\n- server/services/leagueSettings.service.js:537: the ROLLBACK is swallowed @abc1234\n'), null);
  assert.equal(parseEscapedFrom('### Escaped from PR #\n_No response_\n\n\n\n## Ruling\n\nThe live screen is `height: 128px` too tall.\n'), null);
  assert.equal(parseEscapedFrom('### Escaped from PR #\n\n#1545\n\n## Ruling\n\nSee PR #99.\n'), 1545);
});

test('#429: parseEscapedFrom reads the heading with or without its #, and only the form field', () => {
  assert.equal(parseEscapedFrom('### What happened\n\nboom\n\n### Escaped from PR\n#2264 (found in QA of #2266, nit 1).\n'), 2264);
  assert.equal(parseEscapedFrom('### Escaped from PR\n\n_No response_\n\n## Ruling\n\nline 128\n'), null);
  assert.equal(parseEscapedFrom('### Escaped from PR\n#1238 added the advice read; #1856 added reload(); #2171 rebuilt the write.\n\n### Other\n\n9'), 1238);
  assert.equal(parseEscapedFrom('Ruled: Endorsed with edits. Escaped from: #2.\n\n**What happens.** The scheduler runs only in the worker.\n'), null);
  assert.equal(parseEscapedFrom('### Escaped from PR #\n\n1545\n'), 1545);
  assert.equal(parseEscapedFrom('### Escaped from PRs we reverted\n\n77\n'), null);
});

test('#131: latestScorecard returns the newest file, or null when none exists', () => {
  const root = rootDir();
  assert.equal(latestScorecard(root), null);
  const dir = path.join(root, 'state', 'metrics');
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'scorecard-2026-09-14.json'), JSON.stringify({ week: { label: 'old' } }));
  fs.writeFileSync(path.join(dir, 'scorecard-2026-09-21.json'), JSON.stringify({ week: { label: 'new' } }));
  assert.equal(latestScorecard(root).week.label, 'new');
});

test('#131: rendering is deterministic', () => {
  const card = build();
  assert.equal(renderScorecard(card), renderScorecard(JSON.parse(JSON.stringify(card))));
});

test('#131: cli refuses an unknown flag', () => {
  assert.throws(() => cli(['--week', 'x']), (error) => {
    assert.ok(error instanceof WeeklyScorecardError);
    assert.equal(error.code, 'USAGE');
    for (const flag of WEEKLY_SCORECARD_FLAGS) assert.match(error.message, new RegExp(`--${flag}\\b`));
    return true;
  });
});

test('#131: a dry run writes nothing under state/ and tells the collector so', () => {
  const root = fixtureWeek();
  const seen = [];
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: (options) => { seen.push(options.dryRun); return collectorReport(); }, dryRun: true });
  assert.deepEqual(seen, [true]);
  assert.equal(card.artifacts, undefined);
  assert.equal(fs.existsSync(path.join(root, 'state', 'metrics')), false);
});

// #278 QA: the real collector (no stub) in a dry run writes to a temp dir and removes it again.
test('#278: a dry run with the real collector leaves no fleet-scorecard-collector-* in TEMP', () => {
  const root = rootDir();
  fs.mkdirSync(path.join(root, 'state'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'roster.json'), JSON.stringify({ sessions: [] }));
  const tmp = makeTempDir('fleet-scorecard-tmp-');
  const saved = { TEMP: process.env.TEMP, TMP: process.env.TMP, TMPDIR: process.env.TMPDIR, USERPROFILE: process.env.USERPROFILE, HOME: process.env.HOME };
  // TEMP is where the collector dir lands; the home dir is emptied so no real transcripts are read.
  Object.assign(process.env, { TEMP: tmp, TMP: tmp, TMPDIR: tmp, USERPROFILE: tmp, HOME: tmp });
  try {
    buildScorecard({ root, now: NOW, gh: ghStub().gh, dryRun: true });
  } finally {
    for (const [key, value] of Object.entries(saved)) { if (value === undefined) delete process.env[key]; else process.env[key] = value; }
  }
  assert.deepEqual(fs.readdirSync(tmp).filter((name) => name.startsWith('fleet-scorecard-collector-')), []);
  assert.equal(fs.existsSync(path.join(root, 'state', 'metrics')), false);
});

test('#131 review: the IC cost table cell carries the per-family medians', () => {
  const row = build().rows.find((r) => r.key === 'icCost');
  assert.match(row.result, /whole-life: haiku median 30000 \(1 unit\), sonnet median 60000 \(3 units\)/);
  assert.match(row.result, /budget\.js 1 warning\(s\), 1 escalation\(s\)/);
});

// Spec fleet #93 / #155: the scorecard says who merged into the default branch.
test('#155: the scorecard prints merges by the owner and by the fleet for the week', () => {
  const root = fixtureWeek();
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', github: 'andydarknessb/Endzone-Empire', branchPrefix: 'fleet/', ownerLogin: 'cory-owner', fleetIdentity: 'fleet-bot' }));
  const merger = { 'endzone:issue-11': 'fleet-bot', 'endzone:issue-12': 'fleet-bot', 'endzone:issue-13': 'Cory-Owner' };
  const dir = path.join(root, 'state', 'events');
  for (const file of fs.readdirSync(dir).filter((name) => name.endsWith('.jsonl'))) {
    const lines = fs.readFileSync(path.join(dir, file), 'utf8').split('\n').filter(Boolean).map((line) => JSON.parse(line));
    for (const event of lines) if (event.type === 'state-merged' && merger[event.recordId]) event.changes.mergedBy = merger[event.recordId];
    fs.writeFileSync(path.join(dir, file), `${lines.map((line) => JSON.stringify(line)).join('\n')}\n`);
  }
  const card = writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => collectorReport() });
  assert.deepEqual(card.mergesBy, { owner: 1, fleet: 2, shared: 0, other: 0, unrecorded: 1, merged: 4, otherLogins: [] });
  const md = fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8');
  assert.match(md, /^Merges into the default branch this week: 1 by the owner, 2 by the fleet, 1 with no merger recorded\.$/m);
});

test('#155: a tenant whose owner and fleet share a login counts its merges as shared', () => {
  const root = fixtureWeek();
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', ownerLogin: 'andydarknessb', fleetIdentity: 'andydarknessb' }));
  const dir = path.join(root, 'state', 'events');
  for (const file of fs.readdirSync(dir).filter((name) => name.endsWith('.jsonl'))) {
    const lines = fs.readFileSync(path.join(dir, file), 'utf8').split('\n').filter(Boolean).map((line) => JSON.parse(line));
    for (const event of lines) if (event.type === 'state-merged') event.changes.mergedBy = 'andydarknessb';
    fs.writeFileSync(path.join(dir, file), `${lines.map((line) => JSON.stringify(line)).join('\n')}\n`);
  }
  assert.equal(build(root).mergesBy.shared, 4);
});

// --- #201 (spec #191): the meter changed on 2026-09-30 ---------------------------------
test('#201: the scorecard says token figures before the meter change date read about 2x', () => {
  const card = build();
  assert.equal(card.meterChange.date, '2026-09-30');
  const md = renderScorecard(card);
  assert.match(md, /Token figures before 2026-09-30 read about 2x/);
  assert.equal(md.split('\n').filter((l) => /read about 2x/.test(l)).length, 1, 'one line');
  assert.match(md, /## IC cost and budgets\n\n[^\n]*read about 2x/, 'the note sits with the token figures');
});

test('#201: the scorecard reads the meter change date from config/cycle.json', () => {
  const root = fixtureWeek();
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ meterChange: { date: '2026-10-05' } }));
  assert.match(renderScorecard(build(root)), /Token figures before 2026-10-05 read about 2x/);
});

// #214 (spec #195): the "Waiting on Cory" and "IC idle share" rows. Both are reported, not
// judged: no threshold has been ruled for either, so their status stays n/a.
const page = (at, name, body, extra = {}) => JSON.stringify({ at, kind: 'human-wait', title: 'Fleet watchdog', body, priority: 'normal', toast: true, pushover: 'unconfigured', pushoverError: null, attempts: 0, detail: { key: `human-wait:${name}` }, ...extra });
const otherPage = (at) => JSON.stringify({ at, kind: 'dated', title: 'Fleet watchdog', body: 'x', priority: 'normal', pushover: 'unconfigured', attempts: 0, detail: { key: 'dated:x' } });
const shadowTick = (at, conditions) => JSON.stringify({ at, mode: 'live', conditions });
const ticks = (from, count, stepMinutes = 15) => Array.from({ length: count }, (_, i) => new Date(Date.parse(from) + i * stepMinutes * 60000).toISOString());

function waitFixture() {
  const root = fixtureWeek();
  fs.mkdirSync(path.join(root, 'state', 'pages'), { recursive: true });
  const rows = [otherPage('2026-09-20T00:00:00Z')];
  // pl-endzone: one ask for 3 ticks (45 min), then a gap of over 35 minutes and a new ask for 2 ticks (30 min).
  for (const at of ticks('2026-09-22T10:00:00Z', 3)) rows.push(page(at, 'pl-endzone', 'merge PR #1690 and #1691'));
  for (const at of ticks('2026-09-22T14:00:00Z', 2)) rows.push(page(at, 'pl-endzone', 'squash-merge #1695'));
  // The dispatcher relays asks upward: its rows are never counted, whether or not a lead asks the same.
  for (const at of ticks('2026-09-22T10:15:00Z', 2)) rows.push(page(at, 'dispatcher', 'run `gh pr merge 1690` and 1691, then release'));
  rows.push(page('2026-09-23T08:00:00Z', 'dispatcher', 'release integration to main'));
  rows.push(page('2026-09-22T14:15:00Z', 'dispatcher', 'release integration to main'));
  // A Principal's ask inside the lead's 14:00-14:30 wait: the session-hours add, the hours someone waits do not.
  rows.push(page('2026-09-22T14:15:00Z', 'pe-endzone', 'approve #1695'));
  // An IC's wait is never counted.
  for (const at of ticks('2026-09-22T10:00:00Z', 4)) rows.push(page(at, 'ic-3', 'project lead to review'));
  // A wait that opened before the week: only the part inside the week counts, and it is not an episode of this week.
  for (const at of ticks('2026-09-20T23:45:00Z', 3)) rows.push(page(at, 'pl-nidus', 'merge PR #16'));
  // After the week: never counted.
  rows.push(page('2026-09-28T00:00:00Z', 'pl-endzone', 'later'));
  // pe-nidus: one delivered page (a delivered page is never written again); the standing wait shows in the watchdog ticks.
  rows.push(page('2026-09-24T12:00:00Z', 'pe-nidus', 'Approved on #17', { pushover: true, attempts: 1 }));
  fs.writeFileSync(path.join(root, 'state', 'pages', 'pages.jsonl'), `${rows.join('\n')}\n`);
  const shadowFile = path.join(root, 'state', 'sentinel', 'shadow', '20260924.jsonl');
  fs.writeFileSync(shadowFile, `${ticks('2026-09-24T12:00:00Z', 4).map((at) => shadowTick(at, ['human-wait:pe-nidus'])).join('\n')}\n${shadowTick('2026-09-24T13:00:00Z', [])}\n`);
  return root;
}

test('#214: Waiting on Cory counts project lead and Principal session-hours and episodes, without the dispatcher or ICs', () => {
  const row = build(waitFixture()).rows.find((r) => r.key === 'waitingOnCory');
  assert.equal(row.area, 'Waiting on Cory');
  // pl-endzone 45 + 30 min, pe-endzone 15 min, pe-nidus 60 min (four watchdog ticks), pl-nidus 30 min inside the week.
  assert.equal(row.figures.sessionHours, 3);
  assert.equal(row.figures.episodes, 4, 'the pl-nidus wait opened before the week and is not an episode of it');
  assert.deepEqual(row.figures.bySession, {
    'pe-endzone': { role: 'principal', hours: 0.3, episodes: 1 },
    'pe-nidus': { role: 'principal', hours: 1, episodes: 1 },
    'pl-endzone': { role: 'project-lead', hours: 1.3, episodes: 2 },
    'pl-nidus': { role: 'project-lead', hours: 0.5, episodes: 0 },
  });
  assert.deepEqual(row.figures.dispatcherWaits, { episodes: 3, hours: 1 }, 'the dispatcher: 30 + 15 + 15 min, reported and left out');
  assert.equal(row.status, 'n/a');
  assert.match(row.result, /3 session-hours in 4 episodes/);
  assert.match(row.result, /excluding the dispatcher's 3 episodes \(1 h\)/);
});

test('#214: Waiting on Cory reports the hours at least one project lead or Principal was waiting, counted once', () => {
  const row = build(waitFixture()).rows.find((r) => r.key === 'waitingOnCory');
  // 3 session-hours, 2.75 hours with someone waiting: pe-endzone's 14:15 ask sits inside pl-endzone's wait.
  assert.equal(row.figures.anyWaitingHours, 2.8);
  assert.equal(row.figures.weekHours, 168);
  assert.equal(row.figures.anyWaitingShare, 0.016);
});

test('#214: Waiting on Cory is unknown when the page log is missing or does not reach the week', () => {
  const root = waitFixture();
  fs.writeFileSync(path.join(root, 'state', 'pages', 'pages.jsonl'), `${page('2026-09-30T00:00:00Z', 'pl-endzone', 'later')}\n`);
  const row = build(root).rows.find((r) => r.key === 'waitingOnCory');
  assert.equal(row.status, 'unknown');
  assert.match(row.result, /page log starts 2026-09-30/);
  fs.rmSync(path.join(root, 'state', 'pages'), { recursive: true });
  assert.equal(build(root).rows.find((r) => r.key === 'waitingOnCory').status, 'unknown');
});

test('#214: a week the page log only partly covers says so', () => {
  const root = waitFixture();
  const file = path.join(root, 'state', 'pages', 'pages.jsonl');
  fs.writeFileSync(file, fs.readFileSync(file, 'utf8').split('\n').filter((line) => !line.includes('"dated:x"') && !line.includes('pl-nidus')).join('\n'));
  const row = build(root).rows.find((r) => r.key === 'waitingOnCory');
  assert.match(row.result, /page log starts 2026-09-22T10:00/);
});

function icFixture() {
  const root = fixtureWeek();
  fs.writeFileSync(path.join(root, 'tenants', 'nidus.json'), JSON.stringify({ name: 'nidus', maxIcs: 2 }));
  const ic = (name, tenant, launchedAt, retiredAt) => ({ name, role: 'ic', tenant, status: retiredAt ? 'retired' : 'active', launchedAt, ...(retiredAt ? { retiredAt } : {}) });
  const rosterRows = [
    ic('ic-1', 'endzone', '2026-09-20T22:00:00Z', '2026-09-21T02:00:00Z'), // launched the week before: 2 h are in the week
    ic('ic-3', 'endzone', '2026-09-21T01:30:00Z', '2026-09-21T04:00:00Z'), // also archived: counted once
    ic('ic-4', 'endzone', '2026-09-27T20:00:00Z', null), // still running at the week's end: 4 h
    ic('ic-9', 'endzone', '2026-09-28T01:00:00Z', null), // launched after the week
    { name: 'pl-endzone', role: 'project-lead', tenant: 'endzone', status: 'active', launchedAt: '2026-09-20T00:00:00Z' },
  ];
  fs.writeFileSync(path.join(root, 'state', 'roster.json'), JSON.stringify({ sessions: rosterRows }));
  fs.mkdirSync(path.join(root, 'state', 'archive'), { recursive: true });
  const archived = [
    ic('ic-2', 'endzone', '2026-09-21T01:00:00Z', '2026-09-21T03:00:00Z'),
    ic('ic-3', 'endzone', '2026-09-21T01:30:00Z', '2026-09-21T04:00:00Z'),
    ic('ic-5', 'nidus', '2026-09-22T00:00:00Z', '2026-09-22T12:00:00Z'),
    ic('ic-0', 'endzone', '2026-09-01T00:00:00Z', '2026-09-01T05:00:00Z'), // long before the week
    { name: 'dispatcher', role: 'dispatcher', tenant: null, status: 'retired', launchedAt: '2026-09-21T00:00:00Z', retiredAt: '2026-09-27T00:00:00Z' },
  ];
  fs.writeFileSync(path.join(root, 'state', 'archive', 'roster-retired-full.jsonl'), `${archived.map((row) => JSON.stringify(row)).join('\n')}\n`);
  return root;
}

test('#214: IC idle share is the share of the week with no IC running, fleet-wide and per tenant, clipped to the week', () => {
  const row = build(icFixture()).rows.find((r) => r.key === 'icIdleShare');
  assert.equal(row.area, 'IC idle share');
  // ICs run 09-21 00:00-04:00 (ic-1 clipped at the week start), 09-22 00:00-12:00 (nidus) and 09-27 20:00-24:00 (ic-4, open at the week's end): 20 of 168 h.
  assert.equal(row.figures.weekHours, 168);
  assert.equal(row.figures.noIcHours, 148);
  assert.equal(row.figures.noIcShare, 0.881);
  assert.deepEqual(row.figures.byTenant, { endzone: { noIcHours: 160, noIcShare: 0.952 }, nidus: { noIcHours: 156, noIcShare: 0.929 } });
  assert.equal(row.status, 'n/a');
});

test('#214: IC idle share also reports the share of the week at the IC cap', () => {
  const row = build(icFixture()).rows.find((r) => r.key === 'icIdleShare');
  // ic-1, ic-2 and ic-3 overlap 01:30-02:00 on 09-21: three at once for half an hour.
  assert.equal(row.figures.icCap, 3);
  assert.equal(row.figures.icCapSource, 'config', 'no static roster.json: the scorecard.icCap default');
  assert.equal(row.figures.atCapHours, 0.5);
  assert.equal(row.figures.atCapShare, 0.003);
  assert.match(row.result, /no IC running 88\.1% of the week/);
  assert.match(row.result, /at the cap of 3 \(config scorecard\.icCap\) for 0\.3%/);
  assert.match(row.result, /endzone 95\.2%, nidus 92\.9%/);
});

test('#214: the IC cap is the static roster cap less the static sessions the cap counts', () => {
  const root = icFixture();
  // The door's rule: cap.exemptNamePrefixes (pe-) neither count toward the cap nor are refused by it.
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ cap: { exemptNamePrefixes: ['pe-'] } }));
  fs.writeFileSync(path.join(root, 'roster.json'), JSON.stringify({ cap: 4, sessions: [{ name: 'dispatcher', role: 'dispatcher' }, { name: 'pl-endzone', role: 'project-lead' }, { name: 'pe-endzone', role: 'principal' }] }));
  const row = build(root).rows.find((r) => r.key === 'icIdleShare');
  // Cap 4 less the dispatcher and the project lead: two ICs. ic-1/ic-2 then ic-2/ic-3 overlap from 01:00 to 03:00.
  assert.equal(row.figures.icCap, 2);
  assert.equal(row.figures.icCapSource, 'roster');
  assert.equal(row.figures.atCapHours, 2);
  assert.equal(row.figures.atCapShare, 0.012);
  assert.match(row.result, /at the cap of 2 \(roster cap 4 less 2 static sessions\) for 1\.2%/);
});

test('#214: with the static roster unreadable the IC cap falls back to scorecard.icCap', () => {
  const root = icFixture();
  fs.writeFileSync(path.join(root, 'roster.json'), '{ not json');
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ scorecard: { icCap: 2 } }));
  const row = build(root).rows.find((r) => r.key === 'icIdleShare');
  assert.equal(row.figures.icCap, 2);
  assert.equal(row.figures.icCapSource, 'config');
});

test('#214: IC idle share is unknown with no roster at all, and reads 100% for a week the roster covers with no IC', () => {
  const root = fixtureWeek();
  assert.equal(build(root).rows.find((r) => r.key === 'icIdleShare').status, 'unknown');
  fs.writeFileSync(path.join(root, 'state', 'roster.json'), JSON.stringify({ sessions: [{ name: 'dispatcher', role: 'dispatcher', status: 'active', launchedAt: '2026-09-01T00:00:00Z' }] }));
  const row = build(root).rows.find((r) => r.key === 'icIdleShare');
  assert.equal(row.figures.noIcShare, 1);
  assert.equal(row.figures.atCapShare, 0);
});

test('#214: an archive with no readable roster.json is unknown, never an archive-only reading', () => {
  const root = icFixture();
  fs.writeFileSync(path.join(root, 'state', 'roster.json'), '{ not json');
  const row = build(root).rows.find((r) => r.key === 'icIdleShare');
  assert.equal(row.status, 'unknown');
  assert.match(row.result, /state\/roster\.json/);
  fs.rmSync(path.join(root, 'state', 'roster.json'));
  assert.equal(build(root).rows.find((r) => r.key === 'icIdleShare').status, 'unknown');
});

test('#214: a retired IC row with no retiredAt has no end to count and is skipped', () => {
  const root = icFixture();
  const archive = path.join(root, 'state', 'archive', 'roster-retired-full.jsonl');
  fs.appendFileSync(archive, `${JSON.stringify({ name: 'ic-7', role: 'ic', tenant: 'endzone', status: 'retired', launchedAt: '2026-09-23T00:00:00Z' })}\n`);
  const row = build(root).rows.find((r) => r.key === 'icIdleShare');
  assert.equal(row.figures.noIcHours, 148);
  assert.equal(row.figures.runs, 5);
});

test('#214: a reworded ask inside a continuous run is one episode', () => {
  // A delivered page writes no new row while its key stands, so the ask text cannot split an episode.
  const root = fixtureWeek();
  fs.mkdirSync(path.join(root, 'state', 'pages'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'pages', 'pages.jsonl'), `${[otherPage('2026-09-20T00:00:00Z'), page('2026-09-22T12:00:05Z', 'pe-endzone', 'rule on #1'), page('2026-09-22T12:30:05Z', 'pe-endzone', 'rule on #2')].join('\n')}\n`);
  fs.writeFileSync(path.join(root, 'state', 'sentinel', 'shadow', '20260922.jsonl'), `${ticks('2026-09-22T12:00:00Z', 4).map((at) => shadowTick(at, ['human-wait:pe-endzone'])).join('\n')}\n`);
  const row = build(root).rows.find((r) => r.key === 'waitingOnCory');
  assert.deepEqual(row.figures.bySession, { 'pe-endzone': { role: 'principal', hours: 1, episodes: 1 } });
});

test('#214: a gap over the limit splits a wait into two episodes', () => {
  const root = fixtureWeek();
  fs.mkdirSync(path.join(root, 'state', 'pages'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'pages', 'pages.jsonl'), `${[otherPage('2026-09-20T00:00:00Z'), ...ticks('2026-09-22T12:00:00Z', 2).map((at) => page(at, 'pe-endzone', 'same')), page('2026-09-22T13:00:00Z', 'pe-endzone', 'same')].join('\n')}\n`);
  const row = build(root).rows.find((r) => r.key === 'waitingOnCory');
  assert.deepEqual(row.figures.bySession, { 'pe-endzone': { role: 'principal', hours: 0.8, episodes: 2 } });
});

test('#214: Waiting on Cory is unknown when no Watchdog tick falls in the week', () => {
  // The shadow log is written on every tick in live mode too; only the directory name is historical.
  const root = waitFixture();
  for (const name of fs.readdirSync(path.join(root, 'state', 'sentinel', 'shadow'))) fs.rmSync(path.join(root, 'state', 'sentinel', 'shadow', name));
  const row = build(root).rows.find((r) => r.key === 'waitingOnCory');
  assert.equal(row.status, 'unknown');
  assert.match(row.result, /no Watchdog tick recorded in the week/);
});

test('#214: only the shadow files named for the days around the week are read', () => {
  const root = waitFixture();
  const before = build(root).rows.find((r) => r.key === 'waitingOnCory').figures.sessionHours;
  fs.writeFileSync(path.join(root, 'state', 'sentinel', 'shadow', '20260701.jsonl'), `${ticks('2026-09-23T06:00:00Z', 4).map((at) => shadowTick(at, ['human-wait:pl-endzone'])).join('\n')}\n`);
  assert.equal(build(root).rows.find((r) => r.key === 'waitingOnCory').figures.sessionHours, before, 'a file named for July is not read');
});

// #215 (spec #195): review pickup latency per unit, from the record entering review to the
// first formal review recorded, as median and p90 for the week the review landed in.
test('#215: review pickup latency is the median and p90 from entering review to the first formal review, per unit', () => {
  const row = build().rows.find((r) => r.key === 'reviewPickup');
  assert.equal(row.area, 'Review pickup latency');
  // #11: review 00:40, formal 01:00 (20 min). #12: its first stay ended in a send-back with no formal review,
  // its second stay opened at 02:30 and the formal review came at 03:00 (30 min). #13 and #14 merged with none.
  assert.deepEqual(row.figures, { units: 2, medianMinutes: 25, p90Minutes: 30, maxMinutes: 30, maxIssue: 12, noFormal: 2, samples: [{ issue: 11, minutes: 20 }, { issue: 12, minutes: 30 }] });
  assert.equal(row.status, 'n/a');
  assert.match(row.result, /^n=2 units with a formal review in the week: median 25 min, p90 30 min, max 30 min \(#12\); 2 units entered review and got none$/);
});

test('#215: a unit counts in the week its formal review landed', () => {
  const root = fixtureWeek();
  // #15: in review 00:30, formal review 00:50 (20 min), in the week.
  unit(root, 15, '2026-09-26T00:00:00.000Z', [['implementing', '2026-09-26T00:10:00.000Z'], ['pr-open', '2026-09-26T00:20:00.000Z'], ['review', '2026-09-26T00:30:00.000Z'], ['merged', '2026-09-26T02:00:00.000Z']], { formal: '2026-09-26T00:50:00.000Z' });
  // #16: entered review the week before, its formal review landed in this week (20 min).
  unit(root, 16, '2026-09-20T22:00:00.000Z', [['implementing', '2026-09-20T22:10:00.000Z'], ['pr-open', '2026-09-20T23:40:00.000Z'], ['review', '2026-09-20T23:50:00.000Z'], ['merged', '2026-09-21T00:30:00.000Z']], { formal: '2026-09-21T00:10:00.000Z' });
  const row = build(root).rows.find((r) => r.key === 'reviewPickup');
  assert.deepEqual(row.figures.samples, [{ issue: 11, minutes: 20 }, { issue: 12, minutes: 30 }, { issue: 15, minutes: 20 }, { issue: 16, minutes: 20 }]);
  assert.equal(row.figures.units, 4);
  assert.equal(row.figures.noFormal, 2, '#16 entered review before the week and is not one of the units that got none');
});

test('#215: the first of two formal reviews in a stay is the pickup', () => {
  const root = fixtureWeek();
  const { id, revision } = unit(root, 17, '2026-09-26T00:00:00.000Z', [['implementing', '2026-09-26T00:10:00.000Z'], ['pr-open', '2026-09-26T00:20:00.000Z'], ['review', '2026-09-26T00:30:00.000Z']], { formal: '2026-09-26T00:50:00.000Z' });
  workState.recordReview({ root, id, expectedRevision: revision, actor: 'pl-endzone', idempotencyKey: 'formal-17-again', now: '2026-09-26T01:30:00.000Z', review: { kind: 'formal', headSha: H(7), artifact: 'state/reviews/endzone_issue-17/formal-002.json' } });
  assert.equal(workState.readEvents(root).filter((event) => event.recordId === id && event.type === 'review-recorded').length, 2);
  const row = build(root).rows.find((r) => r.key === 'reviewPickup');
  assert.deepEqual(row.figures.samples.filter((sample) => sample.issue === 17), [{ issue: 17, minutes: 20 }]);
});

test('#215: a week with no formal review reads n/a, not a zero', () => {
  const root = rootDir();
  const row = build(root).rows.find((r) => r.key === 'reviewPickup');
  assert.equal(row.status, 'n/a');
  assert.equal(row.figures.units, 0);
  assert.equal(row.figures.medianMinutes, null);
  assert.match(row.result, /^no formal review recorded in the week/);
});

test('#215: the markdown carries the Review pickup latency row', () => {
  const root = fixtureWeek();
  writeScorecard({ root, now: NOW, gh: ghStub().gh, collect: () => collectorReport() });
  assert.match(fs.readFileSync(path.join(root, 'state', 'metrics', 'scorecard-2026-09-21.md'), 'utf8'), /^\| Review pickup latency \| n=2 units with a formal review in the week: median 25 min/m);
});

// #213 (spec #193): a bug's Triage proposal carries `Escaped from: #<PR> | none | unknown`.
// The collector reads it for bugs whose issue form field is empty (every Nidus bug has no form).
const proposalComment = (escaped, createdAt = '2026-09-25T00:00:00Z') => ({ createdAt, body: `## Triage proposal (advisory)\nClassification: bug\nRoot cause: x\n${escaped === null ? '' : `Escaped from: ${escaped}\n`}Ruling: none needed` });
const chatter = (body, createdAt = '2026-09-25T01:00:00Z') => ({ createdAt, body });

function proposalGhStub() {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    if (args[0] === 'issue' && args[1] === 'list') {
      return JSON.stringify([
        { number: 910, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [proposalComment('#112')] },
        { number: 911, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [proposalComment('none')] },
        { number: 912, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [proposalComment('unknown')] },
        { number: 913, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [chatter('looking at this')] },
        { number: 914, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [proposalComment('#77', '2026-09-24T01:00:00Z'), proposalComment('none', '2026-09-25T01:00:00Z')] },
        { number: 915, createdAt: '2026-09-24T00:00:00Z', body: '### Escaped from PR #\n\n77\n', comments: [proposalComment('none')] },
        { number: 916, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [proposalComment('maybe #12')] },
        { number: 917, createdAt: '2026-09-24T00:00:00Z', body: 'no form', comments: [chatter('Escaped from: #112')] },
        { number: 918, createdAt: '2026-09-24T00:00:00Z', body: 'no form' },
      ]);
    }
    if (args[0] === 'pr' && args[1] === 'view') {
      const heads = { 112: 'fleet/12-thing', 77: 'feature/by-hand' };
      return JSON.stringify({ number: Number(args[2]), headRefName: heads[Number(args[2])] });
    }
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };
  return { gh, calls };
}

test('#213: the escaped row counts the proposal\'s Escaped from line for bugs with no form value, and says how many stay unclassified', () => {
  const stub = proposalGhStub();
  const card = build(fixtureWeek(), stub);
  const row = card.rows.find((r) => r.key === 'escapedDefects');
  assert.deepEqual(row.figures.escapedFromFleet, [{ issue: 910, pr: 112 }]);
  assert.deepEqual(row.figures.namedNonFleet, [{ issue: 915, pr: 77 }], 'the form field wins over the proposal');
  assert.deepEqual(row.figures.none, [911, 914], 'the newest proposal wins, and none is a classification');
  assert.equal(row.figures.unknown, 1);
  assert.equal(row.figures.fromProposal, 3, 'bugs 910, 911 and 914 were classified from their proposals');
  // 912 unknown, 913 no proposal, 916 malformed value, 917 not a proposal comment, 918 no comments at all.
  assert.equal(row.figures.unclassified, 5);
  assert.equal(row.figures.bugs, 9);
  assert.match(row.result, /1 escaped from a fleet PR \(#910 from PR #112\)/);
  assert.match(row.result, /2 traced to no PR/);
  assert.match(row.result, /5 unclassified \(1 marked unknown\)/);
  assert.equal(row.status, 'watch', 'an escape from a fleet PR is still counted; under 10 merged units it is watch, never weak (2026-10-27)');
  const list = stub.calls.find((args) => args[0] === 'issue' && args[1] === 'list');
  assert.match(list[list.indexOf('--json') + 1], /comments/, 'the collector asks GitHub for the comments');
});

test('#213: parseProposalEscapedFrom reads only the newest Triage proposal and only an exact value', () => {
  const { parseProposalEscapedFrom } = require('../bin/weekly-scorecard');
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('#1545')]), { kind: 'pr', pr: 1545 });
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('none')]), { kind: 'none' });
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('  UNKNOWN  ')]), { kind: 'unknown' });
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('#5', '2026-09-01T00:00:00Z'), proposalComment('none', '2026-09-02T00:00:00Z')]), { kind: 'none' });
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('none', '2026-09-01T00:00:00Z'), proposalComment(null, '2026-09-02T00:00:00Z')]), null, 'a newer proposal without the line is not silently the older one');
  assert.equal(parseProposalEscapedFrom([proposalComment('#5 (probably)')]), null);
  assert.equal(parseProposalEscapedFrom([proposalComment('5')]), null);
  assert.equal(parseProposalEscapedFrom([chatter('Escaped from: #5')]), null);
  assert.equal(parseProposalEscapedFrom([]), null);
  assert.equal(parseProposalEscapedFrom(undefined), null);
});

test('#213: the newest comment headed Ruling or Triage proposal decides: a later Ruling overrides the proposal, and a later proposal overrides the Ruling', () => {
  const { parseProposalEscapedFrom } = require('../bin/weekly-scorecard');
  const ruling = (escaped, createdAt) => ({ createdAt, body: `## Ruling\nApproved without edits: https://x/1. Finalized by script (fleet #207).\n\nClassification: bug\nEscaped from: ${escaped}\nRuling: none needed\n\nLabels: ready-for-agent, bug; triage-proposed removed.` });
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('unknown', '2026-09-24T00:00:00Z'), ruling('#12', '2026-09-25T00:00:00Z')]), { kind: 'pr', pr: 12 });
  assert.deepEqual(parseProposalEscapedFrom([ruling('#12', '2026-09-25T00:00:00Z'), proposalComment('none', '2026-09-26T00:00:00Z')]), { kind: 'none' });
  assert.deepEqual(parseProposalEscapedFrom([proposalComment('#5', '2026-09-24T00:00:00Z'), { createdAt: '2026-09-25T00:00:00Z', body: '## Ruling\nrestated without the line' }]), null);
});

// Spec fleet #193 (#211): the scorecard gains a row for how Bounded authority was used:
// bounded readies, vetoes and suspensions in the week, and any suspension still standing.
function triageRows(root, tenant, rows) {
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'triage', `${tenant}.jsonl`), rows.map((row) => `${JSON.stringify({ schemaVersion: 1, tenant, actor: 'principal', ...row })}\n`).join(''));
}

test('#211: the Bounded authority row counts the week\'s bounded readies, vetoes and suspensions, and names a standing suspension', () => {
  const root = fixtureWeek();
  triageRows(root, 'endzone', [
    { kind: 'bounded-ready', issue: 21, at: '2026-09-15T10:00:00.000Z', bodyHash: 'a' },      // the week before
    { kind: 'bounded-ready', issue: 22, at: '2026-09-22T10:00:00.000Z', bodyHash: 'b' },
    { kind: 'bounded-ready', issue: 23, at: '2026-09-23T10:00:00.000Z', bodyHash: 'c' },
    { kind: 'bounded-ready', issue: 24, at: '2026-09-27T23:59:00.000Z', bodyHash: 'd' },
    { kind: 'veto', issue: 23, at: '2026-09-23T12:00:00.000Z', by: 'owner' },
    { kind: 'suspended', issue: 22, at: '2026-09-25T10:00:00.000Z', cause: 'escalation', standing: false, evidenceIds: ['endzone:issue-22#4'] },
    { kind: 'suspended', issue: 24, at: '2026-09-26T10:00:00.000Z', cause: 'escape', standing: true, evidenceIds: ['escape:30:1024'] },   // evidence while one already stood
    { kind: 'proposed', issue: 25, at: '2026-09-24T10:00:00.000Z', bodyHash: 'e', commentUrl: 'https://x/25', model: 'fable' },
  ]);
  fs.mkdirSync(path.join(root, 'state', 'flags'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'flags', 'bounded-authority-suspended-endzone'), JSON.stringify({ tenant: 'endzone', at: '2026-09-25T10:00:00.000Z', cause: 'escalation', issue: 22, detail: 'endzone:issue-22 escalated with reason criteria-defect' }));
  const card = build(root);
  const row = card.rows.find((r) => r.key === 'boundedAuthority');
  assert.equal(row.area, 'Bounded authority');
  assert.deepEqual(row.figures, { readied: 3, vetoed: 1, suspended: 1, standing: ['endzone'], byTenant: { endzone: { readied: 3, vetoed: 1, suspended: 1 } } });
  assert.match(row.result, /3 readied under Bounded authority, 1 vetoed, 1 suspension/);
  assert.match(row.result, /suspension standing: endzone/);
  assert.equal(row.status, 'weak');
  assert.match(renderScorecard(card), /^\| Bounded authority \|/m);
});

test('#211: the Bounded authority row is good when used without a veto or a suspension, watch after a veto, and n/a when unused', () => {
  const at = (day) => `2026-09-${day}T10:00:00.000Z`;
  const rowFor = (rows) => { const root = fixtureWeek(); if (rows) triageRows(root, 'endzone', rows); return build(root).rows.find((r) => r.key === 'boundedAuthority'); };
  const unused = rowFor(null);
  assert.equal(unused.status, 'n/a');
  assert.match(unused.result, /0 readied under Bounded authority, 0 vetoed, 0 suspensions/);
  assert.equal(rowFor([{ kind: 'bounded-ready', issue: 22, at: at(22), bodyHash: 'b' }]).status, 'good');
  const vetoed = rowFor([{ kind: 'bounded-ready', issue: 22, at: at(22), bodyHash: 'b' }, { kind: 'veto', issue: 22, at: at(22), by: 'owner' }]);
  assert.equal(vetoed.status, 'watch');
  assert.equal(vetoed.figures.suspended, 0);
});

test('#211: a corrupt triage ledger makes the Bounded authority row unknown and leaves the other rows standing', () => {
  const root = fixtureWeek();
  fs.mkdirSync(path.join(root, 'state', 'triage'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'triage', 'endzone.jsonl'), 'not json\n{"kind":"x"}\n');
  const card = build(root);
  assert.equal(card.rows.find((r) => r.key === 'boundedAuthority').status, 'unknown');
  assert.equal(card.rows.find((r) => r.key === 'throughput').status, 'good');
});

// 2026-12-23 (fleet #469, one-pass triage #471): the Arbiter return-or-edit row is removed, so one PR owns the scorecard.
test('2026-12-23: the Arbiter return-or-edit row is gone from the scorecard and its markdown', () => {
  const card = build();
  assert.equal(card.rows.some((r) => r.key === 'arbiterReturnRate'), false);
  assert.doesNotMatch(renderScorecard(card), /return-or-edit/);
});

// #139 (ruled 2026-10-27): thresholds re-set from four weeks of scorecards.
const at = (hour) => new Date(Date.parse('2026-09-22T00:00:00.000Z') + hour * 3600000).toISOString();
// `n` quick units (issues 201..), the first `sentBack` of them sent back once, plus `extra` [issue, steps] units.
function thresholdWeek(n, { sentBack = 0, extra = [] } = {}) {
  const root = rootDir();
  for (let i = 0; i < n; i += 1) {
    const steps = [['implementing', at(i + 0.1)], ['pr-open', at(i + 0.2)], ['review', at(i + 0.3)]];
    if (i < sentBack) steps.push(['revision', at(i + 0.4)], ['pr-open', at(i + 0.5)], ['review', at(i + 0.6)]);
    steps.push(['merged', at(i + 1)]);
    unit(root, 201 + i, at(i), steps);
  }
  extra.forEach(([issue, steps]) => unit(root, issue, at(0), steps));
  return root;
}
const noBugs = { gh: () => '[]' };
const rowOf = (card, key) => card.rows.find((r) => r.key === key);
// merges at hour `total`, with `held` hours escalated (waiting on a decision) in between.
const longUnit = (issue, total, held) => [issue, [['implementing', at(0.1)], ['escalated', at(1), { evidence: 'budget: 400000 job tokens >= 350000' }], ['implementing', at(1 + held), { evidence: 'ruling: resume' }], ['pr-open', at(total - 0.2)], ['review', at(total - 0.1)], ['merged', at(total)]]];

test('#139: the tail line is on fleet-owned hours: one unit over is watch, three are weak, waiting on a decision does not count', () => {
  const tail = (extra) => rowOf(build(thresholdWeek(0, { extra }), noBugs), 'issueToMergeTail');
  assert.equal(tail([]).status, 'good');
  const waiting = tail([longUnit(301, 20, 10)]);
  assert.equal(waiting.status, 'good', '20 h total but 10 h fleet-owned');
  assert.deepEqual(waiting.figures.units, []);
  const one = tail([longUnit(301, 20, 10), longUnit(302, 14, 0)]);
  assert.equal(one.status, 'watch');
  assert.deepEqual(one.figures.units.map((u) => [u.issue, u.hours, u.decisionHours, u.fleetHours]), [[302, 14, 0, 14]]);
  assert.match(one.result, /fleet-owned/);
  assert.equal(tail([longUnit(301, 14, 0), longUnit(302, 15, 0)]).status, 'watch');
  assert.equal(tail([longUnit(301, 14, 0), longUnit(302, 15, 0), longUnit(303, 16, 0)]).status, 'weak');
});

test('#139: sent back reads n/a below 10 merged units, and watch above 40% and weak at 50% from 10 up', () => {
  const sb = (n, sentBack) => rowOf(build(thresholdWeek(n, { sentBack }), noBugs), 'sentBack');
  const few = sb(9, 9);
  assert.equal(few.status, 'n/a');
  assert.deepEqual([few.figures.units, few.figures.of, few.figures.rate], [9, 9, 1]);
  assert.match(few.result, /9 of 9 units/);
  assert.equal(sb(10, 4).status, 'good', '40% is not over the watch line');
  assert.equal(sb(10, 5).status, 'weak', '50% is weak');
  assert.equal(sb(11, 5).status, 'watch', '5 of 11 is 45%');
  assert.equal(sb(10, 0).status, 'good');
});

test('#139: escaped defects judge the rate only from 10 merged units; below that an escape is watch and none is good', () => {
  const escaped = (n, bugs) => rowOf(build(thresholdWeek(n), { gh: (args) => {
    if (args[0] === 'issue') return JSON.stringify(bugs.map((number) => ({ number, createdAt: '2026-09-24T00:00:00Z', body: '### Escaped from PR #\n\n201\n' })));
    return JSON.stringify({ number: 201, headRefName: 'fleet/1-x' });
  } }), 'escapedDefects');
  assert.equal(escaped(4, []).status, 'good');
  assert.equal(escaped(4, [900]).status, 'watch', '1 of 4 is 25% but under 10 units is never weak');
  assert.equal(escaped(10, [900]).status, 'weak', '10% is over 5%');
  assert.equal(escaped(20, [900]).status, 'watch', '5% is not over 5%');
  assert.equal(escaped(10, []).status, 'good');
});

// fleet #388 (spec #382, ruling 6): weekly-limit points per Unit of work, from the hourly Usage
// limit readings in state/usage/readings.jsonl. The rise is the steps up between consecutive
// readings of one weekly window; no step crosses a weekly reset.
const WEEK_A = 1794290400;
const WEEK_B = 1794895200;
const usageReading = (at, utilization, resetsAt) => ({ fiveHour: { utilization: 0.05, resetsAt: 1793995200 }, weekly: { utilization, resetsAt }, status: 'allowed', at });
function withReadings(root, readings) {
  fs.mkdirSync(path.join(root, 'state', 'usage'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'usage', 'readings.jsonl'), `${readings.map((r) => JSON.stringify(r)).join('\n')}\n`);
  return root;
}

test('#388: weekly-limit points per Unit of work is the rise in the week over the units merged, and no step crosses a reset', () => {
  // The fixture week merges four units (#11 to #14); the reading the week before is not read.
  const root = withReadings(fixtureWeek(), [
    usageReading('2026-09-14T12:00:00Z', 0.01, WEEK_A),
    usageReading('2026-09-21T06:00:00Z', 0.10, WEEK_A),
    usageReading('2026-09-22T06:00:00Z', 0.45, WEEK_A), // +35
    usageReading('2026-09-23T06:00:00Z', 0.46, WEEK_B), // the reset: this step is not a rise
    usageReading('2026-09-24T06:00:00Z', 0.60, WEEK_B), // +14
    usageReading('2026-09-25T06:00:00Z', 0.61, WEEK_B), // +1
  ]);
  const row = build(root).rows.find((r) => r.key === 'usageLimit');
  assert.deepEqual(row.figures, { readings: 5, steps: 3, risePoints: 50, units: 4, pointsPerUnit: 12.5 });
  assert.equal(row.result, '50.0 account-wide points over 4 units: 12.5 points per unit');
  assert.equal(row.status, 'n/a', 'reported, not judged');
});

test('#388: points per unit reads n/a with too few readings, and with no unit merged it gives the rise alone', () => {
  const none = build(fixtureWeek()).rows.find((r) => r.key === 'usageLimit');
  assert.deepEqual([none.status, none.figures.pointsPerUnit], ['n/a', null]);
  assert.match(none.result, /^n\/a: no weekly window has two readings in the week/);
  const one = build(withReadings(fixtureWeek(), [usageReading('2026-09-22T06:00:00Z', 0.45, WEEK_A)])).rows.find((r) => r.key === 'usageLimit');
  assert.equal(one.figures.pointsPerUnit, null);
  assert.match(one.result, /^n\/a: /);
  const noUnits = build(withReadings(rootDir(), [usageReading('2026-09-21T06:00:00Z', 0.10, WEEK_A), usageReading('2026-09-22T06:00:00Z', 0.25, WEEK_A)])).rows.find((r) => r.key === 'usageLimit');
  assert.deepEqual([noUnits.figures.risePoints, noUnits.figures.pointsPerUnit], [15, null]);
  assert.equal(noUnits.result, '15.0 account-wide points, no unit merged in the week');
});
