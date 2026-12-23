'use strict';
// #132: once a week one formal review on a diff over 150 changed lines is picked for an independent
// opus second read, filed as a `second-read` fleet issue for Cory's session to run: the largest
// zero-finding review, or when none qualifies the week's largest reviewed diff (fleet #470).
// Red-tell: before bin/second-read.js nothing samples them.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { makeTempDir } = require('./temp-dir');
const test = require('node:test');
const { createRecord, transitionRecord, recordReview } = require('../bin/work-state');
const { previousWeek } = require('../bin/report-week');
const { fileSecondRead, selectSecondRead, renderIssueBody, cli, SECOND_READ_FLAGS, SecondReadError } = require('../bin/second-read');

const NOW = '2026-09-28T12:00:00.000Z'; // a Monday: the week read is 2026-09-21..27
const IN_WEEK = '2026-09-23T10:00:00.000Z';

function rootDir() {
  const root = makeTempDir('fleet-second-read-');
  fs.mkdirSync(path.join(root, 'tenants'), { recursive: true });
  fs.mkdirSync(path.join(root, 'config'), { recursive: true });
  fs.writeFileSync(path.join(root, 'tenants', 'endzone.json'), JSON.stringify({ name: 'endzone', github: 'andydarknessb/Endzone-Empire' }));
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ secondRead: { repo: 'andydarknessb/fleet', label: 'second-read', minChangedLines: 150 } }));
  return root;
}

// A unit reviewed once, formally, at `at`, on PR `pr`; `artifact` is what the review wrote.
function reviewed(root, issue, pr, artifact, { at = IN_WEEK, prior = null } = {}) {
  const id = `endzone:issue-${issue}`;
  createRecord({ root, id, tenant: 'endzone', issue, state: 'implementing', idempotencyKey: `c-${issue}`, now: '2026-09-21T00:00:00.000Z' });
  transitionRecord({ root, id, expectedRevision: 1, to: 'pr-open', prNumber: pr, idempotencyKey: `t-${issue}-open`, now: '2026-09-21T00:01:00.000Z', testOnly: true });
  transitionRecord({ root, id, expectedRevision: 2, to: 'review', idempotencyKey: `t-${issue}-review`, now: '2026-09-21T00:02:00.000Z', testOnly: true });
  const relative = `state/reviews/endzone_issue-${issue}/formal-001.json`;
  fs.mkdirSync(path.join(root, path.dirname(relative)), { recursive: true });
  fs.writeFileSync(path.join(root, relative), JSON.stringify({ schemaVersion: 1, recordId: id, kind: 'formal', headSha: `${issue}`.padEnd(40, 'a'), reviewer: 'pl-endzone', at, priorArtifact: prior, findings: [], noFindings: null, ...artifact }));
  recordReview({ root, id, expectedRevision: 3, actor: 'pl-endzone', idempotencyKey: `r-${issue}`, now: at, review: { kind: 'formal', headSha: `${issue}`.padEnd(40, 'a'), artifact: relative, priorArtifact: prior } });
  return relative;
}

function ghStub(sizes) {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    if (args[0] === 'pr' && args[1] === 'view') {
      const size = sizes[Number(args[2])];
      if (!size) throw new Error(`no PR ${args[2]}`);
      return JSON.stringify(size);
    }
    if (args[0] === 'label' && args[1] === 'create') return '';
    if (args[0] === 'issue' && args[1] === 'create') return 'https://github.com/andydarknessb/fleet/issues/500\n';
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };
  return { gh, calls, created: () => calls.filter((a) => a[0] === 'issue' && a[1] === 'create') };
}

const clean = (text = 'Read the whole diff; nothing wrong.') => ({ noFindings: text });
const size = (additions, deletions = 0) => ({ additions, deletions, changedFiles: 3 });

function threeQualifying(root) {
  reviewed(root, 1, 101, clean());
  reviewed(root, 2, 102, clean('Checked the routes and the tests; clean.'));
  reviewed(root, 3, 103, clean());
  reviewed(root, 4, 104, { findings: [{ id: 'f1', severity: 'major', category: 'correctness', summary: 'x' }] });
  reviewed(root, 5, 105, clean());
  return { 101: size(150, 50), 102: size(700, 200), 103: size(300, 100), 104: size(5000), 105: size(100, 50) };
}

test('#132: the reporting week is the previous Monday to Sunday in UTC', () => {
  assert.deepEqual(previousWeek(NOW), { start: '2026-09-21T00:00:00.000Z', end: '2026-09-28T00:00:00.000Z', monday: '2026-09-21', sunday: '2026-09-27', label: '2026-09-21..2026-09-27' });
  assert.equal(previousWeek('2026-09-27T23:59:00.000Z').label, '2026-09-14..2026-09-20', 'a Sunday still reads the week before');
});

test('#132: a week with three qualifying reviews files one issue for the largest diff', () => {
  const root = rootDir();
  const { gh, calls, created } = ghStub(threeQualifying(root));
  const result = fileSecondRead({ root, now: NOW, gh });
  assert.equal(result.outcome, 'filed');
  assert.equal(result.pick.pr, 102);
  assert.equal(result.pick.changedLines, 900);
  assert.deepEqual(result.candidates.map((c) => c.pr), [102, 103, 101], 'over 150 changed lines, largest first; 104 had findings, 105 is 150 exactly');
  assert.equal(created().length, 1);
  assert.ok(calls.some((a) => a[0] === 'label' && a[1] === 'create' && a[2] === 'second-read' && a.includes('--force')), 'the label is created if missing');
  const create = created()[0];
  assert.deepEqual(create.slice(0, 4), ['issue', 'create', '-R', 'andydarknessb/fleet']);
  assert.equal(create[create.indexOf('--label') + 1], 'second-read');
  assert.equal(result.issue.url, 'https://github.com/andydarknessb/fleet/issues/500');
  const ledger = fs.readFileSync(path.join(root, 'state', 'second-read', 'picks.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.equal(ledger.length, 1);
  assert.equal(ledger[0].week, '2026-09-21..2026-09-27');
  assert.equal(ledger[0].artifact, 'state/reviews/endzone_issue-2/formal-001.json');
});

test('#132: a second run in the same week files nothing new', () => {
  const root = rootDir();
  const sizes = threeQualifying(root);
  fileSecondRead({ root, now: NOW, gh: ghStub(sizes).gh });
  const again = ghStub(sizes);
  const result = fileSecondRead({ root, now: '2026-09-30T08:00:00.000Z', gh: again.gh });
  assert.equal(result.outcome, 'already-picked');
  assert.equal(result.pick.pr, 102);
  assert.equal(again.calls.length, 0, 'no GitHub call at all');
});

test('#132: a week with no qualifying review files nothing and says so', () => {
  const root = rootDir();
  reviewed(root, 5, 105, clean());
  reviewed(root, 6, 106, clean(), { at: '2026-09-15T00:00:00.000Z' });
  reviewed(root, 7, 107, clean('Re-review of the fix range; clean.'), { prior: 'state/reviews/endzone_issue-7/formal-000.json' });
  const { gh, created } = ghStub({ 105: size(20), 106: size(5000), 107: size(5000) });
  const result = fileSecondRead({ root, now: NOW, gh });
  assert.equal(result.outcome, 'no-candidate');
  assert.match(result.message, /no zero-finding formal review on a diff over 150 changed lines in 2026-09-21\.\.2026-09-27/);
  assert.equal(created().length, 0);
  assert.equal(fs.existsSync(path.join(root, 'state', 'second-read', 'picks.jsonl')), false);
});

test('#132: a review already picked is never picked again; the next largest is', () => {
  const root = rootDir();
  const sizes = threeQualifying(root);
  fs.mkdirSync(path.join(root, 'state', 'second-read'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'second-read', 'picks.jsonl'), `${JSON.stringify({ week: 'earlier', artifact: 'state/reviews/endzone_issue-2/formal-001.json' })}\n`);
  const selection = selectSecondRead({ root, now: NOW, gh: ghStub(sizes).gh });
  assert.equal(selection.pick.pr, 103);
});

test('#132: the issue body names the PR, diff size, first reviewer, artifact and the qa-reviewer command', () => {
  const root = rootDir();
  const { gh } = ghStub(threeQualifying(root));
  const { pick, week } = selectSecondRead({ root, now: NOW, gh });
  const body = renderIssueBody(pick, week);
  assert.match(body, /https:\/\/github\.com\/andydarknessb\/Endzone-Empire\/pull\/102/);
  assert.match(body, /900 changed lines \(700 additions, 200 deletions, 3 files\)/);
  assert.match(body, /First reviewer: pl-endzone/);
  assert.match(body, /state\/reviews\/endzone_issue-2\/formal-001\.json/);
  assert.match(body, /Checked the routes and the tests; clean\./);
  assert.match(body, /subagent_type: "qa-reviewer"/);
  assert.match(body, /model: "opus"/);
  assert.match(body, /Agree|findings with severities/);
});

test('#132: a PR whose size GitHub cannot return is skipped and reported, not fatal', () => {
  const root = rootDir();
  const sizes = threeQualifying(root);
  delete sizes[102];
  const selection = selectSecondRead({ root, now: NOW, gh: ghStub(sizes).gh });
  assert.equal(selection.pick.pr, 103);
  assert.deepEqual(selection.errors.map((e) => e.pr), [102]);
});

test('#132: --dry-run picks but files and records nothing', () => {
  const root = rootDir();
  const stub = ghStub(threeQualifying(root));
  const result = fileSecondRead({ root, now: NOW, gh: stub.gh, dryRun: true });
  assert.equal(result.outcome, 'would-file');
  assert.equal(result.pick.pr, 102);
  assert.equal(stub.created().length, 0);
  assert.equal(fs.existsSync(path.join(root, 'state', 'second-read', 'picks.jsonl')), false);
});

test('#132: cli refuses an unknown flag', () => {
  assert.throws(() => cli(['--dryrun']), (error) => {
    assert.ok(error instanceof SecondReadError);
    assert.equal(error.code, 'USAGE');
    for (const flag of SECOND_READ_FLAGS) assert.match(error.message, new RegExp(`--${flag}\\b`));
    return true;
  });
});

test('#132 review: GitHub size lookups are capped and the cap is reported', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ secondRead: { repo: 'andydarknessb/fleet', label: 'second-read', minChangedLines: 150, maxPrLookups: 2 } }));
  const stub = ghStub(threeQualifying(root));
  const selection = selectSecondRead({ root, now: NOW, gh: stub.gh });
  assert.equal(stub.calls.filter((a) => a[0] === 'pr').length, 2);
  assert.equal(selection.skippedForCap, 2, 'two zero-finding reviews were never sized');
});

test('#132 review: the issue body states the configured threshold, not a hardcoded one', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ secondRead: { repo: 'andydarknessb/fleet', minChangedLines: 300 } }));
  const { pick, week, settings } = selectSecondRead({ root, now: NOW, gh: ghStub(threeQualifying(root)).gh });
  const body = renderIssueBody(pick, week, settings);
  assert.match(body, /over 300 changed lines/);
  assert.doesNotMatch(body, /over 150 changed lines/);
});

// 2026-12-23 (fleet #470): when no zero-finding review qualifies, the week's largest reviewed diff is picked.
const found = (...summaries) => summaries.map((summary, index) => ({ id: `f${index + 1}`, severity: 'major', category: 'correctness', summary }));
const LARGEST_TITLE = "Second read: PR #202 (endzone), the week's largest reviewed diff (900 changed lines, 2 findings), week 2026-09-21..2026-09-27";
function reviewedDiffs(root) {
  reviewed(root, 1, 201, { findings: found('the guard is missing', 'a stale cache', 'an unused import') });
  reviewed(root, 2, 202, { findings: found('the route is unguarded', 'the test is vacuous') });
  reviewed(root, 3, 203, clean());
  return { 201: size(300, 100), 202: size(700, 200), 203: size(20) };
}
const pickRows = (root) => fs.readFileSync(path.join(root, 'state', 'second-read', 'picks.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));

test('#470 SR1: a week with a qualifying zero-finding review is picked as before, and its row says zero-finding', () => {
  const root = rootDir();
  const sizes = threeQualifying(root);
  const dry = fileSecondRead({ root, now: NOW, gh: ghStub(sizes).gh, dryRun: true });
  assert.equal(dry.pick.rule, 'zero-finding');
  assert.equal(dry.title, 'Second read: PR #102 (endzone), zero-finding review on 900 changed lines, week 2026-09-21..2026-09-27');
  assert.match(dry.body, /^Weekly reviewer audit \(fleet #132, spec #91\) for 2026-09-21\.\.2026-09-27: one zero-finding formal review on a diff over 150 changed lines, picked for an independent opus second read\. The pick is the largest such diff not already read\.$/m);
  assert.match(dry.body, /recorded no findings: \\"Checked the routes and the tests; clean\.\\"/);
  const stub = ghStub(sizes);
  fileSecondRead({ root, now: NOW, gh: stub.gh });
  const create = stub.created()[0];
  assert.equal(create[create.indexOf('--title') + 1], dry.title);
  assert.equal(pickRows(root)[0].rule, 'zero-finding');
  assert.equal(pickRows(root)[0].findings, 0);
});

test('#470 SR2: with no zero-finding review, the 900-line reviewed diff beats the 400-line one, and the issue says it is the largest', () => {
  const root = rootDir();
  const sizes = reviewedDiffs(root);
  const stub = ghStub(sizes);
  const selection = selectSecondRead({ root, now: NOW, gh: stub.gh });
  assert.equal(selection.pick.pr, 202);
  assert.equal(selection.pick.rule, 'largest');
  assert.equal(selection.pick.findings, 2);
  assert.deepEqual(selection.candidates.map((c) => c.pr), [202, 201]);
  const sized = stub.calls.filter((a) => a[0] === 'pr').map((a) => a[2]);
  assert.equal(sized.length, 3);
  assert.equal(new Set(sized).size, 3, 'each review is sized once: the zero-finding pass sizes 203 and the fallback reuses it');
  const filing = ghStub(sizes);
  const result = fileSecondRead({ root, now: NOW, gh: filing.gh });
  assert.equal(result.outcome, 'filed');
  const create = filing.created()[0];
  assert.equal(create[create.indexOf('--title') + 1], LARGEST_TITLE);
  const body = create[create.indexOf('--body') + 1];
  assert.match(body, /^Weekly reviewer audit \(fleet #132, spec #91\) for 2026-09-21\.\.2026-09-27: no zero-finding formal review over 150 changed lines was left to read that week, so the pick is the largest reviewed diff, for an independent opus second read\.$/m);
  assert.match(body, /Its formal review \(state\/reviews\/endzone_issue-2\/formal-001\.json\) recorded 2 findings: \\"1\) the route is unguarded; 2\) the test is vacuous\\"/);
  assert.match(body, /^- The first review's findings \(2\): 1\) the route is unguarded; 2\) the test is vacuous$/m);
  assert.match(body, /^- Diff size: 900 changed lines/m);
  assert.match(body, /^- Diff size: 900 changed lines as the pull request stands \(700 additions, 200 deletions, 3 files\); the review read head 2a{39}$/m);
  assert.equal(pickRows(root)[0].rule, 'largest');
  assert.equal(pickRows(root)[0].findings, 2);
  assert.equal(pickRows(root)[0].pr, 202);
});

test('#470 SR3: with no reviewed diff over the size floor, the week is no-candidate and nothing is filed', () => {
  const root = rootDir();
  reviewed(root, 1, 301, { findings: found('a nit') });
  reviewed(root, 2, 302, clean());
  const { gh, created } = ghStub({ 301: size(60, 40), 302: size(120) });
  const result = fileSecondRead({ root, now: NOW, gh });
  assert.equal(result.outcome, 'no-candidate');
  assert.match(result.message, /no zero-finding formal review on a diff over 150 changed lines in 2026-09-21\.\.2026-09-27, and no reviewed diff over 150 changed lines/);
  assert.equal(created().length, 0);
  assert.equal(fs.existsSync(path.join(root, 'state', 'second-read', 'picks.jsonl')), false);
});

test('#470 SR4: a week the fallback already picked is already-picked, and nothing new is filed', () => {
  const root = rootDir();
  const sizes = reviewedDiffs(root);
  const first = fileSecondRead({ root, now: NOW, gh: ghStub(sizes).gh });
  assert.equal(first.pick.rule, 'largest');
  const again = ghStub(sizes);
  const result = fileSecondRead({ root, now: '2026-09-30T08:00:00.000Z', gh: again.gh });
  assert.equal(result.outcome, 'already-picked');
  assert.equal(result.pick.rule, 'largest');
  assert.equal(again.calls.length, 0);
  assert.equal(again.created().length, 0);
});

test('#470 SR5: a PR picked in an earlier week is passed over for the next largest reviewed diff', () => {
  const root = rootDir();
  const sizes = reviewedDiffs(root);
  fs.mkdirSync(path.join(root, 'state', 'second-read'), { recursive: true });
  // The 900-line PR was read in an earlier week under another artifact, so only its PR number can exclude it.
  fs.writeFileSync(path.join(root, 'state', 'second-read', 'picks.jsonl'), `${JSON.stringify({ week: '2026-09-14..2026-09-20', tenant: 'endzone', artifact: 'state/reviews/endzone_issue-99/formal-001.json', pr: 202 })}\n`);
  const selection = selectSecondRead({ root, now: NOW, gh: ghStub(sizes).gh });
  assert.equal(selection.pick.pr, 201);
  assert.equal(selection.pick.rule, 'largest');
});

test('#470 SR6: the lookup cap holds across both passes, and the reviews it stops are counted', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ secondRead: { repo: 'andydarknessb/fleet', label: 'second-read', minChangedLines: 150, maxPrLookups: 2 } }));
  reviewed(root, 1, 401, clean());
  reviewed(root, 2, 402, clean());
  reviewed(root, 3, 403, { findings: found('a') });
  reviewed(root, 4, 404, { findings: found('b') });
  const stub = ghStub({ 401: size(60, 40), 402: size(60, 40), 403: size(700, 200), 404: size(300, 100) });
  const selection = selectSecondRead({ root, now: NOW, gh: stub.gh });
  assert.equal(stub.calls.filter((a) => a[0] === 'pr').length, 2, 'no more sizes than the cap, across both passes');
  assert.equal(selection.pick, null);
  assert.equal(selection.skippedForCap, 2, 'the two findings reviews the cap stopped are counted');
});

// 2026-12-23 (fleet #470 follow-up): picks.jsonl holds three tenants' PR numbers, which overlap, so a pick passes over
// only the PR of its own tenant with that number.
test('2026-12-23: a PR number picked for another tenant does not pass over this tenant PR with that number', () => {
  const setup = (earlier) => {
    const root = rootDir();
    reviewed(root, 1, 901, { findings: found('a guard', 'a cache', 'an import') });
    reviewed(root, 2, 900, { findings: found('the route is unguarded', 'the test is vacuous') });
    fs.mkdirSync(path.join(root, 'state', 'second-read'), { recursive: true });
    fs.writeFileSync(path.join(root, 'state', 'second-read', 'picks.jsonl'), `${JSON.stringify({ week: '2026-09-14..2026-09-20', ...earlier })}\n`);
    return root;
  };
  const sizes = { 900: size(700, 200), 901: size(300, 100) };
  const otherTenant = setup({ tenant: 'statelite', pr: 900, artifact: 'state/reviews/statelite_issue-9/formal-001.json' });
  assert.equal(selectSecondRead({ root: otherTenant, now: NOW, gh: ghStub(sizes).gh }).pick.pr, 900, 'statelite PR 900 is not endzone PR 900');
  const sameTenant = setup({ tenant: 'endzone', pr: 900, artifact: 'state/reviews/endzone_issue-99/formal-001.json' });
  assert.equal(selectSecondRead({ root: sameTenant, now: NOW, gh: ghStub(sizes).gh }).pick.pr, 901, 'endzone PR 900 was read already');
});

// 2026-12-23 (fleet #470 ruling 2 and follow-ups): the cap line, the fallback wording, singular and numbered findings, and the size floor.
test('#470 SR7: a week whose zero-finding candidates were all read in earlier weeks falls back to the largest reviewed diff', () => {
  const root = rootDir();
  reviewed(root, 1, 401, { findings: found('a guard', 'a cache') });
  reviewed(root, 2, 402, clean());
  fs.mkdirSync(path.join(root, 'state', 'second-read'), { recursive: true });
  fs.writeFileSync(path.join(root, 'state', 'second-read', 'picks.jsonl'), `${JSON.stringify({ week: '2026-09-14..2026-09-20', tenant: 'endzone', pr: 402, artifact: 'state/reviews/endzone_issue-2/formal-001.json' })}\n`);
  const sizes = { 401: size(300, 100), 402: size(700, 200) };
  const selection = selectSecondRead({ root, now: NOW, gh: ghStub(sizes).gh });
  assert.equal(selection.pick.pr, 401);
  assert.equal(selection.pick.rule, 'largest');
  const filing = ghStub(sizes);
  fileSecondRead({ root, now: NOW, gh: filing.gh });
  const create = filing.created()[0];
  const body = create[create.indexOf('--body') + 1];
  assert.match(body, /^Weekly reviewer audit \(fleet #132, spec #91\) for 2026-09-21\.\.2026-09-27: no zero-finding formal review over 150 changed lines was left to read that week, so the pick is the largest reviewed diff, for an independent opus second read\.$/m);
});

test('#470 SR8: a largest pick says how many reviews the lookup cap left unsized', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ secondRead: { repo: 'andydarknessb/fleet', label: 'second-read', minChangedLines: 150, maxPrLookups: 2 } }));
  reviewed(root, 1, 201, { findings: found('a') });
  reviewed(root, 2, 202, { findings: found('b', 'c') });
  reviewed(root, 3, 203, { findings: found('d') });
  const sizes = { 201: size(300, 100), 202: size(700, 200), 203: size(200, 100) };
  const filing = ghStub(sizes);
  const result = fileSecondRead({ root, now: NOW, gh: filing.gh });
  assert.equal(result.pick.pr, 202);
  const create = filing.created()[0];
  const body = create[create.indexOf('--body') + 1];
  assert.match(body, /^2 of 3 reviews were sized; 1 was not \(the lookup cap of 2\), so a larger diff may be among them\.$/m);
});

test('#470 SR9: one finding reads singular, a summary is flattened to one line and numbered, and the label says both rules', () => {
  const root = rootDir();
  reviewed(root, 1, 601, { findings: [{ id: 'f1', severity: 'major', category: 'correctness', summary: 'the guard is missing;\n   the cache is stale' }] });
  const sizes = { 601: size(700, 200) };
  const filing = ghStub(sizes);
  fileSecondRead({ root, now: NOW, gh: filing.gh });
  const create = filing.created()[0];
  assert.equal(create[create.indexOf('--title') + 1], "Second read: PR #601 (endzone), the week's largest reviewed diff (900 changed lines, 1 finding), week 2026-09-21..2026-09-27");
  const body = create[create.indexOf('--body') + 1];
  assert.match(body, /recorded 1 finding: \\"1\) the guard is missing; the cache is stale\\"/);
  assert.match(body, /^- The first review's findings \(1\): 1\) the guard is missing; the cache is stale$/m);
  const label = filing.calls.find((a) => a[0] === 'label' && a[1] === 'create');
  assert.equal(label[label.indexOf('--description') + 1], 'Weekly opus second read of a formal review (fleet #132)');
});

test('#470 SR10: a review with no size is never a candidate, whatever the size floor', () => {
  const root = rootDir();
  fs.writeFileSync(path.join(root, 'config', 'cycle.json'), JSON.stringify({ secondRead: { repo: 'andydarknessb/fleet', label: 'second-read', minChangedLines: -1 } }));
  reviewed(root, 1, 701, { findings: found('a') });
  const selection = selectSecondRead({ root, now: NOW, gh: ghStub({}).gh });
  assert.deepEqual(selection.candidates, []);
  assert.equal(selection.pick, null);
  assert.deepEqual(selection.errors.map((e) => e.pr), [701]);
});
