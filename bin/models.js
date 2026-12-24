'use strict';
// Fleet #477: the default model id per family (opus, sonnet) lives in config/models.json. Resolve-LaunchModel (bin/_common.ps1)
// reads it for a launch with no -Model. syncRoleFiles rewrites a role file's model: line when it holds an exact id, to the index's
// id for that id's family; it does not create or repair a line that is missing or not an exact id. tests/models.tests.js (M6) pins
// each of the five role files, whose frontmatter must mirror the index, to its family's id. Haiku is not here: its pin is $script:IcHaikuPin in bin/_common.ps1.
// Scripts only, no model turns (ADR 0004).

const fs = require('node:fs');
const path = require('node:path');

const FAMILIES = ['opus', 'sonnet'];
// A number is 0 or starts 1-9 (no leading zero), at most two digits.
const ID = /^claude-(opus|sonnet)-(0|[1-9]\d?)(?:-(0|[1-9]\d?))?$/;
// A candidate on a page: an id whole, with no letter, digit, _, - or @ next to it and no decimal (5-7.5) after it.
// A sentence-ending full stop and a backtick still count.
const CANDIDATE = /(?<![A-Za-z0-9_-])claude-(?:opus|sonnet)-(?:0|[1-9]\d?)(?:-(?:0|[1-9]\d?))?(?![A-Za-z0-9_@-]|\.\d)/g;
const FENCE = /^---\r?$/;
const MODEL_LINE = /^(model:[ \t]*)(\S+)([ \t]*\r?)$/;

// An exact id's family, major and minor (0 when the id has no minor), or null for anything else.
function parseModelId(id) {
  const match = typeof id === 'string' ? ID.exec(id) : null;
  if (!match) return null;
  return { family: match[1], major: Number(match[2]), minor: match[3] === undefined ? 0 : Number(match[3]) };
}

// Negative, zero or positive: the newer id is the greater (major, minor).
function compareModelIds(a, b) {
  const x = parseModelId(a);
  const y = parseModelId(b);
  if (!x || !y) throw new Error(`not an exact opus or sonnet id: ${x ? b : a}`);
  return x.major - y.major || x.minor - y.minor;
}

// The index, { opus, sonnet }. Throws, naming the problem, when the file is missing or not JSON, or a family's value is not an
// exact id of that family.
function readIndex(root) {
  const file = path.join(root, 'config', 'models.json');
  let text;
  try { text = fs.readFileSync(file, 'utf8'); } catch (error) { throw new Error(`cannot read ${file}: ${error.code || error.message}`); }
  let index;
  try { index = JSON.parse(text.charCodeAt(0) === 0xfeff ? text.slice(1) : text); } catch (error) { throw new Error(`${file} is not JSON: ${error.message}`); }
  const ids = {};
  for (const family of FAMILIES) {
    const id = index && typeof index === 'object' ? index[family] : undefined;
    const parsed = parseModelId(id);
    if (!parsed || parsed.family !== family) {
      throw new Error(`${file}: "${family}" must be an exact ${family} id (claude-${family}-<major>[-<minor>]), got ${JSON.stringify(id === undefined ? null : id)}`);
    }
    ids[family] = id;
  }
  return ids;
}

// The index of the frontmatter's model line (the block from the first --- line to the next one), or -1. Nothing outside it counts.
function frontmatterModelLine(lines) {
  if (!FENCE.test(lines[0])) return -1;
  const end = lines.findIndex((line, i) => i > 0 && FENCE.test(line));
  if (end < 0) return -1;
  for (let i = 1; i < end; i += 1) {
    const match = MODEL_LINE.exec(lines[i]);
    if (match && parseModelId(match[2])) return i;
  }
  return -1;
}

// Each agents/*.md whose frontmatter names an exact id off the index gets that one line rewritten. latin1 both ways keeps every
// other byte, the line endings and a missing final newline included. check: true reports the changes and writes nothing.
function syncRoleFiles(root, { check = false } = {}) {
  const index = readIndex(root);
  const dir = path.join(root, 'agents');
  const changed = [];
  for (const name of fs.readdirSync(dir).filter((entry) => entry.endsWith('.md')).sort()) {
    const file = path.join(dir, name);
    const lines = fs.readFileSync(file, 'latin1').split('\n');
    const at = frontmatterModelLine(lines);
    if (at < 0) continue;
    const match = MODEL_LINE.exec(lines[at]);
    const from = match[2];
    const to = index[parseModelId(from).family];
    if (from === to) continue;
    changed.push({ file: `agents/${name}`, from, to });
    if (check) continue;
    lines[at] = `${match[1]}${to}${match[3]}`;
    fs.writeFileSync(file, lines.join('\n'), 'latin1');
  }
  return changed;
}

// The newest exact id per family on a models page (ruling 15): a candidate is a maximal run of lowercase letters, digits and
// hyphens that starts with claude-, and parseModelId decides which candidates are ids. A family the page does not list is null.
function newestOnPage(text) {
  const newest = { opus: null, sonnet: null };
  // shortcut: only the newest id per family is tried, so a newest id that fails its probe hides a lower new release; upgrade to walking the newer ids in order if a release ever lands that this account cannot use.
  for (const id of String(text).match(CANDIDATE) || []) {
    const parsed = parseModelId(id);
    if (parsed && (!newest[parsed.family] || compareModelIds(id, newest[parsed.family]) > 0)) newest[parsed.family] = id;
  }
  return newest;
}

// The page's newest ids against the index. newer lists a family only when the page's id compares greater than the index's.
function newestReport(root, page) {
  if (!page) throw new Error('newest needs --page <file>');
  const index = readIndex(root);
  let text;
  try { text = fs.readFileSync(page, 'utf8'); } catch (error) { throw new Error(`cannot read ${page}: ${error.code || error.message}`); }
  const newest = newestOnPage(text);
  const newer = FAMILIES.filter((family) => newest[family] && compareModelIds(newest[family], index[family]) > 0)
    .map((family) => ({ family, from: index[family], to: newest[family] }));
  return { ok: true, current: index, newest, newer };
}

// node bin/models.js sync [--root <dir>] [--check]: { report, exitCode }. --check exits 1 when a role file is off the index.
// node bin/models.js newest --page <file> [--root <dir>]: newestReport; exit 2 when the index or the page cannot be read.
const FLAGS = { sync: ['root', 'check'], newest: ['page', 'root'] };

function cli(argv) {
  const [command, ...rest] = argv;
  if (!Object.prototype.hasOwnProperty.call(FLAGS, command)) throw new Error(`unknown command '${command}'; commands: ${Object.keys(FLAGS).join(', ')}`);
  const args = require('./work-state').parseArgs(rest, FLAGS[command]);
  const root = args.root ? path.resolve(args.root) : path.join(__dirname, '..');
  if (command === 'newest') return { report: newestReport(root, args.page), exitCode: 0 };
  const check = args.check !== undefined;
  const changed = syncRoleFiles(root, { check });
  return { report: { ok: true, changed }, exitCode: check && changed.length > 0 ? 1 : 0 };
}

if (require.main === module) {
  let outcome;
  try {
    outcome = cli(process.argv.slice(2));
  } catch (error) {
    outcome = { report: { ok: false, error: String(error.message || error).split('\n')[0] }, exitCode: 2 };
  }
  process.stdout.write(`${JSON.stringify(outcome.report)}\n`);
  process.exitCode = outcome.exitCode;
}

module.exports = { parseModelId, compareModelIds, readIndex, syncRoleFiles, newestOnPage, cli };
