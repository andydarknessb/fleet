# Stop hook for fleet sessions.
# 1) Every fleet session: write a heartbeat.
# 2) Project leads only: exit 2 (keep going) while there is actionable work and no PAUSE.
#    "Actionable" = a non-draft fleet PR awaiting review, or an assignment-planner frontier issue
#    (bin/assignment.js: ready, open, unassigned, unblocked, not a spec (no open sub-issues, no spec label: uncut or done), not ready-for-human, not haiku-rehearsal,
#    not excluded, not reserved) with a free cap + IC slot.
$ErrorActionPreference = 'SilentlyContinue'
. "$PSScriptRoot\..\bin\check-policy.ps1"
$raw = [Console]::In.ReadToEnd()
$inp = $null
try { $inp = $raw | ConvertFrom-Json } catch {}
$home_ = $env:FLEET_HOME; $name = $env:FLEET_NAME; $role = $env:FLEET_ROLE; $tenant = $env:FLEET_TENANT
if (-not $home_ -or -not $name) { exit 0 }
$utf8 = New-Object System.Text.UTF8Encoding $false
$now = (Get-Date).ToUniversalTime().ToString('o')

# --- heartbeat ---
$sid = $null; $sha = $false
if ($inp) { $sid = $inp.session_id; $sha = [bool]$inp.stop_hook_active }
$hb = @{ name = $name; role = $role; tenant = $tenant; sessionId = $sid; at = $now; stopHookActive = $sha }
[IO.File]::WriteAllText("$home_\state\heartbeats\$name.json", ($hb | ConvertTo-Json -Compress), $utf8)

if ($role -notin @('project-lead', 'principal', 'arbiter')) { exit 0 }

# --- project lead, principal and arbiter continuation ---
function ConvertFrom-JsonArray { param($Raw) try { $o = ($Raw | Out-String | ConvertFrom-Json); if ($null -eq $o) { return @() }; return @($o) } catch { return @() } }
$counterPath = "$home_\state\continue\$name.json"
$count = 0; $lastReason = ''; $total = 0
if (Test-Path $counterPath) {
  try { $c = Get-Content $counterPath -Raw -Encoding UTF8 | ConvertFrom-Json; $count = [int]$c.count; $lastReason = "$($c.continuedBecause)"; $total = [int]$c.total } catch {}
}
function Stop-Now {
  param($reason)
  [IO.File]::WriteAllText($counterPath, (@{ count = 0; total = 0; lastAt = $now; stoppedBecause = $reason } | ConvertTo-Json -Compress), $utf8)
  exit 0
}
function Continue-With {
  param($reason)
  # The loop guard counts CONSECUTIVE continuations for the SAME reason (a review that takes 12 turns is fine;
  # 30 turns of "launch #111" without launching it is a loop). An absolute ceiling catches reason-hopping.
  $key = ($reason -replace '\d+ cap slot.*$', '')
  if ($key -eq $script:lastKey) { $script:count++ } else { $script:count = 1 }
  $script:total++
  [IO.File]::WriteAllText($counterPath, (@{ count = $script:count; total = $script:total; lastAt = $now; continuedBecause = $key } | ConvertTo-Json -Compress), $utf8)
  $hint = if ($role -eq 'principal') { "If a ticket should not be triaged by you, say so in your status file; the frontier drops it once it is routed, held, or assigned to the owner, unless it carries Cory's own Re-propose, which you answer." } elseif ($role -eq 'arbiter') { "Record each proposal right after the gh call that posted it, then decide it through the verdict door: every proposal gets exactly one verdict, and one you cannot decide is an 'escalated' verdict, never a skipped one." } else { "If you judge an issue not launchable, hold it as agents/project-lead.md says (fleet #408, #406): a wait on another ticket of this tenant still in flight is a Frontier exclusion rechecked on its merge (exclusions.js add ... --recheck-event state-merged --recheck-issue <m>), a wait on an issue the fleet is not working is one rechecked on its close (--recheck-event issue-closed --recheck-issue <m>), and any other hold goes in state/skip/$tenant.json with a reason and its exclusion beside it. Either way this hook stops asking." }
  [Console]::Error.WriteLine("[fleet stop hook] Keep working: $reason (same-reason continuation $script:count/30, total $script:total/100 since last natural stop). $hint")
  exit 2
}
$script:lastKey = $lastReason

if (Test-Path "$home_\state\PAUSE") { Stop-Now 'PAUSE set' }
if ($count -ge 30 -or $total -ge 100) {
  $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
  $esc = @{ at = $now; from = $name; kind = 'loop-guard'; detail = "$role continued $count times for the same reason ('$lastReason'), $total in total, without a natural stop; possible loop" }
  [IO.File]::WriteAllText("$home_\state\escalations\$stamp-$name.json", ($esc | ConvertTo-Json -Compress), $utf8)
  Stop-Now "loop guard tripped (same-reason $count, total $total); escalation filed"
}
$t = $null
try { $t = Get-Content "$home_\tenants\$tenant.json" -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
if (-not $t) { Stop-Now 'no tenant file' }

# --- principal (ADR 0011, fleet #38): continue while the triage frontier is non-empty.
# --- bin/triage.js computes it from GitHub facts, the outbox and the triage ledger; an
# --- unreadable frontier stops the session (fail closed), never "frontier empty".
# --- The Arbiter (ADR 0017; the one triage seat since fleet #471) reads it twice: --role arbiter for proposals
# --- awaiting a Verdict, then the triage frontier itself.
if ($role -eq 'principal') { Stop-Now 'the Principal role is retired (fleet #471, one-pass triage): the Arbiter is the triage seat. Do no triage work; this session is to be retired' }
if ($role -eq 'arbiter') {
  $triageNode = $null
  if ($env:FLEET_NODE_PATH) { if (Test-Path -LiteralPath $env:FLEET_NODE_PATH -PathType Leaf) { $triageNode = $env:FLEET_NODE_PATH } }
  else { $triageCmd = Get-Command node -ErrorAction SilentlyContinue; if ($triageCmd) { $triageNode = $triageCmd.Source } }
  if (-not $triageNode) { Stop-Now 'node not found; the triage frontier cannot be computed, proposing nothing' }
  function Read-TriageFrontier {
    param([string[]]$RoleArgs)
    $triageArgs = @('frontier', '--root', $home_, '--tenant', $tenant) + @($RoleArgs)
    if ($env:FLEET_TRIAGE_ISSUES_FIXTURE) { $triageArgs += @('--fixture', $env:FLEET_TRIAGE_ISSUES_FIXTURE) }
    $triageRaw = ''; $triageExit = 1; $out = $null
    try { $triageRaw = & $triageNode "$home_\bin\triage.js" @triageArgs 2>&1 | Out-String; $triageExit = $LASTEXITCODE } catch { $triageRaw = "$($_.Exception.Message)" }
    if ($triageExit -eq 0) { try { $out = ("$triageRaw".Trim() -split "`n")[-1] | ConvertFrom-Json } catch { $out = $null } }
    if ($triageExit -ne 0 -or -not $out) {
      $triageSnippet = ("$triageRaw" -replace '\s+', ' ').Trim()
      if ($triageSnippet.Length -gt 200) { $triageSnippet = $triageSnippet.Substring(0, 200) }
      Stop-Now "triage frontier unreadable (triage.js exit ${triageExit}; $triageSnippet); proposing nothing"
    }
    return $out
  }
  # fleet #471 (one-pass triage): the Arbiter is the one triage seat. Its own proposals that still await a Verdict come
  # first (a turn that ended between the proposal and the door); then it works the triage frontier the Principal had.
  $seatNote = ''
  if ($role -eq 'arbiter') {
    $verdictOut = Read-TriageFrontier @('--role', 'arbiter')
    $awaiting = @($verdictOut.eligible)
    if ($awaiting.Count -gt 0) {
      $verdicts = @($awaiting | ForEach-Object { "#$($_.number)" })
      Continue-With "verdict frontier: proposals awaiting your Verdict $($verdicts -join ', ') (oldest first). Re-read each cited premise, decide, post through 'node $($home_ -replace '\\', '/')/bin/triage.js verdict', then stop; the next turn re-reads the frontier"
    }
    if ($verdictOut.paused) { Stop-Now 'PAUSE set; the watchdog wakes you' }
    if ($verdictOut.suspended) { $seatNote = " The Arbiter is suspended (state/flags/arbiter-suspended-$tenant stands; only Cory removes it): propose and record, post no verdict; a proposal then waits for Cory's Approved" }
  }
  $frontierOut = Read-TriageFrontier @()
  $eligible = @($frontierOut.eligible)
  if ($eligible.Count -gt 0) {
    $approvals = @($eligible | Where-Object { $_.kind -in @('approval', 'endorsement') } | ForEach-Object { "#$($_.number)" })
    $returned = @($eligible | Where-Object { $_.kind -eq 'returned' } | ForEach-Object { "#$($_.number)" })
    $escalations = @($eligible | Where-Object { $_.kind -eq 'escalation' } | ForEach-Object { "#$($_.number)" })
    $proposeNow = @($frontierOut.proposeNow | ForEach-Object { "#$_" })
    $afterRecord = if ($role -eq 'arbiter' -and -not $seatNote -and ($proposeNow.Count + $escalations.Count + $returned.Count) -gt 0) { "decide it with 'node $home_\bin\triage.js verdict', and take the next one; stop when these are done" } else { 'then stop' }
    $proposeVerb = if ($role -eq 'arbiter') { 'triage (propose, record, then decide through the verdict door)' } else { 'propose triage for' }
    $parts = @()
    if ($approvals.Count -gt 0) { $parts += "finalize approved or endorsed $($approvals -join ', ')" }
    if ($returned.Count -gt 0) { $parts += "re-propose returned $($returned -join ', ') (supersede, answer each numbered reason)" }
    if ($escalations.Count -gt 0) { $parts += "rule on escalation(s) $($escalations -join ', ')" }
    if ($proposeNow.Count -gt 0) { $parts += "$proposeVerb $($proposeNow -join ', ') (at most $($frontierOut.cap) this turn of $($frontierOut.counts.tickets) waiting)" }
    Continue-With "triage frontier: $($parts -join '; '). Post on the issue first, record it with 'node $home_\bin\triage.js record', $afterRecord; the next turn re-reads the frontier.$seatNote"
  }
  Stop-Now "triage frontier empty (issues=$($frontierOut.counts.issues), skipped=$(@($frontierOut.skipped).Count), consumed through $($frontierOut.consumedThrough)); the watchdog wakes you.$seatNote"
}

try { $checkPolicy = Get-TenantCheckPolicy $t } catch { Stop-Now "invalid tenant check policy: $($_.Exception.Message)" }
$owner, $repoName = $t.github -split '/'

# --- PRs awaiting review (checked first: cheapest, highest value) ---
# Actionable = open, non-draft, fleet-prefixed, NOT held by the lead (state/skip/<tenant>.json "prs"), with no
# ciGates check still pending or failed (fleet#380), AND (fleet#51) whose Work record is in `review`. `review-policy.js record --kind
# formal` reads the record, which the PR watcher advances on its tick, so a PR that is green on live GitHub while
# its record is still `ci-wait` is one the gate refuses (INVALID_REVIEW_STATE); the hook and the gate now share
# one clock. Such a PR is named as lagging, never offered. Under state/flags/pr-watch-off the records do not
# advance and the live verdict decides; a PR with no Work record keeps the live verdict, labelled.
$skipAll = $null
$skipPath = "$home_\state\skip\$tenant.json"
if (Test-Path $skipPath) { try { $skipAll = Get-Content $skipPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
$heldPrs = @{}
if ($skipAll -and $skipAll.prs) { foreach ($p in $skipAll.prs.PSObject.Properties) { $heldPrs[[int]$p.Name] = $p.Value } }
$watchOff = Test-Path "$home_\state\flags\pr-watch-off"
$recordsByPr = @{}
if (-not $watchOff) {
  try {
    $activeWork = Get-Content "$home_\state\work\active.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($r in $activeWork.records.PSObject.Properties) {
      $rec = $r.Value
      if ($rec.github -and $rec.github.prNumber) { $recordsByPr[[int]$rec.github.prNumber] = $rec }
    }
  } catch {}
}
$prRaw = & gh pr list -R $t.github --state open --limit 100 --json number,isDraft,headRefName,statusCheckRollup 2>$null
$unparked = @(); $awaiting = @(); $waitingOnCi = @(); $held = @(); $watchedFindings = @(); $recordLag = @(); $noRecord = @(); $failed = @(); $failedNamed = @()
foreach ($pr in (ConvertFrom-JsonArray $prRaw)) {
  if ($pr.isDraft -or -not $pr.headRefName.StartsWith($t.branchPrefix)) { continue }
  $n = [int]$pr.number
  if ($heldPrs.ContainsKey($n)) {
    # A PR held for Cory whose Work record is still in review reads as fleet work to the watchdog (fleet-dead):
    # the lead parks the record with review-policy.js hold, never ends its turn on the skip entry alone.
    if (-not $watchOff -and $recordsByPr.ContainsKey($n) -and "$($recordsByPr[$n].state)" -eq "review") { $unparked += "#$n ($($recordsByPr[$n].id) revision $($recordsByPr[$n].revision))" }
    $held += $n; continue
  }
  $checkState = Get-CheckPolicyEvaluation $checkPolicy @($pr.statusCheckRollup)
  foreach ($finding in $checkState.WatchedFindings) { $watchedFindings += "#$n/$($finding.Name)=$($finding.Conclusion)" }
  if ($checkState.GatePending.Count -gt 0) { $waitingOnCi += $n; continue }
  # fleet#380: a failed gate with nothing pending is not settled, so it never joins the settled or lagging lists. It
  # continues the lead where a green PR would (record in review, no record, pr-watch-off: the hook is its only lasting
  # pointer); in any other record state it is named only (in ci-wait the checks-failed wake points the lead at it).
  if ($checkState.GateFailures.Count -gt 0) {
    $gates = @($checkState.GateFailures | ForEach-Object { "$($_.Name)=$($_.Conclusion)" }) -join ', '
    if ($watchOff -or -not $recordsByPr.ContainsKey($n) -or "$($recordsByPr[$n].state)" -eq 'review') { $failed += "#$n ($gates)" }
    else { $failedNamed += "#$n ($gates, record $($recordsByPr[$n].state))" }
    continue
  }
  if (-not $watchOff) {
    if ($recordsByPr.ContainsKey($n)) {
      $recordState = "$($recordsByPr[$n].state)"
      if ($recordState -ne 'review') { $recordLag += "#$n (record still $recordState)"; continue }
    } else { $noRecord += $n }
  }
  $awaiting += $n
}
$lagNote = ''
if ($failedNamed.Count -gt 0) { $lagNote += "; PR(s) with a failed gate whose Work record is not in review: $($failedNamed -join ', ')" }
if ($recordLag.Count -gt 0) { $lagNote += "; PR(s) settled on GitHub whose Work record is not yet in review, not reviewable until the watcher's next tick moves it: $($recordLag -join ', ')" }
if ($awaiting.Count -gt 0 -or $failed.Count -gt 0) {
  $parts = @()
  if ($awaiting.Count -gt 0) {
    $reason = "PR(s) awaiting your review with CI settled: #$($awaiting -join ', #')"
    if ($noRecord.Count -gt 0) { $reason += " (no Work record for #$($noRecord -join ', #'): live GitHub verdict, record --kind formal will not find it)" }
    $parts += $reason
  }
  if ($failed.Count -gt 0) { $parts += "PR(s) with a failed gate: $($failed -join ', '), not reviewable: send each back to its IC (gh pr ready --undo) or escalate a second red (agents/project-lead.md)" }
  if ($watchedFindings.Count -gt 0) { $parts += "watched finding(s), not gates: $($watchedFindings -join ', ')" }
  Continue-With "$($parts -join '; ')$lagNote"
}
if ($unparked.Count -gt 0) { Continue-With "held PR(s) whose Work record is still in review: $($unparked -join ', '). If it is reviewed clean and waits only on Cory's merge, park it with 'node $home_\bin\review-policy.js hold --id <record> --expected-revision <revision> --reason <why>' (one-way: it leaves only by his merge); otherwise escalate it with 'work-state.js transition --to escalated' (agents/project-lead.md, Hold and the escalation door), then stop" }

# --- capacity ---
$roster = $null
try { $roster = Get-Content "$home_\state\roster.json" -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
$activeIcs = @()
if ($roster) { $activeIcs = @($roster.sessions | Where-Object { $_.status -eq 'active' -and $_.role -eq 'ic' -and $_.tenant -eq $tenant }) }
$static = Get-Content "$home_\roster.json" -Raw -Encoding UTF8 | ConvertFrom-Json
$cap = [int]$static.cap
# fleet #265: the claude CLI is resolved by bin\_common.ps1 (override, PATH, known npm paths, waiting out an npm
# reinstall), never called bare. A missing CLI or a failed read is NOT an empty fleet (capFree would wrongly be
# the whole cap): stop now, and the next wake re-reads. (Under SilentlyContinue only try/catch sees the throw.)
# -Strict also rejects exit 0 with empty or unparseable output (an unreadable fleet, not an empty one).
$liveRows = @()
try {
  . "$PSScriptRoot\..\bin\_common.ps1"
  $liveRows = @(Get-DaemonSessions -Strict -TimeoutSec 20 -Tries 2 -PollMs 2000)
} catch {
  $agentsError = ("$($_.Exception.Message)" -replace '\s+', ' ')
  Stop-Now "claude CLI unavailable (reinstall in progress?): $agentsError"
}
$liveNames = @($liveRows | ForEach-Object { $_.name })
$rosterNames = @($static.sessions | ForEach-Object { $_.name })
if ($roster) { $rosterNames += @($roster.sessions | Where-Object { $_.status -eq 'active' } | ForEach-Object { $_.name }) }
$liveFleet = @($liveNames | Where-Object { $rosterNames -contains $_ -and -not (Test-CapExempt "$_") })
$capFree = $cap - $liveFleet.Count
$icFree = [int]$t.maxIcs - $activeIcs.Count
if ($capFree -le 0 -or $icFree -le 0) {
  $msg = "no free slot (capFree=$capFree, icFree=$icFree)"
  if ($waitingOnCi.Count -gt 0) { $msg += "; PR(s) waiting on CI gates: #$($waitingOnCi -join ', #') (the watcher records checks-settled and the watchdog wakes you; never poll)" }
  $msg += $lagNote
  if ($held.Count -gt 0) { $msg += "; held PR(s): #$($held -join ', #')" }
  Stop-Now "$msg; ICs will message you"
}

# --- frontier: the assignment planner (bin/assignment.js), the sole decision since ticket 89
# --- retired the Stop hook's own legacy frontier and the parity observation it recorded beside
# --- it (state/assignment/shadow/, ADR 0006). A planner failure launches nothing (fail closed);
# --- it never falls back to a hand-computed frontier.
# Same resolution as _common.ps1 Get-NodeExe: FLEET_NODE_PATH wins, and a wrong one is no node (never a silent PATH fallback).
$nodeExe = $null
if ($env:FLEET_NODE_PATH) { if (Test-Path -LiteralPath $env:FLEET_NODE_PATH -PathType Leaf) { $nodeExe = $env:FLEET_NODE_PATH } }
else { $nodeCmd = Get-Command node -ErrorAction SilentlyContinue; if ($nodeCmd) { $nodeExe = $nodeCmd.Source } }
$plannerFailure = $null
$plannerFrontier = @()
$plannerWarnings = @()
if (-not $nodeExe) {
  $plannerFailure = 'node not found; the assignment planner cannot be computed'
} else {
  $frontierArgs = @('frontier', '--root', $home_, '--tenant', $tenant)
  if ($env:FLEET_GITHUB_ISSUES_FIXTURE) { $frontierArgs += @('--fixture', $env:FLEET_GITHUB_ISSUES_FIXTURE) }
  try {
    $frontierRaw = & $nodeExe "$home_\bin\assignment.js" @frontierArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { $plannerFailure = ($frontierRaw -replace '\s+', ' ').Trim() }
    else {
      $planner = $null
      try { $planner = ("$frontierRaw".Trim() -split "`n")[-1] | ConvertFrom-Json } catch { $planner = $null }
      if (-not $planner -or $null -eq $planner.PSObject.Properties['eligible']) { $plannerFailure = 'bin/assignment.js frontier produced no report' }
      else {
        $plannerFrontier = @($planner.eligible | ForEach-Object { [int]$_.number })
        # fleet #391: a body "Blocked by" line that no GitHub link backs is named on a frontier ticket; it warns, it never blocks.
        if ($planner.PSObject.Properties['warnings']) { $plannerWarnings = @($planner.warnings | Where-Object { $plannerFrontier -contains [int]$_.issue } | ForEach-Object { "#$($_.issue) body names #$(@($_.numbers) -join ', #') with no GitHub blocked-by link" }) }
      }
    }
  } catch { $plannerFailure = "$($_.Exception.Message)" }
}
if ($plannerFailure) {
  # Fail closed AND visible: the lead stops looking launchable, so the supervisor line
  # must hear it. One open escalation of this kind per lead; the digest and dispatcher
  # read state/escalations/.
  $escDir = "$home_\state\escalations"
  $already = @(Get-ChildItem $escDir -Filter "*-$name.json" -ErrorAction SilentlyContinue | Where-Object { try { ((Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).kind -eq 'assignment-planner-failed') } catch { $false } })
  if ($already.Count -eq 0) {
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $esc = @{ at = $now; from = $name; kind = 'assignment-planner-failed'; tenant = $tenant; detail = "the assignment planner failed ($plannerFailure); the project lead launches nothing until it answers" }
    [IO.Directory]::CreateDirectory($escDir) | Out-Null
    [IO.File]::WriteAllText("$escDir\$stamp-$name.json", ($esc | ConvertTo-Json -Compress), $utf8)
  }
  Stop-Now "assignment planner failed ($plannerFailure); launching nothing, escalation filed"
}
$warnNote = if ($plannerWarnings.Count -gt 0) { "; blocker warning: $($plannerWarnings -join '; ') (only a GitHub blocked-by link blocks: add it on GitHub or drop the line)" } else { '' }
if ($plannerFrontier.Count -gt 0) { Continue-With "assignment frontier #$($plannerFrontier -join ', #') (planner: ready, open, unassigned, unblocked, not a spec (no open sub-issues, no spec label: uncut or done), not ready-for-human, not haiku-rehearsal, not excluded, not reserved) with $capFree cap slot(s) and $icFree IC slot(s) free; reserve the head with 'node $home_\bin\assignment.js assign' and launch it with 'assignment.js launch'$lagNote$warnNote" }
$why = "assignment frontier empty"
if ($waitingOnCi.Count -gt 0) { $why += "; PR(s) waiting on CI gates, nothing to do yet: #$($waitingOnCi -join ', #') (the watcher records checks-settled and the watchdog wakes you; never poll)" }
$why += $lagNote
if ($held.Count -gt 0) { $why += "; held PR(s): #$($held -join ', #')" }
Stop-Now "$why; ICs will message you"
