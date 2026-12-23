# #477 (ADR 0017 Amendment 2026-12-23): bin/model-canary.ps1 against a fixture: a bare origin whose master holds the index,
# bin/models.js and the role files; a fleet checkout cloned from it; a fake gh (logs argv, answers lists from JSON files,
# fails the calls named in fail.txt); a fake claude (answers --version, asserts and logs each probe, plays an answer per
# model and effort). The page is a file (-PageFile) except the cases that name a URL or a status. No network, no real gh.
# Red-tell: a newer id on the page with every probe passing -> one PR on fleet/model-<id> that changes the index and that
# family's role files and nothing else; any probe failing -> one issue and no branch; a dup on any PR state or an open
# issue -> duplicate and no probe runs; a page that cannot be fetched -> exit 0; a page that moved -> exit 2.
$ErrorActionPreference = 'Stop'
function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Write-Utf8 { param([string]$Path, [string]$Text) [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }
$sourceRoot = Split-Path -Parent $PSScriptRoot
$script = Join-Path $sourceRoot (Join-Path 'bin' 'model-canary.ps1')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('fleet-model-canary-test-' + [guid]::NewGuid().ToString('N'))

function G { param([string]$Dir)
  $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $out = & git -C $Dir @args 2>&1 } finally { $ErrorActionPreference = $eap }
  if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') in ${Dir}: $out" }
  (@($out | ForEach-Object { "$_" }) -join "`n").Trim()
}

# Fake gh: logs argv, copies any --body-file into bodies\<n>-<pr|issue>.txt, answers lists from prs.json and issues.json,
# and fails a call named in fail.txt: a line "<sub> <sub> [<needle>]" fails a call whose first two words are <sub> and
# whose argv contains <needle>.
$ghPs1 = @'
$d = $env:FAKE_DIR
$line = $args -join ' '
Add-Content -LiteralPath "$d\calls.log" -Value $line
$i = [array]::IndexOf($args, '--body-file')
if ($i -ge 0) {
  New-Item -ItemType Directory -Force "$d\bodies" | Out-Null
  $n = @(Get-ChildItem "$d\bodies").Count
  Copy-Item -LiteralPath $args[$i + 1] -Destination "$d\bodies\$n-$($args[0]).txt"
}
if (Test-Path "$d\fail.txt") {
  foreach ($rule in @(Get-Content "$d\fail.txt" | Where-Object { $_.Trim() })) {
    $w = @($rule.Trim() -split ' ', 3)
    if ("$($args[0]) $($args[1])" -eq "$($w[0]) $($w[1])" -and ($w.Count -lt 3 -or $line.Contains($w[2]))) { [Console]::Error.WriteLine("fake gh: $($w[0]) $($w[1]) failed"); exit 1 }
  }
}
if ($args[1] -eq 'list') { $f = "$d\$($args[0])s.json"; if (Test-Path $f) { Get-Content $f -Raw } else { '[]' }; exit 0 }
"https://example.invalid/$($args[0])/1"
exit 0
'@

# Fake claude: answers --version; for a probe, asserts the probe's flags, the prompt on stdin and an empty cwd, logs the
# probe to claude-calls.log, and plays answer-<model>-<effort>.txt (exit-<model>-<effort>.txt gives its exit code).
# hang.txt makes every probe hang past -ProbeTimeoutSec.
$claudeJs = @'
const fs = require('node:fs'), d = process.env.FAKE_DIR, a = process.argv.slice(2);
if (a[0] === '--version') { process.stdout.write('2.1.312 (Claude Code)\n'); }
else {
  const flag = (name) => a[a.indexOf(name) + 1];
  const model = flag('--model');
  const effort = a.includes('--effort') ? flag('--effort') : 'none';
  const bad = [];
  for (const f of ['-p', '--strict-mcp-config', '--no-session-persistence']) if (!a.includes(f)) bad.push('missing ' + f);
  if (flag('--setting-sources') !== 'project') bad.push('setting-sources is not project');
  if (flag('--output-format') !== 'json') bad.push('output-format is not json');
  if (flag('--max-budget-usd') !== '1') bad.push('max-budget-usd is not 1');
  let stdin = ''; try { stdin = fs.readFileSync(0, 'utf8'); } catch (e) { bad.push('no stdin'); }
  if (stdin !== 'Reply with the single word ok.') bad.push('prompt is not the probe prompt');
  const entries = fs.readdirSync(process.cwd()).length;
  if (entries) bad.push(`cwd holds ${entries} entries`);
  fs.appendFileSync(`${d}/claude-calls.log`, JSON.stringify({ model, effort, argv: a, cwdEntries: entries }) + '\n');
  if (bad.length) { fs.appendFileSync(`${d}/assert-fail.log`, bad.join('; ') + '\n'); process.exitCode = 3; }
  else if (fs.existsSync(`${d}/hang.txt`)) setTimeout(() => {}, 60000);
  else if (!fs.existsSync(`${d}/answer-${model}-${effort}.txt`)) { process.stderr.write(`no answer for ${model} ${effort}\n`); process.exitCode = 4; }
  else {
    process.stdout.write(fs.readFileSync(`${d}/answer-${model}-${effort}.txt`, 'utf8'));
    const code = `${d}/exit-${model}-${effort}.txt`;
    if (fs.existsSync(code)) process.exitCode = Number(fs.readFileSync(code, 'utf8'));
  }
}
'@

# The role files the fixture commits, shaped as the real ones: model: and effort: in the frontmatter.
$roleFiles = [ordered]@{
  'arbiter.md' = @('claude-opus-5-6', 'xhigh')
  'code-reviewer.md' = @('claude-sonnet-5-6', 'xhigh')
  'ic.md' = @('claude-haiku-5-5', 'xhigh')
  'principal.md' = @('claude-sonnet-5-6', 'high')
  'project-lead.md' = @('claude-sonnet-5-6', 'high')
  'qa-reviewer.md' = @('claude-sonnet-5-6', 'xhigh')
  'researcher.md' = @('claude-haiku-5-5', 'low')
}

function New-Fixture { param([string]$Name, [string]$Page = 'claude-opus-5-7 claude-sonnet-5-6 claude-haiku-6-1')
  $root = Join-Path $testRoot $Name
  $origin = Join-Path $root 'origin.git'; $fleet = Join-Path $root 'fleet'; $fake = Join-Path $root 'fake'
  foreach ($d in "$fleet\config", "$fleet\bin", "$fleet\agents", $fake) { [IO.Directory]::CreateDirectory($d) | Out-Null }
  G $root init --quiet --bare $origin
  G $fleet init --quiet; G $fleet config user.email 'f@example.invalid'; G $fleet config user.name f; G $fleet checkout --quiet -b master
  # the index as the repo holds it: one space after each colon, which the canary's exact replacement relies on
  Write-Utf8 "$fleet\config\models.json" "{`n  `"`$comment`": `"fixture`",`n  `"opus`": `"claude-opus-5-6`",`n  `"sonnet`": `"claude-sonnet-5-6`"`n}`n"
  Copy-Item "$sourceRoot\bin\models.js", "$sourceRoot\bin\work-state.js" "$fleet\bin"
  foreach ($name in $roleFiles.Keys) {
    $m = $roleFiles[$name]
    Write-Utf8 "$fleet\agents\$name" "---`nname: $([IO.Path]::GetFileNameWithoutExtension($name))`ndescription: fixture role`nmodel: $($m[0])`neffort: $($m[1])`npermissionMode: auto`n---`nBody.`n"
  }
  G $fleet add -A; G $fleet commit --quiet -m seed --no-gpg-sign
  G $fleet remote add origin $origin; G $fleet push --quiet origin master
  Write-Utf8 "$fake\gh.ps1" $ghPs1
  Write-Utf8 "$fake\claude.js" $claudeJs
  Write-Utf8 "$fake\claude.cmd" "@node `"$fake\claude.js`" %*`r`n"
  Write-Utf8 "$fake\page.md" $Page
  [pscustomobject]@{ root = $root; fleet = $fleet; origin = $origin; fake = $fake }
}

# One probe answer: the CLI's result line (-Fail: is_error true, exit 1, no modelUsage; -Keyed: the modelUsage key),
# or -Text as the whole stdout.
function Set-Answer { param($F, [string]$Model, [string]$Effort, [switch]$Fail, [string]$Keyed = $Model, [string]$Text = '')
  $key = "$($F.fake)\answer-$Model-$Effort.txt"
  if ($Text) { Write-Utf8 $key $Text; return }
  if ($Fail) {
    $obj = [ordered]@{ type = 'result'; subtype = 'error_during_execution'; is_error = $true; result = 'There was an error: model not found.'; total_cost_usd = 0 }
    Write-Utf8 "$($F.fake)\exit-$Model-$Effort.txt" '1'
  } else {
    $mu = [ordered]@{}; $mu[$Keyed] = [ordered]@{ inputTokens = 4; outputTokens = 2 }
    $obj = [ordered]@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'ok'; total_cost_usd = 0.02; modelUsage = $mu }
  }
  Write-Utf8 $key (($obj | ConvertTo-Json -Compress -Depth 5) + "`n")
}

# Runs the canary against a fixture, with the fixture's page.md unless the extra arguments name a URL or a status.
function Run { param($F, [switch]$DryRun, [string[]]$Extra = @(), [int]$Timeout = 60)
  $env:FAKE_DIR = $F.fake
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-FleetHome', $F.fleet, '-GhExe', "$($F.fake)\gh.ps1", '-ClaudeExe', "$($F.fake)\claude.cmd", '-ProbeTimeoutSec', "$Timeout")
  if (-not ($Extra -contains '-PageUrl' -or $Extra -contains '-PageStatus')) { $a += @('-PageFile', "$($F.fake)\page.md") }
  if ($DryRun) { $a += '-DryRun' }
  $a += $Extra
  $out = & powershell @a | Out-String
  $code = $LASTEXITCODE
  $r = ($out.Trim() -split "`n")[-1] | ConvertFrom-Json
  $r | Add-Member -NotePropertyName exit -NotePropertyValue $code
  $r
}
function Calls { param($F) if (Test-Path "$($F.fake)\calls.log") { Get-Content "$($F.fake)\calls.log" -Raw } else { '' } }
function Claude-Calls { param($F) if (Test-Path "$($F.fake)\claude-calls.log") { @(Get-Content "$($F.fake)\claude-calls.log" | ForEach-Object { ConvertFrom-Json $_ }) } else { @() } }
function Body-Of { param($F, [string]$Kind) (@(Get-ChildItem -LiteralPath "$($F.fake)\bodies" -Filter "*-$Kind.txt" -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 })) -join "`n" }
function Branches { param($F) G $F.origin branch --list 'fleet/*' }
function Files-On { param($F, [string]$Branch) (G $F.origin diff --name-only master $Branch) -split "`n" | Sort-Object }
function Assert-Fake-Happy { param($F, [string]$Where) if (Test-Path "$($F.fake)\assert-fail.log") { throw "$Where : the fake claude's assertions failed: $(Get-Content "$($F.fake)\assert-fail.log" -Raw)" } }
function Family { param($R, [string]$Name) @($R.families | Where-Object { $_.family -eq $Name }) }
function No-Claude { param($F, [string]$Where) Assert-True (@(Claude-Calls $F).Count -eq 0) "$Where : claude must not be called" }
function No-Gh-Write { param($F, [string]$Where) Assert-True ((Calls $F) -notmatch ' create') "$Where : no gh write" }

try {
  # current: the page lists the index's ids; no probe, no gh call
  $f = New-Fixture 'current' -Page 'claude-opus-5-6 claude-sonnet-5-6 claude-haiku-6-1'
  $r = Run $f
  Assert-True ($r.outcome -eq 'current' -and $r.exit -eq 0 -and @($r.families).Count -eq 0) "current: got $($r.outcome) exit $($r.exit)"
  No-Claude $f 'current'
  Assert-True (-not (Test-Path "$($f.fake)\calls.log")) 'current: no gh call at all'

  # opus-pass: one probe at xhigh, one PR that changes the index and arbiter.md and nothing else
  $f = New-Fixture 'opus-pass' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "opus-pass: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-Fake-Happy $f 'opus-pass'
  $fam = (Family $r 'opus')[0]
  Assert-True (@($r.families).Count -eq 1 -and $fam.from -eq 'claude-opus-5-6' -and $fam.to -eq 'claude-opus-5-7') "opus-pass: one opus family 5-6 to 5-7, got $(@($r.families).Count)"
  Assert-True ($fam.pr -eq 'https://example.invalid/pr/1') "opus-pass: PR url $($fam.pr)"
  $cc = @(Claude-Calls $f)
  Assert-True ($cc.Count -eq 1 -and $cc[0].model -eq 'claude-opus-5-7' -and $cc[0].effort -eq 'xhigh') "opus-pass: one probe at xhigh, got $($cc.Count)"
  Assert-True ((Files-On $f 'fleet/model-claude-opus-5-7') -join ',' -eq 'agents/arbiter.md,config/models.json') "opus-pass: the commit changes exactly config/models.json and agents/arbiter.md, got $((Files-On $f 'fleet/model-claude-opus-5-7') -join ',')"
  Assert-True ((G $f.origin show 'fleet/model-claude-opus-5-7:config/models.json') -match '"opus": "claude-opus-5-7"') 'opus-pass: the index names 5-7'
  Assert-True ((G $f.origin show 'fleet/model-claude-opus-5-7:config/models.json') -match '"sonnet": "claude-sonnet-5-6"') 'opus-pass: the index sonnet id is unchanged'
  Assert-True ((G $f.origin show 'fleet/model-claude-opus-5-7:agents/arbiter.md') -match '(?m)^model: claude-opus-5-7\r?$') 'opus-pass: arbiter.md names 5-7'
  Assert-True ((G $f.origin log -1 --format=%s 'fleet/model-claude-opus-5-7') -eq 'models: move opus to claude-opus-5-7 (canary probe passed)') 'opus-pass: the commit title'
  $body = Body-Of $f 'pr'
  Assert-True ($body.Contains('Fleet #477 model canary: claude-opus-5-7 is listed on https://platform.claude.com/docs/en/about-claude/models/overview.md and is newer than the fleet''s opus default claude-opus-5-6.')) 'opus-pass: the PR body opens with the canary paragraph'
  Assert-True ($body.Contains('2.1.312 (Claude Code)')) 'opus-pass: the PR body names the CLI version'
  Assert-True ($body.Contains('| effort | result | reported model | cost |') -and $body.Contains('| xhigh | pass | claude-opus-5-7 | $0.02 |')) 'opus-pass: the PR body has the probe table'
  Assert-True ($body.Contains('This pull request changes `config/models.json` and the `model:` line of: agents/arbiter.md. Nothing else.')) 'opus-pass: the PR body names the files'
  Assert-True ($body.Contains('On merge: those roles launch on claude-opus-5-7. A running session moves at its next relaunch or rotation.')) 'opus-pass: the PR body says when it takes effect'
  Assert-True ($body.Contains('Not checked: what claude-opus-5-7 costs per unit of work, or how well it does a role''s work. The probe proves only that the id answers on this account at these efforts.')) 'opus-pass: the PR body says what was not checked'
  Assert-True ($body.Contains('Rollback: revert this pull request. To decline: close it. The canary proposes an id once and will not open this again.')) 'opus-pass: the PR body says how to roll back and decline'
  Assert-True ((Calls $f) -match 'pr create' -and (Calls $f) -notmatch 'issue create') 'opus-pass: one PR, no issue'
  Assert-True ((Branches $f) -match 'fleet/model-claude-opus-5-7') 'opus-pass: the branch is on the origin'
  Assert-True ((G $f.fleet status --porcelain) -eq '') 'opus-pass: the checkout stays untouched'
  Assert-True ((G $f.fleet worktree list) -notmatch 'fleet-model-pr') 'opus-pass: the temp worktree is gone'
  Assert-True ((G $f.fleet branch --list 'fleet/*') -eq '') 'opus-pass: no local fleet/ branch is left behind'

  # both-pass: two PRs, each from master: the sonnet PR changes the index and the four sonnet role files only
  $f = New-Fixture 'both-pass' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened,pr-opened' -and $r.exit -eq 0) "both-pass: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-Fake-Happy $f 'both-pass'
  Assert-True ((Files-On $f 'fleet/model-claude-opus-5-7') -join ',' -eq 'agents/arbiter.md,config/models.json') 'both-pass: the opus PR changes arbiter.md and the index'
  Assert-True ((Files-On $f 'fleet/model-claude-sonnet-5-7') -join ',' -eq 'agents/code-reviewer.md,agents/principal.md,agents/project-lead.md,agents/qa-reviewer.md,config/models.json') "both-pass: the sonnet PR changes the four sonnet role files and the index, got $((Files-On $f 'fleet/model-claude-sonnet-5-7') -join ',')"
  Assert-True ((G $f.origin rev-list --count 'master..fleet/model-claude-sonnet-5-7') -eq '1') 'both-pass: the sonnet branch starts from master, one commit'
  Assert-True ((G $f.origin show 'fleet/model-claude-sonnet-5-7:agents/code-reviewer.md') -match '(?m)^model: claude-sonnet-5-7\r?$') 'both-pass: the sonnet role files name 5-7'
  Assert-True (@(Claude-Calls $f | Where-Object { $_.model -eq 'claude-sonnet-5-7' }).Count -eq 2) 'both-pass: sonnet is probed at high and xhigh'

  # opus-fail: one probe answers is_error: no branch, no PR, one issue naming the id, exit 0
  $f = New-Fixture 'opus-fail' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Fail
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "opus-fail: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-Fake-Happy $f 'opus-fail'
  Assert-True ((Branches $f) -eq '') 'opus-fail: no branch on the origin'
  Assert-True ((Calls $f) -match 'issue create --title model-canary: claude-opus-5-7 failed the probe') 'opus-fail: one issue titled for the id'
  Assert-True ((Calls $f) -notmatch 'pr create') 'opus-fail: no PR'
  $ib = Body-Of $f 'issue'
  Assert-True ($ib.Contains('is_error is true') -and $ib.Contains('There was an error: model not found.')) 'opus-fail: the issue body carries the why and the result text'
  Assert-True ($ib.Contains('| xhigh | fail | none | $0 |')) 'opus-fail: the issue body carries the probe table'
  Assert-True ($ib.Contains('No branch and no pull request')) 'opus-fail: the issue body says nothing moved'
  Assert-True ((Family $r 'opus')[0].issue -eq 'https://example.invalid/issue/1') 'opus-fail: the issue URL is reported'

  # one-effort-fails: sonnet passes at high and fails at xhigh: an issue, no PR
  $f = New-Fixture 'one-effort-fails' -Page 'claude-opus-5-6 claude-sonnet-5-7'
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh -Fail
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0 -and (Branches $f) -eq '' -and ((Calls $f) -notmatch 'pr create')) "one-effort-fails: got $($r.outcome) exit $($r.exit)"
  $ib = Body-Of $f 'issue'
  Assert-True ($ib.Contains('| high | pass |') -and $ib.Contains('| xhigh | fail |')) 'one-effort-fails: the table has both efforts'

  # wrong-model: the probe succeeds but its modelUsage is keyed by the old id: a fail
  $f = New-Fixture 'wrong-model' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Keyed claude-opus-5-6
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "wrong-model: got $($r.outcome)"
  Assert-True ((Family $r 'opus')[0].probes[0].why -eq 'modelUsage keyed by claude-opus-5-6, not claude-opus-5-7') "wrong-model: the why names the key, got '$((Family $r 'opus')[0].probes[0].why)'"
  Assert-True ((Branches $f) -eq '') 'wrong-model: no branch'

  # no-json: the probe prints no JSON line: a fail
  $f = New-Fixture 'no-json' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text "Usage: claude [options] [prompt]`n"
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "no-json: got $($r.outcome)"
  Assert-True ((Family $r 'opus')[0].probes[0].why -match 'no JSON line on stdout') "no-json: the why says so, got '$((Family $r 'opus')[0].probes[0].why)'"

  # timeout: the fake claude hangs past -ProbeTimeoutSec 2: a fail, and the run still ends
  $f = New-Fixture 'timeout' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\hang.txt" 'x'
  $r = Run $f -Timeout 2
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "timeout: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Family $r 'opus')[0].probes[0].why -eq 'timed out after 2s') "timeout: the why says so, got '$((Family $r 'opus')[0].probes[0].why)'"

  # both-mixed: opus passes, sonnet fails: one PR and one issue
  $f = New-Fixture 'both-mixed' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high -Fail
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened,issue-filed' -and $r.exit -eq 0) "both-mixed: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Calls $f) -match 'pr create' -and (Calls $f) -match 'issue create') 'both-mixed: one PR and one issue'
  Assert-True ((Branches $f) -match 'fleet/model-claude-opus-5-7' -and (Branches $f) -notmatch 'sonnet') 'both-mixed: only the opus branch is pushed'

  # duplicates: an open, closed or merged PR on the branch, or an open issue naming the id, means no probe runs
  foreach ($case in @(
      @{ name = 'dup-open-pr'; prs = '[{"number":7,"state":"OPEN"}]'; detail = 'PR #7 on fleet/model-claude-opus-5-7 is OPEN' }
      @{ name = 'dup-closed-pr'; prs = '[{"number":7,"state":"CLOSED"}]'; detail = 'PR #7 on fleet/model-claude-opus-5-7 is CLOSED' }
      @{ name = 'dup-merged-pr'; prs = '[{"number":7,"state":"MERGED"}]'; detail = 'PR #7 on fleet/model-claude-opus-5-7 is MERGED' }
      @{ name = 'dup-issue'; issues = '[{"number":8,"title":"model-canary: claude-opus-5-7 failed the probe"}]'; detail = 'open issue #8 names model-canary and claude-opus-5-7' })) {
    $f = New-Fixture $case.name -Page 'claude-opus-5-7 claude-sonnet-5-6'
    if ($case.prs) { Write-Utf8 "$($f.fake)\prs.json" $case.prs }
    if ($case.issues) { Write-Utf8 "$($f.fake)\issues.json" $case.issues }
    $r = Run $f
    Assert-True ($r.outcome -eq 'duplicate' -and $r.exit -eq 0) "$($case.name): got $($r.outcome) exit $($r.exit)"
    Assert-True ((Family $r 'opus')[0].detail -eq $case.detail) "$($case.name): detail '$((Family $r 'opus')[0].detail)'"
    No-Claude $f $case.name
    No-Gh-Write $f $case.name
  }
  $f = New-Fixture 'other-issue' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\issues.json" '[{"number":9,"title":"model-canary: claude-opus-5-6 failed the probe"}]'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "other-issue: an issue for another id blocks nothing, got $($r.outcome)"
  Assert-True ((Calls $f) -match 'issue list --state open --search model-canary claude-opus-5-7 in:title') 'other-issue: the issue search names the id'

  # dry runs: probes run, nothing is pushed or written to gh
  $f = New-Fixture 'dry-pass' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f -DryRun
  Assert-True ($r.outcome -eq 'dry-run:would-open-pr' -and $r.exit -eq 0 -and $r.dryRun) "dry-pass: got $($r.outcome) exit $($r.exit)"
  Assert-True (@(Claude-Calls $f).Count -eq 1) 'dry-pass: the probe ran'
  Assert-True ((Branches $f) -eq '') 'dry-pass: nothing pushed'
  No-Gh-Write $f 'dry-pass'
  $f = New-Fixture 'dry-fail' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Fail
  $r = Run $f -DryRun
  Assert-True ($r.outcome -eq 'dry-run:would-file-issue' -and $r.exit -eq 0) "dry-fail: got $($r.outcome) exit $($r.exit)"
  No-Gh-Write $f 'dry-fail'

  # older-and-dated: only older ids, a dated id and a newer haiku: current
  $f = New-Fixture 'older-and-dated' -Page 'claude-opus-5-5 claude-opus-4-20250514 claude-sonnet-5-5 claude-haiku-6-1'
  $r = Run $f
  Assert-True ($r.outcome -eq 'current' -and $r.exit -eq 0) "older-and-dated: got $($r.outcome) exit $($r.exit)"
  No-Claude $f 'older-and-dated'
  Assert-True (-not (Test-Path "$($f.fake)\calls.log")) 'older-and-dated: no gh call'

  # the page: unreachable is logged and exits 0; a 5xx is the same; a 4xx or a moved page exits 2
  $f = New-Fixture 'page-unreadable'
  $r = Run $f -Extra @('-PageUrl', 'http://127.0.0.1:9/')
  Assert-True ($r.outcome -eq 'page-unreadable' -and $r.exit -eq 0) "page-unreadable: got $($r.outcome) exit $($r.exit)"
  No-Claude $f 'page-unreadable'
  $f = New-Fixture 'page-5xx'
  $r = Run $f -Extra @('-PageStatus', '503')
  Assert-True ($r.outcome -eq 'page-unreadable' -and $r.exit -eq 0) "page-5xx: got $($r.outcome) exit $($r.exit)"
  $f = New-Fixture 'page-4xx'
  $r = Run $f -Extra @('-PageStatus', '404')
  Assert-True ($r.outcome -eq 'page-changed' -and $r.exit -eq 2) "page-4xx: got $($r.outcome) exit $($r.exit)"
  $f = New-Fixture 'page-no-family' -Page 'claude-opus-5-7'
  $r = Run $f
  Assert-True ($r.outcome -eq 'page-changed' -and $r.exit -eq 2) "page-no-family: got $($r.outcome) exit $($r.exit)"
  No-Claude $f 'page-no-family'

  # index-unreadable: the checkout's index is not JSON
  $f = New-Fixture 'index-unreadable'
  Write-Utf8 "$($f.fleet)\config\models.json" 'not json'
  $r = Run $f
  Assert-True ($r.outcome -eq 'index-unreadable' -and $r.exit -eq 2 -and $r.detail -match 'models\.json') "index-unreadable: got $($r.outcome) exit $($r.exit) '$($r.detail)'"

  # gh-failed: a failed pr list on opus; sonnet is still tried and its PR opens
  $f = New-Fixture 'gh-list-fails' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  Write-Utf8 "$($f.fake)\fail.txt" 'pr list claude-opus-5-7'
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'gh-failed,pr-opened' -and $r.exit -eq 2) "gh-list-fails: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Family $r 'opus')[0].detail -match 'gh pr list failed') 'gh-list-fails: the opus detail names the failed list'
  Assert-True (@(Claude-Calls $f | Where-Object { $_.model -eq 'claude-opus-5-7' }).Count -eq 0) 'gh-list-fails: no opus probe ran'
  Assert-True ((Branches $f) -match 'fleet/model-claude-sonnet-5-7') 'gh-list-fails: the sonnet branch is on the origin'

  # push-fails: the origin refuses the opus ref (pre-receive); sonnet is still tried and its PR opens
  $f = New-Fixture 'push-fails' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  $hook = @'
#!/bin/sh
while read old new ref; do
  case "$ref" in *claude-opus-5-7*) echo "fixture refuses $ref" >&2; exit 1;; esac
done
exit 0
'@
  Write-Utf8 "$($f.origin)\hooks\pre-receive" ($hook -replace "`r`n", "`n")
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'push-failed,pr-opened' -and $r.exit -eq 2) "push-fails: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-True ((Branches $f) -notmatch 'claude-opus-5-7') 'push-fails: no opus branch on the origin'
  Assert-True ((Calls $f) -notmatch 'pr create --base master --head fleet/model-claude-opus-5-7') 'push-fails: no opus PR'

  # pr-create-fails: the opus PR fails; its pushed branch is deleted; sonnet still opens
  $f = New-Fixture 'pr-create-fails' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  Write-Utf8 "$($f.fake)\fail.txt" 'pr create claude-opus-5-7'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-failed,pr-opened' -and $r.exit -eq 2) "pr-create-fails: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Branches $f) -notmatch 'claude-opus-5-7') 'pr-create-fails: the pushed opus branch is gone from the origin'
  Assert-True ((Branches $f) -match 'fleet/model-claude-sonnet-5-7') 'pr-create-fails: the sonnet branch stays'

  # issue-create-fails: the opus issue fails; sonnet still opens its PR
  $f = New-Fixture 'issue-create-fails' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  Write-Utf8 "$($f.fake)\fail.txt" 'issue create claude-opus-5-7'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Fail
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-failed,pr-opened' -and $r.exit -eq 2) "issue-create-fails: got $($r.outcome) exit $($r.exit)"

  # stale-branch: the origin holds fleet/model-claude-opus-5-7 with no PR: it is replaced by one commit on master
  $f = New-Fixture 'stale-branch' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  G $f.fleet push --quiet origin master:refs/heads/fleet/model-claude-opus-5-7
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "stale-branch: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-True ((G $f.origin rev-list --count 'master..fleet/model-claude-opus-5-7') -eq '1') 'stale-branch: the replacement starts from master'
  Assert-True ((Files-On $f 'fleet/model-claude-opus-5-7') -join ',' -eq 'agents/arbiter.md,config/models.json') 'stale-branch: the replacement changes the two files'

  # efforts: the opus probes are the role file's xhigh and each valid tenant roleEffort (an invalid one is skipped)
  $f = New-Fixture 'efforts' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  [IO.Directory]::CreateDirectory("$($f.fleet)\tenants") | Out-Null
  Write-Utf8 "$($f.fleet)\tenants\a.json" '{"roleEffort":{"arbiter":"max"}}'
  Write-Utf8 "$($f.fleet)\tenants\b.json" '{"roleEffort":{"arbiter":"turbo"}}'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  Set-Answer $f -Model claude-opus-5-7 -Effort max
  $r = Run $f -DryRun
  Assert-True ($r.outcome -eq 'dry-run:would-open-pr' -and $r.exit -eq 0) "efforts: got $($r.outcome) exit $($r.exit)"
  Assert-True ((@(Family $r 'opus')[0].probes | ForEach-Object { $_.effort }) -join ',' -eq 'xhigh,max') "efforts: the opus probes are xhigh and max, got $((@(Family $r 'opus')[0].probes | ForEach-Object { $_.effort }) -join ',')"
  Assert-True (@(Claude-Calls $f).Count -eq 2) 'efforts: two probes'

  # drift-stray: a sonnet role file off the index on master: an opus bump's sync would rewrite it too, so the commit is refused
  $f = New-Fixture 'drift-stray' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  $principal = Get-Content "$($f.fleet)\agents\principal.md" -Raw
  Write-Utf8 "$($f.fleet)\agents\principal.md" ($principal -replace 'model: claude-sonnet-5-6', 'model: claude-sonnet-5-5')
  G $f.fleet commit --quiet -am 'drift' --no-gpg-sign; G $f.fleet push --quiet origin master
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'edit-failed' -and $r.exit -eq 2) "drift-stray: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Family $r 'opus')[0].detail -match 'agents/principal\.md') "drift-stray: the detail names the stray file, got '$((Family $r 'opus')[0].detail)'"
  Assert-True ((Branches $f) -eq '' -and (Calls $f) -notmatch 'pr create') 'drift-stray: no branch and no PR'

  # the wrapper: a failing model canary pages with kind model-canary, the model title and its own log; a clean run does not
  $w = Join-Path $testRoot 'wrapper'
  [IO.Directory]::CreateDirectory("$w\bin") | Out-Null
  Copy-Item "$sourceRoot\bin\run-cli-canary.ps1", "$sourceRoot\bin\_common.ps1" "$w\bin"
  function Run-Wrapper { param([string[]]$CanaryArgs)
    $quoted = (@($CanaryArgs | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" })) -join ','
    $cmd = "& '$w\bin\run-cli-canary.ps1' -NoToast -Canary '$script' -Name model-canary -Title 'Fleet model canary failed' -Stays 'The fleet stays on its current models until it runs clean.' -CanaryArgs $quoted; exit `$LASTEXITCODE"
    & powershell -NoProfile -ExecutionPolicy Bypass -Command $cmd | Out-Null
    $LASTEXITCODE
  }
  $f = New-Fixture 'wrapper-page' -Page 'claude-opus-5-7'
  $code = Run-Wrapper @('-FleetHome', $f.fleet, '-PageFile', "$($f.fake)\page.md", '-GhExe', "$($f.fake)\gh.ps1", '-ClaudeExe', "$($f.fake)\claude.cmd")
  Assert-True ($code -eq 2) "wrapper: a page that moved exits 2, got $code"
  $pages = Get-Content "$w\state\pages\pages.jsonl" -Raw
  Assert-True ($pages -match '"kind":"model-canary"' -and $pages -match 'Fleet model canary failed' -and $pages -match '"priority":"high"' -and $pages -match 'page-changed') 'wrapper: a non-zero run pages at high with the kind, the title and the outcome'
  Assert-True ((Get-Content "$w\state\model-canary\model-canary.log" -Raw) -match 'page-changed') 'wrapper: the log is state/model-canary/model-canary.log'
  Remove-Item "$w\state\pages\pages.jsonl"
  Write-Utf8 "$($f.fake)\page.md" 'claude-opus-5-6 claude-sonnet-5-6'
  $code = Run-Wrapper @('-FleetHome', $f.fleet, '-PageFile', "$($f.fake)\page.md", '-GhExe', "$($f.fake)\gh.ps1", '-ClaudeExe', "$($f.fake)\claude.cmd")
  Assert-True ($code -eq 0 -and -not (Test-Path "$w\state\pages\pages.jsonl")) "wrapper: a clean run exits 0 and does not page, got $code"
} finally {
  Remove-Item Env:\FAKE_DIR -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output 'model-canary tests passed'
