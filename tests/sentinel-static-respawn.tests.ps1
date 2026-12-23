$ErrorActionPreference = 'Stop'

# fleet #121 (2026-09-23 22:02Z to 09-24 14:06Z): a rotation's relaunch failed, and
# sentinel-check's Do-Respawn picked the newest daemon row named pl-endzone - job
# e505d7fb, created 2026-08-25 - and ran `claude respawn` on it. respawn replays the
# job's frozen respawnFlags (--model claude-opus-5 --effort xhigh), bypassing
# launch.ps1's pin map, the role file's effort and the roster. pl-endzone ran 16h on
# the wrong model with no roster row. A static session is now respawned only when its
# daemon job is the live roster's job and its frozen flags match what launch.ps1 passes
# today; otherwise it is stopped and relaunched through launch.ps1 -FromRoster.

$script:failures = @()
function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { $script:failures += $Message; Write-Output "FAIL: $Message" } }
function Write-Utf8 { param([string]$Path, [string]$Text) [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

$sourceRoot = Split-Path -Parent $PSScriptRoot
# fleet #477: the expected defaults come from config/models.json, never from a literal in this suite.
$modelIndex = Get-Content "$sourceRoot\config\models.json" -Raw -Encoding UTF8 | ConvertFrom-Json
$opusId = $modelIndex.opus
$sonnetId = $modelIndex.sonnet
# the short form Resolve-LaunchModel builds from that id: claude-sonnet-5-6 is sonnet-5.6.
$sonnetToken = 'sonnet-' + (($sonnetId -replace '^claude-sonnet-', '') -replace '-', '.')
$opusToken = 'opus-' + (($opusId -replace '^claude-opus-', '') -replace '-', '.')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("fleet-sentinel-static-test-" + [guid]::NewGuid().ToString('N'))
$oldPath = $env:PATH
$oldProfile = $env:USERPROFILE

function Set-Job { param([string]$Id, [string[]]$Flags)
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\$Id") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\$Id\state.json" (([ordered]@{ detail = ''; waitingFor = ''; createdAt = '2026-08-25T00:00:00Z'; respawnFlags = @($Flags) }) | ConvertTo-Json -Compress)
}
function Set-LiveRoster { param([string]$Json) Write-Utf8 "$testRoot\state\roster.json" $Json }
function Get-Calls { if (Test-Path "$testRoot\calls.txt") { @(Get-Content "$testRoot\calls.txt" | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) } else { @() } }
function Get-LaunchReasons { if (Test-Path "$testRoot\launch-reasons.txt") { @(Get-Content "$testRoot\launch-reasons.txt" | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) } else { @() } }   # fleet #392: `name|reason` per launch.ps1 call
function Reset-CallsOnly { Remove-Item "$testRoot\calls.txt", "$testRoot\pid-counter.txt", "$testRoot\launch-reasons.txt" -ErrorAction SilentlyContinue }
function Reset-Calls { Remove-Item "$testRoot\calls.txt", "$testRoot\pid-counter.txt", "$testRoot\launch-reasons.txt", "$testRoot\state\sentinel\respawn-streak.json" -ErrorAction SilentlyContinue }   # fleet #257: the respawn streak is per case, not per suite
function Run-Check { param([switch]$Apply) $out = if ($Apply) { & "$testRoot\bin\sentinel-check.ps1" -Apply | Out-String } else { & "$testRoot\bin\sentinel-check.ps1" | Out-String }; $out | ConvertFrom-Json }

try {
  foreach ($dir in 'bin','agents','config','tenants','state','state/heartbeats','state/sentinel','state/skip','profile/.claude/jobs','repo','mock-bin') {
    [IO.Directory]::CreateDirectory((Join-Path $testRoot $dir)) | Out-Null
  }
  foreach ($f in '_common.ps1', 'sentinel-check.ps1', 'pause.ps1') { [IO.File]::Copy("$sourceRoot\bin\$f", "$testRoot\bin\$f") }
  [IO.File]::Copy("$sourceRoot\config\models.json", "$testRoot\config\models.json")
  Write-Utf8 "$testRoot\agents\project-lead.md" "---`nname: project-lead`nmodel: opus`neffort: high`n---`nLead."
  Write-Utf8 "$testRoot\roster.json" ('{"cap":6,"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","parent":"dispatcher","cwd":' + ("$testRoot\repo" | ConvertTo-Json) + ',"prompt":"lead"}]}')
  # The relaunch pre-flight asks the same trust question launch.ps1 does (fleet #104).
  [IO.Directory]::CreateDirectory("$testRoot\profile") | Out-Null
  [IO.File]::WriteAllText("$testRoot\profile\.claude.json", ('{"projects":{' + ($testRoot | ConvertTo-Json) + ':{"hasTrustDialogAccepted":true}}}'), (New-Object Text.UTF8Encoding $false))
  Write-Utf8 "$testRoot\tenants\test.json" ('{"name":"test","github":"owner/repo","defaultBranch":"master","branchPrefix":"fleet/","repo":' + ("$testRoot\repo" | ConvertTo-Json) + '}')
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{},"prs":{}}'
  Write-Utf8 "$testRoot\state\heartbeats\pl-test.json" (ConvertTo-Json @{ at = (Get-Date).ToUniversalTime().AddHours(-3).ToString('o') } -Compress)

  # claude: `agents` lists one pl-test row whose pid moves after a respawn (so the
  # ticket-85 verification sees a real restart); respawn and stop are logged.
  $mockClaude = @'
param([string]$Verb, [string]$Arg1)
$root = 'TESTROOT'
if ($Verb -eq 'agents') {
  $n = 0; if (Test-Path "$root\pid-counter.txt") { $n = [int]((Get-Content "$root\pid-counter.txt" -Raw).Trim()) }
  $state = if ($env:MOCK_ROW_STATE) { $env:MOCK_ROW_STATE } else { 'working' }
  $rowName = if ($env:MOCK_ROW_NAME) { $env:MOCK_ROW_NAME } else { 'pl-test' }
  $pidText = if ($env:MOCK_ROW_NOPID -eq '1') { 'null' } else { "$(500 + $n)" }
  Write-Output ('[{"id":"' + $env:MOCK_ROW_ID + '","name":"' + $rowName + '","state":"' + $state + '","status":"idle","pid":' + $pidText + ',"startedAt":"2026-09-24T00:00:00Z"}]')
  exit 0
}
[IO.File]::AppendAllText("$root\calls.txt", "claude $Verb $Arg1`r`n")
if ($Verb -eq 'respawn') { $n = 0; if (Test-Path "$root\pid-counter.txt") { $n = [int]((Get-Content "$root\pid-counter.txt" -Raw).Trim()) }; Set-Content "$root\pid-counter.txt" ($n + 1) -Encoding ASCII }
exit 0
'@
  Write-Utf8 "$testRoot\mock-bin\mock-claude.ps1" ($mockClaude.Replace('TESTROOT', $testRoot))
  Write-Utf8 "$testRoot\mock-bin\claude.cmd" ('@echo off' + "`r`n" + 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + $testRoot + '\mock-bin\mock-claude.ps1" %1 %2' + "`r`n" + 'exit /b 0' + "`r`n")
  Write-Utf8 "$testRoot\mock-bin\gh.cmd" ('@echo off' + "`r`n" + 'echo []' + "`r`n" + 'exit /b 0' + "`r`n")
  # launch.ps1 is the door the relaunch must go through; the mock logs the call.
  $mockLaunch = @'
param([string]$FromRoster, [string]$Model, [switch]$Force, [string]$Reason)
$modelMark = if ($Model) { "|$Model" } else { '' }
[IO.File]::AppendAllText('TESTROOT\calls.txt', "launch $FromRoster$modelMark`r`n")
[IO.File]::AppendAllText('TESTROOT\launch-reasons.txt', "$FromRoster|$Reason`r`n")
if ($env:MOCK_LAUNCH_FAIL -eq '1') { Write-Output '{"launched":false,"reason":"workspace not trusted"}'; exit 7 }
$launchedId = if ($env:MOCK_LAUNCH_JOBID) { $env:MOCK_LAUNCH_JOBID } else { 'job-new' }
Write-Output ('{"launched":true,"name":"' + $FromRoster + '","jobId":"' + $launchedId + '","sessionId":"sess-new"}')
exit 0
'@
  Write-Utf8 "$testRoot\bin\launch.ps1" ($mockLaunch.Replace('TESTROOT', $testRoot))

  $env:PATH = "$testRoot\mock-bin;$oldPath"
  $env:USERPROFILE = "$testRoot\profile"
  $env:FLEET_RESPAWN_VERIFY_MS = '50'
  $env:FLEET_RESPAWN_VERIFY_POLL_MS = '10'
  $currentFlags = @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', $sonnetId, '--effort', 'high')
  $frozenFlags = @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', 'claude-opus-5', '--effort', 'xhigh')
  $activeRow = '{"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","status":"active","jobId":"job-p","model":""}]}'

  # S1 (control): the roster's own job, flags as launch.ps1 passes them today: claude respawn keeps its history.
  $env:MOCK_ROW_ID = 'job-p'
  Set-Job 'job-p' $currentFlags
  Set-LiveRoster $activeRow
  Reset-Calls
  $s1 = Run-Check -Apply
  Assert-True (@($s1.respawned | Where-Object { $_.name -eq 'pl-test' }).Count -eq 1) "S1: a stale lead on current flags is respawned (got $($s1 | ConvertTo-Json -Compress -Depth 4))"
  Assert-True ((Get-Calls) -contains 'claude respawn job-p' -and -not (@(Get-Calls) -match '^launch')) "S1: through claude respawn, not the launch door (calls: $(@(Get-Calls) -join '; '))"
  Assert-True (@($s1.respawned | Where-Object { $_.name -eq 'pl-test' -and "$($_.reason)" -ne '' }).Count -eq 1) 'S1: the respawn record names its reason (fleet #392)'

  # S2: the roster's job, but its frozen flags predate a model/effort ruling: stop it and relaunch through the door.
  Set-Job 'job-p' $frozenFlags
  Reset-Calls
  $s2 = Run-Check -Apply
  $calls2 = @(Get-Calls)
  Assert-True (-not ($calls2 -contains 'claude respawn job-p')) "S2: frozen flags must never be replayed (calls: $($calls2 -join '; '))"
  Assert-True ($calls2 -contains 'claude stop job-p' -and $calls2 -contains 'launch pl-test') "S2: the stale job is stopped and pl-test relaunched from the roster (calls: $($calls2 -join '; '))"
  Assert-True ([array]::IndexOf($calls2, 'claude stop job-p') -lt [array]::IndexOf($calls2, 'launch pl-test')) 'S2: stop comes before the launch'
  $r2 = @($s2.respawned | Where-Object { $_.name -eq 'pl-test' })[0]
  Assert-True ($r2 -and "$($r2.via)" -eq 'launch' -and "$($r2.jobId)" -eq 'job-new' -and "$($r2.reason)" -match 'claude-opus-5\b' -and "$($r2.reason)".Contains($sonnetId)) "S2: the report says it relaunched, names the new job and both flag sets: $($r2 | ConvertTo-Json -Compress)"
  # fleet #392: a relaunch that stands in for a respawn passes respawn-fallback to the door, which records it on the roster row.
  Assert-True ((@(Get-LaunchReasons)) -contains 'pl-test|respawn-fallback') "S2: the relaunch must pass the reason respawn-fallback to launch.ps1 (got: $(@(Get-LaunchReasons) -join '; '))"

  # S3 (the incident): no active live-roster row at all. The newest daemon row is a stale job; relaunch, never respawn.
  $env:MOCK_ROW_ID = 'job-old'
  Set-Job 'job-old' $currentFlags
  Set-LiveRoster '{"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","status":"retired","jobId":"job-p"}]}'
  Reset-Calls
  $s3 = Run-Check -Apply
  $calls3 = @(Get-Calls)
  Assert-True (-not ($calls3 -contains 'claude respawn job-old') -and $calls3 -contains 'launch pl-test') "S3: with no active roster row the launch door relaunches (calls: $($calls3 -join '; '))"
  Assert-True ("$(@($s3.respawned | Where-Object { $_.name -eq 'pl-test' })[0].reason)" -match 'no active live-roster row') 'S3: the reason names the missing roster row'
  Assert-True ((@(Get-LaunchReasons)) -contains 'pl-test|respawn-fallback') "S3: the fallback relaunch names respawn-fallback (got: $(@(Get-LaunchReasons) -join '; '))"

  # S4: the roster's active row names another job than the daemon's newest row.
  Set-LiveRoster $activeRow
  Reset-Calls
  $s4 = Run-Check -Apply
  Assert-True (-not (@(Get-Calls) -contains 'claude respawn job-old') -and (@(Get-Calls) -contains 'launch pl-test')) "S4: a daemon job that is not the roster's is relaunched, not respawned (calls: $(@(Get-Calls) -join '; '))"

  # S5: the launch door refuses: respawn-failed, which feeds the watchdog's launch-retry cap.
  $env:MOCK_LAUNCH_FAIL = '1'
  Reset-Calls
  $s5 = Run-Check -Apply
  Assert-True (@($s5.respawnFailed | Where-Object { $_.name -eq 'pl-test' -and "$($_.reason)" -match 'workspace not trusted' }).Count -eq 1) "S5: a refused relaunch is respawn-failed with the door's reason (got $($s5.respawnFailed | ConvertTo-Json -Compress))"
  Assert-True (@($s5.respawned | Where-Object { $_.name -eq 'pl-test' }).Count -eq 0) 'S5: a refused relaunch is not reported respawned'
  Remove-Item Env:MOCK_LAUNCH_FAIL

  # S6: shadow (no -Apply) proposes the relaunch and runs nothing.
  Reset-Calls
  $s6 = Run-Check
  Assert-True (@(Get-Calls).Count -eq 0) "S6: a read-only tick runs nothing (calls: $(@(Get-Calls) -join '; '))"
  Assert-True ("$(@($s6.respawned | Where-Object { $_.name -eq 'pl-test' })[0].via)" -eq 'launch') 'S6: the proposal says it would go through the launch door'

  # S7: a stopped static (no pid to stop) on frozen flags relaunches without a stop call.
  $env:MOCK_ROW_ID = 'job-p'
  $env:MOCK_ROW_STATE = 'stopped'
  Set-Job 'job-p' $frozenFlags
  Reset-Calls
  $s7 = Run-Check -Apply
  Assert-True ((@(Get-Calls) -contains 'launch pl-test') -and -not (@(Get-Calls) -contains 'claude respawn job-p')) "S7: a stopped static on frozen flags relaunches (calls: $(@(Get-Calls) -join '; '))"
  Assert-True ((@(Get-LaunchReasons)) -contains 'pl-test|respawn-fallback') "S7: the relaunch names respawn-fallback (got: $(@(Get-LaunchReasons) -join '; '))"
  Remove-Item Env:MOCK_ROW_STATE

  # S8: a role launch.ps1 pins no model for (the dispatcher runs its role file's `model:
  # sonnet` alias). The CLI still records the resolved id in respawnFlags, so a frozen
  # claude-sonnet-5 is the role's own model and respawns; a frozen other family relaunches.
  Write-Utf8 "$testRoot\agents\dispatcher.md" "---`nname: dispatcher`nmodel: sonnet`neffort: low`n---`nDispatcher."
  Write-Utf8 "$testRoot\roster.json" ('{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory","cwd":' + ("$testRoot\repo" | ConvertTo-Json) + ',"prompt":"d"}]}')
  Write-Utf8 "$testRoot\state\heartbeats\dispatcher.json" (ConvertTo-Json @{ at = (Get-Date).ToUniversalTime().AddHours(-3).ToString('o') } -Compress)
  Set-LiveRoster '{"sessions":[{"name":"dispatcher","role":"dispatcher","status":"active","jobId":"job-d","model":""}]}'
  $env:MOCK_ROW_NAME = 'dispatcher'
  $env:MOCK_ROW_ID = 'job-d'
  Set-Job 'job-d' @('--name', 'dispatcher', '--agent', 'dispatcher', '--settings', 'x', '--model', 'claude-sonnet-5', '--effort', 'low')
  $s8 = Run-Check
  $d8 = @($s8.respawned | Where-Object { $_.name -eq 'dispatcher' })[0]
  Assert-True ($d8 -and "$($d8.via)" -ne 'launch') "S8: an unpinned role on its role-file model family respawns (got $($d8 | ConvertTo-Json -Compress))"
  Set-Job 'job-d' @('--name', 'dispatcher', '--agent', 'dispatcher', '--settings', 'x', '--model', 'claude-haiku-4-5', '--effort', 'low')
  $s8b = Run-Check
  Assert-True ("$(@($s8b.respawned | Where-Object { $_.name -eq 'dispatcher' })[0].via)" -eq 'launch') 'S8: an unpinned role frozen on another model family relaunches'

  # S9 (review): a hand-set model alias on the roster row (launch.ps1 -Model sonnet) froze
  # as claude-sonnet-5: that is the roster's own choice and respawns. When a relaunch is
  # needed, it carries the roster's -Model so the hand choice is not reverted.
  Set-LiveRoster '{"sessions":[{"name":"dispatcher","role":"dispatcher","status":"active","jobId":"job-d","model":"haiku"}]}'
  Set-Job 'job-d' @('--name', 'dispatcher', '--agent', 'dispatcher', '--settings', 'x', '--model', 'claude-haiku-4-5', '--effort', 'low')
  $s9 = Run-Check
  Assert-True ("$(@($s9.respawned | Where-Object { $_.name -eq 'dispatcher' })[0].via)" -ne 'launch') 'S9: a roster alias that froze as its family id respawns'
  Set-Job 'job-d' @('--name', 'dispatcher', '--agent', 'dispatcher', '--settings', 'x', '--model', 'claude-haiku-4-5', '--effort', 'xhigh')
  Reset-Calls
  $s9b = Run-Check -Apply
  Assert-True (@(Get-Calls) -contains 'launch dispatcher|haiku') "S9: the relaunch keeps the roster's -Model (calls: $(@(Get-Calls) -join '; '))"
  Assert-True ((@(Get-LaunchReasons)) -contains 'dispatcher|respawn-fallback') "S9: the relaunch names respawn-fallback (got: $(@(Get-LaunchReasons) -join '; '))"

  # S10 (review): a roster row with no jobId cannot prove the job is its own: relaunch.
  Set-LiveRoster '{"sessions":[{"name":"dispatcher","role":"dispatcher","status":"active","model":""}]}'
  Set-Job 'job-d' @('--name', 'dispatcher', '--agent', 'dispatcher', '--settings', 'x', '--model', 'claude-sonnet-5', '--effort', 'low')
  $s10 = Run-Check
  Assert-True ("$(@($s10.respawned | Where-Object { $_.name -eq 'dispatcher' })[0].via)" -eq 'launch') 'S10: a roster row without a jobId relaunches'

  # S11 (review): the relaunch never stops a running session the door would then refuse.
  # Under PAUSE (or an untrusted workspace) it is deferred with the reason, nothing stopped.
  Set-LiveRoster '{"sessions":[{"name":"dispatcher","role":"dispatcher","status":"active","jobId":"job-d","model":""}]}'
  Set-Job 'job-d' @('--name', 'dispatcher', '--agent', 'dispatcher', '--settings', 'x', '--model', 'claude-haiku-4-5', '--effort', 'low')
  Write-Utf8 "$testRoot\state\PAUSE" 'rate limit'
  Reset-Calls
  $s11 = Run-Check -Apply
  Assert-True (@(Get-Calls).Count -eq 0) "S11: nothing is stopped or launched under PAUSE (calls: $(@(Get-Calls) -join '; '))"
  Assert-True (@($s11.respawnDeferred | Where-Object { $_.name -eq 'dispatcher' -and "$($_.reason)" -match 'PAUSE' }).Count -eq 1) "S11: the relaunch is deferred naming PAUSE (got $($s11.respawnDeferred | ConvertTo-Json -Compress))"
  Remove-Item "$testRoot\state\PAUSE"
  Write-Utf8 "$testRoot\profile\.claude.json" '{"projects":{}}'
  Reset-Calls
  $s11b = Run-Check -Apply
  Assert-True (@(Get-Calls).Count -eq 0 -and @($s11b.respawnDeferred | Where-Object { "$($_.reason)" -match 'trust' }).Count -eq 1) "S11: an untrusted workspace defers the relaunch before any stop (calls: $(@(Get-Calls) -join '; '))"


  # S12 (fleet #385, moved by fleet #476): a principal whose roster row records no model (launch.ps1 records only the -Model it was asked for) is held
  # to the door's current default (the index's sonnet id, fleet #477). A frozen Opus 5.5 job is stopped and relaunched on that default, not respawned; the
  # same row frozen on that id respawns as a current job does, and a row frozen on the old Sonnet 5.5 default is relaunched too.
  [IO.File]::WriteAllText("$testRoot\profile\.claude.json", ('{"projects":{' + ($testRoot | ConvertTo-Json) + ':{"hasTrustDialogAccepted":true}}}'), (New-Object Text.UTF8Encoding $false))   # S11b left the workspace untrusted
  Write-Utf8 "$testRoot\agents\principal.md" "---`nname: principal`nmodel: $sonnetId`neffort: high`n---`nPrincipal."
  [IO.Directory]::CreateDirectory("$testRoot\state\flags") | Out-Null
  [IO.File]::WriteAllText("$testRoot\state\flags\principal-live", '')   # the sentinel expects a Principal only while this stands (ADR 0011)
  Write-Utf8 "$testRoot\roster.json" ('{"cap":6,"sessions":[{"name":"pe-test","role":"principal","tenant":"test","parent":"dispatcher","cwd":' + ("$testRoot\repo" | ConvertTo-Json) + ',"prompt":"p"}]}')
  Write-Utf8 "$testRoot\state\heartbeats\pe-test.json" (ConvertTo-Json @{ at = (Get-Date).ToUniversalTime().AddHours(-3).ToString('o') } -Compress)
  Set-LiveRoster '{"sessions":[{"name":"pe-test","role":"principal","tenant":"test","status":"active","jobId":"job-pe","model":""}]}'
  $env:MOCK_ROW_NAME = 'pe-test'
  $env:MOCK_ROW_ID = 'job-pe'
  Set-Job 'job-pe' @('--name', 'pe-test', '--agent', 'principal', '--settings', 'x', '--model', 'claude-opus-5-5', '--effort', 'high')
  Reset-Calls
  $s12 = Run-Check -Apply
  $calls12 = @(Get-Calls)
  Assert-True (($calls12 -contains 'claude stop job-pe') -and ($calls12 -contains 'launch pe-test') -and -not ($calls12 -contains 'claude respawn job-pe')) "S12: a principal row with no recorded model holds its frozen Opus 5.5 to the pin: stopped and relaunched, not respawned (calls: $($calls12 -join '; '))"
  Set-Job 'job-pe' @('--name', 'pe-test', '--agent', 'principal', '--settings', 'x', '--model', $sonnetId, '--effort', 'high')
  Reset-Calls
  $s12b = Run-Check -Apply
  $calls12b = @(Get-Calls)
  Assert-True (($calls12b -contains 'claude respawn job-pe') -and -not ($calls12b -contains 'launch pe-test')) "S12b: a principal frozen on the current default sonnet id respawns (calls: $($calls12b -join '; '))"
  # S12c (fleet #476): a stale sonnet id (claude-sonnet-1-1, which no default is), with no recorded model, is stale now: stopped and relaunched on the current default sonnet id.
  Set-Job 'job-pe' @('--name', 'pe-test', '--agent', 'principal', '--settings', 'x', '--model', 'claude-sonnet-1-1', '--effort', 'high')
  Reset-Calls
  $s12c = Run-Check -Apply
  $calls12c = @(Get-Calls)
  $r12c = @($s12c.respawned | Where-Object { $_.name -eq 'pe-test' })[0]
  Assert-True (($calls12c -contains 'claude stop job-pe') -and ($calls12c -contains 'launch pe-test') -and -not ($calls12c -contains 'claude respawn job-pe') -and "$($r12c.reason)".Contains($sonnetId)) "S12c (fleet #476): a principal frozen on a stale sonnet id is relaunched onto the index's sonnet id, not respawned (calls: $($calls12c -join '; '); reason: $($r12c.reason))"
  Remove-Item Env:MOCK_ROW_NAME -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\flags\principal-live" -ErrorAction SilentlyContinue

  # fleet #476 (owner ruling 2026-12-23): the Arbiter and the project lead moved to Opus 5.6 and Sonnet 5.6. A row with no recorded
  # model is held to the door's default: a session still on the old default is stopped and relaunched on the new pin, never respawned
  # on its frozen 5.5 flags. A row that records a token other than its role's current default is a hand-set choice: kept, and carried
  # into a relaunch as -Model. A row that records the current default token is relaunched with no -Model, the same as a row with none.
  [IO.File]::WriteAllText("$testRoot\state\flags\arbiter-live", '')   # the sentinel expects an Arbiter only while this stands (ADR 0017)
  Write-Utf8 "$testRoot\agents\arbiter.md" "---`nname: arbiter`nmodel: $opusId`neffort: xhigh`n---`nArbiter."
  function Run-Static { param([string]$Name, [string]$Role, [string]$RowModel, [string[]]$Flags)
    Write-Utf8 "$testRoot\roster.json" ('{"cap":6,"sessions":[{"name":"' + $Name + '","role":"' + $Role + '","tenant":"test","parent":"dispatcher","cwd":' + ("$testRoot\repo" | ConvertTo-Json) + ',"prompt":"x"}]}')
    Write-Utf8 "$testRoot\state\heartbeats\$Name.json" (ConvertTo-Json @{ at = (Get-Date).ToUniversalTime().AddHours(-3).ToString('o') } -Compress)
    Set-LiveRoster ('{"sessions":[{"name":"' + $Name + '","role":"' + $Role + '","tenant":"test","status":"active","jobId":"job-s","model":"' + $RowModel + '"}]}')
    $env:MOCK_ROW_NAME = $Name
    $env:MOCK_ROW_ID = 'job-s'
    Set-Job 'job-s' $Flags
    Reset-Calls
    $rep = Run-Check -Apply
    return [pscustomobject]@{ calls = @(Get-Calls); launches = @(Get-LaunchReasons); report = $rep }
  }
  # A1: an Arbiter on a stale opus id (claude-opus-1-1, which no default is), no recorded model: stopped and relaunched through the door on the current default opus id, never respawned.
  $a1 = Run-Static 'ar-test' 'arbiter' '' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-opus-1-1', '--effort', 'xhigh')
  $ra1 = @($a1.report.respawned | Where-Object { $_.name -eq 'ar-test' })[0]
  Assert-True (($a1.calls -contains 'claude stop job-s') -and ($a1.calls -contains 'launch ar-test') -and -not ($a1.calls -contains 'claude respawn job-s')) "A1 (fleet #476): an arbiter on a stale opus id is stopped and relaunched, not respawned (calls: $($a1.calls -join '; '))"
  Assert-True ("$($ra1.reason)".Contains($opusId) -and ($a1.launches -contains 'ar-test|respawn-fallback')) "A1 (fleet #476): the relaunch names the index's opus id and respawn-fallback (reason: $($ra1.reason); launches: $($a1.launches -join '; '))"
  # A2 (fleet #476): an explicit token pins its own id, so an arbiter row that records opus-5.6 on its frozen claude-opus-5-6 respawns at any index
  # (an explicit token's row respawns on that token's id).
  $a2 = Run-Static 'ar-test' 'arbiter' 'opus-5.6' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-opus-5-6', '--effort', 'xhigh')
  Assert-True (($a2.calls -contains 'claude respawn job-s') -and -not (@($a2.calls) | Where-Object { $_ -like 'launch *' })) "A2 (fleet #476): an arbiter row recording the explicit token opus-5.6 respawns on its id claude-opus-5-6 (calls: $($a2.calls -join '; '))"
  # A3: a row that records the explicit token opus-5.5 respawns on its own frozen Opus 5.5 (the current default when the index is at 5.5), nothing is moved.
  $a3 = Run-Static 'ar-test' 'arbiter' 'opus-5.5' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-opus-5-5', '--effort', 'xhigh')
  Assert-True (($a3.calls -contains 'claude respawn job-s') -and -not (@($a3.calls) | Where-Object { $_ -like 'launch *' })) "A3 (fleet #476): an arbiter recorded opus-5.5 respawns on its own Opus 5.5 (calls: $($a3.calls -join '; '))"
  # A4: the same opus-5.5 row, relaunched for another reason (its frozen effort is stale): the relaunch carries -Model opus-5.5 when that token is hand-set.
  # While the index's opus token is opus-5.5 it is the current default, so the row is relaunched with no -Model, as L4 is.
  $a4 = Run-Static 'ar-test' 'arbiter' 'opus-5.5' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-opus-5-5', '--effort', 'high')
  $a4Want = if ($opusToken -eq 'opus-5.5') { 'launch ar-test' } else { 'launch ar-test|opus-5.5' }
  Assert-True (($a4.calls -contains $a4Want) -and -not ($a4.calls -contains 'claude respawn job-s')) "A4 (fleet #476): a relaunch of a row recorded opus-5.5 must be $a4Want (calls: $($a4.calls -join '; '))"
  # A5 (fleet #476): an Arbiter row that records sonnet-5.6, a hand-set model that is not the Arbiter's default, is kept and carried into a relaunch as -Model.
  $a5 = Run-Static 'ar-test' 'arbiter' 'sonnet-5.6' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-sonnet-5-6', '--effort', 'high')
  Assert-True (($a5.calls -contains 'claude stop job-s') -and ($a5.calls -contains 'launch ar-test|sonnet-5.6') -and -not ($a5.calls -contains 'claude respawn job-s')) "A5 (fleet #476): a relaunch of an arbiter row recording sonnet-5.6 keeps -Model sonnet-5.6 (calls: $($a5.calls -join '; '))"
  # L1: a project lead on a stale sonnet id (claude-sonnet-1-1), no recorded model: stopped and relaunched on the current default sonnet id.
  $l1 = Run-Static 'pl-test' 'project-lead' '' @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', 'claude-sonnet-1-1', '--effort', 'high')
  $rl1 = @($l1.report.respawned | Where-Object { $_.name -eq 'pl-test' })[0]
  Assert-True (($l1.calls -contains 'claude stop job-s') -and ($l1.calls -contains 'launch pl-test') -and -not ($l1.calls -contains 'claude respawn job-s') -and "$($rl1.reason)".Contains($sonnetId)) "L1 (fleet #476): a project lead on a stale sonnet id is relaunched onto the index's sonnet id, not respawned (calls: $($l1.calls -join '; '); reason: $($rl1.reason))"
  # L2 (fleet #476): an explicit token pins its own id, so a project lead row that records sonnet-5.6 on its frozen claude-sonnet-5-6 respawns at any index
  # (an explicit token's row respawns on that token's id).
  $l2 = Run-Static 'pl-test' 'project-lead' 'sonnet-5.6' @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', 'claude-sonnet-5-6', '--effort', 'high')
  Assert-True (($l2.calls -contains 'claude respawn job-s') -and -not (@($l2.calls) | Where-Object { $_ -like 'launch *' })) "L2 (fleet #476): a project lead row recording the explicit token sonnet-5.6 respawns on its id claude-sonnet-5-6 (calls: $($l2.calls -join '; '))"
  # L3: a project lead that records the explicit token sonnet-5.5 respawns on its own frozen Sonnet 5.5 (the current default when the index is at 5.5), nothing is moved.
  $l3 = Run-Static 'pl-test' 'project-lead' 'sonnet-5.5' @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', 'claude-sonnet-5-5', '--effort', 'high')
  Assert-True (($l3.calls -contains 'claude respawn job-s') -and -not (@($l3.calls) | Where-Object { $_ -like 'launch *' })) "L3 (fleet #476): a project lead recorded sonnet-5.5 respawns on its own Sonnet 5.5 (calls: $($l3.calls -join '; '))"
  # L4 (fleet #476): a row that records the lead's current default token is relaunched as exactly 'launch pl-test', with no -Model, so it follows later default changes.
  $l4 = Run-Static 'pl-test' 'project-lead' $sonnetToken @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', $sonnetId, '--effort', 'medium')
  Assert-True (($l4.calls -contains 'claude stop job-s') -and ($l4.calls -contains 'launch pl-test') -and -not (@($l4.calls) | Where-Object { $_ -like 'launch pl-test|*' })) "L4 (fleet #476): a row recording the lead's current default token $sonnetToken is relaunched with no -Model (calls: $($l4.calls -join '; '))"
  # L5 (fleet #476): a row that records opus-5.6, a hand-set model that is not the lead's default, is kept and carried into the relaunch as -Model.
  $l5 = Run-Static 'pl-test' 'project-lead' 'opus-5.6' @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', 'claude-opus-5-6', '--effort', 'medium')
  Assert-True (($l5.calls -contains 'claude stop job-s') -and ($l5.calls -contains 'launch pl-test|opus-5.6') -and -not ($l5.calls -contains 'claude respawn job-s')) "L5 (fleet #476): a relaunch of a row recording opus-5.6 keeps -Model opus-5.6 (calls: $($l5.calls -join '; '))"
  Remove-Item Env:MOCK_ROW_NAME -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\flags\arbiter-live" -ErrorAction SilentlyContinue

  # B9 (fleet #257 Gap B): every relaunch starts a NEW job, so the streak follows the id the launch returned. Three relaunches
  # through the door, each seen next tick under the id the last one created, are counted; the fourth is held, nothing stopped.
  Write-Utf8 "$testRoot\roster.json" ('{"cap":6,"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","parent":"dispatcher","cwd":' + ("$testRoot\repo" | ConvertTo-Json) + ',"prompt":"lead"}]}')
  Set-LiveRoster $activeRow
  Reset-Calls
  $streakFile = "$testRoot\state\sentinel\respawn-streak.json"
  [IO.File]::WriteAllText("$testRoot\profile\.claude.json", ('{"projects":{' + ($testRoot | ConvertTo-Json) + ':{"hasTrustDialogAccepted":true}}}'), (New-Object Text.UTF8Encoding $false))   # S11b left the workspace untrusted
  Remove-Item Env:MOCK_ROW_NAME -ErrorAction SilentlyContinue
  $env:MOCK_ROW_ID = 'job-a0'
  $lastB9 = $null
  foreach ($i in 1..3) {
    $env:MOCK_LAUNCH_JOBID = "job-a$i"
    $lastB9 = Run-Check -Apply
    Assert-True (@($lastB9.respawned | Where-Object { $_.name -eq 'pl-test' -and "$($_.via)" -eq 'launch' -and "$($_.jobId)" -eq "job-a$i" }).Count -eq 1) "B9: relaunch $i goes through the door and reports job-a$i (got $($lastB9.respawned | ConvertTo-Json -Compress))"
    $env:MOCK_ROW_ID = "job-a$i"
  }
  $streak9 = Get-Content $streakFile -Raw | ConvertFrom-Json
  Assert-True ("$($streak9.'pl-test'.jobId)" -eq 'job-a3' -and @($streak9.'pl-test'.attempts).Count -eq 3) "B9: the entry follows the newest launched job id with three attempts (got $(Get-Content $streakFile -Raw))"
  $b9reasons = @(Get-LaunchReasons)
  Assert-True ($b9reasons.Count -eq 3 -and @($b9reasons | Where-Object { $_ -eq 'pl-test|respawn-fallback' }).Count -eq 3) "B9: each of the three relaunches names respawn-fallback (got $($b9reasons -join '; '))"
  Reset-CallsOnly
  $env:MOCK_LAUNCH_JOBID = 'job-a4'
  $b9held = Run-Check -Apply
  Assert-True (@($b9held.respawned | Where-Object { $_.name -eq 'pl-test' }).Count -eq 0 -and @($b9held.respawnHeld | Where-Object { $_.name -eq 'pl-test' -and $_.jobId -eq 'job-a3' -and [int]$_.attempts -eq 3 }).Count -eq 1) "B9: the fourth relaunch is held (got $($b9held | ConvertTo-Json -Compress -Depth 4))"
  Assert-True (@($b9held.escalate | Where-Object { $_.name -eq 'pl-test' -and $_.kind -eq 'respawn-loop' }).Count -eq 1) 'B9: and escalated as respawn-loop'
  Assert-True (@(Get-Calls).Count -eq 0) "B9: a held relaunch stops and launches nothing (calls: $(@(Get-Calls) -join '; '))"

  # B10 (liveness first): the same job, later reaped (no pid), is relaunched despite the streak and counted as a DEATH. No stop
  # call: there is no process to stop. respawn-loop-down needs the deaths themselves (not the three idle live-pid relaunches
  # above) to reach the cap: deaths 1-3 page nothing, the fourth does.
  $env:MOCK_ROW_NOPID = '1'
  $env:MOCK_ROW_STATE = 'stopped'
  $prevJob = 'job-a3'
  foreach ($k in 1..4) {
    $env:MOCK_ROW_ID = $prevJob
    $env:MOCK_LAUNCH_JOBID = "job-d$k"
    Reset-CallsOnly
    $b10 = Run-Check -Apply
    Assert-True (@($b10.respawned | Where-Object { $_.name -eq 'pl-test' -and "$($_.via)" -eq 'launch' -and "$($_.jobId)" -eq "job-d$k" }).Count -eq 1 -and @($b10.respawnHeld).Count -eq 0) "B10: death $k of a no-pid static is relaunched despite the streak (got $($b10 | ConvertTo-Json -Compress -Depth 4))"
    $downPages = @($b10.escalate | Where-Object { $_.name -eq 'pl-test' -and $_.kind -eq 'respawn-loop-down' -and $_.detail -match 'keeps going down' })
    if ($k -lt 4) { Assert-True ($downPages.Count -eq 0) "B10: death $k is under the cap of deaths and pages nothing" }
    else { Assert-True ($downPages.Count -eq 1) 'B10: the fourth death, with three deaths already in the window, raises respawn-loop-down' }
    Assert-True ((Get-Calls) -contains 'launch pl-test' -and -not (@(Get-Calls) -match 'claude stop')) "B10: the launch door ran and nothing was stopped (calls: $(@(Get-Calls) -join '; '))"
    $prevJob = "job-d$k"
  }
  Remove-Item Env:MOCK_ROW_NOPID, Env:MOCK_ROW_STATE
  $streak10 = Get-Content $streakFile -Raw | ConvertFrom-Json
  Assert-True ("$($streak10.'pl-test'.jobId)" -eq 'job-d4' -and @($streak10.'pl-test'.attempts).Count -eq 7 -and @($streak10.'pl-test'.downAttempts).Count -eq 4) "B10: the relaunches are counted under the newest job id, four of them deaths (got $(Get-Content $streakFile -Raw))"
  Remove-Item Env:MOCK_LAUNCH_JOBID

  # S13 (fleet #394, the effort trial): the effort launch.ps1 passes a lead is its tenant file's roleEffort, so the sentinel
  # must expect that. The tenant file is restored after these two cases.
  $tenantFileS = "$testRoot\tenants\test.json"
  $tenantOriginalS = Get-Content $tenantFileS -Raw
  Write-Utf8 $tenantFileS ($tenantOriginalS.Replace('"branchPrefix":"fleet/",', '"branchPrefix":"fleet/","roleEffort":{"project-lead":"medium"},'))
  $env:MOCK_ROW_ID = 'job-p'
  Set-LiveRoster $activeRow
  # S13: frozen at the tenant's medium, the lead is what launch.ps1 passes, so the daemon respawns it.
  Set-Job 'job-p' @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', $sonnetId, '--effort', 'medium')
  Reset-Calls
  $s13 = Run-Check -Apply
  $calls13 = @(Get-Calls)
  Assert-True (($calls13 -contains 'claude respawn job-p') -and -not ($calls13 -contains 'launch pl-test') -and @($s13.respawned | Where-Object { $_.name -eq 'pl-test' -and "$($_.via)" -ne 'launch' }).Count -eq 1) "S13 (fleet #394): a lead frozen on its tenant's roleEffort medium respawns through the daemon, not the launch door (calls: $($calls13 -join '; '))"
  # S13b: frozen at the role file's high, the lead differs from what launch.ps1 passes (the tenant's medium): refused, named, relaunched.
  Set-Job 'job-p' @('--name', 'pl-test', '--agent', 'project-lead', '--settings', 'x', '--model', $sonnetId, '--effort', 'high')
  Reset-Calls
  $s13b = Run-Check -Apply
  $calls13b = @(Get-Calls)
  $r13b = @($s13b.respawned | Where-Object { $_.name -eq 'pl-test' })[0]
  Assert-True (($calls13b -contains 'launch pl-test') -and -not ($calls13b -contains 'claude respawn job-p') -and "$($r13b.reason)".Contains("launch.ps1 passes --model '$sonnetId' --effort 'medium' today")) "S13b (fleet #394): a lead frozen on the role file's high is refused, naming the tenant's medium as what launch.ps1 passes (calls: $($calls13b -join '; '); reason: $($r13b.reason))"
  Write-Utf8 $tenantFileS $tenantOriginalS
  # fleet #477: an index change reaches a running session. The root's index moves to an invented Opus id: an Arbiter with no recorded
  # model that still runs the old id is stopped and relaunched onto the new one; one already on the new id respawns.
  Write-Utf8 "$testRoot\config\models.json" '{"opus":"claude-opus-9-1","sonnet":"claude-sonnet-9-2"}'
  [IO.File]::WriteAllText("$testRoot\state\flags\arbiter-live", '')
  $i1 = Run-Static 'ar-test' 'arbiter' '' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-opus-5-6', '--effort', 'xhigh')
  $ri1 = @($i1.report.respawned | Where-Object { $_.name -eq 'ar-test' })[0]
  Assert-True (($i1.calls -contains 'claude stop job-s') -and ($i1.calls -contains 'launch ar-test') -and -not ($i1.calls -contains 'claude respawn job-s') -and "$($ri1.reason)".Contains('claude-opus-9-1')) "I1 (fleet #477): an Arbiter on the old opus id is relaunched onto the index's id, not respawned (calls: $($i1.calls -join '; '); reason: $($ri1.reason))"
  $i2 = Run-Static 'ar-test' 'arbiter' '' @('--name', 'ar-test', '--agent', 'arbiter', '--settings', 'x', '--model', 'claude-opus-9-1', '--effort', 'xhigh')
  Assert-True (($i2.calls -contains 'claude respawn job-s') -and -not (@($i2.calls) | Where-Object { $_ -like 'launch *' })) "I2 (fleet #477): an Arbiter already on the index's opus id respawns (calls: $($i2.calls -join '; '))"
  Remove-Item "$testRoot\state\flags\arbiter-live" -ErrorAction SilentlyContinue

  if ($script:failures.Count -gt 0) { throw "$($script:failures.Count) static-respawn assertion(s) failed" }
  Write-Output 'sentinel static respawn tests passed'
} finally {
  $env:PATH = $oldPath
  $env:USERPROFILE = $oldProfile
  foreach ($v in 'FLEET_RESPAWN_VERIFY_MS', 'FLEET_RESPAWN_VERIFY_POLL_MS', 'MOCK_ROW_ID', 'MOCK_ROW_STATE', 'MOCK_ROW_NAME', 'MOCK_LAUNCH_FAIL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  $resolved = [IO.Path]::GetFullPath($testRoot)
  $expectedPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()) + 'fleet-sentinel-static-test-'
  if ($resolved.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Directory]::Exists($resolved)) {
    [IO.Directory]::Delete($resolved, $true)
  }
}
