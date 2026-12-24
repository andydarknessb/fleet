$ErrorActionPreference = 'Stop'

function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Write-Utf8 { param([string]$Path, [string]$Text) [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }
function Get-EpochMs { param([datetime]$D) ([DateTimeOffset][datetime]::SpecifyKind($D.ToUniversalTime(), [DateTimeKind]::Utc)).ToUnixTimeMilliseconds() }
# Ticket 77: newlyPaged entries are now { key, priority, page } objects (the
# delivery result per condition), not bare key strings; existing assertions
# read the keys back out through this helper.
function Get-PagedKeys { param($NewlyPaged) @($NewlyPaged | ForEach-Object { $_.key }) }

$sourceRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("fleet-watchdog-test-" + [guid]::NewGuid().ToString('N'))
$oldPath = $env:PATH
$oldFleetGh = $env:FLEET_GH
$oldProfile = $env:USERPROFILE
$oldRetryDelayMs = $env:FLEET_PAGE_RETRY_DELAY_MS
# Cory's ruling 2026-09-18 (fleet #76): Send-FleetPage now waits 5s before its
# one retry on a 5xx, a failed connection or a timeout - injectable so a
# dead-port paging case in this suite does not pay that delay for real.
$env:FLEET_PAGE_RETRY_DELAY_MS = '50'

function Set-Heartbeat { param([string]$Name, [double]$AgeMinutes)
  $at = (Get-Date).ToUniversalTime().AddMinutes(-$AgeMinutes).ToString('o')
  Write-Utf8 "$testRoot\state\heartbeats\$Name.json" (ConvertTo-Json @{ name = $Name; at = $at } -Compress)
}
function Set-AgentsRows { param([string]$Json) Write-Utf8 "$testRoot\mock-agents.json" $Json }
function Run-Watchdog {
  param([switch]$Verify)
  # fleet #257 Gap B: every tick in this suite starts with no respawn streak (the suite respawns the same wedged job
  # many times across cases; the cap is not under test here except where a case sets $script:KeepRespawnStreak).
  if (-not $script:KeepRespawnStreak) { Remove-Item "$testRoot\state\sentinel\respawn-streak.json" -ErrorAction SilentlyContinue }
  $out = ''
  if ($Verify) { $out = & "$testRoot\bin\watchdog.ps1" -NoToast -Verify | Out-String }
  else { $out = & "$testRoot\bin\watchdog.ps1" -NoToast | Out-String }
  ($out.Trim() -split "`n")[-1] | ConvertFrom-Json
}
function New-StormRows { param([string]$Name, [datetime]$FirstFail)
  # Two consecutive failed rows for one name, appended to the healthy statics.
  $f1 = Get-EpochMs $FirstFail
  $f2 = Get-EpochMs $FirstFail.AddMinutes(5)
  $script:healthyRows.TrimEnd(']') + ",{`"id`":`"job-$Name-1`",`"name`":`"$Name`",`"state`":`"failed`",`"pid`":null,`"startedAt`":$f1},{`"id`":`"job-$Name-2`",`"name`":`"$Name`",`"state`":`"failed`",`"pid`":null,`"startedAt`":$f2}]"
}

try {
  foreach ($dir in 'bin','config','tenants','state','state/heartbeats','state/sentinel','state/skip','state/watchdog','state/escalations','state/work','state/watch','profile/.claude/jobs/job-ic-901-2','repo','mock-bin') {
    [IO.Directory]::CreateDirectory((Join-Path $testRoot $dir)) | Out-Null
  }
  # fleet #136: these cases carry active Work records and no PR watcher, which the
  # watchdog now pages as watcher-stale; the watcher's own rollback flag keeps that
  # check out of every case here (tests/watcher-stale.tests.ps1 covers it).
  [IO.Directory]::CreateDirectory("$testRoot\state\flags") | Out-Null
  Write-Utf8 "$testRoot\state\flags\pr-watch-off" 'fleet #136: no PR watcher in this fixture'
  foreach ($f in '_common.ps1','sentinel-check.ps1','watchdog.ps1','identity.js') { [IO.File]::Copy("$sourceRoot\bin\$f", "$testRoot\bin\$f") }
  [IO.File]::Copy("$sourceRoot\config\models.json", "$testRoot\config\models.json")
  # fleet #477: the default sonnet id comes from the index, not a literal.
  $sonnetId = (Get-Content "$sourceRoot\config\models.json" -Raw -Encoding UTF8 | ConvertFrom-Json).sonnet

  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Write-Utf8 "$testRoot\tenants\test.json" '{"name":"test","repo":"REPO","github":"owner/repo","defaultBranch":"master","releaseBranch":"master","branchPrefix":"fleet/"}'
  (Get-Content "$testRoot\tenants\test.json" -Raw).Replace('REPO', ($testRoot + '\repo').Replace('\', '\\')) | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{},"prs":{}}'
  Write-Utf8 "$testRoot\state\sentinel\last-check.json" '{"marker":"live-sentinel-untouched"}'
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-ic-901-2\state.json" '{"detail":"spawn boom","waitingFor":""}'
  & git -C "$testRoot\repo" init --quiet

  # Production daemon rows carry startedAt as Int64 epoch ms; fixtures match that shape.
  $oldStart = (Get-Date).AddHours(-16)
  $healthyRows = '[{"id":"job-d","name":"dispatcher","state":"working","status":"idle","pid":11,"startedAt":' + (Get-EpochMs $oldStart) + '},{"id":"job-s","name":"sentinel","state":"working","status":"idle","pid":12,"startedAt":' + (Get-EpochMs $oldStart.AddSeconds(1)) + '},{"id":"job-p","name":"pl-test","state":"working","status":"busy","pid":13,"startedAt":' + (Get-EpochMs $oldStart.AddSeconds(2)) + '}]'
  Set-AgentsRows $healthyRows
  # Ticket 85: `claude respawn` in production either replaces the pid or it does not;
  # the mock must be able to show both. mock-respawn.ps1 bumps the matching row's pid
  # (a real respawn) unless MOCK_RESPAWN_NOOP=1 (the wedged-dispatcher no-op case).
  $mockRespawnPs1 = @'
param([string]$JobId)
if ($env:MOCK_RESPAWN_NOOP -eq '1') { exit 0 }
$agentsPath = 'TESTROOT\mock-agents.json'
$counterPath = 'TESTROOT\mock-respawn-counter.txt'
$n = 1
if (Test-Path $counterPath) { try { $n = [int]((Get-Content $counterPath -Raw).Trim()) + 1 } catch { $n = 1 } }
Set-Content -Path $counterPath -Value $n -Encoding ASCII
$parsed = (Get-Content $agentsPath -Raw) | ConvertFrom-Json
$rows = @($parsed)
foreach ($r in $rows) { if ("$($r.id)" -eq $JobId) { $r.pid = 70000 + $n } }
$json = '[' + (($rows | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 6 }) -join ',') + ']'
[IO.File]::WriteAllText($agentsPath, $json, (New-Object Text.UTF8Encoding $false))
'@
  Write-Utf8 "$testRoot\mock-bin\mock-respawn.ps1" ($mockRespawnPs1.Replace('TESTROOT', $testRoot))
  Write-Utf8 "$testRoot\mock-bin\claude.cmd" ('@echo off' + "`r`n" + 'if "%1"=="agents" type "' + $testRoot + '\mock-agents.json"' + "`r`n" + 'if "%1"=="respawn" powershell -NoProfile -ExecutionPolicy Bypass -File "' + $testRoot + '\mock-bin\mock-respawn.ps1" %2' + "`r`n" + 'exit /b 0' + "`r`n")
  Write-Utf8 "$testRoot\mock-bin\gh.cmd" ('@echo off' + "`r`n" + 'if "%MOCK_GH_FAIL%"=="1" (echo gh down 1>&2 & exit /b 9)' + "`r`n" + 'if "%3"=="902" (echo {"state":"CLOSED"}) else if "%2"=="view" (echo {"state":"OPEN"}) else echo []' + "`r`n" + 'exit /b 0' + "`r`n")

  # Fleet #399: a node child runs gh without a shell, which skips the gh.cmd mock and reaches the real gh.exe. With its directory off PATH that call fails here.
  $pathWithoutGh = (@($oldPath -split ';') | Where-Object { $_ -and -not [IO.File]::Exists("$_\gh.exe") }) -join ';'
  $env:PATH = "$testRoot\mock-bin;$pathWithoutGh"
  $env:FLEET_GH = "$testRoot\mock-bin\no-gh.exe"
  & node -e "try{require('child_process').execFileSync('gh',['--version'],{stdio:'ignore'});process.exit(1)}catch(e){process.exit(e.code==='ENOENT'?0:1)}"
  if ($LASTEXITCODE -ne 0) { throw 'a real gh is reachable from node children; the suite would make real GitHub calls (fleet #399)' }
  $env:USERPROFILE = "$testRoot\profile"
  # Claude Code 2.1.281 trust pre-flight (launch.ps1 Test-WorkspaceTrusted): trust the test root so every path under it launches.
  [IO.Directory]::CreateDirectory("$testRoot\profile") | Out-Null
  [IO.File]::WriteAllText("$testRoot\profile\.claude.json", ('{"projects":{' + ($testRoot | ConvertTo-Json) + ':{"hasTrustDialogAccepted":true}}}'), (New-Object Text.UTF8Encoding $false))
  # Ticket 85: Do-Respawn's bounded re-read defaults to 20s; the suite scales it down
  # so a genuine no-op respawn-failed case never actually sleeps for real.
  $env:FLEET_RESPAWN_VERIFY_MS = '50'
  $env:FLEET_RESPAWN_VERIFY_POLL_MS = '10'

  # Case 1: healthy fleet -> no conditions, no banner, shadow line written, live last-check untouched.
  foreach ($n in 'dispatcher','sentinel','pl-test') { Set-Heartbeat $n 5 }
  $r1 = Run-Watchdog
  Assert-True (@($r1.conditions).Count -eq 0) 'healthy fleet must produce zero conditions'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\banner.txt")) 'healthy fleet must leave no banner'
  Assert-True ($null -eq $r1.checkError -or $r1.checkError -eq '') 'the shadow check must run cleanly'
  Assert-True ($r1.proposed.okCount -ge 3) 'the shadow report must carry the check results'
  $shadow = Get-ChildItem "$testRoot\state\sentinel\shadow" -Filter *.jsonl
  Assert-True (@($shadow).Count -eq 1) 'one shadow log file must exist'
  Assert-True ((Get-Content "$testRoot\state\sentinel\last-check.json" -Raw) -match 'live-sentinel-untouched') 'shadow runs must not clobber the live last-check.json'
  Assert-True ((Get-Content "$testRoot\state\watchdog\last-shadow-check.json" -Raw) -match '"applied"') 'the shadow check report must land in state/watchdog'

  # Case 2: stale sentinel -> one page, banner present; second run pages nothing new.
  Set-Heartbeat 'sentinel' 90
  $r2 = Run-Watchdog
  Assert-True (@($r2.conditions) -contains 'sentinel-stale') 'a 90-min sentinel heartbeat must raise sentinel-stale'
  Assert-True ((Get-PagedKeys $r2.newlyPaged) -contains 'sentinel-stale') 'the first sighting must page'
  Assert-True (Test-Path "$testRoot\state\watchdog\banner.txt") 'a condition must write the banner'
  Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'sentinel-stale') 'the banner must name the condition'
  Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'threshold 45') 'the banner detail must carry the threshold'
  $r2b = Run-Watchdog
  Assert-True (@($r2b.conditions) -contains 'sentinel-stale') 'the condition persists while stale'
  Assert-True (@($r2b.newlyPaged).Count -eq 0) 'an unchanged condition must not page again'

  # Case 2c: an unparseable heartbeat is stale, never fatal.
  Write-Utf8 "$testRoot\state\heartbeats\sentinel.json" '{"name":"sentinel","at":"yesterday"}'
  $r2c = Run-Watchdog
  Assert-True (@($r2c.conditions) -contains 'sentinel-stale') 'a garbage heartbeat must read as stale, not crash'

  # Case 3: recovery clears the banner and the paged state.
  Set-Heartbeat 'sentinel' 5
  $r3 = Run-Watchdog
  Assert-True (@($r3.conditions).Count -eq 0) 'a fresh heartbeat must clear the condition'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\banner.txt")) 'recovery must remove the banner'
  $paged = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
  # .Name on an empty properties collection is $null and @($null).Count is 1; count the collection itself.
  Assert-True (@($paged.PSObject.Properties).Count -eq 0) 'recovery must clear the paged keys'

  # Case 3b: stale heartbeat but freshly (re)launched daemon job -> relaunch grace, no page.
  Set-Heartbeat 'sentinel' 90
  $freshIso = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o')
  Set-AgentsRows ($healthyRows.Replace('"id":"job-s","name":"sentinel","state":"working","status":"idle","pid":12,"startedAt":' + (Get-EpochMs $oldStart.AddSeconds(1)), '"id":"job-s","name":"sentinel","state":"working","status":"idle","pid":12,"startedAt":"' + $freshIso + '"'))
  $r3b = Run-Watchdog
  Assert-True (@($r3b.conditions).Count -eq 0) 'a fresh daemon startedAt must be grace for a stale heartbeat'
  Set-AgentsRows $healthyRows
  Set-Heartbeat 'sentinel' 5

  # Case 3c: PAUSE suppresses staleness paging (paused sessions idle by design).
  foreach ($n in 'dispatcher','sentinel','pl-test') { Set-Heartbeat $n 200 }
  Write-Utf8 "$testRoot\state\PAUSE" 'reason=test; setAt=now; until='
  $r3c = Run-Watchdog
  Assert-True (@($r3c.conditions).Count -eq 0) 'PAUSE must suppress staleness conditions'
  Assert-True ($r3c.paused -eq $true) 'the shadow log must record the pause'
  Remove-Item "$testRoot\state\PAUSE"

  # Ticket 75: fleet-dead now also requires work waiting. An implementing record
  # for the sole tenant gives every "all statics stale" case below real work to
  # find, matching the original intent (self-healing is down while something is
  # in flight); the "nothing to do" idle case ticket 75 carves out is tested in
  # its own block near the end of this file.
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-777":{"tenant":"test","issue":777,"state":"implementing"}}}'

  # Case 3d: a corrupt paged.json is quarantined, and a live condition still pages.
  Write-Utf8 "$testRoot\state\watchdog\paged.json" '{oops'
  $r3d = Run-Watchdog
  Assert-True (@($r3d.conditions) -contains 'fleet-dead') 'a corrupt paged.json must not stop condition detection'
  Assert-True ((Get-PagedKeys $r3d.newlyPaged) -contains 'fleet-dead') 'after quarantine the condition pages'
  Assert-True (@(Get-ChildItem "$testRoot\state\watchdog" -Filter 'paged.json.corrupt-*').Count -eq 1) 'the corrupt paged state must be quarantined'
  $null = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json   # valid again

  # Case 4: all static heartbeats stale -> fleet-dead (not sentinel-stale).
  $r4 = Run-Watchdog
  Assert-True (@($r4.conditions) -contains 'fleet-dead') 'all-stale statics must raise fleet-dead'
  Assert-True (-not (@($r4.conditions) -contains 'sentinel-stale')) 'fleet-dead supersedes sentinel-stale'
  foreach ($n in 'dispatcher','sentinel','pl-test') { Set-Heartbeat $n 5 }
  $null = Run-Watchdog

  # Case 5: launch retry storm on an OPEN issue -> skip-hold written once, page once.
  $stormRows = New-StormRows 'ic-901' (Get-Date).AddHours(-2)
  Set-AgentsRows $stormRows
  $r5 = Run-Watchdog
  Assert-True (@($r5.conditions) -contains 'launch-retry:ic-901') 'two consecutive failed launches must trip the retry cap'
  Assert-True ((Get-PagedKeys $r5.newlyPaged) -contains 'launch-retry:ic-901') 'a retry trip must page'
  $skip = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True ("$($skip.issues.'901')" -match 'launch-failed: 2 consecutive') 'the trip must write a launch-failed skip-hold'
  Assert-True ("$($skip.issues.'901')" -match 'spawn boom') 'the hold must carry the recorded failure detail'
  $r5b = Run-Watchdog
  Assert-True (@($r5b.newlyPaged).Count -eq 0) 'a standing trip must not page again'
  Assert-True (@($r5b.skipWrites).Count -eq 0) 'an existing hold must not be rewritten'
  # fleet #452: this fixture has no pushover.json, so the Page is undelivered and the held trip keeps its condition.
  Assert-True (@($r5b.conditions) -contains 'launch-retry:ic-901') 'a held trip keeps its condition while its page is undelivered'
  Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'launch-retry:ic-901') 'the banner must carry the undelivered Hold page'
  Assert-True (@($r5b.retryTrips | Where-Object { $_.name -eq 'ic-901' -and $_.disposition -eq 'already-held' }).Count -eq 1) 'the shadow log must record the already-held disposition'

  # Case 5L (fleet #452): a lifted Hold stays lifted. Cory removes the launch-failed entry while the same failures are still in the
  # window: nothing newer than the Hold has failed, so it is not written again, and its undelivered Page is sent once more.
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{},"prs":{}}'   # Cory lifts the hold
  $pageLines5L = @(Get-Content "$testRoot\state\pages\pages.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_ -match '"key":"launch-retry:ic-901"' }).Count
  $r5L = Run-Watchdog
  Assert-True (@($r5L.skipWrites).Count -eq 0) 'a lifted hold must not be rewritten from the failures that caused it'
  $skipL = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True (@($skipL.issues.PSObject.Properties).Count -eq 0) 'a lifted hold must stay lifted'
  Assert-True (@($r5L.retryTrips | Where-Object { $_.name -eq 'ic-901' -and $_.disposition -eq 'lifted' }).Count -eq 1) 'the shadow log must record the lifted disposition'
  Assert-True (@($r5L.conditions) -contains 'launch-retry:ic-901') 'an undelivered Page keeps its condition after the lift'
  Assert-True (@(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match '"key":"launch-retry:ic-901"' }).Count -eq $pageLines5L + 1) 'the undelivered Page must be sent again'

  # Case 5L2 (fleet #452): a launch that fails after the lift is newer than the Hold, so the Hold is written again and its Page is sent.
  Set-AgentsRows ((New-StormRows 'ic-901' (Get-Date).AddHours(-2)).TrimEnd(']') + ',{"id":"job-ic-901-4","name":"ic-901","state":"failed","pid":null,"startedAt":' + (Get-EpochMs (Get-Date).AddMinutes(-1)) + '}]')
  $pageLines5L2 = @(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match '"key":"launch-retry:ic-901"' }).Count
  $r5L2 = Run-Watchdog
  Assert-True (@($r5L2.skipWrites).Count -eq 1) 'a launch that fails after the lift must write the hold again'
  $skipL2 = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True ("$($skipL2.issues.'901')" -match 'launch-failed: 3 consecutive') 'the hold written again must cover the newest failure'
  Assert-True (@(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match '"key":"launch-retry:ic-901"' }).Count -eq $pageLines5L2 + 1) 'the trip after the lift must send its page'

  # Case 5L3 (fleet #452): once the Hold's Page is delivered, the still-standing Hold does not raise it again.
  $pagedL3 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
  $pagedL3.'launch-retry:ic-901'.deliveredAt = (Get-Date).ToUniversalTime().ToString('o')   # stands in for a delivered send (no pushover.json here)
  Write-Utf8 "$testRoot\state\watchdog\paged.json" ($pagedL3 | ConvertTo-Json -Depth 8)
  # fleet #452 (review 5b, 5c, 6): the record file is unparseable this tick. It is moved aside, and the delivered Hold neither pages
  # again nor stays on the banner.
  Write-Utf8 "$testRoot\state\watchdog\launch-held.json" '{oops'
  $pageLines5L3 = @(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match '"key":"launch-retry:ic-901"' }).Count
  $r5L3 = Run-Watchdog
  Assert-True (-not (@($r5L3.conditions) -contains 'launch-retry:ic-901')) 'a delivered Hold page must not be raised again while the hold stands'
  Assert-True (@(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match '"key":"launch-retry:ic-901"' }).Count -eq $pageLines5L3) 'a delivered Hold page must not be sent again'
  Assert-True (@($r5L3.skipWrites).Count -eq 0) 'the standing hold must not be rewritten'
  Assert-True (@(Get-ChildItem "$testRoot\state\watchdog" -Filter 'launch-held.json.corrupt-*').Count -eq 1) 'an unparseable launch-held.json must be moved aside'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\banner.txt") -or ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -notmatch 'launch-retry:ic-901')) 'the delivered Hold page must not stay on the banner'

  # Case 5w: outside the 24h window, old failures are history - a lifted hold stays lifted.
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{},"prs":{}}'   # Cory lifts the hold
  Set-AgentsRows (New-StormRows 'ic-901' (Get-Date).AddHours(-30))
  $r5w = Run-Watchdog
  Assert-True (@($r5w.conditions).Count -eq 0) 'failures outside the window must not trip'
  $skipW = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True (@($skipW.issues.PSObject.Properties).Count -eq 0) 'a lifted hold must not be resurrected from old failures'

  # Case 5c: a storm on a CLOSED issue is history - no page, no hold.
  Set-AgentsRows (New-StormRows 'ic-902' (Get-Date).AddHours(-2))
  $r5c = Run-Watchdog
  Assert-True (-not (@($r5c.conditions) -contains 'launch-retry:ic-902')) 'a closed issue must not raise a condition'
  $skipC = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True (-not (@($skipC.issues.PSObject.Properties.Name) -contains '902')) 'a closed issue must not gain a hold'
  Assert-True (@($r5c.retryTrips | Where-Object { $_.name -eq 'ic-902' -and $_.disposition -eq 'closed-stale' }).Count -eq 1) 'the shadow log must record the closed-stale disposition'

  # Case 5d: a failed GitHub read fails safe - page, but never hold on unverified state.
  Set-AgentsRows (New-StormRows 'ic-903' (Get-Date).AddHours(-2))
  $env:MOCK_GH_FAIL = '1'
  $r5d = Run-Watchdog
  $env:MOCK_GH_FAIL = '0'
  Assert-True (@($r5d.conditions) -contains 'launch-retry:ic-903') 'a gh failure must still page the trip'
  Assert-True (@($r5d.retryTrips | Where-Object { $_.name -eq 'ic-903' -and $_.disposition -eq 'gh-failed-paged' }).Count -eq 1) 'the disposition must record the gh failure'
  $skipGh = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True (-not (@($skipGh.issues.PSObject.Properties.Name) -contains '903')) 'no hold may be written on unverified issue state'

  # Case 5e: a human's unrelated hold is paged through, never treated as handled or overwritten.
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{"904":"SPEC PARENT - not fleet work"},"prs":{}}'
  Set-AgentsRows (New-StormRows 'ic-904' (Get-Date).AddHours(-2))
  $r5e = Run-Watchdog
  Assert-True (@($r5e.conditions) -contains 'launch-retry:ic-904') 'an unrelated hold must not suppress a real storm'
  Assert-True (@($r5e.retryTrips | Where-Object { $_.name -eq 'ic-904' -and $_.disposition -eq 'held-other-paged' }).Count -eq 1) 'the disposition must mark the foreign hold'
  $skipE = (Get-Content "$testRoot\state\skip\test.json" -Raw) | ConvertFrom-Json
  Assert-True ("$($skipE.issues.'904')" -eq 'SPEC PARENT - not fleet work') "a human's hold must never be overwritten"
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{},"prs":{}}'

  # Case 6: a successful launch after failures ends the streak.
  $successRow = ',{"id":"job-ic-901-3","name":"ic-901","state":"working","status":"busy","pid":14,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-1)) + '}]'
  Set-AgentsRows ((New-StormRows 'ic-901' (Get-Date).AddHours(-2)).TrimEnd(']') + $successRow)
  $r6 = Run-Watchdog
  Assert-True (-not (@($r6.conditions) -contains 'launch-retry:ic-901')) 'a newer successful row must end the failure streak'
  Set-AgentsRows $healthyRows

  # Case 7: the check itself failing to run is a page condition.
  Rename-Item "$testRoot\bin\sentinel-check.ps1" 'sentinel-check.ps1.bak'
  $r7 = Run-Watchdog
  Rename-Item "$testRoot\bin\sentinel-check.ps1.bak" 'sentinel-check.ps1'
  Assert-True (@($r7.conditions) -contains 'check-failed') 'an unrunnable check must raise check-failed'

  # Case 7b: child stderr noise must not fail a healthy run or cost the parity data.
  $origCheck = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  $anchor = '. "$PSScriptRoot\_common.ps1"'
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ($origCheck.Replace($anchor, $anchor + "`r`n[Console]::Error.WriteLine('mock stderr noise')"))
  $r7b = Run-Watchdog
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheck
  Assert-True ($null -eq $r7b.checkError -or $r7b.checkError -eq '') 'stderr noise must not read as a failed check'
  Assert-True ($r7b.proposed.okCount -ge 3) 'stderr noise must not cost the parity data'
  Assert-True (@($r7b.conditions).Count -eq 0) 'stderr noise must not page'

  # Case 8: -Verify computes conditions but writes nothing.
  $cleanup = Run-Watchdog
  Assert-True (@($cleanup.conditions).Count -eq 0) 'the pre-verify pass must be clean'
  $shadowFile = (Get-ChildItem "$testRoot\state\sentinel\shadow" -Filter *.jsonl)[0].FullName
  $linesBefore = @(Get-Content $shadowFile).Count
  $pagedBefore = Get-Content "$testRoot\state\watchdog\paged.json" -Raw
  Set-Heartbeat 'sentinel' 90
  $r8 = Run-Watchdog -Verify
  Assert-True ($r8.verify -eq $true) '-Verify must mark its output'
  Assert-True (@($r8.conditions) -contains 'sentinel-stale') '-Verify must still compute conditions'
  Assert-True (@(Get-Content $shadowFile).Count -eq $linesBefore) '-Verify must not append to the shadow log'
  Assert-True ((Get-Content "$testRoot\state\watchdog\paged.json" -Raw) -eq $pagedBefore) '-Verify must not touch paged state'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\banner.txt")) '-Verify must not write the banner'

  # Case 8b (fleet #100): the -Verify report path is per run, so two ticks started
  # together both exit 0 and neither leaves its report behind. Against the old
  # shared $env:TEMP path one run could delete the other's report mid-read. That
  # window is too narrow to hit on demand, so the deterministic half: a wrapping
  # check logs the -ReportPath each tick hands it, and every path is distinct.
  $origCheck8b = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  Write-Utf8 "$testRoot\bin\sentinel-check-real.ps1" $origCheck8b
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply, [string]$ReportPath = "", [string]$Actor = "sentinel", [string]$HealRespawn = "")' + "`r`n" + '[IO.File]::WriteAllText("' + $testRoot.Replace('\', '\\') + '\verify-report-path-$PID.txt", $ReportPath)' + "`r`n" + '& "$PSScriptRoot\sentinel-check-real.ps1" -ReportPath $ReportPath' + "`r`n" + 'exit $LASTEXITCODE' + "`r`n")
  $verifyRuns = @(1..4 | ForEach-Object {
    $o = Join-Path $testRoot "verify-$_.out"; $e = Join-Path $testRoot "verify-$_.err"
    Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$testRoot\bin\watchdog.ps1`" -NoToast -Verify" -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
  })
  foreach ($vr in $verifyRuns) { $null = $vr.Handle }
  foreach ($vr in $verifyRuns) { $vr.WaitForExit() }
  foreach ($i in 0..($verifyRuns.Count - 1)) {
    $vr = $verifyRuns[$i]
    Assert-True ($vr.ExitCode -eq 0) "concurrent -Verify tick $($i + 1) must exit 0 (exit $($vr.ExitCode)): $(Get-Content (Join-Path $testRoot "verify-$($i + 1).err") -Raw)"
    $vrLine = ((Get-Content (Join-Path $testRoot "verify-$($i + 1).out") -Raw).Trim() -split "`n")[-1] | ConvertFrom-Json
    Assert-True (-not $vrLine.checkError) "concurrent -Verify tick $($i + 1) must read its own report (checkError: $($vrLine.checkError))"
  }
  $verifyPathFiles = @(Get-ChildItem $testRoot -Filter 'verify-report-path-*.txt')
  $verifyPaths = @($verifyPathFiles | ForEach-Object { (Get-Content $_.FullName -Raw).Trim() } | Where-Object { $_ })
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheck8b
  Remove-Item "$testRoot\bin\sentinel-check-real.ps1"; $verifyPathFiles | Remove-Item; Remove-Item "$testRoot\verify-*.out", "$testRoot\verify-*.err"
  Assert-True ($verifyPaths.Count -eq 4) "each -Verify tick must run the check once (got $($verifyPaths.Count))"
  Assert-True (@($verifyPaths | Sort-Object -Unique).Count -eq 4) "each -Verify tick must hand the check its own report path (got: $($verifyPaths -join ', '))"
  foreach ($vp in $verifyPaths) { Assert-True (-not (Test-Path $vp)) "a -Verify tick must remove its report after reading it ($vp)" }
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

  # ===== Ticket 08b: live supervision under state/flags/sentinel-off =====
  # A mock launch door records every call and answers like launch.ps1.
  Write-Utf8 "$testRoot\bin\launch.ps1" ('param([string]$FromRoster, [string]$Reason)' + "`r`n" + '[IO.File]::AppendAllText("' + $testRoot.Replace('\', '\\') + '\launch-calls.txt", "FromRoster=$FromRoster`n")' + "`r`n" + 'Write-Output (@{ launched = $true; name = $FromRoster; jobId = "job-new-$FromRoster" } | ConvertTo-Json -Compress)' + "`r`n" + 'exit 0' + "`r`n")
  function Get-LaunchCalls { if (Test-Path "$testRoot\launch-calls.txt") { @(Get-Content "$testRoot\launch-calls.txt") } else { @() } }
  function Get-EscalationFiles { param([string]$Pattern) @(Get-ChildItem "$testRoot\state\escalations" -Filter $Pattern -ErrorAction SilentlyContinue) }
  function Get-AppliedLines { $f = Get-ChildItem "$testRoot\state\sentinel\applied" -Filter *.jsonl -ErrorAction SilentlyContinue; if ($f) { @(Get-Content $f.FullName) } else { @() } }
  $dispRow = '{"id":"job-d","name":"dispatcher","state":"working","status":"idle","pid":11,"startedAt":' + (Get-EpochMs $oldStart) + '}'
  $plRow = '{"id":"job-p","name":"pl-test","state":"working","status":"busy","pid":13,"startedAt":' + (Get-EpochMs $oldStart.AddSeconds(2)) + '}'
  $noSentinelRows = "[$dispRow,$plRow]"
  foreach ($n in 'dispatcher','sentinel','pl-test') { Set-Heartbeat $n 5 }
  Set-AgentsRows $healthyRows
  $null = Run-Watchdog

  # Case 9: the flag with a Sentinel session still running -> double-actor page, shadow, nothing applied.
  [IO.Directory]::CreateDirectory("$testRoot\state\flags") | Out-Null
  Write-Utf8 "$testRoot\state\flags\sentinel-off" 'cutover test'
  $r9 = Run-Watchdog
  Assert-True ($r9.mode -eq 'shadow') 'a running Sentinel under the flag must keep the run in shadow'
  Assert-True (@($r9.conditions) -contains 'double-actor') 'a running Sentinel under the flag is the double-actor condition'
  Assert-True ((Get-PagedKeys $r9.newlyPaged) -contains 'double-actor') 'double-actor must page'
  Assert-True (@(Get-AppliedLines).Count -eq 0) 'shadow must apply nothing'
  Assert-True ((Get-Content "$testRoot\state\sentinel\last-check.json" -Raw) -match 'live-sentinel-untouched') 'shadow must not own the canonical report'

  # Case 10: the flag with no Sentinel session -> live: the check applies, owns the canonical
  # report, and no sentinel-stale is raised for the retired actor.
  Remove-Item "$testRoot\state\heartbeats\sentinel.json"
  Set-AgentsRows $noSentinelRows
  $r10 = Run-Watchdog
  Assert-True ($r10.mode -eq 'live') 'the flag with no Sentinel session must go live'
  Assert-True (@($r10.conditions).Count -eq 0) "live with a healthy fleet must raise nothing (got: $(@($r10.conditions) -join ','))"
  $applied10 = @(Get-AppliedLines)
  Assert-True ($applied10.Count -eq 1) 'a live tick must append one applied ledger line'
  Assert-True (($applied10[0] | ConvertFrom-Json).actor -eq 'watchdog') 'the live ledger line must name the watchdog as actor'
  Assert-True ((Get-Content "$testRoot\state\sentinel\last-check.json" -Raw) -match '"applied":\s*true') 'live must own state/sentinel/last-check.json'
  $lastRun = (Get-Content "$testRoot\state\watchdog\last-run.json" -Raw) | ConvertFrom-Json
  Assert-True ($lastRun.mode -eq 'live') 'last-run.json must record the mode'

  # Case 10b: a missing static session is launched through the one door.
  Set-AgentsRows "[$dispRow]"
  $r10b = Run-Watchdog
  Assert-True (@($r10b.launches | Where-Object { $_.name -eq 'pl-test' -and $_.launched -eq $true }).Count -eq 1) 'launchNeeded must launch through launch.ps1'
  Assert-True (@(Get-LaunchCalls) -contains 'FromRoster=pl-test') 'the launch must go through -FromRoster'
  Assert-True (@($r10b.launches | Where-Object { $_.name -eq 'sentinel' }).Count -eq 0) 'the retired Sentinel must never be launched'

  # Case 10b2 (ticket 453): a launch the door refuses before any session exists counts per name, like a
  # failed respawn: the second refusal trips launch-retry and pages, and a successful launch of another
  # name resets that name's count. The door is a mock for this case only (restored before the asserts).
  $launchDoorOrig453 = Get-Content "$testRoot\bin\launch.ps1" -Raw
  Write-Utf8 "$testRoot\bin\launch.ps1" ('param([string]$FromRoster, [string]$Reason)' + "`r`n" + '[IO.File]::AppendAllText("' + $testRoot.Replace('\', '\\') + '\launch-calls.txt", "FromRoster=$FromRoster`n")' + "`r`n" + 'if ($FromRoster -eq "pl-test") { Write-Output (@{ launched = $false; reason = "mock refusal: the door refused pl-test" } | ConvertTo-Json -Compress); exit 3 }' + "`r`n" + 'Write-Output (@{ launched = $true; name = $FromRoster; jobId = "job-new-$FromRoster" } | ConvertTo-Json -Compress)' + "`r`n" + 'exit 0' + "`r`n")
  $seedAt453 = (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o')
  Write-Utf8 "$testRoot\state\watchdog\respawn-failed.json" ('{"pl-test":{"attempts":["' + $seedAt453 + '"],"lastReason":"seed","launch":true},"dispatcher":{"attempts":["' + $seedAt453 + '"],"lastReason":"seed","launch":false}}')
  # ticket 453 review: a switched-off frontier wake drops the Tenant's planner-failed entry on this tick (test has a tenant file and is not dormant).
  Write-Utf8 "$testRoot\state\watchdog\planner-failed.json" ('{"test":{"since":"' + $seedAt453 + '","error":"seed"}}')
  Write-Utf8 "$testRoot\state\flags\frontier-wake-off" 'x'
  # An unrelated daemon row keeps the list non-empty (an empty read is a glitch) without making either static look running.
  Set-AgentsRows ('[{"id":"job-other","name":"unrelated-tool","state":"working","status":"idle","pid":77,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-1)) + '}]')
  $r10b2 = Run-Watchdog
  Write-Utf8 "$testRoot\bin\launch.ps1" $launchDoorOrig453
  $rf453 = (Get-Content "$testRoot\state\watchdog\respawn-failed.json" -Raw) | ConvertFrom-Json
  Assert-True (@($r10b2.launches | Where-Object { $_.name -eq 'pl-test' -and $_.launched -eq $false -and $_.reason -match 'mock refusal' }).Count -eq 1) 'the refusal must reach the shadow line with the door reason'
  Assert-True (@($r10b2.conditions) -contains 'launch-retry:pl-test') 'a refusal with no session must trip the launch-retry cap'
  Assert-True ((Get-PagedKeys $r10b2.newlyPaged) -contains 'launch-retry:pl-test') 'the refusal trip must page once'
  Assert-True (@($rf453.'pl-test'.attempts).Count -eq 2) 'the refusal must join the per-name count the seed started'
  Assert-True (@($r10b2.launches | Where-Object { $_.name -eq 'dispatcher' -and $_.launched -eq $true }).Count -eq 1) 'the successful launch must go through the door'
  Assert-True (-not $rf453.PSObject.Properties['dispatcher']) 'a successful launch must reset that name count, as a successful respawn does'
  $pf10b2453 = (Get-Content "$testRoot\state\watchdog\planner-failed.json" -Raw) | ConvertFrom-Json
  Assert-True (-not ($pf10b2453.PSObject.Properties.Name -contains 'test')) 'a switched-off frontier wake must drop the planner-failed entry it can no longer clear'
  Remove-Item "$testRoot\state\flags\frontier-wake-off", "$testRoot\state\watchdog\planner-failed.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow]"
  Remove-Item "$testRoot\state\watchdog\respawn-failed.json", "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case 10c: PAUSE launches nothing, and the run still applies (how a rate-limit PAUSE clears).
  Write-Utf8 "$testRoot\state\PAUSE" 'reason=test; setAt=now; until='
  $callsBefore = @(Get-LaunchCalls).Count
  $r10c = Run-Watchdog
  Remove-Item "$testRoot\state\PAUSE"
  Assert-True (@($r10c.launches | Where-Object { $_.name -eq 'pl-test' -and $_.launched -eq $false -and $_.reason -match 'PAUSE' }).Count -eq 1) 'PAUSE must record the un-launch with its reason'
  Assert-True (@(Get-LaunchCalls).Count -eq $callsBefore) 'PAUSE must not call the launch door'
  Assert-True ($r10c.mode -eq 'live') 'PAUSE does not demote the supervisor to shadow'

  # Case 10d: a check escalation of a paging kind pages once and files one escalation; a standing one is quiet; clearing clears.
  $strayRow = '{"id":"job-x","name":"ic-777","state":"working","status":"idle","pid":77,"startedAt":' + (Get-EpochMs $oldStart) + '}'
  Set-AgentsRows "[$dispRow,$plRow,$strayRow]"
  $r10d = Run-Watchdog
  Assert-True (@($r10d.conditions) -contains 'escalation:ic-777:stray') 'a stray must become an escalation condition'
  Assert-True ((Get-PagedKeys $r10d.newlyPaged) -contains 'escalation:ic-777:stray') 'a new escalation pages'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-777-stray.json').Count -eq 1) 'a new escalation leaves one escalation file'
  Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'ic-777') 'the banner carries the escalation'
  $r10d2 = Run-Watchdog
  Assert-True (@($r10d2.newlyPaged).Count -eq 0) 'a standing escalation must not page again'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-777-stray.json').Count -eq 1) 'a standing escalation must not be re-filed'
  Set-AgentsRows $noSentinelRows
  $r10d3 = Run-Watchdog
  Assert-True (-not (@($r10d3.conditions) -contains 'escalation:ic-777:stray')) 'a cleared escalation leaves the conditions'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\banner.txt")) 'a cleared escalation clears the banner'

  # Case 10d-orphan (fleet #252): a late IC whose manifest launch.ps1 already invalidated is an
  # orphan-late-session, not a stray: it is a paging kind (normal), files one escalation, and,
  # with state/flags/ic-cleanup-live absent, nothing is stopped even though this tick applies.
  [IO.Directory]::CreateDirectory("$testRoot\state\manifests") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-o1") | Out-Null
  $orphanManifest = "$testRoot\state\manifests\assignment-test-1001.json"
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-o1\state.json" (ConvertTo-Json @{ name = 'ic-1001'; detail = ''; waitingFor = ''; intent = ('/mattpocock-skills:implement Read the assignment manifest at ' + $orphanManifest + ' and the GitHub issue body and comments.') } -Compress)
  Write-Utf8 "$orphanManifest.invalidated.json" '{"schemaVersion":1,"manifestId":"assignment-test-1001","reason":"no session appeared within 15s"}'
  $orphanRow = '{"id":"job-o1","name":"ic-1001","state":"working","status":"idle","pid":1001,"startedAt":' + (Get-EpochMs $oldStart) + '}'
  Set-AgentsRows "[$dispRow,$plRow,$orphanRow]"
  $r10o = Run-Watchdog
  Assert-True (@($r10o.conditions) -contains 'escalation:ic-1001:orphan-late-session') 'an orphan late session must become an escalation condition'
  Assert-True (-not (@($r10o.conditions) -contains 'escalation:ic-1001:stray')) 'an orphan late session must not also be a stray'
  Assert-True ((@($r10o.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1001:orphan-late-session' })[0]).priority -eq 'normal') 'orphan-late-session pages at normal priority'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-1001-orphan-late-session.json').Count -eq 1) 'an orphan late session leaves one escalation file'
  $orphanApplied = @(Get-AppliedLines)[-1] | ConvertFrom-Json
  Assert-True (@($orphanApplied.stopped).Count -eq 0 -and @($orphanApplied.stopFailed).Count -eq 0) 'without state/flags/ic-cleanup-live the live tick stops nothing'
  $r10o2 = Run-Watchdog
  Assert-True (@($r10o2.newlyPaged).Count -eq 0) 'a standing orphan escalation must not page again'
  Set-AgentsRows $noSentinelRows
  $r10o3 = Run-Watchdog
  Assert-True (-not (@($r10o3.conditions) -contains 'escalation:ic-1001:orphan-late-session')) 'the orphan escalation clears once the row goes'
  Remove-Item "$orphanManifest.invalidated.json" -Force
  # ic-dead-before-ack (#253) is a paging kind too, wired here with #252 so the two land together. A canned
  # check report stands in for the real check (tests/sentinel-dead-before-ack.tests.ps1 covers that).
  $origCheckDba = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply,[string]$ReportPath="",[string]$Actor="sentinel",[string]$HealRespawn="")' + "`r`n" + '$r = @{ at = (Get-Date).ToUniversalTime().ToString("o"); applied = [bool]$Apply; respawned = @(); respawnFailed = @(); respawnDeferred = @(); launchNeeded = @(); retired = @(); worktrees = @(); sync = @(); pause = $null; ok = @(); escalate = @(@{ name = "ic-1002"; kind = "ic-dead-before-ack"; detail = "canned"; parent = "pl-test" }) }' + "`r`n" + '[IO.File]::WriteAllText($ReportPath, ($r | ConvertTo-Json -Depth 6))' + "`r`n")
  try { $r10dba = Run-Watchdog } finally { Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheckDba }
  Assert-True (@($r10dba.conditions) -contains 'escalation:ic-1002:ic-dead-before-ack') 'ic-dead-before-ack must become an escalation condition'
  Assert-True ((@($r10dba.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1002:ic-dead-before-ack' })[0]).priority -eq 'normal') 'ic-dead-before-ack pages at normal priority'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-1002-ic-dead-before-ack.json').Count -eq 1) 'ic-dead-before-ack leaves one escalation file'
  $r10dba2 = Run-Watchdog
  Assert-True (-not (@($r10dba2.conditions) -contains 'escalation:ic-1002:ic-dead-before-ack')) 'the ic-dead-before-ack escalation clears once the check stops raising it'
  # reservation-stranded (#256 AC2) is a paging kind too (normal). The Work record id is the escalation name, so the
  # key carries the tenant:issue-N colon; the escalation file name sanitizes it.
  $origCheckRs = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply,[string]$ReportPath="",[string]$Actor="sentinel",[string]$HealRespawn="")' + "`r`n" + '$r = @{ at = (Get-Date).ToUniversalTime().ToString("o"); applied = [bool]$Apply; respawned = @(); respawnFailed = @(); respawnDeferred = @(); launchNeeded = @(); retired = @(); worktrees = @(); sync = @(); pause = $null; ok = @(); escalate = @(@{ name = "nidus:issue-7"; kind = "reservation-stranded"; detail = "canned"; parent = "pl-nidus" }) }' + "`r`n" + '[IO.File]::WriteAllText($ReportPath, ($r | ConvertTo-Json -Depth 6))' + "`r`n")
  try { $r10rs = Run-Watchdog } finally { Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheckRs }
  Assert-True (@($r10rs.conditions) -contains 'escalation:nidus:issue-7:reservation-stranded') 'reservation-stranded must become an escalation condition'
  Assert-True ((@($r10rs.newlyPaged | Where-Object { $_.key -eq 'escalation:nidus:issue-7:reservation-stranded' })[0]).priority -eq 'normal') 'reservation-stranded pages at normal priority'
  Assert-True (@(Get-EscalationFiles '*-supervisor-nidus_issue-7-reservation-stranded.json').Count -eq 1) 'reservation-stranded leaves one escalation file'
  $r10rs2 = Run-Watchdog
  Assert-True (-not (@($r10rs2.conditions) -contains 'escalation:nidus:issue-7:reservation-stranded')) 'the reservation-stranded escalation clears once the check stops raising it'
  # respawn-loop (#257 Gap B) is a paging kind at NORMAL through the hardcoded default map (this fixture has no
  # config/cycle.json): a live session that keeps being respawned with no turn in between is held and nothing is lost.
  # respawn-loop-down (a session with NO process that keeps going down; the check respawns it anyway) is HIGH. The canned
  # check report also carries respawnHeld, as the real one does.
  $origCheckRl = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply,[string]$ReportPath="",[string]$Actor="sentinel",[string]$HealRespawn="")' + "`r`n" + '$r = @{ at = (Get-Date).ToUniversalTime().ToString("o"); applied = [bool]$Apply; respawned = @(); respawnFailed = @(); respawnDeferred = @(); respawnHeld = @(@{ name = "ic-1003"; jobId = "job-x"; attempts = 3 }); launchNeeded = @(); retired = @(); worktrees = @(); sync = @(); pause = $null; ok = @(); escalate = @(@{ name = "ic-1003"; kind = "respawn-loop"; detail = "canned"; parent = "pl-test" }, @{ name = "ic-1005"; kind = "respawn-loop-down"; detail = "canned"; parent = "pl-test" }) }' + "`r`n" + '[IO.File]::WriteAllText($ReportPath, ($r | ConvertTo-Json -Depth 6))' + "`r`n")
  try { $r10rl = Run-Watchdog } finally { Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheckRl }
  Assert-True (@($r10rl.conditions) -contains 'escalation:ic-1003:respawn-loop') 'respawn-loop must become an escalation condition'
  Assert-True ((@($r10rl.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1003:respawn-loop' })[0]).priority -eq 'normal') 'respawn-loop (a held live session) pages at normal priority via the default map'
  Assert-True (@($r10rl.conditions) -contains 'escalation:ic-1005:respawn-loop-down') 'respawn-loop-down must become an escalation condition'
  Assert-True ((@($r10rl.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1005:respawn-loop-down' })[0]).priority -eq 'high') 'respawn-loop-down (a session that keeps going down) pages at high priority via the default map'
  Assert-True (@($r10rl.conditions | Where-Object { "$_" -like 'config-invalid*' }).Count -eq 0) 'the respawn-loop case raises no config-invalid condition'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-1003-respawn-loop.json').Count -eq 1) 'respawn-loop leaves one escalation file'
  $r10rl2 = Run-Watchdog
  Assert-True (-not (@($r10rl2.conditions) -contains 'escalation:ic-1003:respawn-loop')) 'the respawn-loop escalation clears once the check stops raising it'
  # ic-first-turn-stale (#257 Gap A) is a paging kind at NORMAL through the default map (no config/cycle.json in this fixture).
  $origCheckFt = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply,[string]$ReportPath="",[string]$Actor="sentinel",[string]$HealRespawn="")' + "`r`n" + '$r = @{ at = (Get-Date).ToUniversalTime().ToString("o"); applied = [bool]$Apply; respawned = @(); respawnFailed = @(); respawnDeferred = @(); respawnHeld = @(); launchNeeded = @(); retired = @(); worktrees = @(); sync = @(); pause = $null; ok = @(); escalate = @(@{ name = "ic-1004"; kind = "ic-first-turn-stale"; detail = "canned"; parent = "pl-test" }) }' + "`r`n" + '[IO.File]::WriteAllText($ReportPath, ($r | ConvertTo-Json -Depth 6))' + "`r`n")
  try { $r10ft = Run-Watchdog } finally { Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheckFt }
  Assert-True (@($r10ft.conditions) -contains 'escalation:ic-1004:ic-first-turn-stale') 'ic-first-turn-stale must become an escalation condition'
  Assert-True ((@($r10ft.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1004:ic-first-turn-stale' })[0]).priority -eq 'normal') 'ic-first-turn-stale pages at normal priority via the default map'
  Assert-True (@($r10ft.conditions | Where-Object { "$_" -like 'config-invalid*' }).Count -eq 0) 'the ic-first-turn-stale case raises no config-invalid condition'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-1004-ic-first-turn-stale.json').Count -eq 1) 'ic-first-turn-stale leaves one escalation file'
  $r10ft2 = Run-Watchdog
  Assert-True (-not (@($r10ft2.conditions) -contains 'escalation:ic-1004:ic-first-turn-stale')) 'the ic-first-turn-stale escalation clears once the check stops raising it'

  # cleanup-pending (#265): the Sentinel's cleanup-pending pass escalates once a retire's job/worktree cleanup has failed 3 times. Normal priority.
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply,[string]$ReportPath="",[string]$Actor="sentinel",[string]$HealRespawn="")' + "`r`n" + '$r = @{ at = (Get-Date).ToUniversalTime().ToString("o"); applied = [bool]$Apply; respawned = @(); respawnFailed = @(); respawnDeferred = @(); launchNeeded = @(); retired = @(); worktrees = @(); sync = @(); pause = $null; ok = @(); escalate = @(@{ name = "ic-1003"; kind = "cleanup-pending"; detail = "canned"; parent = "dispatcher" }) }' + "`r`n" + '[IO.File]::WriteAllText($ReportPath, ($r | ConvertTo-Json -Depth 6))' + "`r`n")
  try { $r10cp = Run-Watchdog } finally { Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $origCheckRs }
  Assert-True (@($r10cp.conditions) -contains 'escalation:ic-1003:cleanup-pending') 'cleanup-pending must become an escalation condition'
  Assert-True ((@($r10cp.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1003:cleanup-pending' })[0]).priority -eq 'normal') 'cleanup-pending pages at normal priority'
  Assert-True (@(Get-EscalationFiles '*-supervisor-ic-1003-cleanup-pending.json').Count -eq 1) 'cleanup-pending leaves one escalation file'
  $r10cp2 = Run-Watchdog
  Assert-True (-not (@($r10cp2.conditions) -contains 'escalation:ic-1003:cleanup-pending')) 'the cleanup-pending escalation clears once the check stops raising it'

  # Case 10e: `blocked` is recorded as waiting, never paged, never filed.
  $blockedDisp = $dispRow.Replace('"state":"working"', '"state":"blocked"')
  Set-AgentsRows "[$blockedDisp,$plRow]"
  $r10e = Run-Watchdog
  Assert-True (@($r10e.waiting | Where-Object { $_.name -eq 'dispatcher' -and $_.kind -eq 'blocked' }).Count -eq 1) 'blocked must be recorded under waiting'
  Assert-True (@($r10e.conditions).Count -eq 0) 'blocked must not page'
  Assert-True (@(Get-EscalationFiles '*-supervisor-dispatcher-blocked.json').Count -eq 0) 'blocked must not be filed'

  # Case 10f: pageKinds is configurable; naming blocked makes it page.
  [IO.Directory]::CreateDirectory("$testRoot\config") | Out-Null
  Write-Utf8 "$testRoot\config\cycle.json" '{"supervisor":{"pageKinds":["stray","blocked"]}}'
  $r10f = Run-Watchdog
  Assert-True (@($r10f.conditions) -contains 'escalation:dispatcher:blocked') 'a configured kind must page'
  Remove-Item "$testRoot\config\cycle.json"
  Set-AgentsRows $noSentinelRows
  $null = Run-Watchdog

  # Case 10g: a respawn files an escalation naming the parent (the re-send nudge the Sentinel used to message).
  $stoppedPl = $plRow.Replace('"state":"working"', '"state":"stopped"')
  # fleet #121: a static is respawned (not relaunched through launch.ps1) only when its job
  # is the live roster's own and its frozen flags match what launch.ps1 passes today.
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","status":"active","jobId":"job-p","model":"opus-5.5"}]}'
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-p") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-p\state.json" '{"state":"stopped","respawnFlags":["--name","pl-test","--agent","project-lead","--model","claude-opus-5-5"]}'
  Set-AgentsRows "[$dispRow,$stoppedPl]"
  $r10g = Run-Watchdog
  Assert-True (@($r10g.proposed.respawned | Where-Object { $_.name -eq 'pl-test' }).Count -eq 1) 'a stopped static session is respawned by the applied check'
  Assert-True (@($r10g.notified | Where-Object { $_.name -eq 'pl-test' -and $_.kind -eq 'respawned' -and $_.parent -eq 'dispatcher' }).Count -eq 1) 'the respawn must be recorded as notified to the parent'
  $respawnFiles = @(Get-EscalationFiles '*-supervisor-pl-test-respawned.json')
  Assert-True ($respawnFiles.Count -eq 1) 'a respawn must leave one escalation file'
  $respawnEsc = (Get-Content $respawnFiles[0].FullName -Raw) | ConvertFrom-Json
  Assert-True ($respawnEsc.parent -eq 'dispatcher' -and $respawnEsc.detail -match 're-send') 'the respawn escalation must name the parent and the nudge'
  # A session that will not stay up is respawned again next tick: one condition, no second file.
  $r10g2 = Run-Watchdog
  Assert-True (@($r10g2.proposed.respawned | Where-Object { $_.name -eq 'pl-test' }).Count -eq 1) 'the check still respawns the stopped session'
  Assert-True (@($r10g2.notified).Count -eq 0) 'an unchanged respawn must not be re-notified'
  Assert-True (@($r10g2.waiting | Where-Object { $_.name -eq 'pl-test' -and $_.kind -eq 'respawned-again' }).Count -eq 1) 'the repeat must be recorded as waiting'
  Assert-True (@(Get-EscalationFiles '*-supervisor-pl-test-respawned.json').Count -eq 1) 'a repeated respawn must not file again'
  Set-AgentsRows $noSentinelRows
  $null = Run-Watchdog
  Set-AgentsRows "[$dispRow,$stoppedPl]"
  $r10g3 = Run-Watchdog
  Assert-True (@($r10g3.notified | Where-Object { $_.name -eq 'pl-test' }).Count -eq 1) 'a respawn after a clean tick is a new event and notifies again'
  # fleet #257 Gap B, end to end through the applying tick: the ticks above are respawns #1-#3 of this suite's pl-test
  # (Run-Watchdog resets the respawn streak before every tick, so the bound is not under test elsewhere in this
  # suite; tests/sentinel-respawn-loop.tests.ps1 owns it). Seed three recent attempts on the same job and keep them.
  $loopSeed = @(3, 2, 1 | ForEach-Object { (Get-Date).ToUniversalTime().AddMinutes(-$_).ToString('o') })
  Write-Utf8 "$testRoot\state\sentinel\respawn-streak.json" (([ordered]@{ 'pl-test' = [ordered]@{ jobId = 'job-p'; attempts = @($loopSeed); lastReason = 'seeded' } }) | ConvertTo-Json -Depth 6)
  Set-Heartbeat 'pl-test' 60
  $script:KeepRespawnStreak = $true
  try { $r10gl = Run-Watchdog } finally { $script:KeepRespawnStreak = $false }
  $loopCheck = Get-Content "$testRoot\state\sentinel\last-check.json" -Raw | ConvertFrom-Json
  Assert-True (@($loopCheck.respawnHeld | Where-Object { $_.name -eq 'pl-test' -and [int]$_.attempts -eq 3 }).Count -eq 1 -and @($loopCheck.respawned | Where-Object { $_.name -eq 'pl-test' }).Count -eq 0) 'the fourth verified respawn of the same job is held by the applying tick, not run'
  Assert-True (@($r10gl.conditions) -contains 'escalation:pl-test:respawn-loop') 'a held respawn must become a respawn-loop escalation condition'
  Assert-True ((@($r10gl.newlyPaged | Where-Object { $_.key -eq 'escalation:pl-test:respawn-loop' })[0]).priority -eq 'normal') 'a held respawn pages at normal priority through the config-free default'
  Set-AgentsRows $noSentinelRows
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Remove-Item "$testRoot\profile\.claude\jobs\job-p\state.json" -ErrorAction SilentlyContinue

  # Case 10g-strict: an unreadable daemon list under the flag must not read as "no Sentinel running".
  # fleet #454 (review 1-4): with both reads failing this tick is blind. Its delivered entries of the blind families (the child's
  # too), the triage-frontier Pages of a shadow tick and notified.json come through unchanged. The mock fails every agents call
  # here (MOCK_CLAUDE_FAIL); the child-only path is Case A of #454 (MOCK_AGENTS_FAIL_AT).
  $blindAt10 = (Get-Date).ToUniversalTime().AddMinutes(-30).ToString('o')
  $entry10 = '{"firstSeen":"' + $blindAt10 + '","lastSeen":"' + $blindAt10 + '","detail":"carried","deliveredAt":"' + $blindAt10 + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null}'
  $blindKeys10 = @('escalation:ic-970:stray', 'launch-retry:ic-980', 'human-wait:pl-test', 'permission-wait:ic-950:job-ic-950', 'double-actor', 'fleet-dead', 'triage-frontier-unreadable:principal:test', 'triage-frontier-unreadable:arbiter:test')
  $savedPaged10 = if (Test-Path "$testRoot\state\watchdog\paged.json") { Get-Content "$testRoot\state\watchdog\paged.json" -Raw } else { $null }
  $savedNotified10 = if (Test-Path "$testRoot\state\watchdog\notified.json") { Get-Content "$testRoot\state\watchdog\notified.json" -Raw } else { $null }
  Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{' + (($blindKeys10 | ForEach-Object { '"' + $_ + '":' + $entry10 }) -join ',') + '}')
  Write-Utf8 "$testRoot\state\watchdog\notified.json" ('{"ic-990:job-ic-990":"' + $blindAt10 + '"}')
  Write-Utf8 "$testRoot\state\flags\principal-live" 'x'
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  # fleet #454 (review 1): counts the agents calls of one tick and fails the one named by MOCK_AGENTS_FAIL_AT (the child's read, alone).
  $mockAgentsCountedPs1 = @'
$counter = 'TESTROOT\mock-bin\agents-calls.txt'
$n = 1; if (Test-Path $counter) { $n = [int]((Get-Content $counter -Raw).Trim()) + 1 }
Set-Content -Path $counter -Value $n -Encoding ASCII
if ("$n" -eq "$env:MOCK_AGENTS_FAIL_AT") { [Console]::Error.WriteLine('mock agents unavailable'); exit 9 }
[Console]::Out.Write((Get-Content -LiteralPath 'TESTROOT\mock-agents.json' -Raw))
'@
  Write-Utf8 "$testRoot\mock-bin\mock-agents-counted.ps1" ($mockAgentsCountedPs1.Replace('TESTROOT', $testRoot))
  $env:MOCK_CLAUDE_FAIL = '1'
  Write-Utf8 "$testRoot\mock-bin\claude.cmd" ('@echo off' + "`r`n" + 'if "%MOCK_CLAUDE_FAIL%"=="1" exit /b 9' + "`r`n" + 'if "%1"=="agents" if not "%MOCK_AGENTS_FAIL_AT%"=="" goto counted' + "`r`n" + 'if "%1"=="agents" type "' + $testRoot + '\mock-agents.json"' + "`r`n" + 'if "%1"=="respawn" powershell -NoProfile -ExecutionPolicy Bypass -File "' + $testRoot + '\mock-bin\mock-respawn.ps1" %2' + "`r`n" + 'exit /b 0' + "`r`n" + ':counted' + "`r`n" + 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + $testRoot + '\mock-bin\mock-agents-counted.ps1"' + "`r`n")
  $appliedBefore = @(Get-AppliedLines).Count
  $r10s = Run-Watchdog
  Remove-Item Env:MOCK_CLAUDE_FAIL
  Remove-Item "$testRoot\state\flags\principal-live", "$testRoot\state\flags\arbiter-live" -ErrorAction SilentlyContinue
  Assert-True ($r10s.mode -eq 'shadow' -and $r10s.modeReason -match 'unreadable') 'a failed daemon read must keep the run in shadow'
  Assert-True (@(Get-AppliedLines).Count -eq $appliedBefore) 'a failed daemon read must apply nothing'
  $pagedAfter10 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
  foreach ($k in $blindKeys10) { Assert-True ($null -ne $pagedAfter10.PSObject.Properties[$k] -and "$($pagedAfter10.PSObject.Properties[$k].Value.deliveredAt)" -eq $blindAt10) "a tick that cannot read the sessions must carry $k forward unchanged" }
  $notifiedAfter10 = (Get-Content "$testRoot\state\watchdog\notified.json" -Raw) | ConvertFrom-Json
  Assert-True ($null -ne $notifiedAfter10.PSObject.Properties['ic-990:job-ic-990'] -and @($notifiedAfter10.PSObject.Properties).Count -eq 1) 'a tick that cannot read the sessions must leave notified.json as it was'
  if ($null -ne $savedPaged10) { Write-Utf8 "$testRoot\state\watchdog\paged.json" $savedPaged10 } else { Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue }
  if ($null -ne $savedNotified10) { Write-Utf8 "$testRoot\state\watchdog\notified.json" $savedNotified10 } else { Remove-Item "$testRoot\state\watchdog\notified.json" -ErrorAction SilentlyContinue }

  # Case 10h: -Verify under the flag never applies.
  $appliedBefore = @(Get-AppliedLines).Count
  $r10h = Run-Watchdog -Verify
  Assert-True ($r10h.mode -eq 'shadow') '-Verify must not go live'
  Assert-True (@(Get-AppliedLines).Count -eq $appliedBefore) '-Verify must apply nothing'

  # Case 10i: removing the flag returns the run to shadow and re-expects the Sentinel.
  Remove-Item "$testRoot\state\flags\sentinel-off"
  $appliedBefore = @(Get-AppliedLines).Count
  $r10i = Run-Watchdog
  Assert-True ($r10i.mode -eq 'shadow') 'without the flag the run is shadow again'
  Assert-True (@($r10i.proposed.launchNeeded | Where-Object { $_.name -eq 'sentinel' }).Count -eq 1) 'without the flag the missing Sentinel is launchNeeded again'
  Assert-True (@(Get-AppliedLines).Count -eq $appliedBefore) 'shadow applies nothing'
  Assert-True (@($r10i.launches).Count -eq 0) 'shadow launches nothing'


  # ===== Ticket 09 ruling 2: the frontier wake =====
  # A mock rotate.ps1 records every -Wake call and answers like the real one; the planner
  # runs for real against a fixture issue file (FLEET_GITHUB_ISSUES_FIXTURE).
  foreach ($f in 'assignment.js','usage-limit.js','premises.js','work-state.js','exclusions.js','notify.js','assignment-parity.js','triage.js') { [IO.File]::Copy("$sourceRoot\bin\$f", "$testRoot\bin\$f", $true) }
  [IO.Directory]::CreateDirectory("$testRoot\state\work") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\state\watch") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\config") | Out-Null
  Write-Utf8 "$testRoot\config\cycle.json" '{"supervisor":{"pageKinds":["stray"]},"frontierWake":{"cooldownMinutes":60,"sources":["frontier","outbox"]}}'
  Write-Utf8 "$testRoot\bin\rotate.ps1" ('param([string]$Name,[string]$Wake,[switch]$Force,[switch]$DryRun)' + "`r`n" + '[IO.File]::AppendAllText("' + $testRoot.Replace('\', '\\') + '\rotate-calls.txt", "$Name|$Wake`n")' + "`r`n" + 'if ($env:MOCK_ROTATE_EXIT_AT -and @(Get-Content "' + $testRoot.Replace('\', '\\') + '\rotate-calls.txt").Count -eq [int]$env:MOCK_ROTATE_EXIT_AT) { [Environment]::Exit(3) }' + "`r`n" + 'if ($env:MOCK_ROTATE_DEFER -eq "1") { Write-Output (@{ rotated = @(); deferred = @("$Name`: session is mid-turn (status busy)"); outcomes = @(@{ name = $Name; status = "deferred"; reason = "session is mid-turn (status busy)" }) } | ConvertTo-Json -Compress -Depth 6); exit 0 }' + "`r`n" + 'if ($env:MOCK_ROTATE_FAIL -eq "1") { Write-Output (@{ rotated = @(); deferred = @(); outcomes = @(@{ name = $Name; status = "failed"; reason = "no active live-roster entry" }) } | ConvertTo-Json -Compress -Depth 6); exit 5 }' + "`r`n" + 'Write-Output (@{ rotated = @($Name); deferred = @(); outcomes = @(@{ name = $Name; status = "rotated"; reason = $null }) } | ConvertTo-Json -Compress -Depth 6)' + "`r`n" + 'exit 0' + "`r`n")
  function Get-RotateCalls { if (Test-Path "$testRoot\rotate-calls.txt") { @(Get-Content "$testRoot\rotate-calls.txt") } else { @() } }
  function Get-AlertLines { if (Test-Path "$testRoot\state\alerts\alerts.jsonl") { @(Get-Content "$testRoot\state\alerts\alerts.jsonl" | Where-Object { $_ }) } else { @() } }
  $wakeFixture = "$testRoot\issues-fixture.json"
  Write-Utf8 $wakeFixture '[{"number":501,"title":"Ready","url":"https://github.com/owner/repo/issues/501","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'
  $env:FLEET_GITHUB_ISSUES_FIXTURE = $wakeFixture
  # Live supervision is the precondition (a rollback case above removed the flag).
  Write-Utf8 (Join-Path $testRoot 'state\flags\sentinel-off') 'wake test'
  Remove-Item (Join-Path $testRoot 'state\heartbeats\sentinel.json') -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $testRoot 'state\watchdog\paged.json') -ErrorAction SilentlyContinue
  (Get-Content "$testRoot\tenants\test.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_ | Add-Member -NotePropertyName readyLabel -NotePropertyValue 'ready-for-agent' -Force; $_ | Add-Member -NotePropertyName maxIcs -NotePropertyValue 2 -Force; $_ | Add-Member -NotePropertyName ownerLogin -NotePropertyValue 'cory-owner' -Force; $_ | ConvertTo-Json -Compress } | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  $leadStart = Get-EpochMs (Get-Date).AddHours(-2)
  $idleLeadRows = '[' + $dispRow + ',{"id":"job-p","name":"pl-test","state":"working","status":"idle","pid":13,"startedAt":' + $leadStart + '}]'
  $busyLeadRows = $idleLeadRows.Replace('"status":"idle","pid":13', '"status":"busy","pid":13')
  Remove-Item "$testRoot\state\PAUSE" -ErrorAction SilentlyContinue
  foreach ($n in 'dispatcher','pl-test') { Set-Heartbeat $n 5 }

  # Case W1: idle lead + non-empty frontier + a free slot -> one wake through rotate.ps1 -Wake, one alert line.
  Set-AgentsRows $idleLeadRows
  $w1 = Run-Watchdog
  $wake1 = @($w1.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake1.decision -eq 'woken') "an idle lead with a frontier must be woken (got $($wake1.decision): $($wake1.reason)) mode=$($w1.mode) why=$($w1.modeReason) wakes=$(($w1.frontierWakes | ConvertTo-Json -Compress -Depth 5)) conditions=$(@($w1.conditions) -join ',')"
  Assert-True ((@($wake1.evidence) -join ' ') -match 'frontier #501') 'the wake evidence must name the frontier'
  Assert-True (@(Get-RotateCalls) -contains 'pl-test|frontier #501') 'the wake must go through rotate.ps1 -Wake with the evidence'
  $alerts1 = @(Get-AlertLines)
  Assert-True ($alerts1.Count -eq 1 -and ($alerts1[0] | ConvertFrom-Json).kind -eq 'frontier-wake') 'every executed wake must write one alert audit line'
  Assert-True ((Test-Path "$testRoot\state\watchdog\frontier-wake.json")) 'the wake state must be recorded'

  # Case W2: same evidence again inside the cooldown -> no second wake, no second alert.
  $w2 = Run-Watchdog
  $wake2 = @($w2.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake2.decision -eq 'cooldown') "the same evidence inside the cooldown must not wake again (got $($wake2.decision))"
  Assert-True (@(Get-RotateCalls).Count -eq 1) 'no second rotate call inside the cooldown'
  Assert-True (@(Get-AlertLines).Count -eq 1) 'no second alert inside the cooldown'

  # Case W3: a busy lead is never woken; the boundary belongs to rotate.ps1 and the watchdog does not even ask.
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Set-AgentsRows $busyLeadRows
  $w3 = Run-Watchdog
  $wake3 = @($w3.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake3.decision -eq 'none' -and $wake3.reason -match 'busy') 'a busy lead must not be woken'
  Assert-True (@(Get-RotateCalls).Count -eq 1) 'a busy lead must not reach rotate.ps1'

  # Case W4: rotate.ps1 deferring (its own boundary check) is recorded as deferred, no alert, no state.
  Set-AgentsRows $idleLeadRows
  $env:MOCK_ROTATE_DEFER = '1'
  $w4 = Run-Watchdog
  Remove-Item Env:MOCK_ROTATE_DEFER
  $wake4 = @($w4.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake4.decision -eq 'deferred') "a deferred rotation must be recorded as deferred (got $($wake4.decision))"
  Assert-True (@(Get-AlertLines).Count -eq 1) 'a deferred wake must not alert'

  # Case W4b (fleet #359): a failed rotation (no live-roster entry for the lead) is failed, not deferred, and pages wake-failed:pl-test at high.
  $env:MOCK_ROTATE_FAIL = '1'
  $w4b = Run-Watchdog
  Remove-Item Env:MOCK_ROTATE_FAIL
  $wake4b = @($w4b.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake4b.decision -eq 'failed' -and "$($wake4b.reason)" -match 'no active live-roster entry') "a failed rotation must be recorded as failed, not deferred (got $($wake4b.decision): $($wake4b.reason))"
  Assert-True (@($w4b.conditions) -contains 'wake-failed:pl-test') 'a failed lead wake must raise wake-failed:pl-test'
  Assert-True (@($w4b.newlyPaged | Where-Object { $_.key -eq 'wake-failed:pl-test' })[0].priority -eq 'high') 'wake-failed must page at high'
  Assert-True (@(Get-AlertLines).Count -eq 1) 'a failed wake must not alert'

  # Case W5: no slot -> no wake even with a frontier.
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-1","role":"ic","tenant":"test","status":"active"},{"name":"ic-2","role":"ic","tenant":"test","status":"active"}]}'
  $w5 = Run-Watchdog
  $wake5 = @($w5.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake5.decision -eq 'none' -and $wake5.reason -match 'no slot') "without an IC slot the frontier must not wake (got $($wake5.decision): $($wake5.reason))"
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'

  # Case W6: an empty frontier but an undelivered outbox wake newer than the lead's session -> wake on the outbox.
  # fleet #141: "the lead's session" is its door launch (live roster launchedAt), which a respawn never moves.
  Write-Utf8 $wakeFixture '[]'
  Write-Utf8 "$testRoot\state\roster.json" ('{"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","status":"active","launchedAt":"' + (Get-Date).ToUniversalTime().AddHours(-2).ToString('o') + '"}]}')
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ('{"at":"' + (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o') + '","recordId":"test:issue-7","wake":"checks-settled"}' + "`n" + '{"at":"' + (Get-Date).ToUniversalTime().AddHours(-5).ToString('o') + '","recordId":"test:issue-8","wake":"checks-settled"}' + "`n")
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  # #311: a checks-settled line counts only while its record is in active.json in `review`; give both lines their records.
  $activeBeforeW6 = Get-Content "$testRoot\state\work\active.json" -Raw
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test:issue-7":{"tenant":"test","issue":7,"state":"review"},"test:issue-8":{"tenant":"test","issue":8,"state":"review"}}}'
  $w6 = Run-Watchdog
  $wake6 = @($w6.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake6.decision -eq 'woken' -and ((@($wake6.evidence) -join ' ') -match 'outbox checks-settled x1')) "an undelivered outbox wake must wake the lead, and only the one newer than the session counts (got $($wake6.decision): $(@($wake6.evidence) -join ' '))"
  $w6b = Run-Watchdog
  $wake6b = @($w6b.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake6b.decision -eq 'none') 'a consumed outbox wake must not wake again'
  Write-Utf8 "$testRoot\state\work\active.json" $activeBeforeW6
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'

  # Case W6r (#204): a resolution wake (a record left escalated or hold) wakes the idle lead that raised it, and the
  # reason names the record and both states. One the lead performed itself, or one the Principal raised, does not.
  function New-ResolutionLine { param([double]$MinutesAgo, [string]$Record, [string]$From, [string]$To, [string]$RaisedBy, [string]$Actor)
    ([ordered]@{ at = (Get-Date).ToUniversalTime().AddMinutes(-$MinutesAgo).ToString('o'); recordId = "test:$Record"; revision = 6; eventSequence = 6; wake = 'resolution'; idempotencyKey = "k-$Record:resolution"; actor = $Actor; from = $From; to = $To; raisedBy = $RaisedBy; evidence = 'Cory ruled' } | ConvertTo-Json -Compress)
  }
  Write-Utf8 "$testRoot\state\roster.json" ('{"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","status":"active","launchedAt":"' + (Get-Date).ToUniversalTime().AddHours(-2).ToString('o') + '"}]}')
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ((@((New-ResolutionLine 20 'issue-30' 'escalated' 'revision' 'pe-test' 'cory'), (New-ResolutionLine 15 'issue-31' 'hold' 'merged' 'pl-test' 'pl-test'), (New-ResolutionLine 14 'issue-35' 'escalated' 'ci-wait' 'pl-test' 'cory')) -join "`n") + "`n")
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  $callsBeforeR = @(Get-RotateCalls).Count
  $w6r0 = Run-Watchdog
  $wake6r0 = @($w6r0.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wake6r0.decision -eq 'none' -and @(Get-RotateCalls).Count -eq $callsBeforeR) "a Principal's resolution, the lead's own, and one into ci-wait (checks-settled follows) must not wake the lead (got $($wake6r0.decision): $(@($wake6r0.evidence) -join ' '))"
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ((@((New-ResolutionLine 10 'issue-32' 'escalated' 'review' 'pl-test' 'cory'), (New-ResolutionLine 9 'issue-33' 'hold' 'merged' 'pl-test' 'pr-watch')) -join "`n") + "`n")
  $w6r = Run-Watchdog
  $wake6r = @($w6r.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $wake6rText = (@($wake6r.evidence) -join '; ')
  Assert-True ($wake6r.decision -eq 'woken' -and $wake6rText -match 'outbox resolution x2') "an idle lead must be woken by resolution wakes (got $($wake6r.decision): $wake6rText)"
  Assert-True ($wake6rText -match 'resolved test:issue-32 escalated -> review' -and $wake6rText -match 'resolved test:issue-33 hold -> merged') "the wake reason must name each record and both states (got $wake6rText)"
  # #311: the -Wake argument is the reason plus a brief naming each delivered line's record.
  Assert-True (@(Get-RotateCalls) -contains "pl-test|$wake6rText [records: resolution test:issue-32; resolution test:issue-33]") 'the resolution wake must go through rotate.ps1 -Wake carrying that reason and the records brief'
  $w6rb = Run-Watchdog
  Assert-True (@($w6rb.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0].decision -eq 'none') 'a delivered resolution wake must not wake again'
  # PAUSE still stops it. The line is stamped after any watermark and the wake state is reset, so only PAUSE can be why nothing rotates;
  # the unpaused control run over the same line then wakes.
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ((New-ResolutionLine 0 'issue-34' 'escalated' 'implementing' 'pl-test' 'cory') + "`n")
  Write-Utf8 "$testRoot\state\PAUSE" 'paused for the resolution wake case'
  $callsBeforeP = @(Get-RotateCalls).Count
  [void](Run-Watchdog)
  Assert-True (@(Get-RotateCalls).Count -eq $callsBeforeP) 'PAUSE must stop a resolution wake'
  Remove-Item "$testRoot\state\PAUSE" -ErrorAction SilentlyContinue
  $w6rc = Run-Watchdog
  Assert-True (@($w6rc.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0].decision -eq 'woken' -and @(Get-RotateCalls).Count -eq $callsBeforeP + 1) 'without PAUSE the same resolution wakes the lead (control)'
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ''
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'

  # Case W7: state/flags/frontier-wake-off disables the wake entirely.
  Write-Utf8 $wakeFixture '[{"number":502,"title":"Ready","url":"https://github.com/owner/repo/issues/502","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\flags\frontier-wake-off" 'x'
  $callsBefore = @(Get-RotateCalls).Count
  $w7 = Run-Watchdog
  Assert-True (@($w7.frontierWakes).Count -eq 0 -and @(Get-RotateCalls).Count -eq $callsBefore) 'the flag must disable the wake'
  Remove-Item "$testRoot\state\flags\frontier-wake-off"

  # Case W8 (ticket 76, ADR 0012): a frontier wake writes one alerts.jsonl line
  # and makes ZERO network calls, even with FLEET_ALERT_WEBHOOK configured
  # (Send-FleetAlert is gone; before this ticket the wake POSTed to it).
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  $webhookLog = Join-Path $testRoot 'webhook-requests.log'
  [IO.File]::WriteAllText($webhookLog, '')
  $webhookPort = Get-Random -Minimum 20000 -Maximum 40000
  $webhookPrefix = "http://127.0.0.1:$webhookPort/"
  $webhookJob = Start-Job -ScriptBlock {
    param($Prefix, $LogPath, $TimeoutMs)
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($Prefix)
    $listener.Start()
    $asyncResult = $listener.BeginGetContext($null, $null)
    if ($asyncResult.AsyncWaitHandle.WaitOne($TimeoutMs)) {
      $context = $listener.EndGetContext($asyncResult)
      Add-Content -Path $LogPath -Value 'received a request'
      $context.Response.OutputStream.Close()
    }
    $listener.Stop()
  } -ArgumentList $webhookPrefix, $webhookLog, 1500
  Start-Sleep -Milliseconds 400
  $env:FLEET_ALERT_WEBHOOK = $webhookPrefix
  Write-Utf8 $wakeFixture '[{"number":503,"title":"Ready","url":"https://github.com/owner/repo/issues/503","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'
  $alertsBeforeZeroPost = @(Get-AlertLines).Count
  $wZero = Run-Watchdog
  $wakeZero = @($wZero.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($wakeZero.decision -eq 'woken') "this case needs a real wake to prove zero POSTs (got $($wakeZero.decision): $($wakeZero.reason))"
  Assert-True (@(Get-AlertLines).Count -eq $alertsBeforeZeroPost + 1) 'a frontier wake must still write one alerts.jsonl line'
  Wait-Job $webhookJob -Timeout 5 | Out-Null
  Assert-True (-not (Get-Content $webhookLog -Raw)) 'a frontier wake must make zero POSTs even with a webhook configured'
  Remove-Job $webhookJob -Force -ErrorAction SilentlyContinue
  Remove-Item Env:FLEET_ALERT_WEBHOOK
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue

  # Case W9 (ticket 386): a dormant tenant keeps its down lead down, and new work (an in-flight Work record)
  # brings it back through the one launch door in the same tick. The tenant is quiet here: an empty planner
  # fixture, the gh mock answers [] for triage and PRs, and no Work record. dormancy.js is copied for this case only.
  $quietFixture = "$testRoot\quiet-fixture.json"
  Write-Utf8 $quietFixture '[]'
  $env:FLEET_GITHUB_ISSUES_FIXTURE = $quietFixture
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = $quietFixture
  $env:FLEET_GITHUB_PRS_FIXTURE = $quietFixture
  [IO.File]::Copy("$sourceRoot\bin\dormancy.js", "$testRoot\bin\dormancy.js", $true)
  $activeBeforeW9 = if (Test-Path "$testRoot\state\work\active.json") { Get-Content "$testRoot\state\work\active.json" -Raw } else { $null }
  # The wake outbox has only consumed lines for this tenant: the consumed watermark stands at now (a missing one reads awake).
  Write-Utf8 "$testRoot\state\watchdog\frontier-wake.json" ('{"tenants":{"test":{"outboxConsumedThrough":"' + (Get-Date).ToUniversalTime().ToString('o') + '"}}}')
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{}}'
  Remove-Item "$testRoot\launch-calls.txt" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow]"
  $w9 = Run-Watchdog
  Assert-True (@($w9.launches | Where-Object { $_.name -eq 'pl-test' }).Count -eq 0) "a dormant tenant's down lead is not launched (launches: $($w9.launches | ConvertTo-Json -Compress -Depth 4))"
  Assert-True (@(Get-LaunchCalls).Count -eq 0) 'a dormant tenant launches nothing through the door'
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-901":{"tenant":"test","issue":901,"state":"implementing"}}}'
  $w9b = Run-Watchdog
  Assert-True (@($w9b.launches | Where-Object { $_.name -eq 'pl-test' -and $_.launched -eq $true }).Count -eq 1) "new work wakes the down lead within the same tick (launches: $($w9b.launches | ConvertTo-Json -Compress -Depth 4))"
  Assert-True (@(Get-LaunchCalls) -contains 'FromRoster=pl-test') 'the wake goes through launch.ps1 -FromRoster'
  Remove-Item "$testRoot\bin\dormancy.js", "$testRoot\state\watchdog\dormancy.json", $quietFixture -ErrorAction SilentlyContinue
  if ($null -ne $activeBeforeW9) { Write-Utf8 "$testRoot\state\work\active.json" $activeBeforeW9 } else { Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue }
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Remove-Item Env:FLEET_TRIAGE_ISSUES_FIXTURE, Env:FLEET_GITHUB_PRS_FIXTURE -ErrorAction SilentlyContinue
  $env:FLEET_GITHUB_ISSUES_FIXTURE = $wakeFixture

  # ===== Ticket 75 (ADR 0012): fleet-dead requires stale heartbeats AND work waiting =====
  # A session with nothing to do takes no turns and its heartbeat goes stale too;
  # that is not an outage. Reuses the frontier/wake fixtures already wired above
  # (assignment.js, the tenant's maxIcs/readyLabel, the empty live roster).
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watch\wake-outbox.jsonl" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Write-Utf8 $wakeFixture '[]'
  $env:FLEET_GITHUB_ISSUES_FIXTURE = $wakeFixture
  Set-AgentsRows $idleLeadRows
  foreach ($n in 'dispatcher','pl-test') { Set-Heartbeat $n 90 }

  # Case FD1 (red-tell): all statics stale, empty frontier, no active records, no
  # outbox lines -> today this raises fleet-dead; after, nothing, and the shadow
  # line records idle.
  $fd1 = Run-Watchdog
  Assert-True (-not (@($fd1.conditions) -contains 'fleet-dead')) 'staleness alone must not raise fleet-dead when nothing is waiting'
  Assert-True (@($fd1.conditions).Count -eq 0) 'an idle tick must raise no condition'
  Assert-True ($fd1.idle -eq $true) 'an idle tick must record idle:true on the shadow line'

  # Case FD2 (control a): a frontier candidate with a free slot must still page.
  Write-Utf8 $wakeFixture '[{"number":701,"title":"Ready","url":"https://github.com/owner/repo/issues/701","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'
  $fd2 = Run-Watchdog
  Assert-True (@($fd2.conditions) -contains 'fleet-dead') 'a waiting frontier candidate must still raise fleet-dead'
  Assert-True ($fd2.idle -ne $true) 'a paging tick must not record idle'
  Write-Utf8 $wakeFixture '[]'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD3 (control b): one implementing active record must still page.
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-801":{"tenant":"test","issue":801,"state":"implementing"}}}'
  $fd3 = Run-Watchdog
  Assert-True (@($fd3.conditions) -contains 'fleet-dead') 'an implementing record must still raise fleet-dead'
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD3b: a record in hold alone must not page.
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-802":{"tenant":"test","issue":802,"state":"hold"}}}'
  $fd3b = Run-Watchdog
  Assert-True (-not (@($fd3b.conditions) -contains 'fleet-dead')) 'a hold record alone must not raise fleet-dead'
  Assert-True ($fd3b.idle -eq $true) 'hold-only work must still read as idle'
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD4 (control c): one unconsumed checks-settled outbox line must still page.
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ('{"at":"' + (Get-Date).ToUniversalTime().ToString('o') + '","recordId":"test:issue-9","wake":"checks-settled"}' + "`n")
  $fd4 = Run-Watchdog
  Assert-True (@($fd4.conditions) -contains 'fleet-dead') 'an unconsumed wake must still raise fleet-dead'
  Remove-Item "$testRoot\state\watch\wake-outbox.jsonl"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD5 (control d): an unreadable active.json fails toward paging.
  Write-Utf8 "$testRoot\state\work\active.json" '{oops'
  $fd5 = Run-Watchdog
  Assert-True (@($fd5.conditions) -contains 'fleet-dead') 'an unreadable active.json must fail toward paging'
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD6: staleMinutes is configurable via config/cycle.json watchdog.staleMinutes.
  Write-Utf8 "$testRoot\config\cycle.json" '{"watchdog":{"staleMinutes":30}}'
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-803":{"tenant":"test","issue":803,"state":"implementing"}}}'
  foreach ($n in 'dispatcher','pl-test') { Set-Heartbeat $n 40 }
  $fd6 = Run-Watchdog
  Assert-True (@($fd6.conditions) -contains 'fleet-dead') 'a 40-min heartbeat must trip a 30-min configured threshold'
  Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'threshold 30') 'the configured staleMinutes must appear in the condition detail'
  Remove-Item "$testRoot\config\cycle.json"
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 90 }   # FD6 left them at 40 min, under the default 45-min threshold restored above

  # ===== #302 (ADR 0012 amendment): a static session waiting on Cory counts as waiting, not dead =====
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-d") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-p") | Out-Null
  $hwBlockedDisp = $dispRow.Replace('"state":"working"', '"state":"blocked"')
  $hwBlockedPl = $plRow.Replace('"state":"working"', '"state":"blocked"')
  Write-Utf8 $wakeFixture '[{"number":701,"title":"Ready","url":"https://github.com/owner/repo/issues/701","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD-HW1: work is waiting and EVERY stale static carries a human-wait -> no fleet-dead, waiting:true.
  Set-AgentsRows "[$hwBlockedDisp,$hwBlockedPl]"
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-d\state.json" '{"needs":"reply go to merge PR #41","updatedAt":"2026-01-01T00:00:00Z"}'
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-p\state.json" '{"needs":"reply go to merge PR #42","updatedAt":"2026-01-01T00:00:00Z"}'
  $fdhw1 = Run-Watchdog
  Assert-True (@($fdhw1.conditions) -contains 'human-wait:dispatcher' -and @($fdhw1.conditions) -contains 'human-wait:pl-test') "both human-wait conditions must stand (got $(@($fdhw1.conditions) -join ','))"
  Assert-True (-not (@($fdhw1.conditions) -contains 'fleet-dead')) 'every stale static in human-wait must not raise fleet-dead'
  Assert-True ($fdhw1.waitingOnHuman -eq $true) 'a tick waiting on Cory must record waitingOnHuman:true on the shadow line'
  Assert-True ($fdhw1.idle -ne $true) 'a waiting tick is not idle'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD-HW2 (control): one stale static with no human-wait keeps fleet-dead.
  Set-AgentsRows "[$hwBlockedDisp,$plRow]"
  $fdhw2 = Run-Watchdog
  Assert-True (@($fdhw2.conditions) -contains 'human-wait:dispatcher') 'the dispatcher human-wait must still stand'
  Assert-True (@($fdhw2.conditions) -contains 'fleet-dead') 'a stale static outside human-wait must still raise fleet-dead'
  Assert-True ($fdhw2.waitingOnHuman -ne $true) 'a paging tick must not record waitingOnHuman'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Cases FD-HW3/4: principals and arbiters are wake-driven and count neither way (the real 2026-10-09 night:
  # idle pe-/ar- statics with no ask kept fleet-dead firing over three human-waits).
  $hwStaticRoster = Get-Content "$testRoot\roster.json" -Raw
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"},{"name":"pe-test","role":"principal","parent":"cory","tenant":"test"},{"name":"ar-test","role":"arbiter","parent":"cory","tenant":"test"}]}'
  Write-Utf8 "$testRoot\state\flags\principal-live" 'x'
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'

  # Case FD-HW3: dispatcher and pl-test in human-wait, idle stale pe/ar with no ask -> no fleet-dead.
  Set-AgentsRows "[$hwBlockedDisp,$hwBlockedPl]"
  $fdhw3 = Run-Watchdog
  Assert-True (@($fdhw3.staleStatics | Where-Object { $_.name -in @('pe-test', 'ar-test') }).Count -eq 2) "this case needs pe-test and ar-test stale (got $(@($fdhw3.staleStatics | ForEach-Object { $_.name }) -join ','))"
  Assert-True (-not (@($fdhw3.conditions) -contains 'fleet-dead')) 'stale principals and arbiters must not keep fleet-dead alive over human-waits'
  Assert-True ($fdhw3.waitingOnHuman -eq $true) 'a tick waiting on Cory with idle pe/ar must record waitingOnHuman:true'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD-HW4 (control): pe/ar stale, dispatcher in human-wait, pl-test working and stale -> fleet-dead.
  Set-AgentsRows "[$hwBlockedDisp,$plRow]"
  $fdhw4 = Run-Watchdog
  Assert-True (@($fdhw4.conditions) -contains 'fleet-dead') 'a stale lead outside human-wait must still raise fleet-dead beside pe/ar'
  Assert-True ($fdhw4.waitingOnHuman -ne $true) 'a paging tick must not record waitingOnHuman'
  Write-Utf8 "$testRoot\roster.json" $hwStaticRoster
  Remove-Item "$testRoot\state\flags\principal-live", "$testRoot\state\flags\arbiter-live" -ErrorAction SilentlyContinue
  Write-Utf8 $wakeFixture '[]'
  Set-AgentsRows $idleLeadRows
  Remove-Item "$testRoot\profile\.claude\jobs\job-d\state.json", "$testRoot\profile\.claude\jobs\job-p\state.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

  # ===== 2026-09-17 review (fleet #75-1): an unreadable tenant config, or zero =====
  # ===== readable tenants, counts as work waiting (fails CLOSED) =====
  $goodTenantJson = Get-Content "$testRoot\tenants\test.json" -Raw

  # Case FD7 (red-tell): the only tenant file is corrupt, with a real implementing
  # record in flight -> must fail toward paging, never read as idle.
  Write-Utf8 "$testRoot\tenants\test.json" '{oops'
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-804":{"tenant":"test","issue":804,"state":"implementing"}}}'
  $fd7 = Run-Watchdog
  Assert-True (@($fd7.conditions) -contains 'fleet-dead') 'an unreadable tenant config must fail toward paging'
  Assert-True ($fd7.idle -ne $true) 'an unreadable tenant config must not record idle'
  Write-Utf8 "$testRoot\tenants\test.json" $goodTenantJson
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD8 (red-tell): zero tenant files at all -> fails toward paging even with
  # nothing else to go on.
  Remove-Item "$testRoot\tenants\test.json"
  $fd8 = Run-Watchdog
  Assert-True (@($fd8.conditions) -contains 'fleet-dead') 'zero tenant files must fail toward paging'
  Write-Utf8 "$testRoot\tenants\test.json" $goodTenantJson
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # ===== 2026-09-17 review (fleet #75-3): a record's state that work-state.js does =====
  # ===== not recognize at all counts as waiting; the ruled six stay the waiting =====
  # ===== set among KNOWN states. Walks the real STATES enum so a new state turns =====
  # ===== this suite red until someone decides it. =====
  $statesRaw = & node -e "process.stdout.write(JSON.stringify(require(process.argv[1]).STATES))" "$testRoot\bin\work-state.js" | Out-String
  $allKnownStates = @(($statesRaw.Trim() | ConvertFrom-Json) | ForEach-Object { "$_" })
  Assert-True ($allKnownStates.Count -gt 0) 'the real work-state.js STATES enum must be readable for this test to mean anything'
  $ruledWaitingStates = @('assigned', 'implementing', 'pr-open', 'ci-wait', 'review', 'revision')
  foreach ($state in $allKnownStates) {
    Write-Utf8 "$testRoot\state\work\active.json" ('{"schemaVersion":1,"records":{"test-900":{"tenant":"test","issue":900,"state":"' + $state + '"}}}')
    $rState = Run-Watchdog
    $expectWaiting = $ruledWaitingStates -contains $state
    $isDead = (@($rState.conditions) -contains 'fleet-dead')
    Assert-True ($isDead -eq $expectWaiting) "state '$state' must classify as $(if ($expectWaiting) { 'waiting' } else { 'not waiting' }) (got fleet-dead=$isDead)"
    Remove-Item "$testRoot\state\work\active.json"
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  }
  # Case FD9 (red-tell): a state work-state.js has never heard of must fail toward
  # paging, not read as no work (QA used "quarantined").
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-901":{"tenant":"test","issue":901,"state":"quarantined"}}}'
  $fd9 = Run-Watchdog
  Assert-True (@($fd9.conditions) -contains 'fleet-dead') 'an unrecognized state must fail toward paging'
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # ===== 2026-09-17 review (fleet #75-4): the assignment.js frontier call is bounded =====
  # ===== and made at most once per tenant per tick =====
  # A "node" that logs every invocation and then blocks for ~20s before answering -
  # the shape of QA's repro (a 20s-blocking node shim making a 61s tick).
  # state/flags/triage-wake-off is set here so the Principal's SEPARATE, unbounded
  # triage.js call (a different script, a different ticket) does not also hit this
  # same shim and confound the "at most once" count this case exists to prove.
  Write-Utf8 "$testRoot\state\flags\triage-wake-off" 'x'
  # ticket 386: the dormancy snapshot is one more node call per tick; this shim must count the planner call alone.
  Write-Utf8 "$testRoot\state\flags\dormancy-off" 'x'
  Write-Utf8 "$testRoot\mock-bin\slow-node.cmd" ('@echo off' + "`r`n" + 'echo called >> "%~dp0slow-node-calls.log"' + "`r`n" + 'ping -n 21 127.0.0.1 >nul' + "`r`n" + 'echo {}' + "`r`n")
  Remove-Item "$testRoot\mock-bin\slow-node-calls.log" -ErrorAction SilentlyContinue
  $oldNodePath = $env:FLEET_NODE_PATH
  $env:FLEET_NODE_PATH = "$testRoot\mock-bin\slow-node.cmd"
  try {
    $fd10Start = Get-Date
    $fd10 = Run-Watchdog
    $fd10Elapsed = ((Get-Date) - $fd10Start).TotalSeconds
    Assert-True ($fd10Elapsed -lt 20) "a wedged planner call must not wedge the tick (took $([int]$fd10Elapsed)s)"
    Assert-True (@($fd10.conditions) -contains 'fleet-dead') 'a timed-out planner call is a planner failure and must fail toward paging'
    $slowNodeCalls = @(Get-Content "$testRoot\mock-bin\slow-node-calls.log" -ErrorAction SilentlyContinue | Where-Object { $_ })
    Assert-True ($slowNodeCalls.Count -eq 1) "at most one planner invocation per tenant per tick (got $($slowNodeCalls.Count))"
  } finally {
    if ($oldNodePath) { $env:FLEET_NODE_PATH = $oldNodePath } else { Remove-Item Env:FLEET_NODE_PATH -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

  # Case FD11 (fleet #101 red-tell): every child the tick starts is bounded and
  # named on timeout. A known, non-waiting record makes Test-WorkWaiting ask
  # work-state.js for its STATES; against a 60s-blocking node that read was
  # unbounded and held the tick for the full minute, recorded nowhere.
  Write-Utf8 "$testRoot\mock-bin\slower-node.cmd" ('@echo off' + "`r`n" + 'ping -n 61 127.0.0.1 >nul' + "`r`n" + 'echo []' + "`r`n")
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-905":{"tenant":"test","issue":905,"state":"merged"}}}'
  $env:FLEET_NODE_PATH = "$testRoot\mock-bin\slower-node.cmd"
  try {
    $fd11Start = Get-Date
    $fd11 = Run-Watchdog
    $fd11Elapsed = ((Get-Date) - $fd11Start).TotalSeconds
    Assert-True ($fd11Elapsed -lt 45) "a wedged work-state.js read must not hold the tick (took $([int]$fd11Elapsed)s)"
    Assert-True (@($fd11.timeouts | Where-Object { "$($_.call)" -match 'work-state\.js' }).Count -eq 1) "the shadow line must name the call that timed out (timeouts: $($fd11.timeouts | ConvertTo-Json -Compress))"
    Assert-True (@($fd11.conditions) -contains 'fleet-dead') 'an unverifiable state still fails toward paging'
  } finally {
    if ($oldNodePath) { $env:FLEET_NODE_PATH = $oldNodePath } else { Remove-Item Env:FLEET_NODE_PATH -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\state\work\active.json"
  Remove-Item "$testRoot\state\flags\triage-wake-off"
  Remove-Item "$testRoot\state\flags\dormancy-off"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

  # ===== Ticket 453: a planner that cannot answer pages its tenant, a triage frontier that cannot be read pages its =====
  # ===== tenant, and a Principal or an Arbiter on a permission prompt pages as a lead or an IC does =====
  # Pages are read back from state/pages/pages.jsonl (each audit line carries detail.key): an unconfigured page of a standing
  # condition is not listed in newlyPaged, so the audit line is the record that the Page went out.
  function Get-KeyPageLines453 { param([string]$Key) @(Get-Content "$testRoot\state\pages\pages.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.detail.key -eq $Key }) }
  # Case W9 (453): on a shim that fails every node call, the wake block's planner call fails for tenant test (the wake reason
  # names the error). The paged state seeds planner-failed:test first seen 25 minutes ago and undelivered, so this tick is its
  # 20-minute Page. The Principal's and Arbiter's triage frontiers for tenant other are first seen on this tick: each shows its
  # condition and no Page. A corrupt planner-failed.json is moved aside on the same tick.
  Write-Utf8 "$testRoot\mock-bin\broken-node.cmd" ('@echo off' + "`r`n" + 'echo boom-planner' + "`r`n" + 'echo gh-denied 1>&2' + "`r`n" + 'exit /b 1' + "`r`n")
  Write-Utf8 "$testRoot\tenants\other.json" '{"name":"other","github":"owner/other","readyLabel":"ready-for-agent","maxIcs":2,"ownerLogin":"cory-owner"}'
  Write-Utf8 "$testRoot\state\flags\dormancy-off" 'x'
  Write-Utf8 "$testRoot\state\flags\principal-live" 'x'
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\watchdog\planner-failed.json" '{oops'
  $aged453 = (Get-Date).ToUniversalTime().AddMinutes(-25).ToString('o')
  Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"planner-failed:test":{"firstSeen":"' + $aged453 + '","lastSeen":"' + $aged453 + '","detail":"seeded","attempts":0}}')
  $plPagesBefore453 = @(Get-KeyPageLines453 'planner-failed:test').Count
  $trPagesBefore453 = @(Get-KeyPageLines453 'triage-frontier-unreadable:principal:other').Count + @(Get-KeyPageLines453 'triage-frontier-unreadable:arbiter:other').Count
  Set-AgentsRows $idleLeadRows
  foreach ($n in 'dispatcher','pl-test') { Set-Heartbeat $n 5 }
  $env:FLEET_NODE_PATH = "$testRoot\mock-bin\broken-node.cmd"
  $w9 = Run-Watchdog
  Remove-Item Env:FLEET_NODE_PATH
  $w9Wake = @($w9.frontierWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ("$($w9Wake.reason)" -match 'planner failed: .*boom-planner.*gh-denied') "a planner failure must be the wake reason, not nothing to wake for (got: $($w9Wake.reason))"
  Assert-True (@($w9.conditions) -contains 'planner-failed:test') 'a planner failure must raise the tenant planner-failed condition'
  $plPages453 = @(Get-KeyPageLines453 'planner-failed:test')
  Assert-True ($plPages453.Count -eq $plPagesBefore453 + 1 -and $plPages453[-1].priority -eq 'normal') 'a planner failure still standing 20 minutes on must page once at normal priority'
  $w9Principal = @($w9.triageWakes | Where-Object { $_.tenant -eq 'other' })[0]
  Assert-True ($w9Principal.reason -match 'frontier unreadable' -and "$($w9Principal.frontierError)" -match 'boom-planner') "an unreadable Principal frontier must fail closed and say why (got: $($w9Principal.reason); error=$($w9Principal.frontierError))"
  $w9Arbiter = @($w9.arbiterWakes | Where-Object { $_.tenant -eq 'other' })[0]
  Assert-True ($w9Arbiter.reason -match 'frontier unreadable') "an unreadable Arbiter frontier must fail closed (got: $($w9Arbiter.reason))"
  Assert-True (@($w9.conditions) -contains 'triage-frontier-unreadable:principal:other' -and @($w9.conditions) -contains 'triage-frontier-unreadable:arbiter:other') 'an unreadable triage frontier must raise its tenant condition, per role'
  $trPagesNow453 = @(Get-KeyPageLines453 'triage-frontier-unreadable:principal:other').Count + @(Get-KeyPageLines453 'triage-frontier-unreadable:arbiter:other').Count
  Assert-True ($trPagesNow453 -eq $trPagesBefore453 -and @($w9.newlyPaged | Where-Object { "$($_.key)" -like 'triage-frontier-unreadable:*' }).Count -eq 0) 'an unreadable triage frontier on its first tick shows its condition and no Page (20-minute grace)'
  Assert-True (@(Get-ChildItem "$testRoot\state\watchdog" -Filter 'planner-failed.json.corrupt-*').Count -eq 1) 'a corrupt planner-failed.json must be moved aside, not kept'
  $w9Banner = Get-Content "$testRoot\state\watchdog\banner.txt" -Raw
  Assert-True ($w9Banner -match 'triage-frontier-unreadable:principal:other: .*other.*boom-planner') 'the unreadable-frontier condition must name its tenant and carry the error'
  Assert-True ($w9Banner -match 'planner-failed:test: .*gh-denied') 'the planner-failed condition must carry the error text'

  # Case W10 (453): a planner answer clears the tenant's planner-failed condition, and triage frontiers that read again clear
  # theirs (the empty triage fixture leaves nothing to wake for). A Principal and an Arbiter stuck on a permission prompt page at high.
  # ticket 453 review, same tick: a planner-failed entry whose Tenant file is gone (ghost) or that is dormant in this tick's
  # snapshot (dorm) is dropped from the file, and a launch refusal count that this tick did not refuse (pl-test) is dropped,
  # while a failed respawn count (dispatcher) stays.
  $empty453 = "$testRoot\issues-453-empty.json"
  Write-Utf8 $empty453 '[]'
  $env:FLEET_GITHUB_ISSUES_FIXTURE = $empty453
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = $empty453
  $promptAt453 = (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o')
  $peRow453 = '{"id":"job-pe453","name":"pe-test","state":"working","status":"idle","pid":21,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-2)) + '}'
  $arRow453 = '{"id":"job-ar453","name":"ar-test","state":"working","status":"idle","pid":22,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-2)) + '}'
  foreach ($jobId453 in 'job-pe453', 'job-ar453') {
    [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\$jobId453") | Out-Null
    Write-Utf8 "$testRoot\profile\.claude\jobs\$jobId453\state.json" ('{"needs":"approve Read: a file","updatedAt":"' + $promptAt453 + '"}')
  }
  Set-AgentsRows ($idleLeadRows.TrimEnd(']') + ',' + $peRow453 + ',' + $arRow453 + ']')
  foreach ($n in 'pe-test','ar-test') { Set-Heartbeat $n 5 }
  # The dormancy snapshot runs for real this tick: W9 set dormancy-off, and a mock dormancy.js writes one dormant verdict (dorm).
  Remove-Item "$testRoot\state\flags\dormancy-off" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\tenants\dorm.json" '{"name":"dorm","github":"owner/dorm","readyLabel":"ready-for-agent","maxIcs":2,"ownerLogin":"cory-owner"}'
  Write-Utf8 "$testRoot\bin\dormancy.js" ('const fs = require("fs"); const path = require("path");' + "`r`n" + 'const root = process.argv[process.argv.indexOf("--root") + 1];' + "`r`n" + 'fs.mkdirSync(path.join(root, "state", "watchdog"), { recursive: true });' + "`r`n" + 'fs.writeFileSync(path.join(root, "state", "watchdog", "dormancy.json"), JSON.stringify({ tenants: { dorm: { dormant: true } } }));' + "`r`n")
  Write-Utf8 "$testRoot\state\watchdog\planner-failed.json" ('{"test":{"since":"' + $aged453 + '","error":"seed"},"ghost":{"since":"' + $aged453 + '","error":"seed"},"dorm":{"since":"' + $aged453 + '","error":"seed"}}')
  Write-Utf8 "$testRoot\state\watchdog\respawn-failed.json" ('{"pl-test":{"attempts":["' + $aged453 + '"],"lastReason":"refused","launch":true},"dispatcher":{"attempts":["' + $aged453 + '"],"lastReason":"no-op","launch":false}}')
  $w10 = Run-Watchdog
  Remove-Item Env:FLEET_GITHUB_ISSUES_FIXTURE
  Remove-Item Env:FLEET_TRIAGE_ISSUES_FIXTURE
  Assert-True (-not (@($w10.conditions) -contains 'planner-failed:test')) 'a planner answer must clear the planner-failed condition'
  $pfAfter453 = (Get-Content "$testRoot\state\watchdog\planner-failed.json" -Raw) | ConvertFrom-Json
  Assert-True (-not ($pfAfter453.PSObject.Properties.Name -contains 'test')) 'a planner answer must drop the tenant from planner-failed.json'
  Assert-True (-not ($pfAfter453.PSObject.Properties.Name -contains 'ghost') -and -not ($pfAfter453.PSObject.Properties.Name -contains 'dorm')) 'a Tenant whose file is gone, or that is dormant, must drop its planner-failed entry'
  $rfAfter453 = (Get-Content "$testRoot\state\watchdog\respawn-failed.json" -Raw) | ConvertFrom-Json
  Assert-True ($null -eq $rfAfter453.PSObject.Properties['pl-test'] -and $null -ne $rfAfter453.PSObject.Properties['dispatcher']) 'a tick that did not refuse a name drops its launch refusal count, and keeps a failed respawn count'
  Assert-True (@($w10.conditions | Where-Object { "$_" -like 'triage-frontier-unreadable:*' }).Count -eq 0) 'a triage frontier that reads again must clear its conditions'
  Assert-True (@($w10.conditions) -contains 'permission-wait:pe-test:job-pe453') 'a Principal stuck on a permission prompt must raise permission-wait'
  Assert-True (@($w10.conditions) -contains 'permission-wait:ar-test:job-ar453') 'an Arbiter stuck on a permission prompt must raise permission-wait'
  $pe10Entry = @($w10.newlyPaged | Where-Object { $_.key -eq 'permission-wait:pe-test:job-pe453' })[0]
  Assert-True ($null -ne $pe10Entry -and $pe10Entry.priority -eq 'high') 'a Principal permission-wait pages at high, as an IC does'
  Assert-True (@(@($w10.launches) + @($w10.healed) | Where-Object { "$($_.name)" -match '^(pe|ar)-' }).Count -eq 0) 'a Principal or Arbiter on a prompt is never launched, respawned or healed'
  Remove-Item $empty453, "$testRoot\mock-bin\broken-node.cmd", "$testRoot\tenants\other.json", "$testRoot\tenants\dorm.json", "$testRoot\bin\dormancy.js", "$testRoot\state\watchdog\dormancy.json", "$testRoot\state\watchdog\respawn-failed.json", "$testRoot\state\watchdog\planner-failed.json", "$testRoot\state\flags\dormancy-off", "$testRoot\state\flags\principal-live", "$testRoot\state\flags\arbiter-live" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\profile\.claude\jobs\job-pe453", "$testRoot\profile\.claude\jobs\job-ar453" -Recurse -Force -ErrorAction SilentlyContinue
  Set-AgentsRows $idleLeadRows
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  foreach ($n in 'dispatcher','pl-test') { Set-Heartbeat $n 5 }

  # ===== Ticket 84: heal a blocked, stale session when work is waiting =====
  # Reuses the fixtures wired above: assignment.js runs for real against
  # $wakeFixture, rotate.ps1 is the same recording mock, tenant "test" already
  # carries readyLabel/maxIcs/ownerLogin, and live supervision (sentinel-off) still
  # stands.
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-p") | Out-Null
  $jobPStatePath = "$testRoot\profile\.claude\jobs\job-p\state.json"
  $blockedPlRow = $plRow.Replace('"state":"working"', '"state":"blocked"')
  $env:FLEET_GITHUB_ISSUES_FIXTURE = $wakeFixture
  Write-Utf8 $wakeFixture '[{"number":901,"title":"Ready","url":"https://github.com/owner/repo/issues/901","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow,$blockedPlRow]"

  # Case H1 (red-tell): pl-endzone-equivalent (pl-test) blocked, needs empty,
  # heartbeat 61 min, one frontier issue. Today: one blocked escalation, no action.
  # After: one rotate.ps1 -Name pl-test -Wake call on the mock.
  Write-Utf8 $jobPStatePath '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
  Set-Heartbeat 'pl-test' 61
  $h1 = Run-Watchdog
  Assert-True (@($h1.waiting | Where-Object { $_.name -eq 'pl-test' -and $_.kind -eq 'blocked' }).Count -eq 1) 'blocked must still be recorded under waiting'
  Assert-True (@($h1.conditions).Count -eq 0) 'a heal action must still never page'
  Assert-True (@(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count -eq 1) 'a healed control-plane session must go through rotate.ps1 -Wake'
  $h1Heal = @($h1.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h1Heal.Count -eq 1 -and $h1Heal[0].action -eq 'rotate' -and $h1Heal[0].ok -eq $true) 'the shadow line must record a successful rotate heal'
  $healState1 = (Get-Content "$testRoot\state\watchdog\heal.json" -Raw) | ConvertFrom-Json
  Assert-True (@($healState1.'pl-test'.attempts).Count -eq 1) 'the heal attempt must be counted for the session'

  # Case H2 (control): needs "approve Bash: ..." (a real permission prompt, in the CLI's
  # own "approve <Tool>: <input>" form) must never heal.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Write-Utf8 $jobPStatePath '{"needs":"approve Bash: npm test","updatedAt":"2026-01-01T00:00:00Z"}'
  $rotateCountBeforeH2 = @(Get-RotateCalls).Count
  $h2 = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH2) 'a permission prompt must never be healed'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\heal.json")) 'a permission prompt must not even count as a heal attempt'
  # 2026-09-17 QA (fleet #84 review #5): a non-empty `needs` is recorded on the
  # shadow line WHY it was not healed (ok:false, action:none), not silently
  # dropped.
  $h2Entry = @($h2.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h2Entry.Count -eq 1 -and $h2Entry[0].ok -eq $false -and $h2Entry[0].action -eq 'none' -and "$($h2Entry[0].reason)" -match 'needs is not empty') 'a permission prompt must be recorded as not healed, with the reason, never actually healed'
  # Case H2b (control, Cory's ruling 2026-09-18, fleet #84): `^approve ` still
  # only raises permission-wait (unchanged, tested in the paging section below)
  # and must never also raise human-wait - a permission prompt is never doubled.
  Assert-True (-not (@($h2.conditions) -contains 'human-wait:pl-test')) 'a permission prompt must never raise human-wait'
  # Case H2c (2026-09-28): a session's own ask that merely starts with "approve"/"Approve"
  # (pe-nidus: "approve decisions on #4, ...") is a human-wait, never a permission-wait.
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Write-Utf8 $jobPStatePath '{"needs":"Approve PR #26 amendment and ticket #4 proposal","updatedAt":"2026-01-01T00:00:00Z"}'
  $h2c = Run-Watchdog
  Assert-True (@($h2c.conditions) -contains 'human-wait:pl-test') "a written ask starting with Approve must raise human-wait (conditions: $(@($h2c.conditions) -join ', '))"
  Assert-True (@(@($h2c.conditions) | Where-Object { "$_" -like 'permission-wait:pl-test*' }).Count -eq 0) 'a written ask starting with Approve must never raise permission-wait'
  Write-Utf8 $jobPStatePath '{"needs":"approve Bash: npm test","updatedAt":"2026-01-01T00:00:00Z"}'

  # Case H3 (control): heartbeat 59 min (under the 60-min threshold) must not heal.
  Write-Utf8 $jobPStatePath '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
  Set-Heartbeat 'pl-test' 59
  $rotateCountBeforeH3 = @(Get-RotateCalls).Count
  $h3 = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH3) 'a heartbeat under the threshold must not heal'
  Assert-True (@($h3.healed).Count -eq 0) 'an unstale heartbeat must not appear as healed'

  # Case H4 (control): empty frontier and no active records -> nothing waiting -> must not heal.
  Set-Heartbeat 'pl-test' 61
  Write-Utf8 $wakeFixture '[]'
  $rotateCountBeforeH4 = @(Get-RotateCalls).Count
  $h4 = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH4) 'nothing waiting must not heal'
  Assert-True (@($h4.healed).Count -eq 0) 'nothing waiting must not appear as healed'
  Write-Utf8 $wakeFixture '[{"number":901,"title":"Ready","url":"https://github.com/owner/repo/issues/901","body":"Change `src/fixture.js`.","createdAt":"2026-09-01T00:00:00.000Z","state":"OPEN","labels":["ready-for-agent"],"assignees":[]}]'

  # Case H5 (control): a third attempt within 24h must not heal past the cap (2).
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  $healNowIso = (Get-Date).ToUniversalTime().ToString('o')
  Write-Utf8 "$testRoot\state\watchdog\heal.json" ('{"pl-test":{"attempts":["' + $healNowIso + '","' + $healNowIso + '"]}}')
  $rotateCountBeforeH5 = @(Get-RotateCalls).Count
  $h5 = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH5) 'a third attempt within 24h must not heal past the cap'
  Assert-True (@($h5.healed).Count -eq 0) 'a capped session must not appear as healed'
  Assert-True (@($h5.waiting | Where-Object { $_.name -eq 'pl-test' -and $_.kind -eq 'blocked' }).Count -eq 1) 'a capped session must still be recorded as blocked'

  # Case H6: an IC's heal goes through the ticket 85 Do-Respawn path, not rotate.ps1.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-950","role":"ic","tenant":"test","parent":"pl-test","issue":950,"status":"active"}]}'
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-ic950") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-ic950\state.json" '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
  $icRow = '{"id":"job-ic950","name":"ic-950","state":"blocked","status":"idle","pid":950,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-3)) + '}'
  Set-AgentsRows "[$dispRow,$plRow,$icRow]"
  Set-Heartbeat 'ic-950' 61
  $rotateCountBeforeH6 = @(Get-RotateCalls).Count
  $h6 = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH6) 'an IC heal must never go through rotate.ps1'
  $h6Heal = @($h6.healed | Where-Object { $_.name -eq 'ic-950' })
  # 2026-09-17 QA (fleet #85 review #6): the mock respawn always succeeding is
  # not enough proof by itself (QA broke it and the suite stayed green because
  # nothing asserted `ok`) - also read last-heal-respawn.json (the -HealRespawn
  # call's own report) to prove the mock was actually invoked, and with ic-950's
  # name specifically.
  Assert-True ($h6Heal.Count -eq 1 -and $h6Heal[0].action -eq 'respawn' -and $h6Heal[0].ok -eq $true) 'an IC heal must be reported as a successful respawn action'
  $h6RespawnReport = Get-Content "$testRoot\state\watchdog\last-heal-respawn.json" -Raw | ConvertFrom-Json
  Assert-True (@($h6RespawnReport.respawned | Where-Object { $_.name -eq 'ic-950' }).Count -eq 1) 'the heal-respawn call must have actually respawned ic-950'

  # Case H6b (2026-09-18 QA, review 2, MINOR, red-tell): the report path was not
  # cleared before the call, so a child that dies before writing anything left
  # LAST TICK's report (a stale success, from H6 just above) to be read as this
  # tick's result. Replace sentinel-check.ps1 with a wrapper whose -HealRespawn
  # branch writes nothing at all and exits non-zero (the regular check still
  # delegates to the real script); the stale success from H6 must not survive.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow,$plRow,$icRow]"
  Set-Heartbeat 'ic-950' 61
  $sentinelCheckReal = Get-Content "$testRoot\bin\sentinel-check.ps1" -Raw
  Write-Utf8 "$testRoot\bin\sentinel-check.real.ps1" $sentinelCheckReal
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" ('param([switch]$Apply,[string]$ReportPath="",[string]$Actor="sentinel",[string]$HealRespawn="")' + "`r`n" + 'if ($HealRespawn) { exit 1 }' + "`r`n" + '& "$PSScriptRoot\sentinel-check.real.ps1" @PSBoundParameters')
  $h6b = Run-Watchdog
  Write-Utf8 "$testRoot\bin\sentinel-check.ps1" $sentinelCheckReal
  Remove-Item "$testRoot\bin\sentinel-check.real.ps1" -ErrorAction SilentlyContinue
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\last-heal-respawn.json")) 'the stale report must be removed before the call, and never rewritten by a child that writes nothing'
  $h6bHeal = @($h6b.healed | Where-Object { $_.name -eq 'ic-950' })
  Assert-True ($h6bHeal.Count -eq 1 -and $h6bHeal[0].ok -eq $false) 'a heal-respawn child that writes nothing must be read as failed, never a stale success'

  # Case H6c (fleet #257 Gap B QA): a heal-respawn the respawn-loop bound HOLDS ran nothing, so it must not consume the
  # 24 h heal budget (heal.json) - the same rule as a refused rotate. Seed three recent attempts on ic-950's job and keep them.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow,$plRow,$icRow]"
  Set-Heartbeat 'ic-950' 61
  $h6cSeed = @(3, 2, 1 | ForEach-Object { (Get-Date).ToUniversalTime().AddMinutes(-$_).ToString('o') })
  Write-Utf8 "$testRoot\state\sentinel\respawn-streak.json" (([ordered]@{ 'ic-950' = [ordered]@{ jobId = 'job-ic950'; attempts = @($h6cSeed); lastReason = 'seeded' } }) | ConvertTo-Json -Depth 6)
  $script:KeepRespawnStreak = $true
  try { $h6c = Run-Watchdog } finally { $script:KeepRespawnStreak = $false }
  $h6cHeal = @($h6c.healed | Where-Object { $_.name -eq 'ic-950' })
  Assert-True ($h6cHeal.Count -eq 1 -and $h6cHeal[0].action -eq 'respawn' -and $h6cHeal[0].ok -eq $false -and $h6cHeal[0].refused -eq $true) "a held heal-respawn is recorded as refused (got $($h6cHeal | ConvertTo-Json -Compress -Depth 3))"
  $h6cReport = Get-Content "$testRoot\state\watchdog\last-heal-respawn.json" -Raw | ConvertFrom-Json
  Assert-True (@($h6cReport.respawnHeld | Where-Object { $_.name -eq 'ic-950' }).Count -eq 1 -and @($h6cReport.respawned).Count -eq 0) 'the heal-respawn child held ic-950 and respawned nothing'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\heal.json") -or $null -eq ((Get-Content "$testRoot\state\watchdog\heal.json" -Raw | ConvertFrom-Json).PSObject.Properties['ic-950'])) 'a held heal-respawn must not count against the heal budget'

  # Case H6d: held heal-respawns must not use up the per-tick heal-respawn cap (2) either: with ic-950 and ic-951 held, ic-952
  # (listed after them) is still healed this tick instead of deferred.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-950","role":"ic","tenant":"test","parent":"pl-test","issue":950,"status":"active"},{"name":"ic-951","role":"ic","tenant":"test","parent":"pl-test","issue":951,"status":"active"},{"name":"ic-952","role":"ic","tenant":"test","parent":"pl-test","issue":952,"status":"active"}]}'
  $h6dRows = @($icRow)
  foreach ($n6d in 951, 952) {
    [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-ic$n6d") | Out-Null
    Write-Utf8 "$testRoot\profile\.claude\jobs\job-ic$n6d\state.json" '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
    $h6dRows += ('{"id":"job-ic' + $n6d + '","name":"ic-' + $n6d + '","state":"blocked","status":"idle","pid":' + $n6d + ',"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-3)) + '}')
  }
  Set-AgentsRows ("[$dispRow,$plRow," + ($h6dRows -join ',') + "]")
  foreach ($n6d in 950, 951, 952) { Set-Heartbeat "ic-$n6d" 61 }
  $h6dSeed = @(3, 2, 1 | ForEach-Object { (Get-Date).ToUniversalTime().AddMinutes(-$_).ToString('o') })
  Write-Utf8 "$testRoot\state\sentinel\respawn-streak.json" (([ordered]@{
    'ic-950' = [ordered]@{ jobId = 'job-ic950'; attempts = @($h6dSeed); lastReason = 'seeded' }
    'ic-951' = [ordered]@{ jobId = 'job-ic951'; attempts = @($h6dSeed); lastReason = 'seeded' }
  }) | ConvertTo-Json -Depth 6)
  # Three active ICs fill the fixture tenant's maxIcs (2), so the frontier reports no slot; an in-flight Work record is the other
  # kind of "work waiting" evidence and does not depend on a free slot.
  Write-Utf8 "$testRoot\state\work\active.json" '{"records":{"test:issue-999":{"id":"test:issue-999","tenant":"test","issue":999,"state":"implementing"}}}'
  $script:KeepRespawnStreak = $true
  try { $h6d = Run-Watchdog } finally { $script:KeepRespawnStreak = $false; Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue }
  $h6dHeal = @($h6d.healed)
  Assert-True (@($h6dHeal | Where-Object { $_.name -in @('ic-950', 'ic-951') -and $_.refused -eq $true }).Count -eq 2) "the two held heal-respawns are recorded as refused (got $($h6dHeal | ConvertTo-Json -Compress -Depth 3))"
  Assert-True (@($h6dHeal | Where-Object { $_.name -eq 'ic-952' -and $_.action -eq 'respawn' -and $_.ok -eq $true -and -not $_.deferred }).Count -eq 1) "held heal-respawns must not starve ic-952 of its heal (got $($h6dHeal | ConvertTo-Json -Compress -Depth 3))"
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'

  # ===== Cory's ruling 2026-09-18 (fleet #84): the daemon DELETES `needs` =====
  # ===== rather than ever writing an empty string, so "present, empty" (the =====
  # ===== old rule) never actually fired. Heal when the job state read cleanly =====
  # ===== AND `needs` is absent or whitespace-only; any other non-empty needs =====
  # ===== is a session asking a human and pages human-wait instead of healing. =====
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  $blockedPlRowH7 = $plRow.Replace('"state":"working"', '"state":"blocked"')
  Set-AgentsRows "[$dispRow,$blockedPlRowH7]"
  Set-Heartbeat 'pl-test' 61

  # Case H7a (red-tell, ruling 2): a MISSING needs key - the real shape of 51 of
  # 52 job states on disk, including a working dispatcher - must now heal.
  Write-Utf8 $jobPStatePath '{"updatedAt":"2026-01-01T00:00:00Z"}'
  $rotateHealCountBeforeH7a = @(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count
  $h7a = Run-Watchdog
  Assert-True (@(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count -eq $rotateHealCountBeforeH7a + 1) 'a missing needs key must now be healed'
  $h7aEntry = @($h7a.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h7aEntry.Count -eq 1 -and $h7aEntry[0].ok -eq $true) 'a missing needs key must be recorded as a successful heal'

  # Case H7b (red-tell, ruling 2): whitespace-only needs must heal too.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow,$blockedPlRowH7]"
  Set-Heartbeat 'pl-test' 61
  Write-Utf8 $jobPStatePath '{"needs":"   ","updatedAt":"2026-01-01T00:00:00Z"}'
  $rotateHealCountBeforeH7b = @(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count
  $h7b = Run-Watchdog
  Assert-True (@(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count -eq $rotateHealCountBeforeH7b + 1) 'whitespace-only needs must be healed'
  $h7bEntry = @($h7b.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h7bEntry.Count -eq 1 -and $h7bEntry[0].ok -eq $true) 'whitespace-only needs must be recorded as a successful heal'

  # Case H7c (red-tell, ruling 2): a plain ask to a human ("reply go to merge
  # PR #41" - the one real blocked row on disk) must NOT heal, and must page a
  # new human-wait:<name> condition once, at normal priority, carrying the
  # needs text as its detail; a standing human-wait must not page again.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow,$blockedPlRowH7]"
  Set-Heartbeat 'pl-test' 61
  Write-Utf8 $jobPStatePath '{"needs":"reply go to merge PR #41","updatedAt":"2026-01-01T00:00:00Z"}'
  $rotateCountBeforeH7c = @(Get-RotateCalls).Count
  $h7c = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH7c) 'a plain human ask must not be healed'
  $h7cEntry = @($h7c.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h7cEntry.Count -eq 1 -and $h7cEntry[0].ok -eq $false -and "$($h7cEntry[0].reason)" -match 'needs is not empty') 'the reason must name the non-empty needs'
  Assert-True (@($h7c.conditions) -contains 'human-wait:pl-test') 'a plain human ask must raise human-wait'
  $h7cPaged = @($h7c.newlyPaged | Where-Object { $_.key -eq 'human-wait:pl-test' })
  Assert-True ($h7cPaged.Count -eq 1 -and $h7cPaged[0].priority -eq 'normal') 'human-wait must page once, at normal priority'
  Assert-True ("$($h7cPaged[0].page.body)" -eq 'reply go to merge PR #41') 'the page body must carry the needs text through Get-OneLine'
  $h7c2 = Run-Watchdog
  Assert-True (@($h7c2.newlyPaged | Where-Object { $_.key -eq 'human-wait:pl-test' }).Count -eq 0) 'a standing human-wait must not page again next tick'
  Assert-True (@($h7c2.conditions) -contains 'human-wait:pl-test') 'the standing human-wait condition itself must still be recorded'

  # Case H7d (red-tell, ruling 2): an unreadable job state must not heal and
  # must page nothing - there is no needs text to relay.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Set-AgentsRows "[$dispRow,$blockedPlRowH7]"
  Set-Heartbeat 'pl-test' 61
  Write-Utf8 $jobPStatePath '{oops'
  $rotateCountBeforeH7d = @(Get-RotateCalls).Count
  $h7d = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH7d) 'an unreadable job state must not be healed'
  $h7dEntry = @($h7d.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h7dEntry.Count -eq 1 -and $h7dEntry[0].ok -eq $false -and "$($h7dEntry[0].reason)" -match 'unreadable') 'the reason must name the unreadable job state'
  Assert-True (@($h7d.conditions).Count -eq 0) 'an unreadable job state must page nothing'

  # Case H8 (fleet #84 review #7): a session with NO heartbeat file at all reads
  # as stale for healing too (matching fleet-dead's own treatment of "never
  # seen"), not skipped.
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Write-Utf8 $jobPStatePath '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
  Remove-Item "$testRoot\state\heartbeats\pl-test.json" -ErrorAction SilentlyContinue
  $rotateHealCountBeforeH8 = @(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count
  $h8 = Run-Watchdog
  Assert-True (@(Get-RotateCalls | Where-Object { $_ -like 'pl-test|heal:*' }).Count -eq $rotateHealCountBeforeH8 + 1) 'a missing heartbeat must be healed as stale'
  Set-Heartbeat 'pl-test' 61

  # Case H9 (fleet #84 review #8): a corrupt heal.json must fail toward NOT
  # healing (never a silently reset cap) and be recorded on the shadow line.
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\watchdog\heal.json" '{oops'
  $rotateCountBeforeH9 = @(Get-RotateCalls).Count
  $h9 = Run-Watchdog
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH9) 'a corrupt heal.json must heal nothing this tick'
  Assert-True ($h9.healStateUnreadable -eq $true) 'a corrupt heal.json must be recorded as unreadable on the shadow line'
  Assert-True ((Get-Content "$testRoot\state\watchdog\heal.json" -Raw) -eq '{oops') 'a corrupt heal.json must not be silently reset or overwritten'
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue

  # Case H10 (fleet #84 review #4): rotate.ps1 refusing (PAUSE, rotation-off, or
  # a deferred safe boundary - MOCK_ROTATE_DEFER stands in for all three) must
  # not count as an attempt; it is recorded, with its reason, and never counted.
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  $env:MOCK_ROTATE_DEFER = '1'
  $h10 = Run-Watchdog
  Remove-Item Env:MOCK_ROTATE_DEFER
  $h10Entry = @($h10.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h10Entry.Count -eq 1 -and $h10Entry[0].refused -eq $true) 'a deferred rotate must be recorded as refused'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\heal.json")) 'a refused rotate must not count as an attempt'

  # Case H11 (fleet #84 review #3): a heal that succeeds THIS tick must not also
  # raise fleet-dead in the same tick - counts as fresh. Pre-seeded with one
  # prior attempt each (healCap is 2) so this tick is their LAST allowed heal;
  # the next tick is capped and the same staleness pages fleet-dead normally.
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-d") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-d\state.json" '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
  Write-Utf8 $jobPStatePath '{"needs":"","updatedAt":"2026-01-01T00:00:00Z"}'
  $blockedDispH11 = $dispRow.Replace('"state":"working"', '"state":"blocked"')
  $blockedPlH11 = $plRow.Replace('"state":"working"', '"state":"blocked"')
  Set-AgentsRows "[$blockedDispH11,$blockedPlH11]"
  foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 61 }
  $healSeedAt = (Get-Date).ToUniversalTime().AddMinutes(-30).ToString('o')
  Write-Utf8 "$testRoot\state\watchdog\heal.json" ('{"dispatcher":{"attempts":["' + $healSeedAt + '"],"lastAction":"rotate","lastOk":true,"lastAt":"' + $healSeedAt + '"},"pl-test":{"attempts":["' + $healSeedAt + '"],"lastAction":"rotate","lastOk":true,"lastAt":"' + $healSeedAt + '"}}')
  $h11a = Run-Watchdog
  Assert-True (@($h11a.healed | Where-Object { $_.ok -eq $true }).Count -eq 2) 'both blocked+stale statics must heal this tick (their last allowed attempt)'
  Assert-True (-not (@($h11a.conditions) -contains 'fleet-dead')) 'a tick that healed must not also page fleet-dead'
  $h11b = Run-Watchdog
  Assert-True (@($h11b.healed | Where-Object { $_.ok -eq $true }).Count -eq 0) 'a capped session must heal no more'
  Assert-True (@($h11b.conditions) -contains 'fleet-dead') 'once healing is capped, the same staleness must page fleet-dead'
  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

  # Case H12 (fleet #84 review #13): in shadow mode, the heal decision is
  # PROPOSED (recorded on the shadow line) without acting - rotate.ps1 is never
  # called and heal.json is never written.
  Remove-Item "$testRoot\state\flags\sentinel-off" -ErrorAction SilentlyContinue
  $blockedPlH12 = $plRow.Replace('"state":"working"', '"state":"blocked"')
  Set-AgentsRows "[$dispRow,$blockedPlH12]"
  Set-Heartbeat 'pl-test' 61
  $rotateCountBeforeH12 = @(Get-RotateCalls).Count
  $h12 = Run-Watchdog
  Assert-True ($h12.mode -eq 'shadow') 'this case must run in shadow to test proposal-only healing'
  Assert-True (@(Get-RotateCalls).Count -eq $rotateCountBeforeH12) 'shadow must never call rotate.ps1'
  Assert-True (-not (Test-Path "$testRoot\state\watchdog\heal.json")) 'shadow must never write heal.json'
  $h12Entry = @($h12.healed | Where-Object { $_.name -eq 'pl-test' })
  Assert-True ($h12Entry.Count -eq 1 -and $h12Entry[0].proposed -eq $true -and $h12Entry[0].action -eq 'rotate') 'shadow must propose the heal action on the shadow line'
  Write-Utf8 "$testRoot\state\flags\sentinel-off" 'restored after the shadow heal-proposal case'

  Remove-Item "$testRoot\state\watchdog\heal.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\last-heal-respawn.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\respawn-failed.json" -ErrorAction SilentlyContinue
  Set-AgentsRows $healthyRows
  foreach ($n in 'dispatcher','sentinel','pl-test') { Set-Heartbeat $n 5 }
  $null = Run-Watchdog

  # ===== 2026-09-17 QA (fleet #85 review BLOCKER): a no-op respawn must feed =====
  # ===== the launch-retry cap exactly as a genuinely failed launch does =====
  # fleet #121: the respawn path is for a static whose job is the live roster's own and
  # whose frozen flags are current; give these statics that standing (restored after h14).
  $savedLiveRoster121 = Get-Content "$testRoot\state\roster.json" -Raw
  $savedJobStates121 = @{}
  foreach ($pair in @(@('job-d', 'dispatcher', 'dispatcher', @()), @('job-p', 'pl-test', 'project-lead', @('--model', $sonnetId)), @('job-pe2', 'pl-extra', 'project-lead', @('--model', $sonnetId)))) {
    $jobDir = "$testRoot\profile\.claude\jobs\$($pair[0])"
    [IO.Directory]::CreateDirectory($jobDir) | Out-Null
    $savedJobStates121[$pair[0]] = if (Test-Path "$jobDir\state.json") { Get-Content "$jobDir\state.json" -Raw } else { $null }
    $jobState = if ($savedJobStates121[$pair[0]]) { $savedJobStates121[$pair[0]] | ConvertFrom-Json } else { [pscustomobject]@{} }
    $jobState | Add-Member -NotePropertyName respawnFlags -NotePropertyValue (@('--name', $pair[1], '--agent', $pair[2]) + $pair[3]) -Force
    Write-Utf8 "$jobDir\state.json" ($jobState | ConvertTo-Json -Depth 6 -Compress)
  }
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"dispatcher","role":"dispatcher","status":"active","jobId":"job-d"},{"name":"pl-test","role":"project-lead","tenant":"test","status":"active","jobId":"job-p"},{"name":"pl-extra","role":"project-lead","tenant":"test","status":"active","jobId":"job-pe2"}]}'
  Set-AgentsRows $noSentinelRows
  foreach ($n in 'dispatcher','pl-test') { Set-Heartbeat $n 5 }
  $null = Run-Watchdog
  Set-Heartbeat 'dispatcher' 130   # past the 120-min stale-heartbeat-respawn threshold
  $env:MOCK_RESPAWN_NOOP = '1'
  $h13a = Run-Watchdog
  Assert-True (-not (@($h13a.conditions) -contains 'launch-retry:dispatcher')) 'the first no-op respawn must not yet trip launch-retry'
  Assert-True (@($h13a.waiting | Where-Object { $_.name -eq 'dispatcher' -and $_.kind -eq 'respawn-failed' }).Count -eq 1) 'the first failure must be recorded as waiting'
  $h13b = Run-Watchdog
  Remove-Item Env:MOCK_RESPAWN_NOOP
  Assert-True (@($h13b.conditions) -contains 'launch-retry:dispatcher') 'the second no-op respawn must trip launch-retry:dispatcher'
  $h13Entry = @($h13b.newlyPaged | Where-Object { $_.key -eq 'launch-retry:dispatcher' })[0]
  Assert-True ($null -ne $h13Entry -and $h13Entry.priority -eq 'high') 'launch-retry must resolve to high priority and page once'

  # Case H13c (2026-09-18 QA, review 2, MINOR, red-tell): a corrupt
  # respawn-failed.json must fail CLOSED (consistent with heal.json/H9) - never
  # reset to empty and overwritten, which would silently drop the attempt
  # history just recorded above and re-arm an unlimited retry.
  Write-Utf8 "$testRoot\state\watchdog\respawn-failed.json" '{oops'
  $env:MOCK_RESPAWN_NOOP = '1'
  $h13c = Run-Watchdog
  Remove-Item Env:MOCK_RESPAWN_NOOP
  Assert-True ($h13c.respawnFailStateUnreadable -eq $true) 'a corrupt respawn-failed.json must be recorded as unreadable on the shadow line'
  Assert-True ((Get-Content "$testRoot\state\watchdog\respawn-failed.json" -Raw) -eq '{oops') 'a corrupt respawn-failed.json must not be silently reset or overwritten'

  Remove-Item "$testRoot\state\watchdog\respawn-failed.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Set-Heartbeat 'dispatcher' 5
  $null = Run-Watchdog

  # ===== 2026-09-17 QA (fleet #85 review #2): the verify wait is bounded per =====
  # ===== session AND capped per tick - three wedged statics must not cost 3x =====
  # ===== the wait, and only the cap (2) are actually attempted this tick =====
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"},{"name":"pl-extra","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
  $wedgeStart = (Get-Date).AddHours(-3)
  $wedgedRows = '[' + $dispRow + ',{"id":"job-p","name":"pl-test","state":"working","status":"idle","pid":13,"startedAt":' + (Get-EpochMs $wedgeStart) + '},{"id":"job-pe2","name":"pl-extra","state":"working","status":"idle","pid":15,"startedAt":' + (Get-EpochMs $wedgeStart) + '}]'
  Set-AgentsRows $wedgedRows
  foreach ($n in 'dispatcher','pl-test','pl-extra') { Set-Heartbeat $n 130 }
  $env:MOCK_RESPAWN_NOOP = '1'
  $oldVerifyMs14 = $env:FLEET_RESPAWN_VERIFY_MS
  $env:FLEET_RESPAWN_VERIFY_MS = '300'
  $h14Start = Get-Date
  $h14 = Run-Watchdog
  $h14Elapsed = ((Get-Date) - $h14Start).TotalSeconds
  $env:FLEET_RESPAWN_VERIFY_MS = $oldVerifyMs14
  Remove-Item Env:MOCK_RESPAWN_NOOP
  Assert-True ($h14Elapsed -lt 15) "three wedged statics must not cost 3x the verify wait (took $([int]$h14Elapsed)s)"
  $h14Report = Get-Content "$testRoot\state\sentinel\last-check.json" -Raw | ConvertFrom-Json
  Assert-True (@($h14Report.respawnFailed).Count -eq 2) 'only the verify cap (2) may actually attempt respawn this tick'
  Assert-True (@($h14Report.respawnDeferred).Count -eq 1) 'the third wedged static must be deferred, not attempted'
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
  Set-AgentsRows $healthyRows
  foreach ($n in 'dispatcher','sentinel','pl-test') { Set-Heartbeat $n 5 }
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\respawn-failed.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\roster.json" $savedLiveRoster121
  foreach ($jobId in $savedJobStates121.Keys) {
    $jobFile = "$testRoot\profile\.claude\jobs\$jobId\state.json"
    if ($null -eq $savedJobStates121[$jobId]) { Remove-Item $jobFile -ErrorAction SilentlyContinue } else { Write-Utf8 $jobFile $savedJobStates121[$jobId] }
  }
  Remove-Item Env:FLEET_GITHUB_ISSUES_FIXTURE

  # ===== ADR 0011 (fleet #38): the triage wake =====
  # bin/triage.js runs for real against a fixture (FLEET_TRIAGE_ISSUES_FIXTURE); the mock
  # rotate.ps1 above records the wake. Without arbiter-live the frontier is only recorded.
  $triageFixture = "$testRoot\triage-fixture.json"
  Write-Utf8 $triageFixture '[{"number":601,"title":"Unrouted","url":"https://github.com/owner/repo/issues/601","body":"Something is off.","createdAt":"2026-09-02T00:00:00.000Z","labels":[],"assignees":[],"comments":[]}]'
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = $triageFixture
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\triage-frontier.json" -ErrorAction SilentlyContinue
  function Get-TriageRotateCalls { @(Get-RotateCalls | Where-Object { $_ -like 'ar-test|*' }) }

  # ===== fleet #471, one-pass triage: the Arbiter is the triage seat, so the triage wake and its finalize step run under arbiter-live =====
  # TW-1..TW-5. principal-live is never read by the wake: where a case sets it, it changes nothing.
  $seatRows = $idleLeadRows.TrimEnd(']') + ',{"id":"job-ar","name":"ar-test","state":"working","status":"idle","pid":14,"startedAt":' + $leadStart + '}]'
  $twHash = & node -e "process.stdout.write(require(process.argv[1]).normalizeIssue({ number: 1, body: 'Body of the ticket\n\n## Premises\n\na.js: x @abcdef1' }).bodyHash)" "$testRoot\bin\triage.js"
  $twProposal = "## Triage proposal (advisory)`nClassification: bug`nRoot cause: x`nRuling: none needed`nScope: lists exactly a.js`nPremises:`n  a.js: x @abcdef1 verified @abcdef2`nBlocked_by: none`nTier: sonnet`nOpen for Cory: none"
  $twIssue = { param($n, $approval) '{"number":' + $n + ',"title":"T","url":"https://github.com/owner/repo/issues/' + $n + '","body":"Body of the ticket\n\n## Premises\n\na.js: x @abcdef1","createdAt":"2026-09-02T00:00:00.000Z","labels":["triage-proposed"],"assignees":[],"comments":[{"id":"p' + $n + '","url":"https://x/p' + $n + '","author":"fleet-bot","body":"' + ($twProposal -replace "`n", '\n') + '","createdAt":"2026-09-10T00:00:00.000Z"}' + $(if ($approval) { ',{"id":"a' + $n + '","url":"https://x/a' + $n + '","author":"cory-owner","body":"' + $approval + '","createdAt":"2026-09-11T00:00:00.000Z"}' }) + ']}' }
  $twLedger = { param($numbers) (@($numbers | ForEach-Object { '{"schemaVersion":1,"kind":"proposed","tenant":"test","at":"2026-09-10T00:00:00.000Z","actor":"arbiter","issue":' + $_ + ',"bodyHash":"' + $twHash + '","commentUrl":"https://x/p' + $_ + '","model":"fable"}' }) -join "`n") + "`n" }
  $twUnrouted = '{"number":601,"title":"Unrouted","url":"https://github.com/owner/repo/issues/601","body":"Something is off.","createdAt":"2026-09-02T00:00:00.000Z","labels":[],"assignees":[],"comments":[]}'
  [IO.Directory]::CreateDirectory("$testRoot\state\triage") | Out-Null
  # TW-1: arbiter-live present, principal-live absent, a ticket awaiting triage, ar-test idle: the triage wake rotates ar-test and nothing names pe-test.
  Remove-Item "$testRoot\state\flags\principal-live", "$testRoot\state\watchdog\triage-wake.json", "$testRoot\state\watchdog\triage-wake-arbiter.json", "$testRoot\state\triage\test.jsonl" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  Write-Utf8 $triageFixture ('[' + $twUnrouted + ']')
  Set-AgentsRows $seatRows
  Set-Heartbeat 'ar-test' 5
  $rotTW1 = @(Get-RotateCalls).Count
  $twRun1 = Run-Watchdog
  $twWake1 = @($twRun1.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $twCalls1 = @(@(Get-RotateCalls) | Select-Object -Skip $rotTW1)
  Assert-True ($twWake1.decision -eq 'woken' -and "$($twWake1.principal)" -eq 'ar-test') "TW-1: an idle arbiter seat with a ticket awaiting triage must be woken by the triage wake (got $($twWake1.decision): $($twWake1.reason); error=$($twWake1.frontierError))"
  Assert-True ($twCalls1 -contains 'ar-test|ticket #601') "TW-1: the triage wake must go through rotate.ps1 -Wake for ar-test with the evidence (calls: $($twCalls1 -join ' / '))"
  Assert-True (@($twCalls1 | Where-Object { $_ -like 'pe-test|*' }).Count -eq 0) 'TW-1: nothing may name pe-test'
  # TW-2: arbiter-live absent, principal-live present, an exact Approved on the frontier: shadow, its reason names arbiter-live, no rotate, no finalize.
  Remove-Item "$testRoot\state\flags\arbiter-live", "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\flags\principal-live" 'x'
  Write-Utf8 $triageFixture ('[' + (& $twIssue 610 'Approved') + ']')
  Write-Utf8 "$testRoot\state\triage\test.jsonl" (& $twLedger @(610))
  $rotTW2 = @(Get-RotateCalls).Count
  $finTW2 = @(Get-AlertLines | Where-Object { ($_ | ConvertFrom-Json).kind -eq 'triage-finalize' }).Count
  $twRun2 = Run-Watchdog
  $twWake2 = @($twRun2.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($twWake2.decision -eq 'shadow' -and "$($twWake2.reason)" -match 'arbiter-live') "TW-2: without arbiter-live the triage wake must be shadow, its reason naming arbiter-live (got $($twWake2.decision): $($twWake2.reason))"
  Assert-True (@(Get-RotateCalls).Count -eq $rotTW2) 'TW-2: shadow must not rotate ar-test'
  Assert-True (@(@(Get-Content $triageFixture -Raw | ConvertFrom-Json)[0].labels) -contains 'triage-proposed') 'TW-2: without arbiter-live the finalize step must not run (the approval stays on its marker)'
  Assert-True (@(Get-AlertLines | Where-Object { ($_ | ConvertFrom-Json).kind -eq 'triage-finalize' }).Count -eq $finTW2) 'TW-2: no finalize audit line may be written'
  # TW-5: arbiter-live present, principal-live absent: the finalize step runs under arbiter-live and finalizes the exact Approved by script.
  Remove-Item "$testRoot\state\flags\principal-live", "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  Write-Utf8 $triageFixture ('[' + (& $twIssue 610 'Approved') + ']')
  Write-Utf8 "$testRoot\state\triage\test.jsonl" (& $twLedger @(610))
  $twRun5 = Run-Watchdog
  $twWake5 = @($twRun5.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $twFix5 = @(Get-Content $triageFixture -Raw | ConvertFrom-Json)[0]
  Assert-True (@($twFix5.labels) -contains 'ready-for-agent' -and @($twFix5.labels) -notcontains 'triage-proposed') "TW-5: with arbiter-live the finalize step must finalize an exact Approved by script (labels: $(@($twFix5.labels) -join ','); error=$($twWake5.frontierError); finalize=$(($twWake5.finalize | ConvertTo-Json -Compress -Depth 5)))"
  Assert-True ((@($twWake5.finalize.finalized) | ForEach-Object { $_.issue }) -contains 610) 'TW-5: the tick record must name the issue the script finalized'
  # TW-3: a ticket awaiting triage and a proposal awaiting a Verdict for the same tenant, ar-test idle: exactly one rotate call for ar-test, the triage wake's, and the arbiter wake records none.
  Remove-Item "$testRoot\state\watchdog\triage-wake.json", "$testRoot\state\watchdog\triage-wake-arbiter.json" -ErrorAction SilentlyContinue
  Write-Utf8 $triageFixture ('[' + $twUnrouted + ',' + (& $twIssue 620 $null) + ']')
  Write-Utf8 "$testRoot\state\triage\test.jsonl" (& $twLedger @(620))
  $rotTW3 = @(Get-RotateCalls).Count
  $twRun3 = Run-Watchdog
  $twWake3 = @($twRun3.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $twArb3 = @($twRun3.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $twCalls3 = @(@(Get-RotateCalls) | Select-Object -Skip $rotTW3 | Where-Object { $_ -like 'ar-test|*' })
  Assert-True ($twCalls3.Count -eq 1 -and $twCalls3[0] -eq 'ar-test|ticket #601') "TW-3: one tick must make exactly one rotate call for ar-test, the triage wake's (calls: $($twCalls3 -join ' / '))"
  Assert-True ($twWake3.decision -eq 'woken') "TW-3: the triage wake must deliver its wake (got $($twWake3.decision): $($twWake3.reason))"
  Assert-True ($twArb3.decision -eq 'none' -and "$($twArb3.reason)" -eq 'woken by the triage wake this tick') "TW-3: the arbiter wake must record none, woken by the triage wake this tick (got $($twArb3.decision): $($twArb3.reason))"
  # TW-4: only a proposal awaiting a Verdict (the triage frontier empty): the arbiter wake wakes ar-test as it does without the triage wake.
  Remove-Item "$testRoot\state\watchdog\triage-wake.json", "$testRoot\state\watchdog\triage-wake-arbiter.json" -ErrorAction SilentlyContinue
  Write-Utf8 $triageFixture ('[' + (& $twIssue 620 $null) + ']')
  $rotTW4 = @(Get-RotateCalls).Count
  $twRun4 = Run-Watchdog
  $twWake4 = @($twRun4.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $twArb4 = @($twRun4.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $twCalls4 = @(@(Get-RotateCalls) | Select-Object -Skip $rotTW4)
  Assert-True ($twArb4.decision -eq 'woken' -and $twCalls4 -contains 'ar-test|verdict #620') "TW-4: a proposal awaiting a Verdict must wake ar-test through the arbiter wake (got $($twArb4.decision): $($twArb4.reason); calls: $($twCalls4 -join ' / '))"
  Assert-True ($twWake4.decision -eq 'none') "TW-4: with the triage frontier empty the triage wake must not rotate (got $($twWake4.decision): $($twWake4.reason))"
  # Cleanup: the T-series starts with no triage state, no arbiter-live and an empty rotate log.
  Remove-Item "$testRoot\state\flags\arbiter-live", "$testRoot\state\flags\principal-live", "$testRoot\state\triage\test.jsonl", "$testRoot\state\watchdog\triage-wake.json", "$testRoot\state\watchdog\triage-wake-arbiter.json", "$testRoot\rotate-calls.txt" -ErrorAction SilentlyContinue
  Write-Utf8 $triageFixture ('[' + $twUnrouted + ']')

  # Case T1: flag absent -> shadow: the frontier is recorded to the shadow file, nothing is rotated.
  Set-AgentsRows $idleLeadRows
  $t1 = Run-Watchdog
  $tw1 = @($t1.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($null -ne $tw1 -and $tw1.decision -eq 'shadow') "without arbiter-live the triage wake must be shadow (got $($tw1 | ConvertTo-Json -Compress -Depth 5))"
  Assert-True ((@($tw1.evidence) -join ' ') -match 'ticket #601') 'the shadow record must name the ticket'
  Assert-True (Test-Path "$testRoot\state\watchdog\triage-frontier.json") 'the shadow file must be written'
  $shadow1 = Get-Content "$testRoot\state\watchdog\triage-frontier.json" -Raw | ConvertFrom-Json
  Assert-True ($shadow1.live -eq $false -and (@(@($shadow1.tenants)[0].proposeNow) -contains 601)) 'the shadow file must carry the frontier'
  Assert-True (@(Get-TriageRotateCalls).Count -eq 0) 'shadow must not rotate the arbiter'

  # Case T2: flag present, arbiter rostered and idle, frontier non-empty -> one wake through rotate.ps1 -Wake, one triage-wake alert.
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"},{"name":"ar-test","role":"arbiter","parent":"dispatcher","tenant":"test"}]}'
  Set-AgentsRows $seatRows
  Set-Heartbeat 'ar-test' 5
  $alertsBefore = @(Get-AlertLines).Count
  $t2 = Run-Watchdog
  $tw2 = @($t2.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw2.decision -eq 'woken') "an idle arbiter with a frontier must be woken (got $($tw2.decision): $($tw2.reason); error=$($tw2.frontierError))"
  Assert-True (@(Get-TriageRotateCalls) -contains 'ar-test|ticket #601') 'the triage wake must go through rotate.ps1 -Wake with the evidence'
  $alerts2 = @(Get-AlertLines)
  Assert-True ($alerts2.Count -eq $alertsBefore + 1 -and ($alerts2[-1] | ConvertFrom-Json).kind -eq 'triage-wake') 'every executed triage wake must write one alert audit line'
  Assert-True (Test-Path "$testRoot\state\watchdog\triage-wake.json") 'the triage wake state must be recorded'

  # Case T3: the same evidence inside the cooldown -> no second wake.
  $t3 = Run-Watchdog
  $tw3 = @($t3.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw3.decision -eq 'cooldown') "identical evidence inside the cooldown must not wake again (got $($tw3.decision))"

  # Case T3b (fleet #359): a failed arbiter wake (no live-roster entry for the arbiter) is failed, not deferred, and pages wake-failed:ar-test at high.
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  $env:MOCK_ROTATE_FAIL = '1'
  $t3b = Run-Watchdog
  Remove-Item Env:MOCK_ROTATE_FAIL
  $tw3b = @($t3b.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw3b.decision -eq 'failed' -and "$($tw3b.reason)" -match 'no active live-roster entry') "a failed arbiter rotation must be recorded as failed, not deferred (got $($tw3b.decision): $($tw3b.reason))"
  Assert-True (@($t3b.conditions) -contains 'wake-failed:ar-test') 'a failed arbiter wake must raise wake-failed:ar-test'
  Assert-True (@($t3b.newlyPaged | Where-Object { $_.key -eq 'wake-failed:ar-test' })[0].priority -eq 'high') 'wake-failed must page at high'

  # Case T3c (fleet #359): the same board with a deferred outcome (a boundary wait) stays deferred and raises no wake-failed.
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  $env:MOCK_ROTATE_DEFER = '1'
  $t3c = Run-Watchdog
  Remove-Item Env:MOCK_ROTATE_DEFER
  $tw3c = @($t3c.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw3c.decision -eq 'deferred' -and -not (@($t3c.conditions) -contains 'wake-failed:ar-test')) "a deferred arbiter rotation must stay deferred and raise no wake-failed (got $($tw3c.decision); conditions $(@($t3c.conditions) -join ','))"

  # Case T4: a busy arbiter is not woken.
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Set-AgentsRows ($seatRows.Replace('"status":"idle","pid":14', '"status":"busy","pid":14'))
  $t4 = Run-Watchdog
  $tw4 = @($t4.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw4.decision -eq 'none' -and $tw4.reason -match 'not idle') "a busy arbiter must not be woken (got $($tw4.decision): $($tw4.reason))"

  # Case T5: every issue routed -> nothing to wake for.
  Set-AgentsRows $seatRows
  Write-Utf8 $triageFixture '[{"number":602,"title":"Ready","url":"https://github.com/owner/repo/issues/602","body":"x","createdAt":"2026-09-02T00:00:00.000Z","labels":["ready-for-agent"],"assignees":[],"comments":[]}]'
  $t5 = Run-Watchdog
  $tw5 = @($t5.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw5.decision -eq 'none' -and $tw5.reason -match 'nothing to wake for') "a routed-only board must not wake (got $($tw5.decision): $($tw5.reason))"

  # Case T5b (#207): an exact `Approved` is finalized by the script before the frontier is read,
  # so the arbiter is not woken for it; a qualified approval still wakes the arbiter.
  $t5bHash = & node -e "process.stdout.write(require(process.argv[1]).normalizeIssue({ number: 1, body: 'Body of the ticket\n\n## Premises\n\na.js: x @abcdef1' }).bodyHash)" "$testRoot\bin\triage.js"
  $t5bProposal = "## Triage proposal (advisory)`nClassification: bug`nRoot cause: x`nRuling: none needed`nScope: lists exactly a.js`nPremises:`n  a.js: x @abcdef1 verified @abcdef2`nBlocked_by: none`nTier: sonnet`nOpen for Cory: none"
  $t5bIssue = { param($n, $approval) '{"number":' + $n + ',"title":"T","url":"https://github.com/owner/repo/issues/' + $n + '","body":"Body of the ticket\n\n## Premises\n\na.js: x @abcdef1","createdAt":"2026-09-02T00:00:00.000Z","labels":["triage-proposed"],"assignees":[],"comments":[{"id":"p' + $n + '","url":"https://x/p' + $n + '","author":"fleet-bot","body":"' + ($t5bProposal -replace "`n", '\n') + '","createdAt":"2026-09-10T00:00:00.000Z"},{"id":"a' + $n + '","url":"https://x/a' + $n + '","author":"cory-owner","body":"' + $approval + '","createdAt":"2026-09-11T00:00:00.000Z"}]}' }
  Write-Utf8 $triageFixture ('[' + (& $t5bIssue 610 'Approved') + ',' + (& $t5bIssue 611 'Approved, but skip the second premise') + ']')
  New-Item -ItemType Directory -Force "$testRoot\state\triage" | Out-Null
  Write-Utf8 "$testRoot\state\triage\test.jsonl" (((@(610, 611) | ForEach-Object { '{"schemaVersion":1,"kind":"proposed","tenant":"test","at":"2026-09-10T00:00:00.000Z","actor":"arbiter","issue":' + $_ + ',"bodyHash":"' + $t5bHash + '","commentUrl":"https://x/p' + $_ + '","model":"fable"}' }) -join "`n") + "`n")
  $callsBefore5b = @(Get-TriageRotateCalls).Count
  $alertsBefore5b = @(Get-AlertLines).Count
  $finBefore5b = @(Get-AlertLines | Where-Object { ($_ | ConvertFrom-Json).kind -eq 'triage-finalize' }).Count   # TW-5 also finalizes: count this tick's line only
  $t5b = Run-Watchdog
  $tw5b = @($t5b.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  $fixture5b = Get-Content $triageFixture -Raw | ConvertFrom-Json
  $issue610 = @($fixture5b | Where-Object { $_.number -eq 610 })[0]
  $issue611 = @($fixture5b | Where-Object { $_.number -eq 611 })[0]
  Assert-True (@($issue610.labels) -contains 'ready-for-agent' -and @($issue610.labels) -notcontains 'triage-proposed') "an exact Approved must be finalized by the tick (labels: $(@($issue610.labels) -join ','); error=$($tw5b.frontierError) finalize=$(($tw5b.finalize | ConvertTo-Json -Compress -Depth 5)))"
  Assert-True (@($issue610.comments).Count -eq 3 -and "$(@($issue610.comments)[2].body)".StartsWith('## Ruling')) 'the Ruling comment must be posted'
  Assert-True (@($issue611.labels) -contains 'triage-proposed' -and @($issue611.comments).Count -eq 2) 'a qualified approval must be left untouched by the script'
  Assert-True ((Get-Content "$testRoot\state\triage\test.jsonl" -Raw) -match '"kind":"finalized","tenant":"test","at":"[^"]+","actor":"finalize-script","issue":610') 'the finalize must be on the ledger'
  Assert-True ((@($tw5b.finalize.finalized) | ForEach-Object { $_.issue }) -contains 610) 'the tick record must name what the script finalized'
  Assert-True ($tw5b.decision -eq 'woken' -and @($tw5b.evidence).Count -eq 1 -and "$($tw5b.evidence[0])" -eq 'approval #611') "the arbiter must be woken only for the qualified approval (got $($tw5b.decision): $(@($tw5b.evidence) -join '; '))"
  Assert-True (@(Get-TriageRotateCalls)[-1] -eq 'ar-test|approval #611') 'the wake digest must not name the finalized approval'
  Assert-True (@(Get-AlertLines).Count -eq $alertsBefore5b + 2 -and (@(Get-AlertLines) | Where-Object { ($_ | ConvertFrom-Json).kind -eq 'triage-finalize' }).Count -eq $finBefore5b + 1) 'a finalize must leave one triage-finalize audit line (beside the wake alert)'
  # A tick with the arbiter not live or PAUSE set finalizes nothing.
  Write-Utf8 $triageFixture ('[' + (& $t5bIssue 612 'Approved') + ']')
  Write-Utf8 "$testRoot\state\triage\test.jsonl" ('{"schemaVersion":1,"kind":"proposed","tenant":"test","at":"2026-09-10T00:00:00.000Z","actor":"arbiter","issue":612,"bodyHash":"' + $t5bHash + '","commentUrl":"https://x/p612","model":"fable"}' + "`n")
  Write-Utf8 "$testRoot\state\PAUSE" 'reason=test; setAt=now; until='
  $null = Run-Watchdog
  Remove-Item "$testRoot\state\PAUSE" -ErrorAction SilentlyContinue
  Assert-True (@((Get-Content $triageFixture -Raw | ConvertFrom-Json)[0].labels) -contains 'triage-proposed') 'PAUSE must stop the finalize (it writes to GitHub)'
  Remove-Item "$testRoot\state\triage\test.jsonl" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 $triageFixture '[{"number":602,"title":"Ready","url":"https://github.com/owner/repo/issues/602","body":"x","createdAt":"2026-09-02T00:00:00.000Z","labels":["ready-for-agent"],"assignees":[],"comments":[]}]'
  # Case T5r (#204): a record a pe- session escalated wakes the seat, naming it (the -Recipient principal branch counts pe- raisers
  # only, inert for live lines since fleet #471, kept here as the test of its watermark); a lead's
  # escalation resolving does not, and the arbiter's resolution does not wake the lead.
  Remove-Item "$testRoot\state\watchdog\triage-wake.json", "$testRoot\state\watchdog\frontier-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ((New-ResolutionLine 12 'issue-40' 'escalated' 'ci-wait' 'pl-test' 'cory') + "`n")
  $callsBeforeT5r = @(Get-TriageRotateCalls).Count
  $t5r0 = Run-Watchdog
  Assert-True (@(Get-TriageRotateCalls).Count -eq $callsBeforeT5r) "a lead's resolution must not wake the arbiter (got $((@($t5r0.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]).decision))"
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ((New-ResolutionLine 12 'issue-41' 'escalated' 'implementing' 'pe-test' 'cory') + "`n")
  $leadCallsBeforeT5r = @(Get-RotateCalls | Where-Object { $_ -like 'pl-test|*' }).Count
  $t5r = Run-Watchdog
  $tw5r = @($t5r.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($tw5r.decision -eq 'woken' -and ((@($tw5r.evidence) -join '; ') -match 'resolved test:issue-41 escalated -> implementing')) "an idle arbiter must be woken for a resolved escalation it raised (got $($tw5r.decision): $($tw5r.reason); $(@($tw5r.evidence) -join '; '))"
  Assert-True (@(Get-TriageRotateCalls) -contains ('ar-test|' + (@($tw5r.evidence) -join '; '))) 'the arbiter wake must carry the resolution as its reason'
  Assert-True (@(Get-RotateCalls | Where-Object { $_ -like 'pl-test|*' }).Count -eq $leadCallsBeforeT5r) "the arbiter's resolution must not wake the lead"
  $t5rDelivered = @(Get-TriageRotateCalls).Count
  [void](Run-Watchdog)
  Assert-True (@(Get-TriageRotateCalls).Count -eq $t5rDelivered) 'a delivered arbiter resolution must not wake again (watermark)'
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ''

  # Case T5r2 (#344): a pe- raised resolution older than the seat's launch still wakes it while its record
  # is in the line's `to` state, once; a record that moved on does not.
  $savedRoster344 = if (Test-Path "$testRoot\state\roster.json") { Get-Content "$testRoot\state\roster.json" -Raw } else { $null }
  $savedActive344 = if (Test-Path "$testRoot\state\work\active.json") { Get-Content "$testRoot\state\work\active.json" -Raw } else { $null }
  Write-Utf8 "$testRoot\state\roster.json" ('{"sessions":[{"name":"ar-test","role":"arbiter","tenant":"test","status":"active","launchedAt":"' + (Get-Date).ToUniversalTime().AddMinutes(-30).ToString('o') + '"}]}')
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ((New-ResolutionLine 60 'issue-42' 'escalated' 'implementing' 'pe-test' 'cory') + "`n")
  foreach ($t5r2 in @(@{ state = 'review'; woken = $false }, @{ state = 'implementing'; woken = $true })) {
    Write-Utf8 "$testRoot\state\work\active.json" ('{"schemaVersion":1,"records":{"test:issue-42":{"tenant":"test","issue":42,"state":"' + $t5r2.state + '"}}}')
    Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
    $t5r2Before = @(Get-TriageRotateCalls).Count
    $t5r2Run = Run-Watchdog
    $t5r2Wake = @($t5r2Run.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
    if ($t5r2.woken) {
      Assert-True ($t5r2Wake.decision -eq 'woken' -and ((@($t5r2Wake.evidence) -join '; ') -match 'resolved test:issue-42 escalated -> implementing') -and @(Get-TriageRotateCalls).Count -eq $t5r2Before + 1) "T5r2: a pe- resolution older than the arbiter's launch must wake it while its record is still in the to state (got $($t5r2Wake.decision): $($t5r2Wake.reason))"
      [void](Run-Watchdog)
      Assert-True (@(Get-TriageRotateCalls).Count -eq $t5r2Before + 1) 'T5r2: the next tick must not wake the arbiter again'
    } else {
      Assert-True (@(Get-TriageRotateCalls).Count -eq $t5r2Before) "T5r2: an older pe- resolution whose record moved on must not wake the arbiter (got $($t5r2Wake.decision))"
    }
  }
  if ($null -ne $savedRoster344) { Write-Utf8 "$testRoot\state\roster.json" $savedRoster344 } else { Remove-Item "$testRoot\state\roster.json" -ErrorAction SilentlyContinue }
  if ($null -ne $savedActive344) { Write-Utf8 "$testRoot\state\work\active.json" $savedActive344 } else { Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue }
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ''   # the T5r2 pe- raised line would otherwise be triage evidence in the later cases (T8b)
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue

  # Case T6a (#233): the single `tick` call dies outright on the live arbiter-live path (a node shim
  # refuses `tick` and runs every other command for real). The finalize failure is recorded and the
  # plain `frontier` still runs once as a fallback, so the wake evidence is not lost: the frontier is
  # produced, frontierError stays empty, and the finalize error is on the tick record.
  Write-Utf8 $triageFixture '[{"number":601,"title":"Unrouted","url":"https://github.com/owner/repo/issues/601","body":"Something is off.","createdAt":"2026-09-02T00:00:00.000Z","labels":[],"assignees":[],"comments":[]}]'
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\mock-bin\fail-tick-node.cmd" ('@echo off' + "`r`n" + 'echo %* >> "%~dp0fail-tick-calls.log"' + "`r`n" + 'if "%~2"=="tick" goto fail' + "`r`n" + 'node %*' + "`r`n" + 'exit /b %ERRORLEVEL%' + "`r`n" + ':fail' + "`r`n" + 'echo tick refused 1>&2' + "`r`n" + 'exit /b 1' + "`r`n")
  Remove-Item "$testRoot\mock-bin\fail-tick-calls.log" -ErrorAction SilentlyContinue
  $oldNodePathT6a = $env:FLEET_NODE_PATH
  $env:FLEET_NODE_PATH = "$testRoot\mock-bin\fail-tick-node.cmd"
  try {
    $t6a = Run-Watchdog
    $tw6a = @($t6a.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
    $t6aCalls = @(Get-Content "$testRoot\mock-bin\fail-tick-calls.log" -ErrorAction SilentlyContinue | Where-Object { $_ -match 'triage\.js' -and $_ -notmatch '--role arbiter' } | ForEach-Object { if ($_ -match 'triage\.js"?\s+(\w+)') { $Matches[1] } })
    Assert-True ($t6aCalls.Count -eq 2 -and $t6aCalls[0] -eq 'tick' -and $t6aCalls[1] -eq 'frontier') "a failed tick must fall back to one plain frontier call (calls: $($t6aCalls -join ','); tick record: $(($tw6a | ConvertTo-Json -Compress -Depth 5)); log: $((Get-Content "$testRoot\mock-bin\fail-tick-calls.log" -ErrorAction SilentlyContinue) -join ' | '))"
    Assert-True ("$($tw6a.finalize.error)" -match 'did not complete' -and "$($tw6a.finalize.error)" -match 'exited 1') "the tick failure must be recorded as the finalize error (got $(($tw6a.finalize | ConvertTo-Json -Compress -Depth 4)))"
    Assert-True (-not $tw6a.frontierError) "the fallback frontier must clear the frontier error (got $($tw6a.frontierError))"
    Assert-True ((@($tw6a.evidence) -join '; ') -match 'ticket #601') "the frontier from the fallback must feed the wake evidence (got $(@($tw6a.evidence) -join '; '))"
  } finally {
    if ($oldNodePathT6a) { $env:FLEET_NODE_PATH = $oldNodePathT6a } else { Remove-Item Env:FLEET_NODE_PATH -ErrorAction SilentlyContinue }
  }

  # Case T6c (#233): a tick whose frontier threw AFTER the finalize completed prints the finalize result
  # and a frontierError with exit 0. The finalize is recorded and audited, the frontier failure is
  # recorded, no plain-frontier fallback runs (it would throw on the same local state), and nothing wakes.
  Write-Utf8 "$testRoot\mock-bin\frontier-error-node.cmd" ('@echo off' + "`r`n" + 'echo %* >> "%~dp0frontier-error-calls.log"' + "`r`n" + 'if "%~2"=="tick" goto tick' + "`r`n" + 'node %*' + "`r`n" + 'exit /b %ERRORLEVEL%' + "`r`n" + ':tick' + "`r`n" + 'echo {"tenant":"test","finalize":{"finalized":[{"issue":777,"url":"https://x/777"}],"left":[],"errors":[]},"frontierError":"state/work/active.json is not valid JSON"}' + "`r`n" + 'exit /b 0' + "`r`n")
  Remove-Item "$testRoot\mock-bin\frontier-error-calls.log" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  $callsBefore6c = @(Get-TriageRotateCalls).Count
  $alertsBefore6c = @(Get-AlertLines).Count
  $env:FLEET_NODE_PATH = "$testRoot\mock-bin\frontier-error-node.cmd"
  try {
    $t6cPagesBefore453 = @(Get-KeyPageLines453 'triage-frontier-unreadable:principal:test').Count
    $t6c = Run-Watchdog
    $tw6c = @($t6c.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
    $t6cCalls = @(Get-Content "$testRoot\mock-bin\frontier-error-calls.log" -ErrorAction SilentlyContinue | Where-Object { $_ -match 'triage\.js' -and $_ -notmatch '--role arbiter' } | ForEach-Object { if ($_ -match 'triage\.js"?\s+(\w+)') { $Matches[1] } })
    Assert-True ($t6cCalls.Count -eq 1 -and $t6cCalls[0] -eq 'tick') "a frontierError from the tick must not trigger a fallback frontier call (calls: $($t6cCalls -join ','))"
    Assert-True ((@($tw6c.finalize.finalized) | ForEach-Object { $_.issue }) -contains 777 -and -not $tw6c.finalize.error) "the finalize result must survive a frontier failure (got $(($tw6c.finalize | ConvertTo-Json -Compress -Depth 4)))"
    Assert-True ("$($tw6c.frontierError)" -match 'after the finalize' -and $tw6c.decision -eq 'none' -and $tw6c.reason -match 'fail closed') "a frontierError must be recorded and wake nothing (got $($tw6c.decision): $($tw6c.reason); $($tw6c.frontierError))"
    Assert-True (@(Get-TriageRotateCalls).Count -eq $callsBefore6c) 'a frontier failure after a finalize must not rotate'
    # ticket 453: T6c is the first unreadable tick under arbiter-live, so it pages the arbiter's frontier at normal priority,
    # naming the tenant and the error. Case T6 below sees the same frontier still unreadable and must not page it again.
    Assert-True (@($t6c.conditions) -contains 'triage-frontier-unreadable:principal:test') 'an unreadable arbiter frontier must raise its tenant condition'
    Assert-True (@($t6c.newlyPaged | Where-Object { $_.key -eq 'triage-frontier-unreadable:principal:test' }).Count -eq 0 -and @(Get-KeyPageLines453 'triage-frontier-unreadable:principal:test').Count -eq $t6cPagesBefore453) 'the first unreadable arbiter frontier must show its condition and no Page (20-minute grace)'
    Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'triage-frontier-unreadable:principal:test: .*test.*after the finalize') 'the unreadable-frontier page must name the tenant and carry the error'
    Assert-True ((@(Get-AlertLines | Where-Object { ($_ | ConvertFrom-Json).kind -eq 'triage-finalize' }).Count) -ge 1 -and @(Get-AlertLines).Count -eq $alertsBefore6c + 1) 'the finalize audit line must survive a frontier failure'
  } finally {
    if ($oldNodePathT6a) { $env:FLEET_NODE_PATH = $oldNodePathT6a } else { Remove-Item Env:FLEET_NODE_PATH -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue

  # Case T6: an unreadable frontier wakes nothing and says so (fail closed).
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = "$testRoot\missing-fixture.json"
  $callsBefore6 = @(Get-TriageRotateCalls).Count
  # ticket 453 review: T6c saw the frontier unreadable 25 minutes ago (its first-seen time is moved back, as the minAge cases do), so
  # the same fault still standing now pages, once, at normal priority.
  $pagedT6453 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
  $pagedT6453.'triage-frontier-unreadable:principal:test'.firstSeen = (Get-Date).ToUniversalTime().AddMinutes(-25).ToString('o')
  Write-Utf8 "$testRoot\state\watchdog\paged.json" ($pagedT6453 | ConvertTo-Json -Depth 6)
  $t6PagesBefore453 = @(Get-KeyPageLines453 'triage-frontier-unreadable:principal:test').Count
  $t6 = Run-Watchdog
  $tw6 = @($t6.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ("$($tw6.frontierError)" -ne '' -and $tw6.decision -eq 'none' -and $tw6.reason -match 'fail closed') "an unreadable frontier must fail closed (got $($tw6.decision): $($tw6.reason); error=$($tw6.frontierError))"
  Assert-True (@(Get-TriageRotateCalls).Count -eq $callsBefore6) 'an unreadable frontier must not rotate'
  # ticket 453: the arbiter's frontier is still unreadable here, so its condition stands and pages once, after the 20-minute grace.
  Assert-True (@($t6.conditions) -contains 'triage-frontier-unreadable:principal:test') 'a still-unreadable arbiter frontier must keep its condition standing'
  $t6Pages453 = @(Get-KeyPageLines453 'triage-frontier-unreadable:principal:test')
  Assert-True ($t6Pages453.Count -eq $t6PagesBefore453 + 1 -and $t6Pages453[-1].priority -eq 'normal') 'an unreadable arbiter frontier still standing 20 minutes on must page once at normal priority'
  Assert-True ((Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'triage-frontier-unreadable:principal:test: .*test.*triage\.js') 'the arbiter condition must name the tenant and carry the triage error'
  Assert-True ("$($tw6.finalize.error)" -match 'did not complete') "the failed tick must be recorded as the finalize error (got $(($tw6.finalize | ConvertTo-Json -Compress -Depth 4)))"
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = $triageFixture

  # Case T6b (2026-09-17 QA, fleet #81 review #2): the triage frontier call is
  # bounded - previously unbounded and run BEFORE the PAUSE check below it, so a
  # wedged gh call inside triage.js stalled even a PAUSED tick. Reuses the
  # blocking node shim from the ticket 75-4 planner-boundedness case.
  Write-Utf8 "$testRoot\state\PAUSE" 'reason=test; setAt=now; until='
  Remove-Item "$testRoot\mock-bin\slow-node-calls.log" -ErrorAction SilentlyContinue
  $oldNodePathT6b = $env:FLEET_NODE_PATH
  $env:FLEET_NODE_PATH = "$testRoot\mock-bin\slow-node.cmd"
  try {
    $t6bStart = Get-Date
    $t6b = Run-Watchdog
    $t6bElapsed = ((Get-Date) - $t6bStart).TotalSeconds
    Assert-True ($t6bElapsed -lt 20) "a wedged triage call must not stall a paused tick (took $([int]$t6bElapsed)s)"
    $tw6b = @($t6b.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]
    Assert-True ("$($tw6b.frontierError)" -match 'timed out') "a timed-out triage call must be recorded as a frontier failure (got $($tw6b.frontierError))"
  } finally {
    if ($oldNodePathT6b) { $env:FLEET_NODE_PATH = $oldNodePathT6b } else { Remove-Item Env:FLEET_NODE_PATH -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\state\PAUSE" -ErrorAction SilentlyContinue

  # Case T7: state/flags/triage-wake-off disables the block entirely.
  Write-Utf8 "$testRoot\state\flags\triage-wake-off" 'x'
  $t7 = Run-Watchdog
  Assert-True (@($t7.triageWakes).Count -eq 0) 'the flag must disable the triage wake'
  Remove-Item "$testRoot\state\flags\triage-wake-off"
  Remove-Item "$testRoot\state\flags\arbiter-live"

  # Case T8 (ADR 0017): the arbiter wake is the triage wake's twin: `frontier --role arbiter`, behind
  # state/flags/arbiter-live, name ar-<tenant>, its own cooldown record and shadow file.
  $t8Issue = '{"number":620,"title":"T","url":"https://github.com/owner/repo/issues/620","body":"Body of the ticket\n\n## Premises\n\na.js: x @abcdef1","createdAt":"2026-09-02T00:00:00.000Z","labels":["triage-proposed"],"assignees":[],"comments":[{"id":"p620","url":"https://x/p620","author":"fleet-bot","body":"' + ($t5bProposal -replace "`n", '\n') + '","createdAt":"2026-09-10T00:00:00.000Z"}]}'
  Write-Utf8 $triageFixture ('[' + $t8Issue + ']')
  Write-Utf8 "$testRoot\state\triage\test.jsonl" ('{"schemaVersion":1,"kind":"proposed","tenant":"test","at":"2026-09-10T00:00:00.000Z","actor":"arbiter","issue":620,"bodyHash":"' + $t5bHash + '","commentUrl":"https://x/p620","model":"fable"}' + "`n")
  Remove-Item "$testRoot\state\watchdog\triage-wake-arbiter.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\triage-frontier-arbiter.json" -ErrorAction SilentlyContinue
  function Get-ArbiterRotateCalls { @(Get-RotateCalls | Where-Object { $_ -like 'ar-test|*' }) }
  Set-AgentsRows $seatRows
  Set-Heartbeat 'ar-test' 5

  # T8a: flag absent -> shadow: the frontier is recorded, nothing is rotated.
  $rotT8a = @(Get-ArbiterRotateCalls).Count
  $t8a = Run-Watchdog
  $aw8a = @($t8a.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($null -ne $aw8a -and $aw8a.decision -eq 'shadow') "without arbiter-live the arbiter wake must be shadow (got $($aw8a | ConvertTo-Json -Compress -Depth 5))"
  Assert-True ((@($aw8a.evidence) -join ' ') -match 'verdict #620') 'the shadow record must name the proposal awaiting a verdict'
  $shadow8 = Get-Content "$testRoot\state\watchdog\triage-frontier-arbiter.json" -Raw | ConvertFrom-Json
  Assert-True ($shadow8.live -eq $false -and @(@($shadow8.tenants)[0].eligible)[0].number -eq 620) 'the arbiter shadow file must carry the frontier'
  Assert-True (@(Get-ArbiterRotateCalls).Count -eq $rotT8a) 'shadow must not rotate the arbiter'

  # T8b: flag present, ar-test idle -> one wake through rotate.ps1 -Wake, one triage-wake alert, its own state file.
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  $alertsBefore8 = @(Get-AlertLines).Count
  $t8b = Run-Watchdog
  $aw8b = @($t8b.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($aw8b.decision -eq 'woken') "an idle arbiter with a frontier must be woken (got $($aw8b.decision): $($aw8b.reason); error=$($aw8b.frontierError); triage=$((@($t8b.triageWakes | Where-Object { $_.tenant -eq 'test' })[0]) | ConvertTo-Json -Compress -Depth 4))"
  Assert-True (@(Get-ArbiterRotateCalls) -contains 'ar-test|verdict #620') 'the arbiter wake must go through rotate.ps1 -Wake with the evidence'
  Assert-True (@(Get-AlertLines).Count -eq $alertsBefore8 + 1) 'every executed arbiter wake must write one alert audit line'
  Assert-True (Test-Path "$testRoot\state\watchdog\triage-wake-arbiter.json") 'the arbiter wake state must be recorded'
  Assert-True (-not (@(Get-RotateCalls) -contains 'pe-test|verdict #620')) 'no retired pe- seat is woken for a verdict'

  # T8c: the same evidence inside the cooldown -> no second wake.
  $t8c = Run-Watchdog
  $aw8c = @($t8c.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($aw8c.decision -eq 'cooldown') "identical evidence inside the cooldown must not wake the arbiter again (got $($aw8c.decision))"

  # T8d: the suspension flag empties the frontier: nothing to wake for, and the shadow file says it is suspended.
  Remove-Item "$testRoot\state\watchdog\triage-wake-arbiter.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\flags\arbiter-suspended-test" 'x'
  $t8d = Run-Watchdog
  $aw8d = @($t8d.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($aw8d.decision -eq 'none' -and $aw8d.reason -match 'suspended') "a suspended arbiter must not be woken (got $($aw8d.decision): $($aw8d.reason))"
  Assert-True (@((Get-Content "$testRoot\state\watchdog\triage-frontier-arbiter.json" -Raw | ConvertFrom-Json).tenants)[0].suspended -eq $true) 'the shadow file must say the arbiter is suspended'
  Remove-Item "$testRoot\state\flags\arbiter-suspended-test"

  # T8f (fleet #359): a failed arbiter wake is failed and pages wake-failed:ar-test.
  Remove-Item "$testRoot\state\watchdog\triage-wake-arbiter.json" -ErrorAction SilentlyContinue
  $env:MOCK_ROTATE_FAIL = '1'
  $t8f = Run-Watchdog
  Remove-Item Env:MOCK_ROTATE_FAIL
  $aw8f = @($t8f.arbiterWakes | Where-Object { $_.tenant -eq 'test' })[0]
  Assert-True ($aw8f.decision -eq 'failed' -and @($t8f.conditions) -contains 'wake-failed:ar-test') "a failed arbiter wake must be recorded as failed and raise wake-failed:ar-test (got $($aw8f.decision): $($aw8f.reason))"

  # T8e: the triage-wake-off rollback stops it too.
  Write-Utf8 "$testRoot\state\flags\triage-wake-off" 'x'
  $t8e = Run-Watchdog
  Assert-True (@($t8e.arbiterWakes).Count -eq 0) 'triage-wake-off must disable the arbiter wake'
  Remove-Item "$testRoot\state\flags\triage-wake-off"
  Remove-Item "$testRoot\state\flags\arbiter-live"
  Set-AgentsRows $seatRows
  Remove-Item Env:FLEET_TRIAGE_ISSUES_FIXTURE

  # ===== fleet #454: a blind tick and a stopped tick lose nothing =====
  # Three ticks in order. A reads no sessions (the daemon read fails). C stops on its second Wake: the rotate.ps1 mock ends
  # the watchdog process, so C runs as its own process. D is a good tick. A delivered Page must not be sent or filed again,
  # the lead woken in C must not be woken again, and the triage watermark is the delivered line's time.
  Write-Utf8 "$testRoot\state\flags\arbiter-live" 'x'
  Write-Utf8 "$testRoot\state\flags\sentinel-off" 'wake test'
  Remove-Item Env:FLEET_GITHUB_ISSUES_FIXTURE -ErrorAction SilentlyContinue
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = "$testRoot\triage-fixture.json"
  Write-Utf8 "$testRoot\triage-fixture.json" '[{"number":601,"title":"Unrouted","url":"https://github.com/owner/repo/issues/601","body":"Something is off.","createdAt":"2026-09-02T00:00:00.000Z","labels":[],"assignees":[],"comments":[]}]'
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"},{"name":"ar-test","role":"arbiter","parent":"dispatcher","tenant":"test"}]}'
  # A second tenant with its own lead, so the tick makes two frontier Wakes before the triage Wake: the stop lands inside the frontier loop.
  (Get-Content "$testRoot\tenants\test.json" -Raw).Replace('"name":"test"', '"name":"test2"') | Set-Content "$testRoot\tenants\test2.json" -Encoding UTF8
  $leadAt454 = (Get-Date).ToUniversalTime().AddHours(-2).ToString('o')
  Write-Utf8 "$testRoot\state\roster.json" ('{"sessions":[{"name":"pl-test","role":"project-lead","tenant":"test","status":"active","launchedAt":"' + $leadAt454 + '"},{"name":"pl-test2","role":"project-lead","tenant":"test2","status":"active","launchedAt":"' + $leadAt454 + '"}]}')
  $start454 = Get-EpochMs (Get-Date).AddHours(-2)
  $rows454 = '[' + $dispRow + ',{"id":"job-p","name":"pl-test","state":"working","status":"idle","pid":13,"startedAt":' + $start454 + '},{"id":"job-p2","name":"pl-test2","state":"working","status":"idle","pid":16,"startedAt":' + $start454 + '},{"id":"job-ar","name":"ar-test","state":"working","status":"idle","pid":14,"startedAt":' + $start454 + '},{"id":"job-ic-970","name":"ic-970","state":"working","status":"idle","pid":15,"startedAt":' + $start454 + '}]'
  Set-AgentsRows $rows454
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-p") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-p\state.json" '{"waitingFor":""}'
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-ic-970") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-ic-970\state.json" ('{"needs":"approve Read: a file","updatedAt":"' + (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o') + '"}')
  foreach ($n in 'dispatcher','pl-test','pl-test2','ar-test','ic-970') { Set-Heartbeat $n 5 }
  $deliveredAt454 = (Get-Date).ToUniversalTime().AddMinutes(-30).ToString('o')
  # fleet #454 (review 1, 3): the delivered entries of the families only the sentinel-check child decides (escalation, launch-retry,
  # human-wait) and double-actor, next to the Watchdog's own permission-wait entry. None of them has a condition in the child-only tick.
  $childKeys454 = @('escalation:ic-970:stray', 'launch-retry:ic-980', 'human-wait:pl-test', 'double-actor')
  $entry454 = '{"firstSeen":"' + $deliveredAt454 + '","lastSeen":"' + $deliveredAt454 + '","detail":"carried","deliveredAt":"' + $deliveredAt454 + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}'
  Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"permission-wait:ic-970:job-ic-970":{"firstSeen":"' + $deliveredAt454 + '","lastSeen":"' + $deliveredAt454 + '","detail":"ic-970 waits on a permission prompt","deliveredAt":"' + $deliveredAt454 + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null},' + (($childKeys454 | ForEach-Object { '"' + $_ + '":' + $entry454 }) -join ',') + '}')
  $savedNotified454 = if (Test-Path "$testRoot\state\watchdog\notified.json") { Get-Content "$testRoot\state\watchdog\notified.json" -Raw } else { $null }
  Write-Utf8 "$testRoot\state\watchdog\notified.json" ('{"ic-990:job-ic-990":"' + $deliveredAt454 + '"}')
  Remove-Item "$testRoot\state\watchdog\frontier-wake.json", "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  $resLine454 = New-ResolutionLine 15 'issue-50' 'escalated' 'implementing' 'pe-test' 'cory'
  $leadLine454 = (Get-Date).ToUniversalTime().AddMinutes(-20).ToString('o')
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ('{"at":"' + $leadLine454 + '","recordId":"test:issue-9","wake":"decision-needed","actor":"ic-9"}' + "`n" + '{"at":"' + $leadLine454 + '","recordId":"test2:issue-9","wake":"decision-needed","actor":"ic-9"}' + "`n" + $resLine454 + "`n")
  $escForIc970 = { @(Get-ChildItem "$testRoot\state\escalations" -Filter '*permission-wait.json' -ErrorAction SilentlyContinue | Where-Object { (Get-Content $_.FullName -Raw) -match '"name":"ic-970"' }).Count }
  $escBefore454 = & $escForIc970

  # A: only the sentinel-check child cannot read the sessions (fleet #454 review 1). The agents calls of this tick are, in order:
  # the Watchdog's first read, the child's read (the one failed here), and the Watchdog's live re-read after the check. The
  # Watchdog's own read is good, so the tick is live, and the child-decided families and double-actor must come through unchanged.
  Remove-Item "$testRoot\mock-bin\agents-calls.txt" -ErrorAction SilentlyContinue
  # This tick is live, so its Wakes would deliver the outbox lines C and D rely on: they are deferred here (rotate.ps1 says so, nothing is delivered).
  $env:MOCK_AGENTS_FAIL_AT = '2'
  $env:MOCK_ROTATE_DEFER = '1'
  $rA454 = Run-Watchdog
  Remove-Item Env:MOCK_AGENTS_FAIL_AT, Env:MOCK_ROTATE_DEFER
  Assert-True ($rA454.mode -eq 'live') 'a child-only read failure must leave the Watchdog'' own read good, so the tick is live'
  Assert-True ((Get-Content "$testRoot\state\sentinel\last-check.json" -Raw) -match 'daemonReadError') 'the sentinel-check child must report that it could not read the sessions'
  $pagedA454 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
  Assert-True ($null -ne $pagedA454.'permission-wait:ic-970:job-ic-970' -and "$($pagedA454.'permission-wait:ic-970:job-ic-970'.deliveredAt)" -eq $deliveredAt454) 'the Watchdog''s own entry must come through the tick unchanged'
  foreach ($k in $childKeys454) { Assert-True ($null -ne $pagedA454.PSObject.Properties[$k] -and "$($pagedA454.PSObject.Properties[$k].Value.deliveredAt)" -eq $deliveredAt454) "a tick whose sentinel-check child cannot read the sessions must carry $k forward unchanged" }
  $notifiedA454 = (Get-Content "$testRoot\state\watchdog\notified.json" -Raw) | ConvertFrom-Json
  Assert-True ($null -ne $notifiedA454.PSObject.Properties['ic-990:job-ic-990'] -and @($notifiedA454.PSObject.Properties).Count -eq 1) 'a tick whose sentinel-check child cannot read the sessions must leave notified.json as it was'

  # C: the tick stops on its second Wake (the lead from its outbox line, then the arbiter). The lead's Wake must be on disk first.
  Remove-Item "$testRoot\rotate-calls.txt" -ErrorAction SilentlyContinue
  $env:MOCK_ROTATE_EXIT_AT = '2'
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$testRoot\bin\watchdog.ps1" -NoToast | Out-Null
  $codeC454 = $LASTEXITCODE
  Remove-Item Env:MOCK_ROTATE_EXIT_AT
  $callsC454 = @(Get-RotateCalls)
  $leadsC454 = @($callsC454 | ForEach-Object { ($_ -split '\|')[0] })
  Assert-True ($codeC454 -eq 3 -and $callsC454.Count -eq 2 -and (($leadsC454 | Sort-Object) -join ',') -eq 'pl-test,pl-test2') "the tick must stop on its second frontier Wake, after the first (exit $codeC454; calls: $($callsC454 -join ' / '))"
  Assert-True (Test-Path "$testRoot\state\watchdog\frontier-wake.json") 'the first Wake must be recorded before the tick stops'

  # D: a good tick. The lead is not woken again, the arbiter is woken, the delivered Page is neither sent nor filed again.
  # The launch-retry carried through A (ic-980) comes back as a storm on this good tick: its condition is present, so it is not new.
  Set-AgentsRows ($rows454.TrimEnd(']') + ',{"id":"job-ic-980-1","name":"ic-980","state":"failed","pid":null,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-2)) + '},{"id":"job-ic-980-2","name":"ic-980","state":"failed","pid":null,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-2).AddMinutes(5)) + '}]')
  $pages980Before = @(Get-Content "$testRoot\state\pages\pages.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_ -match '"key":"launch-retry:ic-980"' }).Count
  $callsBeforeD454 = @(Get-RotateCalls).Count
  $pagesBeforeD454 = @(Get-Content "$testRoot\state\pages\pages.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_ -match 'permission-wait:ic-970' }).Count
  $rD454 = Run-Watchdog
  Assert-True (@($rD454.conditions) -contains 'launch-retry:ic-980') 'the storm must raise its condition on the good tick'
  Assert-True (@(Get-PagedKeys $rD454.newlyPaged) -notcontains 'launch-retry:ic-980') 'a launch-retry carried through a blind tick must not page again when its storm returns'
  Assert-True (@(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match '"key":"launch-retry:ic-980"' }).Count -eq $pages980Before) 'no second Page line for the carried launch-retry'
  $callsD454 = @(@(Get-RotateCalls) | Select-Object -Skip $callsBeforeD454)
  Assert-True (@($callsD454 | Where-Object { $_ -like "$($leadsC454[0])|*" }).Count -eq 0) 'the lead whose Wake landed before the stop must not be woken again'
  Assert-True (@($callsD454 | Where-Object { $_ -like "$($leadsC454[1])|*" }).Count -eq 1) 'the lead whose Wake did not land must be woken'
  Assert-True (@($callsD454 | Where-Object { $_ -like 'ar-test|*' }).Count -eq 1) 'the arbiter whose Wake did not land must be woken'
  $twm454 = (Get-Content "$testRoot\state\watchdog\triage-wake.json" -Raw | ConvertFrom-Json).tenants.test.outboxConsumedThrough
  Assert-True ([DateTimeOffset]::Parse("$twm454").UtcTicks -eq [DateTimeOffset]::Parse("$(($resLine454 | ConvertFrom-Json).at)").UtcTicks) "the triage watermark must be the delivered line's time (got $twm454)"
  Assert-True (@(Get-PagedKeys $rD454.newlyPaged) -notcontains 'permission-wait:ic-970:job-ic-970') 'a delivered Page must not be sent again after a blind tick'
  Assert-True (@(Get-Content "$testRoot\state\pages\pages.jsonl" | Where-Object { $_ -match 'permission-wait:ic-970' }).Count -eq $pagesBeforeD454) 'no second Page line for the delivered condition'
  Assert-True ((& $escForIc970) -eq $escBefore454) 'the escalation for the delivered condition must not be filed twice'

  Remove-Item "$testRoot\state\watch\wake-outbox.jsonl", "$testRoot\state\flags\arbiter-live", "$testRoot\state\watchdog\paged.json", "$testRoot\state\watchdog\frontier-wake.json", "$testRoot\state\watchdog\triage-wake.json" -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force "$testRoot\profile\.claude\jobs\job-ic-970", "$testRoot\state\heartbeats\ic-970.json", "$testRoot\tenants\test2.json", "$testRoot\state\heartbeats\pl-test2.json" -ErrorAction SilentlyContinue
  Remove-Item Env:FLEET_TRIAGE_ISSUES_FIXTURE -ErrorAction SilentlyContinue
  if ($null -ne $savedNotified454) { Write-Utf8 "$testRoot\state\watchdog\notified.json" $savedNotified454 } else { Remove-Item "$testRoot\state\watchdog\notified.json" -ErrorAction SilentlyContinue }
  Write-Utf8 "$testRoot\state\skip\test.json" '{"issues":{},"prs":{}}'   # the storm's Hold for ic-980 is not kept
  Remove-Item "$testRoot\mock-bin\agents-calls.txt" -ErrorAction SilentlyContinue
  # ticket 453 review: the #454 cases above leave planner-failed entries for test and test2 (their planner calls fail on this host).
  Remove-Item "$testRoot\state\watchdog\planner-failed.json" -ErrorAction SilentlyContinue
  Set-AgentsRows $healthyRows

  # ===== Ticket 77 (ADR 0012): conditions page through the door, by priority =====
  # Reuses the local-HttpListener mock-Pushover pattern from tests/page.tests.ps1
  # (a separate background job standing in for Pushover, since it must block on
  # GetContext() while this script posts to it).
  function Start-MockPushover {
    param([string]$LogPath, [int]$Count = 10)
    $port = Get-Random -Minimum 20000 -Maximum 40000
    $prefix = "http://127.0.0.1:$port/"
    $job = Start-Job -ScriptBlock {
      param($Prefix, $LogPath, $RequestCount)
      $listener = New-Object System.Net.HttpListener
      $listener.Prefixes.Add($Prefix)
      $listener.Start()
      for ($i = 0; $i -lt $RequestCount; $i++) {
        $context = $listener.GetContext()
        $reader = New-Object IO.StreamReader($context.Request.InputStream, $context.Request.ContentEncoding)
        $body = $reader.ReadToEnd()
        $reader.Close()
        Add-Content -Path $LogPath -Value $body
        $buffer = [Text.Encoding]::UTF8.GetBytes('{"status":1,"request":"test"}')
        $context.Response.ContentLength64 = $buffer.Length
        $context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
        $context.Response.OutputStream.Close()
      }
      $listener.Stop()
    } -ArgumentList $prefix, $LogPath, $Count
    Start-Sleep -Milliseconds 400
    return [pscustomobject]@{ Job = $job; Prefix = $prefix }
  }
  function Get-PostedBodies { param([string]$LogPath) if (Test-Path $LogPath) { @(Get-Content $LogPath | Where-Object { $_ }) } else { @() } }
  function ConvertFrom-FormBody {
    param([string]$Body)
    $result = @{}
    foreach ($pair in ($Body -split '&')) {
      if (-not $pair) { continue }
      $parts = $pair -split '=', 2
      $key = [Uri]::UnescapeDataString($parts[0])
      $value = if ($parts.Count -gt 1) { [Uri]::UnescapeDataString($parts[1]) } else { '' }
      $result[$key] = $value
    }
    return $result
  }

  # Clean baseline: static roster back to dispatcher/sentinel/pl-test, live roster
  # carries one active IC (ic-950) so it is expected and never read as a stray.
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-950","role":"ic","tenant":"test","parent":"pl-test","issue":950,"status":"active"}]}'
  Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\heartbeats\sentinel.json" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\flags\sentinel-off" 'page test'
  foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 5 }
  Set-AgentsRows $noSentinelRows
  $null = Run-Watchdog   # settle the reset before asserting on a clean baseline
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

  # ticket 453: the T-series and Arbiter ticks above keep pl-test idle after the GitHub fixture is removed, so their planner
  # call fails on this host and stands as planner-failed. Clear it before any Pushover post is counted below.
  Remove-Item "$testRoot\state\watchdog\planner-failed.json" -ErrorAction SilentlyContinue
  $pushLog = Join-Path $testRoot 'pushover-requests.log'
  [IO.File]::WriteAllText($pushLog, '')
  $pushMock = Start-MockPushover -LogPath $pushLog -Count 10
  $oldPushoverUrl77 = $env:FLEET_PUSHOVER_URL
  $env:FLEET_PUSHOVER_URL = $pushMock.Prefix
  [IO.Directory]::CreateDirectory("$testRoot\state\pages") | Out-Null
  Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-77","user":"usr-77"}'

  try {
    # Fixture: ic-950 has waited 10 minutes on a permission prompt (default threshold 5 min).
    [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-ic-950") | Out-Null
    Write-Utf8 "$testRoot\profile\.claude\jobs\job-ic-950\state.json" ('{"needs":"approve Read: something","updatedAt":"' + (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o') + '"}')
    $pwRow = '{"id":"job-ic-950","name":"ic-950","state":"working","status":"idle","pid":88,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-1)) + '}'
    $jobStatePath77 = "$testRoot\profile\.claude\jobs\job-ic-950\state.json"
    # ic-950's daemon row stays present for the whole section: dropping it would
    # also raise (and page) ic-vanished, contaminating the POST counts below. Only
    # its job-state `needs` field toggles between stuck and answered.
    Set-AgentsRows ($noSentinelRows.TrimEnd(']') + ',' + $pwRow + ']')

    # Case PG1 (red-tell): a permission-wait condition pages once through Send-FleetPage
    # at high priority (Pushover priority 1).
    $pg1 = Run-Watchdog
    Assert-True ((Get-PagedKeys $pg1.newlyPaged) -contains 'permission-wait:ic-950:job-ic-950') 'a stuck permission prompt must page'
    $pg1Entry = @($pg1.newlyPaged | Where-Object { $_.key -eq 'permission-wait:ic-950:job-ic-950' })[0]
    Assert-True ($pg1Entry.priority -eq 'high') 'permission-wait must resolve to high priority'
    $pgBodies1 = @(Get-PostedBodies $pushLog)
    Assert-True ($pgBodies1.Count -eq 1) 'exactly one page must reach Pushover'
    $pgForm1 = ConvertFrom-FormBody $pgBodies1[0]
    Assert-True ($pgForm1.priority -eq '1') 'high must map to Pushover priority 1'

    # Case PG2: the same standing condition pages nothing on a second tick.
    $pg2 = Run-Watchdog
    Assert-True (@($pg2.newlyPaged).Count -eq 0) 'a standing permission-wait must not page again'
    Assert-True (@(Get-PostedBodies $pushLog).Count -eq 1) 'a standing permission-wait must post nothing new'

    # Case PG3: the prompt is answered (condition clears), then a new one appears - pages once more.
    Write-Utf8 $jobStatePath77 ('{"needs":"","updatedAt":"' + (Get-Date).ToUniversalTime().ToString('o') + '"}')
    $null = Run-Watchdog   # settle: the condition clears; no page for clearing
    Write-Utf8 $jobStatePath77 ('{"needs":"approve Read: something","updatedAt":"' + (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o') + '"}')
    $pg3 = Run-Watchdog
    Assert-True ((Get-PagedKeys $pg3.newlyPaged) -contains 'permission-wait:ic-950:job-ic-950') 'a cleared-then-returned condition must page again'
    Assert-True (@(Get-PostedBodies $pushLog).Count -eq 2) 'the second sighting must post again'

    # Case PG4 (2026-09-17 QA hardened): a dispatcher respawn (a fault the fleet
    # healed by itself) produces zero POSTs, zero pages.jsonl lines, and is
    # recorded log-only (one escalation file, one `notified` entry). The old
    # (ticket-76-removed) code toasted a respawned dispatcher directly, outside
    # Send-FleetPage - -NoToast on THIS test's Run-Watchdog call would not have
    # caught that, since it only suppresses Send-FleetPage's own toast; this case
    # is the control the review asked for that a reintroduced bare toast call
    # would actually surface (verified by hand: temporarily restoring the old
    # `Send-FleetToast` call here pops a real toast when this case runs).
    # The permission-wait condition is left standing (already paged, deduped) so
    # the whole delta below is attributable to the respawn alone.
    $postsBeforeRespawn = @(Get-PostedBodies $pushLog).Count
    $pagesLinesBeforeRespawn = @(Get-Content "$testRoot\state\pages\pages.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_ }).Count
    $escFilesBeforeRespawn = @(Get-EscalationFiles '*-supervisor-dispatcher-respawned.json').Count
    $stoppedDisp77 = $dispRow.Replace('"state":"working"', '"state":"stopped"')
    Set-AgentsRows "[$stoppedDisp77,$plRow,$pwRow]"
    $pg4 = Run-Watchdog
    Assert-True (@($pg4.proposed.respawned | Where-Object { $_.name -eq 'dispatcher' }).Count -eq 1) 'the check must respawn the stopped dispatcher'
    Assert-True (@(Get-PostedBodies $pushLog).Count -eq $postsBeforeRespawn) 'a dispatcher respawn must produce zero POSTs'
    Assert-True (@(Get-Content "$testRoot\state\pages\pages.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_ }).Count -eq $pagesLinesBeforeRespawn) 'a dispatcher respawn must add no Send-FleetPage audit line to pages.jsonl'
    Assert-True (@($pg4.notified | Where-Object { $_.name -eq 'dispatcher' -and $_.kind -eq 'respawned' -and $_.toastDelivered -eq $null }).Count -eq 1) 'a healed respawn is recorded log-only, never toasted'
    Assert-True (@(Get-EscalationFiles '*-supervisor-dispatcher-respawned.json').Count -eq $escFilesBeforeRespawn + 1) 'a healed respawn leaves exactly one new escalation file, the log-only record'
  } finally {
    if ($pushMock -and $pushMock.Job) { Stop-Job $pushMock.Job -ErrorAction SilentlyContinue; Remove-Job $pushMock.Job -Force -ErrorAction SilentlyContinue }
    if ($oldPushoverUrl77) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrl77 } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Set-AgentsRows $noSentinelRows
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'   # drop ic-950 so it never reads as ic-vanished later
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # ===== 2026-09-17 QA (fleet #77 review BLOCKER): a page is not "paged" (and so =====
  # ===== exempt from re-attempt) until Send-FleetPage confirms delivery =====
  $oldPushoverUrlDr = $env:FLEET_PUSHOVER_URL
  $retryPushLog = Join-Path $testRoot 'pushover-retry.log'
  [IO.File]::WriteAllText($retryPushLog, '')
  # Back to shadow (sentinel expected again) for a plain, mode-independent
  # sentinel-stale condition to retry against; paging fires in shadow too
  # (never gated on mode), and restored to live at the end of this block.
  Remove-Item "$testRoot\state\flags\sentinel-off" -ErrorAction SilentlyContinue
  try {
    Set-Heartbeat 'sentinel' 90

    # Case DR1 (red-tell): a dead port (nothing listening) on tick 1 -> attempted
    # (the first sighting always reports), not delivered, attempts=1.
    $deadPort = Get-Random -Minimum 20000 -Maximum 40000
    $env:FLEET_PUSHOVER_URL = "http://127.0.0.1:$deadPort/"
    Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-dr","user":"usr-dr"}'
    $dr1 = Run-Watchdog
    Assert-True ((Get-PagedKeys $dr1.newlyPaged) -contains 'sentinel-stale') 'a first attempt, even a failed one, must report as newly paged'
    $pagedDr1 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($null -eq $pagedDr1.'sentinel-stale'.deliveredAt -and $pagedDr1.'sentinel-stale'.attempts -eq 1) 'a connection-refused attempt must not be marked delivered, and must count'

    # Case DR2: the listener comes up -> tick 2 delivers, exactly one real POST.
    $drMock = Start-MockPushover -LogPath $retryPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $drMock.Prefix
    $dr2 = Run-Watchdog
    $pagedDr2 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($null -ne $pagedDr2.'sentinel-stale'.deliveredAt) 'a successful retry must set deliveredAt'
    Assert-True (@(Get-PostedBodies $retryPushLog).Count -eq 1) 'exactly one real POST must reach Pushover once it answers'
    Stop-Job $drMock.Job -ErrorAction SilentlyContinue; Remove-Job $drMock.Job -Force -ErrorAction SilentlyContinue

    # Case DR3: standing, already delivered -> tick 3 attempts and posts nothing more.
    $postsBeforeDr3 = @(Get-PostedBodies $retryPushLog).Count
    $dr3 = Run-Watchdog
    Assert-True (@($dr3.newlyPaged).Count -eq 0) 'a delivered condition must not attempt again'
    Assert-True (@(Get-PostedBodies $retryPushLog).Count -eq $postsBeforeDr3) 'a delivered condition must post nothing more'
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

    # Case DR4: unconfigured on ticks 1-2 (never counts as an attempt, never
    # blocks a retry), then configured on tick 3 -> exactly one POST, on tick 3.
    Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
    Set-Heartbeat 'sentinel' 90
    $dr4a = Run-Watchdog
    Assert-True ((Get-PagedKeys $dr4a.newlyPaged) -contains 'sentinel-stale') 'a first sighting must report even while unconfigured'
    $dr4b = Run-Watchdog
    Assert-True (@($dr4b.newlyPaged).Count -eq 0) 'a standing unconfigured retry must not report again'
    $drMock2 = Start-MockPushover -LogPath $retryPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $drMock2.Prefix
    Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-dr2","user":"usr-dr2"}'
    $postsBeforeDr4c = @(Get-PostedBodies $retryPushLog).Count
    $dr4c = Run-Watchdog
    Assert-True (@(Get-PostedBodies $retryPushLog).Count -eq $postsBeforeDr4c + 1) 'the tick after credentials appear must deliver, with exactly one POST'
    Stop-Job $drMock2.Job -ErrorAction SilentlyContinue; Remove-Job $drMock2.Job -Force -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

    # Case DR5: three real failed attempts -> gaveUpAt is set and a fourth tick,
    # still inside pages.retryAfterMinutes, attempts and posts nothing more.
    Set-Heartbeat 'sentinel' 90
    Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-giveup","user":"usr-giveup"}'
    $refusedPortGiveUp = Get-Random -Minimum 20000 -Maximum 40000
    $env:FLEET_PUSHOVER_URL = "http://127.0.0.1:$refusedPortGiveUp/"
    $null = Run-Watchdog; $null = Run-Watchdog; $null = Run-Watchdog
    $pagedGiveUp = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($pagedGiveUp.'sentinel-stale'.attempts -eq 3 -and $null -ne $pagedGiveUp.'sentinel-stale'.gaveUpAt) 'three failed attempts must give up'
    $dr5d = Run-Watchdog
    Assert-True (@($dr5d.newlyPaged).Count -eq 0) 'a given-up condition must not attempt a fourth time within retryAfterMinutes'

    # Case DR6 (2026-09-18 QA, fleet #77 review 2 MAJOR, red-tell): gaveUpAt used
    # to be permanent until the condition cleared - a wrong token meant silence
    # forever even once fixed. 61 minutes after giving up (past the default
    # 60-minute pages.retryAfterMinutes), the next tick gets one more real
    # attempt.
    $drMock6 = Start-MockPushover -LogPath $retryPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $drMock6.Prefix
    $giveUpAt61 = (Get-Date).ToUniversalTime().AddMinutes(-61).ToString('o')
    $pagedGiveUp.'sentinel-stale'.gaveUpAt = $giveUpAt61
    ($pagedGiveUp | ConvertTo-Json -Depth 8 -Compress) | Set-Content "$testRoot\state\watchdog\paged.json" -Encoding UTF8
    $postsBeforeDr6 = @(Get-PostedBodies $retryPushLog).Count
    $dr6 = Run-Watchdog
    Assert-True (@(Get-PostedBodies $retryPushLog).Count -eq $postsBeforeDr6 + 1) 'a given-up condition must retry once retryAfterMinutes has passed'
    $pagedDr6 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($null -ne $pagedDr6.'sentinel-stale'.deliveredAt -and $null -eq $pagedDr6.'sentinel-stale'.gaveUpAt) 'a successful retry after the window must clear gaveUpAt and set deliveredAt'
    Stop-Job $drMock6.Job -ErrorAction SilentlyContinue; Remove-Job $drMock6.Job -Force -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

    # Case DR7: give up again, then touch pushover.json (Cory fixed the token) -
    # the very next tick retries immediately, without waiting out retryAfterMinutes.
    Set-Heartbeat 'sentinel' 90
    $env:FLEET_PUSHOVER_URL = "http://127.0.0.1:$refusedPortGiveUp/"
    $null = Run-Watchdog; $null = Run-Watchdog; $null = Run-Watchdog
    $pagedGiveUp2 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($null -ne $pagedGiveUp2.'sentinel-stale'.gaveUpAt) 'three failed attempts must give up (again, for this case)'
    Start-Sleep -Milliseconds 50   # ensure the touched mtime is measurably later
    Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-fixed","user":"usr-fixed"}'
    $drMock7 = Start-MockPushover -LogPath $retryPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $drMock7.Prefix
    $postsBeforeDr7 = @(Get-PostedBodies $retryPushLog).Count
    $dr7 = Run-Watchdog
    Assert-True (@(Get-PostedBodies $retryPushLog).Count -eq $postsBeforeDr7 + 1) 'touching pushover.json after a give-up must retry immediately, not wait out retryAfterMinutes'
    Stop-Job $drMock7.Job -ErrorAction SilentlyContinue; Remove-Job $drMock7.Job -Force -ErrorAction SilentlyContinue
  } finally {
    if ($drMock -and $drMock.Job) { Stop-Job $drMock.Job -ErrorAction SilentlyContinue; Remove-Job $drMock.Job -Force -ErrorAction SilentlyContinue }
    if ($drMock2 -and $drMock2.Job) { Stop-Job $drMock2.Job -ErrorAction SilentlyContinue; Remove-Job $drMock2.Job -Force -ErrorAction SilentlyContinue }
    if ($drMock6 -and $drMock6.Job) { Stop-Job $drMock6.Job -ErrorAction SilentlyContinue; Remove-Job $drMock6.Job -Force -ErrorAction SilentlyContinue }
    if ($drMock7 -and $drMock7.Job) { Stop-Job $drMock7.Job -ErrorAction SilentlyContinue; Remove-Job $drMock7.Job -Force -ErrorAction SilentlyContinue }
    if ($oldPushoverUrlDr) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrlDr } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Write-Utf8 "$testRoot\state\flags\sentinel-off" 'restored after the delivery-retry block'
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\heartbeats\sentinel.json" -ErrorAction SilentlyContinue
  foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 5 }
  $null = Run-Watchdog

  # ===== 2026-09-17 QA (fleet #77 review #5): a configured pages block is honoured: =====
  # ===== a per-kind priority override, and fleetDeadRepeatMinutes governing the =====
  # ===== repeat clock, not the 120-minute default =====
  $oldPushoverUrlCfg = $env:FLEET_PUSHOVER_URL
  $cfgPushLog = Join-Path $testRoot 'pushover-cfg.log'
  [IO.File]::WriteAllText($cfgPushLog, '')
  $cfgMock = $null
  Remove-Item "$testRoot\state\flags\sentinel-off" -ErrorAction SilentlyContinue   # shadow: sentinel expected again
  try {
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"priority":{"sentinel-stale":"high"},"defaultPriority":"normal","fleetDeadRepeatMinutes":10}}'
    Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-cfg","user":"usr-cfg"}'
    $cfgMock = Start-MockPushover -LogPath $cfgPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $cfgMock.Prefix
    Set-Heartbeat 'sentinel' 90
    $cfg1 = Run-Watchdog
    $cfgEntry = @($cfg1.newlyPaged | Where-Object { $_.key -eq 'sentinel-stale' })[0]
    Assert-True ($null -ne $cfgEntry -and $cfgEntry.priority -eq 'high') "a configured pages.priority override must be honoured (got $($cfgEntry.priority))"
    Stop-Job $cfgMock.Job -ErrorAction SilentlyContinue; Remove-Job $cfgMock.Job -Force -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\heartbeats\sentinel.json" -ErrorAction SilentlyContinue
    Write-Utf8 "$testRoot\state\flags\sentinel-off" 'restored for the fleet-dead half of this case'

    # A fleet-dead delivered 11 minutes ago is due under the configured 10-minute
    # window (the hardcoded 120-minute default would not have fired here).
    $cfgMock = Start-MockPushover -LogPath $cfgPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $cfgMock.Prefix
    $deliveredAt11 = (Get-Date).ToUniversalTime().AddMinutes(-11).ToString('o')
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $deliveredAt11 + '","lastSeen":"' + $deliveredAt11 + '","detail":"stale","deliveredAt":"' + $deliveredAt11 + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}}')
    foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 90 }
    Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-951":{"tenant":"test","issue":951,"state":"implementing"}}}'
    $cfg2 = Run-Watchdog
    Assert-True ($null -ne $cfg2.repeatPaged -and $cfg2.repeatPaged.key -eq 'fleet-dead') "an 11-minute-old delivery must repeat under a configured 10-minute window (got $($cfg2.repeatPaged | ConvertTo-Json -Compress))"
  } finally {
    if ($cfgMock -and $cfgMock.Job) { Stop-Job $cfgMock.Job -ErrorAction SilentlyContinue; Remove-Job $cfgMock.Job -Force -ErrorAction SilentlyContinue }
    if ($oldPushoverUrlCfg) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrlCfg } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue
  foreach ($n in 'dispatcher', 'sentinel', 'pl-test') { Set-Heartbeat $n 5 }
  $null = Run-Watchdog

  # ===== 2026-09-17 QA (fleet #77 review #6): a condition's escalation file path =====
  # ===== becomes its `url`, and that url reaches the actual Pushover POST =====
  $oldPushoverUrlLink = $env:FLEET_PUSHOVER_URL
  $urlPushLog = Join-Path $testRoot 'pushover-url.log'
  [IO.File]::WriteAllText($urlPushLog, '')
  $urlMock = $null
  try {
    Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-url","user":"usr-url"}'
    $urlMock = Start-MockPushover -LogPath $urlPushLog -Count 5
    $env:FLEET_PUSHOVER_URL = $urlMock.Prefix
    $strayRowUrl = '{"id":"job-url-stray","name":"ic-888","state":"working","status":"idle","pid":88,"startedAt":' + (Get-EpochMs $oldStart) + '}'
    Set-AgentsRows "[$dispRow,$plRow,$strayRowUrl]"
    $null = Run-Watchdog
    $urlEntry = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw | ConvertFrom-Json).'escalation:ic-888:stray'
    Assert-True ($null -ne $urlEntry.url -and (Test-Path $urlEntry.url)) 'an escalation condition''s url must be its escalation file path'
    $urlBodies = @(Get-PostedBodies $urlPushLog)
    Assert-True ($urlBodies.Count -eq 1) 'exactly one POST for the stray condition'
    $urlForm = ConvertFrom-FormBody $urlBodies[0]
    Assert-True ($urlForm.url -eq $urlEntry.url) 'the escalation file path must reach the actual Pushover POST'
  } finally {
    if ($urlMock -and $urlMock.Job) { Stop-Job $urlMock.Job -ErrorAction SilentlyContinue; Remove-Job $urlMock.Job -Force -ErrorAction SilentlyContinue }
    if ($oldPushoverUrlLink) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrlLink } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Set-AgentsRows $noSentinelRows
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # ===== Ticket 78 (ADR 0012): fleet-dead repeats once, two hours on (#197: at high, priority from config) =====
  Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watch\wake-outbox.jsonl" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-901":{"tenant":"test","issue":901,"state":"implementing"}}}'
  foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 90 }   # stale past the default 45-min threshold

  # 2026-09-17 QA (fleet #78 review): this is a TEST-script-local constant matching
  # the real default (config/cycle.json is absent in this fixture) - the watchdog's
  # own $fleetDeadRepeatMinutes lives in its own process and was never in scope
  # here, so interpolating it below silently printed an empty string.
  $fleetDeadRepeatMinutes = 120
  $pushLog78 = Join-Path $testRoot 'pushover-requests-78.log'
  [IO.File]::WriteAllText($pushLog78, '')
  $pushMock78 = Start-MockPushover -LogPath $pushLog78 -Count 20
  $oldPushoverUrl78 = $env:FLEET_PUSHOVER_URL
  $env:FLEET_PUSHOVER_URL = $pushMock78.Prefix
  Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-78","user":"usr-78"}'

  try {
    # Case RP0 (#197): with no config at all, the FIRST fleet-dead page is written
    # at high (the Watchdog's built-in default), which Pushover receives as 1.
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    $rp0 = Run-Watchdog
    $rp0Entry = @($rp0.newlyPaged | Where-Object { $_.key -eq 'fleet-dead' })[0]
    Assert-True ($null -ne $rp0Entry -and $rp0Entry.priority -eq 'high') "the first fleet-dead page must be high by the built-in default (got $($rp0Entry.priority))"
    $rp0Dead = @(Get-PostedBodies $pushLog78 | Where-Object { (ConvertFrom-FormBody $_).message -like 'every*static*heartbeat*stale*' })
    Assert-True ($rp0Dead.Count -eq 1 -and (ConvertFrom-FormBody $rp0Dead[0]).priority -eq '1') "the first fleet-dead page must reach Pushover once, at priority 1 (high); got $($rp0Dead.Count) fleet-dead post(s)"
    Assert-True ($null -eq $rp0.repeatPaged) 'the tick that delivers the first fleet-dead page must not also send its repeat'
    [IO.File]::WriteAllText($pushLog78, '')

    # Case RP1 (red-tell): a fixture paged.json with fleet-dead first paged 121
    # minutes ago pages once more, at high by default (#197: the repeat priority is
    # config, pages.fleetDeadRepeatPriority, no longer a hard-coded emergency), and
    # repeatedAt is recorded.
    $firstPagedAt121 = (Get-Date).ToUniversalTime().AddMinutes(-121).ToString('o')
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $firstPagedAt121 + '","lastSeen":"' + $firstPagedAt121 + '","detail":"stale"}}')
    $rp1 = Run-Watchdog
    Assert-True (@($rp1.conditions) -contains 'fleet-dead') 'fleet-dead must still be the active condition'
    Assert-True ($null -ne $rp1.repeatPaged -and $rp1.repeatPaged.key -eq 'fleet-dead' -and $rp1.repeatPaged.priority -eq 'high') "a fleet-dead standing over $fleetDeadRepeatMinutes min must repeat-page at high by default (got $($rp1.repeatPaged | ConvertTo-Json -Compress))"
    $rpBodies = @(Get-PostedBodies $pushLog78)
    Assert-True ($rpBodies.Count -eq 1) 'exactly one repeat page must reach Pushover'
    $rpForm = ConvertFrom-FormBody $rpBodies[0]
    Assert-True ($rpForm.priority -eq '1') 'the default repeat must map to Pushover priority 1 (high)'
    $pagedAfterRp1 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($null -ne $pagedAfterRp1.'fleet-dead'.repeatedAt -and "$($pagedAfterRp1.'fleet-dead'.repeatedAt)" -ne '') 'repeatedAt must be recorded after the repeat page'

    # Case RP2: the next tick, still standing, repeats nothing (no third page).
    $rp2 = Run-Watchdog
    Assert-True ($null -eq $rp2.repeatPaged) 'a fleet-dead that already repeated must not repeat again'
    Assert-True (@(Get-PostedBodies $pushLog78).Count -eq 1) 'no third page may reach Pushover'

    # Case RP3: at 119 minutes (never yet repeated), no repeat page.
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($pushLog78, '')
    $firstPagedAt119 = (Get-Date).ToUniversalTime().AddMinutes(-119).ToString('o')
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $firstPagedAt119 + '","lastSeen":"' + $firstPagedAt119 + '","detail":"stale"}}')
    $rp3 = Run-Watchdog
    Assert-True ($null -eq $rp3.repeatPaged) 'a fleet-dead standing under the repeat threshold must not repeat-page'
    Assert-True (@(Get-PostedBodies $pushLog78).Count -eq 0) 'no repeat page at 119 minutes'

    # Case RP4: only fleet-dead repeats - a permission-wait standing 300 minutes never does.
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($pushLog78, '')
    foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 5 }   # heal staleness so only permission-wait remains
    [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-ic-960") | Out-Null
    Write-Utf8 "$testRoot\profile\.claude\jobs\job-ic-960\state.json" ('{"needs":"approve Read: something","updatedAt":"' + (Get-Date).ToUniversalTime().AddMinutes(-15).ToString('o') + '"}')
    $pwRow78 = '{"id":"job-ic-960","name":"ic-960","state":"working","status":"idle","pid":89,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-1)) + '}'
    Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-960","role":"ic","tenant":"test","parent":"pl-test","issue":960,"status":"active"}]}'
    Set-AgentsRows ($noSentinelRows.TrimEnd(']') + ',' + $pwRow78 + ']')
    $oldPwAt = (Get-Date).ToUniversalTime().AddMinutes(-300).ToString('o')
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"permission-wait:ic-960:job-ic-960":{"firstSeen":"' + $oldPwAt + '","lastSeen":"' + $oldPwAt + '","detail":"stuck"}}')
    $rp4 = Run-Watchdog
    Assert-True ($null -eq $rp4.repeatPaged) 'only fleet-dead repeats; a 300-minute permission-wait must not'
    Assert-True (@(Get-PostedBodies $pushLog78).Count -eq 0) 'an old standing permission-wait must not post a repeat'

    # Case RP5 (fleet #78 review #7, red-tell): an unparseable deliveredAt must
    # fail toward repeating NOW rather than silently losing the one repeat the
    # ADR grants.
    Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
    Set-AgentsRows $noSentinelRows
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($pushLog78, '')
    Write-Utf8 "$testRoot\state\work\active.json" '{"schemaVersion":1,"records":{"test-952":{"tenant":"test","issue":952,"state":"implementing"}}}'
    foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 90 }
    Write-Utf8 "$testRoot\state\watchdog\paged.json" '{"fleet-dead":{"firstSeen":"garbage","lastSeen":"garbage","detail":"stale","deliveredAt":"garbage","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}}'
    $rp5 = Run-Watchdog
    Assert-True ($null -ne $rp5.repeatPaged -and $rp5.repeatPaged.key -eq 'fleet-dead') 'an unparseable deliveredAt must repeat now, not lose the repeat silently'

    # Case RP6: a future-dated deliveredAt (clock skew) must also repeat now.
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($pushLog78, '')
    $futureAt = (Get-Date).ToUniversalTime().AddHours(1).ToString('o')
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $futureAt + '","lastSeen":"' + $futureAt + '","detail":"stale","deliveredAt":"' + $futureAt + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}}')
    $rp6 = Run-Watchdog
    Assert-True ($null -ne $rp6.repeatPaged -and $rp6.repeatPaged.key -eq 'fleet-dead') 'a future-dated deliveredAt must repeat now, not lose the repeat silently'

    # Case RP7 (#197): configuring pages.fleetDeadRepeatPriority as emergency makes
    # the repeat emergency with no code change (ticket #206 flips it this way),
    # while the first page stays high.
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"priority":{"fleet-dead":"high"},"fleetDeadRepeatPriority":"emergency"}}'
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($pushLog78, '')
    $rp7a = Run-Watchdog
    Assert-True ((@($rp7a.newlyPaged | Where-Object { $_.key -eq 'fleet-dead' })[0]).priority -eq 'high') 'a configured emergency repeat must not change the first page, which stays high'
    $rp7Delivered = (Get-Date).ToUniversalTime().AddMinutes(-121).ToString('o')
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $rp7Delivered + '","lastSeen":"' + $rp7Delivered + '","detail":"stale","deliveredAt":"' + $rp7Delivered + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}}')
    [IO.File]::WriteAllText($pushLog78, '')
    $rp7 = Run-Watchdog
    Assert-True ($null -ne $rp7.repeatPaged -and $rp7.repeatPaged.priority -eq 'emergency') "a configured repeat priority of emergency must make the repeat emergency (got $($rp7.repeatPaged | ConvertTo-Json -Compress))"
    $rp7Bodies = @(Get-PostedBodies $pushLog78)
    Assert-True ($rp7Bodies.Count -eq 1 -and (ConvertFrom-FormBody $rp7Bodies[0]).priority -eq '2') 'the configured emergency repeat must reach Pushover at priority 2'

    # Case RP8: an unrecognized configured repeat priority falls back to high, never
    # a thrown tick (Send-FleetPage validates emergency/high/normal).
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"fleetDeadRepeatPriority":"urgent"}}'
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $rp7Delivered + '","lastSeen":"' + $rp7Delivered + '","detail":"stale","deliveredAt":"' + $rp7Delivered + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}}')
    $rp8 = Run-Watchdog
    Assert-True ($null -ne $rp8.repeatPaged -and $rp8.repeatPaged.priority -eq 'high') "an unrecognized repeat priority must fall back to high (got $($rp8.repeatPaged | ConvertTo-Json -Compress))"

    # Case RP9: the shipped config's own pages block (config/cycle.json) yields a
    # high first page and an emergency repeat (#206 flipped it, its one-week check reverted it, #302 re-flipped), and names both keys explicitly.
    $rp9Pages = (Get-Content "$sourceRoot\config\cycle.json" -Raw | ConvertFrom-Json).pages
    Assert-True ("$($rp9Pages.priority.'fleet-dead')" -eq 'high') "the real config's fleet-dead priority must be high"
    Assert-True ("$($rp9Pages.fleetDeadRepeatPriority)" -eq 'emergency') "the real config's pages.fleetDeadRepeatPriority must be emergency (#302)"
    Assert-True ("$($rp9Pages.priority.'dead-man-silence')" -eq 'emergency') 'dead-man silence must stay emergency in the real config'
    Write-Utf8 "$testRoot\config\cycle.json" (@{ pages = $rp9Pages } | ConvertTo-Json -Depth 6)
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    $rp9a = Run-Watchdog
    Assert-True ((@($rp9a.newlyPaged | Where-Object { $_.key -eq 'fleet-dead' })[0]).priority -eq 'high') 'the first fleet-dead page under the real config must be high'
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ('{"fleet-dead":{"firstSeen":"' + $rp7Delivered + '","lastSeen":"' + $rp7Delivered + '","detail":"stale","deliveredAt":"' + $rp7Delivered + '","attempts":0,"lastAttemptAt":null,"lastError":null,"gaveUpAt":null,"url":null,"repeatedAt":null}}')
    $rp9 = Run-Watchdog
    Assert-True ($null -ne $rp9.repeatPaged -and $rp9.repeatPaged.priority -eq 'emergency') 'the repeat under the real config is emergency (#302)'
    Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue
  } finally {
    if ($pushMock78 -and $pushMock78.Job) { Stop-Job $pushMock78.Job -ErrorAction SilentlyContinue; Remove-Job $pushMock78.Job -Force -ErrorAction SilentlyContinue }
    if ($oldPushoverUrl78) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrl78 } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Set-AgentsRows $noSentinelRows
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\work\active.json" -ErrorAction SilentlyContinue
  foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 5 }
  $null = Run-Watchdog

  # ===== 2026-09-17 QA fact for #77: every condition kind the Watchdog can build =====
  # ===== resolves to a page priority on purpose (Get-PagePriority), never by =====
  # ===== silent fallthrough. Kinds already exercised above are asserted here by =====
  # ===== re-reading their captured results; ic-vanished, cap-exceeded, =====
  # ===== pr-lookup-failed and branch-diverged are new since nothing earlier =====
  # ===== in this suite builds them.
  Assert-True ((@($r2.newlyPaged | Where-Object { $_.key -eq 'sentinel-stale' })[0]).priority -eq 'normal') 'sentinel-stale is deliberately normal (no ADR-ruled elevation)'
  Assert-True ((@($r5.newlyPaged | Where-Object { $_.key -eq 'launch-retry:ic-901' })[0]).priority -eq 'high') 'launch-retry is ADR-ruled high'
  Assert-True ((@($r7.newlyPaged | Where-Object { $_.key -eq 'check-failed' })[0]).priority -eq 'normal') 'check-failed is deliberately normal'
  Assert-True ((@($r9.newlyPaged | Where-Object { $_.key -eq 'double-actor' })[0]).priority -eq 'normal') 'double-actor is deliberately normal'
  Assert-True ((@($r10d.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-777:stray' })[0]).priority -eq 'normal') 'stray is deliberately normal'
  Assert-True ((@($r10o.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1001:orphan-late-session' })[0]).priority -eq 'normal') 'orphan-late-session (#252) is deliberately normal'
  Assert-True ((@($r10dba.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1002:ic-dead-before-ack' })[0]).priority -eq 'normal') 'ic-dead-before-ack (#253) is deliberately normal'
  Assert-True ((@($r10rs.newlyPaged | Where-Object { $_.key -eq 'escalation:nidus:issue-7:reservation-stranded' })[0]).priority -eq 'normal') 'reservation-stranded (#256) is deliberately normal'
  Assert-True ((@($r10rl.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1003:respawn-loop' })[0]).priority -eq 'normal') 'respawn-loop (#257) is deliberately normal'
  Assert-True ((@($r10rl.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1005:respawn-loop-down' })[0]).priority -eq 'high') 'respawn-loop-down (#257) is deliberately high'
  Assert-True ((@($r10cp.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1003:cleanup-pending' })[0]).priority -eq 'normal') 'cleanup-pending (#265) is deliberately normal'
  Assert-True ((@($r10ft.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-1004:ic-first-turn-stale' })[0]).priority -eq 'normal') 'ic-first-turn-stale (#257) is deliberately normal'
  Assert-True ((@($r10f.newlyPaged | Where-Object { $_.key -eq 'escalation:dispatcher:blocked' })[0]).priority -eq 'normal') 'a configured blocked page is deliberately normal'
  Assert-True ((@($pg1.newlyPaged | Where-Object { $_.key -eq 'permission-wait:ic-950:job-ic-950' })[0]).priority -eq 'high') 'permission-wait is ADR-ruled high'
  Assert-True ((@($h7c.newlyPaged | Where-Object { $_.key -eq 'human-wait:pl-test' })[0]).priority -eq 'normal') 'human-wait is Cory-ruled normal (2026-09-18)'
  Assert-True ($rp1.repeatPaged.priority -eq 'high') 'the fleet-dead repeat is high by default (#197; ADR 0012 as amended)'

  # --- ic-vanished: an active IC on the live roster with no matching daemon row.
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-971","role":"ic","tenant":"test","parent":"pl-test","issue":971,"status":"active"}]}'
  $kpIv = Run-Watchdog
  Assert-True (@($kpIv.conditions) -contains 'escalation:ic-971:ic-vanished') 'a vanished IC must raise ic-vanished'
  $kpIvEntry = @($kpIv.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-971:ic-vanished' })[0]
  Assert-True ($null -ne $kpIvEntry -and $kpIvEntry.priority -eq 'normal') 'ic-vanished is deliberately normal'
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # --- cap-exceeded: lower the cap below the live fleet's current size.
  Write-Utf8 "$testRoot\roster.json" '{"cap":1,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
  $kpCap = Run-Watchdog
  Assert-True (@($kpCap.conditions) -contains 'escalation:fleet:cap-exceeded') 'exceeding the cap must raise cap-exceeded'
  $kpCapEntry = @($kpCap.newlyPaged | Where-Object { $_.key -eq 'escalation:fleet:cap-exceeded' })[0]
  Assert-True ($null -ne $kpCapEntry -and $kpCapEntry.priority -eq 'normal') 'cap-exceeded is deliberately normal'
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # --- pr-lookup-failed: a stale-heartbeat IC (not busy, no open-PR/skip cover) whose PR lookup fails.
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-972","role":"ic","tenant":"test","parent":"pl-test","issue":972,"status":"active"}]}'
  $icRow972 = '{"id":"job-ic-972","name":"ic-972","state":"working","status":"idle","pid":90,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-4)) + '}'
  Set-AgentsRows ($noSentinelRows.TrimEnd(']') + ',' + $icRow972 + ']')
  Set-Heartbeat 'ic-972' 150
  $env:MOCK_GH_FAIL = '1'
  $kpPr = Run-Watchdog
  Remove-Item Env:MOCK_GH_FAIL
  Assert-True (@($kpPr.conditions) -contains 'escalation:ic-972:pr-lookup-failed') 'a failed PR lookup on a stale IC must raise pr-lookup-failed'
  $kpPrEntry = @($kpPr.newlyPaged | Where-Object { $_.key -eq 'escalation:ic-972:pr-lookup-failed' })[0]
  Assert-True ($null -ne $kpPrEntry -and $kpPrEntry.priority -eq 'normal') 'pr-lookup-failed is deliberately normal'
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Remove-Item "$testRoot\state\heartbeats\ic-972.json" -ErrorAction SilentlyContinue
  Set-AgentsRows $noSentinelRows
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # --- branch-diverged: the release/default branch sync reports content needing a human merge.
  Write-Utf8 "$testRoot\bin\sync-integration.ps1" ('param([string]$Tenant,[switch]$Apply)' + "`r`n" + 'Write-Output (@{ escalate = $true; reason = "content on release not on default; a human merge is needed" } | ConvertTo-Json -Compress)' + "`r`n" + 'exit 0' + "`r`n")
  (Get-Content "$testRoot\tenants\test.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_ | Add-Member -NotePropertyName releaseBranch -NotePropertyValue 'release' -Force; $_ | ConvertTo-Json -Compress } | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  $kpBd = Run-Watchdog
  Assert-True (@($kpBd.conditions) -contains 'escalation:pl-test:branch-diverged') 'a diverged release branch must raise branch-diverged'
  $kpBdEntry = @($kpBd.newlyPaged | Where-Object { $_.key -eq 'escalation:pl-test:branch-diverged' })[0]
  Assert-True ($null -ne $kpBdEntry -and $kpBdEntry.priority -eq 'high') 'branch-diverged is ADR-ruled high'
  (Get-Content "$testRoot\tenants\test.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_ | Add-Member -NotePropertyName releaseBranch -NotePropertyValue 'master' -Force; $_ | ConvertTo-Json -Compress } | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  Remove-Item "$testRoot\bin\sync-integration.ps1" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # --- 2026-09-18 QA (merge seam #87/#77, red-tell): a push refused mid-apply
  # --- (kind sync-refused, pushError, no reason - #87's own shape, distinct from
  # --- branch-diverged's reason/no-pushError) must page as sync-refused with a
  # --- non-empty body, not fall through to a hardcoded 'branch-diverged' with an
  # --- empty detail (Get-OneLine $null), which Pushover would reject with a 400.
  Write-Utf8 "$testRoot\bin\sync-integration.ps1" ('param([string]$Tenant,[switch]$Apply)' + "`r`n" + 'Write-Output (@{ escalate = $true; kind = "sync-refused"; pushError = "! [remote rejected] (protected branch hook declined)" } | ConvertTo-Json -Compress)' + "`r`n" + 'exit 0' + "`r`n")
  (Get-Content "$testRoot\tenants\test.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_ | Add-Member -NotePropertyName releaseBranch -NotePropertyValue 'release' -Force; $_ | ConvertTo-Json -Compress } | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  $kpSr = Run-Watchdog
  Assert-True (@($kpSr.conditions) -contains 'escalation:pl-test:sync-refused') 'a refused push must raise sync-refused, not branch-diverged'
  $kpSrEntry = @($kpSr.newlyPaged | Where-Object { $_.key -eq 'escalation:pl-test:sync-refused' })[0]
  Assert-True ($null -ne $kpSrEntry -and $kpSrEntry.priority -eq 'high') 'sync-refused must resolve to high priority (config/cycle.json pages.priority is not dead)'
  $kpSrPaged = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
  Assert-True ("$($kpSrPaged.'escalation:pl-test:sync-refused'.detail)".Trim() -ne '' -and "$($kpSrPaged.'escalation:pl-test:sync-refused'.detail)" -match 'protected branch hook declined') 'the pushError must reach the condition detail, never an empty body'
  (Get-Content "$testRoot\tenants\test.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_ | Add-Member -NotePropertyName releaseBranch -NotePropertyValue 'master' -Force; $_ | ConvertTo-Json -Compress } | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  Remove-Item "$testRoot\bin\sync-integration.ps1" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # ===== Ticket 81 (ADR 0012): dead-man ping every tick; passed dates page once =====
  function Start-MockDeadMan {
    # A local HttpListener standing in for the off-host dead-man service,
    # answering every GET with 200 (the shape Start-MockPushover already uses
    # for POSTs in tests/page.tests.ps1, adapted to a plain GET).
    param([string]$LogPath, [int]$Count = 20)
    $port = Get-Random -Minimum 20000 -Maximum 40000
    $prefix = "http://127.0.0.1:$port/"
    $job = Start-Job -ScriptBlock {
      param($Prefix, $LogPath, $RequestCount)
      $listener = New-Object System.Net.HttpListener
      $listener.Prefixes.Add($Prefix)
      $listener.Start()
      for ($i = 0; $i -lt $RequestCount; $i++) {
        $context = $listener.GetContext()
        Add-Content -Path $LogPath -Value $context.Request.HttpMethod
        $buffer = [Text.Encoding]::UTF8.GetBytes('ok')
        $context.Response.ContentLength64 = $buffer.Length
        $context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
        $context.Response.OutputStream.Close()
      }
      $listener.Stop()
    } -ArgumentList $prefix, $LogPath, $Count
    Start-Sleep -Milliseconds 400
    return [pscustomobject]@{ Job = $job; Prefix = $prefix }
  }

  $dmLog = Join-Path $testRoot 'deadman-requests.log'
  [IO.File]::WriteAllText($dmLog, '')
  $dmMock = Start-MockDeadMan -LogPath $dmLog -Count 20
  [IO.Directory]::CreateDirectory("$testRoot\state\pages") | Out-Null
  Write-Utf8 "$testRoot\state\pages\deadman.url" $dmMock.Prefix

  try {
    # Case DM1 (red-tell): a normal tick pings the dead-man exactly once.
    $dm1 = Run-Watchdog
    Assert-True ($dm1.deadMan.configured -eq $true -and $dm1.deadMan.ok -eq $true) "a configured deadman.url must ping successfully (got $($dm1.deadMan | ConvertTo-Json -Compress))"
    Assert-True (@(Get-Content $dmLog | Where-Object { $_ }).Count -eq 1) 'exactly one GET must reach the dead-man per tick'

    # Case DM2 (red-tell): PAUSE does not suppress the ping - one more GET.
    Write-Utf8 "$testRoot\state\PAUSE" 'reason=test; setAt=now; until='
    $dm2 = Run-Watchdog
    Remove-Item "$testRoot\state\PAUSE"
    Assert-True ($dm2.deadMan.ok -eq $true) 'the ping must still succeed under PAUSE'
    Assert-True (@(Get-Content $dmLog | Where-Object { $_ }).Count -eq 2) 'PAUSE must not suppress the dead-man ping'

    # Case DM3: -Verify still pings; only fleet-state writes and toasts are skipped under -Verify.
    $dm3 = Run-Watchdog -Verify
    Assert-True ($dm3.deadMan.ok -eq $true) '-Verify must still ping the dead-man'
    Assert-True (@(Get-Content $dmLog | Where-Object { $_ }).Count -eq 3) '-Verify pings too'

    # Case DM4: an absent deadman.url is recorded, never thrown, and attempts no GET.
    Remove-Item "$testRoot\state\pages\deadman.url"
    $dm4 = Run-Watchdog
    Assert-True ($dm4.deadMan.configured -eq $false -and $null -eq $dm4.deadMan.ok) 'an absent deadman.url must be recorded, not thrown'
    Assert-True (@(Get-Content $dmLog | Where-Object { $_ }).Count -eq 3) 'no GET is attempted when unconfigured'
    # Case DM5 (fleet #74, red-tell): with no deadman.url, state/secrets/deadman.json
    # pingUrl (where Cory wrote it) is pinged instead.
    [IO.Directory]::CreateDirectory("$testRoot\state\secrets") | Out-Null
    Write-Utf8 "$testRoot\state\secrets\deadman.json" (@{ provider = 'healthchecks.io'; pingUrl = $dmMock.Prefix } | ConvertTo-Json -Compress)
    $dm5 = Run-Watchdog
    Remove-Item "$testRoot\state\secrets\deadman.json"
    Assert-True ($dm5.deadMan.configured -eq $true -and $dm5.deadMan.ok -eq $true) "state/secrets/deadman.json pingUrl must be pinged when deadman.url is absent (got $($dm5.deadMan | ConvertTo-Json -Compress))"
    Assert-True (@(Get-Content $dmLog | Where-Object { $_ }).Count -eq 4) 'the secrets-file URL gets exactly one GET'
    Write-Utf8 "$testRoot\state\pages\deadman.url" $dmMock.Prefix
  } finally {
    if ($dmMock -and $dmMock.Job) { Stop-Job $dmMock.Job -ErrorAction SilentlyContinue; Remove-Job $dmMock.Job -Force -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\state\pages\deadman.url" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # --- dated:<where>: a passed date in config/cycle.json under a key ending in "Until".
  # Case DT1 (red-tell): a soakUntil that passed raises dated:config.ic.soakUntil once.
  Write-Utf8 "$testRoot\config\cycle.json" '{"ic":{"soakUntil":"2026-09-16T00:00:00Z"}}'
  $dt1 = Run-Watchdog
  Assert-True (@($dt1.conditions) -contains 'dated:config.ic.soakUntil') 'an expired *Until config key must raise a dated condition'
  $dt1Entry = @($dt1.newlyPaged | Where-Object { $_.key -eq 'dated:config.ic.soakUntil' })[0]
  Assert-True ($null -ne $dt1Entry -and $dt1Entry.priority -eq 'normal') 'a dated condition is normal priority'

  # Case DT2: standing, no repeat page (dated is not fleet-dead; it never repeats).
  $dt2 = Run-Watchdog
  Assert-True (@($dt2.newlyPaged).Count -eq 0) 'a standing dated condition must not page again'
  Assert-True (@($dt2.conditions) -contains 'dated:config.ic.soakUntil') 'it stays a condition while the key stands'

  # Case DT3 (red-tell): removing just the key (not the whole config file) clears
  # the condition - proving the key-removal path itself, not merely "config
  # unreadable" as a side effect of deleting the file outright.
  Write-Utf8 "$testRoot\config\cycle.json" '{"ic":{}}'
  $dt3 = Run-Watchdog
  Assert-True (-not (@($dt3.conditions) -contains 'dated:config.ic.soakUntil')) 'removing the key must clear the dated condition'
  Remove-Item "$testRoot\config\cycle.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # Case DT4: a future *Until (not yet passed) must not raise a condition.
  Write-Utf8 "$testRoot\config\cycle.json" '{"ic":{"soakUntil":"2099-01-01T00:00:00Z"}}'
  $dt4 = Run-Watchdog
  Assert-True (@(@($dt4.conditions) | Where-Object { $_ -like 'dated:*' }).Count -eq 0) 'a future *Until must not raise dated'
  Remove-Item "$testRoot\config\cycle.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # Case DT4b (2026-09-17 QA #9, red-tell): a non-date string in a *Until key
  # (`[datetime]::TryParse` accepts far more than a date - "1.5" parses as a
  # bizarre but "valid" date/time) must not raise dated.
  Write-Utf8 "$testRoot\config\cycle.json" '{"ic":{"soakUntil":"1.5"}}'
  $dt4b = Run-Watchdog
  Assert-True (@(@($dt4b.conditions) | Where-Object { $_ -like 'dated:*' }).Count -eq 0) '"1.5" must not be read as a passed date'
  Remove-Item "$testRoot\config\cycle.json"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # Case DT5: an expired [until YYYY-MM-DD] paragraph on a Notice board also raises dated,
  # and clears when the file (or the paragraph) is gone.
  [IO.Directory]::CreateDirectory("$testRoot\state\notices") | Out-Null
  Write-Utf8 "$testRoot\state\notices\all.md" 'Old policy retired. [until 2020-01-01]'
  $dt5 = Run-Watchdog
  Assert-True (@(@($dt5.conditions) | Where-Object { $_ -like 'dated:notice:all.md:*' }).Count -eq 1) 'an expired notice paragraph must raise a dated condition'
  Remove-Item "$testRoot\state\notices\all.md"
  $dt6 = Run-Watchdog
  Assert-True (@(@($dt6.conditions) | Where-Object { $_ -like 'dated:notice:*' }).Count -eq 0) 'removing the notice file must clear its dated condition'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # Case DT6b (2026-09-17 QA #3, red-tell): editing a word inside a still-expired
  # notice paragraph must NOT read as a new condition (the old content-hash key
  # changed on any edit, so the "old" key looked cleared and a wording fix paged
  # again). Also proves two same-date paragraphs in one file get distinct keys.
  Write-Utf8 "$testRoot\state\notices\all.md" ("Old policy retired. [until 2020-01-01]" + "`n`n" + "Another old note. [until 2020-01-01]")
  $dt6b1 = Run-Watchdog
  $dt6bKeys = @(@($dt6b1.conditions) | Where-Object { $_ -like 'dated:notice:all.md:*' })
  Assert-True ($dt6bKeys.Count -eq 2) 'two same-date paragraphs in one file must raise two distinct dated conditions'
  Write-Utf8 "$testRoot\state\notices\all.md" ("Old policy retired, now with a typo fixed. [until 2020-01-01]" + "`n`n" + "Another old note. [until 2020-01-01]")
  $dt6b2 = Run-Watchdog
  Assert-True (@($dt6b2.newlyPaged).Count -eq 0) 'editing a word in a still-expired paragraph must not read as a new condition'
  $dt6bKeys2 = @(@($dt6b2.conditions) | Where-Object { $_ -like 'dated:notice:all.md:*' })
  Assert-True ((($dt6bKeys2 | Sort-Object) -join ',') -eq (($dt6bKeys | Sort-Object) -join ',')) 'the same two keys must still stand after the edit'
  Remove-Item "$testRoot\state\notices\all.md"
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  # Case DT7: the real config/cycle.json names `dated` (ticket 81 renamed the
  # `passed-date` placeholder #76 keyed before this kind existed) at normal
  # priority, and no longer carries the dead placeholder.
  $realConfig = Get-Content "$sourceRoot\config\cycle.json" -Raw | ConvertFrom-Json
  Assert-True (@($realConfig.pages.priority.PSObject.Properties.Name) -contains 'dated') "config/cycle.json pages.priority must name 'dated'"
  Assert-True (-not (@($realConfig.pages.priority.PSObject.Properties.Name) -contains 'passed-date')) 'the passed-date placeholder must not remain now that dated: is real'
  Assert-True ("$($realConfig.pages.priority.dated)" -eq 'normal') "the real config's dated priority must be normal"
  Assert-True ("$($realConfig.pages.priority.'respawn-loop')" -eq 'normal' -and "$($realConfig.pages.priority.'respawn-loop-down')" -eq 'high' -and @($realConfig.supervisor.pageKinds) -contains 'respawn-loop' -and @($realConfig.supervisor.pageKinds) -contains 'respawn-loop-down') "the real config must page respawn-loop at normal and respawn-loop-down at high (#257)"
  Assert-True ([int]$realConfig.watchdog.respawnLoopCap -eq 3 -and [double]$realConfig.watchdog.respawnLoopWindowHours -eq 24) "the real config's respawn loop bound is 3 per 24 h (#257)"
  Assert-True ("$($realConfig.pages.priority.'ic-first-turn-stale')" -eq 'normal' -and @($realConfig.supervisor.pageKinds) -contains 'ic-first-turn-stale' -and [double]$realConfig.watchdog.firstTurnStaleMinutes -eq 120) "the real config must page ic-first-turn-stale at normal with a 120 min threshold (#257)"
  Assert-True ("$($realConfig.pages.priority.'wake-failed')" -eq 'high') "the real config must page wake-failed at high (#359)"
  Assert-True (@($realConfig.supervisor.pageKinds) -contains 'wake-failed') "the real config must list wake-failed in supervisor.pageKinds (#359)"

  # ===== #113 (ADR 0013): the deploy step =====
  # The fixture home is not a git checkout, so the step is `unmanaged` and spawns
  # nothing; the shadow line carries it. A refusal recorded by a tick pages on the
  # next one, once, at normal priority, and clears when the refusal ends.
  # Red-tell: before #113 the shadow line has no `deploy` and a refused deploy.json
  # raises nothing.
  $dp0 = Run-Watchdog
  Assert-True ($dp0.deploy.outcome -eq 'unmanaged') "a FleetHome that is not a checkout is unmanaged, got '$($dp0.deploy.outcome)'"
  Assert-True (-not (@($dp0.conditions) | Where-Object { $_ -like 'deploy-refused:*' })) 'unmanaged raises nothing'
  Write-Utf8 "$testRoot\state\watchdog\deploy.json" '{"at":"2026-09-24T00:00:00Z","from":"aaa","to":"bbb","outcome":"refused:not-on-live","detail":"the live checkout is on master, not live"}'
  $dp1 = Run-Watchdog
  Assert-True (@($dp1.conditions) -contains 'deploy-refused:not-on-live') 'a refused deploy raises deploy-refused:<reason>'
  $dp1Entry = @($dp1.newlyPaged | Where-Object { $_.key -eq 'deploy-refused:not-on-live' })[0]
  Assert-True ($null -ne $dp1Entry -and $dp1Entry.priority -eq 'normal') 'a deploy refusal pages at normal priority'
  $dp2 = Run-Watchdog
  Assert-True (-not (@($dp2.conditions) -contains 'deploy-refused:not-on-live')) 'the condition clears once the refusal ends'
  Write-Utf8 "$testRoot\state\watchdog\deploy.json" '{"outcome":"master-red","detail":"fleet-ci concluded failure"}'
  $dp3 = Run-Watchdog
  Assert-True (-not (@($dp3.conditions) | Where-Object { $_ -like 'deploy-*' })) 'a red master stops deploys and pages nothing'
  $dpVerify = Run-Watchdog -Verify
  Assert-True ($null -eq $dpVerify.deploy) '-Verify moves no code'
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\deploy.json" -ErrorAction SilentlyContinue

  # ===== #336 (ADR 0016 Amendment 8): the Watchdog's CLI step =====
  # No config/cli.json (every other case): nothing spawns. With one, install-cli.ps1 -Version <v> -Global runs every
  # tick; {ok:false} pages cli-install on the next tick, naming the reason, and an ok answer clears it. -Verify spawns nothing.
  $cl0 = Run-Watchdog
  Assert-True ($null -eq $cl0.cli) 'no config/cli.json, no CLI step'
  [IO.Directory]::CreateDirectory("$testRoot\config") | Out-Null
  Write-Utf8 "$testRoot\config\cli.json" '{"version":"2.1.500"}'
  Write-Utf8 "$testRoot\bin\install-cli.ps1" ('param([string]$Version, [switch]$Global)' + "$([char]13)$([char]10)" + 'Add-Content "' + $testRoot + '\cli-calls.log" "$Version $Global"; Get-Content "' + $testRoot + '\cli-answer.txt" -Raw')
  Write-Utf8 "$testRoot\cli-answer.txt" '{"ok":false,"reason":"npm exited 1: boom"}'
  $cl1 = Run-Watchdog
  Assert-True ($cl1.cli.ok -eq $false -and $cl1.cli.version -eq '2.1.500') 'a failed install is recorded'
  Assert-True ((Get-Content "$testRoot\cli-calls.log" -Raw).Trim() -eq '2.1.500 True') 'the step runs -Version <cli.json> -Global'
  $cl2 = Run-Watchdog
  $cl2Entry = @($cl2.newlyPaged | Where-Object { $_.key -eq 'cli-install' })[0]
  Assert-True ($null -ne $cl2Entry -and $cl2Entry.priority -eq 'normal' -and (Get-Content "$testRoot\state\watchdog\banner.txt" -Raw) -match 'npm exited 1: boom') 'the failure pages cli-install, naming the reason'
  Write-Utf8 "$testRoot\cli-answer.txt" '{"ok":true,"version":"2.1.500","path":"x"}'
  $cl3 = Run-Watchdog
  Assert-True ($cl3.cli.ok -eq $true) 'an ok answer is recorded'
  $cl4 = Run-Watchdog
  Assert-True (-not (@($cl4.conditions) -contains 'cli-install')) 'the next ok clears the page'
  # A tick with under 60 s of its budget left defers the step: no npm, the last answer stands (neither pages nor clears).
  Write-Utf8 "$testRoot\cli-answer.txt" '{"ok":false,"reason":"npm exited 1: boom"}'
  $null = Run-Watchdog
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  $dfBefore = @(Get-Content "$testRoot\cli-calls.log").Count
  Write-Utf8 "$testRoot\config\cycle.json" '{"watchdog":{"tickBudgetSec":30}}'
  $df1 = Run-Watchdog
  Assert-True ($df1.cli.deferred -eq $true -and $df1.cli.ok -eq $false -and @(Get-Content "$testRoot\cli-calls.log").Count -eq $dfBefore) 'a short budget defers: no install, the prior failure stands'
  Assert-True (@($df1.conditions) -contains 'cli-install') 'a deferred tick does not clear an existing page'
  Write-Utf8 "$testRoot\state\watchdog\cli.json" '{"ok":true,"version":"2.1.500"}'
  $df2 = Run-Watchdog
  Assert-True ($df2.cli.deferred -eq $true -and $df2.cli.ok -eq $true -and -not (@($df2.conditions) -contains 'cli-install')) 'a deferred tick after an ok pages nothing'
  Remove-Item "$testRoot\config\cycle.json"
  Write-Utf8 "$testRoot\cli-answer.txt" '{"ok":true,"version":"2.1.500","path":"x"}'
  $null = Run-Watchdog
  $callsBefore = @(Get-Content "$testRoot\cli-calls.log").Count
  $clVerify = Run-Watchdog -Verify
  Assert-True ($null -eq $clVerify.cli -and @(Get-Content "$testRoot\cli-calls.log").Count -eq $callsBefore) '-Verify spawns nothing'
  # fleet #388 (spec #382 ruling 6): the usage step runs on this same config/cli.json fixture. bin/usage-probe.ps1 is not copied
  # into this fixture, so a stub stands in for it: it logs its TimeoutSec and -NoToast, and prints what each case needs.
  Write-Utf8 "$testRoot\bin\usage-probe.ps1" ('param([switch]$NoToast,[int]$TimeoutSec=120)' + "`r`n" + 'Add-Content "' + $testRoot + '\usage-calls.log" "$TimeoutSec $NoToast"; Write-Output ''{"ran":true,"ok":true}''' + "`r`n")
  Remove-Item "$testRoot\usage-calls.log" -ErrorAction SilentlyContinue
  $u1 = Run-Watchdog
  Assert-True ($u1.usage.ok -eq $true) "the usage step runs the probe and records its answer: $($u1.usage | ConvertTo-Json -Compress)"
  $uTimeout = [int](@(Get-Content "$testRoot\usage-calls.log")[-1] -split ' ')[0]
  Assert-True ($uTimeout -ge 60 -and $uTimeout -le 120) "the probe's TimeoutSec is the tick's budget left, 60 to 120 s (got $uTimeout)"
  Write-Utf8 "$testRoot\bin\usage-probe.ps1" ('param([switch]$NoToast,[int]$TimeoutSec=120)' + "`r`n" + 'Write-Output garbage' + "`r`n")
  $u2 = Run-Watchdog
  Assert-True ($u2.usage.ok -eq $false -and $u2.usage.error -match 'printed no JSON') "a probe that prints no JSON is recorded, not thrown: $($u2.usage | ConvertTo-Json -Compress)"
  Write-Utf8 "$testRoot\bin\usage-probe.ps1" ('param([switch]$NoToast,[int]$TimeoutSec=120)' + "`r`n" + "throw 'x'" + "`r`n")
  $u3 = Run-Watchdog
  Assert-True ($u3.usage.ok -eq $false -and $u3.usage.error -match 'could not run') "a probe that throws is recorded as could not run: $($u3.usage | ConvertTo-Json -Compress)"
  Write-Utf8 "$testRoot\bin\usage-probe.ps1" ('param([switch]$NoToast,[int]$TimeoutSec=120)' + "`r`n" + 'Add-Content "' + $testRoot + '\usage-calls.log" "$TimeoutSec $NoToast"; Write-Output ''{"ran":true,"ok":true}''' + "`r`n")
  $uCallsBefore = @(Get-Content "$testRoot\usage-calls.log").Count
  Write-Utf8 "$testRoot\config\cycle.json" '{"watchdog":{"tickBudgetSec":30}}'
  $u4 = Run-Watchdog
  Remove-Item "$testRoot\config\cycle.json"
  Assert-True ($u4.usage.reason -match '^deferred' -and @(Get-Content "$testRoot\usage-calls.log").Count -eq $uCallsBefore) "a 30 s tick budget defers the probe, with no call: $($u4.usage | ConvertTo-Json -Compress)"
  $u5 = Run-Watchdog -Verify
  Assert-True ($null -eq $u5.usage -and @(Get-Content "$testRoot\usage-calls.log").Count -eq $uCallsBefore) '-Verify runs no usage step and calls no probe'
  Remove-Item "$testRoot\config\cli.json"
  $u6 = Run-Watchdog
  Assert-True ($null -eq $u6.usage) 'no config/cli.json, no usage step'
  Remove-Item "$testRoot\bin\usage-probe.ps1", "$testRoot\usage-calls.log" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\config\cli.json", "$testRoot\bin\install-cli.ps1", "$testRoot\state\watchdog\cli.json", "$testRoot\state\watchdog\paged.json", "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue

  # ===== Ticket 85: Do-Respawn verifies the pid actually changed =====
  # The 2026-09-05 incident: ~120 consecutive "applied" respawns of a wedged
  # dispatcher were logged applied and did nothing, because Do-Respawn trusted
  # `claude respawn`'s own exit code instead of re-reading the daemon. A custom
  # -ReportPath keeps this direct check from disturbing state/sentinel/last-check.json
  # (the canonical-report marker earlier cases assert on).
  $wedgedDispRow = '{"id":"job-d-wedge","name":"dispatcher","state":"failed","pid":11,"startedAt":' + (Get-EpochMs (Get-Date).AddMinutes(-30)) + '}'
  $ticket85ReportPath = Join-Path $testRoot 'ticket85-check.json'
  Remove-Item "$testRoot\state\sentinel\applied" -Recurse -Force -ErrorAction SilentlyContinue

  # Red-tell: the mock's respawn leaves mock-agents.json unchanged (the wedge
  # persists). Today this is logged "respawned"; after the fix it is
  # "respawn-failed" and the applied ledger never claims a success that did not happen.
  # fleet #121: the respawn path is for a static whose job is the live roster's own with
  # current flags; the wedged dispatcher gets that standing for this block.
  $savedLiveRoster85 = Get-Content "$testRoot\state\roster.json" -Raw
  [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-d-wedge") | Out-Null
  Write-Utf8 "$testRoot\profile\.claude\jobs\job-d-wedge\state.json" '{"state":"failed","respawnFlags":["--name","dispatcher","--agent","dispatcher"]}'
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"dispatcher","role":"dispatcher","status":"active","jobId":"job-d-wedge"}]}'
  Set-AgentsRows "[$wedgedDispRow]"
  $env:MOCK_RESPAWN_NOOP = '1'
  $noOp =(& "$testRoot\bin\sentinel-check.ps1" -Apply -Actor watchdog -ReportPath $ticket85ReportPath | Out-String) | ConvertFrom-Json
  Remove-Item Env:MOCK_RESPAWN_NOOP
  Assert-True (@($noOp.respawned | Where-Object { $_.name -eq 'dispatcher' }).Count -eq 0) 'a no-op respawn must not be reported as respawned'
  Assert-True (@($noOp.respawnFailed | Where-Object { $_.name -eq 'dispatcher' }).Count -eq 1) 'a no-op respawn must be classified respawn-failed'
  $ticket85LedgerFile = Get-ChildItem "$testRoot\state\sentinel\applied" -Filter *.jsonl | Select-Object -First 1
  $ticket85Ledger = @(Get-Content $ticket85LedgerFile.FullName | ForEach-Object { $_ | ConvertFrom-Json })
  Assert-True (@($ticket85Ledger[-1].respawnFailed | Where-Object { $_.name -eq 'dispatcher' }).Count -eq 1) 'the applied ledger must record respawn-failed, never a false "respawned"'
  Assert-True (@($ticket85Ledger[-1].respawned).Count -eq 0) 'the applied ledger must not also claim the same tick respawned'

  # A genuine respawn (the mock actually replaces the pid, matching a real relaunch)
  # is still reported respawned - the fix only catches the no-op case.
  Set-AgentsRows "[$wedgedDispRow]"
  $ok = (& "$testRoot\bin\sentinel-check.ps1" -Apply -Actor watchdog -ReportPath $ticket85ReportPath | Out-String) | ConvertFrom-Json
  Assert-True (@($ok.respawned | Where-Object { $_.name -eq 'dispatcher' }).Count -eq 1) 'a respawn that actually changes the pid must still be reported respawned'
  Assert-True (@($ok.respawnFailed).Count -eq 0) 'a genuine respawn must not be classified respawn-failed'

  # This direct check's ledger/report/daemon-fixture side effects must not leak past
  # this block (state/sentinel/applied's line count is asserted on by earlier,
  # order-sensitive live-mode cases).
  Remove-Item "$testRoot\state\sentinel\applied" -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item $ticket85ReportPath -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\mock-respawn-counter.txt" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\roster.json" $savedLiveRoster85
  Remove-Item "$testRoot\profile\.claude\jobs\job-d-wedge" -Recurse -ErrorAction SilentlyContinue
  Set-AgentsRows $noSentinelRows

  # ===== fleet #232: an invalid pages.priority.<kind> / pages.defaultPriority value =====
  # ===== never reaches Send-FleetPage's ValidateSet. The page goes at the kind's =====
  # ===== built-in default, the tick completes (shadow line, last-run.json, paged =====
  # ===== state), and the bad value is reported: a tick-line field every tick, and =====
  # ===== one config-invalid:<key> condition that pages once (paged.json dedupe, =====
  # ===== the same once-per-key rule dated:<where> uses) and clears when fixed. =====
  function Run-WatchdogCaptured {
    # Run-Watchdog returns $null for a crashed tick (its only stdout line is the
    # final JSON entry; the outer catch writes the error and exits 1). This variant
    # merges the error stream so the assertion can name the crash.
    $raw = & "$testRoot\bin\watchdog.ps1" -NoToast 2>&1 | Out-String
    $code = $LASTEXITCODE
    $lines = @($raw -split "`n" | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $jsonLine = @($lines | Where-Object { $_.StartsWith('{') })
    $line = $null
    if ($jsonLine.Count -gt 0) { try { $line = $jsonLine[-1] | ConvertFrom-Json } catch {} }
    $errText = (@($lines | Where-Object { -not $_.StartsWith('{') }) -join ' | ')
    if ($errText.Length -gt 400) { $errText = $errText.Substring(0, 400) + '...' }
    return [pscustomobject]@{ crashed = (($code -ne 0) -or ($null -eq $line)); exitCode = $code; error = $errText; line = $line }
  }
  function Stop-MockPushover232 {
    # Stop-Job on a listener blocked in GetContext() waits ~120s; serving its
    # remaining request budget first lets the job end on its own.
    param($Mock)
    if (-not ($Mock -and $Mock.Job)) { return }
    for ($i = 0; $i -lt 20; $i++) { try { Invoke-WebRequest -Uri $Mock.Prefix -Method Post -Body 'drain=1' -TimeoutSec 2 -UseBasicParsing | Out-Null } catch { break } }
    Stop-Job $Mock.Job -ErrorAction SilentlyContinue; Remove-Job $Mock.Job -Force -ErrorAction SilentlyContinue
  }
  [IO.Directory]::CreateDirectory("$testRoot\config") | Out-Null
  $pushLog232 = Join-Path $testRoot 'pushover-requests-232.log'
  [IO.File]::WriteAllText($pushLog232, '')
  $pushMock232 = Start-MockPushover -LogPath $pushLog232 -Count 6
  $oldPushoverUrl232 = $env:FLEET_PUSHOVER_URL
  $env:FLEET_PUSHOVER_URL = $pushMock232.Prefix
  [IO.Directory]::CreateDirectory("$testRoot\state\pages") | Out-Null
  Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-232","user":"usr-232"}'
  function Get-ShadowLineCount232 {
    # Today's (UTC-dated) shadow log; the settle tick below guarantees one exists.
    $f = @(Get-ChildItem "$testRoot\state\sentinel\shadow" -Filter *.jsonl | Sort-Object Name)[-1].FullName
    @(Get-Content $f | Where-Object { $_ }).Count
  }
  try {
    # Clean baseline: the ticket-77 permission-wait fixture (ic-950 on the live roster,
    # its daemon row present, its job state toggling `needs`), sentinel-off standing,
    # fresh static heartbeats, no config, no paged state. Settled and asserted clean so
    # every condition below is attributable to the case that raised it.
    Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
    Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[{"name":"ic-950","role":"ic","tenant":"test","parent":"pl-test","issue":950,"status":"active"}]}'
    Write-Utf8 "$testRoot\state\flags\sentinel-off" 'fleet #232'
    Remove-Item "$testRoot\state\heartbeats\sentinel.json" -ErrorAction SilentlyContinue
    foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 5 }
    [IO.Directory]::CreateDirectory("$testRoot\profile\.claude\jobs\job-ic-950") | Out-Null
    $jobStatePath232 = "$testRoot\profile\.claude\jobs\job-ic-950\state.json"
    Write-Utf8 $jobStatePath232 ('{"needs":"","updatedAt":"' + (Get-Date).ToUniversalTime().ToString('o') + '"}')
    $pwRow232 = '{"id":"job-ic-950","name":"ic-950","state":"working","status":"idle","pid":88,"startedAt":' + (Get-EpochMs (Get-Date).AddHours(-1)) + '}'
    Set-AgentsRows ($noSentinelRows.TrimEnd(']') + ',' + $pwRow232 + ']')
    Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\deploy.json" -ErrorAction SilentlyContinue
    $iv0 = Run-WatchdogCaptured
    Assert-True (-not $iv0.crashed -and @($iv0.line.conditions).Count -eq 0) "the #232 baseline must be a clean tick (crashed=$($iv0.crashed) conditions=$(@($iv0.line.conditions) -join ','))"
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

    # Case IV1 (red-tell, AC1): pages.priority.permission-wait carries a typo and a
    # permission-wait condition stands. Today: Send-FleetPage's ValidateSet rejects
    # 'hgih', the throw lands in the outer catch, exit 1, no page, no paged.json, no
    # shadow line, no last-run.json. Expected: the page goes at permission-wait's
    # built-in default (high, Pushover 1) and the tick completes.
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"priority":{"permission-wait":"hgih"}}}'
    Write-Utf8 $jobStatePath232 ('{"needs":"approve Read: something","updatedAt":"' + (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o') + '"}')
    $shadowBefore232 = Get-ShadowLineCount232
    $iv1 = Run-WatchdogCaptured
    Assert-True (-not $iv1.crashed) "a typo in pages.priority.permission-wait must not crash the tick (exit $($iv1.exitCode): $($iv1.error))"
    $iv1Entry = @($iv1.line.newlyPaged | Where-Object { $_.key -eq 'permission-wait:ic-950:job-ic-950' })[0]
    Assert-True ($null -ne $iv1Entry -and $iv1Entry.priority -eq 'high') "the permission-wait page must go at the kind's built-in default, high (got $($iv1Entry | ConvertTo-Json -Compress))"
    Assert-True ($iv1Entry.page.pushover -eq $true) 'the permission-wait page must be delivered'
    $iv1Posts = @(Get-PostedBodies $pushLog232 | ForEach-Object { ConvertFrom-FormBody $_ })
    Assert-True (@($iv1Posts | Where-Object { $_.priority -eq '1' -and $_.message -like 'ic-950*permission*prompt*' }).Count -eq 1) "exactly one permission-wait page must reach Pushover at priority 1 (got $(@($iv1Posts | ForEach-Object { $_.priority }) -join ','))"
    Assert-True ((Get-ShadowLineCount232) -eq $shadowBefore232 + 1) 'the tick must write its shadow line'
    $lastRun232 = (Get-Content "$testRoot\state\watchdog\last-run.json" -Raw) | ConvertFrom-Json
    Assert-True ("$($lastRun232.at)" -eq "$($iv1.line.at)") 'the tick must write last-run.json'
    $paged232 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw) | ConvertFrom-Json
    Assert-True ($null -ne $paged232.'permission-wait:ic-950:job-ic-950' -and "$($paged232.'permission-wait:ic-950:job-ic-950'.deliveredAt)" -ne '') 'the paged state must record the delivered permission-wait'
    # AC3: the invalid value is visible - a tick-line field naming key and value, and
    # a normal-priority config-invalid condition that pages once.
    Assert-True (@($iv1.line.invalidPagePriority | Where-Object { $_.key -eq 'pages.priority.permission-wait' -and $_.value -eq 'hgih' }).Count -eq 1) "the tick line must name the invalid key and value (got $($iv1.line.invalidPagePriority | ConvertTo-Json -Compress))"
    Assert-True (@($iv1.line.conditions) -contains 'config-invalid:pages.priority.permission-wait') 'the invalid value must stand as a config-invalid:<key> condition'
    $iv1Cfg = @($iv1.line.newlyPaged | Where-Object { $_.key -eq 'config-invalid:pages.priority.permission-wait' })[0]
    Assert-True ($null -ne $iv1Cfg -and $iv1Cfg.priority -eq 'normal') 'the config-invalid condition pages at normal'
    Assert-True (@($iv1Posts | Where-Object { $_.priority -eq '0' -and $_.message -like '*pages.priority.permission-wait*hgih*' }).Count -eq 1) 'the config-invalid page must reach Pushover once at priority 0, naming key and value'

    # Case IV2: the same standing typo pages nothing on the next tick (once, not every
    # tick); the tick-line field may repeat, the page may not.
    $iv2 = Run-WatchdogCaptured
    Assert-True (-not $iv2.crashed) "a standing typo must not crash the next tick (exit $($iv2.exitCode): $($iv2.error))"
    Assert-True (@($iv2.line.newlyPaged).Count -eq 0) "a standing typo and a standing permission-wait must page nothing new (got $($iv2.line.newlyPaged | ConvertTo-Json -Compress))"
    Assert-True (@(Get-PostedBodies $pushLog232).Count -eq 2) 'no third POST on the second tick'
    Assert-True (@($iv2.line.conditions) -contains 'config-invalid:pages.priority.permission-wait') 'config-invalid stays a condition while the typo stands'

    # Case IV3: fixing the value clears the condition; the permission-wait stays deduped.
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"priority":{"permission-wait":"high"}}}'
    $iv3 = Run-WatchdogCaptured
    Assert-True (-not $iv3.crashed) "the fixed config must tick cleanly (exit $($iv3.exitCode): $($iv3.error))"
    Assert-True (-not (@($iv3.line.conditions) -contains 'config-invalid:pages.priority.permission-wait')) 'fixing the value must clear the config-invalid condition'
    Assert-True (@($iv3.line.invalidPagePriority).Count -eq 0) 'a valid config reports no invalid priority'
    Assert-True (@($iv3.line.newlyPaged).Count -eq 0) 'the already-delivered permission-wait must not page again after the fix'

    # Reset: answer the prompt, settle, drop paged state.
    Write-Utf8 $jobStatePath232 ('{"needs":"","updatedAt":"' + (Get-Date).ToUniversalTime().ToString('o') + '"}')
    Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
    $null = Run-WatchdogCaptured
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($pushLog232, '')

    # Case IV4 (red-tell, AC2): pages.defaultPriority is invalid and a condition of a
    # kind with no built-in default stands (dated:<where>, raised by the same config
    # file's expired *Until key). Today: 'loud' reaches the ValidateSet and the tick
    # crashes. Expected: the dated page goes at normal (Pushover 0), the tick completes,
    # and pages.defaultPriority is reported as invalid, once.
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"defaultPriority":"loud"},"ic":{"soakUntil":"2026-09-16T00:00:00Z"}}'
    $shadowBefore232b = Get-ShadowLineCount232
    $iv4 = Run-WatchdogCaptured
    Assert-True (-not $iv4.crashed) "an invalid pages.defaultPriority must not crash the tick (exit $($iv4.exitCode): $($iv4.error))"
    Assert-True (@($iv4.line.conditions) -contains 'dated:config.ic.soakUntil') 'the dated condition (an unmapped kind) must stand'
    $iv4Entry = @($iv4.line.newlyPaged | Where-Object { $_.key -eq 'dated:config.ic.soakUntil' })[0]
    Assert-True ($null -ne $iv4Entry -and $iv4Entry.priority -eq 'normal' -and $iv4Entry.page.pushover -eq $true) "an unmapped kind under an invalid default must page at normal (got $($iv4Entry | ConvertTo-Json -Compress))"
    $iv4Posts = @(Get-PostedBodies $pushLog232 | ForEach-Object { ConvertFrom-FormBody $_ })
    Assert-True (@($iv4Posts | Where-Object { $_.priority -eq '0' -and $_.message -like '*soakUntil*' }).Count -eq 1) 'the dated page must reach Pushover once at priority 0'
    Assert-True ((Get-ShadowLineCount232) -eq $shadowBefore232b + 1) 'the tick must write its shadow line under an invalid default'
    Assert-True ("$(((Get-Content "$testRoot\state\watchdog\last-run.json" -Raw) | ConvertFrom-Json).at)" -eq "$($iv4.line.at)") 'the tick must write last-run.json under an invalid default'
    Assert-True (@($iv4.line.invalidPagePriority | Where-Object { $_.key -eq 'pages.defaultPriority' -and $_.value -eq 'loud' }).Count -eq 1) "the tick line must name pages.defaultPriority and its value (got $($iv4.line.invalidPagePriority | ConvertTo-Json -Compress))"
    Assert-True (@($iv4.line.conditions) -contains 'config-invalid:pages.defaultPriority') 'the invalid default must stand as a config-invalid condition'
    Assert-True (@($iv4Posts | Where-Object { $_.priority -eq '0' -and $_.message -like '*pages.defaultPriority*loud*' }).Count -eq 1) 'the config-invalid page for the default must reach Pushover once at priority 0'
    $iv5 = Run-WatchdogCaptured
    Assert-True (-not $iv5.crashed -and @($iv5.line.newlyPaged).Count -eq 0 -and @(Get-PostedBodies $pushLog232).Count -eq 2) 'a standing invalid default pages nothing new on the next tick'
  } finally {
    Stop-MockPushover232 $pushMock232
    if ($oldPushoverUrl232) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrl232 } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Set-AgentsRows $noSentinelRows
  $null = Run-Watchdog

  # ===== fleet #274: sync-unattested pages at normal only after pages.minAgeMinutes of it standing =====
  # ===== (carried forward with deliveredAt null, no Send-FleetPage, no pages.jsonl row until then); =====
  # ===== sync-blocked pages at high at once; a bad minAgeMinutes value is a config-invalid page. =====
  $key274 = 'escalation:pl-test:sync-unattested'
  $pushLog274 = Join-Path $testRoot 'pushover-requests-274.log'
  [IO.File]::WriteAllText($pushLog274, '')
  $pushMock274 = Start-MockPushover -LogPath $pushLog274 -Count 6
  $oldPushoverUrl274 = $env:FLEET_PUSHOVER_URL
  $env:FLEET_PUSHOVER_URL = $pushMock274.Prefix
  [IO.Directory]::CreateDirectory("$testRoot\config") | Out-Null
  [IO.Directory]::CreateDirectory("$testRoot\state\pages") | Out-Null
  Write-Utf8 "$testRoot\state\pages\pushover.json" '{"token":"tok-274","user":"usr-274"}'
  function Set-ReleaseBranch274 { param([string]$Branch)
    (Get-Content "$testRoot\tenants\test.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_ | Add-Member -NotePropertyName releaseBranch -NotePropertyValue $Branch -Force; $_ | ConvertTo-Json -Compress } | Set-Content "$testRoot\tenants\test.json" -Encoding UTF8
  }
  function Set-SyncStub274 { param([string]$Kind, [string]$Reason, [string]$PrUrl)
    $prPart = ''; if ($PrUrl) { $prPart = '; prUrl = "' + $PrUrl + '"' }
    Write-Utf8 "$testRoot\bin\sync-integration.ps1" ('param([string]$Tenant,[switch]$Apply)' + "`r`n" + 'Write-Output (@{ synced = $false; escalate = $true; kind = "' + $Kind + '"; reason = "' + $Reason + '"' + $prPart + ' } | ConvertTo-Json -Compress)' + "`r`n" + 'exit 2' + "`r`n")
  }
  function Get-EscalationFileCount274 { @(Get-ChildItem "$testRoot\state\escalations" -Filter *.json -ErrorAction SilentlyContinue).Count }
  function Set-PagedSeen274 { param([string]$Key, [int]$MinutesAgo)
    $seen = (Get-Date).ToUniversalTime().AddMinutes(-$MinutesAgo).ToString('o')
    $entry = [ordered]@{ firstSeen = $seen; lastSeen = $seen; detail = 'seeded'; deliveredAt = $null; attempts = 0; lastAttemptAt = $null; lastError = $null; gaveUpAt = $null; url = $null }
    Write-Utf8 "$testRoot\state\watchdog\paged.json" ((@{ $Key = $entry } | ConvertTo-Json -Depth 5))
  }
  function Get-PagesLineCount274 { $f = "$testRoot\state\pages\pages.jsonl"; if (Test-Path $f) { @(Get-Content $f | Where-Object { $_ }).Count } else { 0 } }
  try {
    Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[{"name":"dispatcher","role":"dispatcher","parent":"cory"},{"name":"sentinel","role":"sentinel","parent":"dispatcher"},{"name":"pl-test","role":"project-lead","parent":"dispatcher","tenant":"test"}]}'
    Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
    Write-Utf8 "$testRoot\state\flags\sentinel-off" 'fleet #274'
    foreach ($n in 'dispatcher', 'pl-test') { Set-Heartbeat $n 5 }
    Set-AgentsRows $noSentinelRows
    Remove-Item "$testRoot\state\watchdog\paged.json", "$testRoot\state\watchdog\banner.txt", "$testRoot\state\watchdog\deploy.json" -ErrorAction SilentlyContinue
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"minAgeMinutes":{"sync-unattested":60}}}'
    Set-ReleaseBranch274 'release'
    $prUrl274 = 'https://github.com/owner/repo/pull/7'
    Set-SyncStub274 'sync-unattested' 'integration tip abc lacks fleet-review: merge the PR with a MERGE COMMIT, or attest it: node bin/review-policy.js attest --tenant test --pr 7 --head abc' $prUrl274

    # G0: FIRST sighting inside the grace. The condition stands and links the PR, but the escalation file
    # (what the dispatcher's reader relays) is not filed yet, nothing is sent, and a flap that clears here
    # leaves no file behind.
    $filesBefore = Get-EscalationFileCount274
    $g0 = Run-WatchdogCaptured
    Assert-True (-not $g0.crashed) "the first-sight grace tick must not crash (exit $($g0.exitCode): $($g0.error))"
    Assert-True (@($g0.line.conditions) -contains $key274) 'the sync-unattested condition stands on first sight'
    Assert-True ((Get-EscalationFileCount274) -eq $filesBefore) 'no escalation file is filed inside the grace'
    Assert-True (@(Get-PostedBodies $pushLog274).Count -eq 0) 'nothing is sent on first sight inside the grace'
    $pg0 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw | ConvertFrom-Json).$key274
    Assert-True ("$($pg0.url)" -eq $prUrl274) 'the condition url is the reconciliation PR, not an escalation file'
    Assert-True ($null -eq $pg0.PSObject.Properties['escalationFiledAt']) 'no escalationFiledAt until the file is filed'
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue

    # G1: first seen 10 minutes ago, inside the 60-minute grace: the condition stands, nothing is
    # sent, no pages.jsonl row is written, and the entry stays undelivered with its firstSeen kept.
    Set-PagedSeen274 $key274 10
    $seen10 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw | ConvertFrom-Json).$key274.firstSeen
    $pagesBefore = Get-PagesLineCount274
    $g1 = Run-WatchdogCaptured
    Assert-True (-not $g1.crashed) "the grace tick must not crash (exit $($g1.exitCode): $($g1.error))"
    Assert-True (@($g1.line.conditions) -contains $key274) 'the sync-unattested condition must stand while inside the grace'
    Assert-True (@($g1.line.newlyPaged | Where-Object { $_.key -eq $key274 }).Count -eq 0) "nothing is sent inside the grace (got $($g1.line.newlyPaged | ConvertTo-Json -Compress))"
    Assert-True (@(Get-PostedBodies $pushLog274).Count -eq 0) 'no Pushover POST inside the grace'
    Assert-True ((Get-PagesLineCount274) -eq $pagesBefore) 'no pages.jsonl row inside the grace'
    $pg1 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw | ConvertFrom-Json).$key274
    Assert-True ($null -ne $pg1 -and $null -eq $pg1.deliveredAt -and "$($pg1.firstSeen)" -eq "$seen10" -and [int]$pg1.attempts -eq 0) 'the condition is carried forward undelivered with its firstSeen kept and no attempt counted'

    # G2: first seen 61 minutes ago: it pages once, at normal (Pushover 0).
    Set-PagedSeen274 $key274 61
    $g2 = Run-WatchdogCaptured
    Assert-True (-not $g2.crashed) "the post-grace tick must not crash (exit $($g2.exitCode): $($g2.error))"
    $g2Entry = @($g2.line.newlyPaged | Where-Object { $_.key -eq $key274 })[0]
    Assert-True ($null -ne $g2Entry -and $g2Entry.priority -eq 'normal' -and $g2Entry.page.pushover -eq $true) "past the grace it pages once at normal (got $($g2Entry | ConvertTo-Json -Compress))"
    $g2Posts = @(Get-PostedBodies $pushLog274 | ForEach-Object { ConvertFrom-FormBody $_ })
    Assert-True ((Get-EscalationFileCount274) -eq $filesBefore + 1) 'the escalation file is filed when the page is first actually sent'
    Assert-True ($g2Posts.Count -ge 1 -and $g2Posts[0].url -eq $prUrl274) "the page links the reconciliation PR (got url '$($g2Posts[0].url)')"
    $pg2 = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw | ConvertFrom-Json).$key274
    Assert-True ("$($pg2.escalationFiledAt)" -ne '' -and "$($pg2.url)" -eq $prUrl274) 'the entry records the filing and keeps the PR link'
    Assert-True ($g2Posts.Count -eq 1 -and $g2Posts[0].priority -eq '0' -and $g2Posts[0].message -like '*review-policy.js*attest*') "exactly one Pushover POST at priority 0 carrying the attest command (got $($g2Posts.Count))"
    # G3: the next tick sends nothing.
    $g3 = Run-WatchdogCaptured
    Assert-True (-not $g3.crashed -and @($g3.line.newlyPaged | Where-Object { $_.key -eq $key274 }).Count -eq 0 -and @(Get-PostedBodies $pushLog274).Count -eq 1) 'a second tick past the grace sends nothing more'
    Assert-True ((Get-EscalationFileCount274) -eq $filesBefore + 1) 'a standing condition files its escalation once, not every tick'
    # A reopened reconciliation PR has a new url: the condition's url is refreshed from the current report
    # each tick, with no new page and no new file.
    Set-SyncStub274 'sync-unattested' 'integration tip abc lacks fleet-review: merge the PR with a MERGE COMMIT, or attest it: node bin/review-policy.js attest --tenant test --pr 9 --head abc' 'https://github.com/owner/repo/pull/9'
    $g3b = Run-WatchdogCaptured
    $pg3b = (Get-Content "$testRoot\state\watchdog\paged.json" -Raw | ConvertFrom-Json).$key274
    Assert-True ("$($pg3b.url)" -eq 'https://github.com/owner/repo/pull/9') "a changed reconciliation PR url must replace the stored one (got $($pg3b.url))"
    Assert-True (@($g3b.line.newlyPaged | Where-Object { $_.key -eq $key274 }).Count -eq 0 -and @(Get-PostedBodies $pushLog274).Count -eq 1 -and (Get-EscalationFileCount274) -eq $filesBefore + 1) 'a refreshed url pages and files nothing'
    Set-SyncStub274 'sync-unattested' 'integration tip abc lacks fleet-review: merge the PR with a MERGE COMMIT, or attest it: node bin/review-policy.js attest --tenant test --pr 7 --head abc' $prUrl274

    # G4: a bad minAgeMinutes value is reported (config-invalid, once, normal) and the built-in grace
    # applies instead: a condition first seen 10 minutes ago still waits.
    Write-Utf8 "$testRoot\config\cycle.json" '{"pages":{"minAgeMinutes":{"sync-unattested":"soon"}}}'
    Set-PagedSeen274 $key274 10
    $g4 = Run-WatchdogCaptured
    Assert-True (-not $g4.crashed) "a bad minAgeMinutes must not crash the tick (exit $($g4.exitCode): $($g4.error))"
    Assert-True (@($g4.line.invalidPagePriority | Where-Object { $_.key -eq 'pages.minAgeMinutes.sync-unattested' -and $_.value -eq 'soon' }).Count -eq 1) "the tick line must name the invalid minAgeMinutes key and value (got $($g4.line.invalidPagePriority | ConvertTo-Json -Compress))"
    Assert-True (@($g4.line.conditions) -contains 'config-invalid:pages.minAgeMinutes.sync-unattested') 'the bad value must stand as a config-invalid condition'
    Assert-True (@($g4.line.newlyPaged | Where-Object { $_.key -eq $key274 }).Count -eq 0) 'a bad minAgeMinutes falls back to the built-in grace, not to no grace'
    Assert-True (@($g4.line.newlyPaged | Where-Object { $_.key -eq 'config-invalid:pages.minAgeMinutes.sync-unattested' -and $_.priority -eq 'normal' }).Count -eq 1) 'the config-invalid page goes once at normal'

    # G4b: a bad watchdog.syncStallMinutes (read by sync-integration.ps1, silently 120) is reported the same way.
    Write-Utf8 "$testRoot\config\cycle.json" '{"watchdog":{"syncStallMinutes":"soon"}}'
    $g4b = Run-WatchdogCaptured
    Assert-True (-not $g4b.crashed) "a bad syncStallMinutes must not crash the tick (exit $($g4b.exitCode): $($g4b.error))"
    Assert-True (@($g4b.line.invalidPagePriority | Where-Object { $_.key -eq 'watchdog.syncStallMinutes' -and $_.value -eq 'soon' }).Count -eq 1) "the tick line must name the invalid syncStallMinutes key and value (got $($g4b.line.invalidPagePriority | ConvertTo-Json -Compress))"
    Assert-True (@($g4b.line.conditions) -contains 'config-invalid:watchdog.syncStallMinutes') 'the bad syncStallMinutes must stand as a config-invalid condition'
    Write-Utf8 "$testRoot\config\cycle.json" '{"watchdog":{"syncStallMinutes":90}}'
    $g4c = Run-WatchdogCaptured
    Assert-True (@($g4c.line.invalidPagePriority | Where-Object { $_.key -eq 'watchdog.syncStallMinutes' }).Count -eq 0) 'a valid syncStallMinutes raises nothing'

    # G5: sync-blocked pages at high at once (no grace), and a bare fixture (no config) still knows it.
    Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Set-SyncStub274 'sync-blocked' 'integration tip abc cannot be fast-forwarded into main: required check(s) failed on it: guards'
    $g5 = Run-WatchdogCaptured
    $g5Entry = @($g5.line.newlyPaged | Where-Object { $_.key -eq 'escalation:pl-test:sync-blocked' })[0]
    Assert-True ($null -ne $g5Entry -and $g5Entry.priority -eq 'high' -and $g5Entry.page.pushover -eq $true) "sync-blocked pages at high immediately (got $($g5Entry | ConvertTo-Json -Compress))"

    # G7: sync-stalled (one sha waited on checks past the limit) pages at normal at once: no grace.
    Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
    Set-SyncStub274 'sync-stalled' 'integration tip abc has waited 125 min (limit 120) to fast-forward into main'
    $g7 = Run-WatchdogCaptured
    $g7Entry = @($g7.line.newlyPaged | Where-Object { $_.key -eq 'escalation:pl-test:sync-stalled' })[0]
    Assert-True ($null -ne $g7Entry -and $g7Entry.priority -eq 'normal' -and $g7Entry.page.pushover -eq $true) "sync-stalled pages at normal immediately (got $($g7Entry | ConvertTo-Json -Compress))"

    # G6: a bare fixture's built-in default map and page kinds carry sync-unattested: seen 61 min ago
    # with no config at all it pages at normal; seen 10 min ago it waits.
    Set-SyncStub274 'sync-unattested' 'tip abc has no fleet-review status'
    Set-PagedSeen274 $key274 10
    $g6 = Run-WatchdogCaptured
    Assert-True (@($g6.line.conditions) -contains $key274 -and @($g6.line.newlyPaged | Where-Object { $_.key -eq $key274 }).Count -eq 0) 'the bare default waits out the 60-minute grace'
  } finally {
    Stop-MockPushover232 $pushMock274
    if ($oldPushoverUrl274) { $env:FLEET_PUSHOVER_URL = $oldPushoverUrl274 } else { Remove-Item Env:FLEET_PUSHOVER_URL -ErrorAction SilentlyContinue }
  }
  Set-ReleaseBranch274 'master'
  Remove-Item "$testRoot\bin\sync-integration.ps1" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\config\cycle.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\pages\pushover.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\paged.json" -ErrorAction SilentlyContinue
  Remove-Item "$testRoot\state\watchdog\banner.txt" -ErrorAction SilentlyContinue
  $null = Run-Watchdog

  Write-Output 'watchdog tests passed'
} finally {
  $env:PATH = $oldPath
  $env:FLEET_GH = $oldFleetGh
  $env:USERPROFILE = $oldProfile
  if ($oldRetryDelayMs) { $env:FLEET_PAGE_RETRY_DELAY_MS = $oldRetryDelayMs } else { Remove-Item Env:FLEET_PAGE_RETRY_DELAY_MS -ErrorAction SilentlyContinue }
  Remove-Item Env:MOCK_GH_FAIL -ErrorAction SilentlyContinue
  Remove-Item Env:MOCK_CLAUDE_FAIL -ErrorAction SilentlyContinue
  Remove-Item Env:MOCK_RESPAWN_NOOP -ErrorAction SilentlyContinue
  Remove-Item Env:FLEET_RESPAWN_VERIFY_MS -ErrorAction SilentlyContinue
  Remove-Item Env:FLEET_RESPAWN_VERIFY_POLL_MS -ErrorAction SilentlyContinue
  $resolved = [IO.Path]::GetFullPath($testRoot)
  $expectedPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()) + 'fleet-watchdog-test-'
  if ($resolved.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Directory]::Exists($resolved)) {
    [IO.Directory]::Delete($resolved, $true)
  }
}
