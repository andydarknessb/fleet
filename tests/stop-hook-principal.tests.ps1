# ADR 0011 (fleet #38): the Principal's Stop hook continues the session while the triage
# frontier (bin/triage.js against a fixture) is non-empty, stops it when the frontier is
# empty, and stops it when the frontier cannot be read (fail closed, never "empty").
$ErrorActionPreference = 'Stop'

function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Write-Utf8 { param([string]$Path, [string]$Text) [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

$sourceRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("fleet-stop-hook-principal-test-" + [guid]::NewGuid().ToString('N'))
$saved = @{}
foreach ($k in 'FLEET_HOME','FLEET_NAME','FLEET_ROLE','FLEET_TENANT','FLEET_PARENT','FLEET_NODE_PATH','FLEET_TRIAGE_ISSUES_FIXTURE') { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }

function Run-Stop {
  param([string]$Name = 'pe-test', [string]$Role = 'principal')
  $env:FLEET_HOME = $testRoot; $env:FLEET_NAME = $Name; $env:FLEET_ROLE = $Role; $env:FLEET_TENANT = 'test'; $env:FLEET_PARENT = 'dispatcher'
  $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  Push-Location $testRoot
  try { $out = ('{"session_id":"s-test"}' | & powershell -NoProfile -ExecutionPolicy Bypass -File "$testRoot\hooks\stop.ps1" 2>&1 | ForEach-Object { "$_" }) -join "`n" }
  finally { $script:lastExit = $LASTEXITCODE; $ErrorActionPreference = $eap; Pop-Location }
  # Out-String width-wraps stderr lines mid-word; stringify per line instead, then compare on one line.
  $out = ($out -replace '\s+', ' ')
  $script:lastOut = $out
  return $out
}
function Get-Continue { param([string]$Name = 'pe-test') (Get-Content "$testRoot\state\continue\$Name.json" -Raw) | ConvertFrom-Json }

try {
  foreach ($dir in 'bin','hooks','tenants','config','state','state/heartbeats','state/continue','state/skip','state/escalations','state/work','state/events','state/flags','state/triage','state/watch','state/exclusions') {
    [IO.Directory]::CreateDirectory((Join-Path $testRoot $dir)) | Out-Null
  }
  foreach ($f in '_common.ps1','identity.js','check-policy.ps1','triage.js','assignment.js','usage-limit.js','premises.js','work-state.js','exclusions.js') { [IO.File]::Copy("$sourceRoot\bin\$f", "$testRoot\bin\$f") }
  [IO.File]::Copy("$sourceRoot\hooks\stop.ps1", "$testRoot\hooks\stop.ps1")
  [IO.File]::Copy("$sourceRoot\config\cycle.json", "$testRoot\config\cycle.json")
  Write-Utf8 "$testRoot\roster.json" '{"cap":6,"sessions":[]}'
  Write-Utf8 "$testRoot\state\roster.json" '{"sessions":[]}'
  Write-Utf8 "$testRoot\tenants\test.json" '{"name":"test","github":"owner/repo","readyLabel":"ready-for-agent","ownerLogin":"cory-owner","fleetIdentity":"fleet-bot","defaultBranch":"integration","branchPrefix":"fleet/","maxIcs":2,"ciGates":["test-build"],"watchedChecks":[],"ignoredChecks":[],"repo":"C:/nowhere"}'
  Remove-Item Env:FLEET_NODE_PATH -ErrorAction SilentlyContinue
  $fixture = "$testRoot\issues-fixture.json"
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = $fixture

  # Case 1 (fleet #471, ruling 9): the retired principal stops at once, even with a non-empty triage frontier staged. It names no
  # frontier work, the reason says the role is retired, and its heartbeat is still written.
  Write-Utf8 $fixture '[{"number":701,"title":"Unrouted","url":"https://github.com/owner/repo/issues/701","body":"Broken.","createdAt":"2026-09-02T00:00:00.000Z","labels":["bug"],"assignees":[],"comments":[]},{"number":702,"title":"Routed","url":"https://github.com/owner/repo/issues/702","body":"x","createdAt":"2026-09-03T00:00:00.000Z","labels":["ready-for-agent"],"assignees":[],"comments":[]}]'
  Write-Utf8 "$testRoot\state\watch\wake-outbox.jsonl" ('{"at":"2026-09-11T00:00:00.000Z","recordId":"test:issue-650","revision":3,"eventSequence":3,"wake":"decision-needed","evidence":"needs a ruling"}' + "`n")
  $out1 = Run-Stop
  Assert-True ($lastExit -eq 0) "the retired principal must stop at once, not continue: exit $lastExit :: $out1"
  Assert-True ((Get-Continue).stoppedBecause -match 'the Principal role is retired \(fleet #471') "the retired principal's stop reason must say the role is retired (got $((Get-Continue).stoppedBecause))"
  Assert-True ($out1 -notmatch 'triage frontier|#701|#650|escalation') "the retired principal must name no frontier work :: $out1"
  Assert-True ((Test-Path "$testRoot\state\heartbeats\pe-test.json")) 'the heartbeat must still be written'

  # Case 1b (moved from the principal's old Case 1, fleet #471): the same staged frontier as the Arbiter's. The escalation, the
  # ticket and the per-turn cap are named; the routed issue is not proposed; the continue text is record, decide, take the next.
  $out1b = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 2) "a non-empty triage frontier must continue the arbiter: exit $lastExit :: $out1b"
  Assert-True ($out1b -match 'triage frontier:' -and $out1b -match 'rule on escalation\(s\) #650' -and $out1b -match 'triage \(propose, record, then decide through the verdict door\) #701' -and $out1b -match 'at most 5 this turn of 1 waiting') "the continuation must name the escalation, the ticket and the cap :: $out1b"
  Assert-True ($out1b -notmatch '#702') 'a routed issue must not be proposed'
  Assert-True ((Get-Continue -Name 'ar-test').continuedBecause -match "record it with 'node .{0,200}record', decide it with 'node .{0,200}verdict', and take the next one; stop when these are done; the next turn re-reads the frontier") 'the arbiter continue text names record, then verdict, then the next one'
  Assert-True ((Get-Continue -Name 'ar-test').count -eq 1) 'the loop guard must count the continuation'

  # Case 2 (moved from the principal's old Case 2): everything routed and the wake consumed -> the arbiter stops, frontier empty.
  Write-Utf8 $fixture '[{"number":702,"title":"Routed","url":"https://github.com/owner/repo/issues/702","body":"x","createdAt":"2026-09-03T00:00:00.000Z","labels":["ready-for-agent"],"assignees":[],"comments":[]}]'
  & node "$testRoot\bin\triage.js" record --root $testRoot --tenant test --kind consumed --through 2026-09-11T00:00:00.000Z | Out-Null
  Assert-True ($LASTEXITCODE -eq 0) 'recording the consumed marker must succeed'
  $out2 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 0 -and $out2 -notmatch 'Keep working') "an empty triage frontier must stop the arbiter: exit $lastExit :: $out2"
  Assert-True ((Get-Continue -Name 'ar-test').stoppedBecause -match 'triage frontier empty') "the stop reason must say the frontier is empty (got $((Get-Continue -Name 'ar-test').stoppedBecause))"

  # Case 3 (moved from the principal's old Case 3): an unreadable frontier (missing fixture) -> the arbiter stops, fail closed, never "empty".
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = "$testRoot\missing.json"
  $out3 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 0) "an unreadable frontier must stop: exit $lastExit :: $out3"
  $stopped3 = (Get-Continue -Name 'ar-test').stoppedBecause
  Assert-True ($stopped3 -match 'unreadable' -and $stopped3 -notmatch 'empty') "an unreadable frontier must be reported as unreadable, not empty (got $stopped3)"

  # Case 4: PAUSE stops before any frontier read.
  $env:FLEET_TRIAGE_ISSUES_FIXTURE = $fixture
  Write-Utf8 "$testRoot\state\PAUSE" 'x'
  Run-Stop | Out-Null
  Assert-True ($lastExit -eq 0 -and (Get-Continue).stoppedBecause -eq 'PAUSE set') 'PAUSE must stop the principal'
  Remove-Item "$testRoot\state\PAUSE"

  # Case 5 (ADR 0017): the Arbiter's Stop hook reads `frontier --role arbiter`: an open proposal carrying
  # triage-proposed with a `proposed` ledger row continues it, naming the issue; an empty frontier stops it.
  $arbBody = 'Body of the ticket'
  $arbHash = & node -e "process.stdout.write(require(process.argv[1]).normalizeIssue({ number: 1, body: 'Body of the ticket' }).bodyHash)" "$testRoot\bin\triage.js"
  Write-Utf8 $fixture ('[{"number":710,"title":"Proposed","url":"https://github.com/owner/repo/issues/710","body":"' + $arbBody + '","createdAt":"2026-09-02T00:00:00.000Z","labels":["triage-proposed"],"assignees":[],"comments":[{"id":"p710","url":"https://x/p710","author":"fleet-bot","body":"## Triage proposal (advisory)","createdAt":"2026-09-10T00:00:00.000Z"}]}]')
  & node "$testRoot\bin\triage.js" record --root $testRoot --tenant test --kind proposed --issue 710 --body-hash $arbHash --comment-url https://x/p710 --model fable | Out-Null
  Assert-True ($LASTEXITCODE -eq 0) 'recording the proposal must succeed'
  $out5 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 2) "an open proposal must continue the arbiter: exit $lastExit :: $out5"
  Assert-True ($out5 -match 'verdict frontier:' -and $out5 -match '#710') "the continuation must name the proposal :: $out5"
  Assert-True ((Get-Continue -Name 'ar-test').continuedBecause -match '^verdict frontier') "the reason must start with 'verdict frontier' (got $((Get-Continue -Name 'ar-test').continuedBecause))"
  Write-Utf8 $fixture '[]'
  $out5b = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 0) "an empty verdict frontier must stop the arbiter: exit $lastExit :: $out5b"
  Assert-True ((Get-Continue -Name 'ar-test').stoppedBecause -match 'triage frontier empty') "fleet #471: both frontiers empty must stop the arbiter with 'triage frontier empty' (got $((Get-Continue -Name 'ar-test').stoppedBecause))"
  # fleet #471 (ruling 9): the empty-frontier text ends '...); the watchdog wakes you.' when no suspension stands.
  Assert-True ((Get-Continue -Name 'ar-test').stoppedBecause -match "; the watchdog wakes you\.$") "the empty-frontier stop text must end '; the watchdog wakes you.' (got $((Get-Continue -Name 'ar-test').stoppedBecause))"

  # Case 6 (fleet #471, one pass): no proposal awaits a Verdict, but a ticket is on the triage frontier: continue, to propose, record and decide it.
  Write-Utf8 $fixture '[{"number":711,"title":"Unrouted","url":"https://github.com/owner/repo/issues/711","body":"Broken.","createdAt":"2026-09-02T00:00:00.000Z","labels":["bug"],"assignees":[],"comments":[]}]'
  $out6 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 2) "a ticket on the triage frontier must continue the arbiter: exit $lastExit :: $out6"
  Assert-True ($out6 -match 'triage frontier:' -and $out6 -match 'decide through the verdict door' -and $out6 -match 'triage \(propose, record, then decide through the verdict door\) #711') "the continuation must name the ticket and the one-pass loop :: $out6"
  Assert-True ((Get-Continue -Name 'ar-test').continuedBecause -notmatch '^verdict frontier') 'with no proposal awaiting a Verdict the reason is the triage frontier'
  Assert-True ($out6 -match 'Record each proposal right after the gh call that posted it, then decide it through the verdict door') "the arbiter's continue hint must say to record the proposal and then decide it through the door :: $out6"
  # fleet #471 (review): the arbiter's continue text ends with the record, then the verdict, then the next one, then stop.
  Assert-True ($out6 -match "record it with 'node .{0,200}record', decide it with 'node .{0,200}verdict', and take the next one; stop when these are done; the next turn re-reads the frontier") "the arbiter's continue text must name record, then verdict, then take the next one and stop :: $out6"

  # Case 7 (fleet #471): PAUSE stops the arbiter before anything is read, with a ticket waiting.
  Write-Utf8 "$testRoot\state\PAUSE" 'x'
  Run-Stop -Name 'ar-test' -Role 'arbiter' | Out-Null
  Assert-True ($lastExit -eq 0 -and (Get-Continue -Name 'ar-test').stoppedBecause -eq 'PAUSE set') "PAUSE must stop the arbiter (exit $lastExit, got $((Get-Continue -Name 'ar-test').stoppedBecause))"
  Remove-Item "$testRoot\state\PAUSE"

  # Case 8 (fleet #471): a suspended Arbiter still works the triage frontier (it proposes), and the continuation says it is suspended.
  Write-Utf8 "$testRoot\state\flags\arbiter-suspended-test" 'x'
  $out8 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 2 -and $out8 -match '#711' -and $out8 -match 'suspended') "a suspended arbiter with a ticket must continue and say it is suspended: exit $lastExit :: $out8"
  # fleet #471 (ruling 9): with the flag standing the continue text says 'then stop;' (not 'decide it with') and ends with the suspension note.
  $reason8 = (Get-Continue -Name 'ar-test').continuedBecause
  Assert-True ($reason8 -match "record it with 'node .{0,200}record', then stop; the next turn re-reads the frontier\. The Arbiter is suspended") "a suspended arbiter's continue text must say ', then stop;' before the suspension note (got $reason8)"
  Assert-True ($reason8 -notmatch "decide it with") "a suspended arbiter's continue text must not say 'decide it with' (got $reason8)"
  Assert-True ($reason8.EndsWith("waits for Cory's Approved")) "a suspended arbiter's continue text must end with the suspension note (got $reason8)"
  Remove-Item "$testRoot\state\flags\arbiter-suspended-test"

  # Case 9 (fleet #471, ruling 9): a suspended arbiter with an empty frontier stops, and its stop text reads '...); the watchdog
  # wakes you.' followed by the suspension note.
  Write-Utf8 "$testRoot\state\flags\arbiter-suspended-test" 'x'
  Write-Utf8 $fixture '[]'
  $out9 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 0) "a suspended arbiter with an empty frontier must stop: exit $lastExit :: $out9"
  $stopped9 = (Get-Continue -Name 'ar-test').stoppedBecause
  Assert-True ($stopped9 -match 'triage frontier empty' -and $stopped9.Contains('); the watchdog wakes you. The Arbiter is suspended (state/flags/arbiter-suspended-test stands; only Cory removes it)')) "the suspended empty-frontier stop text must read '); the watchdog wakes you.' then the suspension note (got $stopped9)"
  Remove-Item "$testRoot\state\flags\arbiter-suspended-test"

  # Case 10 (fleet #471, addendum C): the frontier holds one approval and nothing to propose, escalate or return. The Arbiter is told
  # to finalize it and then stop; it is not told to decide through the door (there is nothing of its own to decide).
  Write-Utf8 $fixture '[{"number":710,"title":"Proposed","url":"https://github.com/owner/repo/issues/710","body":"Body of the ticket","createdAt":"2026-09-02T00:00:00.000Z","labels":["triage-proposed"],"assignees":[],"comments":[{"id":"p710","url":"https://x/p710","author":"fleet-bot","body":"## Triage proposal (advisory)","createdAt":"2026-09-10T00:00:00.000Z"},{"id":"a710","url":"https://x/a710","author":"cory-owner","body":"Approved","createdAt":"2026-09-10T00:05:00.000Z"}]}]'
  $out10 = Run-Stop -Name 'ar-test' -Role 'arbiter'
  Assert-True ($lastExit -eq 2) "an approval to finalize must continue the arbiter: exit $lastExit :: $out10"
  $reason10 = (Get-Continue -Name 'ar-test').continuedBecause
  Assert-True ($reason10.Contains('finalize approved or endorsed #710')) "the continuation must name the approval to finalize (got $reason10)"
  Assert-True ($reason10 -match "record it with 'node .{0,200}record', then stop; the next turn re-reads the frontier") "with only an approval the arbiter is told ', then stop;' (got $reason10)"
  Assert-True ($reason10 -notmatch "decide it with") "with only an approval the arbiter is not told to decide through the door (got $reason10)"

  Write-Output 'stop hook principal tests passed'
} finally {
  foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  $resolved = [IO.Path]::GetFullPath($testRoot)
  $expectedPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()) + 'fleet-stop-hook-principal-test-'
  if ($resolved.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Directory]::Exists($resolved)) {
    [IO.Directory]::Delete($resolved, $true)
  }
}
