<#
.SYNOPSIS  Fleet #477 (ADR 0017 Amendment 2026-12-23): the daily model canary.
  1. Reads the models page (-PageUrl) and takes its newest exact opus and sonnet ids (`node bin/models.js newest`).
     A network error, a timeout or a 5xx is page-unreadable (exit 0, retried tomorrow). A 4xx, or a page that lists
     no opus or no sonnet id, is page-changed (exit 2): the page moved and the canary would otherwise stay silent.
  2. Each family whose page id is newer than config/models.json of the checkout gets its own pass (ruling 13). The
     duplicate guard (a PR on fleet/model-<id> in any state, or an open issue naming model-canary and <id>) ends that
     pass as duplicate, with no probe.
  3. Probes the id through the fleet's CLI at each effort the family's roles use (agents/*.md effort:, plus each valid
     roleEffort a tenants/*.json sets for those roles): `claude -p --model <id> --effort <e> ...` from an empty scratch
     directory, the prompt on stdin. A probe passes when it exits 0, is_error is false, and modelUsage has <id> as its ONLY key (and at least one).
  4. Every probe passed: a PR from a detached worktree off <Remote>/<Branch>, branch fleet/model-<id>, that changes
     config/models.json and the model: line of that family's role files (`node bin/models.js sync`) and nothing else.
     Any probe failed: one issue, no branch. A failed step exits 2 and the other family is still tried.
  -DryRun probes and prints; nothing is pushed or posted. Never merges. Prints one JSON line
  { outcome, dryRun, page, families, detail, at }; exit 0 for a verdict, 2 when a step could not run.
#>
[CmdletBinding()]
param(
  [switch]$DryRun,
  [string]$FleetHome = '',
  [string]$GhExe = 'gh',
  [string]$GitExe = 'git',
  [string]$NodeExe = 'node',
  [string]$ClaudeExe = '',                  # default Resolve-ClaudeCli (bin/_common.ps1)
  [string]$PageUrl = 'https://platform.claude.com/docs/en/about-claude/models/overview.md',
  [string]$PageFile = '',                   # tests: read the page from this file, no fetch
  [int]$PageStatus = 0,                     # tests: pretend the fetch answered with this HTTP status
  [string]$Remote = 'origin',
  [string]$Branch = 'master',
  [string]$Repo = '',                       # owner/name for gh; derived from gh when empty
  [int]$ProbeTimeoutSec = 180
)
$ErrorActionPreference = 'Continue'
if (-not $FleetHome) { $FleetHome = Split-Path -Parent $PSScriptRoot }
# _common.ps1 sets $script:FleetHome to its own checkout, which is this script's $FleetHome too: keep the caller's.
$fleetHomeArg = $FleetHome
. "$PSScriptRoot\_common.ps1"
$FleetHome = $fleetHomeArg
# gh resolves the fleet repository from its working directory: run it in the checkout, as a hand run from the fleet folder does.
Set-Location -LiteralPath $FleetHome
$modelsJs = Join-Path $FleetHome 'bin\models.js'
$scratchOut = Join-Path ([IO.Path]::GetTempPath()) ('fleet-model-canary-out-' + [guid]::NewGuid().ToString('N'))   # bodies, stderr, page
[IO.Directory]::CreateDirectory($scratchOut) | Out-Null
$result = [ordered]@{ outcome = $null; dryRun = [bool]$DryRun; page = $null; families = @(); detail = $null; at = (Get-Date).ToUniversalTime().ToString('o') }
$ghRepo = if ($Repo) { @('--repo', $Repo) } else { @() }
$failOutcomes = @('claude-missing', 'gh-failed', 'worktree-failed', 'edit-failed', 'push-failed', 'pr-failed', 'issue-failed', 'family-failed')

# Secrets out, and PowerShell's own error records out: Remove-PsRecords (bin/_common.ps1) drops each record's At and "+" lines and keeps
# the message around them (review round 3 item 1). Every detail, probe text and public body passes here.
function Remove-Secret { param([string]$Text) $t = Remove-PsRecords $Text; ($t -replace 'sk-[A-Za-z0-9_\-]{8,}', '<REDACTED>' -replace '(?i)(bearer|token|key)(["'':= ]+)[A-Za-z0-9_\-\.]{16,}', '$1$2<REDACTED>') }
function Finish { param([string]$Outcome, [string]$Detail = $null, [int]$Code = 0)
  Remove-Item -LiteralPath $scratchOut -Recurse -Force -ErrorAction SilentlyContinue
  $result.outcome = $Outcome
  if ($Detail) { $result.detail = ((Remove-Secret $Detail) -replace '\s+', ' ').Trim() }
  Write-Output ([pscustomobject]$result | ConvertTo-Json -Compress -Depth 8)
  exit $Code
}
# stdout only is returned (a notice on stderr must not read as a result); stderr lands in $script:exeErr.
function Exe { param([string]$Exe, [string[]]$ArgList, [string]$Dir = $null)
  $errFile = Join-Path $scratchOut 'stderr.txt'
  $out = if ($Dir) { & $Exe -C $Dir @ArgList 2>$errFile } else { & $Exe @ArgList 2>$errFile }
  $script:exeExit = $LASTEXITCODE
  $script:exeErr = Remove-Secret ("$(Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)".Trim())
  return (@($out | ForEach-Object { "$_" }) -join "`n").Trim()
}
# ConvertFrom-Json hands a JSON array on as one object (PS 5.1): enumerate it, so each row is read on its own (review item 4).
# gh's answer as rows: a JSON array of objects. Output that is empty, or is not a JSON array, is $null, so the caller reports gh-failed
# (review round 2 item 2); a null element is dropped. ConvertFrom-Json hands an array on as one object, hence the enumeration.
function Read-Rows { param([string]$Text)
  $t = "$Text".Trim()
  if (-not $t.StartsWith('[')) { return $null }
  $rows = $null
  try { $rows = $t | ConvertFrom-Json } catch { return $null }
  return ,@($rows | ForEach-Object { $_ } | Where-Object { $null -ne $_ })
}
function Last-Json { param([string]$Text) $lines = @("$Text" -split "`n"); for ($i = $lines.Count - 1; $i -ge 0; $i--) { try { $o = $lines[$i] | ConvertFrom-Json; if ($o -is [pscustomobject]) { return $o } } catch {} }; return $null }

# The family of an exact opus or sonnet id, or '' (haiku and every other id is never proposed).
function Get-IdFamily { param([string]$Id) if ("$Id" -match '^claude-(opus|sonnet)-(0|[1-9]\d?)(-(0|[1-9]\d?))?$') { return $Matches[1] }; return '' }
# The major and minor of an exact id (a minor of 0 when it has none), then the comparison: negative, zero or positive as the first is
# older, the same or newer than the second.
function Get-IdNumbers { param([string]$Id) if ("$Id" -match '-(\d+)(?:-(\d+))?$') { return @([int]$Matches[1], $(if ($Matches[2]) { [int]$Matches[2] } else { 0 })) }; return @(0, 0) }
function Compare-ModelIds { param([string]$A, [string]$B) $x = Get-IdNumbers $A; $y = Get-IdNumbers $B; if ($x[0] -ne $y[0]) { return $x[0] - $y[0] }; return $x[1] - $y[1] }

# The agents/*.md whose frontmatter model: is an exact opus or sonnet id: file, name, family, model, effort.
function Get-RoleFiles { param([string]$Root)
  $out = @()
  foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $Root 'agents') -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
    $lines = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8)
    if ($lines.Count -lt 2 -or $lines[0].Trim() -ne '---') { continue }
    $model = ''; $effort = ''
    for ($i = 1; $i -lt $lines.Count -and $lines[$i].Trim() -ne '---'; $i++) {
      if (-not $model -and $lines[$i] -match '^model:\s*(\S+)') { $model = $Matches[1] }
      if (-not $effort -and $lines[$i] -match '^effort:\s*(\S+)') { $effort = $Matches[1] }
    }
    $family = Get-IdFamily $model
    if ($family) { $out += [pscustomobject]@{ file = "agents/$($f.Name)"; name = $f.BaseName; family = $family; model = $model; effort = $effort } }
  }
  return $out
}

# The efforts a family's probes run at: the distinct effort: of its role files, and each roleEffort a tenant sets for one of
# those roles when Test-LaunchEffort accepts it (launch.ps1 applies that override). '' is one probe with no --effort.
function Get-FamilyEfforts { param([string]$Family, $Roles)
  $mine = @($Roles | Where-Object { $_.family -eq $Family })
  $efforts = @($mine | Where-Object { $_.effort } | ForEach-Object { $_.effort })
  foreach ($tf in @(Get-ChildItem -LiteralPath (Join-Path $FleetHome 'tenants') -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
    $t = $null
    try { $t = Get-Content -LiteralPath $tf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
    if (-not $t -or -not $t.roleEffort) { continue }
    foreach ($role in $mine) {
      $prop = $t.roleEffort.PSObject.Properties[$role.name]
      if ($prop -and (Test-LaunchEffort "$($prop.Value)")) { $efforts += "$($prop.Value)" }
    }
  }
  $unique = @($efforts | Select-Object -Unique)
  if ($unique.Count) { return $unique }
  return @('')
}

function Get-CliVersion {
  $v = "$((Invoke-BoundedExe -FilePath $ClaudeExe -ArgumentList @('--version') -TimeoutSec 60 -Name 'claude --version').stdout)".Trim()
  if ($v) { return $v }
  return 'version unknown'
}

function Get-ProbeTable { param($Probes)
  $rows = @('| effort | result | reported model | cost |', '| --- | --- | --- | --- |')
  foreach ($p in @($Probes)) {
    $effort = if ($p.effort) { $p.effort } else { 'default' }
    $names = @($p.modelUsage | Where-Object { $_ })
    $reported = if ($names.Count) { $names -join ', ' } else { 'none' }
    $cost = if ($null -ne $p.costUsd) { '$' + ([double]$p.costUsd).ToString('0.0000', [Globalization.CultureInfo]::InvariantCulture) } else { 'n/a' }
    $rows += "| $effort | $(if ($p.pass) { 'pass' } else { 'fail' }) | $reported | $cost |"
  }
  return ($rows -join "`n")
}

# The user's profile path in every form a tool prints it, each as ~: C:\Users\Cory, C:/Users/Cory, and the doubled backslashes of a Node error
# (C:\\Users\\Cory) (review round 2 item 4).
function Replace-ProfilePath { param([string]$Text)
  $t = "$Text"
  foreach ($form in @($env:USERPROFILE, ($env:USERPROFILE -replace '\\', '/'), ($env:USERPROFILE -replace '\\', '\\'))) { if ($form) { $t = [regex]::Replace($t, [regex]::Escape($form), '~', [Text.RegularExpressions.RegexOptions]::IgnoreCase) } }
  return $t
}
# What goes into a public issue or PR: no secret, the profile path as ~ (every form, see Replace-ProfilePath), at most 20,000 characters (GitHub allows 65,536).
function Get-PublicBody { param([string]$Text)
  $t = Remove-Secret $Text
  $t = Replace-ProfilePath $t
  if ($t.Length -gt 20000) { $t = $t.Substring(0, 20000) + "`n`n(truncated)" }
  return $t
}
# Remove-Secret, the profile path as ~, then at most $Max characters: what a probe prints into a public issue (review item 7, addendum 8).
function Cap-Text { param([string]$Text, [int]$Max = 200) $t = Replace-ProfilePath (Remove-Secret $Text); if ($t.Length -gt $Max) { $t.Substring(0, $Max) } else { $t } }
# shortcut: the probe proves the id answers under its own name at each effort, not that tools and hooks work on it (bin/cli-canary.ps1 proves those per CLI); upgrade if a model release ever breaks a tool call.
# One probe from an empty scratch directory, bounded by -ProbeTimeoutSec. Passes when it exits 0, is_error is false and
# modelUsage has the id as its ONLY key. A probe that had to be killed reports the timeout and nothing else.
function Invoke-ModelProbe { param([string]$Model, [string]$Effort)
  $n = [guid]::NewGuid().ToString('N').Substring(0, 8)
  $p = [ordered]@{ effort = $Effort; pass = $false; exitCode = $null; isError = $null; modelUsage = @(); costUsd = $null; result = ''; why = '' }
  $why = @()
  $dir = Join-Path ([IO.Path]::GetTempPath()) "fleet-model-probe-$n"
  [IO.Directory]::CreateDirectory($dir) | Out-Null
  $promptPath = Join-Path $scratchOut "probe-$n.prompt.txt"; $outPath = Join-Path $scratchOut "probe-$n.out.txt"; $errPath = Join-Path $scratchOut "probe-$n.err.txt"
  [IO.File]::WriteAllText($promptPath, 'Reply with the single word ok.', $Utf8)
  $cliArgs = @('-p', '--model', $Model)
  if ($Effort) { $cliArgs += @('--effort', $Effort) }
  $cliArgs += @('--setting-sources', 'project', '--strict-mcp-config', '--no-session-persistence', '--output-format', 'json', '--max-budget-usd', '1')
  $timedOut = $false
  try {
    $proc = Start-Process -FilePath $ClaudeExe -ArgumentList ($cliArgs -join ' ') -WorkingDirectory $dir -RedirectStandardInput $promptPath -RedirectStandardOutput $outPath -RedirectStandardError $errPath -NoNewWindow -PassThru
    $null = $proc.Handle   # .NET latches the exit code only once the handle is touched (bin/_common.ps1)
    if ($proc.WaitForExit($ProbeTimeoutSec * 1000)) { $p.exitCode = $proc.ExitCode }
    else { $timedOut = $true; $null = & taskkill.exe /PID $proc.Id /T /F 2>&1 }
  } catch { $why += "could not start the CLI: $($_.Exception.Message)" }
  finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
  $j = Last-Json "$(Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue)"
  # a probe that had to be killed reports the timeout and nothing else; otherwise the pass rule is ruling 14's, exactly
  if ($timedOut) { $why += "timed out after ${ProbeTimeoutSec}s" }
  else {
    if ($null -eq $p.exitCode) { $why += 'no exit code' } elseif ($p.exitCode -ne 0) { $why += "exit code $($p.exitCode)" }
    if ($j) {
      $p.isError = $j.is_error
      $p.modelUsage = @()
      if ($j.modelUsage) { $p.modelUsage = @($j.modelUsage.PSObject.Properties | ForEach-Object { $_.Name }) }
      $p.costUsd = $j.total_cost_usd
      $p.result = Cap-Text "$($j.result)"
      if (-not ($j.is_error -is [bool]) -or $j.is_error) { $why += 'is_error is ' + $(if ($null -eq $j.is_error) { 'missing' } else { "$($j.is_error)".ToLower() }) }
      $others = @($p.modelUsage | Where-Object { $_ -and $_ -cne $Model })
      if (-not @($p.modelUsage | Where-Object { $_ }).Count) { $why += 'no modelUsage' }
      elseif ($others.Count) { $why += "modelUsage keyed by $($others -join ', '), not only by $Model" }
    } else {
      # addendum 8: what the CLI did print is the result text, redacted and capped like the rest
      $p.result = Cap-Text "$(Get-Content -LiteralPath $outPath -Raw -ErrorAction SilentlyContinue)".Trim()
      $err = Cap-Text "$(Get-Content -LiteralPath $errPath -Raw -ErrorAction SilentlyContinue)".Trim()
      $why += 'no JSON line on stdout' + $(if ($err) { "; stderr: $err" } else { '' })
    }
  }
  $p.pass = ($why.Count -eq 0)
  $p.why = $why -join '; '
  return $p
}

# The guard's PR call, reused before a delete and after a failed create: gh's exact head query, not the author search (which lags and
# matches head prefixes), with isCrossRepository. Only rows from this repository count: a branch here is pushed by someone with write
# access, while a pull request from a fork has the same head name (review round 2 item 1). $null when gh fails.
function Get-HeadPrs { param([string]$PrBranch, [string]$State = 'all')
  $o = Exe $GhExe (@('pr', 'list', '--state', $State, '--head', $PrBranch, '--json', 'number,state,url,isCrossRepository') + $ghRepo)
  if ($script:exeExit -ne 0) { return $null }
  $rows = Read-Rows $o
  if ($null -eq $rows) { $script:exeErr = 'gh printed no JSON array'; return $null }
  return ,@($rows | Where-Object { $_.isCrossRepository -eq $false })
}
# master's id for the family, read from <Remote>/<Branch>:config/models.json after a fetch (review round 2 item 3). $null when the fetch, the
# read or the parse fails: the worktree step reports that, as it did before this check existed.
function Get-MasterHeld { param([string]$Family)
  $shown = Exe $GitExe @('show', "$($Remote)/$($Branch):config/models.json") $FleetHome
  if ($script:exeExit -ne 0) { return $null }
  $held = ''
  try { $held = "$((ConvertFrom-Json $shown).($Family))" } catch { return $null }
  if ((Get-IdFamily $held) -ne $Family) { return $null }
  return $held
}
function Open-ModelIssue { param($Fam, $Failed)
  $cliVersion = Get-CliVersion
  $lines = @($Failed | ForEach-Object { "- effort $(if ($_.effort) { $_.effort } else { 'default' }): $($_.why). Result: $(if ($_.result) { $_.result } else { '(none)' })" })
  $body = @(
    "Fleet #477 model canary: $($Fam.to) is listed on $PageUrl and is newer than the fleet's $($Fam.family) default $($Fam.from). It failed the probe through the fleet's CLI ($cliVersion). No branch and no pull request: nothing moves.",
    '',
    "While this issue is open the canary does not probe ``$($Fam.to)`` again. Close it and the next run tries again. A lower new release is not proposed while ``$($Fam.to)`` is the newest on the page: bump ``config/models.json`` by hand for that.",
    '',
    (Get-ProbeTable $Fam.probes),
    '',
    'Failed probes:',
    ($lines -join "`n")
  ) -join "`n"
  $bodyPath = Join-Path $scratchOut "issue-body-$($Fam.family).txt"; [IO.File]::WriteAllText($bodyPath, (Get-PublicBody $body), $Utf8)
  $out = Exe $GhExe (@('issue', 'create', '--title', "model-canary: $($Fam.to) failed the probe", '--body-file', $bodyPath) + $ghRepo)
  if ($script:exeExit -ne 0) { $Fam.outcome = 'issue-failed'; $Fam.detail = "gh issue create failed: $script:exeErr $out"; return }
  $Fam.issue = ($out -split "`n")[-1]
  $Fam.outcome = 'issue-filed'
}

# The PR: a detached worktree off <Remote>/<Branch>; the index and the family's role files moved to the new id; one commit,
# checked to touch only those files; the branch pushed; gh pr create. The worktree is removed on every path.
function Open-ModelPr { param($Fam, $Roles)
  $prBranch = "fleet/model-$($Fam.to)"
  $title = "models: move $($Fam.family) to $($Fam.to) (canary probe passed)"
  $wt = Join-Path ([IO.Path]::GetTempPath()) ('fleet-model-pr-' + [guid]::NewGuid().ToString('N'))
  $null = Exe $GitExe @('fetch', '--quiet', $Remote, $Branch) $FleetHome
  if ($script:exeExit -ne 0) { $Fam.outcome = 'worktree-failed'; $Fam.detail = "git fetch $Remote $Branch failed: $script:exeErr"; return }
  # --detach: no local fleet/model-* branch is left behind to block the next run
  $null = Exe $GitExe @('worktree', 'add', '--quiet', '--detach', $wt, "$Remote/$Branch") $FleetHome
  if ($script:exeExit -ne 0) { $Fam.outcome = 'worktree-failed'; $Fam.detail = "git worktree add failed: $script:exeErr"; return }
  try {
    $index = Join-Path $wt 'config\models.json'
    $text = [IO.File]::ReadAllText($index, $Utf8)
    # master's own value decides, not the checkout's: master may be ahead of the checkout (a hand bump while a deploy is held) or behind
    # it; a family master already holds at the page's id or newer is current, with nothing pushed (review addendum C)
    $held = ''
    try { $held = "$((ConvertFrom-Json $text).($Fam.family))" } catch {}
    if ((Get-IdFamily $held) -ne $Fam.family) { $Fam.outcome = 'edit-failed'; $Fam.detail = "master's config/models.json names no $($Fam.family) id"; return }
    if ((Compare-ModelIds $held $Fam.to) -ge 0) { $Fam.outcome = 'current'; $Fam.detail = "master already holds $held"; return }
    $Fam.from = $held
    $old = "`"$($Fam.family)`": `"$held`""
    if ([regex]::Matches($text, [regex]::Escape($old)).Count -ne 1) { $Fam.outcome = 'edit-failed'; $Fam.detail = "config/models.json does not hold $old exactly once"; return }
    [IO.File]::WriteAllText($index, $text.Replace($old, "`"$($Fam.family)`": `"$($Fam.to)`""), $Utf8)
    $wtModels = Join-Path $wt 'bin\models.js'
    $null = Exe $NodeExe @($wtModels, 'sync', '--root', $wt, '--check')   # exit 1 is expected: the role files are still on the old id
    if ($script:exeExit -eq 2) { $Fam.outcome = 'edit-failed'; $Fam.detail = "models.js sync --check: $script:exeErr"; return }
    $sync = Last-Json (Exe $NodeExe @($wtModels, 'sync', '--root', $wt))
    if ($script:exeExit -ne 0 -or -not $sync -or -not $sync.ok) { $Fam.outcome = 'edit-failed'; $Fam.detail = "models.js sync failed: $script:exeErr"; return }
    $null = Exe $GitExe @('add', '-A') $wt
    if ($script:exeExit -ne 0) { $Fam.outcome = 'worktree-failed'; $Fam.detail = "git add failed: $script:exeErr"; return }
    $staged = @((Exe $GitExe @('diff', '--cached', '--name-only') $wt) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $allowed = @('config/models.json') + @(Get-RoleFiles $wt | Where-Object { $_.family -eq $Fam.family } | ForEach-Object { $_.file })
    $stray = @($staged | Where-Object { $allowed -notcontains $_ })
    if ($stray.Count) { $Fam.outcome = 'edit-failed'; $Fam.detail = "the change reaches more than the index and the $($Fam.family) role files: $($stray -join ', ')"; return }
    $null = Exe $GitExe @('-c', 'user.email=fleet@example.invalid', '-c', 'user.name=fleet model-canary', 'commit', '--quiet', '--no-gpg-sign', '-m', $title) $wt
    if ($script:exeExit -ne 0) { $Fam.outcome = 'worktree-failed'; $Fam.detail = "git commit failed: $script:exeErr"; return }
    # a stale remote branch (an earlier run that failed after its push) would reject this push; the guard saw no PR for it
    if (Exe $GitExe @('ls-remote', '--heads', $Remote, "refs/heads/$prBranch") $FleetHome) {
      # an overlapping run may have opened a PR on this head since the guard: ask again before the stale branch goes, because deleting
      # the branch would close that PR (review item 5a)
      $late = Get-HeadPrs $prBranch
      if ($null -eq $late) { $Fam.outcome = 'gh-failed'; $Fam.detail = "gh pr list failed before deleting the stale $($prBranch): $($script:exeErr)"; return }
      if ($late.Count) { $Fam.outcome = 'duplicate'; $Fam.detail = "PR #$($late[0].number) on $prBranch is $($late[0].state), opened since the guard"; return }
      $null = Exe $GitExe @('push', '--quiet', $Remote, '--delete', $prBranch) $FleetHome
    }
    $null = Exe $GitExe @('push', '--quiet', $Remote, "HEAD:refs/heads/$prBranch") $wt
    if ($script:exeExit -ne 0) { $Fam.outcome = 'push-failed'; $Fam.detail = "git push $prBranch failed: $script:exeErr"; return }
    $cliVersion = Get-CliVersion
    $changed = @($sync.changed | ForEach-Object { "$($_.file)" })
    $body = @(
      "Fleet #477 model canary: $($Fam.to) is listed on $PageUrl and is newer than the fleet's $($Fam.family) default $($Fam.from). It passed the probe through the fleet's CLI ($cliVersion) at each effort the $($Fam.family) roles use.",
      '',
      (Get-ProbeTable $Fam.probes),
      '',
      "This pull request changes ``config/models.json`` and the ``model:`` line of: $($changed -join ', '). Nothing else.",
      '',
      "On merge: those roles launch on $($Fam.to). A running session moves at its next relaunch or rotation.",
      '',
      "The bare ``opus`` and ``sonnet`` aliases are not moved by this pull request. If this machine pins them in ``~/.claude/settings.json`` (``ANTHROPIC_DEFAULT_OPUS_MODEL``, ``ANTHROPIC_DEFAULT_SONNET_MODEL``), change that by hand.",
      '',
      "Not checked: what $($Fam.to) costs per unit of work, or how well it does a role's work. The probe proves only that the id answers on this account at these efforts.",
      '',
      'Rollback: revert this pull request. To decline: close it. The canary proposes an id once and will not open this again.'
    ) -join "`n"
    $bodyPath = Join-Path $scratchOut "pr-body-$($Fam.family).txt"; [IO.File]::WriteAllText($bodyPath, (Get-PublicBody $body), $Utf8)
    $prOut = Exe $GhExe (@('pr', 'create', '--base', $Branch, '--head', $prBranch, '--title', $title, '--body-file', $bodyPath) + $ghRepo)
    if ($script:exeExit -ne 0) {
      $ghErr = "$script:exeErr $prOut"
      # gh can create the PR and then fail (a timeout, a 502): an open PR on the head is the proposal, so its branch stays (review item 5b)
      $open = Get-HeadPrs $prBranch 'open'
      if ($null -eq $open) { $Fam.outcome = 'gh-failed'; $Fam.detail = "gh pr create failed and checking for its PR failed too, so the branch is kept: $ghErr"; return }
      if ($open.Count) { $Fam.pr = "$($open[0].url)"; $Fam.outcome = 'pr-opened'; $Fam.detail = "gh pr create reported an error ($ghErr), but PR #$($open[0].number) is open"; return }
      $null = Exe $GitExe @('push', '--quiet', $Remote, '--delete', $prBranch) $FleetHome
      $Fam.outcome = 'pr-failed'; $Fam.detail = "gh pr create failed: $ghErr"; return
    }
    $Fam.pr = ($prOut -split "`n")[-1]
    $Fam.outcome = 'pr-opened'
  } finally {
    & $GitExe -C $FleetHome worktree remove --force $wt 2>$null | Out-Null
  }
}

# One family: the duplicate guard, its probes, then the PR (all probes passed) or the issue. A failed step sets the
# family's outcome and returns; the caller goes on to the next family.
function Invoke-Family { param($Fam, $Roles)
  $prBranch = "fleet/model-$($Fam.to)"
  # the guard reads only the canary's own PRs and issues: the fleet repository is public (review item 3); any state (review item 2)
  $prs = Get-HeadPrs $prBranch
  if ($null -eq $prs) { $Fam.outcome = 'gh-failed'; $Fam.detail = "gh pr list failed: $script:exeErr"; return }
  $issues = Exe $GhExe (@('issue', 'list', '--state', 'open', '--search', "model-canary $($Fam.to) in:title author:@me", '--json', 'number,title') + $ghRepo)
  if ($script:exeExit -ne 0) { $Fam.outcome = 'gh-failed'; $Fam.detail = "gh issue list failed: $script:exeErr"; return }
  $pr = $prs
  # a title is read on its own. The id must not be followed by a digit or a hyphen, so claude-opus-6 does not match claude-opus-6-1; what follows a dot is not checked.
  $issueRows = Read-Rows $issues
  if ($null -eq $issueRows) { $Fam.outcome = 'gh-failed'; $Fam.detail = 'gh issue list printed no JSON array'; return }
  $dupIssue = @($issueRows | Where-Object { "$($_.title)" -match ('model-canary.*' + [regex]::Escape($Fam.to) + '(?![\d-])') })
  if ($pr.Count) { $Fam.outcome = 'duplicate'; $Fam.detail = "PR #$($pr[0].number) on $prBranch is $($pr[0].state)"; return }
  if ($dupIssue.Count) { $Fam.outcome = 'duplicate'; $Fam.detail = "open issue #$($dupIssue[0].number) names model-canary and $($Fam.to)"; return }
  # review round 2 item 3: master already holds the page's id, or a newer one, for this family: current, before any probe (a dry run too)
  # the fetch comes first (review round 3 addendum 5): a real run whose fetch fails ends here, as the worktree step would, with no probe;
  # a dry run goes on from the last fetched master. Then master holding the page's id, or a newer one, is current before any probe
  $null = Exe $GitExe @('fetch', '--quiet', $Remote, $Branch) $FleetHome
  if ($script:exeExit -ne 0 -and -not $DryRun) { $Fam.outcome = 'worktree-failed'; $Fam.detail = "git fetch $Remote $Branch failed: $script:exeErr"; return }
  $masterHeld = Get-MasterHeld $Fam.family
  if ($masterHeld -and (Compare-ModelIds $masterHeld $Fam.to) -ge 0) { $Fam.outcome = 'current'; $Fam.detail = "master already holds $masterHeld"; return }
  if (-not $ClaudeExe) { try { $script:ClaudeExe = Resolve-ClaudeCli } catch { $Fam.outcome = 'claude-missing'; $Fam.detail = "$($_.Exception.Message)"; return } }
  $probes = @()
  foreach ($effort in @(Get-FamilyEfforts $Fam.family $Roles)) { $probes += ,(Invoke-ModelProbe $Fam.to $effort) }
  $Fam.probes = $probes
  $failed = @($probes | Where-Object { -not $_.pass })
  if ($DryRun) { if ($failed.Count) { $Fam.outcome = 'dry-run:would-file-issue' } else { $Fam.outcome = 'dry-run:would-open-pr' }; return }
  if ($failed.Count) { Open-ModelIssue $Fam $failed } else { Open-ModelPr $Fam $Roles }
}

# --- 1. the page
$fetchStatus = 200; $pageText = ''; $fetchError = ''
if ($PageStatus) { $fetchStatus = $PageStatus }
if ($PageFile) { $pageText = [IO.File]::ReadAllText($PageFile, $Utf8) }
elseif (-not $PageStatus) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $fetchStatus = 0
  try { $resp = Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 -Uri $PageUrl; $fetchStatus = [int]$resp.StatusCode; $pageText = "$($resp.Content)" }
  catch { $fetchError = Remove-Secret "$($_.Exception.Message)"; if ($_.Exception.Response) { $fetchStatus = [int]$_.Exception.Response.StatusCode } }
}
$result.page = [ordered]@{ url = $PageUrl; status = $fetchStatus; newest = $null }
if ($fetchStatus -eq 0 -or $fetchStatus -ge 500) { Finish 'page-unreadable' "models page: $(if ($fetchError) { $fetchError } else { "HTTP $fetchStatus" })" 0 }
if ($fetchStatus -ge 400) { Finish 'page-changed' "models page answered HTTP $fetchStatus" 2 }

# --- 2. the page's newest ids against the checkout's index
$pageTmp = Join-Path $scratchOut 'page.md'; [IO.File]::WriteAllText($pageTmp, $pageText, $Utf8)
$nj = Last-Json (Exe $NodeExe @($modelsJs, 'newest', '--page', $pageTmp, '--root', $FleetHome))
if ($script:exeExit -ne 0 -or -not $nj -or -not $nj.ok) { Finish 'index-unreadable' $(if ($nj -and $nj.error) { "$($nj.error)" } else { "models.js newest gave no result: $script:exeErr" }) 2 }
$result.page.newest = [ordered]@{ opus = $nj.newest.opus; sonnet = $nj.newest.sonnet }
$unlisted = @('opus', 'sonnet') | Where-Object { -not $nj.newest.$_ }
if ($unlisted) { Finish 'page-changed' "the models page lists no $($unlisted -join ' or ') id" 2 }
$newer = @($nj.newer | Where-Object { $_ -and $_.family })
if (-not $newer.Count) { Finish 'current' }

# --- 3. each newer family, in index order
$roles = @(Get-RoleFiles $FleetHome)
$families = @()
foreach ($n in $newer) {
  $fam = [ordered]@{ family = "$($n.family)"; from = "$($n.from)"; to = "$($n.to)"; outcome = $null; probes = @(); pr = $null; issue = $null; detail = $null }
  $families += ,$fam
  try { Invoke-Family $fam $roles } catch { $fam.outcome = 'family-failed'; $fam.detail = "$($_.Exception.Message)" }
}
$result.families = $families
$code = if (@($families | Where-Object { $failOutcomes -contains $_.outcome }).Count) { 2 } else { 0 }
# A family's detail (a duplicate, a failed step) is the top-level detail too: the wrapper pages with that line.
$details = @($families | Where-Object { $_.detail } | ForEach-Object { "$($_.family): $($_.detail)" })
Finish (@($families | ForEach-Object { $_.outcome }) -join ',') ($details -join '; ') $code
