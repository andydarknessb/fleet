'use strict';
// #132 (spec #91): the weekly reviewer audit. Once a week, pick one formal review from the
// previous Monday-to-Sunday week (bin/report-week.js) whose PR diff is over
// `config/cycle.json` `secondRead.minChangedLines` (150) changed lines, and file one fleet
// issue labelled `second-read` asking Cory's session to run the existing `qa-reviewer`
// definition on opus against that PR (ruled 2026-09-24: a request to Cory's session, no new
// role). The pick (ruled 2026-12-23): the largest such diff whose review says no findings
// (`noFindings`); when none qualifies, the week's largest reviewed diff whatever its findings.
// The size is the PR's size as it stands (`gh pr view`). Ties go to the lowest PR number, and a
// re-review (an artifact with a `priorArtifact`) is never a candidate: it read only the fix range
// after findings. The pick row's `rule` says which rule chose it.
//
// Picks are recorded in state/second-read/picks.jsonl, so a second run in the same week
// files nothing and the same review is never picked twice. No candidate files nothing and
// says so. GitHub is read only for candidates (`gh pr view` for the diff size, bounded);
// a size it cannot return skips that candidate and is reported. `--dry-run` picks without
// filing or recording. Run beside the daily collector (bin/run-cycle-collector.ps1);
// `state/flags/second-read-off` stops it there.

const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const workState = require('./work-state');
const { inWeek, previousWeek } = require('./report-week');

class SecondReadError extends Error {
  constructor(code, message, details = {}) {
    super(message);
    this.name = 'SecondReadError';
    this.code = code;
    Object.assign(this, details);
  }
}

const SECOND_READ_FLAGS = ['root', 'now', 'dry-run'];
const DEFAULTS = Object.freeze({ repo: 'andydarknessb/fleet', label: 'second-read', minChangedLines: 150, maxPrLookups: 50 });

function baseOf(root) { return path.resolve(root || path.join(__dirname, '..')); }
function readJson(file, fallback) {
  try {
    const text = fs.readFileSync(file, 'utf8');
    return JSON.parse(text.charCodeAt(0) === 0xfeff ? text.slice(1) : text);
  } catch { return fallback; }
}

function config(base) {
  const cycle = readJson(path.join(base, 'config', 'cycle.json'), {});
  return { ...DEFAULTS, ...(cycle.secondRead || {}) };
}

function defaultGh(args) {
  return execFileSync('gh', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true, maxBuffer: 64 * 1024 * 1024, timeout: 30000 });
}

function picksFile(base) { return path.join(base, 'state', 'second-read', 'picks.jsonl'); }

function readPicks(base) {
  const file = picksFile(base);
  if (!fs.existsSync(file)) return [];
  const picks = [];
  for (const line of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
    if (!line.trim()) continue;
    try { picks.push(JSON.parse(line)); } catch { /* a torn line is skipped */ }
  }
  return picks;
}

// The PR each record last named on a state event (`changes.prNumber`).
function prNumbers(events) {
  const byRecord = new Map();
  for (const event of [...events].sort((a, b) => Date.parse(a.at) - Date.parse(b.at))) {
    const number = Number(event.changes?.prNumber);
    if (Number.isInteger(number) && number > 0) byRecord.set(event.recordId, number);
  }
  return byRecord;
}

// The week's pick (ruled 2026-12-23): the largest zero-finding review over minChangedLines, or when none
// qualifies, the largest reviewed diff over it whatever its findings. Both passes share one capped sizing,
// so a review is sized once and the cap counts both passes.
function selectSecondRead({ root, now, gh = defaultGh } = {}) {
  const base = baseOf(root);
  const settings = config(base);
  const week = previousWeek(now);
  const events = workState.readEvents(base);
  const tenants = workState.readTenantConfigs(base);
  const prs = prNumbers(events);
  const picks = readPicks(base);
  const picked = new Set(picks.map((pick) => pick.artifact));
  const pickedPrs = new Set(picks.map((pick) => `${pick.tenant}#${pick.pr}`)); // keyed by tenant: the tenants' PR numbers overlap
  const reviews = [];
  const seen = new Set();
  for (const event of events) {
    if (event.type !== 'review-recorded' || event.changes?.kind !== 'formal' || !inWeek(week, event.at)) continue;
    const relative = String(event.changes.artifact || '');
    if (!relative || seen.has(relative)) continue;
    seen.add(relative);
    const artifact = readJson(path.join(base, relative), null);
    if (!artifact || artifact.priorArtifact || event.changes.priorArtifact) continue;
    const statement = typeof artifact.noFindings === 'string' ? artifact.noFindings.trim() : '';
    const findings = Array.isArray(artifact.findings) ? artifact.findings : [];
    if (!statement && !findings.length) continue;
    const tenant = String(event.recordId).split(':')[0];
    reviews.push({ recordId: event.recordId, tenant, repo: tenants[tenant]?.github || null, pr: prs.get(event.recordId) || null, artifact: relative, reviewer: artifact.reviewer || event.actor || 'unknown', reviewedAt: event.at, headSha: event.changes.headSha || artifact.headSha || null, zeroFinding: Boolean(statement), statement, findings: findings.length, summary: summarize(findings) });
  }
  const errors = [];
  const sizes = new Map();
  const capped = new Set();
  let lookups = 0;
  // One bounded GitHub read per review; past secondRead.maxPrLookups the review is counted as capped, not sized.
  const sizeOf = (entry) => {
    if (sizes.has(entry.artifact)) return sizes.get(entry.artifact);
    if (!entry.repo || !entry.pr) {
      errors.push({ ...entry, error: !entry.repo ? `no GitHub repo for tenant ${entry.tenant}` : 'no PR number on the record' });
      sizes.set(entry.artifact, null);
      return null;
    }
    if (lookups >= settings.maxPrLookups) { capped.add(entry.artifact); return null; }
    lookups += 1;
    try {
      const size = JSON.parse(gh(['pr', 'view', String(entry.pr), '-R', entry.repo, '--json', 'additions,deletions,changedFiles']));
      sizes.set(entry.artifact, { additions: Number(size.additions) || 0, deletions: Number(size.deletions) || 0, changedFiles: Number(size.changedFiles) || 0 });
    } catch (error) {
      errors.push({ ...entry, error: String(error.message || error).split('\n')[0] });
      sizes.set(entry.artifact, null);
    }
    return sizes.get(entry.artifact);
  };
  const measure = (pool, isPicked) => {
    const found = [];
    for (const entry of pool) {
      const size = sizeOf(entry);
      if (!size) continue;
      const changedLines = size.additions + size.deletions;
      if (changedLines > settings.minChangedLines) found.push({ ...entry, ...size, changedLines, alreadyPicked: isPicked(entry) });
    }
    return found.sort((a, b) => b.changedLines - a.changedLines || a.pr - b.pr || a.artifact.localeCompare(b.artifact));
  };
  const zero = measure(reviews.filter((entry) => entry.zeroFinding), (entry) => picked.has(entry.artifact));
  const zeroPick = zero.find((candidate) => !candidate.alreadyPicked);
  if (zeroPick) return { week, settings, candidates: zero, pick: { ...zeroPick, rule: 'zero-finding' }, errors, skippedForCap: capped.size, sized: [...sizes.values()].filter(Boolean).length };
  const largest = measure(reviews, (entry) => picked.has(entry.artifact) || pickedPrs.has(`${entry.tenant}#${entry.pr}`));
  const largestPick = largest.find((candidate) => !candidate.alreadyPicked);
  return { week, settings, candidates: largest, pick: largestPick ? { ...largestPick, rule: 'largest' } : null, errors, skippedForCap: capped.size, sized: [...sizes.values()].filter(Boolean).length };
}

// The findings' summaries, each on one line and numbered: "1) first; 2) second".
function summarize(findings) {
  return findings.map((finding) => String(finding?.summary || finding?.id || '').replace(/\s+/g, ' ').trim()).filter(Boolean).map((text, index) => `${index + 1}) ${text}`).join('; ');
}

function renderIssueBody(pick, week, settings = DEFAULTS, cap = { sized: 0, skipped: 0 }) {
  const prUrl = `https://github.com/${pick.repo}/pull/${pick.pr}`;
  const largest = pick.rule === 'largest';
  const said = (largest ? pick.summary : pick.statement).replace(/"/g, "'");
  const recorded = largest ? `recorded ${pick.findings} ${pick.findings === 1 ? 'finding' : 'findings'}: "${said}"` : `recorded no findings: "${said}"`;
  const prompt = `Second read of ${prUrl} at head ${pick.headSha}. Its formal review (${pick.artifact}) ${recorded}. Review the whole diff from the angle: correctness and spec, the angle a formal review owns. Return findings with file:line, severity and category, or one line saying you agree.`;
  const capLines = largest && cap.skipped > 0 ? [`${cap.sized} of ${cap.sized + cap.skipped} reviews were sized; ${cap.skipped} ${cap.skipped === 1 ? 'was' : 'were'} not (the lookup cap of ${settings.maxPrLookups}), so a larger diff may be among them.`] : [];
  return [
    largest
      ? `Weekly reviewer audit (fleet #132, spec #91) for ${week.label}: no zero-finding formal review over ${settings.minChangedLines} changed lines was left to read that week, so the pick is the largest reviewed diff, for an independent opus second read.`
      : `Weekly reviewer audit (fleet #132, spec #91) for ${week.label}: one zero-finding formal review on a diff over ${settings.minChangedLines} changed lines, picked for an independent opus second read. The pick is the largest such diff not already read.`,
    ...capLines,
    '',
    `- PR: ${prUrl} (${pick.recordId})`,
    largest
      ? `- Diff size: ${pick.changedLines} changed lines as the pull request stands (${pick.additions} additions, ${pick.deletions} deletions, ${pick.changedFiles} files); the review read head ${pick.headSha}`
      : `- Diff size: ${pick.changedLines} changed lines (${pick.additions} additions, ${pick.deletions} deletions, ${pick.changedFiles} files)`,
    `- First reviewer: ${pick.reviewer}, at ${pick.reviewedAt}, head ${pick.headSha}`,
    `- Artifact: ${pick.artifact}`,
    largest ? `- The first review's findings (${pick.findings}): ${pick.summary}` : `- The first review's statement: ${pick.statement}`,
    '',
    '## Run the read (Cory\'s session)',
    '',
    'Run the existing risk reviewer definition on opus against the PR:',
    '',
    '```',
    `Agent(subagent_type: "qa-reviewer", model: "opus", prompt: ${JSON.stringify(prompt)})`,
    '```',
    '',
    '## Record the outcome',
    '',
    'Comment on this issue: `Agree`, or the findings with severities (blocker, major, minor, nit). Close it once the outcome is recorded.',
  ].join('\n');
}

function appendPick(base, line) {
  const file = picksFile(base);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.appendFileSync(file, `${JSON.stringify(line)}\n`, 'utf8');
}

function fileSecondRead({ root, now, gh = defaultGh, dryRun = false } = {}) {
  const base = baseOf(root);
  const at = now || new Date().toISOString();
  const week = previousWeek(at);
  const already = readPicks(base).find((pick) => pick.week === week.label);
  if (already) return { outcome: 'already-picked', week, pick: already, message: `second read for ${week.label} already filed: ${already.issueUrl || already.artifact}` };
  const selection = selectSecondRead({ root: base, now: at, gh });
  if (!selection.pick) {
    return { outcome: 'no-candidate', week, candidates: selection.candidates, errors: selection.errors, skippedForCap: selection.skippedForCap, message: `no zero-finding formal review on a diff over ${selection.settings.minChangedLines} changed lines in ${week.label}, and no reviewed diff over ${selection.settings.minChangedLines} changed lines to fall back on; nothing filed` };
  }
  const { pick, settings } = selection;
  const title = pick.rule === 'largest'
    ? `Second read: PR #${pick.pr} (${pick.tenant}), the week's largest reviewed diff (${pick.changedLines} changed lines, ${pick.findings} ${pick.findings === 1 ? 'finding' : 'findings'}), week ${week.label}`
    : `Second read: PR #${pick.pr} (${pick.tenant}), zero-finding review on ${pick.changedLines} changed lines, week ${week.label}`;
  const body = renderIssueBody(pick, week, settings, { sized: selection.sized, skipped: selection.skippedForCap });
  if (dryRun) return { outcome: 'would-file', week, pick, candidates: selection.candidates, errors: selection.errors, skippedForCap: selection.skippedForCap, title, body };
  gh(['label', 'create', settings.label, '-R', settings.repo, '--color', '5319E7', '--description', 'Weekly opus second read of a formal review (fleet #132)', '--force']);
  const url = String(gh(['issue', 'create', '-R', settings.repo, '--title', title, '--label', settings.label, '--body', body])).trim().split(/\r?\n/).pop();
  const number = Number((url.match(/\/issues\/(\d+)$/) || [])[1]) || null;
  appendPick(base, { week: week.label, at, recordId: pick.recordId, tenant: pick.tenant, pr: pick.pr, changedLines: pick.changedLines, reviewer: pick.reviewer, artifact: pick.artifact, rule: pick.rule, findings: pick.findings, issueUrl: url, issueNumber: number });
  return { outcome: 'filed', week, pick, candidates: selection.candidates, errors: selection.errors, skippedForCap: selection.skippedForCap, issue: { url, number } };
}

function cli(argv) {
  let args;
  try {
    args = workState.parseArgs(argv, SECOND_READ_FLAGS);
  } catch (error) {
    if (error.code === 'USAGE') throw new SecondReadError('USAGE', error.message, { flag: error.flag, accepted: error.accepted });
    throw error;
  }
  return fileSecondRead({ root: args.root, now: args.now, dryRun: args['dry-run'] === 'true' });
}

if (require.main === module) {
  try {
    const result = cli(process.argv.slice(2));
    process.stdout.write(`${JSON.stringify({ outcome: result.outcome, week: result.week.label, pr: result.pick?.pr ?? null, changedLines: result.pick?.changedLines ?? null, rule: result.pick?.rule ?? null, findings: result.pick?.findings ?? null, issue: result.issue?.url || result.pick?.issueUrl || null, candidates: (result.candidates || []).length, skippedForCap: result.skippedForCap || 0, errors: (result.errors || []).map((e) => `${e.recordId} PR ${e.pr}: ${e.error}`), message: result.message || null })}\n`);
  } catch (error) {
    process.stderr.write(`${JSON.stringify({ code: error.code || 'ERROR', message: String(error.message || error) })}\n`);
    process.exitCode = error.code === 'USAGE' ? 2 : 1;
  }
}

module.exports = { DEFAULTS, SECOND_READ_FLAGS, SecondReadError, cli, fileSecondRead, readPicks, renderIssueBody, selectSecondRead };
