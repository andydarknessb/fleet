# #477 (ADR 0017 Amendment 2026-12-23): bin/model-canary.ps1 against a fixture: a bare origin whose master holds the index,
# bin/models.js and the role files; a fleet checkout cloned from it; a fake gh (logs argv and the working directory of each
# call, answers PR lists by state from JSON files, fails the calls named in fail.txt); a fake claude (answers --version,
# asserts and logs each probe, plays an answer per model and effort). Every run starts the canary from the temp folder, not
# the checkout. The page is a file (-PageFile) except the cases that name a URL or a status. No network, no real gh.
# Red-tell: a newer id on the page with every probe passing -> one PR on fleet/model-<id> that changes the index and that
# family's role files and nothing else; any probe failing -> one issue and no branch; a PR on the head in any state, or an open
# issue of the canary's own naming the id -> duplicate and no probe runs; a page that cannot be fetched -> exit 0; a page that
# moved -> exit 2.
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

# Fake gh: logs argv and the working directory of each call, copies any --body-file into bodies\<n>-<pr|issue>.txt, and fails a
# call named in fail.txt: a line "<sub> <sub> [<needle>]" fails a call whose first two words are <sub> and whose argv contains
# <needle>. A PR list answers only the state it asks for: --state all answers prs.json (the second such call answers
# prs-later.json when it exists), --state open answers prs-open.json, and any other list answers nothing.
$ghPs1 = @'
$d = $env:FAKE_DIR
$line = $args -join ' '
Add-Content -LiteralPath "$d\calls.log" -Value $line
Add-Content -LiteralPath "$d\gh-cwd.log" -Value (Get-Location).Path
$i = [array]::IndexOf($args, '--body-file')
if ($i -ge 0) {
  New-Item -ItemType Directory -Force "$d\bodies" | Out-Null
  $n = @(Get-ChildItem "$d\bodies").Count
  Copy-Item -LiteralPath $args[$i + 1] -Destination "$d\bodies\$n-$($args[0]).txt"
}
if (Test-Path "$d\fail.txt") {
  foreach ($rule in @(Get-Content "$d\fail.txt" | Where-Object { $_.Trim() })) {
    $w = @($rule.Trim() -split ' ', 3)
    if ("$($args[0]) $($args[1])" -eq "$($w[0]) $($w[1])" -and ($w.Count -lt 3 -or $line.Contains($w[2]))) { if (Test-Path "$d\fail-message.txt") { [Console]::Error.Write((Get-Content "$d\fail-message.txt" -Raw)) } else { [Console]::Error.WriteLine("fake gh: $($w[0]) $($w[1]) failed") }; exit 1 }
  }
}
if ($args[0] -eq 'pr' -and $args[1] -eq 'list') {
  $si = [array]::IndexOf($args, '--state')
  $state = if ($si -ge 0) { "$($args[$si + 1])" } else { '' }
  $file = "$d\nothing.json"
  if ($state -eq 'open') { $file = "$d\prs-open.json" }
  if ($state -eq 'all') {
    $n = 0; if (Test-Path "$d\pr-all-count.txt") { $n = [int](Get-Content "$d\pr-all-count.txt" -Raw) }
    $n++; Set-Content -LiteralPath "$d\pr-all-count.txt" -Value $n
    # fail-all-call.txt names the Nth --state all list to fail (the re-check before a stale delete is the second, review round 3 item 2)
    if ((Test-Path "$d\fail-all-call.txt") -and ((Get-Content "$d\fail-all-call.txt" -Raw).Trim() -eq "$n")) { [Console]::Error.Write("fake gh: pr list (all #$n) failed"); exit 1 }
    $file = if ($n -gt 1 -and (Test-Path "$d\prs-later.json")) { "$d\prs-later.json" } else { "$d\prs.json" }
  }
  # pr-raw-<state>.txt answers that list verbatim (empty or not JSON: the canary must fail safe, review round 2 item 2)
  if (Test-Path "$d\pr-raw-$state.txt") { Get-Content "$d\pr-raw-$state.txt" -Raw; exit 0 }
  if (Test-Path $file) { Get-Content $file -Raw } else { '[]' }
  exit 0
}
if ($args[1] -eq 'list' -and (Test-Path "$d\issue-raw.txt")) { Get-Content "$d\issue-raw.txt" -Raw; exit 0 }
if ($args[1] -eq 'list') { $f = "$d\$($args[0])s.json"; if (Test-Path $f) { Get-Content $f -Raw } else { '[]' }; exit 0 }
"https://example.invalid/$($args[0])/1"
exit 0
'@

# Fake claude: answers --version; for a probe, asserts the probe's flags, the prompt on stdin, an empty cwd that is not the
# checkout, logs the probe to claude-calls.log, writes stderr-<model>-<effort>.txt to stderr, and plays answer-<model>-<effort>.txt
# (exit-<model>-<effort>.txt gives its exit code). hang.txt makes every probe hang past -ProbeTimeoutSec after printing its answer
# (if any) and writes its pid to hang-pid.txt.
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
  const cwd = process.cwd();
  const entries = fs.readdirSync(cwd).length;
  if (entries) bad.push(`cwd holds ${entries} entries`);
  if (cwd.toLowerCase() === (process.env.FAKE_FLEET || '').toLowerCase()) bad.push('the probe ran in the checkout');
  fs.appendFileSync(`${d}/claude-calls.log`, JSON.stringify({ model, effort, argv: a, cwd, cwdEntries: entries }) + '\n');
  const stderrFile = `${d}/stderr-${model}-${effort}.txt`;
  if (fs.existsSync(stderrFile)) process.stderr.write(fs.readFileSync(stderrFile, 'utf8'));
  const answer = `${d}/answer-${model}-${effort}.txt`;
  if (bad.length) { fs.appendFileSync(`${d}/assert-fail.log`, bad.join('; ') + '\n'); process.exitCode = 3; }
  else if (fs.existsSync(`${d}/hang.txt`)) {
    if (fs.existsSync(answer)) process.stdout.write(fs.readFileSync(answer, 'utf8'));
    fs.writeFileSync(`${d}/hang-pid.txt`, String(process.pid));
    setTimeout(() => {}, 60000);
  }
  else if (!fs.existsSync(answer)) { process.stderr.write(`no answer for ${model} ${effort}\n`); process.exitCode = 4; }
  else {
    process.stdout.write(fs.readFileSync(answer, 'utf8'));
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
  # the index as the repo holds it: one space after each colon (the canary's exact replacement relies on it) and an empty line between
  # the opus and sonnet entries, so two PRs that each move one entry merge without a conflict (review addendum D)
  Write-Utf8 "$fleet\config\models.json" "{`n  `"`$comment`": `"fixture`",`n  `"opus`": `"claude-opus-5-6`",`n`n  `"sonnet`": `"claude-sonnet-5-6`"`n}`n"
  Copy-Item "$sourceRoot\bin\models.js", "$sourceRoot\bin\work-state.js" "$fleet\bin"
  foreach ($name in $roleFiles.Keys) {
    $m = $roleFiles[$name]
    Write-Utf8 "$fleet\agents\$name" "---`nname: $([IO.Path]::GetFileNameWithoutExtension($name))`ndescription: fixture role`nmodel: $($m[0])`neffort: $($m[1])`npermissionMode: auto`n---`nBody.`n"
  }
  G $fleet add -A; G $fleet commit --quiet -m seed --no-gpg-sign
  G $fleet remote add origin $origin; G $fleet push --quiet origin master
  Write-Utf8 "$fake\gh.ps1" $ghPs1
  # the canary calls gh.cmd: a native command, so its failed stderr reaches the canary the way real gh's does (PowerShell 5.1 records it)
  Write-Utf8 "$fake\gh.cmd" "@echo off`r`n@powershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0gh.ps1`" %*`r`nexit /b %ERRORLEVEL%`r`n"
  Write-Utf8 "$fake\claude.js" $claudeJs
  Write-Utf8 "$fake\claude.cmd" "@node `"$fake\claude.js`" %*`r`n"
  Write-Utf8 "$fake\page.md" $Page
  [pscustomobject]@{ root = $root; fleet = $fleet; origin = $origin; fake = $fake }
}

# One probe answer: the CLI's result line, or -Text as the whole stdout. -Fail: is_error true and no modelUsage (exit 1). -Keys: the
# modelUsage keys (default: the id). -NoUsage: an empty modelUsage. -Exit: the exit code of the answer.
function Set-Answer { param($F, [string]$Model, [string]$Effort, [switch]$Fail, [string[]]$Keys = @(), [switch]$NoUsage, [int]$Exit = 0, [string]$Text = '')
  $key = "$($F.fake)\answer-$Model-$Effort.txt"
  if ($Text) { Write-Utf8 $key $Text }
  else {
    if ($Fail) { $obj = [ordered]@{ type = 'result'; subtype = 'error_during_execution'; is_error = $true; result = 'There was an error: model not found.'; total_cost_usd = 0 } }
    else {
      if (-not $Keys.Count -and -not $NoUsage) { $Keys = @($Model) }
      $mu = [ordered]@{}; foreach ($k in $Keys) { $mu[$k] = [ordered]@{ inputTokens = 4; outputTokens = 2 } }
      $obj = [ordered]@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'ok'; total_cost_usd = 0.0661088; modelUsage = $mu }
    }
    Write-Utf8 $key (($obj | ConvertTo-Json -Compress -Depth 5) + "`n")
  }
  $code = if ($Fail) { 1 } else { $Exit }
  if ($code) { Write-Utf8 "$($F.fake)\exit-$Model-$Effort.txt" "$code" }
}

# Runs the canary against a fixture, from the temp folder, with the fixture's page.md unless the extra arguments name a URL or a status.
function Run { param($F, [switch]$DryRun, [string[]]$Extra = @(), [int]$Timeout = 60)
  $env:FAKE_DIR = $F.fake; $env:FAKE_FLEET = $F.fleet
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-FleetHome', $F.fleet, '-GhExe', "$($F.fake)\gh.cmd", '-ClaudeExe', "$($F.fake)\claude.cmd", '-ProbeTimeoutSec', "$Timeout")
  if (-not ($Extra -contains '-PageUrl' -or $Extra -contains '-PageStatus')) { $a += @('-PageFile', "$($F.fake)\page.md") }
  if ($DryRun) { $a += '-DryRun' }
  $a += $Extra
  Push-Location -LiteralPath ([IO.Path]::GetTempPath())
  try { $out = & powershell @a | Out-String; $code = $LASTEXITCODE } finally { Pop-Location }
  $r = ($out.Trim() -split "`n")[-1] | ConvertFrom-Json
  $r | Add-Member -NotePropertyName exit -NotePropertyValue $code
  $r
}
function Calls { param($F) if (Test-Path "$($F.fake)\calls.log") { Get-Content "$($F.fake)\calls.log" -Raw } else { '' } }
function Gh-Cwds { param($F) if (Test-Path "$($F.fake)\gh-cwd.log") { @(Get-Content "$($F.fake)\gh-cwd.log") } else { @() } }
function Claude-Calls { param($F) if (Test-Path "$($F.fake)\claude-calls.log") { @(Get-Content "$($F.fake)\claude-calls.log" | ForEach-Object { ConvertFrom-Json $_ }) } else { @() } }
function Body-Of { param($F, [string]$Kind) (@(Get-ChildItem -LiteralPath "$($F.fake)\bodies" -Filter "*-$Kind.txt" -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 })) -join "`n" }
function Branches { param($F) G $F.origin branch --list 'fleet/*' }
function Files-On { param($F, [string]$Branch) (G $F.origin diff --name-only master $Branch) -split "`n" | Sort-Object }
function Assert-Fake-Happy { param($F, [string]$Where) if (Test-Path "$($F.fake)\assert-fail.log") { throw "$Where : the fake claude's assertions failed: $(Get-Content "$($F.fake)\assert-fail.log" -Raw)" } }
# Every gh call ran in the fixture checkout, so gh resolved the fleet repository from the checkout's remote (review item 1).
function Assert-Gh-Cwd { param($F, [string]$Where) $cwds = @(Gh-Cwds $F); Assert-True ($cwds.Count -gt 0 -and @($cwds | Where-Object { $_ -ine $F.fleet }).Count -eq 0) "$Where : gh ran outside the checkout: $($cwds -join ' | ')" }
function Has-Argv { param($F, [string]$Words, [string]$Where) Assert-True ((Calls $F).Contains($Words)) "$Where : gh was not called with: $Words" }
# The stale remote branch: one commit on a side branch of the checkout, pushed as fleet/model-claude-opus-5-7 with no PR. It is not
# a fast-forward of the canary's commit, so the push fails unless the stale branch is deleted first.
function Seed-Stale { param($F)
  G $F.fleet checkout --quiet -b stale-seed master
  Write-Utf8 "$($F.fleet)\stale.txt" 'diverged'
  G $F.fleet add -A; G $F.fleet commit --quiet -m diverged --no-gpg-sign
  G $F.fleet push --quiet origin HEAD:refs/heads/fleet/model-claude-opus-5-7
  G $F.fleet checkout --quiet master
}
# The index text in the repo's shape (the fixture's): $Opus and $Sonnet are the ids.
function Index-Text { param([string]$Opus, [string]$Sonnet) "{`n  `"`$comment`": `"fixture`",`n  `"opus`": `"$Opus`",`n`n  `"sonnet`": `"$Sonnet`"`n}`n" }
# A commit on master from another clone: the checkout is not pulled, so its own index stays as it was (review addendum C).
function Push-Master-Index { param($F, [string]$Text) $clone = Join-Path $F.root 'master-clone'; G $F.root clone --quiet --branch master $F.origin $clone; G $clone config user.email 'f@example.invalid'; G $clone config user.name f; Write-Utf8 "$clone\config\models.json" $Text; G $clone commit --quiet -am 'master index' --no-gpg-sign; G $clone push --quiet origin master }
# git merge in a clone: its exit code (a conflict is not an error for G, so it is read here)
function Merge-Exit { param([string]$Dir, [string]$Ref) $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'; try { & git -C $Dir merge --quiet --no-edit $Ref 2>&1 | Out-Null } finally { $ErrorActionPreference = $eap }; $LASTEXITCODE }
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
  Assert-Gh-Cwd $f 'opus-pass'
  # review round 2 item 1: the PR list is gh's exact head query, not the author search (which lags and matches head prefixes); each row
  # says whether it comes from a fork, and only same-repository rows count
  Has-Argv $f 'pr list --state all --head fleet/model-claude-opus-5-7 --json number,state,url,isCrossRepository' 'opus-pass: the guard asks gh for every PR on the exact head, with isCrossRepository'
  Assert-True (-not ((Calls $f) -match 'pr list[^\r\n]*--author')) 'opus-pass: no pr list call carries --author (review round 2 item 1)'
  Has-Argv $f 'issue list --state open --search model-canary claude-opus-5-7 in:title author:@me --json number,title' 'opus-pass: the issue guard reads only the canary''s own issues'
  Has-Argv $f 'pr create --base master --head fleet/model-claude-opus-5-7 --title models: move opus to claude-opus-5-7 (canary probe passed) --body-file' 'opus-pass'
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
  Assert-True ($body.Contains('| effort | result | reported model | cost |') -and $body.Contains('| xhigh | pass | claude-opus-5-7 | $0.0661 |')) 'opus-pass: the PR body has the probe table, the cost to four decimals (review addendum E)'
  Assert-True ($body.Contains('This pull request changes `config/models.json` and the `model:` line of: agents/arbiter.md. Nothing else.')) 'opus-pass: the PR body names the files'
  Assert-True ($body.Contains('On merge: those roles launch on claude-opus-5-7. A running session moves at its next relaunch or rotation.')) 'opus-pass: the PR body says when it takes effect'
  Assert-True ($body.Contains('The bare `opus` and `sonnet` aliases are not moved by this pull request. If this machine pins them in `~/.claude/settings.json` (`ANTHROPIC_DEFAULT_OPUS_MODEL`, `ANTHROPIC_DEFAULT_SONNET_MODEL`), change that by hand.')) 'opus-pass: the PR body says the bare aliases are not moved and where a machine pins them'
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
  # two PRs on one day merge without a conflict in either order (review addendum D): each branch changes one index line and its own
  # role files; the blank line between the opus and sonnet entries keeps the two index changes apart
  foreach ($order in @(@('opus', 'sonnet'), @('sonnet', 'opus'))) {
    $clone = Join-Path $f.root ("merge-" + ($order -join '-'))
    G $f.root clone --quiet --branch master $f.origin $clone
    G $clone config user.email 'f@example.invalid'; G $clone config user.name f
    G $clone merge --quiet --no-edit "origin/fleet/model-claude-$($order[0])-5-7"
    $code = Merge-Exit $clone "origin/fleet/model-claude-$($order[1])-5-7"
    Assert-True ($code -eq 0) "both-pass: merging $($order[1]) after $($order[0]) conflicts (exit $code)"
    $merged = G $clone show HEAD:config/models.json
    Assert-True ($merged -match '"opus": "claude-opus-5-7"' -and $merged -match '"sonnet": "claude-sonnet-5-7"') "both-pass: the merged index holds both new ids, after $($order[0]) then $($order[1])"
  }

  # opus-fail: one probe answers is_error: no branch, no PR, one issue naming the id, exit 0
  $f = New-Fixture 'opus-fail' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Fail
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "opus-fail: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-Fake-Happy $f 'opus-fail'
  Assert-Gh-Cwd $f 'opus-fail'
  Assert-True ((Branches $f) -eq '') 'opus-fail: no branch on the origin'
  Assert-True ((Calls $f) -match 'issue create --title model-canary: claude-opus-5-7 failed the probe') 'opus-fail: one issue titled for the id'
  Assert-True ((Calls $f) -notmatch 'pr create') 'opus-fail: no PR'
  $ib = Body-Of $f 'issue'
  Assert-True ($ib.Contains('is_error is true') -and $ib.Contains('There was an error: model not found.')) 'opus-fail: the issue body carries the why and the result text'
  Assert-True ($ib.Contains('| xhigh | fail | none | $0.0000 |')) 'opus-fail: the issue body carries the probe table'
  Assert-True ($ib.Contains('No branch and no pull request')) 'opus-fail: the issue body says nothing moved'
  Assert-True ($ib.Contains('While this issue is open the canary does not probe `claude-opus-5-7` again.')) 'opus-fail: the issue body says the canary stops probing the id while the issue is open'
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
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Keys @('claude-opus-5-6')
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "wrong-model: got $($r.outcome)"
  Assert-True ((Family $r 'opus')[0].probes[0].why -eq 'modelUsage keyed by claude-opus-5-6, not only by claude-opus-5-7') "wrong-model: the why names the key, got '$((Family $r 'opus')[0].probes[0].why)'"
  Assert-True ((Branches $f) -eq '') 'wrong-model: no branch'

  # pass condition (ruling 14, review item 6): exit 0 exactly, is_error exactly false, every modelUsage key the id, at least one key
  $f = New-Fixture 'exit-1-good-json' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Exit 1
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and (Family $r 'opus')[0].probes[0].why -eq 'exit code 1') "exit-1-good-json: a good answer with exit 1 fails, got $($r.outcome) '$((Family $r 'opus')[0].probes[0].why)'"
  $f = New-Fixture 'usage-two-keys' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Keys @('claude-opus-5-7', 'claude-opus-5-6')
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and (Family $r 'opus')[0].probes[0].why -match 'modelUsage keyed by claude-opus-5-6') "usage-two-keys: a second model in modelUsage fails, got $($r.outcome) '$((Family $r 'opus')[0].probes[0].why)'"
  $f = New-Fixture 'usage-empty' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -NoUsage
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and (Family $r 'opus')[0].probes[0].why -eq 'no modelUsage') "usage-empty: an empty modelUsage fails, got $($r.outcome) '$((Family $r 'opus')[0].probes[0].why)'"
  $f = New-Fixture 'is-error-zero' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text ('{"type":"result","is_error":0,"result":"ok","total_cost_usd":0.01,"modelUsage":{"claude-opus-5-7":{}}}' + "`n")
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and (Family $r 'opus')[0].probes[0].why -eq 'is_error is 0') "is-error-zero: is_error must be exactly false, got $($r.outcome) '$((Family $r 'opus')[0].probes[0].why)'"

  # no-json: the probe prints no JSON line: a fail
  $f = New-Fixture 'no-json' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text "Usage: claude [options] [prompt]`n"
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "no-json: got $($r.outcome)"
  Assert-True ((Family $r 'opus')[0].probes[0].why -match 'no JSON line on stdout') "no-json: the why says so, got '$((Family $r 'opus')[0].probes[0].why)'"

  # public text (review item 7): at most 200 characters of stderr, the profile path as ~, no token, a short body
  $f = New-Fixture 'stderr-flood' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  $secret = "$($env:USERPROFILE)\.claude\secret-notes sk-abcdefghijklmnopqrstuvwx $($env:USERPROFILE -replace '\\', '/')/x " + ('filler ' * 800)
  # PowerShell's own error decoration comes first, where a 200-character cap would keep it: it must not reach the issue (addendum E)
  $decoration = "At C:\Users\Cory\model-canary.ps1:58 char:22`n+ ... probe`n    + CategoryInfo          : NotSpecified: (:) [], RemoteException`n    + FullyQualifiedErrorId : NativeCommandError`n"
  Write-Utf8 "$($f.fake)\stderr-claude-opus-5-7-xhigh.txt" ($decoration + $secret)
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text 'Usage: claude [options]' -Exit 1
  $r = Run $f
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "stderr-flood: got $($r.outcome) exit $($r.exit)"
  $ib = Body-Of $f 'issue'
  Assert-True (-not $ib.Contains($env:USERPROFILE) -and -not $ib.Contains(($env:USERPROFILE -replace '\\', '/'))) 'stderr-flood: the profile path is not in the issue'
  Assert-True ($ib -notmatch 'sk-abcdefghijklmnopqrstuvwx') 'stderr-flood: the token is not in the issue'
  Assert-True ($ib.Contains('~\.claude\secret-notes')) 'stderr-flood: the path appears as ~'
  Assert-True (-not ($ib -match 'char:22|CategoryInfo|FullyQualifiedErrorId|At C:')) 'stderr-flood: no PowerShell error decoration in the issue (addendum E)'
  Assert-True ($ib.Length -lt 3000) "stderr-flood: the body is short, $($ib.Length) characters"
  $f = New-Fixture 'result-flood' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text ('{"type":"result","is_error":true,"result":"' + ('R' * 5000) + '"}' + "`n") -Exit 1
  $r = Run $f
  $ib = Body-Of $f 'issue'
  Assert-True ($r.outcome -eq 'issue-filed' -and $ib.Length -lt 3000 -and $ib -notmatch 'R{201}') "result-flood: the result text is capped at 200 characters, body $($ib.Length) characters"

  # PowerShell's error decoration from a failed native command never reaches the family detail or the JSON line (addendum E). The
  # fake gh writes only its reason to stderr; the record around it (At, the code line, the underline, CategoryInfo, FullyQualifiedErrorId)
  # is what PowerShell 5.1 adds when the canary captures the native failure, so the test sees a real record (review round 3 item 1)
  $f = New-Fixture 'pwsh-noise' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\fail.txt" 'pr list claude-opus-5-7'
  Write-Utf8 "$($f.fake)\fail-message.txt" "fake gh could not list"
  $r = Run $f
  $fd = (Family $r 'opus')[0].detail
  Assert-True ($r.outcome -eq 'gh-failed' -and $r.exit -eq 2 -and $fd -match 'could not list') "pwsh-noise: the real reason is kept, got $($r.outcome) '$fd'"
  # the record's own lines, as PowerShell 5.1 writes them for a native failure: none may reach the family or the top-level detail
  Assert-True (-not ($fd -match '(?m)^\s*\+|^At |char:\d|CategoryInfo|FullyQualifiedErrorId|~{3}')) "pwsh-noise: no PowerShell record line in the family detail: '$fd'"
  Assert-True (-not ($r.detail -match 'char:\d|CategoryInfo|FullyQualifiedErrorId|At C:|~{3}|\+ \$')) "pwsh-noise: no PowerShell record line in the top-level detail: '$($r.detail)'"

  # timeout (review item 9d, item 11): the fake claude hangs past -ProbeTimeoutSec 2 after printing a failing answer: the
  # killed probe reports only the timeout, the process is gone, and the run ends within a bound
  $f = New-Fixture 'timeout' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\hang.txt" 'x'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Fail
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $r = Run $f -Timeout 2
  $clock.Stop()
  Assert-True ($r.outcome -eq 'issue-filed' -and $r.exit -eq 0) "timeout: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Family $r 'opus')[0].probes[0].why -eq 'timed out after 2s') "timeout: the killed probe reports only the timeout, got '$((Family $r 'opus')[0].probes[0].why)'"
  Assert-True ($clock.Elapsed.TotalSeconds -lt 60) "timeout: the run ended within 60 s, took $([int]$clock.Elapsed.TotalSeconds) s"
  $hungPid = [int](Get-Content "$($f.fake)\hang-pid.txt" -Raw)
  $gone = $false
  for ($i = 0; $i -lt 25 -and -not $gone; $i++) { $gone = -not (Get-Process -Id $hungPid -ErrorAction SilentlyContinue); if (-not $gone) { Start-Sleep -Milliseconds 200 } }
  Assert-True $gone "timeout: the hung claude process $hungPid is still running after the run"

  # both-mixed: opus passes, sonnet fails: one PR and one issue
  $f = New-Fixture 'both-mixed' -Page 'claude-opus-5-7 claude-sonnet-5-7'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  Set-Answer $f -Model claude-sonnet-5-7 -Effort high -Fail
  Set-Answer $f -Model claude-sonnet-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened,issue-filed' -and $r.exit -eq 0) "both-mixed: got $($r.outcome) exit $($r.exit)"
  Assert-True ((Calls $f) -match 'pr create' -and (Calls $f) -match 'issue create') 'both-mixed: one PR and one issue'
  Assert-True ((Branches $f) -match 'fleet/model-claude-opus-5-7' -and (Branches $f) -notmatch 'sonnet') 'both-mixed: only the opus branch is pushed'

  # duplicates (review items 2 and 3): a PR on the head in any state, or an open issue of the canary's own naming the id, means no
  # probe runs; the guard's calls are pinned in argv
  foreach ($case in @(
      @{ name = 'dup-open-pr'; prs = '[{"number":7,"state":"OPEN","url":"https://example.invalid/pr/7","isCrossRepository":false}]'; detail = 'PR #7 on fleet/model-claude-opus-5-7 is OPEN' }
      @{ name = 'dup-closed-pr'; prs = '[{"number":7,"state":"CLOSED","url":"https://example.invalid/pr/7","isCrossRepository":false}]'; detail = 'PR #7 on fleet/model-claude-opus-5-7 is CLOSED' }
      @{ name = 'dup-merged-pr'; prs = '[{"number":7,"state":"MERGED","url":"https://example.invalid/pr/7","isCrossRepository":false}]'; detail = 'PR #7 on fleet/model-claude-opus-5-7 is MERGED' }
      @{ name = 'dup-issue'; issues = '[{"number":8,"title":"model-canary: claude-opus-5-7 failed the probe"}]'; detail = 'open issue #8 names model-canary and claude-opus-5-7' })) {
    $f = New-Fixture $case.name -Page 'claude-opus-5-7 claude-sonnet-5-6'
    if ($case.prs) { Write-Utf8 "$($f.fake)\prs.json" $case.prs }
    if ($case.issues) { Write-Utf8 "$($f.fake)\issues.json" $case.issues }
    $r = Run $f
    Assert-True ($r.outcome -eq 'duplicate' -and $r.exit -eq 0) "$($case.name): got $($r.outcome) exit $($r.exit)"
    Assert-True ((Family $r 'opus')[0].detail -eq $case.detail) "$($case.name): detail '$((Family $r 'opus')[0].detail)'"
    Assert-Gh-Cwd $f $case.name
    Has-Argv $f 'pr list --state all --head fleet/model-claude-opus-5-7 --json number,state,url,isCrossRepository' $case.name
    Has-Argv $f 'issue list --state open --search model-canary claude-opus-5-7 in:title author:@me --json number,title' $case.name
    No-Claude $f $case.name
    No-Gh-Write $f $case.name
  }
  $f = New-Fixture 'other-issue' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\issues.json" '[{"number":9,"title":"model-canary: claude-opus-5-6 failed the probe"}]'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "other-issue: an issue for another id blocks nothing, got $($r.outcome)"
  Has-Argv $f 'issue list --state open --search model-canary claude-opus-5-7 in:title author:@me --json number,title' 'other-issue: the issue search names the id and the canary''s identity'

  # review item 4: the issue titles are read one at a time, and an id is not a prefix of a longer one
  $f = New-Fixture 'other-title-join' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\issues.json" '[{"number":9,"title":"model-canary: claude-opus-5-6 failed the probe"},{"number":10,"title":"Unrelated: claude-opus-5-7 is mentioned here"}]'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "other-title-join: two titles are not one string, got $($r.outcome) '$($r.detail)'"
  $f = New-Fixture 'prefix-id' -Page 'claude-opus-6 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\issues.json" '[{"number":11,"title":"model-canary: claude-opus-6-1 failed the probe"}]'
  Set-Answer $f -Model claude-opus-6 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "prefix-id: claude-opus-6 is not claude-opus-6-1, got $($r.outcome) '$($r.detail)'"

  # review item 5: a failed pr create whose PR is open anyway keeps the branch and reports that PR; a stale branch whose PR
  # appears before the delete (an overlapping run) is a duplicate and is not deleted
  $f = New-Fixture 'pr-create-error-open' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\fail.txt" 'pr create claude-opus-5-7'
  Write-Utf8 "$($f.fake)\prs-open.json" '[{"number":12,"state":"OPEN","url":"https://example.invalid/pr/12","isCrossRepository":false}]'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "pr-create-error-open: an open PR after a create error is pr-opened, got $($r.outcome) exit $($r.exit) '$($r.detail)'"
  Assert-True ((Family $r 'opus')[0].pr -eq 'https://example.invalid/pr/12') "pr-create-error-open: the URL is the open PR's, got '$((Family $r 'opus')[0].pr)'"
  Assert-True ((Branches $f) -match 'fleet/model-claude-opus-5-7') 'pr-create-error-open: the branch stays'
  $f = New-Fixture 'stale-late-pr' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Seed-Stale $f
  Write-Utf8 "$($f.fake)\prs-later.json" '[{"number":13,"state":"OPEN","url":"https://example.invalid/pr/13","isCrossRepository":false}]'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'duplicate' -and $r.exit -eq 0) "stale-late-pr: a PR on the head by the re-check is a duplicate, got $($r.outcome) exit $($r.exit) '$($r.detail)'"
  Assert-True ((Family $r 'opus')[0].detail -match 'PR #13') "stale-late-pr: the detail names the PR, got '$((Family $r 'opus')[0].detail)'"
  Assert-True ((G $f.origin show 'fleet/model-claude-opus-5-7:stale.txt') -eq 'diverged') 'stale-late-pr: the stale branch is kept, not deleted'
  Assert-True ((Calls $f) -notmatch 'pr create') 'stale-late-pr: no PR is opened'

  # review round 2 item 1: a pull request from a fork has the same head name but is not this repository's: it does not mark the id
  $f = New-Fixture 'fork-pr-same-head' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\prs.json" '[{"number":21,"state":"OPEN","url":"https://example.invalid/pr/21","isCrossRepository":true}]'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "fork-pr-same-head: a fork's PR on the same head name does not block, got $($r.outcome) '$($r.detail)'"

  # review round 2 item 2: a list that prints nothing, or not a JSON array, is gh-failed at every call site: never a row, never a duplicate
  foreach ($raw in @(@{ name = 'guard-empty'; text = '' }, @{ name = 'guard-not-json'; text = 'not json' })) {
    $f = New-Fixture $raw.name -Page 'claude-opus-5-7 claude-sonnet-5-6'
    Write-Utf8 "$($f.fake)\pr-raw-all.txt" $raw.text
    $r = Run $f
    Assert-True ($r.outcome -eq 'gh-failed' -and $r.exit -eq 2 -and (Family $r 'opus')[0].detail -match 'printed no JSON array') "$($raw.name): the guard list is gh-failed, got $($r.outcome) exit $($r.exit) '$((Family $r 'opus')[0].detail)'"
    No-Claude $f $raw.name
  }
  foreach ($raw in @(@{ name = 'after-create-empty'; text = '' }, @{ name = 'after-create-not-json'; text = 'not json' })) {
    $f = New-Fixture $raw.name -Page 'claude-opus-5-7 claude-sonnet-5-6'
    Write-Utf8 "$($f.fake)\fail.txt" 'pr create claude-opus-5-7'
    Write-Utf8 "$($f.fake)\pr-raw-open.txt" $raw.text
    Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
    $r = Run $f
    Assert-True ($r.outcome -eq 'gh-failed' -and $r.exit -eq 2) "$($raw.name): an unreadable check after a failed create is gh-failed, got $($r.outcome) exit $($r.exit)"
    Assert-True ((Branches $f) -match 'fleet/model-claude-opus-5-7') "$($raw.name): the pushed branch is kept, not deleted"
  }
  $f = New-Fixture 'issue-list-empty' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\issue-raw.txt" ''
  $r = Run $f
  Assert-True ($r.outcome -eq 'gh-failed' -and $r.exit -eq 2 -and (Family $r 'opus')[0].detail -match 'printed no JSON array') "issue-list-empty: the issue list is gh-failed, got $($r.outcome) exit $($r.exit) '$((Family $r 'opus')[0].detail)'"
  No-Claude $f 'issue-list-empty'

  # review round 3 item 2: a failed re-check before a stale branch is deleted is gh-failed, and the stale branch stays on the origin
  $f = New-Fixture 'recheck-fails' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Seed-Stale $f
  Write-Utf8 "$($f.fake)\fail-all-call.txt" '2'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'gh-failed' -and $r.exit -eq 2 -and (Family $r 'opus')[0].detail -match 'before deleting the stale') "recheck-fails: a failed re-check is gh-failed, got $($r.outcome) exit $($r.exit) '$((Family $r 'opus')[0].detail)'"
  Assert-True ((Branches $f) -match 'fleet/model-claude-opus-5-7') 'recheck-fails: the stale branch is still on the origin'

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

  # gh-failed: a failed issue list in the guard stops the family before any probe (review item 9b)
  $f = New-Fixture 'issue-list-fails' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\fail.txt" 'issue list'
  $r = Run $f
  Assert-True ($r.outcome -eq 'gh-failed' -and $r.exit -eq 2 -and (Family $r 'opus')[0].detail -match 'gh issue list failed') "issue-list-fails: got $($r.outcome) exit $($r.exit) '$((Family $r 'opus')[0].detail)'"
  No-Claude $f 'issue-list-fails'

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

  # pr-create-fails: the opus PR fails and no open PR is on the head: the pushed branch is deleted; sonnet still opens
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

  # stale-branch (review item 9a): the origin holds a diverged fleet/model-claude-opus-5-7 with no PR; the canary deletes it and
  # pushes one commit on master; the PR's argv is pinned
  $f = New-Fixture 'stale-branch' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Seed-Stale $f
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "stale-branch: got $($r.outcome) exit $($r.exit) $($r.detail)"
  Assert-True ((G $f.origin rev-list --count 'master..fleet/model-claude-opus-5-7') -eq '1') 'stale-branch: the replacement starts from master'
  Assert-True ((Files-On $f 'fleet/model-claude-opus-5-7') -join ',' -eq 'agents/arbiter.md,config/models.json') 'stale-branch: the replacement changes the two files, and not the diverged stale.txt'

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

  # master already holds the page's id (a hand bump while a deploy is held) or a newer one: current, nothing pushed, no PR (review addendum C)
  $f = New-Fixture 'master-holds-to' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Push-Master-Index $f (Index-Text 'claude-opus-5-7' 'claude-sonnet-5-6')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'current' -and $r.exit -eq 0) "master-holds-to: got $($r.outcome) exit $($r.exit) '$($r.detail)'"
  Assert-True ((Family $r 'opus')[0].detail -eq 'master already holds claude-opus-5-7') "master-holds-to: the detail says so, got '$((Family $r 'opus')[0].detail)'"
  Assert-True ((Branches $f) -eq '' -and (Calls $f) -notmatch 'pr create') 'master-holds-to: nothing pushed, no PR'

  # master holds an older id than the checkout's: the PR replaces master's own value, and its diff shows that replacement
  $f = New-Fixture 'master-older' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Push-Master-Index $f (Index-Text 'claude-opus-5-5' 'claude-sonnet-5-6')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and $r.exit -eq 0) "master-older: got $($r.outcome) exit $($r.exit) '$($r.detail)'"
  # the whole diff against master (G would drop a "--" path filter): its index lines are the replacement
  $indexDiff = G $f.origin diff master 'fleet/model-claude-opus-5-7'
  Assert-True ($indexDiff -match '(?m)^-.*"opus": "claude-opus-5-5"' -and $indexDiff -match '(?m)^\+.*"opus": "claude-opus-5-7"') "master-older: the PR replaces master's own 5-5 with 5-7, diff was: $indexDiff"
  Assert-True ((Family $r 'opus')[0].from -eq 'claude-opus-5-5') "master-older: the from is master's id, got $((Family $r 'opus')[0].from)"

  # review round 2 item 3: master already holds the page's id: current before any probe, a dry run included
  $f = New-Fixture 'master-holds-no-probe' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Push-Master-Index $f (Index-Text 'claude-opus-5-7' 'claude-sonnet-5-6')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'current' -and $r.exit -eq 0 -and (Family $r 'opus')[0].detail -eq 'master already holds claude-opus-5-7') "master-holds-no-probe: got $($r.outcome) exit $($r.exit) '$((Family $r 'opus')[0].detail)'"
  No-Claude $f 'master-holds-no-probe'
  $f = New-Fixture 'master-holds-dry' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Push-Master-Index $f (Index-Text 'claude-opus-5-7' 'claude-sonnet-5-6')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f -DryRun
  Assert-True ($r.outcome -eq 'current' -and $r.exit -eq 0) "master-holds-dry: a dry run says current, got $($r.outcome) exit $($r.exit)"
  No-Claude $f 'master-holds-dry'
  # master behind the checkout's index: the probe runs, then the PR replaces master's own value (review round 2 item 3)
  $f = New-Fixture 'master-older-probe' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Push-Master-Index $f (Index-Text 'claude-opus-5-5' 'claude-sonnet-5-6')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'pr-opened' -and @(Claude-Calls $f).Count -eq 1) "master-older-probe: the probe runs once before the PR, got $($r.outcome) with $(@(Claude-Calls $f).Count) probes"

  # review round 2 item 4: a Node error prints the profile path with doubled backslashes; no form of it reaches a public body
  $f = New-Fixture 'doubled-path' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\stderr-claude-opus-5-7-xhigh.txt" ('Error: cannot read ' + ($env:USERPROFILE -replace '\\', '\\') + '\\.claude\\notes.txt')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text 'nojson' -Exit 1
  $r = Run $f
  $ib = Body-Of $f 'issue'
  Assert-True ($r.outcome -eq 'issue-filed' -and -not $ib.Contains('Cory') -and $ib.Contains('~\\.claude\\notes.txt')) "doubled-path: the doubled profile path is ~ in the issue, got $($r.outcome) '$($ib.Substring(0, [Math]::Min(400, $ib.Length)))'"

  # review round 2 item 5: only PowerShell's own decoration goes; a message that happens to contain "char:5" or "+ 2 more" survives
  $f = New-Fixture 'decoration-narrow' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Write-Utf8 "$($f.fake)\stderr-claude-opus-5-7-xhigh.txt" "Expected a value, expected char:5 here`n+ 2 more`nAt C:\Users\Cory\fleet\bin\x.ps1:9 char:4`n    + CategoryInfo          : NotSpecified: (:) [], RemoteException`n    + FullyQualifiedErrorId : NativeCommandError`n"
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text 'nojson' -Exit 1
  $r = Run $f
  $ib = Body-Of $f 'issue'
  Assert-True ($r.outcome -eq 'issue-filed' -and $ib.Contains('expected char:5 here') -and $ib.Contains('+ 2 more') -and -not ($ib -match 'CategoryInfo|FullyQualifiedErrorId|At C:')) "decoration-narrow: the message survives and the decoration goes, got $($r.outcome) '$($ib.Substring(0, [Math]::Min(500, $ib.Length)))'"

  # addendum 8: a probe that prints no JSON line still shows what it printed (after the same redaction and path replacement)
  $f = New-Fixture 'plain-text-probe' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh -Text 'Not logged in' -Exit 1
  $r = Run $f
  $ib = Body-Of $f 'issue'
  Assert-True ($r.outcome -eq 'issue-filed' -and $ib.Contains('no JSON line on stdout. Result: Not logged in')) "plain-text-probe: the failed-probe line carries the printed text, got $($r.outcome) '$($ib.Substring(0, [Math]::Min(500, $ib.Length)))'"

  # review round 3 addendum 5: an unreachable remote ends a real run at once (worktree-failed, no probe); a dry run goes on as before
  $f = New-Fixture 'fetch-fails-real' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  G $f.fleet remote set-url origin (Join-Path $f.root 'missing.git')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f
  Assert-True ($r.outcome -eq 'worktree-failed' -and $r.exit -eq 2 -and (Family $r 'opus')[0].detail -match 'git fetch origin master failed') "fetch-fails-real: got $($r.outcome) exit $($r.exit) '$((Family $r 'opus')[0].detail)'"
  No-Claude $f 'fetch-fails-real'
  $f = New-Fixture 'fetch-fails-dry' -Page 'claude-opus-5-7 claude-sonnet-5-6'
  G $f.fleet remote set-url origin (Join-Path $f.root 'missing.git')
  Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
  $r = Run $f -DryRun
  Assert-True ($r.outcome -eq 'dry-run:would-open-pr' -and $r.exit -eq 0 -and @(Claude-Calls $f).Count -eq 1) "fetch-fails-dry: a dry run goes on to the probe, got $($r.outcome) exit $($r.exit)"

  # a fetch that works with no config/models.json on master goes on, probe included, in both modes (review round 3 addendum 5)
  foreach ($mode in @('no-index-dry', 'no-index-real')) {
    $f = New-Fixture $mode -Page 'claude-opus-5-7 claude-sonnet-5-6'
    $cloneDir = Join-Path $f.root 'master-clone'
    G $f.root clone --quiet --branch master $f.origin $cloneDir
    G $cloneDir config user.email 'f@example.invalid'; G $cloneDir config user.name f
    G $cloneDir rm --quiet config/models.json
    G $cloneDir commit --quiet -m 'drop the index' --no-gpg-sign
    G $cloneDir push --quiet origin master
    Set-Answer $f -Model claude-opus-5-7 -Effort xhigh
    if ($mode -eq 'no-index-dry') { $r = Run $f -DryRun; Assert-True ($r.outcome -eq 'dry-run:would-open-pr') "$($mode): a dry run goes on to the probe, got $($r.outcome)" }
    else { $r = Run $f; Assert-True ($r.outcome -ne 'worktree-failed') "$($mode): a real run goes on past the read, got $($r.outcome)" }
    Assert-True (@(Claude-Calls $f).Count -eq 1) "$($mode): the probe ran"
  }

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
  # review addendum A and B: the page body is the wrapper's shape, named for its canary, with the outcome and the detail up front and
  # the closing line and log path after them; no raw JSON
  $pageBody = ((Get-Content "$w\state\pages\pages.jsonl" -Raw) | ConvertFrom-Json).body
  Assert-True ($pageBody -eq 'The daily model-canary could not finish (page-changed: the models page lists no sonnet id). The fleet stays on its current models until it runs clean. Log: state/model-canary/model-canary.log') "wrapper page body: the canary's name, the outcome and detail, the closing line and the log, got '$pageBody'"
  Assert-True (-not ($pageBody -match 'no result line|\{')) 'wrapper page body: no raw JSON or "no result line" in it'
  Remove-Item "$w\state\pages\pages.jsonl"
  Write-Utf8 "$($f.fake)\page.md" 'claude-opus-5-6 claude-sonnet-5-6'
  $code = Run-Wrapper @('-FleetHome', $f.fleet, '-PageFile', "$($f.fake)\page.md", '-GhExe', "$($f.fake)\gh.ps1", '-ClaudeExe', "$($f.fake)\claude.cmd")
  Assert-True ($code -eq 0 -and -not (Test-Path "$w\state\pages\pages.jsonl")) "wrapper: a clean run exits 0 and does not page, got $code"

  # review item 11: the CLI canary's default page body keeps its wording through the shared wrapper (no -Name, -Title or -Stays)
  Write-Utf8 "$w\bin\fake-canary.ps1" 'Write-Output (@{ outcome = "pr-failed"; detail = "gh pr create failed" } | ConvertTo-Json -Compress); exit 2'
  & powershell -NoProfile -ExecutionPolicy Bypass -File "$w\bin\run-cli-canary.ps1" -NoToast -Canary "$w\bin\fake-canary.ps1" | Out-Null
  Assert-True ($LASTEXITCODE -eq 2) "wrapper cli default: exit 2 is passed through, got $LASTEXITCODE"
  $page = (Get-Content "$w\state\pages\pages.jsonl" -Raw) | ConvertFrom-Json
  Assert-True ($page.kind -eq 'cli-canary' -and $page.title -eq 'Fleet CLI canary failed') "wrapper cli default: kind and title, got '$($page.kind)' '$($page.title)'"
  Assert-True ($page.body -eq 'The daily cli-canary could not finish (pr-failed: gh pr create failed). The fleet stays on its current CLI until it runs clean. Log: state/cli-canary/cli-canary.log') "wrapper cli default: the body names the canary, got '$($page.body)'"
  # addendum A: a long detail is cut to 300 characters, so the closing line and the log path still fit the 1,024-character page
  Write-Utf8 "$w\bin\fake-canary.ps1" 'Write-Output (@{ outcome = "push-failed"; detail = ("x" * 1500) } | ConvertTo-Json -Compress); exit 2'
  Remove-Item "$w\state\pages\pages.jsonl"
  & powershell -NoProfile -ExecutionPolicy Bypass -File "$w\bin\run-cli-canary.ps1" -NoToast -Canary "$w\bin\fake-canary.ps1" | Out-Null
  $longBody = ((Get-Content "$w\state\pages\pages.jsonl" -Raw) | ConvertFrom-Json).body
  Assert-True ($longBody.StartsWith('The daily cli-canary could not finish (push-failed: xxx') -and $longBody.EndsWith('Log: state/cli-canary/cli-canary.log') -and $longBody.Length -le 1024) "wrapper page: a long detail is cut and the closing line survives, got $($longBody.Length) characters"
  # review round 2 item 6: only a line that carries an outcome is the result: a bare number or string after it does not replace it
  Write-Utf8 "$w\bin\fake-canary.ps1" 'Write-Output (@{ outcome = "pr-failed"; detail = "x" } | ConvertTo-Json -Compress); Write-Output 123; Write-Output "7"; exit 2'
  Remove-Item "$w\state\pages\pages.jsonl"
  & powershell -NoProfile -ExecutionPolicy Bypass -File "$w\bin\run-cli-canary.ps1" -NoToast -Canary "$w\bin\fake-canary.ps1" | Out-Null
  $scalarBody = ((Get-Content "$w\state\pages\pages.jsonl" -Raw) | ConvertFrom-Json).body
  Assert-True ($scalarBody.StartsWith('The daily cli-canary could not finish (pr-failed: x).')) "wrapper scalar: a bare number after the result line does not replace it, got '$scalarBody'"
  # no result line at all: the printed text is cut too, so the closing line and the log path still fit the 1,024-character page
  Write-Utf8 "$w\bin\fake-canary.ps1" 'Write-Output ("x" * 3000); exit 2'
  Remove-Item "$w\state\pages\pages.jsonl"
  & powershell -NoProfile -ExecutionPolicy Bypass -File "$w\bin\run-cli-canary.ps1" -NoToast -Canary "$w\bin\fake-canary.ps1" | Out-Null
  $noResultBody = ((Get-Content "$w\state\pages\pages.jsonl" -Raw) | ConvertFrom-Json).body
  Assert-True ($noResultBody.Length -le 1024 -and $noResultBody.EndsWith('Log: state/cli-canary/cli-canary.log')) "wrapper no result line: the text is cut and the closing line survives, got $($noResultBody.Length) characters"
  # review round 3 addendum 4: with no result line the page keeps the END of the printed text, where a crash says why
  Write-Utf8 "$w\bin\fake-canary.ps1" 'Write-Output (("filler " * 500) + "canary broke before its result line"); exit 2'
  Remove-Item "$w\state\pages\pages.jsonl"
  & powershell -NoProfile -ExecutionPolicy Bypass -File "$w\bin\run-cli-canary.ps1" -NoToast -Canary "$w\bin\fake-canary.ps1" | Out-Null
  $tailBody = ((Get-Content "$w\state\pages\pages.jsonl" -Raw) | ConvertFrom-Json).body
  Assert-True ($tailBody.Contains('canary broke before its result line') -and $tailBody.EndsWith('Log: state/cli-canary/cli-canary.log') -and $tailBody.Length -le 1024) "wrapper tail: the end of the printed text is on the page with the closing line, got $($tailBody.Length) characters '$($tailBody.Substring([Math]::Max(0, $tailBody.Length - 200)))'"
} finally {
  Remove-Item Env:\FAKE_DIR -ErrorAction SilentlyContinue
  Remove-Item Env:\FAKE_FLEET -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output 'model-canary tests passed'
