'use strict';
// fleet #471 (one-pass triage): the repo's roster.json has no Principal row, and exactly one triage seat (ar-<tenant>,
// role arbiter) for each tenant file in tenants/. No other test reads the real roster, so this one does.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

// The problems in the fleet root at `root` (the repo, or a scratch copy of it); [] when the roster is right.
function rosterProblems(root) {
  const rows = JSON.parse(fs.readFileSync(path.join(root, 'roster.json'), 'utf8')).sessions || [];
  const problems = [];
  for (const row of rows) {
    if (row.role === 'principal') problems.push(`row ${row.name} has role principal`);
    if (String(row.name).startsWith('pe-')) problems.push(`row ${row.name} is a pe- session`);
  }
  const tenants = fs.readdirSync(path.join(root, 'tenants')).filter((file) => file.endsWith('.json')).map((file) => path.basename(file, '.json'));
  for (const tenant of tenants) {
    const seats = rows.filter((row) => row.name === `ar-${tenant}` && row.role === 'arbiter' && row.tenant === tenant);
    if (seats.length !== 1) problems.push(`tenant ${tenant} has ${seats.length} ar-${tenant} arbiter rows, want 1`);
  }
  return problems;
}

test('fleet #471: the repo roster has no Principal row and one ar- arbiter seat per tenant file', () => {
  assert.deepEqual(rosterProblems(path.join(__dirname, '..')), []);
});
