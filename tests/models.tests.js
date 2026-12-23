'use strict';
// Fleet #477: the default model id per family (config/models.json) and the role files that mirror it. The index is the one
// source; syncRoleFiles rewrites a role file's frontmatter model line when it is off the index, and this suite fails when one is.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const { spawnSync } = require('node:child_process');
const { makeTempDir } = require('./temp-dir');

const models = require('../bin/models');
const REPO = path.resolve(__dirname, '..');
const CLI = path.join(REPO, 'bin', 'models.js');

// A root with an index, and role files (name -> exact text) under agents/.
function fixtureRoot(index, roleFiles = {}) {
  const root = makeTempDir('fleet-models-');
  fs.mkdirSync(path.join(root, 'config'), { recursive: true });
  fs.writeFileSync(path.join(root, 'config', 'models.json'), typeof index === 'string' ? index : `${JSON.stringify(index, null, 2)}\n`);
  fs.mkdirSync(path.join(root, 'agents'), { recursive: true });
  for (const [name, text] of Object.entries(roleFiles)) fs.writeFileSync(path.join(root, 'agents', name), text, 'latin1');
  return root;
}

function read(root, name) {
  return fs.readFileSync(path.join(root, 'agents', name), 'latin1');
}

test('M1 parseModelId: family, major and minor of an exact id; null for anything else', () => {
  assert.deepEqual(models.parseModelId('claude-opus-5-6'), { family: 'opus', major: 5, minor: 6 });
  assert.deepEqual(models.parseModelId('claude-sonnet-6'), { family: 'sonnet', major: 6, minor: 0 });
  assert.deepEqual(models.parseModelId('claude-opus-12-10'), { family: 'opus', major: 12, minor: 10 });
  for (const id of ['claude-opus-4-20250514', 'claude-haiku-5-5', 'claude-opus-5-6-preview', 'claude-opus-5-6[1m]', 'opus-5.6', 'claude-opus', '', 'xclaude-opus-5-6']) {
    assert.equal(models.parseModelId(id), null, `"${id}" is not an exact opus or sonnet id`);
  }
});

// Round 1 (review item 10): a number with a leading zero is not an id; 0 on its own is (sonnet-4-0 is a real id).
test('M1b parseModelId: a leading zero is not an id, a zero on its own is', () => {
  assert.deepEqual(models.parseModelId('claude-sonnet-4-0'), { family: 'sonnet', major: 4, minor: 0 });
  for (const id of ['claude-opus-05-7', 'claude-sonnet-5-06', 'claude-opus-5-007']) assert.equal(models.parseModelId(id), null, id);
});

test('M2 compareModelIds: newer by major then minor, numerically', () => {
  assert.ok(models.compareModelIds('claude-opus-5-10', 'claude-opus-5-9') > 0, '5.10 is newer than 5.9');
  assert.ok(models.compareModelIds('claude-opus-6', 'claude-opus-5-12') > 0, '6 is newer than 5.12');
  assert.equal(models.compareModelIds('claude-opus-5-6', 'claude-opus-5-6'), 0);
  assert.ok(models.compareModelIds('claude-opus-5-6', 'claude-opus-5-10') < 0, '5.6 is older than 5.10');
});

test('M3 readIndex: a valid index, and a named error for each way it can be bad', () => {
  const good = fixtureRoot({ $comment: 'x', opus: 'claude-opus-5-6', sonnet: 'claude-sonnet-5-6' });
  assert.deepEqual(models.readIndex(good), { opus: 'claude-opus-5-6', sonnet: 'claude-sonnet-5-6' });
  assert.throws(() => models.readIndex(makeTempDir('fleet-models-empty-')), /models\.json/, 'a missing file');
  assert.throws(() => models.readIndex(fixtureRoot('not json')), /not JSON/, 'bad JSON');
  assert.throws(() => models.readIndex(fixtureRoot({ opus: 'claude-opus-5-6' })), /"sonnet"/, 'a missing sonnet key');
  assert.throws(() => models.readIndex(fixtureRoot({ opus: 'claude-sonnet-5-6', sonnet: 'claude-sonnet-5-6' })), /"opus"/, 'opus holding a sonnet id');
  assert.throws(() => models.readIndex(fixtureRoot({ opus: 'opus', sonnet: 'claude-sonnet-5-6' })), /"opus"/, 'an alias, not an exact id');
});

test('M4 syncRoleFiles: rewrites only the frontmatter model line of a family file that is off the index', () => {
  const root = fixtureRoot({ opus: 'claude-opus-9-1', sonnet: 'claude-sonnet-9-2' }, {
    'arbiter.md': '---\nname: arbiter\nmodel: claude-opus-5-6\neffort: xhigh\n---\nBody.',
    'principal.md': '---\nname: principal\nmodel: claude-sonnet-5-6\neffort: high\n---\nPrincipal body.\n',
    'code-reviewer.md': '---\r\nname: code-reviewer\r\nmodel: claude-sonnet-5-6\r\neffort: xhigh\r\n---\r\nReviewer body.\r\n',
    'researcher.md': '---\nname: researcher\nmodel: claude-haiku-5-5\n---\nBody.\n',
    'notes.md': '# Notes\n\nmodel: claude-opus-5-5\n',
    'body-only.md': '---\nname: qa-reviewer\nmodel: claude-sonnet-9-2\n---\nBody.\nmodel: claude-sonnet-5-5\n',
    'no-model.md': '---\nname: notes\neffort: low\n---\nBody.\n',
  });
  const untouched = ['researcher.md', 'notes.md', 'body-only.md', 'no-model.md'];
  const before = Object.fromEntries(untouched.map((name) => [name, read(root, name)]));

  const changed = models.syncRoleFiles(root);
  assert.deepEqual(changed, [
    { file: 'agents/arbiter.md', from: 'claude-opus-5-6', to: 'claude-opus-9-1' },
    { file: 'agents/code-reviewer.md', from: 'claude-sonnet-5-6', to: 'claude-sonnet-9-2' },
    { file: 'agents/principal.md', from: 'claude-sonnet-5-6', to: 'claude-sonnet-9-2' },
  ]);
  assert.equal(read(root, 'arbiter.md'), '---\nname: arbiter\nmodel: claude-opus-9-1\neffort: xhigh\n---\nBody.', 'the missing final newline stays missing');
  assert.equal(read(root, 'principal.md'), '---\nname: principal\nmodel: claude-sonnet-9-2\neffort: high\n---\nPrincipal body.\n');
  assert.equal(read(root, 'code-reviewer.md'), '---\r\nname: code-reviewer\r\nmodel: claude-sonnet-9-2\r\neffort: xhigh\r\n---\r\nReviewer body.\r\n', 'CRLF everywhere');
  for (const name of untouched) assert.equal(read(root, name), before[name], `${name} is untouched`);

  assert.deepEqual(models.syncRoleFiles(root), [], 'a second run changes nothing');
});

test('M4 syncRoleFiles with check: reports the changes and writes nothing', () => {
  const stale = '---\nname: arbiter\nmodel: claude-opus-5-6\n---\nBody.\n';
  const root = fixtureRoot({ opus: 'claude-opus-9-1', sonnet: 'claude-sonnet-9-2' }, { 'arbiter.md': stale });
  assert.deepEqual(models.syncRoleFiles(root, { check: true }), [{ file: 'agents/arbiter.md', from: 'claude-opus-5-6', to: 'claude-opus-9-1' }]);
  assert.equal(read(root, 'arbiter.md'), stale, 'check writes nothing');
});

test('M5 cli: sync --check exits 1 out of sync and 0 after sync; a bad index exits 2 with ok:false', () => {
  const root = fixtureRoot({ opus: 'claude-opus-9-1', sonnet: 'claude-sonnet-9-2' }, { 'arbiter.md': '---\nmodel: claude-opus-5-6\n---\n' });
  const run = (...args) => spawnSync(process.execPath, [CLI, ...args], { encoding: 'utf8' });

  const stale = run('sync', '--root', root, '--check');
  assert.equal(stale.status, 1);
  assert.equal(JSON.parse(stale.stdout).ok, true);
  assert.equal(JSON.parse(stale.stdout).changed.length, 1);

  const synced = run('sync', '--root', root);
  assert.equal(synced.status, 0);
  assert.equal(JSON.parse(synced.stdout).changed.length, 1);
  assert.equal(run('sync', '--root', root, '--check').status, 0, 'in sync after sync');

  const bad = fixtureRoot({ opus: 'opus', sonnet: 'claude-sonnet-9-2' });
  const broken = run('sync', '--root', bad);
  assert.equal(broken.status, 2);
  const report = JSON.parse(broken.stdout);
  assert.equal(report.ok, false);
  assert.match(report.error, /"opus"/);
});

test('M6 repo guard: the repo index is valid and every role file mirrors it', () => {
  const index = JSON.parse(fs.readFileSync(path.join(REPO, 'config', 'models.json'), 'utf8'));
  assert.deepEqual(models.readIndex(REPO), { opus: index.opus, sonnet: index.sonnet });
  assert.deepEqual(models.syncRoleFiles(REPO, { check: true }), [], 'a role file whose model: differs from config/models.json fails here; run node bin/models.js sync');
});

// The newest id per family on the models page (ruling 15): the page text is the only input.
test('N1 newestOnPage: the newest exact opus and sonnet id on a page, and the ones it ignores', () => {
  const page = ['| claude-opus-5-6 | Opus |', '`claude-opus-5-5`', '[claude-opus-4-20250514](https://example.invalid/a)', 'claude-sonnet-5-6, claude-haiku-5-5 and claude-fable-5-2.'].join('\n');
  assert.deepEqual(models.newestOnPage(page), { opus: 'claude-opus-5-6', sonnet: 'claude-sonnet-5-6' });
  assert.equal(models.newestOnPage('claude-opus-5-9 claude-opus-5-10').opus, 'claude-opus-5-10', '5.10 beats 5.9');
  assert.equal(models.newestOnPage('claude-opus-5-12 claude-opus-6').opus, 'claude-opus-6', '6 beats 5.12');
  for (const text of ['`claude-opus-5-7`', '[claude-opus-5-7](https://example.invalid/x)', 'claude-opus-5-7[1m]', 'claude-opus-5-7, next', 'claude-opus-5-7.']) {
    assert.equal(models.newestOnPage(text).opus, 'claude-opus-5-7', `found in: ${text}`);
  }
  assert.deepEqual(models.newestOnPage('claude-opus-5-6'), { opus: 'claude-opus-5-6', sonnet: null }, 'no sonnet id gives null');
  assert.deepEqual(models.newestOnPage('claude-opus-5-6-preview claude-opus-5-6-20270101'), { opus: null, sonnet: null }, 'suffixed ids are ignored');
  assert.deepEqual(models.newestOnPage(''), { opus: null, sonnet: null });
});

// Round 1 (review item 10): a candidate is a whole id. No letter, digit, underscore or @ next to it, no decimal after it,
// and no leading zero in a number. A sentence-ending full stop and a backtick still count.
test('N1 newestOnPage: a candidate is a whole id, not a fragment of a longer token', () => {
  for (const text of ['claude-opus-5-7_preview', 'claude-opus-5-7Preview', 'claude-opus-5-7@20270101', 'claude-opus-5-7.5', 'claude-opus-05-7']) {
    assert.equal(models.newestOnPage(text).opus, null, `not an id: ${text}`);
  }
  assert.equal(models.newestOnPage('The newest is claude-opus-5-7.').opus, 'claude-opus-5-7', 'a sentence-ending full stop counts');
  assert.equal(models.newestOnPage('use `claude-opus-5-7` here').opus, 'claude-opus-5-7', 'an id in backticks counts');
});

// The newest CLI: { ok, current, newest, newer } on stdout; exit 2 when the index or the page cannot be read.
test('N2 newest CLI: newer lists a family only when the page id is newer than the index', () => {
  const run = (root, page) => {
    const r = spawnSync(process.execPath, [CLI, 'newest', '--page', page, '--root', root], { encoding: 'utf8' });
    return { status: r.status, report: JSON.parse(r.stdout) };
  };
  const pageFile = (text) => {
    const file = path.join(makeTempDir('fleet-models-page-'), 'page.md');
    fs.writeFileSync(file, text);
    return file;
  };
  const root = fixtureRoot({ opus: 'claude-opus-5-6', sonnet: 'claude-sonnet-5-6' });

  const same = run(root, pageFile('claude-opus-5-6 claude-sonnet-5-6 claude-haiku-6-1'));
  assert.equal(same.status, 0);
  assert.deepEqual(same.report, {
    ok: true,
    current: { opus: 'claude-opus-5-6', sonnet: 'claude-sonnet-5-6' },
    newest: { opus: 'claude-opus-5-6', sonnet: 'claude-sonnet-5-6' },
    newer: [],
  });

  const opusOnly = run(root, pageFile('claude-opus-5-7 claude-sonnet-5-6'));
  assert.deepEqual(opusOnly.report.newer, [{ family: 'opus', from: 'claude-opus-5-6', to: 'claude-opus-5-7' }]);

  const olderSonnet = run(root, pageFile('claude-opus-5-7 claude-sonnet-5-5 claude-sonnet-4-20250514'));
  assert.deepEqual(olderSonnet.report.newer.map((row) => row.family), ['opus'], 'an older sonnet is never listed');
  assert.equal(olderSonnet.report.newest.sonnet, 'claude-sonnet-5-5', 'the page still reports what it lists');

  const both = run(root, pageFile('claude-opus-5-7 claude-sonnet-5-7'));
  assert.deepEqual(both.report.newer.map((row) => row.family), ['opus', 'sonnet'], 'index order');

  const missing = run(root, path.join(makeTempDir('fleet-models-none-'), 'absent.md'));
  assert.equal(missing.status, 2);
  assert.equal(missing.report.ok, false);
  assert.match(missing.report.error, /cannot read .*absent\.md/);
});
