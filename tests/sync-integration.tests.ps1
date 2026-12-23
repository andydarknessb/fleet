# Ticket 09 (fleet #87): real divergence opens the reconciliation PR itself (idempotent across
# ticks via `gh pr list`), the PR body says MERGE COMMIT and why, and a refused push records
# git's stderr and escalates. Uses two local bare repos (real git, no GitHub) and a gh.cmd mock.
$ErrorActionPreference = 'Stop'

function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Write-Utf8 { param([string]$Path, [string]$Text) [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }
function Invoke-Git {
  # 2>&1 on a native command under EAP Stop turns child stderr into a terminating ErrorRecord
  # (PS 5.1); relax around every git call so refusal/porcelain text stays plain data.
  param([string[]]$GitArgs)
  $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & git @GitArgs 2>&1 | Out-String } finally { $ErrorActionPreference = $eap }
}

$sourceRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("fleet-sync-test-" + [guid]::NewGuid().ToString('N'))
$oldPath = $env:PATH

function Run-Sync {
  param([string[]]$Arguments)
  $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $out = & powershell -NoProfile -ExecutionPolicy Bypass -File "$testRoot\bin\sync-integration.ps1" @Arguments 2>&1 | Out-String }
  finally { $script:lastExit = $LASTEXITCODE; $ErrorActionPreference = $eap }
  try { return ($out.Trim() -split "`n")[-1] | ConvertFrom-Json } catch { return $out }
}

try {
  foreach ($dir in 'bin','tenants','mock-bin') {
    [IO.Directory]::CreateDirectory((Join-Path $testRoot $dir)) | Out-Null
  }
  [IO.File]::Copy("$sourceRoot\bin\_common.ps1", "$testRoot\bin\_common.ps1")
  [IO.File]::Copy("$sourceRoot\bin\sync-integration.ps1", "$testRoot\bin\sync-integration.ps1")

  # --- gh.cmd mock: `gh pr list` reads a marker file a prior `gh pr create` call wrote, so the
  # --- second tick of the same divergence sees the PR the first tick opened (idempotency). Every
  # --- `pr create` call is logged so the test can assert there was exactly one across two runs.
  Write-Utf8 "$testRoot\mock-bin\gh.cmd" (
    '@echo off' + "`r`n" +
    'if "%1"=="pr" if "%2"=="list" goto :list' + "`r`n" +
    'if "%1"=="pr" if "%2"=="create" goto :create' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':list' + "`r`n" +
    'if exist "' + $testRoot + '\pr-open.json" (type "' + $testRoot + '\pr-open.json") else (echo [])' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':create' + "`r`n" +
    'echo %*>> "' + $testRoot + '\pr-create-calls.log"' + "`r`n" +
    'echo {"number":501,"url":"https://github.com/owner/repo/pull/501"}> "' + $testRoot + '\pr-open.json"' + "`r`n" +
    'echo https://github.com/owner/repo/pull/501' + "`r`n" +
    'exit /b 0' + "`r`n"
  )
  $env:PATH = "$testRoot\mock-bin;$oldPath"

  # No standing reconcile exception is configured until the fleet #390 cases further down, and without one the PR
  # watcher cannot merge a Reconcile PR: so every divergence in the scenarios up to there escalates as it always did,
  # including a PR this run opens.
  # --- Scenario A: default and release structurally diverge with real content on both sides. ---
  $remoteA = "$testRoot\remoteA.git"; $repoA = "$testRoot\repoA"
  Invoke-Git @('init', '--bare', '-q', $remoteA) | Out-Null
  Invoke-Git @('clone', '-q', $remoteA, $repoA) | Out-Null
  Invoke-Git @('-C', $repoA, 'config', 'user.email', 'a@b.com') | Out-Null
  Invoke-Git @('-C', $repoA, 'config', 'user.name', 'a') | Out-Null
  Invoke-Git @('-C', $repoA, 'checkout', '-q', '-b', 'main') | Out-Null
  Invoke-Git @('-C', $repoA, 'commit', '-q', '--allow-empty', '-m', 'init') | Out-Null
  Invoke-Git @('-C', $repoA, 'push', '-q', '-u', 'origin', 'main') | Out-Null
  Invoke-Git @('-C', $repoA, 'checkout', '-q', '-b', 'integration') | Out-Null
  Write-Utf8 "$repoA\release-only.txt" 'release content'
  Invoke-Git @('-C', $repoA, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoA, 'commit', '-q', '-m', 'release-only change') | Out-Null
  Invoke-Git @('-C', $repoA, 'push', '-q', '-u', 'origin', 'integration') | Out-Null
  Invoke-Git @('-C', $repoA, 'checkout', '-q', 'main') | Out-Null
  Write-Utf8 "$repoA\main-only.txt" 'main content'
  Invoke-Git @('-C', $repoA, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoA, 'commit', '-q', '-m', 'main-only change') | Out-Null
  Invoke-Git @('-C', $repoA, 'push', '-q', 'origin', 'main') | Out-Null

  Write-Utf8 "$testRoot\tenants\a.json" (@{ name = 'a'; repo = $repoA; github = 'owner/repo'; defaultBranch = 'main'; releaseBranch = 'integration' } | ConvertTo-Json -Compress)

  $r1 = Run-Sync @('-Tenant', 'a')
  Assert-True ($script:lastExit -eq 2) 'a content divergence must exit 2 (escalate)'
  Assert-True ($r1.escalate -eq $true -and $r1.kind -eq 'branch-diverged') 'divergence with content must escalate as branch-diverged'
  Assert-True ("$($r1.prUrl)" -eq 'https://github.com/owner/repo/pull/501') 'the escalation must carry the reconciliation PR URL'
  Assert-True ("$($r1.reason)" -match 'pull/501') 'the reason text must also link the PR so a page reading only reason still gets it'
  Assert-True ((Get-Content "$testRoot\pr-create-calls.log" -Raw).Trim().Length -gt 0) 'a real divergence must call gh pr create'
  $callsAfterFirst = @(Get-Content "$testRoot\pr-create-calls.log").Count

  $r2 = Run-Sync @('-Tenant', 'a')
  Assert-True ($script:lastExit -eq 2) 'the same divergence on the next tick must still escalate'
  Assert-True ("$($r2.prUrl)" -eq 'https://github.com/owner/repo/pull/501') 'the second tick must report the same PR'
  Assert-True (@(Get-Content "$testRoot\pr-create-calls.log").Count -eq $callsAfterFirst) 'idempotent: exactly one pr create call across two runs, not two'
  Assert-True (@(Get-Content "$testRoot\pr-create-calls.log").Count -eq 1) 'exactly one pr create call total'
  # The live Watchdog escalated branch-diverged on every tick on 2026-09-29: Start-Process -ArgumentList
  # does not quote an element with spaces, so gh read the title as extra arguments and refused.
  Assert-True ((Get-Content "$testRoot\pr-create-calls.log" -Raw) -match '--title "Reconcile integration into main"') 'the reconciliation PR title must reach gh as one quoted argument'

  # --- Scenario B: a pure fast-forward that a pre-receive hook on the remote refuses. ---
  $remoteB = "$testRoot\remoteB.git"; $repoB = "$testRoot\repoB"
  Invoke-Git @('init', '--bare', '-q', $remoteB) | Out-Null
  Invoke-Git @('clone', '-q', $remoteB, $repoB) | Out-Null
  Invoke-Git @('-C', $repoB, 'config', 'user.email', 'a@b.com') | Out-Null
  Invoke-Git @('-C', $repoB, 'config', 'user.name', 'a') | Out-Null
  Invoke-Git @('-C', $repoB, 'checkout', '-q', '-b', 'main') | Out-Null
  Invoke-Git @('-C', $repoB, 'commit', '-q', '--allow-empty', '-m', 'init') | Out-Null
  Invoke-Git @('-C', $repoB, 'push', '-q', '-u', 'origin', 'main') | Out-Null
  Invoke-Git @('-C', $repoB, 'checkout', '-q', '-b', 'integration') | Out-Null
  Write-Utf8 "$repoB\ff-only.txt" 'ff-only content'
  Invoke-Git @('-C', $repoB, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoB, 'commit', '-q', '-m', 'ff-only change') | Out-Null
  Invoke-Git @('-C', $repoB, 'push', '-q', '-u', 'origin', 'integration') | Out-Null
  # The hook lands only after the fixture's own setup pushes succeed - it exists to
  # refuse sync-integration.ps1's OWN fast-forward push, not the fixture's setup.
  [IO.Directory]::CreateDirectory("$remoteB\hooks") | Out-Null
  Write-Utf8 "$remoteB\hooks\pre-receive" ("#!/bin/sh`necho `"refusing: branch protection active`" 1>&2`nexit 1`n")

  Write-Utf8 "$testRoot\tenants\b.json" (@{ name = 'b'; repo = $repoB; github = 'owner/repo2'; defaultBranch = 'main'; releaseBranch = 'integration' } | ConvertTo-Json -Compress)

  $r3 = Run-Sync @('-Tenant', 'b', '-Apply')
  Assert-True ($script:lastExit -eq 2) 'a push refused by a pre-receive hook must exit 2 (escalate)'
  Assert-True ($r3.synced -eq $false) 'a refused push must not report synced'
  Assert-True ("$($r3.pushError)" -match 'refusing: branch protection active') 'pushError must carry the hook stderr text'
  Assert-True ($r3.escalate -eq $true -and $r3.kind -eq 'sync-refused') 'a refused push must escalate as sync-refused'

  # --- Scenario C: `gh pr list` fails outright (simulated gh outage) on a real
  # --- divergence. The old code treated "list failed" the same as "no PR yet" and
  # --- created one on every tick (review finding 4); it must instead escalate naming
  # --- the failure and never call `pr create` at all. ---
  [IO.Directory]::CreateDirectory("$testRoot\mock-bin-outage") | Out-Null
  Write-Utf8 "$testRoot\mock-bin-outage\gh.cmd" (
    '@echo off' + "`r`n" +
    'if "%1"=="pr" if "%2"=="list" (echo gh: connection reset by peer 1>&2 & exit /b 1)' + "`r`n" +
    'if "%1"=="pr" if "%2"=="create" (echo x>> "' + $testRoot + '\pr-create-calls-outage.log" & echo https://github.com/owner/repo3/pull/999 & exit /b 0)' + "`r`n" +
    'exit /b 0' + "`r`n"
  )
  $remoteC = "$testRoot\remoteC.git"; $repoC = "$testRoot\repoC"
  Invoke-Git @('init', '--bare', '-q', $remoteC) | Out-Null
  Invoke-Git @('clone', '-q', $remoteC, $repoC) | Out-Null
  Invoke-Git @('-C', $repoC, 'config', 'user.email', 'a@b.com') | Out-Null
  Invoke-Git @('-C', $repoC, 'config', 'user.name', 'a') | Out-Null
  Invoke-Git @('-C', $repoC, 'checkout', '-q', '-b', 'main') | Out-Null
  Invoke-Git @('-C', $repoC, 'commit', '-q', '--allow-empty', '-m', 'init') | Out-Null
  Invoke-Git @('-C', $repoC, 'push', '-q', '-u', 'origin', 'main') | Out-Null
  Invoke-Git @('-C', $repoC, 'checkout', '-q', '-b', 'integration') | Out-Null
  Write-Utf8 "$repoC\release-only.txt" 'release content'
  Invoke-Git @('-C', $repoC, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoC, 'commit', '-q', '-m', 'release-only change') | Out-Null
  Invoke-Git @('-C', $repoC, 'push', '-q', '-u', 'origin', 'integration') | Out-Null
  Invoke-Git @('-C', $repoC, 'checkout', '-q', 'main') | Out-Null
  Write-Utf8 "$repoC\main-only.txt" 'main content'
  Invoke-Git @('-C', $repoC, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoC, 'commit', '-q', '-m', 'main-only change') | Out-Null
  Invoke-Git @('-C', $repoC, 'push', '-q', 'origin', 'main') | Out-Null
  Write-Utf8 "$testRoot\tenants\c.json" (@{ name = 'c'; repo = $repoC; github = 'owner/repo3'; defaultBranch = 'main'; releaseBranch = 'integration' } | ConvertTo-Json -Compress)

  $env:PATH = "$testRoot\mock-bin-outage;$oldPath"
  $c1 = Run-Sync @('-Tenant', 'c')
  Assert-True ($script:lastExit -eq 2) 'a divergence during a gh outage must still exit 2 (escalate)'
  Assert-True (-not (Test-Path "$testRoot\pr-create-calls-outage.log")) 'gh pr create must never be called when gh pr list itself failed'
  Assert-True ("$($c1.reason)" -match 'could not confirm whether a reconciliation PR already exists') 'the escalation must name why no PR was opened, not silently omit it'
  Assert-True (-not "$($c1.prUrl)") 'no PR URL can be reported when none was safely confirmed or created'

  $c2 = Run-Sync @('-Tenant', 'c')
  Assert-True ($script:lastExit -eq 2) 'the next tick during the same outage must still escalate'
  Assert-True (-not (Test-Path "$testRoot\pr-create-calls-outage.log")) 'a second tick during the same outage must still never create a PR (not "one per outage tick")'
  $env:PATH = "$testRoot\mock-bin;$oldPath"

  # --- Scenario D: `gh pr create` succeeds but writes to BOTH stdout and stderr, with
  # --- stderr chatter arriving after the real URL. The old parse merged the streams
  # --- with `2>&1` and took the merged stream's last line, which could grab the
  # --- trailing stderr text instead of the URL (review finding 14). ---
  [IO.Directory]::CreateDirectory("$testRoot\mock-bin-mixed") | Out-Null
  Write-Utf8 "$testRoot\mock-bin-mixed\gh.cmd" (
    '@echo off' + "`r`n" +
    'if "%1"=="pr" if "%2"=="list" (echo [] & exit /b 0)' + "`r`n" +
    'if "%1"=="pr" if "%2"=="create" (echo warning: a non-fatal notice 1>&2 & echo https://github.com/owner/repo4/pull/424 & echo trailing stderr chatter after success 1>&2 & exit /b 0)' + "`r`n" +
    'exit /b 0' + "`r`n"
  )
  $remoteD = "$testRoot\remoteD.git"; $repoD = "$testRoot\repoD"
  Invoke-Git @('init', '--bare', '-q', $remoteD) | Out-Null
  Invoke-Git @('clone', '-q', $remoteD, $repoD) | Out-Null
  Invoke-Git @('-C', $repoD, 'config', 'user.email', 'a@b.com') | Out-Null
  Invoke-Git @('-C', $repoD, 'config', 'user.name', 'a') | Out-Null
  Invoke-Git @('-C', $repoD, 'checkout', '-q', '-b', 'main') | Out-Null
  Invoke-Git @('-C', $repoD, 'commit', '-q', '--allow-empty', '-m', 'init') | Out-Null
  Invoke-Git @('-C', $repoD, 'push', '-q', '-u', 'origin', 'main') | Out-Null
  Invoke-Git @('-C', $repoD, 'checkout', '-q', '-b', 'integration') | Out-Null
  Write-Utf8 "$repoD\release-only.txt" 'release content'
  Invoke-Git @('-C', $repoD, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoD, 'commit', '-q', '-m', 'release-only change') | Out-Null
  Invoke-Git @('-C', $repoD, 'push', '-q', '-u', 'origin', 'integration') | Out-Null
  Invoke-Git @('-C', $repoD, 'checkout', '-q', 'main') | Out-Null
  Write-Utf8 "$repoD\main-only.txt" 'main content'
  Invoke-Git @('-C', $repoD, 'add', '-A') | Out-Null
  Invoke-Git @('-C', $repoD, 'commit', '-q', '-m', 'main-only change') | Out-Null
  Invoke-Git @('-C', $repoD, 'push', '-q', 'origin', 'main') | Out-Null
  Write-Utf8 "$testRoot\tenants\d.json" (@{ name = 'd'; repo = $repoD; github = 'owner/repo4'; defaultBranch = 'main'; releaseBranch = 'integration' } | ConvertTo-Json -Compress)

  $env:PATH = "$testRoot\mock-bin-mixed;$oldPath"
  $d1 = Run-Sync @('-Tenant', 'd')
  Assert-True ("$($d1.prUrl)" -eq 'https://github.com/owner/repo4/pull/424') 'the URL must be read from stdout alone, never corrupted by interleaved stderr chatter'
  $env:PATH = "$testRoot\mock-bin;$oldPath"

  # ===== fleet #274: a pure fast-forward the ruleset gates. Scenarios F1-F9 use one gh mock that
  # ===== answers `gh api` from files under $env:MOCK_GH_DIR (an absent file = that call fails, the
  # ===== "unknown" lookup), and a pre-receive hook that logs every push attempt it sees. =====
  $ghDirRoot = Join-Path $testRoot 'gh-ff'
  [IO.Directory]::CreateDirectory("$testRoot\mock-bin-ff") | Out-Null
  Write-Utf8 "$testRoot\mock-bin-ff\gh.cmd" (
    '@echo off' + "`r`n" +
    'if "%1"=="pr" if "%2"=="list" goto :list' + "`r`n" +
    'if "%1"=="pr" if "%2"=="create" goto :create' + "`r`n" +
    'if "%1"=="api" goto :api' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':list' + "`r`n" +
    'if exist "%MOCK_GH_DIR%\pr-open.json" (type "%MOCK_GH_DIR%\pr-open.json") else (echo [])' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':create' + "`r`n" +
    'echo %*>> "%MOCK_GH_DIR%\pr-create-calls.log"' + "`r`n" +
    'echo [{"number":501,"url":"https://github.com/owner/repo/pull/501"}]> "%MOCK_GH_DIR%\pr-open.json"' + "`r`n" +
    'echo https://github.com/owner/repo/pull/501' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':api' + "`r`n" +
    'echo %*>> "%MOCK_GH_DIR%\api-calls.log"' + "`r`n" +
    'echo %* | findstr /c:"/rules/branches/" >nul && set "F=rules.json"' + "`r`n" +
    'echo %* | findstr /c:"/check-runs" >nul && set "F=checkruns.json"' + "`r`n" +
    'echo %* | findstr /c:"/status" >nul && set "F=status.json"' + "`r`n" +
    'if not defined F exit /b 1' + "`r`n" +
    'if not exist "%MOCK_GH_DIR%\%F%" (echo gh: HTTP 500 1>&2 & exit /b 1)' + "`r`n" +
    'type "%MOCK_GH_DIR%\%F%"' + "`r`n" +
    'exit /b 0' + "`r`n"
  )
  function New-FfFixture {
    # A pure fast-forward: `integration` (release) is ahead of `main` (default). The tenant names
    # owner/repo so the mock's PR url matches. $HookStderr, when given, is what the remote's
    # pre-receive says when it refuses; every push attempt it sees appends a line to
    # <dir>\hook-attempts.log.
    param([string]$Name, [string]$HookStderr, [string]$ReviewStatus, [switch]$Empty)
    $dir = Join-Path $ghDirRoot $Name
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $remote = "$testRoot\remote-$Name.git"; $repo = "$testRoot\repo-$Name"
    Invoke-Git @('init', '--bare', '-q', $remote) | Out-Null
    Invoke-Git @('clone', '-q', $remote, $repo) | Out-Null
    Invoke-Git @('-C', $repo, 'config', 'user.email', 'a@b.com') | Out-Null
    Invoke-Git @('-C', $repo, 'config', 'user.name', 'a') | Out-Null
    Invoke-Git @('-C', $repo, 'checkout', '-q', '-b', 'main') | Out-Null
    Invoke-Git @('-C', $repo, 'commit', '-q', '--allow-empty', '-m', 'init') | Out-Null
    Invoke-Git @('-C', $repo, 'push', '-q', '-u', 'origin', 'main') | Out-Null
    Invoke-Git @('-C', $repo, 'checkout', '-q', '-b', 'integration') | Out-Null
    if ($Empty) { Invoke-Git @('-C', $repo, 'commit', '-q', '--allow-empty', '-m', 'release tip') | Out-Null }
    else {
      Write-Utf8 "$repo\release-tip.txt" 'release tip'
      Invoke-Git @('-C', $repo, 'add', '-A') | Out-Null
      Invoke-Git @('-C', $repo, 'commit', '-q', '-m', 'release tip') | Out-Null
    }
    Invoke-Git @('-C', $repo, 'push', '-q', '-u', 'origin', 'integration') | Out-Null
    if ($HookStderr) {
      [IO.Directory]::CreateDirectory("$remote\hooks") | Out-Null
      $logPath = ("$dir\hook-attempts.log").Replace('\', '/')
      # One remote: line per line of $HookStderr: GitHub lists each violated rule on its own line.
      $hookEcho = (@("$HookStderr" -split "`n") | ForEach-Object { "echo 'remote: $_' 1>&2" }) -join "`n"
      Write-Utf8 "$remote\hooks\pre-receive" ("#!/bin/sh`necho attempt >> `"$logPath`"`necho `"remote: error: GH013: Repository rule violations found for refs/heads/main.`" 1>&2`n${hookEcho}`nexit 1`n")
    }
    $tenantObj = [ordered]@{ name = $Name; repo = $repo; github = 'owner/repo'; defaultBranch = 'main'; releaseBranch = 'integration' }
    if ($ReviewStatus) { $tenantObj.reviewStatus = $ReviewStatus }
    Write-Utf8 "$testRoot\tenants\$Name.json" ($tenantObj | ConvertTo-Json -Compress)
    return [pscustomobject]@{ dir = $dir; repo = $repo; sha = (Invoke-Git @('-C', $repo, 'rev-parse', 'integration')).Trim() }
  }
  function Set-MockApi {
    param($Fx, [string]$Rules, [string]$Status, [string]$CheckRuns)
    foreach ($pair in @(@('rules.json', $Rules), @('status.json', $Status), @('checkruns.json', $CheckRuns))) {
      if ($pair[1]) { Write-Utf8 "$($Fx.dir)\$($pair[0])" $pair[1] } else { Remove-Item "$($Fx.dir)\$($pair[0])" -ErrorAction SilentlyContinue }
    }
  }
  $rulesTwo = '[{"type":"deletion"},{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"test-build"},{"context":"fleet-review"}]}}]'
  $rulesThree = '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"test-build"},{"context":"guards"},{"context":"fleet-review"}]}}]'
  $noRuns = '{"total_count":0,"check_runs":[]}'
  function Get-LineCount { param([string]$Path) if (Test-Path $Path) { @(Get-Content $Path | Where-Object { "$_".Trim() }).Count } else { 0 } }
  function Set-MemoAge {
    # Backdates both the clock start (since) and the last touch (at) of the waiting memo.
    param([int]$SinceMinutes, [int]$AtMinutes, [string]$Tenant = 'f1')
    $m = Get-Content "$testRoot\state\sentinel\sync-last-$Tenant.json" -Raw | ConvertFrom-Json
    $m.since = (Get-Date).ToUniversalTime().AddMinutes(-$SinceMinutes).ToString('o')
    $m.at = (Get-Date).ToUniversalTime().AddMinutes(-$AtMinutes).ToString('o')
    Write-Utf8 "$testRoot\state\sentinel\sync-last-$Tenant.json" ($m | ConvertTo-Json -Compress)
  }
  function Set-MemoSince {
    # Backdates the sync-waiting memo so a run sees the sha as having waited $Minutes already.
    param([int]$Minutes, [string]$Tenant = 'f1')
    $m = Get-Content "$testRoot\state\sentinel\sync-last-$Tenant.json" -Raw | ConvertFrom-Json
    $m.since = (Get-Date).ToUniversalTime().AddMinutes(-$Minutes).ToString('o')
    Write-Utf8 "$testRoot\state\sentinel\sync-last-$Tenant.json" ($m | ConvertTo-Json -Compress)
  }
  $env:PATH = "$testRoot\mock-bin-ff;$oldPath"

  # --- F1 (RED A): the required test-build is pending on the tip. No push is attempted at all;
  # --- the run reports sync-waiting, does not escalate, and exits 0.
  $f1 = New-FfFixture 'f1' 'Required status check "fleet-review" is expected.'
  Set-MockApi $f1 $rulesTwo '{"state":"pending","total_count":1,"statuses":[{"context":"test-build","state":"pending"}]}' $noRuns
  $env:MOCK_GH_DIR = $f1.dir
  $ra = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 0) "a pending required check must exit 0 (got $($script:lastExit): $ra)"
  Assert-True (-not (Test-Path "$($f1.dir)\hook-attempts.log")) 'a pending required check must not attempt the push at all'
  Assert-True ($ra.synced -eq $false -and $ra.kind -eq 'sync-waiting' -and $ra.escalate -eq $false) "a pending required check must report sync-waiting without escalating (got $($ra | ConvertTo-Json -Compress))"
  Assert-True (@($ra.waitingOn) -contains 'test-build') 'the result must name the pending context'
  Assert-True ("$($ra.to)" -and $f1.sha.StartsWith("$($ra.to)")) 'the result must carry the target sha'
  # Waiting has a ceiling: the memo remembers when this sha first waited, and past the stall limit
  # (default 120 min) the same pending check escalates as sync-stalled (still no push).
  $memoW = Get-Content "$testRoot\state\sentinel\sync-last-f1.json" -Raw | ConvertFrom-Json
  Assert-True ($memoW.kind -eq 'sync-waiting' -and $memoW.tenant -eq 'f1' -and $memoW.sha -eq $f1.sha -and "$($memoW.since)") "the waiting memo must record tenant, sha, kind and since (got $($memoW | ConvertTo-Json -Compress))"
  $ra2 = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $ra2.kind -eq 'sync-waiting' -and $ra2.escalate -eq $false) 'a second tick inside the limit is still a quiet wait'
  Set-MemoSince 119
  $rs0 = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $rs0.kind -eq 'sync-waiting') 'waiting 119 minutes is still under the limit'
  Set-MemoSince 121
  $rs = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 2) "a sha that has waited past the limit must exit 2 (got $($script:lastExit): $rs)"
  Assert-True ($rs.synced -eq $false -and $rs.kind -eq 'sync-stalled' -and $rs.escalate -eq $true -and @($rs.waitingOn) -contains 'test-build') "a stalled wait must escalate as sync-stalled (got $($rs | ConvertTo-Json -Compress))"
  Assert-True (-not (Test-Path "$($f1.dir)\hook-attempts.log")) 'a stalled pre-check wait still never pushes'
  # The clock only carries across consecutive ticks: a memo whose `at` is older than two ticks (~35 min) is a
  # different wait, so the clock restarts. Wait at T0, blocked at T0+30, pending again at T0+5h is a fresh
  # quiet wait, not a stall.
  Set-MemoAge -SinceMinutes 300 -AtMinutes 300
  $rg1 = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $rg1.kind -eq 'sync-waiting') "a memo last touched 5 hours ago restarts the clock (got $($rg1 | ConvertTo-Json -Compress))"
  Set-MemoAge -SinceMinutes 300 -AtMinutes 5
  $rg2 = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $rg2.kind -eq 'sync-stalled') 'a memo touched on the previous tick still carries its clock'
  Set-MockApi $f1 $rulesTwo '{"state":"failure","total_count":1,"statuses":[{"context":"test-build","state":"failure"}]}' $noRuns
  $rb1 = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($rb1.kind -eq 'sync-blocked') 'a failed check blocks'
  Assert-True (-not (Test-Path "$testRoot\state\sentinel\sync-last-f1.json")) 'a blocked tip clears the waiting memo'
  Set-MockApi $f1 $rulesTwo '{"state":"pending","total_count":1,"statuses":[{"context":"test-build","state":"pending"}]}' $noRuns
  $rg3 = Run-Sync @('-Tenant', 'f1', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $rg3.kind -eq 'sync-waiting') "pending again after a blocked tick is a fresh quiet wait (got $($rg3 | ConvertTo-Json -Compress))"

  # --- F2 (RED B): the rules and status lookups both fail (unknown); the push is tried, and the
  # --- remote says a check is in progress. Classified by text: sync-waiting, no escalation, exit 0.
  $f2 = New-FfFixture 'f2' 'Required status check "test-build" is in progress.'
  Set-MockApi $f2 $null $null $null
  $env:MOCK_GH_DIR = $f2.dir
  $rb = Run-Sync @('-Tenant', 'f2', '-Apply')
  Assert-True ($script:lastExit -eq 0) "an in-progress refusal must exit 0 (got $($script:lastExit): $rb)"
  Assert-True ((Get-LineCount "$($f2.dir)\hook-attempts.log") -eq 1) 'unknown lookups must still push as today (exactly one attempt)'
  Assert-True ($rb.synced -eq $false -and $rb.kind -eq 'sync-waiting' -and $rb.escalate -eq $false) "an in-progress refusal must classify as sync-waiting (got $($rb | ConvertTo-Json -Compress))"

  # --- F3 (RED C): every required context but fleet-review is green; the push is refused with
  # --- "is expected". One escalation, carrying the PR and the attest command; one PR created.
  $f3 = New-FfFixture 'f3' 'Required status check "fleet-review" is expected.'
  Set-MockApi $f3 $rulesTwo '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' $noRuns
  $env:MOCK_GH_DIR = $f3.dir
  $rc = Run-Sync @('-Tenant', 'f3', '-Apply')
  Assert-True ($script:lastExit -eq 2) "an unattested tip must exit 2 (got $($script:lastExit): $rc)"
  Assert-True ($rc.synced -eq $false -and $rc.kind -eq 'sync-unattested' -and $rc.escalate -eq $true) "an is-expected refusal must classify as sync-unattested (got $($rc | ConvertTo-Json -Compress))"
  Assert-True ("$($rc.prUrl)" -eq 'https://github.com/owner/repo/pull/501') 'the escalation must carry the reconciliation PR url'
  Assert-True ("$($rc.reason)" -match ('review-policy\.js attest --tenant f3 --pr 501 --head ' + $f3.sha)) 'the reason must carry the attest command for the PR and the tip sha'
  Assert-True ("$($rc.reason)" -match 'MERGE COMMIT') 'the reason must name the merge-commit alternative'
  Assert-True ("$($rc.reason)".Length -le 280 -and "$($rc.reason)".IndexOf('MERGE COMMIT') -lt "$($rc.reason)".IndexOf('review-policy.js')) "the reason must fit the Watchdog's 300-character body with the merge alternative first (len $("$($rc.reason)".Length))"
  Assert-True ((Get-LineCount "$($f3.dir)\hook-attempts.log") -eq 1) 'the first tick pushes once'
  Assert-True ((Get-LineCount "$($f3.dir)\pr-create-calls.log") -eq 1) 'exactly one reconciliation PR is created'
  $memo = Get-Content "$testRoot\state\sentinel\sync-last-f3.json" -Raw | ConvertFrom-Json
  Assert-True ("$($memo.sha)" -eq $f3.sha -and "$($memo.kind)" -eq 'sync-unattested' -and $memo.statusCount -eq 1 -and $memo.checkRunCount -eq 0 -and "$($memo.at)") "the evidence memo must record sha, kind, counts and time (got $($memo | ConvertTo-Json -Compress))"
  Assert-True ("$($memo.contexts)" -eq 'fleet-review,test-build') "the memo key must include the required contexts (got $($memo.contexts))"

  # --- F4 (RED D): the same sha with the same counts is not pushed again; same JSON, same PR,
  # --- still one `pr create`.
  $rd = Run-Sync @('-Tenant', 'f3', '-Apply')
  Assert-True ($script:lastExit -eq 2) 'the memoized unattested tip still exits 2'
  Assert-True ((Get-LineCount "$($f3.dir)\hook-attempts.log") -eq 1) 'the same sha and counts must not be pushed again'
  Assert-True (($rd | ConvertTo-Json -Compress) -eq ($rc | ConvertTo-Json -Compress)) "the memoized run must report the same JSON (got $($rd | ConvertTo-Json -Compress))"
  Assert-True ((Get-LineCount "$($f3.dir)\pr-create-calls.log") -eq 1) 'the memoized run must not create a second PR'
  # A new status on the tip (the attestation landing) changes the counts: the push is tried again.
  Set-MockApi $f3 $rulesTwo '{"state":"success","total_count":2,"statuses":[{"context":"test-build","state":"success"},{"context":"fleet-review","state":"success"}]}' $noRuns
  $null = Run-Sync @('-Tenant', 'f3', '-Apply')
  Assert-True ((Get-LineCount "$($f3.dir)\hook-attempts.log") -eq 2) 'a changed status count must push again'
  # The required contexts are part of the memo key: the same sha and counts under a changed ruleset pushes again.
  $null = Run-Sync @('-Tenant', 'f3', '-Apply')
  Assert-True ((Get-LineCount "$($f3.dir)\hook-attempts.log") -eq 2) 'the re-memoized tip with unchanged counts and contexts is not pushed'
  Set-MockApi $f3 $rulesThree '{"state":"success","total_count":2,"statuses":[{"context":"test-build","state":"success"},{"context":"fleet-review","state":"success"}]}' '{"total_count":1,"check_runs":[{"id":1,"name":"guards","status":"completed","conclusion":"success","started_at":"2026-09-30T10:00:00Z"}]}'
  $null = Run-Sync @('-Tenant', 'f3', '-Apply')
  Assert-True ((Get-LineCount "$($f3.dir)\hook-attempts.log") -eq 3) 'a changed required-contexts list must push again'

  # --- F5 (RED E): guards failed on the tip: nothing is pushed; sync-blocked escalates, naming it.
  $f5 = New-FfFixture 'f5' 'Required status check "fleet-review" is expected.'
  Set-MockApi $f5 $rulesThree '{"state":"failure","total_count":2,"statuses":[{"context":"test-build","state":"success"},{"context":"guards","state":"failure"}]}' $noRuns
  $env:MOCK_GH_DIR = $f5.dir
  $re = Run-Sync @('-Tenant', 'f5', '-Apply')
  Assert-True ($script:lastExit -eq 2) "a failed required check must exit 2 (got $($script:lastExit): $re)"
  Assert-True (-not (Test-Path "$($f5.dir)\hook-attempts.log")) 'a failed required check must not attempt the push'
  Assert-True ($re.synced -eq $false -and $re.kind -eq 'sync-blocked' -and $re.escalate -eq $true) "a failed required check must report sync-blocked (got $($re | ConvertTo-Json -Compress))"
  Assert-True (@($re.failedChecks) -contains 'guards') 'the result must name the failed context'

  # --- F6: a failing check RUN (not a status) blocks too, a completed-success run counts as green,
  # --- and an ABSENT fleet-review with everything else green still pushes (never pre-refuse on absent).
  $f6 = New-FfFixture 'f6'
  Set-MockApi $f6 $rulesThree '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' '{"total_count":1,"check_runs":[{"name":"guards","status":"completed","conclusion":"timed_out"}]}'
  $env:MOCK_GH_DIR = $f6.dir
  $rf = Run-Sync @('-Tenant', 'f6', '-Apply')
  Assert-True ($rf.kind -eq 'sync-blocked' -and @($rf.failedChecks) -contains 'guards') "a timed-out check run must block (got $($rf | ConvertTo-Json -Compress))"
  Set-MockApi $f6 $rulesThree '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' '{"total_count":1,"check_runs":[{"name":"guards","status":"completed","conclusion":"success"}]}'
  $rg = Run-Sync @('-Tenant', 'f6', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $rg.synced -eq $true) "an absent fleet-review with the rest green must still push (got $($rg | ConvertTo-Json -Compress))"

  # --- F6b: an unrecognised check-run conclusion is not "pending" (it would wait forever): the context
  # --- reads as unknown/absent and the push goes ahead.
  $f6b = New-FfFixture 'f6b'
  Set-MockApi $f6b $rulesThree '{"state":"success","total_count":2,"statuses":[{"context":"test-build","state":"success"},{"context":"fleet-review","state":"success"}]}' '{"total_count":1,"check_runs":[{"id":1,"name":"guards","status":"completed","conclusion":"some_future_conclusion","started_at":"2026-09-30T10:00:00Z"}]}'
  $env:MOCK_GH_DIR = $f6b.dir
  $rk = Run-Sync @('-Tenant', 'f6b', '-Apply')
  Assert-True ($rk.kind -ne 'sync-waiting' -and $rk.synced -eq $true) "an unrecognised conclusion must not read as pending (got $($rk | ConvertTo-Json -Compress))"
  # --- F6c: the live duplicate-suite shape. A rerun or superseded suite leaves several runs under one name;
  # --- the run id is monotonic, so the highest id is the newest, whatever started_at says. A NEWER cancelled
  # --- run blocks; an OLDER cancelled run under a newer green one does not.
  $dupRuns = '{"total_count":4,"check_runs":[' +
    '{"id":901,"name":"test-build","status":"completed","conclusion":"success","started_at":"2026-09-30T10:00:00Z"},' +
    '{"id":902,"name":"test-build","status":"completed","conclusion":"cancelled","started_at":"2026-09-30T10:05:00Z"},' +
    '{"id":911,"name":"guards","status":"completed","conclusion":"cancelled","started_at":"2026-09-30T10:09:00Z"},' +
    '{"id":912,"name":"guards","status":"completed","conclusion":"success","started_at":"2026-09-30T10:00:00Z"}]}'
  $f6c = New-FfFixture 'f6c'
  Set-MockApi $f6c $rulesThree '{"state":"success","total_count":1,"statuses":[{"context":"fleet-review","state":"success"}]}' $dupRuns
  $env:MOCK_GH_DIR = $f6c.dir
  $rl = Run-Sync @('-Tenant', 'f6c', '-Apply')
  Assert-True ($rl.kind -eq 'sync-blocked' -and @($rl.failedChecks) -contains 'test-build' -and @($rl.failedChecks) -notcontains 'guards') "the highest run id is the newest: a NEWER cancelled test-build blocks, while guards (green run has the higher id despite the earlier started_at) does not (got $($rl | ConvertTo-Json -Compress))"
  $dupRuns2 = $dupRuns.Replace('"id":902,"name":"test-build"', '"id":900,"name":"test-build"')
  Set-MockApi $f6c $rulesThree '{"state":"success","total_count":1,"statuses":[{"context":"fleet-review","state":"success"}]}' $dupRuns2.Replace('"id":911,"name":"guards"', '"id":913,"name":"guards"').Replace('"id":912,"name":"guards","status":"completed","conclusion":"success"', '"id":914,"name":"guards","status":"completed","conclusion":"success"')
  $rl2 = Run-Sync @('-Tenant', 'f6c', '-Apply')
  Assert-True ($rl2.synced -eq $true) "an older cancelled run under a newer green one must not block (got $($rl2 | ConvertTo-Json -Compress))"
  $f6d = New-FfFixture 'f6d'
  Set-MockApi $f6d $rulesTwo '{"state":"failure","total_count":1,"statuses":[{"context":"test-build","state":"failure"}]}' '{"total_count":1,"check_runs":[{"id":1,"name":"test-build","status":"completed","conclusion":"success","started_at":"2026-09-30T10:00:00Z"}]}'
  $env:MOCK_GH_DIR = $f6d.dir
  $rm = Run-Sync @('-Tenant', 'f6d', '-Apply')
  Assert-True ($rm.kind -eq 'sync-blocked' -and @($rm.failedChecks) -contains 'test-build') 'a status and a run sharing a name: the worse (failed status) wins'

  # --- F7: a refusal that is neither pending nor expected stays sync-refused (high, unchanged).
  $f7 = New-FfFixture 'f7' 'Cannot update this protected ref.'
  Set-MockApi $f7 $null $null $null
  $env:MOCK_GH_DIR = $f7.dir
  $rh = Run-Sync @('-Tenant', 'f7', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $rh.kind -eq 'sync-refused' -and $rh.escalate -eq $true -and "$($rh.pushError)" -match 'protected ref') "an unexplained refusal must stay sync-refused (got $($rh | ConvertTo-Json -Compress))"
  # F8: GitHub's real wording when the rule suite is not done: `N of 7 required status checks have not
  # succeeded: 1 expected.` names no context. With unknown lookups that reads as waiting (chosen: the
  # stall ceiling catches one that never settles), not as an unattested tip.
  $f8 = New-FfFixture 'f8' '- 4 of 7 required status checks have not succeeded: 1 expected.'
  Set-MockApi $f8 $null $null $null
  $env:MOCK_GH_DIR = $f8.dir
  $ri = Run-Sync @('-Tenant', 'f8', '-Apply')
  Assert-True ($ri.kind -eq 'sync-waiting' -and $ri.escalate -eq $false -and $script:lastExit -eq 0) "the real N-of-7 wording waits (got $($ri | ConvertTo-Json -Compress))"
  # F9: the refusal-text waiting path has the same ceiling.
  Set-MemoSince 121 -Tenant 'f8'
  $rj = Run-Sync @('-Tenant', 'f8', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $rj.kind -eq 'sync-stalled' -and $rj.escalate -eq $true) "a refusal-text wait past the limit escalates as sync-stalled (got $($rj | ConvertTo-Json -Compress))"
  Assert-True ((Get-LineCount "$($f8.dir)\hook-attempts.log") -eq 2) 'the refusal-text path pushes each tick (it has no pre-check evidence)'
  # F10: an expected context that is NOT the review status is not an unattested tip.
  $f10 = New-FfFixture 'f10' 'Required status check "test-build" is expected.'
  Set-MockApi $f10 $null $null $null
  $env:MOCK_GH_DIR = $f10.dir
  $rn = Run-Sync @('-Tenant', 'f10', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $rn.kind -eq 'sync-refused' -and $rn.escalate -eq $true) "an expected non-review context stays sync-refused (got $($rn | ConvertTo-Json -Compress))"
  # F11: the review context is the tenant's reviewStatus, not a hardcoded name.
  $f11 = New-FfFixture 'f11' 'Required status check "ci/review" is expected.' 'ci/review'
  Set-MockApi $f11 $null $null $null
  $env:MOCK_GH_DIR = $f11.dir
  $ro = Run-Sync @('-Tenant', 'f11', '-Apply')
  Assert-True ($ro.kind -eq 'sync-unattested' -and "$($ro.reason)" -match 'lacks ci/review') "the tenant's reviewStatus names the unattested context (got $($ro | ConvertTo-Json -Compress))"
  $f12 = New-FfFixture 'f12' 'Required status check "fleet-review" is expected.' 'ci/review'
  Set-MockApi $f12 $null $null $null
  $env:MOCK_GH_DIR = $f12.dir
  $rp = Run-Sync @('-Tenant', 'f12', '-Apply')
  Assert-True ($rp.kind -eq 'sync-refused') 'with a different reviewStatus, fleet-review being expected is not the review context'
  # F13 (fleet #274 QA): the memo is per tenant. Tenant B's blocked, waiting and synced outcomes must not
  # remove or overwrite tenant A's memo, or A's stall clock never accrues.
  $pendingStatus = '{"state":"pending","total_count":1,"statuses":[{"context":"test-build","state":"pending"}]}'
  $f13 = New-FfFixture 'f13' 'Required status check "fleet-review" is expected.'
  Set-MockApi $f13 $rulesTwo $pendingStatus $noRuns
  $env:MOCK_GH_DIR = $f13.dir
  $null = Run-Sync @('-Tenant', 'f13', '-Apply')
  Set-MemoSince 90 -Tenant 'f13'
  $memoA = Get-Content "$testRoot\state\sentinel\sync-last-f13.json" -Raw
  $f14 = New-FfFixture 'f14'
  $env:MOCK_GH_DIR = $f14.dir
  Set-MockApi $f14 $rulesTwo '{"state":"failure","total_count":1,"statuses":[{"context":"test-build","state":"failure"}]}' $noRuns
  $null = Run-Sync @('-Tenant', 'f14', '-Apply')
  Assert-True ((Test-Path "$testRoot\state\sentinel\sync-last-f13.json") -and (Get-Content "$testRoot\state\sentinel\sync-last-f13.json" -Raw) -eq $memoA) "tenant B's sync-blocked must not clear tenant A's waiting memo"
  Set-MockApi $f14 $rulesTwo $pendingStatus $noRuns
  $null = Run-Sync @('-Tenant', 'f14', '-Apply')
  Assert-True ((Get-Content "$testRoot\state\sentinel\sync-last-f13.json" -Raw) -eq $memoA) "tenant B's sync-waiting must not overwrite tenant A's memo"
  Set-MockApi $f14 $rulesTwo '{"state":"success","total_count":2,"statuses":[{"context":"test-build","state":"success"},{"context":"fleet-review","state":"success"}]}' $noRuns
  $rsync = Run-Sync @('-Tenant', 'f14', '-Apply')
  Assert-True ($rsync.synced -eq $true) "tenant B's push should go through (got $($rsync | ConvertTo-Json -Compress))"
  Assert-True ((Get-Content "$testRoot\state\sentinel\sync-last-f13.json" -Raw) -eq $memoA) "tenant B's successful sync must not remove tenant A's memo"
  $env:MOCK_GH_DIR = $f13.dir
  Set-MemoSince 121 -Tenant 'f13'
  $rA = Run-Sync @('-Tenant', 'f13', '-Apply')
  Assert-True ($rA.kind -eq 'sync-stalled') "tenant A's clock keeps accruing across tenant B's runs (got $($rA | ConvertTo-Json -Compress))"
  # F15: an unwritable memo is not fully silent: a warning on stderr, and the outcome is unchanged.
  $f15 = New-FfFixture 'f15' 'Required status check "fleet-review" is expected.'
  Set-MockApi $f15 $rulesTwo $pendingStatus $noRuns
  $env:MOCK_GH_DIR = $f15.dir
  [IO.Directory]::CreateDirectory("$testRoot\state\sentinel\sync-last-f15.json") | Out-Null
  $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $warnOut = & powershell -NoProfile -ExecutionPolicy Bypass -File "$testRoot\bin\sync-integration.ps1" -Tenant f15 -Apply 2>&1 | Out-String } finally { $ErrorActionPreference = $eap }
  Assert-True ($warnOut -match 'could not write sync memo' -and $warnOut -match '"kind":"sync-waiting"') "a failed memo write must warn on stderr and not change the outcome (got $warnOut)"
  $env:PATH = "$testRoot\mock-bin;$oldPath"
  Remove-Item Env:MOCK_GH_DIR -ErrorAction SilentlyContinue

  # ===== fleet #390 (owner ruling 2026-11-06): only a conflict or a red gate comes to Cory. While the open
  # ===== Reconcile PR (main into integration, the endzone orientation) is one the PR watcher will merge, this
  # ===== script holds it instead of escalating: clean, pending, or mergeability unknown on one run. It escalates
  # ===== a conflict, a red gate, a PR that is not a Reconcile PR, no PR at all (as today), and a hold that
  # ===== outlives its limit. Each case reads its own fixture `gh pr list` (MOCK_REC_DIR) over one diverged repo. =====
  [IO.Directory]::CreateDirectory("$testRoot\mock-bin-rec") | Out-Null
  Write-Utf8 "$testRoot\mock-bin-rec\gh.cmd" (
    '@echo off' + "`r`n" +
    'if "%1"=="pr" if "%2"=="list" goto :list' + "`r`n" +
    'if "%1"=="pr" if "%2"=="create" goto :create' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':list' + "`r`n" +
    'if exist "%MOCK_REC_DIR%\pr-list.json" (type "%MOCK_REC_DIR%\pr-list.json") else (echo [])' + "`r`n" +
    'exit /b 0' + "`r`n" +
    ':create' + "`r`n" +
    'echo %*>> "%MOCK_REC_DIR%\pr-create-calls.log"' + "`r`n" +
    'if defined MOCK_REC_FAIL_CREATE (echo gh: pull request create failed 1>&2 & exit /b 1)' + "`r`n" +
    'echo https://github.com/owner/repo6/pull/777' + "`r`n" +
    'exit /b 0' + "`r`n"
  )
  function New-EndzoneRepo {
    # main and integration each carry a commit the other lacks; -Merged then merges main into integration
    # the way the Reconcile PR does (a merge commit) and pushes it.
    param([string]$Name, [switch]$Merged)
    $remote = "$testRoot\remote-$Name.git"; $repo = "$testRoot\repo-$Name"
    Invoke-Git @('init', '--bare', '-q', $remote) | Out-Null
    Invoke-Git @('clone', '-q', $remote, $repo) | Out-Null
    Invoke-Git @('-C', $repo, 'config', 'user.email', 'a@b.com') | Out-Null
    Invoke-Git @('-C', $repo, 'config', 'user.name', 'a') | Out-Null
    Invoke-Git @('-C', $repo, 'checkout', '-q', '-b', 'main') | Out-Null
    Invoke-Git @('-C', $repo, 'commit', '-q', '--allow-empty', '-m', 'init') | Out-Null
    Invoke-Git @('-C', $repo, 'push', '-q', '-u', 'origin', 'main') | Out-Null
    Invoke-Git @('-C', $repo, 'checkout', '-q', '-b', 'integration') | Out-Null
    Write-Utf8 "$repo\integration-only.txt" 'integration content'
    Invoke-Git @('-C', $repo, 'add', '-A') | Out-Null
    Invoke-Git @('-C', $repo, 'commit', '-q', '-m', 'integration-only change') | Out-Null
    Invoke-Git @('-C', $repo, 'push', '-q', '-u', 'origin', 'integration') | Out-Null
    Invoke-Git @('-C', $repo, 'checkout', '-q', 'main') | Out-Null
    Write-Utf8 "$repo\main-only.txt" 'main content'
    Invoke-Git @('-C', $repo, 'add', '-A') | Out-Null
    Invoke-Git @('-C', $repo, 'commit', '-q', '-m', 'main-only change') | Out-Null
    Invoke-Git @('-C', $repo, 'push', '-q', 'origin', 'main') | Out-Null
    if ($Merged) {
      Invoke-Git @('-C', $repo, 'checkout', '-q', 'integration') | Out-Null
      Invoke-Git @('-C', $repo, 'merge', '-q', '--no-ff', '-m', 'Reconcile main into integration', 'main') | Out-Null
      Invoke-Git @('-C', $repo, 'push', '-q', 'origin', 'integration') | Out-Null
    }
    $repo
  }
  function Set-EndzoneTenant {
    param([string]$Name, [string]$Repo, [string[]]$CiGates = @('test-build', 'guards'))
    Write-Utf8 "$testRoot\tenants\$Name.json" (@{ name = $Name; repo = $Repo; github = 'owner/repo6'; defaultBranch = 'integration'; releaseBranch = 'main'; ciGates = $CiGates } | ConvertTo-Json -Compress)
  }
  $recSha = 'a' * 40
  function Set-RecPrList {
    # One open PR as `gh pr list --json` answers it: $Gates maps each ciGate to its CheckRun status and conclusion.
    param([string]$Dir, [string]$Mergeable = 'MERGEABLE', [string]$Head = 'main', [string]$Base = 'integration', [bool]$Draft = $false,
      [hashtable]$Gates = @{ 'test-build' = @('COMPLETED', 'SUCCESS'); 'guards' = @('COMPLETED', 'SUCCESS') }, [int]$Number = 2680, [string]$Sha = $recSha)
    [IO.Directory]::CreateDirectory($Dir) | Out-Null
    $runs = @(foreach ($name in $Gates.Keys) { [ordered]@{ __typename = 'CheckRun'; name = $name; status = $Gates[$name][0]; conclusion = $Gates[$name][1] } })
    $pr = [ordered]@{ number = $Number; url = "https://github.com/owner/repo6/pull/$Number"; isDraft = $Draft; isCrossRepository = $false; headRefName = $Head; baseRefName = $Base; headRefOid = $Sha; mergeable = $Mergeable; statusCheckRollup = $runs }
    Write-Utf8 "$Dir\pr-list.json" (ConvertTo-Json -InputObject @($pr) -Depth 6 -Compress)
  }
  function Invoke-Rec {
    # One applying tick of sync-integration for the tenant $Case over the diverged repo, reading that case's PR list.
    param([string]$Case)
    Set-EndzoneTenant -Name $Case -Repo $recRepo
    $env:MOCK_REC_DIR = "$testRoot\rec-$Case"
    [IO.Directory]::CreateDirectory($env:MOCK_REC_DIR) | Out-Null
    Run-Sync @('-Tenant', $Case, '-Apply')
  }
  [IO.Directory]::CreateDirectory("$testRoot\config") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\state\sentinel") | Out-Null
  $standingConfig = '{"schemaVersion":1,"exceptions":[],"standing":[{"kind":"reconcile","ruling":"test ruling"}]}'
  Write-Utf8 "$testRoot\config\review-exceptions.json" $standingConfig
  $recRepo = New-EndzoneRepo 'rec'
  $env:PATH = "$testRoot\mock-bin-rec;$oldPath"

  Set-RecPrList "$testRoot\rec-rp" -Gates @{ 'test-build' = @('COMPLETED', 'SUCCESS'); 'guards' = @('IN_PROGRESS', $null) }
  $rp = Invoke-Rec 'rp'
  Assert-True ($script:lastExit -eq 0 -and -not $rp.escalate -and $rp.kind -eq 'reconcile-held') "a clean Reconcile PR with a gate still running is held, not escalated (exit $($script:lastExit), got $($rp | ConvertTo-Json -Compress))"
  Assert-True (-not (Test-Path "$testRoot\rec-rp\pr-create-calls.log")) 'a held Reconcile PR is reused, never a second one created'

  Set-RecPrList "$testRoot\rec-rg"
  $rg = Invoke-Rec 'rg'
  Assert-True ($script:lastExit -eq 0 -and -not $rg.escalate -and $rg.kind -eq 'reconcile-held') "a clean, green Reconcile PR is held for the watcher's merge, not escalated (exit $($script:lastExit), got $($rg | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-rx" -Mergeable 'CONFLICTING'
  $rx = Invoke-Rec 'rx'
  Assert-True ($script:lastExit -eq 2 -and $rx.kind -eq 'branch-diverged' -and $rx.escalate -eq $true) "a conflicting Reconcile PR escalates branch-diverged (exit $($script:lastExit), got $($rx | ConvertTo-Json -Compress))"
  Assert-True ("$($rx.prUrl)" -eq 'https://github.com/owner/repo6/pull/2680') 'the conflict escalation names that Reconcile PR'

  Set-RecPrList "$testRoot\rec-rr" -Gates @{ 'test-build' = @('COMPLETED', 'SUCCESS'); 'guards' = @('COMPLETED', 'FAILURE') }
  $rr = Invoke-Rec 'rr'
  Assert-True ($script:lastExit -eq 2 -and $rr.kind -eq 'branch-diverged' -and $rr.escalate -eq $true) "a Reconcile PR with a red gate escalates branch-diverged (exit $($script:lastExit), got $($rr | ConvertTo-Json -Compress))"

  # No Reconcile PR: this run opens one, so the run is pending (held, no page) and starts the hold clock. The next runs
  # see the PR GitHub now lists and apply the normal verdict: a clean PR holds, a conflict escalates.
  [IO.Directory]::CreateDirectory("$testRoot\rec-rn") | Out-Null
  $rn = Invoke-Rec 'rn'
  Assert-True ($script:lastExit -eq 0 -and $rn.escalate -eq $false -and $rn.kind -eq 'reconcile-held' -and $rn.reconcilePr -eq 777) "a Reconcile PR this run opens is pending, not escalated (exit $($script:lastExit), got $($rn | ConvertTo-Json -Compress))"
  Assert-True (@(Get-Content "$testRoot\rec-rn\pr-create-calls.log").Count -eq 1) 'exactly one pr create for the missing Reconcile PR'
  $rnMemo = Get-Content "$testRoot\state\sentinel\reconcile-hold-rn.json" -Raw | ConvertFrom-Json
  Assert-True ($rnMemo.kind -eq 'pending' -and $rnMemo.pr -eq 777 -and "$($rnMemo.since)") "the run that opened the PR starts the hold clock (got $($rnMemo | ConvertTo-Json -Compress))"
  $mainSha = (Invoke-Git @('-C', $recRepo, 'rev-parse', 'origin/main')).Trim()
  Set-RecPrList "$testRoot\rec-rn" -Number 777 -Sha $mainSha
  $rn2 = Invoke-Rec 'rn'
  Assert-True ($script:lastExit -eq 0 -and -not $rn2.escalate) "the next run holds the clean PR it opened (exit $($script:lastExit), got $($rn2 | ConvertTo-Json -Compress))"
  Set-RecPrList "$testRoot\rec-rn" -Number 777 -Sha $mainSha -Mergeable 'CONFLICTING'
  $rn3 = Invoke-Rec 'rn'
  Assert-True ($script:lastExit -eq 2 -and $rn3.kind -eq 'branch-diverged' -and "$($rn3.prUrl)" -eq 'https://github.com/owner/repo6/pull/777') "a conflict on the PR it opened escalates on the next run (exit $($script:lastExit), got $($rn3 | ConvertTo-Json -Compress))"
  Assert-True (@(Get-Content "$testRoot\rec-rn\pr-create-calls.log").Count -eq 1) 'the listed PR is reused: still one pr create'

  # pr create fails: nothing was opened, so the run escalates as before and names the failure.
  [IO.Directory]::CreateDirectory("$testRoot\rec-rf") | Out-Null
  $env:MOCK_REC_FAIL_CREATE = '1'
  $rf = Invoke-Rec 'rf'
  Remove-Item Env:MOCK_REC_FAIL_CREATE -ErrorAction SilentlyContinue
  Assert-True ($script:lastExit -eq 2 -and $rf.kind -eq 'branch-diverged' -and $rf.escalate -eq $true -and "$($rf.reason)" -match 'opening the reconciliation PR failed') "when pr create fails the run escalates, naming the failure (exit $($script:lastExit), got $($rf | ConvertTo-Json -Compress))"
  Assert-True (Test-Path "$testRoot\rec-rf\pr-create-calls.log") 'the create was attempted'

  # The watcher cannot merge a PR this run opens (flag set): the run escalates as before.
  [IO.Directory]::CreateDirectory("$testRoot\rec-rwc") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\state\flags") | Out-Null
  Write-Utf8 "$testRoot\state\flags\pr-watch-off" 'test'
  $rwc = Invoke-Rec 'rwc'
  Remove-Item "$testRoot\state\flags\pr-watch-off" -ErrorAction SilentlyContinue
  Assert-True ($script:lastExit -eq 2 -and $rwc.kind -eq 'branch-diverged' -and "$($rwc.prUrl)" -eq 'https://github.com/owner/repo6/pull/777') "with the PR watcher off, a PR this run opens escalates as before (exit $($script:lastExit), got $($rwc | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-ru" -Mergeable 'UNKNOWN'
  $ru1 = Invoke-Rec 'ru'
  Assert-True ($script:lastExit -eq 0 -and -not $ru1.escalate) "mergeability unknown on the first run is held (exit $($script:lastExit), got $($ru1 | ConvertTo-Json -Compress))"
  $ru2 = Invoke-Rec 'ru'
  Assert-True ($script:lastExit -eq 2 -and $ru2.kind -eq 'branch-diverged') "mergeability still unknown on the second run in a row escalates (exit $($script:lastExit), got $($ru2 | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-ra"
  $memoSince = { param([int]$SinceMinutes, [int]$AtMinutes) @{ tenant = 'ra'; pr = 2680; sha = $recSha; kind = 'clean'; since = (Get-Date).ToUniversalTime().AddMinutes(-$SinceMinutes).ToString('o'); unknownRuns = 0; at = (Get-Date).ToUniversalTime().AddMinutes(-$AtMinutes).ToString('o') } | ConvertTo-Json -Compress }
  Write-Utf8 "$testRoot\state\sentinel\reconcile-hold-ra.json" (& $memoSince 130 15)
  $ra = Invoke-Rec 'ra'
  Assert-True ($script:lastExit -eq 2 -and $ra.kind -eq 'branch-diverged' -and "$($ra.reason)" -match 'has been clean for 1[3-9]\d min') "a Reconcile PR the watcher has not merged within the stall limit escalates (exit $($script:lastExit), got $($ra | ConvertTo-Json -Compress))"
  Write-Utf8 "$testRoot\state\sentinel\reconcile-hold-ra.json" (& $memoSince 130 60)
  $ra2 = Invoke-Rec 'ra'
  Assert-True ($script:lastExit -eq 0 -and -not $ra2.escalate) "a wait not touched within the last two ticks starts its clock again (exit $($script:lastExit), got $($ra2 | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-rw"
  [IO.Directory]::CreateDirectory("$testRoot\state\flags") | Out-Null
  Write-Utf8 "$testRoot\state\flags\pr-watch-off" 'test'
  $rw = Invoke-Rec 'rw'
  Remove-Item "$testRoot\state\flags\pr-watch-off" -ErrorAction SilentlyContinue
  Assert-True ($script:lastExit -eq 2 -and $rw.kind -eq 'branch-diverged') "with the PR watcher switched off nothing would merge a clean Reconcile PR, so it escalates (exit $($script:lastExit), got $($rw | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-rs"
  Write-Utf8 "$testRoot\config\review-exceptions.json" '{"schemaVersion":1,"exceptions":[]}'
  $rs = Invoke-Rec 'rs'
  Write-Utf8 "$testRoot\config\review-exceptions.json" $standingConfig
  Assert-True ($script:lastExit -eq 2 -and $rs.kind -eq 'branch-diverged') "without the standing reconcile exception the watcher will not merge, so it escalates (exit $($script:lastExit), got $($rs | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-rh" -Head 'fleet/12-thing'
  $rh = Invoke-Rec 'rh'
  Assert-True ($script:lastExit -eq 2 -and $rh.kind -eq 'branch-diverged') "a PR from another branch is not a Reconcile PR, so it escalates (exit $($script:lastExit), got $($rh | ConvertTo-Json -Compress))"

  Set-RecPrList "$testRoot\rec-rd" -Draft $true
  $rd = Invoke-Rec 'rd'
  Assert-True ($script:lastExit -eq 2 -and $rd.kind -eq 'branch-diverged') "a draft Reconcile PR is not held, so it escalates (exit $($script:lastExit), got $($rd | ConvertTo-Json -Compress))"

  # --- once integration carries main nothing diverged remains: no escalation at all (the watcher's merge landed).
  $r2Repo = New-EndzoneRepo 'r2' -Merged
  Set-EndzoneTenant -Name 'r2' -Repo $r2Repo
  New-Item -ItemType Directory -Force "$testRoot\state\sentinel" | Out-Null
  Set-Content "$testRoot\state\sentinel\reconcile-hold-r2.json" '{"pr":1,"since":"2026-01-01T00:00:00Z","at":"2026-01-01T00:00:00Z"}'
  $r2 = Run-Sync @('-Tenant', 'r2', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and -not $r2.escalate) "once integration carries main nothing escalates (got $($r2 | ConvertTo-Json -Compress))"
  Assert-True (-not (Test-Path "$testRoot\state\sentinel\reconcile-hold-r2.json")) 'once integration carries main the reconcile hold memo is cleared'

  # --- sync-unattested: a pure fast-forward the ruleset refuses for want of fleet-review on main's tip opens the
  # same Reconcile PR. Held the same way when the PR is clean; escalated as today when it conflicts.
  $env:PATH = "$testRoot\mock-bin-ff;$oldPath"
  foreach ($case in @(@{ name = 'uh'; mergeable = 'MERGEABLE' }, @{ name = 'uc'; mergeable = 'CONFLICTING' })) {
    $fx = New-FfFixture $case.name 'Required status check "fleet-review" is expected.' 'fleet-review'
    Write-Utf8 "$testRoot\tenants\$($case.name).json" (@{ name = $case.name; repo = $fx.repo; github = 'owner/repo'; defaultBranch = 'main'; releaseBranch = 'integration'; reviewStatus = 'fleet-review'; ciGates = @('test-build', 'guards') } | ConvertTo-Json -Compress)
    Set-MockApi $fx $rulesTwo '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' $noRuns
    $env:MOCK_GH_DIR = $fx.dir
    Write-Utf8 "$($fx.dir)\pr-open.json" ('[{"number":2680,"url":"https://github.com/owner/repo/pull/2680","isDraft":false,"isCrossRepository":false,"headRefName":"integration","baseRefName":"main","headRefOid":"' + $fx.sha + '","mergeable":"' + $case.mergeable + '","statusCheckRollup":[{"__typename":"CheckRun","name":"test-build","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"guards","status":"COMPLETED","conclusion":"SUCCESS"}]}]')
    $out = Run-Sync @('-Tenant', $case.name, '-Apply')
    Assert-True (Test-Path "$($fx.dir)\hook-attempts.log") "$($case.name): the push was attempted and refused, so the unattested path ran"
    if ($case.mergeable -eq 'MERGEABLE') {
      Assert-True ($script:lastExit -eq 0 -and -not $out.escalate -and $out.kind -eq 'reconcile-held') "a clean Reconcile PR holds the sync-unattested escalation too (exit $($script:lastExit), got $($out | ConvertTo-Json -Compress))"
    } else {
      Assert-True ($script:lastExit -eq 2 -and $out.kind -eq 'sync-unattested' -and $out.escalate -eq $true) "a conflicting Reconcile PR keeps the sync-unattested escalation (exit $($script:lastExit), got $($out | ConvertTo-Json -Compress))"
    }
  }
  # The fast-forward path opens its Reconcile PR this run too: that run is pending, so a routine promotion does not page.
  $env:PATH = "$testRoot\mock-bin-ff;$oldPath"
  $unFx = New-FfFixture 'un' 'Required status check "fleet-review" is expected.' 'fleet-review'
  Write-Utf8 "$testRoot\tenants\un.json" (@{ name = 'un'; repo = $unFx.repo; github = 'owner/repo'; defaultBranch = 'main'; releaseBranch = 'integration'; reviewStatus = 'fleet-review'; ciGates = @('test-build', 'guards') } | ConvertTo-Json -Compress)
  Set-MockApi $unFx $rulesTwo '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' $noRuns
  $env:MOCK_GH_DIR = $unFx.dir
  $un = Run-Sync @('-Tenant', 'un', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $un.escalate -eq $false -and $un.kind -eq 'reconcile-held' -and $un.reconcilePr -eq 501) "a Reconcile PR the fast-forward path opens this run is pending, not escalated (exit $($script:lastExit), got $($un | ConvertTo-Json -Compress))"
  Assert-True (@(Get-Content "$($unFx.dir)\pr-create-calls.log").Count -eq 1) 'exactly one pr create on the fast-forward path'
  # --- fleet #468 ruling 4: a same-tree tip is answered quietly only when the remote refuses it for required status checks
  # --- the fleet cannot post. An absent or unattested status is still pushed or escalated as before; a file change is never silenced.
  $gh013 = 'error: GH013: Repository rule violations found for refs/heads/integration. - 2 of 2 required status checks are expected.'
  # EQ1: the remote refuses for checks nobody can post, and no gh lookup is readable: quiet, one attempt, no memo, no PR.
  $eq1 = New-FfFixture 'eq1' $gh013 -Empty
  $env:MOCK_GH_DIR = $eq1.dir
  $q1 = Run-Sync @('-Tenant', 'eq1', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $q1.synced -eq $false -and -not $q1.escalate -and "$($q1.reason)" -match 'nothing to bring back' -and "$($q1.reason)" -match 'required status checks that are not on its tip') "EQ1: a same-tree tip refused for required checks nobody can post is answered quietly, exit 0 (exit $($script:lastExit), got $($q1 | ConvertTo-Json -Compress))"
  Assert-True ((Get-LineCount "$($eq1.dir)\hook-attempts.log") -eq 1) 'EQ1: exactly one push attempt is logged'
  Assert-True (-not (Test-Path "$testRoot\state\sentinel\sync-last-eq1.json")) 'EQ1: no sync-last memo is written'
  Assert-True (-not (Test-Path "$($eq1.dir)\pr-create-calls.log")) 'EQ1: no reconciliation PR is created'
  # EQ2: the fleet's own review status is what is missing: the same tree gets F3's answer, sync-unattested with the memo.
  $eq2 = New-FfFixture 'eq2' 'Required status check "fleet-review" is expected.' -Empty
  Set-MockApi $eq2 $rulesTwo '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' $noRuns
  $env:MOCK_GH_DIR = $eq2.dir
  # As F3 runs, before the standing reconcile exception is configured: no exception, so a PR this run opens is not held.
  Write-Utf8 "$testRoot\config\review-exceptions.json" '{"schemaVersion":1,"exceptions":[]}'
  $q2 = Run-Sync @('-Tenant', 'eq2', '-Apply')
  Write-Utf8 "$testRoot\config\review-exceptions.json" $standingConfig
  Assert-True ($script:lastExit -eq 2 -and $q2.synced -eq $false -and $q2.kind -eq 'sync-unattested' -and $q2.escalate -eq $true) "EQ2: a same-tree tip refused for fleet-review is sync-unattested, exit 2 (exit $($script:lastExit), got $($q2 | ConvertTo-Json -Compress))"
  $memo2 = if (Test-Path "$testRoot\state\sentinel\sync-last-eq2.json") { Get-Content "$testRoot\state\sentinel\sync-last-eq2.json" -Raw | ConvertFrom-Json } else { $null }
  Assert-True ("$($memo2.kind)" -eq 'sync-unattested' -and "$($memo2.sha)" -eq $eq2.sha) 'EQ2: the evidence memo is written for the tip, as F3 writes it'
  # EQ3: no fleet-review status on the tip (endzone's real case) and the remote accepts it: pushed.
  $eq3 = New-FfFixture 'eq3' -Empty
  Set-MockApi $eq3 $rulesTwo '{"state":"success","total_count":1,"statuses":[{"context":"test-build","state":"success"}]}' $noRuns
  $env:MOCK_GH_DIR = $eq3.dir
  $q3 = Run-Sync @('-Tenant', 'eq3', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $q3.synced -eq $true) "EQ3: an absent fleet-review status on a same-tree tip is not a reason to hold the push (exit $($script:lastExit), got $($q3 | ConvertTo-Json -Compress))"
  Assert-True ((Invoke-Git @('--git-dir', "$testRoot\remote-eq3.git", 'rev-parse', 'main')).Trim() -eq $eq3.sha) 'EQ3: the remote default branch now holds the release tip'
  # EQ4: a refusal that is not about status checks on a same-tree tip stays an escalation.
  $eq4 = New-FfFixture 'eq4' 'Cannot update this protected ref.' -Empty
  Set-MockApi $eq4 $null $null $null
  $env:MOCK_GH_DIR = $eq4.dir
  $q4 = Run-Sync @('-Tenant', 'eq4', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $q4.kind -eq 'sync-refused' -and $q4.escalate -eq $true) "EQ4: a same-tree tip refused for a protected ref is sync-refused, exit 2 (exit $($script:lastExit), got $($q4 | ConvertTo-Json -Compress))"
  # EQ5: the remote cannot be reached at push time (the fetch fails and the remote-tracking refs stay): not a status refusal, so escalated.
  $eq5 = New-FfFixture 'eq5' -Empty
  Set-MockApi $eq5 $null $null $null
  $env:MOCK_GH_DIR = $eq5.dir
  Invoke-Git @('-C', $eq5.repo, 'remote', 'set-url', 'origin', "$testRoot\missing-eq5.git") | Out-Null
  $q5 = Run-Sync @('-Tenant', 'eq5', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $q5.kind -eq 'sync-refused' -and $q5.escalate -eq $true -and "$($q5.pushError)" -ne '') "EQ5: a same-tree tip whose push cannot reach the remote is sync-refused, exit 2 (exit $($script:lastExit), got $($q5 | ConvertTo-Json -Compress))"
  # EQ6: a dry run of a same-tree tip answers as origin/master does.
  $eq6 = New-FfFixture 'eq6' -Empty
  $q6 = Run-Sync @('-Tenant', 'eq6')
  Assert-True ($script:lastExit -eq 0 -and $q6.dryRun -eq $true -and $q6.wouldFastForward -eq 1 -and $q6.synced -eq $false) "EQ6: a dry run of a same-tree tip still reports wouldFastForward and dryRun (exit $($script:lastExit), got $($q6 | ConvertTo-Json -Compress))"
  # EQ7: a tip that changes a file is never silenced, even when refused for the same checks.
  $eq7 = New-FfFixture 'eq7' $gh013
  Set-MockApi $eq7 $null $null $null
  $env:MOCK_GH_DIR = $eq7.dir
  $q7 = Run-Sync @('-Tenant', 'eq7', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $q7.kind -eq 'sync-refused' -and $q7.escalate -eq $true) "EQ7: a file-changing tip refused for required checks is sync-refused, exit 2 (exit $($script:lastExit), got $($q7 | ConvertTo-Json -Compress))"
  Assert-True ((Get-LineCount "$($eq7.dir)\hook-attempts.log") -eq 1) 'EQ7: exactly one push attempt is logged'
  # EQ8: a same-tree refusal that also names another violated rule is not status-check-only: it still escalates.
  $eq8 = New-FfFixture 'eq8' ("- Cannot update this protected ref.`n- 2 of 2 required status checks are expected.") -Empty
  Set-MockApi $eq8 $null $null $null
  $env:MOCK_GH_DIR = $eq8.dir
  $q8 = Run-Sync @('-Tenant', 'eq8', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $q8.kind -eq 'sync-refused' -and $q8.escalate -eq $true) "EQ8: a same-tree refusal that also names a protected ref is sync-refused, exit 2 (exit $($script:lastExit), got $($q8 | ConvertTo-Json -Compress))"
  # EQ9: the statelite refusal as GitHub prints it: one rule per line, a URL line and a blank line. Quiet.
  $eq9 = New-FfFixture 'eq9' ("error: GH013: Repository rule violations found for refs/heads/integration.`nReview all repository rules at https://github.com/andydarknessb/stat-elite/rules?ref=refs%2Fheads%2Fintegration`n`n- 2 of 2 required status checks are expected.") -Empty
  Set-MockApi $eq9 $null $null $null
  $env:MOCK_GH_DIR = $eq9.dir
  $q9 = Run-Sync @('-Tenant', 'eq9', '-Apply')
  Assert-True ($script:lastExit -eq 0 -and $q9.synced -eq $false -and -not $q9.escalate -and "$($q9.reason)" -match 'nothing to bring back' -and "$($q9.reason)" -match 'not on its tip') "EQ9: the statelite refusal on a same-tree tip is answered quietly, exit 0 (exit $($script:lastExit), got $($q9 | ConvertTo-Json -Compress))"
  Assert-True ((Get-LineCount "$($eq9.dir)\hook-attempts.log") -eq 1) 'EQ9: exactly one push attempt is logged'
  # EQ10: one rule is another refusal and the status line is one of two missing: still escalates.
  $eq10 = New-FfFixture 'eq10' ("- Changes must be made through a pull request.`n- 1 of 2 required status checks are expected.") -Empty
  Set-MockApi $eq10 $null $null $null
  $env:MOCK_GH_DIR = $eq10.dir
  $q10 = Run-Sync @('-Tenant', 'eq10', '-Apply')
  Assert-True ($script:lastExit -eq 2 -and $q10.kind -eq 'sync-refused' -and $q10.escalate -eq $true) "EQ10: a same-tree refusal that also names a pull-request rule is sync-refused, exit 2 (exit $($script:lastExit), got $($q10 | ConvertTo-Json -Compress))"
  $env:PATH = "$testRoot\mock-bin;$oldPath"
  Remove-Item Env:MOCK_REC_DIR, Env:MOCK_GH_DIR -ErrorAction SilentlyContinue

  Write-Output 'sync-integration tests passed'
} finally {
  $env:PATH = $oldPath
  $resolved = [IO.Path]::GetFullPath($testRoot)
  $expectedPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()) + 'fleet-sync-test-'
  if ($resolved.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Directory]::Exists($resolved)) {
    # git marks pack/idx files read-only; IO.Directory.Delete refuses those, so clear
    # attributes first and fall back to Remove-Item, which does its own clearing.
    try { Get-ChildItem -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = 'Normal' } catch {} } } catch {}
    try { [IO.Directory]::Delete($resolved, $true) } catch { try { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue } catch {} }
  }
}
