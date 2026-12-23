<#
.SYNOPSIS  Ticket 08a: scheduled shadow supervisor + external page path + launch retry cap.
  Runs the Sentinel's mechanical check WITHOUT -Apply, logs the proposed action set to
  state/sentinel/shadow/ for the 08b parity comparison, and pages Cory (Windows toast +
  a red banner status.ps1 prints first) ONLY when the fleet's self-healing is itself the
  casualty: the check cannot run or report, fleet state is unreadable, the Sentinel
  heartbeat is stale, every static heartbeat is stale, or a launch retry storm is
  detected (>= 2 consecutive failed launches of one name inside a 24h window ->
  skip-hold + one page). While the rostered Sentinel is enabled it never acts on the fleet
  and never pages what the live Sentinel will handle itself. Zero Claude turns.
  Registered by install-watchdog-task.ps1.

  Ticket 08b (live mode): once state/flags/sentinel-off stands (cutover-sentinel.ps1)
  and no Sentinel session is running, the same run IS the supervisor: the check runs
  with -Apply (respawns, retirements, sweeps, rate-limit PAUSE; ledger actor
  'watchdog'), missing static sessions are launched through launch.ps1 -FromRoster
  (never under a PAUSE, and not a dormant Tenant's pl-/pe-/ar- sessions: ticket 386, bin/dormancy.js), a respawn files an escalation
  naming the parent, and check escalations of the configured kinds
  (config/cycle.json supervisor.pageKinds) page once per new name:kind as a banner
  condition plus one escalation file. `blocked` is recorded, never paged: the daemon's
  label is a summary of a session's last line, not a measured wait. The exception (fleet
  #28) is a permission wait: a job whose state.json `needs` starts with "approve " and
  whose updatedAt is older than $permissionWaitMinutes is a session stuck on a
  permission prompt nobody will answer; it pages once per job and files an escalation
  naming the parent, in shadow and live alike (no Sentinel handles it). A Sentinel session
  running under the flag is the double-actor condition: page, stay in shadow.
#>
[CmdletBinding()]
param(
  [switch]$Verify,   # compute and print only: no fleet-state writes, no toast (the shadowed check still fetches)
  [switch]$NoToast,  # write state but never toast (tests)
  [int]$PermissionWaitMinutes = 5   # fleet #28: minutes a --bg session may sit on a permission prompt before it pages (tests lower it)
)

try {
  . "$PSScriptRoot\_common.ps1"
  # Entry point: never inherit a caller's Stop preference - PS 5.1 wraps native stderr
  # in ErrorRecords, and under Stop a mere gh/git stderr line would terminate the run.
  $ErrorActionPreference = 'Continue'
  # Spec fleet #93 / #153 (ADR 0015): the Watchdog pushes `live` and opens
  # branch-diverged pull requests, so its process (and every gh/git/node child it
  # starts) acts as the fleet's own login, exactly as a launched session does. A
  # required identity that is missing or wrong pages once at high priority; the
  # tick keeps supervising locally while its GitHub access fails closed (no
  # fallback to the task's own login: Set-FleetIdentityProcessEnv).
  $identityPlan = Set-FleetIdentityProcessEnv
  if (-not $Verify) { [void](Send-FleetIdentityPageOnce -Plan $identityPlan -Source 'watchdog.ps1' -NoToast:$NoToast) }
  $now = (Get-Date).ToUniversalTime()
  $staleMinutes = 45        # three missed 15-min Sentinel crons; the dispatcher uses the same threshold
  $watchdogConfig = $null; try { $watchdogConfig = (Read-Json "$FleetHome\config\cycle.json").watchdog } catch {}
  if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['staleMinutes']) { $staleMinutes = [int]$watchdogConfig.staleMinutes }   # ticket 75: config/cycle.json watchdog.staleMinutes, default 45
  $healStaleMinutes = 60    # ticket 84: config/cycle.json watchdog.healStaleMinutes, default 60
  if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['healStaleMinutes']) { $healStaleMinutes = [int]$watchdogConfig.healStaleMinutes }
  $busyQuietMinutes = Get-BusyQuietMinutes   # fleet #149: config/cycle.json watchdog.busyQuietMinutes, default 60 (Get-BusyStanding)
  $busyStaleMinutes = 120   # fleet #149: sentinel-check's stale-heartbeat respawn threshold; past it a busy row no heal path can act on pages busy-stale
  $healCap = 2              # ticket 84: config/cycle.json watchdog.healCap, default 2 (per session, per 24h)
  if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['healCap']) { $healCap = [int]$watchdogConfig.healCap }
  $healWindowHours = 24
  $pagesConfig = $null; try { $pagesConfig = (Read-Json "$FleetHome\config\cycle.json").pages } catch {}   # ticket 77: pages.priority / pages.defaultPriority
  $fleetDeadRepeatMinutes = 120   # ticket 78: pages.fleetDeadRepeatMinutes, default 120 (two hours)
  if ($pagesConfig -and $pagesConfig.PSObject.Properties['fleetDeadRepeatMinutes'] -and $pagesConfig.fleetDeadRepeatMinutes) { $fleetDeadRepeatMinutes = [int]$pagesConfig.fleetDeadRepeatMinutes }
  # #197: pages.fleetDeadRepeatPriority (emergency|high|normal), default high (config/cycle.json ships emergency since #302); anything else falls back to high so a typo never throws a tick.
  $fleetDeadRepeatPriority = 'high'
  if ($pagesConfig -and $pagesConfig.PSObject.Properties['fleetDeadRepeatPriority'] -and @('emergency', 'high', 'normal') -contains "$($pagesConfig.fleetDeadRepeatPriority)") { $fleetDeadRepeatPriority = "$($pagesConfig.fleetDeadRepeatPriority)" }
  $fullCycleConfig = $null; try { $fullCycleConfig = Read-Json "$FleetHome\config\cycle.json" } catch {}   # ticket 81: recursive scan for keys ending in Until
  $retryCap = 2
  $retryWindowHours = 24    # daemon job history is forever; only recent failures are a storm
  $checkTimeoutSec = 180    # live check measures ~4s; gh/git slowness gets margin, a wedge gets a page
  $deployTimeoutSec = 120   # #113: fetch + one gh call + a fast-forward; bounded so a wedged network cannot wedge the tick
  $cliTimeoutSec = 300      # #336: npm install -g of the pinned CLI; at most 300 s, config/cycle.json watchdog.cliTimeoutSec may only lower it
  if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['cliTimeoutSec'] -and [int]$watchdogConfig.cliTimeoutSec -gt 0) { $cliTimeoutSec = [Math]::Min(300, [int]$watchdogConfig.cliTimeoutSec) }
  # The scheduled task stops watchdog.ps1 at 600 s (install-watchdog-task.ps1); a stop mid-npm would orphan it, so the CLI step
  # gets whatever is left of this budget (config watchdog.tickBudgetSec lowers it; tests do) and defers under 60 s.
  $tickBudgetSec = 540
  if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['tickBudgetSec'] -and [int]$watchdogConfig.tickBudgetSec -gt 0) { $tickBudgetSec = [Math]::Min(540, [int]$watchdogConfig.tickBudgetSec) }
  $frontierTimeoutSec = 15  # ticket 75 review: assignment.js frontier normally answers in ~1-2s; bounded so a wedged gh call cannot wedge the tick
  $permissionWaitMinutes = $PermissionWaitMinutes  # fleet #28: a permission prompt in a --bg session has no approver; ic-1208 sat 12 min unseen

  function Get-HeartbeatAgeMinutes {
    # $null = no heartbeat recorded; unparseable or future-dated (skew) = stale, never fatal.
    param($Name)
    $hb = $null
    try { $hb = Read-Json "$FleetHome\state\heartbeats\$Name.json" } catch { return 99999 }
    if (-not $hb) { return $null }
    $at = ConvertTo-UtcDateTime $hb.at
    if ($null -eq $at) { return 99999 }
    $age = (New-TimeSpan -Start $at -End $now).TotalMinutes
    if ($age -lt -5) { return 99999 }
    return $age
  }

  function Get-OneLine { param($Text, $Max = 200)
    $s = ("$Text" -replace '\s+', ' ').Trim()
    if ($s.Length -gt $Max) { $s = $s.Substring(0, $Max) + '...' }
    return $s
  }

  # --- ticket 77 (ADR 0012): resolve a condition's page priority. The ruling
  # --- (issue-74.md) is hardcoded as the default so a bare fixture with no
  # --- config/cycle.json still routes correctly; config/cycle.json pages.priority
  # --- (ticket 76) overrides or adds entries, pages.defaultPriority overrides the
  # --- normal fallback. Matched the way Test-CapExempt already matches
  # --- cap.exemptNamePrefixes: a map key is a match when it is a PREFIX of the
  # --- kind string (permission-wait:<name>:<job> starts with permission-wait).
  # --- For an `escalation:<name>:<kind>` condition the caller passes the
  # --- escalation's own kind (branch-diverged, stray, ...), never the dedupe
  # --- key with its `escalation:` prefix, or a ruled kind riding inside that
  # --- prefix would silently miss its own map entry. Longest prefix wins so a
  # --- specific kind is never shadowed by a shorter one.
  # ---
  # --- Every kind the Watchdog can build today, on purpose (tests/watchdog.tests.ps1
  # --- walks this list): fleet-dead=high (#197), permission-wait=high, launch-retry=high,
  # --- branch-diverged=high, human-wait=normal (all ADR 0012-ruled, human-wait by
  # --- Cory's 2026-09-18 heal ruling); sentinel-stale, check-failed,
  # --- state-unreadable, double-actor, and the check-escalation kinds stray,
  # --- cap-exceeded, ic-vanished, pr-lookup-failed, blocked, orphan-late-session (#252),
  # --- ic-dead-before-ack (#253), reservation-stranded (#256) and cleanup-pending (#265) default to normal - none
  # --- of these is a Cory decision the ADR names, so falling to pages.defaultPriority
  # --- is the reasoned choice, not a silent gap. respawn-loop (#257: a live session that
  # --- keeps being respawned with no turn in between; the check holds the next respawn) is
  # --- normal: nothing is being killed, it needs a look. respawn-loop-down (#257: a session
  # --- with no process that keeps going down and is respawned anyway) is high: it is dying
  # --- over and over and needs a human. ic-first-turn-stale
  # --- (#257 Gap A: an IC alive but its first turn never ended) is normal: the check
  # --- respawns it itself once state/flags/ic-cleanup-live stands. state-escalated, state-hold and
  # --- merge-review-wake belong to the Notifier (#79) and never reach this function
  # --- from here.
  # 2026-09-18 QA (merge seam #87/#77): 'sync-refused' joins the hardcoded
  # default alongside 'branch-diverged' - both are ADR-ruled high, and a bare
  # fixture with no config/cycle.json pages.priority override must still route
  # a refused push to high, not fall through to 'normal'.
  # #113: a deploy refusal is normal priority (ADR 0013), whatever defaultPriority says.
  # fleet #149: busy-stale (a stale busy session no heal path can act on) is normal too.
  # ticket 453: planner-failed (the frontier planner could not answer for a tenant) is normal: a Page, never a heal.
  # ticket 453: triage-frontier-unreadable (the Principal's or Arbiter's triage frontier failed where its wake would act) is normal too.
  # fleet #136: watcher-stale is high: a dead PR watcher stalls every unit silently.
  # fleet #359: wake-failed (a wake whose rotate.ps1 outcome is failed: no live-roster entry, a replacement launch that failed) is high: a stopped control-plane session stalls its tenant.
  # fleet #274: sync-unattested (a release tip that only lacks the fleet-review status; normal, and held
  # back by pages.minAgeMinutes until it has stood 60 min) and sync-blocked (a required check failed on the
  # release tip; high), sync-stalled (one sha waited on checks past watchdog.syncStallMinutes; normal).
  # sync-refused now means an unexplained refusal and stays high.
  # fleet #232: config-invalid (a pages.priority value that is not emergency|high|normal) is normal;
  # a bad priority is reported, never paged louder than the thing it broke.
  # #197: fleet-dead is high (ADR 0012 as amended: a dead fleet costs throughput, not users);
  # its one repeat reads pages.fleetDeadRepeatPriority (default high; the shipped config sets emergency, #302) so it can return to
  # high or emergency by config alone. Dead-man silence stays emergency (config/cycle.json).
  $script:DefaultPagePriority = @{ 'fleet-dead' = 'high'; 'permission-wait' = 'high'; 'launch-retry' = 'high'; 'branch-diverged' = 'high'; 'sync-refused' = 'high'; 'sync-unattested' = 'normal'; 'sync-stalled' = 'normal'; 'sync-blocked' = 'high'; 'watcher-stale' = 'high'; 'wake-failed' = 'high'; 'human-wait' = 'normal'; 'deploy-refused' = 'normal'; 'busy-stale' = 'normal'; 'planner-failed' = 'normal'; 'triage-frontier-unreadable' = 'normal'; 'config-invalid' = 'normal'; 'orphan-late-session' = 'normal'; 'ic-dead-before-ack' = 'normal'; 'reservation-stranded' = 'normal'; 'respawn-loop' = 'normal'; 'respawn-loop-down' = 'high'; 'cleanup-pending' = 'normal'; 'ic-first-turn-stale' = 'normal'; 'stall' = 'normal' }
  function Get-PagePriority {
    param([string]$Kind, $PagesConfig)
    $map = @{}
    foreach ($k in $script:DefaultPagePriority.Keys) { $map[$k] = $script:DefaultPagePriority[$k] }
    $default = 'normal'
    if ($PagesConfig) {
      if ($PagesConfig.PSObject.Properties['priority'] -and $PagesConfig.priority) {
        foreach ($p in $PagesConfig.priority.PSObject.Properties) { if ($script:PagePriorityValues.ContainsKey("$($p.Value)")) { $map[$p.Name] = "$($p.Value)" } }
      }
      if ($PagesConfig.PSObject.Properties['defaultPriority'] -and $PagesConfig.defaultPriority -and $script:PagePriorityValues.ContainsKey("$($PagesConfig.defaultPriority)")) { $default = "$($PagesConfig.defaultPriority)" }
    }
    $best = $null; $bestLen = -1
    foreach ($k in $map.Keys) {
      if ($k -and "$Kind".StartsWith($k) -and $k.Length -gt $bestLen) { $best = $map[$k]; $bestLen = $k.Length }
    }
    if ($best) { return $best }
    return $default
  }
  # fleet #232: Get-PagePriority never returns an invalid value (Send-FleetPage's ValidateSet would
  # throw and lose the tick's writes; mirrors notify.js pagePriorityFor and fleetDeadRepeatPriority
  # above). This reports what it skipped, so a typo is surfaced once instead of silently ignored.
  function Get-InvalidPagePriorities {
    param($PagesConfig)
    if (-not $PagesConfig) { return }
    if ($PagesConfig.PSObject.Properties['priority'] -and $PagesConfig.priority) {
      if ($PagesConfig.priority -isnot [pscustomobject]) {
        # not a map (a bare string, say): the block itself is the finding, not its .Length
        [pscustomobject]@{ key = 'pages.priority'; value = "$($PagesConfig.priority)"; fallback = 'normal'; expect = 'one of emergency|high|normal' }
      } else {
        foreach ($p in $PagesConfig.priority.PSObject.Properties) {
          if (-not $script:PagePriorityValues.ContainsKey("$($p.Value)")) {
            [pscustomobject]@{ key = "pages.priority.$($p.Name)"; value = "$($p.Value)"; fallback = (Get-PagePriority -Kind $p.Name -PagesConfig $PagesConfig); expect = 'one of emergency|high|normal' }
          }
        }
      }
    }
    if ($PagesConfig.PSObject.Properties['defaultPriority'] -and $PagesConfig.defaultPriority -and -not $script:PagePriorityValues.ContainsKey("$($PagesConfig.defaultPriority)")) {
      [pscustomobject]@{ key = 'pages.defaultPriority'; value = "$($PagesConfig.defaultPriority)"; fallback = 'normal'; expect = 'one of emergency|high|normal' }
    }
    # fleet #274: pages.minAgeMinutes.<kind> must be a number of minutes, 0 or more.
    if ($PagesConfig.PSObject.Properties['minAgeMinutes'] -and $null -ne $PagesConfig.minAgeMinutes) {
      if ($PagesConfig.minAgeMinutes -isnot [pscustomobject]) {
        [pscustomobject]@{ key = 'pages.minAgeMinutes'; value = "$($PagesConfig.minAgeMinutes)"; fallback = 'built-in'; expect = 'a map of kind to minutes' }
      } else {
        foreach ($p in $PagesConfig.minAgeMinutes.PSObject.Properties) {
          if (-not (Test-PageMinAgeValue $p.Value)) {
            [pscustomobject]@{ key = "pages.minAgeMinutes.$($p.Name)"; value = "$($p.Value)"; fallback = 'built-in'; expect = 'a number of minutes, 0 or more' }
          }
        }
      }
    }
  }
  # fleet #274: pages.minAgeMinutes.<kind> holds a page back until its condition has stood that many
  # minutes (firstSeen in paged.json); the condition is carried forward undelivered and pages once the
  # age is reached, and never if it clears first. Exact kind match (a grace is deliberate, not a prefix
  # family); a value that is not a non-negative number is reported by Get-InvalidPagePriorities and
  # falls back to the built-in below.
  # ticket 453 review: an unreadable planner or triage frontier pages only once it has stood 20 min, so one GitHub 502 tick never pages.
  $script:DefaultPageMinAge = @{ 'sync-unattested' = 60; 'planner-failed' = 20; 'triage-frontier-unreadable' = 20 }
  function Test-PageMinAgeValue {
    param($Value)
    return (($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) -and $Value -ge 0)
  }
  function Get-PageMinAgeMinutes {
    param([string]$Kind, $PagesConfig)
    $minutes = 0
    if ($script:DefaultPageMinAge.ContainsKey($Kind)) { $minutes = $script:DefaultPageMinAge[$Kind] }
    if ($PagesConfig -and $PagesConfig.PSObject.Properties['minAgeMinutes'] -and $PagesConfig.minAgeMinutes -is [pscustomobject]) {
      $prop = $PagesConfig.minAgeMinutes.PSObject.Properties[$Kind]
      if ($prop -and (Test-PageMinAgeValue $prop.Value)) { $minutes = [double]$prop.Value }
    }
    return $minutes
  }

  # --- ticket 81 (ADR 0012): a passed date, in config or on a Notice, pages once
  # --- (normal priority) and clears when the key or paragraph goes.
  function Find-ExpiredUntilKeys {
    # Walks a parsed JSON object (config/cycle.json) recursively for any property
    # whose name ends in "Until" (case-sensitive: camelCase config keys) and whose
    # string value parses as a UTC date strictly before today - the same
    # date-only "passed" rule hooks/session-start.ps1 already uses for
    # `[until YYYY-MM-DD]` notice paragraphs. $Path accumulates the dotted key
    # path the condition names as its `where`. A value that is not a string, or
    # does not parse as a date, is not a date field: skipped, not an error.
    param($Obj, [string]$Path)
    $found = @()
    if ($null -eq $Obj) { return $found }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
      foreach ($prop in $Obj.PSObject.Properties) {
        $childPath = if ($Path) { "$Path.$($prop.Name)" } else { "$($prop.Name)" }
        # 2026-09-17 QA (fleet #81 review #9): [datetime]::TryParse accepts far more
        # than a date - "1.5" parses as a valid (if bizarre) date/time and false-paged.
        # An ISO date shape gate before ever trying to parse keeps this to what
        # `*Until` config values are actually meant to hold.
        if ("$($prop.Name)".EndsWith('Until') -and ($prop.Value -is [string]) -and ("$($prop.Value)" -match '^\d{4}-\d{2}-\d{2}')) {
          $parsed = [datetime]::MinValue
          if ([datetime]::TryParse("$($prop.Value)", [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$parsed)) {
            if ($now.Date -gt $parsed.ToUniversalTime().Date) { $found += [pscustomobject]@{ where = $childPath; value = "$($prop.Value)" } }
          }
        }
        $found += (Find-ExpiredUntilKeys -Obj $prop.Value -Path $childPath)
      }
    } elseif ($Obj -is [array] -or ($Obj -is [Collections.IList])) {
      for ($i = 0; $i -lt $Obj.Count; $i++) { $found += (Find-ExpiredUntilKeys -Obj $Obj[$i] -Path "$Path[$i]") }
    }
    return $found
  }
  function Find-ExpiredNoticeDates {
    # state/notices/*.md paragraphs whose [until YYYY-MM-DD] has passed and is
    # still in the file - the identical regex and past-date rule
    # hooks/session-start.ps1 uses to drop an expired paragraph from context.
    # This function only READS; it never edits or clears the notice itself.
    #
    # 2026-09-17 QA (fleet #81 review #3): keying on a hash of the WHOLE paragraph
    # meant editing one character of a still-expired paragraph (a typo fix, a
    # clarifying sentence) changed its key, so the old key read as "cleared" and
    # the new one paged again - live state/notices/project-lead.md already carries
    # two expired paragraphs today, both one edit away from a false page. Key on
    # the file, the [until] date itself, and this paragraph's ordinal among
    # paragraphs sharing that same date in that file: stable across edits that
    # leave the date and the paragraph's position alone, still distinct from a
    # same-file, same-date paragraph the file doesn't reorder relative to it.
    $found = @()
    foreach ($noticeFile in @(Get-ChildItem "$FleetHome\state\notices" -Filter *.md -ErrorAction SilentlyContinue)) {
      $raw = ''; try { $raw = Get-Content $noticeFile.FullName -Raw -Encoding UTF8 } catch { continue }
      if (-not $raw -or -not $raw.Trim()) { continue }
      $ordinalByDate = @{}
      foreach ($para in (($raw -replace "`r`n", "`n") -split '\n\s*\n')) {
        $p = $para.Trim(); if (-not $p) { continue }
        if ($p -notmatch '\[until (\d{4}-\d{2}-\d{2})\]') { continue }
        $dateStr = $Matches[1]
        $limit = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($dateStr, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$limit)) { continue }
        $ordinal = 0; if ($ordinalByDate.ContainsKey($dateStr)) { $ordinal = $ordinalByDate[$dateStr] }
        $ordinalByDate[$dateStr] = $ordinal + 1
        if ($now.Date -gt $limit.Date) { $found += [pscustomobject]@{ where = "notice:$($noticeFile.Name):$dateStr#$ordinal"; value = $dateStr } }
      }
    }
    return $found
  }
  function Send-DeadManPing {
    # Ticket 81 (ADR 0012): the off-host dead-man service pages Cory when these
    # pings stop, so this must run at the end of EVERY tick - PAUSE or not - and
    # never fail the tick. state/pages/deadman.url is not committed and Cory has
    # not necessarily written it yet: absent file, empty content, or a failed GET
    # are all recorded here and never thrown. Read fresh every tick (not cached)
    # in case Cory rotates the URL. 5s timeout: this must never be the thing that
    # makes a tick slow.
    $result = [pscustomobject]@{ configured = $false; ok = $null; error = $null }
    # fleet #74: state/pages/deadman.url, else state/secrets/deadman.json pingUrl (Get-FleetDeadManUrl).
    $url = ''
    try { $url = Get-FleetDeadManUrl } catch { $result.error = "dead-man URL unreadable: $(Get-OneLine $_.Exception.Message 150)"; return $result }
    if (-not $url) { return $result }
    $result.configured = $true
    try { $null = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 5; $result.ok = $true }
    catch { $result.ok = $false; $result.error = Get-OneLine $_.Exception.Message 150 }
    return $result
  }

  # --- ticket 75 (ADR 0012): the two predicates the frontier wake already asked,
  # --- lifted so fleet-dead's Test-WorkWaiting can ask the same questions without
  # --- duplicating them. Behavior for the frontier-wake loop's own callers is
  # --- unchanged: same inputs, same silence-on-error shape (evidence/reason).
  # --- The .error field is new and exists only for Test-WorkWaiting, which - unlike
  # --- the wake loop - must fail CLOSED (toward paging) when the planner itself
  # --- could not answer, since a swallowed error there would look like "nothing
  # --- waiting".
  # 2026-09-17 review (fleet #75): a per-tick cache keyed by tenant - Test-WorkWaiting
  # (fleet-dead) and the frontier wake block can both ask this in the same tick, and
  # the answer cannot change mid-tick (LiveRoster/LiveCount/Cap are fixed snapshots
  # taken once above), so the second ask reuses the first's answer instead of
  # spending another assignment.js invocation (QA measured three serial calls
  # ballooning a tick to 61s against a 20s-blocking node shim).
  # fleet #101: Invoke-BoundedExe now lives in _common.ps1 (sentinel-check.ps1 shares it) and records a timeout by name in $script:BoundedTimeouts.
  $script:frontierWaitingCache = @{}
  function Test-FrontierWaiting {
    param($TenantName, $Tenant, $NodeExe, $LiveRoster, $LiveCount, $Cap)
    if ($script:frontierWaitingCache.ContainsKey($TenantName)) { return $script:frontierWaitingCache[$TenantName] }
    $result = [pscustomobject]@{ evidence = @(); issues = @(); reason = ''; error = $null; legacyHolds = @() }
    if (-not $NodeExe) { $result.error = 'node not found'; $script:frontierWaitingCache[$TenantName] = $result; return $result }
    $activeIcs = 0; if ($LiveRoster) { $activeIcs = @($LiveRoster.sessions | Where-Object { $_.status -eq 'active' -and $_.role -eq 'ic' -and $_.tenant -eq $TenantName }).Count }
    $maxIcs = 0; try { $maxIcs = [int]$Tenant.maxIcs } catch {}
    # fleet #406: with no slot the planner is still asked, for the skip-file holds alone: telling the lead about one needs no slot. Its frontier and its failure count only with a slot, as before.
    $noSlot = ($activeIcs -ge $maxIcs -or $LiveCount -ge $Cap)
    if ($noSlot) { $result.reason = "no slot (ICs $activeIcs/$maxIcs, cap $LiveCount/$Cap)" }
    # Bounded (Invoke-BoundedExe: Start-Process + WaitForExit + Kill): a wedged
    # assignment.js (a hung gh call inside it) must not wedge the whole tick. A
    # timeout is recorded as a planner failure - Test-WorkWaiting already fails
    # CLOSED (toward paging) on $result.error, so a hung planner still pages
    # rather than reading as a silent idle tick.
    $frontierArgs = @('frontier', '--root', $FleetHome, '--tenant', $TenantName)
    if ($env:FLEET_GITHUB_ISSUES_FIXTURE) { $frontierArgs += @('--fixture', $env:FLEET_GITHUB_ISSUES_FIXTURE) }
    $bounded = Invoke-BoundedExe -FilePath $NodeExe -ArgumentList (@("$PSScriptRoot\assignment.js") + $frontierArgs) -TimeoutSec $frontierTimeoutSec -Name "node assignment.js frontier $TenantName"
    $plannerError = $null
    if ($bounded.startError) { $plannerError = "assignment.js could not start: $(Get-OneLine $bounded.startError 200)" }
    elseif ($bounded.timedOut) { $plannerError = "assignment.js timed out after ${frontierTimeoutSec}s and was killed" }
    else {
      $frontier = ConvertFrom-LastJsonLine $bounded.stdout
      # ticket 453: a refused or failed planner writes its error JSON to stderr, so the wake reason carries both streams.
      if (-not $frontier) { $plannerError = "assignment.js returned no JSON: $(Get-OneLine "$($bounded.stdout) $($bounded.stderr)" 200)" }
      else {
        $eligible = @(); if ($frontier.PSObject.Properties['eligible']) { $eligible = @($frontier.eligible | ForEach-Object { [int]$_.number }) }
        if (-not $noSlot -and $eligible.Count -gt 0) { $result.evidence += "frontier #$($eligible -join ', #')"; $result.issues = $eligible }
        # fleet #406: a ready ticket held by a skip-file entry with no exclusion is wake evidence for the lead; the wake block applies the 24-hour limit.
        if ($frontier.PSObject.Properties['warnings']) { $result.legacyHolds = @($frontier.warnings | Where-Object { "$($_.code)" -eq 'legacy-hold-unstructured' -and $_.ready }) }
      }
    }
    if ($plannerError -and -not $noSlot) { $result.error = $plannerError }
    $script:frontierWaitingCache[$TenantName] = $result
    return $result
  }

  function Get-WakeLineId {
    # fleet #231: one spelling of an outbox line's identity, shared by the writer of
    # the frontier-wake state and the cooldown compare. "<recordId>#<eventSequence>";
    # a line with no eventSequence falls back to "<recordId>@<at>".
    param($Line)
    if ($Line.PSObject.Properties['eventSequence'] -and "$($Line.eventSequence)" -ne '') { return "$($Line.recordId)#$($Line.eventSequence)" }
    return "$($Line.recordId)@$($Line.at)"
  }

  function Get-WakeTarget {
    # fleet #341: a reaped blocked row (no pid) is at a turn boundary (nothing runs to interrupt) and sentinel-check never respawns blocked, the heal refuses a non-empty needs, and launchNeeded sees the job, so the wake is the only path; any other pid-less state is sentinel-check's respawn.
    param($Daemon, [string]$Name, $QuietMinutes, $Now)
    $row = $Daemon | Where-Object { "$($_.name)" -eq $Name -and $_.pid } | Sort-Object { ConvertTo-UtcDateTime $_.startedAt } -Descending | Select-Object -First 1
    if ($row) { return [pscustomobject]@{ row = $row; standing = (Get-BusyStanding $row -QuietMinutes $QuietMinutes -Now $Now) } }
    $row = $Daemon | Where-Object { "$($_.name)" -eq $Name -and -not $_.pid } | Sort-Object { ConvertTo-UtcDateTime $_.startedAt } -Descending | Select-Object -First 1
    if ($row -and "$($row.state)" -eq 'blocked') { return [pscustomobject]@{ row = $row; standing = [pscustomobject]@{ standing = 'reaped'; reason = 'blocked, process reaped (no pid)'; quietMin = $null } } }
    return $null
  }

  function Get-UnconsumedWakes {
    # $Since bounds "before this lead was launched through the door" (the frontier
    # wake's own use), except a resolution line still in its `to` state (fleet #344) or a
    # checks-failed line whose record is still in `ci-wait` with a failed gate (fleet #374);
    # fleet-dead has no lead session to bound by and passes
    # $null. $ConsumedThrough is the frontier wake's delivery watermark for the
    # tenant, shared so a wake that already woke the lead is not double-counted
    # as fresh work waiting. $SelfActor (fleet #141) drops the decision-needed
    # lines that session wrote itself: a hold or Ruling ask the lead raised is
    # addressed to Cory, and waking the lead for it rotates away the session
    # that asked. A line with no actor (written before #141) still counts.
    # #204: a `resolution` line (a record left escalated or hold) is addressed to the
    # session that raised the decision: `raisedBy` names it. -Recipient lead (the
    # default) takes every line but the Principal's own (`raisedBy` starting `pe-`);
    # -Recipient principal takes only the resolution lines its own escalations earned
    # (the Principal has no escalation door today, its ask is the Triage proposal,
    # ADR 0011, so that branch serves a future door).
    # The lead skips a resolution INTO ci-wait: the PR watcher's checks-settled
    # follows and is the actionable wake, so both would rotate the lead twice.
    # $SelfActor drops a resolution its own session performed. $Details, when
    # given, collects one "<record> <from> -> <to>" per counted resolution so the
    # wake reason can name them. $Lines (fleet #231), when given, collects one
    # { id; at; wake } per counted line so the frontier wake can record by identity
    # what it delivered.
    param($TenantName, [Nullable[datetime]]$Since = $null, [Nullable[datetime]]$ConsumedThrough = $null, [string]$SelfActor = '', [string]$Recipient = 'lead', $Details = $null, $Lines = $null)
    $kinds = @{}
    $outboxPath = "$FleetHome\state\watch\wake-outbox.jsonl"
    if (-not (Test-Path $outboxPath)) { return $kinds }
    # #311: a PR-watcher line the lead cannot act on is not a wake (nor fleet-dead's work waiting). checks-settled
    # counts only while its record is in review: pr-watch moves the record to review before it writes the line, and
    # a newer head that walks it back to ci-wait earns its own settle. A checks-* line whose record has left
    # active.json is about a merged or abandoned unit. checks-failed is never filtered (an idle IC does not watch
    # its own CI; the lead's wake is what reaches it). An unreadable active.json filters nothing.
    $wakeRecords = $null; try { $wakeRecords = (Read-Json "$FleetHome\state\work\active.json").records } catch {}
    foreach ($rawLine in (Get-Content $outboxPath -ErrorAction SilentlyContinue)) {
      if (-not $rawLine) { continue }
      $o = $null; try { $o = $rawLine | ConvertFrom-Json } catch { continue }
      if (-not $o -or -not $o.at -or "$($o.recordId)" -notlike "$TenantName`:*") { continue }
      $atUtc = ConvertTo-UtcDateTime $o.at
      if (-not $atUtc) { continue }
      # fleet #344, #374: a launch is not delivery of a resolution or a failed gate (a fresh session cannot rebuild either); an older line counts while what it reported still stands.
      if ($Since -and $atUtc -le $Since) {
        $sinceRecord = $null; if ($wakeRecords -and $wakeRecords.PSObject.Properties["$($o.recordId)"]) { $sinceRecord = $wakeRecords."$($o.recordId)" }
        $stands = $false
        if ($sinceRecord) {
          if ("$($o.wake)" -eq 'resolution') { $stands = "$($sinceRecord.state)" -eq "$($o.to)" }
          elseif ("$($o.wake)" -eq 'checks-failed') { $stands = "$($sinceRecord.state)" -eq 'ci-wait' -and @($sinceRecord.github.observation.gates.failures | Where-Object { $_ }).Count -gt 0 }
          # fleet #419: an owner-answer stands while the owner's comment still answers an escalation.
          elseif ("$($o.wake)" -eq 'owner-answer') { $stands = "$($sinceRecord.state)" -eq 'escalated' }
        }
        if (-not $stands) { continue }
      }
      if ($ConsumedThrough -and $atUtc -le $ConsumedThrough) { continue }
      if (@('checks-settled', 'checks-failed', 'decision-needed', 'resolution', 'owner-answer') -notcontains "$($o.wake)") { continue }
      $raisedBy = ''; if ($o.PSObject.Properties['raisedBy']) { $raisedBy = "$($o.raisedBy)" }
      if ($Recipient -eq 'principal') { if ("$($o.wake)" -ne 'resolution' -or $raisedBy -notlike 'pe-*') { continue } }
      elseif ("$($o.wake)" -eq 'resolution' -and ($raisedBy -like 'pe-*' -or ($o.PSObject.Properties['to'] -and "$($o.to)" -eq 'ci-wait'))) { continue }
      if ($SelfActor -and @('decision-needed', 'resolution') -contains "$($o.wake)" -and $o.PSObject.Properties['actor'] -and "$($o.actor)" -eq $SelfActor) { continue }
      # fleet #419: an owner-answer counts only while its record is still escalated, like the checks-* lines are filtered here.
      if ($wakeRecords -and (("$($o.wake)" -like 'checks-*') -or ("$($o.wake)" -eq 'owner-answer'))) {
        $wakeRecord = $null; if ($wakeRecords.PSObject.Properties["$($o.recordId)"]) { $wakeRecord = $wakeRecords."$($o.recordId)" }
        if (-not $wakeRecord) { continue }
        if ("$($o.wake)" -eq 'checks-settled' -and "$($wakeRecord.state)" -ne 'review') { continue }
        if ("$($o.wake)" -eq 'owner-answer' -and "$($wakeRecord.state)" -ne 'escalated') { continue }
      }
      $kinds["$($o.wake)"] = [int]$kinds["$($o.wake)"] + 1
      if ($null -ne $Lines) { [void]$Lines.Add([pscustomobject]@{ id = (Get-WakeLineId $o); at = $atUtc; wake = "$($o.wake)" }) }
      if ($null -ne $Details -and "$($o.wake)" -eq 'resolution') { [void]$Details.Add("$($o.recordId) $($o.from) -> $($o.to)") }
    }
    return $kinds
  }

  # 2026-09-17 review (fleet #75): the ruled six waiting states were a
  # hardcoded PowerShell list duplicating bin/work-state.js STATES, so a record
  # in a state that list had never heard of (QA used "quarantined") silently
  # read as no work. This asks work-state.js what it actually knows, once per
  # tick (not once per record), so Test-WorkWaiting can invert the unknown
  # case: a state work-state.js does not recognize at all cannot be trusted as
  # "known, not waiting" and fails CLOSED. $null (node missing, or the query
  # itself failed) means "cannot verify any state" - every caller below treats
  # that the same as an unknown state.
  $script:knownWorkStatesCache = $null; $script:knownWorkStatesFetched = $false
  function Get-KnownWorkStates {
    param($NodeExe)
    if ($script:knownWorkStatesFetched) { return $script:knownWorkStatesCache }
    $script:knownWorkStatesFetched = $true
    if (-not $NodeExe) { return $null }
    try {
      # fleet #101: bounded like the planner call; a timeout leaves the cache $null (unverifiable, fails toward paging).
      $bounded = Invoke-BoundedExe -FilePath $NodeExe -ArgumentList @('-e', 'process.stdout.write(JSON.stringify(require(process.argv[1]).STATES))', "$PSScriptRoot\work-state.js") -TimeoutSec $frontierTimeoutSec -Name 'node work-state.js STATES'
      if ($bounded.timedOut -or $bounded.startError -or $bounded.exitCode -ne 0) { return $null }
      $states = ("$($bounded.stdout)".Trim()) | ConvertFrom-Json
      if ($states) { $script:knownWorkStatesCache = @($states | ForEach-Object { "$_" }) }
    } catch {}
    return $script:knownWorkStatesCache
  }

  function Test-WorkWaiting {
    # Ticket 75 (ADR 0012): is there work waiting for $TenantName - the second
    # half of fleet-dead ("every static heartbeat stale AND work waiting"). Any
    # one of a waiting frontier candidate, an in-flight active record, or an
    # unconsumed wake is enough. hold and escalated (work-state.js
    # DECISION_STATES) never count: a human, not the fleet, owns what happens
    # next for those, and neither do the other known-terminal states (merged,
    # retiring, retired, released, abandoned) - the ruled six are exactly the
    # waiting set AMONG KNOWN states. A record in a state work-state.js does
    # not know at all is unclassifiable, not proof of nothing waiting, and
    # fails CLOSED exactly like an unreadable active.json or a failed planner
    # call already do.
    # fleet #467: an escalated Stall is the owner's too, like hold and escalated: its implementing or revision record does not count.
    param($TenantName, $Tenant, $NodeExe, $LiveRoster, $LiveCount, $Cap, $WakeState)
    $activeWaitStates = @('assigned', 'implementing', 'pr-open', 'ci-wait', 'review', 'revision')
    $active = $null
    try { $active = Read-Json "$FleetHome\state\work\active.json" } catch { return $true }   # exists but unreadable: fail toward paging
    if ($active -and $active.PSObject.Properties['records'] -and $active.records) {
      foreach ($prop in $active.records.PSObject.Properties) {
        $record = $prop.Value
        if ("$($record.tenant)" -ne $TenantName) { continue }
        $state = "$($record.state)"
        if (@('implementing', 'revision') -contains $state -and $WakeState -and $WakeState.stalls -and @($WakeState.stalls.PSObject.Properties | Where-Object { $_.Name.StartsWith("stall:$($prop.Name):") -and $_.Value.escalatedAt }).Count -gt 0) { continue }
        if ($activeWaitStates -contains $state) { return $true }
        $known = Get-KnownWorkStates -NodeExe $NodeExe
        if (-not $known -or ($known -notcontains $state)) { return $true }   # unrecognized (or unverifiable): fail toward paging
      }
    }
    $fw = Test-FrontierWaiting -TenantName $TenantName -Tenant $Tenant -NodeExe $NodeExe -LiveRoster $LiveRoster -LiveCount $LiveCount -Cap $Cap
    if ($fw.error) { return $true }   # a failed planner call cannot prove there is nothing waiting
    if ($fw.evidence.Count -gt 0) { return $true }
    $tenantState = $null; if ($WakeState -and $WakeState.PSObject.Properties['tenants'] -and $WakeState.tenants.PSObject.Properties[$TenantName]) { $tenantState = $WakeState.tenants.$TenantName }
    $consumedThrough = $null; if ($tenantState -and $tenantState.outboxConsumedThrough) { $consumedThrough = ConvertTo-UtcDateTime $tenantState.outboxConsumedThrough }
    # fleet #141: the lead's own decision-needed lines are Cory's to act on, like the hold and escalated records they come from.
    $kinds = Get-UnconsumedWakes -TenantName $TenantName -ConsumedThrough $consumedThrough -SelfActor "pl-$TenantName"
    return ($kinds.Count -gt 0)
  }

  # --- mode (ticket 08b). Shadow while the rostered Sentinel is enabled. Live only when
  # --- state/flags/sentinel-off stands AND no Sentinel session is running: two actors on
  # --- one fleet is the one thing cutover must never produce, so a running Sentinel under
  # --- the flag pages (double-actor) and this run stays in shadow. -Verify never applies.
  $supervisorConfig = $null
  try { $supervisorConfig = (Read-Json "$FleetHome\config\cycle.json").supervisor } catch {}
  # 2026-09-18 QA (merge seam #87/#77): 'sync-refused' joins the hardcoded default
  # so a bare fixture with no config/cycle.json supervisor.pageKinds override
  # still pages a refused push, the same reasoning ticket 77's Get-PagePriority
  # default already documents for its own hardcoded map.
  $pageKinds = @('stray', 'cap-exceeded', 'ic-vanished', 'pr-lookup-failed', 'branch-diverged', 'sync-refused', 'sync-unattested', 'sync-blocked', 'sync-stalled', 'human-wait', 'wake-failed', 'orphan-late-session', 'ic-dead-before-ack', 'reservation-stranded', 'respawn-loop', 'respawn-loop-down', 'cleanup-pending', 'ic-first-turn-stale')
  if ($supervisorConfig -and $null -ne $supervisorConfig.PSObject.Properties['pageKinds']) { $pageKinds = @($supervisorConfig.pageKinds | ForEach-Object { "$_" }) }
  # The mode decision reads the daemon STRICTLY: a glitched (empty) read must not look
  # like "no Sentinel running" and hand the fleet a second actor. Staleness paging
  # below tolerates the empty list as 08a did.
  $daemon = @(); $daemonReadError = ''
  try { $daemon = Get-DaemonSessions -All -Strict } catch { $daemonReadError = "$($_.Exception.Message)" }
  $sentinelOff = Test-SentinelOff
  function Get-SentinelRow { $daemon | Where-Object { "$($_.name)" -eq 'sentinel' -and $_.pid } | Sort-Object { ConvertTo-UtcDateTime $_.startedAt } -Descending | Select-Object -First 1 }
  $sentinelRow = Get-SentinelRow
  $mode = 'shadow'; $modeReason = 'rostered Sentinel enabled'
  if ($sentinelOff) {
    if ($daemonReadError) { $modeReason = "sentinel-off stands but the daemon session list is unreadable ($daemonReadError); staying in shadow" }
    elseif ($sentinelRow) { $modeReason = "sentinel-off stands but a Sentinel session is running (job $($sentinelRow.id)); staying in shadow" }
    elseif ($Verify) { $modeReason = 'sentinel-off stands; -Verify never applies' }
    else { $mode = 'live'; $modeReason = 'sentinel-off stands and no Sentinel session is running' }
  }

  # --- run the mechanical check. In shadow the child writes its report to -ReportPath
  # --- (so the live Sentinel's state/sentinel/last-check.json stays untouched); live, it
  # --- applies and owns that canonical report. Either way the report FILE is the parse
  # --- source: stdout/stderr may carry warnings and must not fail a healthy run or cost
  # --- 08b its parity data. Deleting the file first makes its existence proof of a
  # --- fresh, completed check.
  # fleet #100: -Verify writes nothing under state/, so its report goes to a
  # per-run temp file (removed once read); a fixed name let two concurrent
  # -Verify ticks delete or overwrite each other's report.
  $reportPath = if ($Verify) { Join-Path $env:TEMP "fleet-watchdog-verify-check-$PID-$([guid]::NewGuid().ToString('N')).json" } elseif ($mode -eq 'live') { "$FleetHome\state\sentinel\last-check.json" } else { "$FleetHome\state\watchdog\last-shadow-check.json" }
  if (-not $Verify) { [IO.Directory]::CreateDirectory("$FleetHome\state\watchdog") | Out-Null; [IO.Directory]::CreateDirectory("$FleetHome\state\sentinel") | Out-Null }
  Remove-Item $reportPath -ErrorAction SilentlyContinue
  # --- ticket 386: this tick's dormancy verdict (bin/dormancy.js), written before the check reads it. Removed first, so a failed
  # --- or timed-out evaluation leaves no dormant verdict behind: a missing verdict reads as awake. -Verify writes nothing.
  if (-not $Verify) { Remove-Item "$FleetHome\state\watchdog\dormancy.json" -ErrorAction SilentlyContinue }
  # under Pause every tenant reads awake anyway, and a wedged node must not stall a paused tick (same precedent as the Arbiter skip around line 1424)
  if (-not $Verify -and -not (Test-Paused) -and -not (Test-Path "$FleetHome\state\flags\dormancy-off")) {
    $dormancyNode = $null; try { $dormancyNode = Get-NodeExe } catch {}
    if ($dormancyNode) { $null = Invoke-BoundedExe -FilePath $dormancyNode -ArgumentList @("$PSScriptRoot\dormancy.js", 'snapshot', '--root', $FleetHome) -TimeoutSec 60 -Name 'node dormancy.js snapshot' -KillTree }
  }
  $check = $null; $checkError = ''; $checkExit = $null
  $childOut = [IO.Path]::GetTempFileName(); $childErr = [IO.Path]::GetTempFileName()
  try {
    $applyArgs = if ($mode -eq 'live') { ' -Apply -Actor watchdog' } else { '' }
    $childArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\sentinel-check.ps1`" -ReportPath `"$reportPath`"$applyArgs"
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $childArgs -NoNewWindow -PassThru -RedirectStandardOutput $childOut -RedirectStandardError $childErr
    if (-not $p.WaitForExit($checkTimeoutSec * 1000)) {
      try { $p.Kill() } catch {}
      $checkError = "sentinel-check timed out after ${checkTimeoutSec}s and was killed"
      [void]$script:BoundedTimeouts.Add([pscustomobject]@{ call = 'sentinel-check.ps1'; timeoutSec = $checkTimeoutSec; at = (Now-Iso) })
    } else { $checkExit = $p.ExitCode }
  } catch { $checkError = "sentinel-check could not start: $($_.Exception.Message)" }
  if (-not $checkError) {
    if (Test-Path $reportPath) { try { $check = Read-Json $reportPath } catch {} }
    if (-not $check) {
      $errText = ''; try { $errText = Get-Content $childErr -Raw -ErrorAction SilentlyContinue } catch {}
      $checkError = "exit=$checkExit; no readable report at $reportPath; stderr: $(Get-OneLine $errText)"
    }
  }
  Remove-Item $childOut, $childErr -ErrorAction SilentlyContinue
  if ($Verify) { Remove-Item $reportPath -ErrorAction SilentlyContinue }
  # A live check just respawned or retired sessions; the staleness grace below must read
  # the rows as they are now, not the pre-action snapshot, or the curing tick pages.
  if ($mode -eq 'live') { try { $daemon = Get-DaemonSessions -All -Strict } catch {} }

  # --- self-healing staleness: page only when the healer, not the patient, is down.
  # --- A fresh daemon startedAt is grace for a stale/absent heartbeat: a session just
  # --- relaunched (post-logon recovery, or a deliberate stop + launch) has no first-turn
  # --- heartbeat yet, and paging on the cure would be a false page. PAUSE suppresses
  # --- staleness paging entirely: paused sessions idle by design, and a rate-limit
  # --- pause (59 min) outlasts the staleness threshold.
  $stateErrors = @()
  $paused = Test-Paused
  $static = $null
  try { $static = Get-StaticRoster } catch { $stateErrors += "static roster unreadable: $(Get-OneLine $_.Exception.Message 120)" }
  $staticNames = @()
  # Under sentinel-off the rostered Sentinel is not expected: no sentinel-stale, and
  # fleet-dead is judged over the sessions that are.
  if ($static) { $staticNames = @((Get-ExpectedStaticSessions $static) | ForEach-Object { "$($_.name)" } | Where-Object { $_ }) }
  $staleStatics = @()
  foreach ($n in $staticNames) {
    $age = Get-HeartbeatAgeMinutes $n
    if ($null -ne $age -and $age -le $staleMinutes) { continue }
    $row = $daemon | Where-Object { $_.name -eq $n } | Sort-Object { ConvertTo-UtcDateTime $_.startedAt } -Descending | Select-Object -First 1
    if ($row) {
      $rowStart = ConvertTo-UtcDateTime $row.startedAt
      if ($rowStart -and ((New-TimeSpan -Start $rowStart -End $now).TotalMinutes -le $staleMinutes)) { continue }   # freshly (re)launched; first heartbeat pending
    }
    $shown = -1; if ($null -ne $age) { $shown = [int][Math]::Min($age, 99999) }
    $staleStatics += [pscustomobject]@{ name = $n; ageMin = $shown }
  }
  $sentinelStale = (-not $paused) -and (@($staleStatics | Where-Object { $_.name -eq 'sentinel' }).Count -gt 0)
  $allStaticsStale = (-not $paused) -and ($staticNames.Count -gt 0) -and ($staleStatics.Count -ge $staticNames.Count)

  # --- fleet-dead (ticket 75, ADR 0012): every static heartbeat stale is
  # --- necessary but not sufficient - a session with nothing to do takes no
  # --- turns and its heartbeat goes stale too, and that is not an outage.
  # --- fleet-dead also requires work waiting for at least one tenant.
  # --- Test-WorkWaiting reuses the same frontier and unconsumed-wake predicates
  # --- the frontier wake asks below, so "there is a frontier wake pending" and
  # --- "fleet-dead is pending" never disagree. Computed only when the staleness
  # --- predicate already holds: a healthy fleet must not pay for a planner call
  # --- every tick.
  $nodeExe = $null; try { $nodeExe = Get-NodeExe } catch {}
  $liveRoster = $null; try { $liveRoster = Get-LiveRoster } catch {}
  $cap = 0; try { $cap = [int]$static.cap } catch {}
  $liveCount = @($daemon | Where-Object { $_.pid -and ($staticNames -contains "$($_.name)" -or "$($_.name)" -match '^ic-') -and -not (Test-CapExempt "$($_.name)") }).Count
  $fleetDead = $false
  $idleTick = $false
  if ($allStaticsStale) {
    $wakeStateForDead = $null; try { $wakeStateForDead = Read-Json "$FleetHome\state\watchdog\frontier-wake.json" } catch {}
    $anyWorkWaiting = $false
    $readableTenants = 0
    foreach ($tenantFile in @(Get-ChildItem "$FleetHome\tenants" -Filter *.json -ErrorAction SilentlyContinue)) {
      $tenant = $null; try { $tenant = Read-Json $tenantFile.FullName } catch { continue }
      if (-not $tenant) { continue }
      $readableTenants++
      $tenantName = "$($tenant.name)"; if (-not $tenantName) { $tenantName = $tenantFile.BaseName }
      if (Test-WorkWaiting -TenantName $tenantName -Tenant $tenant -NodeExe $nodeExe -LiveRoster $liveRoster -LiveCount $liveCount -Cap $cap -WakeState $wakeStateForDead) { $anyWorkWaiting = $true; break }
    }
    # 2026-09-17 review (fleet #75): an unreadable tenant config (the only tenant
    # file corrupt) or zero tenant files at all left this loop with nothing to
    # check and $anyWorkWaiting false by default - recording idle and paging
    # nothing even with real work in flight. Zero READABLE tenants (whichever
    # reason) cannot prove nothing is waiting, so it fails CLOSED the same way an
    # unreadable active.json already does in Test-WorkWaiting. A tenant file that
    # IS readable and genuinely has no work waiting is unaffected: this only
    # fires when nothing could be checked at all.
    if (-not $anyWorkWaiting -and $readableTenants -eq 0) { $anyWorkWaiting = $true }
    if ($anyWorkWaiting) { $fleetDead = $true } else { $idleTick = $true }
  }

  # --- launch retry storms: newest-first consecutive 'failed' rows per fleet name,
  # --- counting only rows started inside the window (daemon history never expires,
  # --- and a week-old storm re-paging after Cory lifts its hold would fight the human).
  # --- ticket 453: pe- and ar- sessions count here and in the permission waits below; the trip holds only ic- names.
  $windowStart = $now.AddHours(-$retryWindowHours)
  $fleetPattern = '^(sentinel|pl-[a-z0-9-]+|pe-[a-z0-9-]+|ar-[a-z0-9-]+|ic-[0-9]+)$'
  $retryTrips = @()
  foreach ($g in ($daemon | Where-Object { "$($_.name)" -match $fleetPattern } | Group-Object name)) {
    $rows = @($g.Group | ForEach-Object {
      $ts = ConvertTo-UtcDateTime $_.startedAt
      if ($ts -and $ts -ge $windowStart) { [pscustomobject]@{ row = $_; ts = $ts } }
    } | Sort-Object ts -Descending)
    $streak = 0
    foreach ($r in $rows) { if ("$($r.row.state)" -eq 'failed') { $streak++ } else { break } }
    if ($streak -ge $retryCap) {
      $latest = $rows[0].row
      $js = $null; try { $js = Get-JobState $latest.id } catch {}
      $detail = 'no detail recorded'; if ($js -and $js.detail) { $detail = Get-OneLine $js.detail }
      $retryTrips += [pscustomobject]@{ name = $g.Name; failures = $streak; latestJob = $latest.id; latestAt = $rows[0].ts; detail = $detail }
    }
  }

  # --- permission waits (fleet #28): a running fleet session whose job state `needs`
  # --- an approval ("approve Read: ...") has hit a permission prompt, and a --bg session
  # --- has no one at the prompt. The wait is measured, not read off the tempo label:
  # --- the daemon stops touching state.json while the prompt stands, so updatedAt is
  # --- the start of the wait. The cause today is a model the CLI cannot run in auto
  # --- mode (haiku), refused at launch; this catches the next cause.
  $permissionWaits = @()
  foreach ($row in @($daemon | Where-Object { "$($_.name)" -match $fleetPattern -and "$($_.state)" -notin @('stopped','failed','done') })) {
    $js = $null; try { $js = Get-JobState $row.id } catch {}
    if (-not $js -or -not $js.PSObject.Properties['needs'] -or -not (Test-PermissionPromptNeeds "$($js.needs)")) { continue }
    $since = $null; if ($js.PSObject.Properties['updatedAt']) { $since = ConvertTo-UtcDateTime $js.updatedAt }
    if (-not $since) { continue }
    $waitMin = [Math]::Floor((New-TimeSpan -Start $since -End $now).TotalMinutes)
    if ($waitMin -lt $permissionWaitMinutes) { continue }
    $parentName = ''
    try { $rr = (Get-LiveRoster).sessions | Where-Object { $_.name -eq $row.name } | Select-Object -Last 1; if ($rr) { $parentName = "$($rr.parent)" } } catch {}
    $permissionWaits += [pscustomobject]@{ name = "$($row.name)"; job = "$($row.id)"; parent = $parentName; waitMin = $waitMin; needs = (Get-OneLine "$($js.needs)" 200) }
  }

  # --- busy-stale (fleet #149): the heal paths (the wakes, sentinel-check's stale-heartbeat
  # --- respawn, rotate.ps1's boundary) act on a busy session only once Get-BusyStanding
  # --- reads it as between turns. A busy session whose heartbeat is past the respawn
  # --- threshold and that none of them can act on (job state unreadable, or the job
  # --- itself silent that long mid-turn, e.g. a hung subagent) is visible nowhere but
  # --- staleStatics, so it pages under its own name. Between turns is a candidate too:
  # --- not every such row has a heal path (an IC waiting on its open PR, a static whose
  # --- daemon state is not `working`, the dispatcher), so it pages unless a wake, a
  # --- respawn or a heal acted on that name this tick (filtered where conditions are
  # --- built, after those run). A freshly (re)launched row with no heartbeat yet is not
  # --- stale; PAUSE suppresses it as it does all staleness paging.
  $busyStale = @()
  if (-not $paused) {
    foreach ($row in @($daemon | Where-Object { $_.pid -and "$($_.status)" -eq 'busy' -and "$($_.name)" -match '^(sentinel|pl-[a-z0-9-]+|pe-[a-z0-9-]+|ar-[a-z0-9-]+|ic-[0-9]+)$' })) {
      $bsAge = Get-HeartbeatAgeMinutes "$($row.name)"
      if ($null -ne $bsAge -and $bsAge -le $busyStaleMinutes) { continue }
      $bsStart = ConvertTo-UtcDateTime $row.startedAt
      if ($null -eq $bsAge -and $bsStart -and ((New-TimeSpan -Start $bsStart -End $now).TotalMinutes -le $busyStaleMinutes)) { continue }
      $bs = Get-BusyStanding $row -QuietMinutes $busyQuietMinutes -Now $now
      $silentMidTurn = ($bs.standing -eq 'turn' -and $null -ne $bs.quietMin -and $bs.quietMin -ge $busyStaleMinutes)
      if (@('unreadable', 'background') -notcontains $bs.standing -and -not $silentMidTurn) { continue }
      $bsShown = if ($null -eq $bsAge) { 'never recorded' } else { "$([int][Math]::Min($bsAge, 99999)) min old" }
      $busyStale += [pscustomobject]@{ name = "$($row.name)"; job = "$($row.id)"; standing = $bs.standing; detail = "$($row.name) (job $($row.id)) is busy with its heartbeat $bsShown (threshold $busyStaleMinutes) and no heal path acted: $($bs.reason)" }
    }
  }

  # --- retry cap -> skip-hold for ICs (the third identical attempt never finds the cause).
  # --- Dispositions keep the page honest: our own launch-failed hold means handled (its Page
  # --- stays a condition only while that Page is undelivered); a human's unrelated hold is
  # --- never treated as ours and never overwritten; a CLOSED issue's failures are history.
  # --- fleet #452: state/watchdog/launch-held.json keeps, per tenant/issue, the newest failed
  # --- launch the Watchdog's Hold covers. A lifted Hold stays lifted: a trip only holds an
  # --- issue for a failed launch newer than that one. An unparseable record is moved aside, as a
  # --- corrupt paged.json is, and the tick carries on with no records (fleet #452 review 5b): a lifted
  # --- Hold still inside the window is written once more, the accepted migration cost.
  $heldPath = "$FleetHome\state\watchdog\launch-held.json"
  $held = $null
  try { $held = Read-Json $heldPath } catch {
    if (-not $Verify) { try { Move-Item $heldPath "$heldPath.corrupt-$($now.ToString('yyyyMMddTHHmmssZ'))" -Force } catch {} }
  }
  # An empty, whitespace-only or null file reads as no records (Read-Json gives $null), so it needs no branch.
  if (-not $held) { $held = [pscustomobject]@{} }
  $heldChanged = $false
  # fleet #452: paged.json as this tick found it. A Hold's Page is carried the way every other condition's is:
  # raised while its entry is undelivered and not given up. An unreadable paged.json fails toward paging.
  $pagedNow = $null; $pagedNowUnreadable = $false
  try { $pagedNow = Read-Json "$FleetHome\state\watchdog\paged.json" } catch { $pagedNowUnreadable = $true }
  function Test-LaunchRetryPagePending {
    param([string]$Key)
    if ($pagedNowUnreadable) { return $true }
    $e = $null; if ($pagedNow -and $pagedNow.PSObject.Properties[$Key]) { $e = $pagedNow.PSObject.Properties[$Key].Value }
    return [bool]($e -and $e.PSObject.Properties['attempts'] -and -not $e.deliveredAt -and -not $e.gaveUpAt)
  }
  $tenantFiles = @(Get-ChildItem "$FleetHome\tenants" -Filter *.json -ErrorAction SilentlyContinue)
  $soleTenant = $null; if ($tenantFiles.Count -eq 1) { $soleTenant = [IO.Path]::GetFileNameWithoutExtension($tenantFiles[0].Name) }
  $skipWrites = @()
  $tripEvals = @()
  foreach ($trip in $retryTrips) {
    $ev = [pscustomobject]@{ name = $trip.name; failures = $trip.failures; latestJob = $trip.latestJob; detail = $trip.detail; disposition = 'static-paged'; page = $true }
    if ($trip.name -match '^ic-([0-9]+)$') {
      $issue = $Matches[1]
      $tenant = $soleTenant
      if (-not $tenant) {
        $rosterRow = $null
        try { $rosterRow = (Get-LiveRoster).sessions | Where-Object { $_.name -eq $trip.name } | Select-Object -Last 1 } catch {}
        if ($rosterRow) { $tenant = $rosterRow.tenant }
      }
      if (-not $tenant) {
        $ev.disposition = 'no-tenant-paged'   # the page still carries the trip
      } else {
        $skipPath = "$FleetHome\state\skip\$tenant.json"
        $skip = $null; $skipReadable = $true
        try { $skip = Read-Json $skipPath } catch { $skipReadable = $false }
        if (-not $skipReadable) {
          $ev.disposition = 'skip-unreadable-paged'
        } else {
          if (-not $skip) { $skip = [pscustomobject]@{ issues = [pscustomobject]@{}; prs = [pscustomobject]@{} } }
          if ($null -eq $skip.issues) { $skip | Add-Member -NotePropertyName issues -NotePropertyValue ([pscustomobject]@{}) -Force }
          $existingHold = $null
          if (@($skip.issues.PSObject.Properties.Name) -contains $issue) { $existingHold = "$($skip.issues.$issue)" }
          $heldKey = "$tenant/$issue"
          $heldEntry = $null; if ($held.PSObject.Properties[$heldKey]) { $heldEntry = $held.PSObject.Properties[$heldKey].Value }
          $heldAt = $null; if ($heldEntry) { $heldAt = ConvertTo-UtcDateTime $heldEntry.startedAt }
          # a failed launch newer than the one the Hold covers; a record with no readable time counts as newer (fails toward holding and paging)
          $newer = (-not $heldEntry) -or (-not $heldAt) -or ($trip.latestAt -gt $heldAt)
          if ($existingHold -and $existingHold -match '^launch-failed:') {
            $ev.disposition = 'already-held'; $ev.page = (Test-LaunchRetryPagePending "launch-retry:$($trip.name)")
          } elseif ($existingHold) {
            $ev.disposition = 'held-other-paged'   # a human's hold for another reason: page, never overwrite
          } elseif (-not $newer) {
            # fleet #452: Cory lifted the Hold and nothing newer has failed: not written again, the undelivered Page is still sent
            $ev.disposition = 'lifted'; $ev.page = (Test-LaunchRetryPagePending "launch-retry:$($trip.name)")
          } else {
            $t = $null
            try { $t = Read-Json "$FleetHome\tenants\$tenant.json" } catch {}
            $ghState = ''
            if ($t -and $t.github) {
              try {
                $ghRun = Invoke-BoundedCommand -Command 'gh' -ArgumentList @('issue', 'view', $issue, '-R', $t.github, '--json', 'state') -TimeoutSec 30 -Name "gh issue view $issue"
                if ($ghRun.exitCode -eq 0) { try { $ghState = "$(("$($ghRun.stdout)".Trim() | ConvertFrom-Json).state)" } catch {} }
              } catch {}
            }
            if ($ghState -eq 'CLOSED') {
              $ev.disposition = 'closed-stale'; $ev.page = $false
            } elseif ($ghState) {
              $reason = "launch-failed: $($trip.failures) consecutive failed launches (watchdog $(Now-Iso)); latest job $($trip.latestJob): $($trip.detail). Fix the cause, then lift this hold."
              $skip.issues | Add-Member -NotePropertyName $issue -NotePropertyValue $reason -Force
              if (-not $Verify) { Write-Json $skipPath $skip }
              $skipWrites += [pscustomobject]@{ tenant = $tenant; issue = $issue }
              $ev.disposition = 'held-paged'
            } else {
              $ev.disposition = 'gh-failed-paged'   # fail safe: visible, but no hold on unverified state
            }
          }
          # fleet #452: the newest failure a Hold now covers (already held, or held just now) is the one a later lift is judged against
          if ($newer -and @('already-held', 'held-paged') -contains $ev.disposition) {
            $held | Add-Member -NotePropertyName $heldKey -NotePropertyValue ([pscustomobject]@{ job = "$($trip.latestJob)"; startedAt = $trip.latestAt.ToString('o') }) -Force
            $heldChanged = $true
          }
        }
      }
    }
    $tripEvals += $ev
  }
  # fleet #452: a record whose failure has left the window covers nothing any more (every failure still in it is newer), so it goes and the map cannot grow.
  foreach ($hp in @($held.PSObject.Properties)) {
    $hpAt = ConvertTo-UtcDateTime $hp.Value.startedAt
    if (-not $hpAt -or $hpAt -lt $windowStart) { $held.PSObject.Properties.Remove($hp.Name); $heldChanged = $true }
  }
  # Written after the skip writes above: a Hold with no record is re-recorded next tick (already-held), but a record with no Hold would read as lifted.
  # Guarded like the other state writes: a throw here must not end the tick before its pages and dead-man ping.
  if ($heldChanged -and -not $Verify) { try { Write-Json $heldPath $held } catch {} }

  # --- live supervision (ticket 08b): what the Sentinel session used to do with the
  # --- report. launchNeeded (a name the daemon has no job for) goes through the one
  # --- door; PAUSE launches nothing (the check itself still ran, which is how a
  # --- rate-limit PAUSE gets cleared). A failed launch leaves a failed daemon row, so
  # --- the retry-cap page above is the bound on repeats, as for the Sentinel. A
  # --- respawn files an escalation for the parent: a script cannot message a session,
  # --- so the "re-send its assignment" nudge is visible decision evidence until wake
  # --- delivery is authorized (ticket 09). A respawned dispatcher pages, as before. The
  # --- same job respawned tick after tick (a session that will not stay up) is ONE
  # --- condition: state/watchdog/notified.json holds the respawns of the previous tick,
  # --- and a name:job seen there is neither re-filed nor re-toasted.
  $launches = @(); $notified = @(); $waiting = @(); $healed = @()
  $notifiedPath = "$FleetHome\state\watchdog\notified.json"
  $previouslyNotified = @()
  try { $prevNotified = Read-Json $notifiedPath; if ($prevNotified) { $previouslyNotified = @($prevNotified.PSObject.Properties.Name) } } catch {}
  $currentRespawnKeys = @()
  if ($mode -eq 'live' -and $check) {
    foreach ($need in @($check.launchNeeded)) {
      $name = "$($need.name)"; if (-not $name) { continue }
      $result = [pscustomobject]@{ name = $name; launched = $false; reason = ''; jobId = $null }
      if ($paused) { $result.reason = 'PAUSE set; not launched' }
      else {
        try {
          $raw = & "$PSScriptRoot\launch.ps1" -FromRoster $name -Reason 'launch-needed' 2>&1 | Out-String
          $parsed = ConvertFrom-LastJsonLine $raw
          if ($parsed -and $parsed.PSObject.Properties['launched']) {
            $result.launched = [bool]$parsed.launched
            # fleet #356: the exit-5 JSON's output holds the CLI's own refusal text, which the shadow log used to drop.
            $result.reason = Format-LaunchReason $parsed
            if ($parsed.jobId) { $result.jobId = $parsed.jobId }
          } else { $result.reason = "launch.ps1 returned no JSON: $(Get-OneLine $raw 200)" }
        } catch { $result.reason = "launch.ps1 threw: $(Get-OneLine $_.Exception.Message 200)" }
      }
      $launches += $result
    }
    foreach ($r in @($check.respawned)) {
      $key = "respawned:$($r.name):$($r.jobId)"
      $currentRespawnKeys += $key
      if ($previouslyNotified -contains $key) { $waiting += [pscustomobject]@{ name = "$($r.name)"; kind = 'respawned-again'; detail = "job $($r.jobId) respawned again ($($r.reason)); already notified" }; continue }
      $detail = if ("$($r.reason)" -eq 'process reaped while still on roster') { "$($r.name) was reaped at a turn boundary and respawned (job $($r.jobId)). Parent $($r.parent) must message it if work is waiting." } else { "$($r.name) respawned ($($r.reason); job $($r.jobId)). Parent $($r.parent) must re-send its assignment if it was mid-task." }
      Write-Escalation -From 'supervisor' -Kind 'respawned' -Detail $detail -Name "$($r.name)" -Parent "$($r.parent)" | Out-Null
      # Ticket 77 (ADR 0012): a fault the fleet healed by itself is not a page - the
      # dispatcher-respawn toast that used to fire here is gone. The escalation file
      # and this notified entry are the record; nothing is delivered off-host for it.
      $notified += [pscustomobject]@{ name = "$($r.name)"; kind = 'respawned'; parent = "$($r.parent)"; toastDelivered = $null }
    }
    foreach ($e in @($check.escalate)) {
      if ($pageKinds -notcontains "$($e.kind)") { $waiting += [pscustomobject]@{ name = "$($e.name)"; kind = "$($e.kind)"; detail = Get-OneLine $e.detail 200 } }
    }
  }

  # --- 2026-09-17 QA (fleet #85 review BLOCKER): a no-op respawn (respawnFailed)
  # --- must feed the launch-retry cap exactly as a genuinely failed launch does.
  # --- The daemon-row storm scan below can never see it (a wedged 'working' row
  # --- never becomes a 'failed' daemon row), so it is tracked independently, keyed
  # --- by name, in state/watchdog/respawn-failed.json. The first failure is
  # --- recorded as waiting (the base behavior before ticket 85 at least surfaced
  # --- something); the second inside retryWindowHours trips launch-retry:<name>,
  # --- the same key and priority the daemon-row storm already uses. A later
  # --- successful respawn for the same name clears its count.
  $respawnFailTrips = @()
  $respawnFailStateUnreadable = $false
  if ($mode -eq 'live' -and $check) {
    $respawnFailPath = "$FleetHome\state\watchdog\respawn-failed.json"
    $respawnFailState = $null
    try { $respawnFailState = Read-Json $respawnFailPath } catch { $respawnFailStateUnreadable = $true }
    # 2026-09-18 QA (review 2, MINOR, consistency with heal.json/H9): a corrupt
    # file must fail CLOSED - never reset to empty and overwritten, which would
    # silently drop every session's attempt history and re-arm an unlimited
    # retry. Skip the whole decision this tick; record it on the shadow line.
    if (-not $respawnFailStateUnreadable) {
      if (-not $respawnFailState) { $respawnFailState = [pscustomobject]@{} }
      $respawnFailChanged = $false
      # ticket 453: a launch the door refused with no session counts per name like a failed respawn. A PAUSE is a hold on purpose, not a refusal.
      $launchRefusals = @($launches | Where-Object { -not $_.launched -and "$($_.reason)" -notlike 'PAUSE*' } | ForEach-Object { [pscustomobject]@{ name = $_.name; reason = $_.reason; launchRefused = $true } })
      foreach ($r in @($check.respawned) + @($launches | Where-Object { $_.launched })) {
        $rn = "$($r.name)"
        if ($rn -and $respawnFailState.PSObject.Properties[$rn]) { $respawnFailState.PSObject.Properties.Remove($rn); $respawnFailChanged = $true }
      }
      $respawnFailWindowStart = $now.AddHours(-$retryWindowHours)
      # ticket 453 review: a launch refusal count is consecutive. A tick that did not refuse that name (its launch not asked for, or it started)
      # drops it; a failed respawn keeps its count.
      $refusedNow = @($launchRefusals | ForEach-Object { $_.name })
      # A tick whose sentinel-check child could not read the sessions asked for no launch: it says nothing about refusals, so counts stay.
      $childReadFailed = [bool]($check -and $check.PSObject.Properties['daemonReadError'] -and $check.daemonReadError)
      foreach ($rp in @($respawnFailState.PSObject.Properties)) {
        if (-not $childReadFailed -and $rp.Value -and $rp.Value.PSObject.Properties['launch'] -and $rp.Value.launch -eq $true -and $refusedNow -notcontains $rp.Name) { $respawnFailState.PSObject.Properties.Remove($rp.Name); $respawnFailChanged = $true }
      }
      foreach ($rf in @($check.respawnFailed) + $launchRefusals) {
        $rn = "$($rf.name)"; if (-not $rn) { continue }
        $rfPrior = $null; if ($respawnFailState.PSObject.Properties[$rn]) { $rfPrior = $respawnFailState.$rn }
        $rfAttempts = @(); if ($rfPrior -and $rfPrior.PSObject.Properties['attempts']) { $rfAttempts = @($rfPrior.attempts | Where-Object { $_ }) }
        $rfRecent = @($rfAttempts | Where-Object { $ts = ConvertTo-UtcDateTime $_; $ts -and $ts -ge $respawnFailWindowStart })
        $rfRecent += (Now-Iso)
        # launch: true only while every attempt in the entry is a launch refusal (a respawn failure in it makes the entry a respawn count).
        $rfLaunch = ([bool]$rf.PSObject.Properties['launchRefused']) -and ($null -eq $rfPrior -or ($rfPrior.PSObject.Properties['launch'] -and $rfPrior.launch -eq $true))
        $respawnFailState | Add-Member -NotePropertyName $rn -NotePropertyValue ([pscustomobject]@{ attempts = @($rfRecent); lastReason = "$($rf.reason)"; launch = $rfLaunch }) -Force
        $respawnFailChanged = $true
        $rfIsLaunch = [bool]$rf.PSObject.Properties['launchRefused']
        if ($rfRecent.Count -ge $retryCap) { $respawnFailTrips += [pscustomobject]@{ name = $rn; failures = $rfRecent.Count; reason = "$($rf.reason)"; launchRefused = $rfIsLaunch } }
        elseif ($rfIsLaunch) { $waiting += [pscustomobject]@{ name = $rn; kind = 'launch-refused'; detail = "launch refused with no session ($($rf.reason)); attempt $($rfRecent.Count)/$retryCap before this trips launch-retry" } }
        else { $waiting += [pscustomobject]@{ name = $rn; kind = 'respawn-failed'; detail = "no-op respawn ($($rf.reason)); attempt $($rfRecent.Count)/$retryCap before this trips launch-retry" } }
      }
      if ($respawnFailChanged) {
        try { $rfTmp = "$respawnFailPath.tmp"; Write-Json $rfTmp $respawnFailState; Move-Item -Force $rfTmp $respawnFailPath } catch {}
      }
    }
  }

  # --- ticket 84 (ADR 0012): heal a blocked, stale session when work is waiting for
  # --- its tenant. sentinel-check's mechanical check still only ever records 'blocked'
  # --- (a daemon row cannot tell a permission prompt from any other wait, unchanged
  # --- above); healing decides on top of that report, here, where Test-WorkWaiting
  # --- (ticket 75) already lives and $nodeExe/$liveRoster/$cap/$liveCount are already
  # --- this tick's snapshot - sentinel-check runs as a separate process and cannot call
  # --- it without a second copy. Control-plane roles (dispatcher, sentinel,
  # --- project-lead, principal) are rotated here, directly; an IC is healed through
  # --- the ticket 85 Do-Respawn path, called back into sentinel-check.ps1 by name so a
  # --- no-op still counts as failed. The fleet's real failure this closes: two
  # --- multi-hour outages where every session sat blocked and nothing ever tried again.
  # --- 2026-09-17 QA review #13: the decision runs in shadow too (proposed, never
  # --- acted on) so parity has visibility into what live would have done.
  $controlPlaneHealRoles = @('sentinel', 'project-lead', 'principal', 'arbiter')
  $healStatePath = "$FleetHome\state\watchdog\heal.json"
  $healState = $null; $healStateUnreadable = $false
  try { $healState = Read-Json $healStatePath } catch { $healStateUnreadable = $true }
  # review #8: a corrupt/unreadable heal.json must fail toward NOT healing (never
  # toward a reset cap that quietly re-arms unlimited retries) - skip the whole
  # decision this tick rather than start from an empty (and wrong) attempt history.
  if (-not $healStateUnreadable -and -not $healState) { $healState = [pscustomobject]@{} }
  $healWindowStart = $now.AddHours(-$healWindowHours)
  $healed = @()
  $humanWaits = @()   # Cory's ruling 2026-09-18 (fleet #84): a session asking a human pages, once, normal priority
  $healChanged = $false
  $healRespawnInvocations = 0
  $healRespawnInvocationCap = 2   # review #2: same per-tick cap as sentinel-check's own verify cap
  if (-not $healStateUnreadable -and $check) {
    foreach ($e in @($check.escalate | Where-Object { "$($_.kind)" -eq 'blocked' })) {
      $healName = "$($e.name)"
      if (-not $healName) { continue }
      $healRow = $daemon | Where-Object { "$($_.name)" -eq $healName } | Sort-Object { ConvertTo-UtcDateTime $_.startedAt } -Descending | Select-Object -First 1
      # Cory's ruling 2026-09-18 (fleet #84): the daemon deletes the `needs` key
      # rather than ever writing an empty string, so "present, empty" (the old
      # rule) never actually fired - 51 of 52 real job states, including a
      # working dispatcher, carry no `needs` key at all. Heal when the job state
      # read cleanly AND `needs` is absent or whitespace-only. Any non-empty
      # `needs` is a session asking a human: the CLI's "approve <Tool>: " alone is a
      # permission prompt (Test-PermissionPromptNeeds; paged already, above, at high priority - never doubled here);
      # anything else is a plain ask (a question, "reply ...", an
      # AskUserQuestion) and raises its own `human-wait` page instead of
      # healing. An unreadable job state or no daemon row to read it from is
      # NOT healed and never pages - there is nothing to relay.
      # The CLI's rate-limit notice (Test-RateLimitNeeds, fleet #467) asks nothing: it heals once the Usage limit reading
      # (Test-UsageStillLimited) stops saying rejected, and it is never a human-wait.
      $healJs = $null; $healJsReadOk = $false
      if ($healRow) { try { $healJs = Get-JobState $healRow.id; $healJsReadOk = $true } catch { $healJsReadOk = $false } }
      $healNeedsOk = $false; $healNeedsReason = ''; $healNeedsValue = $null
      if (-not $healRow) { $healNeedsReason = 'no daemon row to read job state from' }
      elseif (-not $healJsReadOk -or $null -eq $healJs) { $healNeedsReason = 'job state unreadable' }
      else {
        $healNeedsRaw = if ($healJs.PSObject.Properties['needs']) { "$($healJs.needs)" } else { '' }
        if ($healNeedsRaw.Trim() -eq '') { $healNeedsOk = $true }
        elseif (Test-RateLimitNeeds $healNeedsRaw) {
          if (Test-UsageStillLimited) { $healNeedsReason = 'rate limited, and the Usage limit reading is still rejected' } else { $healNeedsOk = $true }
        }
        else { $healNeedsReason = "needs is not empty: $(Get-OneLine $healNeedsRaw 100)"; $healNeedsValue = $healNeedsRaw }
      }
      if (-not $healNeedsOk) {
        $healed += [pscustomobject]@{ name = $healName; role = "$($e.role)"; tenant = "$($e.tenant)"; action = 'none'; ok = $false; proposed = ($mode -ne 'live'); reason = "not healed: $healNeedsReason" }
        if ($healNeedsValue -and -not (Test-PermissionPromptNeeds $healNeedsValue)) {
          $humanWaits += [pscustomobject]@{ name = $healName; needs = (Get-OneLine $healNeedsValue 200) }
        }
        continue
      }
      # review #7: a MISSING heartbeat file must read as stale for healing too,
      # exactly as fleet-dead's own staleStatics already treats it (Get-
      # HeartbeatAgeMinutes returns $null for "never seen"; only a real,
      # non-stale age skips healing).
      $healAge = Get-HeartbeatAgeMinutes $healName
      if ($null -ne $healAge -and $healAge -le $healStaleMinutes) { continue }
      $healPrior = $null
      if ($healState.PSObject.Properties[$healName]) { $healPrior = $healState.$healName }
      $healPriorAttempts = @()
      if ($healPrior -and $healPrior.PSObject.Properties['attempts']) { $healPriorAttempts = @($healPrior.attempts | Where-Object { $_ }) }
      $healRecentAttempts = @($healPriorAttempts | Where-Object { $ts = ConvertTo-UtcDateTime $_; $ts -and $ts -ge $healWindowStart })
      if ($healRecentAttempts.Count -ge $healCap) { continue }   # past the cap: the stale heartbeat stands for fleet-dead, not retried in silence
      # Test-WorkWaiting (ticket 75): computed here, lazily, only for a candidate that
      # already cleared needs/heartbeat - a healthy fleet never pays for the extra
      # planner call. A session with no single tenant (dispatcher, sentinel) is
      # healed when ANY tenant has work waiting; a scoped role (project-lead,
      # principal, an IC) checks only its own.
      $healTenantName = "$($e.tenant)"
      $healWorkWaiting = $false
      $healWakeState = $null; try { $healWakeState = Read-Json "$FleetHome\state\watchdog\frontier-wake.json" } catch {}
      $healTenantFiles = if ($healTenantName) { @(Get-ChildItem "$FleetHome\tenants" -Filter "$healTenantName.json" -ErrorAction SilentlyContinue) } else { @(Get-ChildItem "$FleetHome\tenants" -Filter *.json -ErrorAction SilentlyContinue) }
      foreach ($healTenantFile in $healTenantFiles) {
        $healTenantObj = $null; try { $healTenantObj = Read-Json $healTenantFile.FullName } catch { continue }
        if (-not $healTenantObj) { continue }
        $healTName = "$($healTenantObj.name)"; if (-not $healTName) { $healTName = $healTenantFile.BaseName }
        if (Test-WorkWaiting -TenantName $healTName -Tenant $healTenantObj -NodeExe $nodeExe -LiveRoster $liveRoster -LiveCount $liveCount -Cap $cap -WakeState $healWakeState) { $healWorkWaiting = $true; break }
      }
      if (-not $healWorkWaiting) { continue }
      $healRole = "$($e.role)"
      $healAction = if ($controlPlaneHealRoles -contains $healRole) { 'rotate' } else { 'respawn' }
      $healReason = "heal: blocked, heartbeat $(if ($null -eq $healAge) { 'never seen' } else { "$([int]$healAge)m" }) stale (threshold $healStaleMinutes), work waiting"

      if ($mode -ne 'live') {
        # review #13: proposed only - no rotate.ps1/sentinel-check.ps1 call, no
        # heal.json write, so shadow ticks never burn the live cap.
        $healed += [pscustomobject]@{ name = $healName; role = $healRole; tenant = $healTenantName; action = $healAction; ok = $null; proposed = $true; reason = $healReason; attempt = $healRecentAttempts.Count + 1 }
        continue
      }
      $healOk = $false
      $healOutcome = $null
      $healActuallyRan = $false
      if ($healAction -eq 'rotate') {
        $healRaw = ''; $healOut = $null
        try { $healRaw = & "$PSScriptRoot\rotate.ps1" -Name $healName -Wake $healReason 2>&1 | Out-String; $healOut = ConvertFrom-LastJsonLine $healRaw } catch {}
        $healOk = [bool]($healOut -and $healOut.PSObject.Properties['rotated'] -and (@($healOut.rotated) -contains $healName))
        $healOutcomeStatus = $null
        if ($healOut -and $healOut.PSObject.Properties['outcomes']) { $healOutcomeStatus = "$((@($healOut.outcomes | Where-Object { $_.name -eq $healName }) | Select-Object -First 1).status)" }
        # review #4: rotate.ps1 answers rotated=@() for PAUSE, rotation-off AND a
        # deferred safe boundary alike - none of those touched any state, so none
        # may burn the 24h attempt budget. A 'failed' outcome DID act (it stopped
        # the old session before the relaunch failed) and still counts.
        $healActuallyRan = $healOk -or ($healOutcomeStatus -eq 'failed')
        $healOutcome = if ($healOut) { $healOut } else { Get-OneLine $healRaw 200 }
      } else {
        if ($healRespawnInvocations -ge $healRespawnInvocationCap) {
          $healed += [pscustomobject]@{ name = $healName; role = $healRole; tenant = $healTenantName; action = $healAction; ok = $false; deferred = $true; reason = "$healReason (deferred: $healRespawnInvocationCap heal-respawn calls already made this tick)" }
          continue
        }
        $healRespawnInvocations++
        $healRespawnReportPath = "$FleetHome\state\watchdog\last-heal-respawn.json"
        # 2026-09-18 QA (review 2, MINOR): the report path was not cleared before
        # the call, so a child that died before writing (crash, kill, a bug) left
        # LAST TICK's report to be read as this tick's result - a stale success
        # silently suppressed fleet-dead. Remove it first; a missing report after
        # the call is unambiguously "this heal-respawn failed", never treated as
        # unknown or (worse) a leftover success.
        Remove-Item $healRespawnReportPath -ErrorAction SilentlyContinue
        $healRaw = ''; $healOut = $null
        # sentinel-check.ps1 prints its report with ConvertTo-Json -Depth 6 (no
        # -Compress) - a multi-line pretty JSON that ConvertFrom-LastJsonLine
        # (which reads only the LAST line) cannot parse. -ReportPath is the
        # canonical source (Read-Json parses the whole file), matching how
        # watchdog.ps1 already reads the main check's own report; stdout is
        # captured only for the failure-message fallback below.
        try { $healRaw = & "$PSScriptRoot\sentinel-check.ps1" -Apply -Actor watchdog -HealRespawn $healName -ReportPath $healRespawnReportPath 2>&1 | Out-String } catch {}
        $healOut = $null
        if (Test-Path $healRespawnReportPath) { try { $healOut = Read-Json $healRespawnReportPath } catch {} }
        if ($healOut -and $healOut.PSObject.Properties['timeouts']) { foreach ($healTimeout in @($healOut.timeouts)) { if ($healTimeout) { [void]$script:BoundedTimeouts.Add($healTimeout) } } }   # fleet #101 review: the heal-respawn check's named timeouts reach the shadow line too
        $healOk = [bool]($healOut -and @($healOut.respawned | Where-Object { "$($_.name)" -eq $healName }).Count -gt 0)
        $healOutcome = if ($healOut) { $healOut } else { Get-OneLine $healRaw 200 }
        $healActuallyRan = $true   # the call was issued regardless of outcome (a no-op still counts, ticket 85)
        # fleet #257 Gap B: a respawn the respawn-loop bound HELD ran nothing (no claude respawn, no attempt): like a refused
        # rotate it must not burn the 24h heal budget, and it must not use up the per-tick heal-respawn cap either, so held
        # names cannot starve other ICs' heals.
        if ($healOut -and $healOut.PSObject.Properties['respawnHeld'] -and @($healOut.respawnHeld | Where-Object { "$($_.name)" -eq $healName }).Count -gt 0) { $healActuallyRan = $false; $healRespawnInvocations-- }
      }
      if (-not $healActuallyRan) {
        # review #4: a refusal is recorded, with its reason, and never counted.
        $healed += [pscustomobject]@{ name = $healName; role = $healRole; tenant = $healTenantName; action = $healAction; ok = $false; refused = $true; reason = $healReason; outcome = $healOutcome; attempt = $healRecentAttempts.Count }
        continue
      }
      $healPriorAttempts += (Now-Iso)
      # review #11: prune to the 24h window on write - heal.json must not grow
      # forever for a session that heals occasionally over months.
      $healPrunedAttempts = @($healPriorAttempts | Where-Object { $ts = ConvertTo-UtcDateTime $_; $ts -and $ts -ge $healWindowStart })
      $healState | Add-Member -NotePropertyName $healName -NotePropertyValue ([pscustomobject]@{ attempts = @($healPrunedAttempts); lastAction = $healAction; lastOk = $healOk; lastAt = (Now-Iso) }) -Force
      $healChanged = $true
      $healed += [pscustomobject]@{ name = $healName; role = $healRole; tenant = $healTenantName; action = $healAction; ok = $healOk; reason = $healReason; outcome = $healOutcome; attempt = $healRecentAttempts.Count + 1 }
    }
  }
  if ($healChanged) {
    # review #9: atomic (temp file + move), never a torn write a crash mid-write
    # could leave, and always a merge (this tick's changes over the full prior
    # object) rather than a wholesale replace.
    try { $healTmpPath = "$healStatePath.tmp"; Write-Json $healTmpPath $healState; Move-Item -Force $healTmpPath $healStatePath } catch {}
  }

  # --- frontier wake (ticket 09, ruling 2, Cory 2026-09-09). No script can message a
  # --- session, so the only wake a script can deliver is a relaunch: when a tenant's lead
  # --- is idle at a turn boundary and there is work it cannot see (the planner's frontier
  # --- is non-empty with a free IC slot, or the PR watcher recorded a checks-settled /
  # --- checks-failed / decision-needed wake since the lead was launched through the door), the
  # --- lead is rotated NOW through rotate.ps1 -Wake: stop at the boundary, reconcile,
  # --- relaunch through the one door, so the replacement reconstructs from state exactly as
  # --- a rotated lead does. This retires the lead's hourly polling cron. Loop guards: one
  # --- wake per tenant per tick; never twice for evidence the last wake already carried
  # --- (by identity, fleet #231: issue numbers and outbox line ids, not digest text) inside
  # --- frontierWake.cooldownMinutes; the boundary, PAUSE and rotation-off still apply
  # --- inside rotate.ps1; state/flags/frontier-wake-off disables it. Every executed wake is
  # --- a log-only entry in state/alerts/alerts.jsonl (ticket 76, ADR 0012: a wake of a
  # --- session is logged and never paged); Write-FleetWakeAudit keeps the same line
  # --- shape Send-FleetAlert used to write, with paged:false.
  $frontierWakes = @()
  $wakeConditions = @()  # fleet #359: a wake whose rotate.ps1 outcome is failed pages wake-failed; the conditions list is built after the wakes
  # fleet #346: a Stall is wake evidence for the lead and, if it outlasts the wake, one `stall` page condition.
  $stallLedger = @(); $stallConditions = @(); $stallsEvaluated = $false
  $stallConfig = $null; try { $stallConfig = (Read-Json "$FleetHome\config\cycle.json").stall } catch {}
  $stallThreshold = 120; if ($stallConfig -and $stallConfig.PSObject.Properties['thresholdMinutes']) { $stallThreshold = [int]$stallConfig.thresholdMinutes }
  $stallEscalateAfter = 120; if ($stallConfig -and $stallConfig.PSObject.Properties['escalateAfterMinutes']) { $stallEscalateAfter = [int]$stallConfig.escalateAfterMinutes }
  $wakeConfig = $null; try { $wakeConfig = (Read-Json "$FleetHome\config\cycle.json").frontierWake } catch {}
  $wakeCooldown = 60; if ($wakeConfig -and $wakeConfig.PSObject.Properties['cooldownMinutes']) { $wakeCooldown = [int]$wakeConfig.cooldownMinutes }
  $wakeSources = @('frontier', 'outbox'); if ($wakeConfig -and $wakeConfig.PSObject.Properties['sources']) { $wakeSources = @($wakeConfig.sources | ForEach-Object { "$_" }) }
  $wakeStatePath = "$FleetHome\state\watchdog\frontier-wake.json"
  $wakeState = $null; try { $wakeState = Read-Json $wakeStatePath } catch {}
  if (-not $wakeState) { $wakeState = [pscustomobject]@{ tenants = [pscustomobject]@{} } }
  if ($null -eq $wakeState.PSObject.Properties['tenants']) { $wakeState | Add-Member -NotePropertyName tenants -NotePropertyValue ([pscustomobject]@{}) -Force }
  if ($null -eq $wakeState.PSObject.Properties['stalls']) { $wakeState | Add-Member -NotePropertyName stalls -NotePropertyValue ([pscustomobject]@{}) -Force }
  # fleet #418: an entry written before the fix holds {} where a stamp was missing; read it as $null.
  foreach ($sp in @($wakeState.stalls.PSObject.Properties)) { foreach ($stamp in @('deliveredAt', 'escalatedAt')) { if ($sp.Value -and $sp.Value.PSObject.Properties[$stamp] -and $sp.Value.$stamp -is [pscustomobject]) { $sp.Value.$stamp = $null } } }
  if ($null -eq $wakeState.PSObject.Properties['legacyHolds']) { $wakeState | Add-Member -NotePropertyName legacyHolds -NotePropertyValue ([pscustomobject]@{}) -Force }
  $wakeOff = Test-Path "$FleetHome\state\flags\frontier-wake-off"
  # ticket 453 (ADR 0012): tenants whose planner (assignment.js frontier) failed and has not answered since. The wake block asks
  # only for an idle lead, so an entry must outlive the ticks that do not ask. An unreadable file is moved aside, as paged.json is, and the tick carries on empty.
  $plannerFailedPath = "$FleetHome\state\watchdog\planner-failed.json"
  $plannerFailed = $null
  try { $plannerFailed = Read-Json $plannerFailedPath } catch {
    if (-not $Verify) { try { Move-Item -Force $plannerFailedPath "$plannerFailedPath.corrupt-$($now.ToString('yyyyMMddTHHmmssZ'))" } catch {} }
  }
  if (-not $plannerFailed) { $plannerFailed = [pscustomobject]@{} }
  $plannerFailedChanged = $false
  # fleet #346: an empty or lead-less roster is a read glitch (Save-LiveRoster is not atomic), never "every IC left": no stall evaluation or pruning on it.
  $rosterOk = [bool]($liveRoster -and @($liveRoster.sessions | Where-Object { $_.role -eq 'project-lead' -and $_.status -eq 'active' }).Count -gt 0)
  if ($mode -eq 'live' -and -not $Verify -and -not $paused) {
    # ticket 453 review: an entry no planner answer can clear is dropped: its Tenant file is gone, the Tenant is dormant in this tick's
    # snapshot, or the frontier wake is off. PAUSE, blind and shadow ticks keep their entries.
    $dormantNow = @()
    $dormSnap = $null; try { $dormSnap = Read-Json "$FleetHome\state\watchdog\dormancy.json" } catch {}
    if ($dormSnap -and $dormSnap.PSObject.Properties['tenants']) { $dormantNow = @($dormSnap.tenants.PSObject.Properties | Where-Object { $_.Value.dormant -eq $true } | ForEach-Object { $_.Name }) }
    foreach ($pfName in @($plannerFailed.PSObject.Properties | ForEach-Object { $_.Name })) {   # .Name on an empty collection is one $null in PS 5.1
      if ((-not (Test-Path "$FleetHome\tenants\$pfName.json")) -or ($dormantNow -contains $pfName) -or $wakeOff -or ($wakeSources -notcontains 'frontier')) {
        $plannerFailed.PSObject.Properties.Remove($pfName); $plannerFailedChanged = $true
      }
    }
    # nodeExe, liveRoster, cap and liveCount are computed once above (ticket 75:
    # fleet-dead's Test-WorkWaiting needs them too, before this block even runs).
    foreach ($tenantFile in @(Get-ChildItem "$FleetHome\tenants" -Filter *.json -ErrorAction SilentlyContinue)) {
      $tenant = $null; try { $tenant = Read-Json $tenantFile.FullName } catch {}
      if (-not $tenant) { continue }
      $tenantName = "$($tenant.name)"; if (-not $tenantName) { $tenantName = $tenantFile.BaseName }
      $leadName = "pl-$tenantName"
      $wake = [ordered]@{ tenant = $tenantName; lead = $leadName; evidence = @(); decision = 'none'; reason = ''; outcome = $null; alert = $null }
      # fleet #346: each rostered IC owed work (implementing/revision) at a turn boundary with no heartbeat or record change for the threshold is a stall.
      $tenantStalls = @()
      $stallRecords = $null; try { $stallRecords = (Read-Json "$FleetHome\state\work\active.json").records } catch {}
      if ($stallRecords -and $rosterOk) {
        foreach ($sp in $stallRecords.PSObject.Properties) {
          $sr = $sp.Value
          if ("$($sr.tenant)" -ne $tenantName -or @('implementing', 'revision') -notcontains "$($sr.state)") { continue }
          $icName = "ic-$(if ($sr.PSObject.Properties['issue'] -and $sr.issue) { $sr.issue } else { $sp.Name -replace '^.*issue-', '' })"
          if (-not @($liveRoster.sessions | Where-Object { "$($_.name)" -eq $icName -and $_.role -eq 'ic' -and $_.status -eq 'active' -and "$($_.tenant)" -eq $tenantName })) { continue }
          $icTarget = Get-WakeTarget $daemon $icName $busyQuietMinutes $now
          $icStanding = if ($icTarget) { $icTarget.standing.standing } else { $icGone = $daemon | Where-Object { "$($_.name)" -eq $icName -and -not $_.pid } | Sort-Object { ConvertTo-UtcDateTime $_.startedAt } -Descending | Select-Object -First 1; if ($icGone -and "$($icGone.state)" -eq 'done') { 'reaped' } else { '' } }
          if (@('idle', 'background', 'reaped') -notcontains $icStanding) { continue }
          # fleet #346: a heartbeat file that exists but cannot be read skips this IC for the tick (no new identity, wake, escalation or pruning).
          $icBeat = $null; $icBeatPath = "$FleetHome\state\heartbeats\$icName.json"
          if (Test-Path $icBeatPath) { try { $icBeat = ConvertTo-UtcDateTime (Read-Json $icBeatPath).at } catch {}; if (-not $icBeat) { continue } }
          $icUpdated = $null; if ($sr.PSObject.Properties['updatedAt']) { $icUpdated = ConvertTo-UtcDateTime $sr.updatedAt }
          $since = @($icBeat, $icUpdated | Where-Object { $_ } | Sort-Object -Descending)[0]
          if (-not $since -or ($now - $since).TotalMinutes -lt $stallThreshold) { continue }
          $stall = [pscustomobject]@{ tenant = $tenantName; ic = $icName; recordId = "$($sp.Name)"; state = "$($sr.state)"; since = $since.ToString('o'); id = "stall:$($sp.Name):$($since.ToString('o'))"; outcome = 'none'; isNew = $false }
          $stallEntry = $null; if ($wakeState.stalls.PSObject.Properties[$stall.id]) { $stallEntry = $wakeState.stalls.($stall.id) }
          $deliveredAt = $null; if ($stallEntry -and $stallEntry.deliveredAt) { $deliveredAt = ConvertTo-UtcDateTime $stallEntry.deliveredAt }
          $escalated = [bool]($stallEntry -and $stallEntry.escalatedAt)
          $stall.isNew = -not $deliveredAt
          $due = if ($deliveredAt) { ($now - $deliveredAt).TotalMinutes -ge $stallEscalateAfter } else { ($now - $since).TotalMinutes -ge ($stallThreshold + $stallEscalateAfter) }
          if ($due -and -not $escalated) {
            $stall.outcome = 'escalated'
            # fleet #418: $(if ...) with no output is AutomationNull, which ConvertTo-Json writes as {} (truthy when read back): store a real $null.
            $deliveredIso = $null; if ($deliveredAt) { $deliveredIso = $deliveredAt.ToString('o') }
            $wakeState.stalls | Add-Member -NotePropertyName $stall.id -NotePropertyValue ([pscustomobject]@{ deliveredAt = $deliveredIso; escalatedAt = (Now-Iso) }) -Force
            $escalated = $true
          }
          $tenantStalls += $stall
        }
      }
      $stallLedger += $tenantStalls
      if ($wakeOff) { continue }  # fleet #346: frontier-wake-off stops the wake only; the stall evaluation above and its escalation still run
      $leadTarget = Get-WakeTarget $daemon $leadName $busyQuietMinutes $now; $leadRow = if ($leadTarget) { $leadTarget.row }
      if (-not $leadRow) { $wake.reason = 'no running lead session (launchNeeded covers a missing one)'; $frontierWakes += [pscustomobject]$wake; continue }
      # fleet #149: busy with only a background task in flight, and quiet, is a turn boundary.
      $leadStanding = $leadTarget.standing
      if (@('idle', 'background', 'reaped') -notcontains $leadStanding.standing) {
        $wake.reason = "lead is $($leadRow.status), not idle"; if ("$($leadRow.status)" -eq 'busy') { $wake.reason += " ($($leadStanding.reason))" }
        $frontierWakes += [pscustomobject]$wake; continue
      }
      if (@('background', 'reaped') -contains $leadStanding.standing) { $wake.boundary = $leadStanding.reason }
      # fleet #141: the outbox bound is the door launch (live roster launchedAt), never the
      # daemon row's startedAt. A `claude respawn` keeps the job but refreshes startedAt,
      # and a respawned idle session does not re-run its role prompt, so a wake recorded
      # before the respawn is still undelivered. With no roster row the watermark alone
      # bounds the outbox (fail toward delivering).
      $leadLaunchedAt = $null
      $leadRosterRow = $null; if ($liveRoster) { $leadRosterRow = @($liveRoster.sessions | Where-Object { "$($_.name)" -eq $leadName -and $_.status -eq 'active' -and $_.launchedAt } | Sort-Object { ConvertTo-UtcDateTime $_.launchedAt } -Descending)[0] }
      if ($leadRosterRow) { $leadLaunchedAt = ConvertTo-UtcDateTime $leadRosterRow.launchedAt }
      # Source 1: the planner's frontier, with an IC slot and a cap slot to launch into.
      $fw = $null
      if ($wakeSources -contains 'frontier' -and $nodeExe) {
        $fw = Test-FrontierWaiting -TenantName $tenantName -Tenant $tenant -NodeExe $nodeExe -LiveRoster $liveRoster -LiveCount $liveCount -Cap $cap
        if ($fw.evidence.Count -gt 0) { $wake.evidence += $fw.evidence } elseif ($fw.reason) { $wake.reason = $fw.reason }
        # ticket 453: a planner that could not answer is not "nothing to wake for". The reason names the error, and the tenant's
        # planner-failed condition stands until a planner answer clears it. A no-slot reason is no answer and clears nothing (fleet #406).
        if ($fw.error) {
          $wake.reason = "planner failed: $($fw.error)"
          $pfSince = (Now-Iso); if ($plannerFailed.PSObject.Properties[$tenantName]) { $pfSince = $plannerFailed.$tenantName.since }
          $plannerFailed | Add-Member -NotePropertyName $tenantName -NotePropertyValue ([pscustomobject]@{ since = $pfSince; error = "$($fw.error)" }) -Force
          $plannerFailedChanged = $true
        } elseif (-not $fw.reason -and $plannerFailed.PSObject.Properties[$tenantName]) { $plannerFailed.PSObject.Properties.Remove($tenantName); $plannerFailedChanged = $true }
      }
      # fleet #406: such a hold is evidence at most once per 24 hours; frontier-wake.json keeps the last delivered wake per hold.
      $dueHolds = @()
      if ($fw) {
        foreach ($lh in @($fw.legacyHolds)) {
          $holdId = "legacy-hold:${tenantName}#$([int]$lh.issue)"
          $holdLast = $null; if ($wakeState.legacyHolds.PSObject.Properties[$holdId]) { $holdLast = ConvertTo-UtcDateTime $wakeState.legacyHolds.$holdId }
          if ($holdLast -and ($now - $holdLast).TotalHours -lt 24) { continue }
          $dueHolds += $holdId
          # fleet #406: the no-slot reason the frontier left behind is not the reason for a hold wake.
          $wake.reason = ''
          $wake.evidence += "skip-file hold on #$([int]$lh.issue) has no exclusion and nothing else holds the ticket ($(Get-OneLine "$($lh.detail)" 160)): remove the entry or add the exclusion"
        }
      }
      $leadLines = New-Object System.Collections.ArrayList
      # Source 2: PR-watcher wakes recorded since this lead was launched and not yet delivered.
      if ($wakeSources -contains 'outbox') {
        $tenantState = $null; if ($wakeState.tenants.PSObject.Properties[$tenantName]) { $tenantState = $wakeState.tenants.$tenantName }
        $consumedThrough = $null; if ($tenantState -and $tenantState.outboxConsumedThrough) { $consumedThrough = ConvertTo-UtcDateTime $tenantState.outboxConsumedThrough }
        $leadResolved = New-Object System.Collections.ArrayList
        $kinds = Get-UnconsumedWakes -TenantName $tenantName -Since $leadLaunchedAt -ConsumedThrough $consumedThrough -SelfActor $leadName -Details $leadResolved -Lines $leadLines
        if ($kinds.Count -gt 0) { $wake.evidence += "outbox $(@($kinds.GetEnumerator() | ForEach-Object { "$($_.Key) x$($_.Value)" }) -join ', ')" }
        # #204: the wake reason names each record that left escalated or hold, so the lead resumes from what changed.
        foreach ($r in $leadResolved) { $wake.evidence += "resolved $r" }
      }
      # Stalls not yet woken for: a delivered identity is never woken twice, the escalation takes over.
      $newStalls = @($tenantStalls | Where-Object { -not $wakeState.stalls.PSObject.Properties[$_.id] -or -not $wakeState.stalls.($_.id).deliveredAt })
      foreach ($ns in $newStalls) { $wake.evidence += "stall $($ns.ic) ($($ns.recordId) $($ns.state), no turn since $($ns.since))" }
      if ($wake.evidence.Count -eq 0) { if (-not $wake.reason) { $wake.reason = 'nothing to wake for' }; $frontierWakes += [pscustomobject]$wake; continue }
      # Cooldown (fleet #231): defer only when EVERY item of this tick's evidence was carried by the last
      # wake, by identity: each current frontier issue is in its `frontierIssues` and each unconsumed outbox
      # line id is in its `delivered`. The digest text carries kind counts only, so a new PR's line read as
      # a repeat of the last one. A state written before #231 has no `delivered`: it keeps the old
      # digest-equality rule and is upgraded by its next wake.
      $digest = ($wake.evidence -join '; ')
      $frontierIssues = @(); if ($fw -and $fw.PSObject.Properties['issues']) { $frontierIssues = @($fw.issues) }
      $lineIds = @($leadLines | ForEach-Object { $_.id }) + @($newStalls | ForEach-Object { $_.id }) + @($dueHolds)
      $tenantState = $null; if ($wakeState.tenants.PSObject.Properties[$tenantName]) { $tenantState = $wakeState.tenants.$tenantName }
      $alreadyCarried = $false
      if ($tenantState -and $tenantState.lastAt) {
        if ($tenantState.PSObject.Properties['delivered']) {
          $carriedLines = @($tenantState.delivered | ForEach-Object { "$_" })
          $carriedIssues = @(); if ($tenantState.PSObject.Properties['frontierIssues']) { $carriedIssues = @($tenantState.frontierIssues | ForEach-Object { [int]$_ }) }
          $alreadyCarried = (@($frontierIssues | Where-Object { $carriedIssues -notcontains $_ }).Count -eq 0) -and (@($lineIds | Where-Object { $carriedLines -notcontains $_ }).Count -eq 0)
        } else { $alreadyCarried = ("$($tenantState.digest)" -eq $digest) }
      }
      if ($alreadyCarried) {
        $lastAt = ConvertTo-UtcDateTime $tenantState.lastAt
        if ($lastAt -and ($now - $lastAt).TotalMinutes -lt $wakeCooldown) {
          $wake.decision = 'cooldown'; $wake.reason = "same evidence woken at $($tenantState.lastAt); cooldown $wakeCooldown min"
          $frontierWakes += [pscustomobject]$wake; continue
        }
      }
      $wake.decision = 'wake'
      $rotateRaw = ''; $rotateOut = $null
      # #311: the relaunched lead's brief names each delivered line's record, so it acts on those instead of
      # re-deriving state; the digest (and the cooldown it feeds) stays counts-only.
      $briefRecords = @($leadLines | ForEach-Object { "$($_.wake) $(("$($_.id)" -split '[#@]')[0])" } | Select-Object -Unique)
      $wakeBrief = $digest; if ($briefRecords.Count -gt 0) { $wakeBrief += " [records: $($briefRecords -join '; ')]" }
      try { $rotateRaw = & "$PSScriptRoot\rotate.ps1" -Name $leadName -Wake $wakeBrief 2>&1 | Out-String; $rotateOut = ConvertFrom-LastJsonLine $rotateRaw } catch { $wake.reason = "rotate.ps1 threw: $(Get-OneLine $_.Exception.Message 200)" }
      $rotated = $false
      if ($rotateOut -and $rotateOut.PSObject.Properties['rotated']) { $rotated = (@($rotateOut.rotated) -contains $leadName) }
      $wake.outcome = if ($rotateOut -and $rotateOut.PSObject.Properties['outcomes']) { @($rotateOut.outcomes | Where-Object { $_.name -eq $leadName } | Select-Object -First 1) | Select-Object -First 1 } else { Get-OneLine $rotateRaw 200 }
      if ($rotated) {
        $wake.decision = 'woken'
        # fleet #231: the watermark is the newest DELIVERED line's `at` (a line written while rotate.ps1
        # ran is no longer consumed undelivered); with no line delivered the prior watermark stands.
        # QA: also never behind the lead's door launch (lines before it are not the frontier wake's to deliver, bar the
        # #344 resolutions and #374 checks-failed lines this tick just delivered, and
        # fleet-dead/heal, which pass no -Since, would otherwise keep counting them) nor the prior watermark.
        # Assumes Windows PowerShell 5.1: ConvertFrom-Json leaves ISO strings as strings; under pwsh 7 they become
        # DateTime and sub-second precision would be lost.
        $wmCandidates = @($leadLines | ForEach-Object { $_.at })
        if ($leadLaunchedAt) { $wmCandidates += $leadLaunchedAt }
        if ($tenantState -and $tenantState.outboxConsumedThrough) { $priorWm = ConvertTo-UtcDateTime $tenantState.outboxConsumedThrough; if ($priorWm) { $wmCandidates += $priorWm } }
        $newWatermark = if ($wmCandidates.Count -gt 0) { (@($wmCandidates | Sort-Object -Descending)[0]).ToString('o') } else { Now-Iso }
        $wakeState.tenants | Add-Member -NotePropertyName $tenantName -NotePropertyValue ([pscustomobject]@{ lastAt = (Now-Iso); digest = $digest; outboxConsumedThrough = $newWatermark; delivered = @($lineIds); frontierIssues = @($frontierIssues) }) -Force
        foreach ($holdId in $dueHolds) { $wakeState.legacyHolds | Add-Member -NotePropertyName $holdId -NotePropertyValue (Now-Iso) -Force }
        foreach ($ns in $newStalls) {
          $prior = $null; if ($wakeState.stalls.PSObject.Properties[$ns.id]) { $prior = $wakeState.stalls.($ns.id) }
          $escalatedIso = $null; if ($prior) { $escalatedIso = $prior.escalatedAt }
          $wakeState.stalls | Add-Member -NotePropertyName $ns.id -NotePropertyValue ([pscustomobject]@{ deliveredAt = (Now-Iso); escalatedAt = $escalatedIso }) -Force
        }
        # fleet #454: written per rotation, not only at the tick's end: a tick stopped after this rotation must not rotate this lead again.
        try { Write-Json $wakeStatePath $wakeState } catch {}
        # Ticket 76: a wake never toasts or POSTs; the alerts.jsonl line is the record.
        try { $wake.alert = Write-FleetWakeAudit -Kind 'frontier-wake' -Title 'Fleet watchdog: frontier wake' -Body "$leadName relaunched for $digest" -Detail ([pscustomobject]@{ tenant = $tenantName; lead = $leadName; evidence = $wake.evidence; delivered = @($lineIds); frontierIssues = @($frontierIssues); outcome = $wake.outcome }) } catch { $wake.alert = "alert failed: $(Get-OneLine $_.Exception.Message 120)" }
      } else {
        # fleet #359: a failed outcome means the lead was not woken (no live-roster entry, a failed replacement launch, a retire that did not confirm), not a boundary wait: it pages wake-failed until it clears.
        $wake.decision = if ($wake.outcome -and "$($wake.outcome.status)" -eq 'failed') { 'failed' } else { 'deferred' }
        if ($wake.decision -eq 'failed') { $wake.reason = "rotate.ps1 failed: $(Get-OneLine "$($wake.outcome.reason)" 200)$(if ($wake.reason) { "; $($wake.reason)" })" }
        if (-not $wake.reason) { $wake.reason = "rotate.ps1 did not rotate: $(Get-OneLine ($rotateOut | ConvertTo-Json -Compress -Depth 6) 200)" }
        if ($wake.decision -eq 'failed') { $wakeConditions += [pscustomobject]@{ key = "wake-failed:$leadName"; kind = 'wake-failed'; detail = "$leadName was not woken ($digest): rotate.ps1 failed: $(Get-OneLine "$($wake.outcome.reason)" 200)"; url = $null } }
      }
      $frontierWakes += [pscustomobject]$wake
    }
    # ticket 453: persist the planner-failed entries this tick changed (never over an unreadable file).
    if ($plannerFailedChanged) { try { $pfTmp = "$plannerFailedPath.tmp"; Write-Json $pfTmp $plannerFailed; Move-Item -Force $pfTmp $plannerFailedPath } catch {} }
    # A stall's outcome is its tenant's wake outcome unless it escalated this tick.
    foreach ($st in $stallLedger) {
      if ($st.outcome -eq 'escalated') { continue }
      $tw = @($frontierWakes | Where-Object { $_.tenant -eq $st.tenant })[-1]
      # Only a stall that was new evidence this tick and not delivered is deferred; one already delivered logs none.
      $st.outcome = if (-not $st.isNew) { 'none' } elseif ($wakeOff) { 'deferred: frontier-wake-off' } elseif ($tw -and $tw.decision -eq 'woken' -and @($tw.evidence) -like "stall $($st.ic) *") { 'woken' } elseif ($tw -and $tw.decision -ne 'woken' -and $tw.reason) { "$(if ($tw.decision -eq 'failed') { 'failed' } else { 'deferred' }): $($tw.reason)" } else { 'none' }
    }
    $stallsEvaluated = $true
  }
  # fleet #346: every tick (paused or not) keeps the `stall` condition standing for each escalated entry until its identity is truly gone:
  # the IC start time changed, the record left implementing/revision or active.json, or the IC left the roster. A tick that merely could
  # not see the stall (IC busy, unlisted, unreadable, paused) never drops the condition or prunes the entry.
  $goneRecords = $null; try { $goneRecords = (Read-Json "$FleetHome\state\work\active.json").records } catch {}
  foreach ($sid in @($wakeState.stalls.PSObject.Properties.Name | Where-Object { $_ })) {
    $se = $wakeState.stalls.$sid
    if ($sid -notmatch '^stall:(.+?):(\d{4}-\d\d-\d\dT.+)$') { continue }
    $seRecord = $Matches[1]; $seSince = ConvertTo-UtcDateTime $Matches[2]
    $gone = $false; $seIc = "ic-$($seRecord -replace '^.*issue-', '')"  # fleet #346: persisted state names the IC, so a read glitch keeps the condition standing
    if ($goneRecords -and $rosterOk) {
      $gr = $null; if ($goneRecords.PSObject.Properties[$seRecord]) { $gr = $goneRecords.$seRecord }
      if (-not $gr -or @('implementing', 'revision') -notcontains "$($gr.state)") { $gone = $true }
      else {
        $seIc = "ic-$(if ($gr.PSObject.Properties['issue'] -and $gr.issue) { $gr.issue } else { $seRecord -replace '^.*issue-', '' })"
        if ($liveRoster -and -not @($liveRoster.sessions | Where-Object { "$($_.name)" -eq $seIc -and $_.role -eq 'ic' -and $_.status -eq 'active' })) { $gone = $true }
        else {
          $geBeat = $null; $geBeatPath = "$FleetHome\state\heartbeats\$seIc.json"; $geReadable = $true
          if (Test-Path $geBeatPath) { try { $geBeat = ConvertTo-UtcDateTime (Read-Json $geBeatPath).at } catch {}; if (-not $geBeat) { $geReadable = $false } }
          $geUpdated = $null; if ($gr.PSObject.Properties['updatedAt']) { $geUpdated = ConvertTo-UtcDateTime $gr.updatedAt }
          $geSince = @($geBeat, $geUpdated | Where-Object { $_ } | Sort-Object -Descending)[0]
          if ($geReadable -and $geSince -and $seSince -and $geSince.ToString('o') -ne $seSince.ToString('o')) { $gone = $true }
        }
      }
    }
    if ($gone) { if ($stallsEvaluated) { $wakeState.stalls.PSObject.Properties.Remove($sid) }; continue }
    if ($se.escalatedAt -and $seIc -and $seSince) {
      $stallDetail = "$seIc has taken no turn for $([int]($now - $seSince).TotalMinutes) min on $seRecord; idle since $($seSince.ToString('o'))"
      $stallConditions += [pscustomobject]@{ key = $sid; kind = 'stall'; detail = $stallDetail; escalation = [pscustomobject]@{ name = $seIc; kind = 'stall'; detail = $stallDetail; parent = "pl-$(($seRecord -split ':')[0])" }; url = $null }
    }
  }  if ($stallsEvaluated) { try { Write-Json $wakeStatePath $wakeState } catch {} }

  # --- triage wake (ADR 0011, fleet #38). The Principal's frontier (bin/triage.js) is
  # --- computed every tick and written to state/watchdog/triage-frontier.json: that file
  # --- is the shadow record Cory reads before setting the flag. Only while
  # --- state/flags/principal-live stands, in live mode, is an idle pe-<tenant> rotated for
  # --- a non-empty frontier, under the lead wake's guards: one per tenant per tick, the
  # --- same cooldown on identical evidence (state/watchdog/triage-wake.json), PAUSE, the
  # --- boundary inside rotate.ps1, and state/flags/triage-wake-off as the rollback. A
  # --- missing principal under the live flag is launchNeeded's job, not this block's. An
  # --- unreadable frontier wakes nothing (fail closed) and says so in the shadow file.
  $triageWakes = @()
  $triageOff = Test-Path "$FleetHome\state\flags\triage-wake-off"
  if (-not $Verify -and -not $triageOff) {
    $principalLive = Test-PrincipalLive
    $triageShadow = [ordered]@{ at = (Now-Iso); live = [bool]$principalLive; mode = $mode; tenants = @() }
    $triageNode = $null; try { $triageNode = Get-NodeExe } catch {}
    $triageStatePath = "$FleetHome\state\watchdog\triage-wake.json"
    $triageState = $null; try { $triageState = Read-Json $triageStatePath } catch {}
    if (-not $triageState) { $triageState = [pscustomobject]@{ tenants = [pscustomobject]@{} } }
    if ($null -eq $triageState.PSObject.Properties['tenants']) { $triageState | Add-Member -NotePropertyName tenants -NotePropertyValue ([pscustomobject]@{}) -Force }
    foreach ($tenantFile in @(Get-ChildItem "$FleetHome\tenants" -Filter *.json -ErrorAction SilentlyContinue)) {
      $tenant = $null; try { $tenant = Read-Json $tenantFile.FullName } catch {}
      if (-not $tenant) { continue }
      $tenantName = "$($tenant.name)"; if (-not $tenantName) { $tenantName = $tenantFile.BaseName }
      $principalName = "pe-$tenantName"
      $twake = [ordered]@{ tenant = $tenantName; principal = $principalName; evidence = @(); decision = 'none'; reason = ''; outcome = $null; alert = $null; frontierError = $null; counts = $null; finalize = $null }
      # #207 (spec #193): an exact `Approved` is finalized by script BEFORE the frontier is read, so
      # the Principal is never woken for it: the Ruling comment, the ready label, the marker gone, the
      # ledger. It writes to GitHub, so it runs only where a wake would (principal-live, live mode,
      # no PAUSE) and inside this block's triage-wake-off rollback. A failed or timed-out finalize
      # is recorded and changes nothing else. A finalize that failed BEFORE its claim leaves the
      # approval on the frontier, so the Principal is woken for it as before. One that failed AFTER
      # its claim is off the frontier for 30 minutes (the next tick finishes it; finalize is
      # idempotent) and returns to the Principal as an expiry item if it is still unfinished.
      # #233: finalize and the frontier are ONE node process and ONE read of the tenant's open
      # issues (triage.js tick): the finalize runs over the read, its GitHub writes are applied to
      # it, and the frontier is computed over the result, so it still sees the marker gone and the
      # ready label on. Where the finalize does not run (no principal-live, not live mode, PAUSE) the
      # plain frontier runs as before. A finalize that throws inside the tick is reported under
      # finalize.error and the frontier still comes back; a tick process that fails outright (start,
      # timeout, exit, no JSON) leaves no frontier, so it is recorded as a finalize failure and
      # a frontier failure; the plain frontier then runs once as a fallback (see below).
      $finalizeRuns = [bool]($triageNode -and $principalLive -and $mode -eq 'live' -and -not $paused)
      $frontier = $null
      if (-not $triageNode) { $twake.frontierError = 'node not found (FLEET_NODE_PATH or PATH)' }
      else {
        # 2026-09-17 QA (fleet #81 review #2): this call used to be unbounded and ran
        # BEFORE the PAUSE check below, so a wedged gh call stalled even a paused
        # tick. Bounded the same way the assignment.js planner call is (shared
        # Invoke-BoundedExe). The PAUSE check stays after it on purpose: this
        # frontier feeds state/watchdog/triage-frontier.json, the shadow record Cory
        # reads every tick (paused or not) to decide when to flip principal-live: it
        # must stay fresh regardless of PAUSE. Bounding is what actually fixes the
        # stall; reordering would just stop refreshing the shadow file while paused.
        $runTriage = {
          param($command, $timeoutSec)
          $argList = @($command, '--root', $FleetHome, '--tenant', $tenantName)
          if ($env:FLEET_TRIAGE_ISSUES_FIXTURE) { $argList += @('--fixture', $env:FLEET_TRIAGE_ISSUES_FIXTURE) }
          $b = Invoke-BoundedExe -FilePath $triageNode -ArgumentList (@("$PSScriptRoot\triage.js") + $argList) -TimeoutSec $timeoutSec -Name "node triage.js $command $tenantName"
          $out = [pscustomobject]@{ failure = $null; parsed = $null; stdout = "$($b.stdout)" }
          if ($b.startError) { $out.failure = "triage.js could not start: $(Get-OneLine $b.startError 200)" }
          elseif ($b.timedOut) { $out.failure = "triage.js timed out after ${timeoutSec}s and was killed" }
          elseif ($b.exitCode -ne 0) { $out.failure = "triage.js exited $($b.exitCode)`: $(Get-OneLine (($b.stdout + ' ' + $b.stderr)) 200)" }
          else { $out.parsed = ConvertFrom-LastJsonLine $b.stdout; if (-not $out.parsed) { $out.failure = "triage.js returned no JSON: $(Get-OneLine $b.stdout 200)" } }
          $out
        }
        $triageCommand = if ($finalizeRuns) { 'tick' } else { 'frontier' }
        $triageTimeoutSec = if ($finalizeRuns) { $frontierTimeoutSec * 3 } else { $frontierTimeoutSec }
        $triageRun = & $runTriage $triageCommand $triageTimeoutSec
        $triageFailure = $triageRun.failure; $triageParsed = $triageRun.parsed
        if ($triageFailure) {
          if ($finalizeRuns) {
            # The tick died outright (start, timeout, exit, no JSON), so nothing says what the finalize did
            # and there is no frontier. The finalize failure is recorded, and the plain frontier runs
            # once (its own read, 1x timeout) so a finalize failure never costs the frontier, as when the
            # two were separate commands. The normal path never gets here and reads once.
            $twake.finalize = [pscustomobject]@{ error = "triage.js finalize did not complete: $triageFailure" }
            $fallback = & $runTriage 'frontier' $frontierTimeoutSec
            if ($fallback.failure) { $twake.frontierError = $fallback.failure } else { $frontier = $fallback.parsed }
          } else { $twake.frontierError = $triageFailure }
        }
        elseif (-not $finalizeRuns) { $frontier = $triageParsed }
        else {
          $frontier = $triageParsed.frontier
          # A frontierError in the JSON is a frontier that threw on local state AFTER the finalize
          # completed (exit 0, so the finalize result and its audit line survive). A second frontier call
          # would throw the same way, so nothing falls back: it is recorded and wakes nothing.
          if (-not $frontier) { $twake.frontierError = if ($triageParsed.PSObject.Properties['frontierError'] -and $triageParsed.frontierError) { "triage.js frontier failed after the finalize: $(Get-OneLine "$($triageParsed.frontierError)" 200)" } else { "triage.js tick returned no frontier: $(Get-OneLine $triageRun.stdout 200)" } }
          $finResult = $triageParsed.finalize
          if (-not $finResult) { $twake.finalize = [pscustomobject]@{ error = "triage.js finalize returned no result: $(Get-OneLine $triageRun.stdout 200)" } }
          elseif ($finResult.PSObject.Properties['error'] -and $finResult.error) { $twake.finalize = [pscustomobject]@{ error = "triage.js finalize failed: $(Get-OneLine "$($finResult.error)" 200)" } }
          else {
            $twake.finalize = [pscustomobject]@{ finalized = @($finResult.finalized | ForEach-Object { [pscustomobject]@{ issue = $_.issue; url = "$($_.url)" } }); left = @($finResult.left); errors = @($finResult.errors); error = $null }
            if (@($finResult.finalized).Count -gt 0) {
              $finNumbers = (@($finResult.finalized | ForEach-Object { "#$($_.issue)" }) -join ', ')
              try { $null = Write-FleetWakeAudit -Kind 'triage-finalize' -Title 'Fleet watchdog: exact approval finalized' -Body "$tenantName finalized $finNumbers by script (exact Approved)" -Detail ([pscustomobject]@{ tenant = $tenantName; finalized = @($finResult.finalized) }) } catch {}
            }
          }
        }
      }
      if ($frontier) {
        $twake.counts = $frontier.counts
        foreach ($item in @($frontier.eligible)) { $twake.evidence += "$($item.kind) #$($item.number)" }
        $triageShadow.tenants += [pscustomobject]@{ tenant = $tenantName; counts = $frontier.counts; proposeNow = @($frontier.proposeNow); consumedThrough = $frontier.consumedThrough; eligible = @($frontier.eligible | ForEach-Object { [pscustomobject]@{ kind = "$($_.kind)"; number = $_.number; reason = "$($_.reason)" } }); skipped = @($frontier.skipped); premises = $frontier.premises }
      } else { $triageShadow.tenants += [pscustomobject]@{ tenant = $tenantName; error = $twake.frontierError } }
      # #204: a record the Principal escalated that has since left escalated or hold wakes the Principal, not the lead.
      $pResolved = New-Object System.Collections.ArrayList
      $pLaunchedAt = $null
      $pRosterRow = $null; if ($liveRoster) { $pRosterRow = @($liveRoster.sessions | Where-Object { "$($_.name)" -eq $principalName -and $_.status -eq 'active' -and $_.launchedAt } | Sort-Object { ConvertTo-UtcDateTime $_.launchedAt } -Descending)[0] }
      if ($pRosterRow) { $pLaunchedAt = ConvertTo-UtcDateTime $pRosterRow.launchedAt }
      $pConsumed = $null; if ($triageState.tenants.PSObject.Properties[$tenantName] -and $triageState.tenants.$tenantName.PSObject.Properties['outboxConsumedThrough']) { $pConsumed = ConvertTo-UtcDateTime $triageState.tenants.$tenantName.outboxConsumedThrough }
      $pLines = New-Object System.Collections.ArrayList   # fleet #454: the delivered lines, so the watermark is their time
      $null = Get-UnconsumedWakes -TenantName $tenantName -Since $pLaunchedAt -ConsumedThrough $pConsumed -SelfActor $principalName -Recipient principal -Details $pResolved -Lines $pLines
      foreach ($r in $pResolved) { $twake.evidence += "resolved $r" }
      if (-not $principalLive) { $twake.decision = 'shadow'; $twake.reason = 'state/flags/principal-live absent: frontier recorded, nothing launched'; $triageWakes += [pscustomobject]$twake; continue }
      if ($mode -ne 'live') { $twake.reason = "supervision mode is $mode, not live"; $triageWakes += [pscustomobject]$twake; continue }
      if ($paused) { $twake.reason = 'PAUSE set'; $triageWakes += [pscustomobject]$twake; continue }
      # ticket 453 (#450 ruling): this tick's read is the state, since the frontier is read every tick. Raised only where the wake would have acted, so shadow and paused ticks page nothing.
      if ($twake.frontierError) { $twake.reason = 'frontier unreadable; waking nothing (fail closed)'; $wakeConditions += [pscustomobject]@{ key = "triage-frontier-unreadable:principal:$tenantName"; kind = 'triage-frontier-unreadable'; detail = "the Principal's triage frontier for $tenantName is unreadable ($(Get-OneLine "$($twake.frontierError)" 200)); its triage wakes nothing for that Tenant until the frontier reads again"; url = $null }; $triageWakes += [pscustomobject]$twake; continue }
      if ($twake.evidence.Count -eq 0) { $twake.reason = 'nothing to wake for'; $triageWakes += [pscustomobject]$twake; continue }
      $principalTarget = Get-WakeTarget $daemon $principalName $busyQuietMinutes $now; $principalRow = if ($principalTarget) { $principalTarget.row }
      if (-not $principalRow) { $twake.reason = 'no running principal session (launchNeeded covers a missing one)'; $triageWakes += [pscustomobject]$twake; continue }
      $principalStanding = $principalTarget.standing   # fleet #149, as the lead wake above
      if (@('idle', 'background', 'reaped') -notcontains $principalStanding.standing) {
        $twake.reason = "principal is $($principalRow.status), not idle"; if ("$($principalRow.status)" -eq 'busy') { $twake.reason += " ($($principalStanding.reason))" }
        $triageWakes += [pscustomobject]$twake; continue
      }
      if (@('background', 'reaped') -contains $principalStanding.standing) { $twake.boundary = $principalStanding.reason }
      $tdigest = ($twake.evidence -join '; ')
      $tState = $null; if ($triageState.tenants.PSObject.Properties[$tenantName]) { $tState = $triageState.tenants.$tenantName }
      if ($tState -and "$($tState.digest)" -eq $tdigest -and $tState.lastAt) {
        $tLast = ConvertTo-UtcDateTime $tState.lastAt
        if ($tLast -and ($now - $tLast).TotalMinutes -lt $wakeCooldown) { $twake.decision = 'cooldown'; $twake.reason = "same evidence woken at $($tState.lastAt); cooldown $wakeCooldown min"; $triageWakes += [pscustomobject]$twake; continue }
      }
      $twake.decision = 'wake'
      $tRotateRaw = ''; $tRotateOut = $null
      try { $tRotateRaw = & "$PSScriptRoot\rotate.ps1" -Name $principalName -Wake $tdigest 2>&1 | Out-String; $tRotateOut = ConvertFrom-LastJsonLine $tRotateRaw } catch { $twake.reason = "rotate.ps1 threw: $(Get-OneLine $_.Exception.Message 200)" }
      $tRotated = $false
      if ($tRotateOut -and $tRotateOut.PSObject.Properties['rotated']) { $tRotated = (@($tRotateOut.rotated) -contains $principalName) }
      $twake.outcome = if ($tRotateOut -and $tRotateOut.PSObject.Properties['outcomes']) { @($tRotateOut.outcomes | Where-Object { $_.name -eq $principalName } | Select-Object -First 1) | Select-Object -First 1 } else { Get-OneLine $tRotateRaw 200 }
      if ($tRotated) {
        $twake.decision = 'woken'
        # fleet #454: the watermark is the newest delivered line's time (a line written after this tick's read is not skipped, a delivered one is not sent twice);
        # with no line delivered the prior watermark stands.
        $tWm = $null; if ($triageState.tenants.PSObject.Properties[$tenantName] -and $triageState.tenants.$tenantName.PSObject.Properties['outboxConsumedThrough']) { $tWm = $triageState.tenants.$tenantName.outboxConsumedThrough }
        if ($pLines.Count -gt 0) { $tWm = (@($pLines | ForEach-Object { $_.at } | Sort-Object -Descending)[0]).ToString('o') }
        $triageState.tenants | Add-Member -NotePropertyName $tenantName -NotePropertyValue ([pscustomobject]@{ lastAt = (Now-Iso); digest = $tdigest; outboxConsumedThrough = $tWm }) -Force
        try { Write-Json $triageStatePath $triageState } catch {}
        try { $twake.alert = Write-FleetWakeAudit -Kind 'triage-wake' -Title 'Fleet watchdog: triage wake' -Body "$principalName relaunched for $tdigest" -Detail ([pscustomobject]@{ tenant = $tenantName; principal = $principalName; evidence = $twake.evidence; outcome = $twake.outcome }) } catch { $twake.alert = "alert failed: $(Get-OneLine $_.Exception.Message 120)" }
      } else {
        # fleet #359: a failed outcome means the Principal was not woken, not a boundary wait: it pages wake-failed until it clears.
        $twake.decision = if ($twake.outcome -and "$($twake.outcome.status)" -eq 'failed') { 'failed' } else { 'deferred' }
        if (-not $twake.reason) { $twake.reason = "rotate.ps1 did not rotate: $(Get-OneLine ($tRotateOut | ConvertTo-Json -Compress -Depth 6) 200)" }
        if ($twake.decision -eq 'failed') { $wakeConditions += [pscustomobject]@{ key = "wake-failed:$principalName"; kind = 'wake-failed'; detail = "$principalName was not woken ($tdigest): rotate.ps1 failed: $(Get-OneLine "$($twake.outcome.reason)" 200)"; url = $null } }
      }
      $triageWakes += [pscustomobject]$twake
    }
    try { [IO.Directory]::CreateDirectory("$FleetHome\state\watchdog") | Out-Null; Write-Json "$FleetHome\state\watchdog\triage-frontier.json" ([pscustomobject]$triageShadow) } catch {}
    try { Write-Json $triageStatePath $triageState } catch {}
  }

  # --- arbiter wake (ADR 0017). The twin of the triage wake above: the Arbiter's frontier
  # --- (`triage.js frontier --role arbiter`: open Triage proposals with no verdict) is computed
  # --- every tick and written to state/watchdog/triage-frontier-arbiter.json, the shadow record
  # --- Cory reads before creating state/flags/arbiter-live. Only while that flag stands, in live
  # --- mode, with no PAUSE, is an idle ar-<tenant> rotated for a non-empty frontier, under the
  # --- same guards: one per tenant per tick, the same cooldown on identical evidence
  # --- (state/watchdog/triage-wake-arbiter.json), the boundary inside rotate.ps1, and
  # --- state/flags/triage-wake-off as the rollback. A missing arbiter under the live flag is
  # --- launchNeeded's job, not this block's. An unreadable frontier wakes nothing (fail closed).
  # --- The frontier is empty under state/flags/arbiter-suspended-<tenant> (only Cory removes it).
  $arbiterWakes = @()
  if (-not $Verify -and -not $triageOff) {
    $arbiterLive = Test-Path "$FleetHome\state\flags\arbiter-live"
    $arbiterShadow = [ordered]@{ at = (Now-Iso); live = [bool]$arbiterLive; mode = $mode; tenants = @() }
    $arbiterNode = $null; try { $arbiterNode = Get-NodeExe } catch {}
    $arbiterStatePath = "$FleetHome\state\watchdog\triage-wake-arbiter.json"
    $arbiterState = $null; try { $arbiterState = Read-Json $arbiterStatePath } catch {}
    if (-not $arbiterState) { $arbiterState = [pscustomobject]@{ tenants = [pscustomobject]@{} } }
    if ($null -eq $arbiterState.PSObject.Properties['tenants']) { $arbiterState | Add-Member -NotePropertyName tenants -NotePropertyValue ([pscustomobject]@{}) -Force }
    foreach ($tenantFile in @(Get-ChildItem "$FleetHome\tenants" -Filter *.json -ErrorAction SilentlyContinue)) {
      $tenant = $null; try { $tenant = Read-Json $tenantFile.FullName } catch {}
      if (-not $tenant) { continue }
      $tenantName = "$($tenant.name)"; if (-not $tenantName) { $tenantName = $tenantFile.BaseName }
      $arbiterName = "ar-$tenantName"
      $awake = [ordered]@{ tenant = $tenantName; arbiter = $arbiterName; evidence = @(); decision = 'none'; reason = ''; outcome = $null; alert = $null; frontierError = $null; counts = $null }
      # Under PAUSE the Arbiter's frontier is empty by definition, so it is not computed: a wedged node must not double a paused tick's stall.
      if ($paused) { $awake.reason = 'PAUSE set'; $arbiterShadow.tenants += [pscustomobject]@{ tenant = $tenantName; paused = $true; suspended = $false; eligible = @(); counts = $null; skipped = @() }; $arbiterWakes += [pscustomobject]$awake; continue }
      $aFrontier = $null
      if (-not $arbiterNode) { $awake.frontierError = 'node not found (FLEET_NODE_PATH or PATH)' }
      else {
        $aArgs = @("$PSScriptRoot\triage.js", 'frontier', '--root', $FleetHome, '--tenant', $tenantName, '--role', 'arbiter')
        if ($env:FLEET_TRIAGE_ISSUES_FIXTURE) { $aArgs += @('--fixture', $env:FLEET_TRIAGE_ISSUES_FIXTURE) }
        $ab = Invoke-BoundedExe -FilePath $arbiterNode -ArgumentList $aArgs -TimeoutSec $frontierTimeoutSec -Name "node triage.js frontier --role arbiter $tenantName"
        if ($ab.startError) { $awake.frontierError = "triage.js could not start: $(Get-OneLine $ab.startError 200)" }
        elseif ($ab.timedOut) { $awake.frontierError = "triage.js timed out after ${frontierTimeoutSec}s and was killed" }
        elseif ($ab.exitCode -ne 0) { $awake.frontierError = "triage.js exited $($ab.exitCode)`: $(Get-OneLine (($ab.stdout + ' ' + $ab.stderr)) 200)" }
        else { $aFrontier = ConvertFrom-LastJsonLine $ab.stdout; if (-not $aFrontier) { $awake.frontierError = "triage.js returned no JSON: $(Get-OneLine $ab.stdout 200)" } }
      }
      if ($aFrontier) {
        $awake.counts = $aFrontier.counts
        foreach ($item in @($aFrontier.eligible)) { $awake.evidence += "$($item.kind) #$($item.number)" }
        $arbiterShadow.tenants += [pscustomobject]@{ tenant = $tenantName; counts = $aFrontier.counts; suspended = [bool]$aFrontier.suspended; paused = [bool]$aFrontier.paused; eligible = @($aFrontier.eligible | ForEach-Object { [pscustomobject]@{ kind = "$($_.kind)"; number = $_.number; escalation = [bool]$_.escalation } }); skipped = @($aFrontier.skipped) }
      } else { $arbiterShadow.tenants += [pscustomobject]@{ tenant = $tenantName; error = $awake.frontierError } }
      if (-not $arbiterLive) { $awake.decision = 'shadow'; $awake.reason = 'state/flags/arbiter-live absent: frontier recorded, nothing launched'; $arbiterWakes += [pscustomobject]$awake; continue }
      if ($mode -ne 'live') { $awake.reason = "supervision mode is $mode, not live"; $arbiterWakes += [pscustomobject]$awake; continue }
      if ($paused) { $awake.reason = 'PAUSE set'; $arbiterWakes += [pscustomobject]$awake; continue }
      # ticket 453 (#450 ruling): the same condition as the Principal's, raised only where the Arbiter's wake would have acted.
      if ($awake.frontierError) { $awake.reason = 'frontier unreadable; waking nothing (fail closed)'; $wakeConditions += [pscustomobject]@{ key = "triage-frontier-unreadable:arbiter:$tenantName"; kind = 'triage-frontier-unreadable'; detail = "the Arbiter's triage frontier for $tenantName is unreadable ($(Get-OneLine "$($awake.frontierError)" 200)); its triage wakes nothing for that Tenant until the frontier reads again"; url = $null }; $arbiterWakes += [pscustomobject]$awake; continue }
      if ($awake.evidence.Count -eq 0) { $awake.reason = if ($aFrontier -and $aFrontier.suspended) { 'arbiter suspended (state/flags/arbiter-suspended); waking nothing' } else { 'nothing to wake for' }; $arbiterWakes += [pscustomobject]$awake; continue }
      $arbiterTarget = Get-WakeTarget $daemon $arbiterName $busyQuietMinutes $now; $arbiterRow = if ($arbiterTarget) { $arbiterTarget.row }
      if (-not $arbiterRow) { $awake.reason = 'no running arbiter session (launchNeeded covers a missing one)'; $arbiterWakes += [pscustomobject]$awake; continue }
      $arbiterStanding = $arbiterTarget.standing   # fleet #149, as the wakes above
      if (@('idle', 'background', 'reaped') -notcontains $arbiterStanding.standing) {
        $awake.reason = "arbiter is $($arbiterRow.status), not idle"; if ("$($arbiterRow.status)" -eq 'busy') { $awake.reason += " ($($arbiterStanding.reason))" }
        $arbiterWakes += [pscustomobject]$awake; continue
      }
      if (@('background', 'reaped') -contains $arbiterStanding.standing) { $awake.boundary = $arbiterStanding.reason }
      $adigest = ($awake.evidence -join '; ')
      $aState = $null; if ($arbiterState.tenants.PSObject.Properties[$tenantName]) { $aState = $arbiterState.tenants.$tenantName }
      if ($aState -and "$($aState.digest)" -eq $adigest -and $aState.lastAt) {
        $aLast = ConvertTo-UtcDateTime $aState.lastAt
        if ($aLast -and ($now - $aLast).TotalMinutes -lt $wakeCooldown) { $awake.decision = 'cooldown'; $awake.reason = "same evidence woken at $($aState.lastAt); cooldown $wakeCooldown min"; $arbiterWakes += [pscustomobject]$awake; continue }
      }
      $awake.decision = 'wake'
      $aRotateRaw = ''; $aRotateOut = $null
      try { $aRotateRaw = & "$PSScriptRoot\rotate.ps1" -Name $arbiterName -Wake $adigest 2>&1 | Out-String; $aRotateOut = ConvertFrom-LastJsonLine $aRotateRaw } catch { $awake.reason = "rotate.ps1 threw: $(Get-OneLine $_.Exception.Message 200)" }
      $aRotated = $false
      if ($aRotateOut -and $aRotateOut.PSObject.Properties['rotated']) { $aRotated = (@($aRotateOut.rotated) -contains $arbiterName) }
      $awake.outcome = if ($aRotateOut -and $aRotateOut.PSObject.Properties['outcomes']) { @($aRotateOut.outcomes | Where-Object { $_.name -eq $arbiterName } | Select-Object -First 1) | Select-Object -First 1 } else { Get-OneLine $aRotateRaw 200 }
      if ($aRotated) {
        $awake.decision = 'woken'
        $arbiterState.tenants | Add-Member -NotePropertyName $tenantName -NotePropertyValue ([pscustomobject]@{ lastAt = (Now-Iso); digest = $adigest }) -Force
        try { Write-Json $arbiterStatePath $arbiterState } catch {}   # fleet #454: per rotation, as the frontier and triage wakes
        try { $awake.alert = Write-FleetWakeAudit -Kind 'triage-wake' -Title 'Fleet watchdog: arbiter wake' -Body "$arbiterName relaunched for $adigest" -Detail ([pscustomobject]@{ tenant = $tenantName; arbiter = $arbiterName; evidence = $awake.evidence; outcome = $awake.outcome }) } catch { $awake.alert = "alert failed: $(Get-OneLine $_.Exception.Message 120)" }
      } else {
        # fleet #359: a failed outcome means the Arbiter was not woken, not a boundary wait: it pages wake-failed until it clears.
        $awake.decision = if ($awake.outcome -and "$($awake.outcome.status)" -eq 'failed') { 'failed' } else { 'deferred' }
        if (-not $awake.reason) { $awake.reason = "rotate.ps1 did not rotate: $(Get-OneLine ($aRotateOut | ConvertTo-Json -Compress -Depth 6) 200)" }
        if ($awake.decision -eq 'failed') { $wakeConditions += [pscustomobject]@{ key = "wake-failed:$arbiterName"; kind = 'wake-failed'; detail = "$arbiterName was not woken ($adigest): rotate.ps1 failed: $(Get-OneLine "$($awake.outcome.reason)" 200)"; url = $null } }
      }
      $arbiterWakes += [pscustomobject]$awake
    }
    try { [IO.Directory]::CreateDirectory("$FleetHome\state\watchdog") | Out-Null; Write-Json "$FleetHome\state\watchdog\triage-frontier-arbiter.json" ([pscustomobject]$arbiterShadow) } catch {}
    try { Write-Json $arbiterStatePath $arbiterState } catch {}
  }

  # --- page conditions ---
  # Ticket 77 (ADR 0012): every condition now carries a `kind` (for Get-PagePriority)
  # separate from its dedupe `key`, and an optional `url` (escalation file path or PR
  # URL) for Send-FleetPage - populated only once a condition actually has one to give.
  $conditions = @()
  if ($checkError) { $conditions += [pscustomobject]@{ key = 'check-failed'; kind = 'check-failed'; detail = "sentinel-check could not run or report: $(Get-OneLine $checkError 300)"; url = $null } }
  foreach ($se in $stateErrors) { $conditions += [pscustomobject]@{ key = 'state-unreadable'; kind = 'state-unreadable'; detail = $se; url = $null } }
  if ($sentinelOff -and $sentinelRow) {
    $conditions += [pscustomobject]@{ key = 'double-actor'; kind = 'double-actor'; detail = "state/flags/sentinel-off stands but a Sentinel session is running (job $($sentinelRow.id)); the supervisor stays in shadow so nothing acts twice. Stop that session: claude stop $($sentinelRow.id)"; url = $null }
  }
  if ($mode -eq 'live' -and $check) {
    foreach ($e in @($check.escalate)) {
      if ($pageKinds -notcontains "$($e.kind)") { continue }
      $conditions += [pscustomobject]@{ key = "escalation:$($e.name):$($e.kind)"; kind = "$($e.kind)"; detail = (Get-OneLine $e.detail 300); escalation = $e; url = $(if ($e.PSObject.Properties['url'] -and $e.url) { "$($e.url)" } else { $null }) }
    }
  }
  $conditions += $stallConditions
  $conditions += $wakeConditions  # fleet #359: the failed wakes above, one wake-failed:<session> each
  # ticket 453: one planner-failed condition per tenant whose planner has not answered since. The tenant file must still exist,
  # or the entry is a leftover no planner answer could ever clear.
  foreach ($pf in @($plannerFailed.PSObject.Properties | Where-Object { Test-Path "$FleetHome\tenants\$($_.Name).json" })) {
    $conditions += [pscustomobject]@{ key = "planner-failed:$($pf.Name)"; kind = 'planner-failed'; detail = "the frontier planner (assignment.js) failed for $($pf.Name): $(Get-OneLine "$($pf.Value.error)" 200); no wake or launch sees that tenant's frontier until a planner answer clears this"; url = $null }
  }
  foreach ($pw in $permissionWaits) {
    $pwDetail = "$($pw.name) (job $($pw.job)) has waited $($pw.waitMin) min on a permission prompt no one can answer in a --bg session: $($pw.needs). Stop it (claude stop $($pw.job)) and relaunch on a model the CLI runs in auto mode, or attach and answer (claude attach $($pw.job))"
    # Keyed by job, not name: a stale daemon row and its relaunch can share a name, and one
    # key per job is also what lets a retired job's page clear while its successor's stands.
    $conditions += [pscustomobject]@{ key = "permission-wait:$($pw.name):$($pw.job)"; kind = 'permission-wait'; detail = $pwDetail; escalation = [pscustomobject]@{ name = $pw.name; kind = 'permission-wait'; detail = $pwDetail; parent = $pw.parent }; url = $null }
  }
  # Cory's ruling 2026-09-18 (fleet #84): a blocked, stale session whose `needs`
  # is a plain ask to a human (never a permission prompt - that is
  # permission-wait's condition, above, never doubled here) pages once, normal
  # priority, so the ask reaches Cory instead of dying with the session when it
  # is later rotated or respawned away. Keyed by name (not job): the same
  # standing ask clears the moment `needs` clears, whichever job answers it.
  foreach ($hw in $humanWaits) {
    $conditions += [pscustomobject]@{ key = "human-wait:$($hw.name)"; kind = 'human-wait'; detail = $hw.needs; url = $null }
  }
  # fleet #149: a between-turns busy-stale row that a wake, a respawn or a heal acted on
  # this tick is being healed, not silent; the next tick re-judges it.
  $actedOn = @()
  $actedOn += @($frontierWakes | Where-Object { $_.decision -eq 'woken' } | ForEach-Object { "$($_.lead)" })
  $actedOn += @($triageWakes | Where-Object { $_.decision -eq 'woken' } | ForEach-Object { "$($_.principal)" })
  $actedOn += @($arbiterWakes | Where-Object { $_.decision -eq 'woken' } | ForEach-Object { "$($_.arbiter)" })
  if ($check) { $actedOn += @($check.respawned | ForEach-Object { "$($_.name)" }) }
  $actedOn += @($healed | Where-Object { $_.ok -eq $true } | ForEach-Object { "$($_.name)" })
  foreach ($bst in $busyStale) {
    if ($bst.standing -eq 'background' -and $actedOn -contains $bst.name) { continue }
    $conditions += [pscustomobject]@{ key = "busy-stale:$($bst.name)"; kind = 'busy-stale'; detail = $bst.detail; url = $null }
  }
  $escCount = @(Get-ChildItem "$FleetHome\state\escalations" -Filter *.json -ErrorAction SilentlyContinue).Count
  $checkEsc = 0; if ($check) { $checkEsc = @($check.escalate).Count }
  $pendingNote = "; $escCount escalation file(s) and $checkEsc check-reported escalation(s) have no live relay"
  # 2026-09-17 QA (fleet #84 review #3): a heal that actually succeeded THIS tick
  # counts as fresh for THIS tick's staleness - without this, a session rotated or
  # respawned moments ago (its daemon row not yet reflecting the fix) still reads
  # as stale and pages fleet-dead in the very tick self-healing acted, saying "the
  # fleet is not self-healing" while it just did. A tick where healing was
  # attempted but capped/refused (no ok:true entries) still pages normally.
  $healedOkThisTick = @($healed | Where-Object { $_.ok -eq $true }).Count -gt 0
  # #302 (ADR 0012 amendment): a static whose human-wait stands is waiting on Cory, not dead; fleet-dead needs a stale static outside that set.
  # Principals and arbiters are wake-driven and count neither way; a static with no known role counts (fails toward paging).
  $staticRoles = @{}; if ($static -and $static.sessions) { foreach ($s in @($static.sessions)) { $staticRoles["$($s.name)"] = "$($s.role)" } }
  $countingStale = @($staleStatics | Where-Object { @('principal', 'arbiter') -notcontains $staticRoles["$($_.name)"] })
  $waitingTick = $fleetDead -and $countingStale.Count -gt 0 -and (@($countingStale | Where-Object { @($humanWaits | ForEach-Object { $_.name }) -notcontains $_.name }).Count -eq 0)
  if ($fleetDead -and -not $waitingTick -and -not $healedOkThisTick) {
    $names = (@($staleStatics | ForEach-Object { "$($_.name):$($_.ageMin)m" }) -join ', ')
    $conditions += [pscustomobject]@{ key = 'fleet-dead'; kind = 'fleet-dead'; detail = "every static heartbeat is stale ($names; threshold $staleMinutes m) and work is waiting; the fleet is not self-healing$pendingNote"; url = $null }
  } elseif ($waitingTick) {
    # Recorded via the shadow line's waitingOnHuman flag below, never a condition; the human-wait conditions carry the page.
  } elseif ($idleTick) {
    # Ticket 75: every static heartbeat is stale but nothing is waiting for any
    # tenant - a session with nothing to do takes no turns too. Recorded via the
    # shadow line's idle flag below, never a condition.
  } elseif ($sentinelStale) {
    $age = @($staleStatics | Where-Object { $_.name -eq 'sentinel' })[0].ageMin
    $conditions += [pscustomobject]@{ key = 'sentinel-stale'; kind = 'sentinel-stale'; detail = "sentinel heartbeat is $age min old (threshold $staleMinutes); respawns and escalation relay are not happening$pendingNote"; url = $null }
  }
  foreach ($ev in ($tripEvals | Where-Object { $_.page })) {
    $conditions += [pscustomobject]@{ key = "launch-retry:$($ev.name)"; kind = 'launch-retry'; detail = "$($ev.failures) consecutive failed launches of $($ev.name) (latest job $($ev.latestJob): $($ev.detail)); $($ev.disposition)"; url = $null }
  }
  # 2026-09-17 QA (fleet #85 review BLOCKER): a no-op respawn trips the same
  # launch-retry condition a genuinely failed launch does - see the
  # respawn-failed.json tracking above, since a wedged 'working' daemon row never
  # shows up in the retryTrips scan this loop reads.
  foreach ($rft in $respawnFailTrips) {
    $rftDetail = "$($rft.failures) consecutive respawn-failed results for $($rft.name) (latest: $($rft.reason)); a no-op respawn never changed the daemon pid"
    if ($rft.launchRefused) { $rftDetail = "$($rft.failures) consecutive launch refusals of $($rft.name) with no session (latest: $($rft.reason)); the launch door refused before any session started" }
    $conditions += [pscustomobject]@{ key = "launch-retry:$($rft.name)"; kind = 'launch-retry'; detail = $rftDetail; url = $null }
  }
  # Ticket 81 (ADR 0012): a date that has passed, in config or on a Notice, is
  # a condition of its own - normal priority, one page per key, cleared the
  # moment the key or the paragraph is gone.
  $datedItems = @()
  if ($fullCycleConfig) { $datedItems += (Find-ExpiredUntilKeys -Obj $fullCycleConfig -Path 'config') }
  $datedItems += (Find-ExpiredNoticeDates)
  foreach ($d in $datedItems) {
    $conditions += [pscustomobject]@{ key = "dated:$($d.where)"; kind = 'dated'; detail = "$($d.where) passed ($($d.value)) and is still in place"; url = $null }
  }
  # fleet #232: an invalid pages priority pages once (paged-state dedupe) and rides every tick line.
  $invalidPagePriority = @(Get-InvalidPagePriorities -PagesConfig $pagesConfig)
  # fleet #274 QA: watchdog.syncStallMinutes (read by sync-integration.ps1) reports the same way; the sync run falls back to 120.
  if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['syncStallMinutes']) {
    $ssm = $watchdogConfig.syncStallMinutes
    if (-not (($ssm -is [int] -or $ssm -is [long] -or $ssm -is [double] -or $ssm -is [decimal]) -and $ssm -gt 0)) {
      $invalidPagePriority += [pscustomobject]@{ key = 'watchdog.syncStallMinutes'; value = "$ssm"; fallback = '120'; expect = 'a number of minutes, more than 0' }
    }
  }
  foreach ($ip in $invalidPagePriority) {
    $conditions += [pscustomobject]@{ key = "config-invalid:$($ip.key)"; kind = 'config-invalid'; detail = "$($ip.key) is '$($ip.value)', not $($ip.expect); pages of that kind fall back to their built-in default until it is fixed"; url = $null }
  }
  # #113 (ADR 0013): the previous tick's deploy step refused to move `live`
  # (not on live, dirty, diverged, fetch or CI unreadable). One page per
  # reason at normal priority; the condition clears when the refusal ends.
  $lastDeploy = $null; try { $lastDeploy = Read-Json "$FleetHome\state\watchdog\deploy.json" } catch {}
  if ($lastDeploy -and "$($lastDeploy.outcome)" -like 'refused:*') {
    $reason = "$($lastDeploy.outcome)".Substring('refused:'.Length)
    $deployDetail = "the live checkout did not advance ($reason): $(Get-OneLine "$($lastDeploy.detail)" 250)"
    $conditions += [pscustomobject]@{ key = "deploy-refused:$reason"; kind = 'deploy-refused'; detail = $deployDetail; url = $null }
  }
  # #336 (ADR 0016 Amendment 8): the previous tick's CLI step could not put the claude CLI on config/cli.json's
  # version. One page, normal priority, naming the reason; the next ok tick rewrites cli.json and the page clears.
  $lastCli = $null; try { $lastCli = Read-Json "$FleetHome\state\watchdog\cli.json" } catch {}
  if ($lastCli -and $lastCli.PSObject.Properties['ok'] -and -not $lastCli.ok) {
    $conditions += [pscustomobject]@{ key = 'cli-install'; kind = 'cli-install'; detail = "the claude CLI is not on config/cli.json's version $($lastCli.version): $(Get-OneLine "$($lastCli.reason)" 250)"; url = $null }
  }
  # fleet #136: the PR watcher is the only thing that advances a Work record past
  # `implementing` and the only thing that wakes a lead for review; when it dies the fleet
  # looks idle, not broken (2026-09-24: 2h20m of failed ticks, no page). Two conditions,
  # both kind watcher-stale (high): `watcher-stale` when state/watch/health.json is older
  # than watchdog.watchStaleMinutes (default 20, four missed 5-minute ticks), unparseable,
  # or missing while any Work record is active; `watcher-stale:failing` when the file
  # reports ok:false for watchdog.watchFailTicks consecutive ticks (default 3; pr-watch.js
  # counts them in consecutiveFailures), naming the failing tenant(s). Both health shapes
  # are read (the aggregate `tenants` map and a --tenant run's single `tenant`).
  # state/flags/pr-watch-off stands down the watcher by design, so it stands down this
  # check. PAUSE does not stop the PR watcher, so it does not suppress this check.
  if (-not (Test-Path "$FleetHome\state\flags\pr-watch-off")) {
    $watchStaleMinutes = 20
    if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['watchStaleMinutes']) { $watchStaleMinutes = [int]$watchdogConfig.watchStaleMinutes }
    $watchFailTicks = 3
    if ($watchdogConfig -and $watchdogConfig.PSObject.Properties['watchFailTicks']) { $watchFailTicks = [int]$watchdogConfig.watchFailTicks }
    $watchHealthPath = "$FleetHome\state\watch\health.json"
    $watchHealth = $null
    $watchHealthPresent = Test-Path -LiteralPath $watchHealthPath
    if ($watchHealthPresent) { try { $watchHealth = Read-Json $watchHealthPath } catch { $watchHealth = $null } }
    $watchAt = if ($watchHealth) { ConvertTo-UtcDateTime $watchHealth.at } else { $null }
    $watchLook = 'check state/watch/watch.log and the Fleet PR watch scheduled task; until it ticks no Work record advances and no lead is woken for review'
    $watchStaleDetail = $null
    if ($watchHealthPresent -and $null -eq $watchAt) {
      $watchStaleDetail = "state/watch/health.json is unreadable or carries no readable 'at'; $watchLook"
    } elseif ($null -ne $watchAt) {
      $watchAge = (New-TimeSpan -Start $watchAt -End $now).TotalMinutes
      if ($watchAge -gt $watchStaleMinutes -or $watchAge -lt -5) { $watchStaleDetail = "the PR watcher last wrote state/watch/health.json $([int][Math]::Floor($watchAge)) min ago (threshold $watchStaleMinutes min); $watchLook" }
    } else {
      $watchActive = 0
      $watchActiveStates = @('assigned', 'implementing', 'pr-open', 'ci-wait', 'review', 'revision', 'hold')
      try {
        $watchActiveFile = Read-Json "$FleetHome\state\work\active.json"
        if ($watchActiveFile -and $watchActiveFile.records) { $watchActive = @($watchActiveFile.records.PSObject.Properties | Where-Object { $watchActiveStates -contains "$($_.Value.state)" }).Count }
      } catch { $watchActive = 1 }   # unreadable: fail toward paging
      if ($watchActive -gt 0) { $watchStaleDetail = "no state/watch/health.json while $watchActive Work record(s) are active; $watchLook" }
    }
    if ($watchStaleDetail) {
      $conditions += [pscustomobject]@{ key = 'watcher-stale'; kind = 'watcher-stale'; detail = $watchStaleDetail; url = $null }
    } elseif ($watchHealth -and $watchHealth.ok -eq $false) {
      $watchStreak = 1
      try { if ([int]$watchHealth.consecutiveFailures -gt 0) { $watchStreak = [int]$watchHealth.consecutiveFailures } } catch {}
      if ($watchStreak -ge $watchFailTicks) {
        $watchFailing = @()
        if ($watchHealth.PSObject.Properties['tenants'] -and $watchHealth.tenants) {
          $watchFailing = @($watchHealth.tenants.PSObject.Properties | Where-Object { $_.Value.ok -eq $false } | ForEach-Object { "$($_.Name): $(Get-OneLine "$($_.Value.error)" 120)" })
        } elseif ($watchHealth.PSObject.Properties['tenant']) {
          $watchFailing = @("$($watchHealth.tenant): $(Get-OneLine "$($watchHealth.error)" 120)")
        }
        $watchWhich = if ($watchFailing.Count) { $watchFailing -join '; ' } else { Get-OneLine "$($watchHealth.error)" 200 }
        $conditions += [pscustomobject]@{ key = 'watcher-stale:failing'; kind = 'watcher-stale'; detail = "the PR watcher failed $watchStreak consecutive ticks (threshold $watchFailTicks): $watchWhich; see state/watch/watch.log"; url = $null }
      }
    }
  }
  # 2026-09-18 QA (review 2, NIT): one name can raise launch-retry:<name> twice in
  # a tick (the daemon-row storm scan and the respawn-failed trip both key on the
  # same name) - the duplicate Add-Member below discarded silently, but a single
  # failed delivery attempt still burned two entries' worth of retry budget for
  # one condition. Dedupe by key, first-wins, before anything downstream sees them.
  $seenConditionKeys = @{}
  $conditions = @($conditions | Where-Object {
    if ($seenConditionKeys.ContainsKey($_.key)) { return $false }
    $seenConditionKeys[$_.key] = $true
    return $true
  })

  # --- page-once-DELIVERED dedupe (2026-09-17 QA, fleet #77 review BLOCKER): a key
  # --- is not "paged" (and so exempt from re-attempt) until Send-FleetPage actually
  # --- confirms delivery (pushover:true, recorded as deliveredAt). Before this fix,
  # --- paged.json was written for every condition BEFORE the send, so a page whose
  # --- delivery failed - unconfigured, a 4xx/5xx, refused, timed out - was marked
  # --- paged and never retried; with pushover.json not yet written, every standing
  # --- condition would have been permanently "paged" without ever reaching Cory.
  # --- A failed attempt (a real pushover:false, never unconfigured/creds-*) counts
  # --- toward `attempts`; past 3 the entry gives up (gaveUpAt) and a log-only line
  # --- records it, so a truly undeliverable page does not retry forever either.
  # --- `unconfigured`/`creds-unreadable`/`creds-incomplete` count as no attempt at
  # --- all and never set deliveredAt: the entry stays exactly as it was, so the
  # --- first tick after Cory wires his phone up delivers it. A corrupt paged.json
  # --- is quarantined, never fatal: the pager must not die of its own state while a
  # --- real condition stands.
  $pagedPath = "$FleetHome\state\watchdog\paged.json"
  $paged = $null
  try { $paged = Read-Json $pagedPath } catch {
    if (-not $Verify) { try { Move-Item $pagedPath "$pagedPath.corrupt-$($now.ToString('yyyyMMddTHHmmssZ'))" -Force } catch {} }
  }
  $oldKeys = @(); if ($paged) { $oldKeys = @($paged.PSObject.Properties.Name) }
  # 2026-09-18 QA (fleet #77 review 2, MAJOR): gaveUpAt was permanent until the
  # condition cleared - a wrong token in pushover.json meant 3 failed ticks, then
  # silence forever (no POST, no toast beyond the log-only page-gave-up line, no
  # fleet-dead repeat) even once Cory fixed it. A given-up entry is eligible
  # again after pages.retryAfterMinutes (default 60), or immediately once
  # the creds file in use (Get-FleetPushoverCredsPath: state/pages, else
  # state/secrets) is newer than gaveUpAt (Cory just fixed it).
  $pageMaxAttempts = 3
  if ($pagesConfig -and $pagesConfig.PSObject.Properties['maxAttempts'] -and $pagesConfig.maxAttempts) { $pageMaxAttempts = [int]$pagesConfig.maxAttempts }
  $pageRetryAfterMinutes = 60
  if ($pagesConfig -and $pagesConfig.PSObject.Properties['retryAfterMinutes'] -and $pagesConfig.retryAfterMinutes) { $pageRetryAfterMinutes = [int]$pagesConfig.retryAfterMinutes }
  $pushoverCredsPath = Get-FleetPushoverCredsPath
  $pushoverCredsMtime = $null
  if (Test-Path $pushoverCredsPath) { try { $pushoverCredsMtime = (Get-Item $pushoverCredsPath).LastWriteTimeUtc } catch {} }
  $nextPaged = [pscustomobject]@{}
  # First pass: pure state carry-forward, no side effects (safe under -Verify too).
  # A pre-this-fix entry (only firstSeen/lastSeen/detail: none of deliveredAt/
  # attempts/gaveUpAt exist) predates delivery tracking; the old code already
  # attempted every newly-seen condition the tick it appeared, so it is treated as
  # delivered at firstSeen here - this fix must not flood re-deliveries for
  # conditions the old code already paged.
  foreach ($c in $conditions) {
    $isNew = ($oldKeys -notcontains $c.key)
    $prevEntry = if ($isNew) { $null } else { $paged.($c.key) }
    $first = if ($prevEntry -and $prevEntry.PSObject.Properties['firstSeen']) { "$($prevEntry.firstSeen)" } else { (Now-Iso) }
    $deliveredAt = if ($prevEntry -and $prevEntry.PSObject.Properties['deliveredAt']) { $prevEntry.deliveredAt } else { $null }
    $attempts = 0; if ($prevEntry -and $prevEntry.PSObject.Properties['attempts']) { try { $attempts = [int]$prevEntry.attempts } catch {} }
    $lastAttemptAt = if ($prevEntry -and $prevEntry.PSObject.Properties['lastAttemptAt']) { $prevEntry.lastAttemptAt } else { $null }
    $lastError = if ($prevEntry -and $prevEntry.PSObject.Properties['lastError']) { $prevEntry.lastError } else { $null }
    $gaveUpAt = if ($prevEntry -and $prevEntry.PSObject.Properties['gaveUpAt']) { $prevEntry.gaveUpAt } else { $null }
    $repeatedAt = if ($prevEntry -and $prevEntry.PSObject.Properties['repeatedAt']) { $prevEntry.repeatedAt } else { $null }
    $url = if ($prevEntry -and $prevEntry.PSObject.Properties['url']) { $prevEntry.url } else { $null }
    if ($prevEntry -and -not ($prevEntry.PSObject.Properties['deliveredAt'] -or $prevEntry.PSObject.Properties['attempts'] -or $prevEntry.PSObject.Properties['gaveUpAt'])) {
      $deliveredAt = $first
    }
    $entryObj = [pscustomobject]@{
      firstSeen = $first; lastSeen = (Now-Iso); detail = $c.detail
      deliveredAt = $deliveredAt; attempts = $attempts; lastAttemptAt = $lastAttemptAt; lastError = $lastError; gaveUpAt = $gaveUpAt
      url = $url
    }
    if ($c.key -eq 'fleet-dead') { $entryObj | Add-Member -NotePropertyName repeatedAt -NotePropertyValue $repeatedAt -Force }
    if ($prevEntry -and $prevEntry.PSObject.Properties['escalationFiledAt']) { $entryObj | Add-Member -NotePropertyName escalationFiledAt -NotePropertyValue $prevEntry.escalationFiledAt -Force }
    $nextPaged | Add-Member -NotePropertyName $c.key -NotePropertyValue $entryObj
  }
  # fleet #454: a tick that could not read the sessions, run the check or read the heal state cannot evaluate the families that
  # depend on it, so they are absent from $conditions only because of the blind read. Their paged entries (delivered, given up,
  # escalation filed) carry forward unchanged; without that the next good tick would page and file each one again.
  # fleet #454 (review 1): the sentinel-check child reads the sessions too. When only it could not, the Watchdog's own read is
  # good and only what the child decides (escalation, the respawn half of launch-retry, human-wait) is blind.
  $childBlind = [bool]($check -and $check.PSObject.Properties['daemonReadError'] -and $check.daemonReadError)
  $sessionBlind = [bool]$daemonReadError -or $childBlind   # also gates notified.json below (review 4)
  $blindPrefixes = @()
  if ($daemonReadError) { $blindPrefixes += 'escalation:', 'permission-wait:', 'launch-retry:', 'busy-stale:', 'human-wait:', 'wake-failed:', 'fleet-dead', 'sentinel-stale', 'double-actor' }
  elseif ($childBlind) { $blindPrefixes += 'escalation:', 'launch-retry:', 'human-wait:', 'double-actor' }
  if ($checkError) { $blindPrefixes += 'escalation:', 'launch-retry:', 'human-wait:' }
  if ($healStateUnreadable) { $blindPrefixes += 'human-wait:' }
  # fleet #453 (review 2): the triage frontier is read only where the wake would act. A tick that did not read it (PAUSE, or a shadow
  # mode, which a blind daemon read forces) keeps a delivered entry; a switched-off wake (no live flag, triage-wake-off) drops it.
  if (-not $triageOff) {
    if ((Test-PrincipalLive) -and ($paused -or $mode -ne 'live')) { $blindPrefixes += 'triage-frontier-unreadable:principal:' }
    if ((Test-ArbiterLive) -and ($paused -or $mode -ne 'live')) { $blindPrefixes += 'triage-frontier-unreadable:arbiter:' }
  }
  if ($paged -and $blindPrefixes.Count -gt 0) {
    foreach ($bp in @($paged.PSObject.Properties)) {
      if ($nextPaged.PSObject.Properties[$bp.Name]) { continue }
      if (@($blindPrefixes | Where-Object { "$($bp.Name)".StartsWith($_) }).Count -gt 0) { $nextPaged | Add-Member -NotePropertyName $bp.Name -NotePropertyValue $bp.Value -Force }
    }
  }

  # --- banner: rebuilt every run from current conditions; absent when healthy ---
  $bannerPath = "$FleetHome\state\watchdog\banner.txt"
  $newlyPagedResults = @()
  $repeatPaged = $null
  if (-not $Verify) {
    if (@($conditions).Count -gt 0) {
      $lines = @("!! FLEET WATCHDOG - $(@($conditions).Count) condition(s) - $(Now-Iso)")
      foreach ($c in $conditions) {
        $since = $nextPaged.($c.key).firstSeen
        $lines += "!! $($c.key): $($c.detail) (since $since)"
      }
      $lines += "!! Check: claude agents --all; bin\status.ps1; state\sentinel\shadow\; clear by fixing the cause (this file rewrites itself every run)."
      [IO.File]::WriteAllText($bannerPath, (($lines -join [Environment]::NewLine) + [Environment]::NewLine), $Utf8)
    } else {
      Remove-Item $bannerPath -ErrorAction SilentlyContinue
    }
    # fleet #454 (review 4): a session-blind tick cannot see which respawns it made, so it leaves notified.json as it was; the next good tick dedupes against it.
    if (-not $sessionBlind) {
      $nextNotified = [pscustomobject]@{}
      foreach ($k in $currentRespawnKeys) { $nextNotified | Add-Member -NotePropertyName $k -NotePropertyValue (Now-Iso) -Force }
      Write-Json $notifiedPath $nextNotified
    }

    # Second pass: side effects. A NEW escalation-carrying condition files its one
    # escalation file here (never re-filed while it stands) and its path becomes the
    # condition's `url`; every condition not yet delivered and not given up gets one
    # Send-FleetPage attempt this tick, at the priority its kind resolves to
    # (Get-PagePriority), carrying its link when it has one - an escalation file
    # path, or a PR URL where a condition carries one, else omitted. -NoToast (tests)
    # only skips Send-FleetPage's own toast; the Pushover POST and the pages.jsonl
    # audit line always run. The banner above is the always-on host echo and is
    # unaffected by delivery success or failure.
    foreach ($c in $conditions) {
      $isNew = ($oldKeys -notcontains $c.key)
      $entry = $nextPaged.($c.key)

      # fleet #274: pages.minAgeMinutes - inside the grace the condition stands (banner, conditions, the
      # carried-forward entry above) but nothing is sent and no attempt is counted; an unreadable
      # firstSeen fails toward paging.
      $inPageGrace = $false
      $pageMinAge = Get-PageMinAgeMinutes -Kind "$($c.kind)" -PagesConfig $pagesConfig
      if ($pageMinAge -gt 0) {
        $firstSeenUtc = ConvertTo-UtcDateTime $entry.firstSeen
        if ($firstSeenUtc -and (New-TimeSpan -Start $firstSeenUtc -End $now).TotalMinutes -lt $pageMinAge) { $inPageGrace = $true }
      }

      # The escalation file is what the dispatcher's reader relays, so a kind with a grace files it when
      # its page is first actually sent (escalationFiledAt in the entry), not on first sight: a flap that
      # clears inside the grace leaves no file, and the reader cannot page ahead of the grace. Every
      # other kind files on first sight, as before.
      $fileEscalation = $false
      if ($c.PSObject.Properties['escalation'] -and $c.escalation) {
        if ($pageMinAge -gt 0) { $fileEscalation = (-not $inPageGrace) -and (-not $entry.PSObject.Properties['escalationFiledAt']) }
        else { $fileEscalation = $isNew }
      }
      if ($fileEscalation) {
        $e = $c.escalation
        $parentName = ''; if ($e.PSObject.Properties['parent']) { $parentName = "$($e.parent)" }
        $escFile = Write-Escalation -From 'supervisor' -Kind "$($e.kind)" -Detail "$($e.detail)" -Name "$($e.name)" -Parent $parentName
        # A condition that carries its own link (an unattested tip's reconciliation PR) keeps it.
        if ($escFile -and -not ($c.PSObject.Properties['url'] -and $c.url)) { $entry.url = "$escFile" }
        $notified += [pscustomobject]@{ name = "$($e.name)"; kind = "$($e.kind)"; parent = $parentName; toastDelivered = $null }
        if ($pageMinAge -gt 0) { $entry | Add-Member -NotePropertyName escalationFiledAt -NotePropertyValue (Now-Iso) -Force }
      }
      # The link is refreshed from the current report each tick: a reconciliation PR that was closed and
      # reopened elsewhere is linked by its new url, with no new page.
      if ($c.PSObject.Properties['url'] -and $c.url) { $entry.url = "$($c.url)" }

      # review 2: a given-up entry gets one more chance once the retry window has
      # passed, or right away once pushover.json was touched after the give-up
      # (fail toward retrying on an unparseable gaveUpAt too). Otherwise the toast
      # still fires every tick (it is free; the on-host echo of "this is still
      # broken" should not stop just because Pushover delivery gave up).
      if ($entry.gaveUpAt) {
        $gaveUpAtUtc = ConvertTo-UtcDateTime $entry.gaveUpAt
        $eligibleAgain = (-not $gaveUpAtUtc) -or ($pushoverCredsMtime -and $pushoverCredsMtime -gt $gaveUpAtUtc) -or ((New-TimeSpan -Start $gaveUpAtUtc -End $now).TotalMinutes -ge $pageRetryAfterMinutes)
        if ($eligibleAgain) {
          $entry.gaveUpAt = $null
          $entry.attempts = 0
        } elseif (-not $NoToast) {
          try { Send-FleetToast 'Fleet watchdog' "$($c.detail) (still failing delivery; last error: $($entry.lastError))" | Out-Null } catch {}
        }
      }

      $deliveredThisTick = $false   # #197: a page delivered in THIS tick has no repeat clock to run yet
      if (-not $entry.deliveredAt -and -not $entry.gaveUpAt -and -not $inPageGrace) {
        $priority = Get-PagePriority -Kind "$($c.kind)" -PagesConfig $pagesConfig
        $pageResult = Send-FleetPage -Kind "$($c.kind)" -Title 'Fleet watchdog' -Body "$($c.detail)" -Priority $priority -Url $entry.url -Detail ([pscustomobject]@{ key = $c.key }) -NoToast:$NoToast
        # `-contains`/`-eq` against a boolean literal on the LEFT coerces any
        # non-empty string (e.g. 'unconfigured') to $true - `-is [bool]` is the
        # only type-exact way to tell a real true/false outcome from a string one.
        $countsAsAttempt = ($pageResult.pushover -is [bool])
        if ($pageResult.pushover -eq $true) {
          $entry.deliveredAt = Now-Iso
          $deliveredThisTick = $true
        } elseif ($countsAsAttempt) {
          $entry.attempts++
          $entry.lastAttemptAt = Now-Iso
          $entry.lastError = "$($pageResult.pushoverError)"
          if ($entry.attempts -ge $pageMaxAttempts) {
            $entry.gaveUpAt = Now-Iso
            try { Write-FleetWakeAudit -Kind 'page-gave-up' -Title 'Fleet watchdog: page delivery gave up' -Body "$($c.key) failed $($entry.attempts) delivery attempts; giving up (last error: $($entry.lastError))" -Detail ([pscustomobject]@{ key = $c.key; attempts = $entry.attempts; lastError = $entry.lastError }) | Out-Null } catch {}
          }
        }
        # A brand-new condition always reports (whatever the outcome, matching
        # "the first sighting must page"); a standing condition only reports a REAL
        # attempt (delivered or a genuine failure) - a standing unconfigured retry
        # is silent every tick until configured, never re-announced as "newly paged".
        if ($isNew -or $countsAsAttempt) { $newlyPagedResults += [pscustomobject]@{ key = $c.key; priority = $priority; page = $pageResult } }
      }

      # Ticket 78 (ADR 0012, 2026-09-17 QA review #7/#8): fleet-dead alone repeats
      # once, at +fleetDeadRepeatMinutes past its DELIVERY time (an undelivered page
      # has no repeat clock to run), never a third time. An unparseable or
      # future-dated deliveredAt fails toward repeating NOW rather than silently
      # losing the one repeat the ADR grants. #197: never in the tick that delivered the first
      # page - that deliveredAt is later than this tick's $now, reads as future-dated, and would
      # page the repeat back to back with the first.
      if ($c.key -eq 'fleet-dead' -and $entry.deliveredAt -and -not $entry.repeatedAt -and -not $deliveredThisTick) {
        $deliveredAtUtc = ConvertTo-UtcDateTime $entry.deliveredAt
        $dueNow = (-not $deliveredAtUtc) -or ($deliveredAtUtc -gt $now) -or ((New-TimeSpan -Start $deliveredAtUtc -End $now).TotalMinutes -ge $fleetDeadRepeatMinutes)
        if ($dueNow) {
          $entry.repeatedAt = Now-Iso
          $repeatBody = "$($c.detail) (repeat: fleet-dead has stood over $fleetDeadRepeatMinutes min with no third page to follow)"
          $repeatResult = Send-FleetPage -Kind 'fleet-dead' -Title 'Fleet watchdog' -Body $repeatBody -Priority $fleetDeadRepeatPriority -Detail ([pscustomobject]@{ key = $c.key; repeat = $true }) -NoToast:$NoToast
          $repeatPaged = [pscustomobject]@{ key = $c.key; priority = $fleetDeadRepeatPriority; page = $repeatResult }
        }
      }
    }
    Write-Json $pagedPath $nextPaged
  }

  # Ticket 81 (ADR 0012): the dead-man ping runs at the end of every tick that
  # reaches this point - PAUSE, -Verify, a live or a shadow run, all alike - and
  # is unconditional here: no `if (-not $Verify)` guard. It deliberately does NOT
  # run from the crash handler below: a Watchdog that is itself crash-looping
  # never gets here, its pings stop, and that silence is exactly what the
  # off-host dead-man service exists to catch. It never fails a tick that does
  # reach it (Send-DeadManPing never throws).
  $deadMan = Send-DeadManPing

  # #113 (ADR 0013): the deploy step, after the dead-man ping so a slow fetch or
  # gh call never delays it. bin/deploy-live.ps1 fast-forwards the live
  # checkout's `live` ref to origin/master when master's `fleet-ci` check is
  # green; state/flags/deploy-hold freezes it; it never does a non-fast-forward
  # and a refusal says why. Bounded like the planner call. A FleetHome that is
  # not a git checkout (a test fixture) is `unmanaged` and spawns nothing.
  # -Verify writes nothing, so it moves no code either. A refusal pages on the
  # next tick through the ordinary condition path (deploy-refused:<reason>,
  # normal priority, once per reason, cleared when the refusal ends);
  # master-red and master-pending are a red or running CI, never a page.
  $deploy = $null
  if (-not $Verify) {
    if (-not (Test-Path "$FleetHome\.git")) {
      $deploy = [pscustomobject]@{ from = $null; to = $null; outcome = 'unmanaged'; detail = 'FleetHome is not a git checkout' }
    } else {
      $deployBounded = Invoke-BoundedExe -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$PSScriptRoot\deploy-live.ps1", '-FleetHome', "$FleetHome") -TimeoutSec $deployTimeoutSec -Name 'deploy-live.ps1'
      $deployAnswer = if ($deployBounded.stdout) { ConvertFrom-LastJsonLine $deployBounded.stdout } else { $null }
      if ($deployBounded.timedOut) { $deploy = [pscustomobject]@{ from = $null; to = $null; outcome = 'refused:timeout'; detail = "deploy-live.ps1 did not finish within $deployTimeoutSec s" } }
      elseif ($deployBounded.startError) { $deploy = [pscustomobject]@{ from = $null; to = $null; outcome = 'refused:start-failed'; detail = (Get-OneLine $deployBounded.startError 200) } }
      elseif (-not $deployAnswer -or -not $deployAnswer.outcome) { $deploy = [pscustomobject]@{ from = $null; to = $null; outcome = 'refused:unreadable'; detail = (Get-OneLine "exit $($deployBounded.exitCode): $($deployBounded.stdout) $($deployBounded.stderr)" 200) } }
      else { $deploy = [pscustomobject]@{ from = $deployAnswer.from; to = $deployAnswer.to; outcome = "$($deployAnswer.outcome)"; detail = $deployAnswer.detail } }
    }
    try {
      [IO.Directory]::CreateDirectory("$FleetHome\state\watchdog") | Out-Null
      Write-Json "$FleetHome\state\watchdog\deploy.json" ([pscustomobject]@{ at = (Now-Iso); from = $deploy.from; to = $deploy.to; outcome = $deploy.outcome; detail = $deploy.detail })
    } catch {}
  }

  # #336 (ADR 0016 Amendment 8): the CLI step, right after the deploy and on every tick. The global CLI is frozen
  # (DISABLE_AUTOUPDATER=1) and config/cli.json names the version the fleet runs; bin/install-cli.ps1 -Global is
  # idempotent, so a matching CLI costs a file read and a mismatch retries each tick until it matches. Bounded at
  # 300 s at most (less when the tick has used its 540 s budget; under 60 s left it defers), and a timeout kills the whole tree (npm included). state/watchdog/cli.json records the answer;
  # the next tick pages {ok:false} as cli-install (normal) and an ok answer clears it. No config/cli.json
  # (a fixture) or -Verify spawns nothing.
  $cliStep = $null
  if (-not $Verify -and (Test-Path -LiteralPath "$FleetHome\config\cli.json")) {
    $cliVersion = ''
    try { $cliVersion = "$((Read-Json "$FleetHome\config\cli.json").version)" } catch {}
    $cliBudgetSec = [Math]::Min($cliTimeoutSec, [int][Math]::Floor($tickBudgetSec - ((Get-Date).ToUniversalTime() - $now).TotalSeconds))
    if ($cliVersion -notmatch '\A\d+\.\d+\.\d+\z') {
      $cliStep = [pscustomobject]@{ ok = $false; version = $cliVersion; reason = 'config/cli.json has no x.y.z version' }
    } elseif ($cliBudgetSec -lt 60) {
      # Too little of the task's 600 s left to run npm safely: keep the last answer (neither page nor clear) and retry next tick.
      $prior = $null; try { $prior = Read-Json "$FleetHome\state\watchdog\cli.json" } catch {}
      $priorOk = if ($prior -and $prior.PSObject.Properties['ok']) { [bool]$prior.ok } else { $true }
      $cliStep = [pscustomobject]@{ ok = $priorOk; version = $cliVersion; reason = $(if ($prior) { $prior.reason } else { $null }); deferred = $true }
    } else {
      $cliBounded = Invoke-BoundedExe -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$PSScriptRoot\install-cli.ps1", '-Version', $cliVersion, '-Global') -TimeoutSec $cliBudgetSec -Name 'install-cli.ps1' -KillTree
      $cliAnswer = if ($cliBounded.stdout) { ConvertFrom-LastJsonLine $cliBounded.stdout } else { $null }
      if ($cliBounded.timedOut) { $cliStep = [pscustomobject]@{ ok = $false; version = $cliVersion; reason = "install-cli.ps1 did not finish within $cliBudgetSec s" } }
      elseif ($cliBounded.startError) { $cliStep = [pscustomobject]@{ ok = $false; version = $cliVersion; reason = (Get-OneLine $cliBounded.startError 200) } }
      elseif (-not $cliAnswer -or -not $cliAnswer.PSObject.Properties['ok']) { $cliStep = [pscustomobject]@{ ok = $false; version = $cliVersion; reason = (Get-OneLine "exit $($cliBounded.exitCode): $($cliBounded.stdout) $($cliBounded.stderr)" 200) } }
      elseif ($cliAnswer.ok) { $cliStep = [pscustomobject]@{ ok = $true; version = $cliVersion; reason = $null } }
      else { $cliStep = [pscustomobject]@{ ok = $false; version = $cliVersion; reason = (Get-OneLine "$($cliAnswer.reason)" 250) } }
    }
    try {
      [IO.Directory]::CreateDirectory("$FleetHome\state\watchdog") | Out-Null
      Write-Json "$FleetHome\state\watchdog\cli.json" ([pscustomobject]@{ at = (Now-Iso); version = $cliStep.version; ok = $cliStep.ok; reason = $cliStep.reason; deferred = [bool]$cliStep.PSObject.Properties['deferred'] })
    } catch {}
  }

  # --- usage limit (#388, spec #382 ruling 6): bin/usage-probe.ps1 takes the hourly reading of the account-wide windows (it probes
  # only when its last attempt, successful or not, is 55 minutes old or more) and pages Cory once per weekly window at 80%. The CLI step's guard applies:
  # no config/cli.json (a fixture) and -Verify spawn nothing. Its answer is the tick's `usage` field; a probe that cannot run or fails
  # is recorded there and never thrown. Under 90 s of the tick budget left it defers to the next tick.
  $usageStep = $null
  if (-not $Verify -and (Test-Path -LiteralPath "$FleetHome\config\cli.json")) {
    $usageBudgetSec = [Math]::Min(120, [int][Math]::Floor($tickBudgetSec - ((Get-Date).ToUniversalTime() - $now).TotalSeconds))
    if ($usageBudgetSec -lt 90) { $usageStep = [pscustomobject]@{ ran = $false; reason = 'deferred: under 90 s of the tick budget left' } }
    else {
      try {
        $usageRaw = & "$PSScriptRoot\usage-probe.ps1" -NoToast:$NoToast -TimeoutSec $usageBudgetSec 2>&1 | Out-String
        $usageStep = ConvertFrom-LastJsonLine $usageRaw
        if (-not $usageStep) { $usageStep = [pscustomobject]@{ ran = $false; ok = $false; error = "usage-probe.ps1 printed no JSON: $(Get-OneLine $usageRaw 200)" } }
      } catch { $usageStep = [pscustomobject]@{ ran = $false; ok = $false; error = "usage-probe.ps1 could not run: $(Get-OneLine $_.Exception.Message 200)" } }
    }
  }

  # --- shadow log for the 08b parity comparison ---
  $proposed = $null
  if ($check) {
    $proposed = [pscustomobject]@{
      respawned = $check.respawned; launchNeeded = $check.launchNeeded; escalate = $check.escalate
      retired = $check.retired; worktrees = $check.worktrees; sync = $check.sync; pause = $check.pause; okCount = @($check.ok).Count
    }
    # A fail-closed tick proposed nothing because it could not see the fleet; parity must not count it as clean.
    if ($check.PSObject.Properties['daemonReadError'] -and $check.daemonReadError) { $proposed | Add-Member -NotePropertyName daemonReadError -NotePropertyValue "$($check.daemonReadError)" }
  }
  $entry = [pscustomobject]@{
    at = (Now-Iso); mode = $mode; modeReason = $modeReason
    conditions = @($conditions | ForEach-Object { $_.key }); newlyPaged = $newlyPagedResults; repeatPaged = $repeatPaged
    checkError = $checkError; proposed = $proposed
    launches = $launches; notified = $notified; waiting = $waiting; healed = $healed; frontierWakes = $frontierWakes; stalls = @($stallLedger | ForEach-Object { [pscustomobject]@{ ic = $_.ic; recordId = $_.recordId; state = $_.state; since = $_.since; outcome = $_.outcome } }); triageWakes = $triageWakes; arbiterWakes = $arbiterWakes
    staleStatics = $staleStatics; retryTrips = $tripEvals; skipWrites = $skipWrites; permissionWaits = $permissionWaits; paused = [bool]$paused; verify = [bool]$Verify; idle = [bool]$idleTick; waitingOnHuman = [bool]$waitingTick
    healStateUnreadable = [bool]$healStateUnreadable; respawnFailStateUnreadable = [bool]$respawnFailStateUnreadable
    deadMan = $deadMan
    # fleet #101: every bounded child that timed out this tick, by name - the tick's own and the check's.
    timeouts = @(@($script:BoundedTimeouts) + @(if ($check -and $check.PSObject.Properties['timeouts']) { $check.timeouts }) | Where-Object { $_ })
    invalidPagePriority = @($invalidPagePriority)
    cli = $(if ($cliStep) { [pscustomobject]@{ version = $cliStep.version; ok = $cliStep.ok; deferred = [bool]$cliStep.PSObject.Properties['deferred'] } } else { $null })
    usage = $usageStep
    deploy = $(if ($deploy) { [pscustomobject]@{ from = $deploy.from; to = $deploy.to; outcome = $deploy.outcome } } else { $null })
  }
  $line = ($entry | ConvertTo-Json -Compress -Depth 8)
  if (-not $Verify) {
    $shadowDir = "$FleetHome\state\sentinel\shadow"
    [IO.Directory]::CreateDirectory($shadowDir) | Out-Null
    [IO.File]::AppendAllText("$shadowDir\$($now.ToString('yyyyMMdd')).jsonl", $line + [Environment]::NewLine, $Utf8)
    # The supervisor's own heartbeat: status.ps1 shows it, the Dispatcher's watch reads it.
    Write-Json "$FleetHome\state\watchdog\last-run.json" ([pscustomobject]@{ at = $entry.at; mode = $mode; modeReason = $modeReason; conditions = $entry.conditions; checkError = $checkError })
  }
  Write-Output $line
  exit 0
} catch {
  # The pager of last resort must not die silently - and its own crash must never mask a
  # condition banner an earlier run already raised: prepend, never replace.
  try {
    $fallbackHome = Split-Path -Parent $PSScriptRoot
    $fallbackBanner = "$fallbackHome\state\watchdog\banner.txt"
    [IO.Directory]::CreateDirectory("$fallbackHome\state\watchdog") | Out-Null
    $existing = ''
    try { if (Test-Path $fallbackBanner) { $existing = [IO.File]::ReadAllText($fallbackBanner) } } catch {}
    $crashLine = "!! FLEET WATCHDOG crashed at $((Get-Date).ToUniversalTime().ToString('o')): $($_.Exception.Message)$([Environment]::NewLine)"
    if ($existing -and $existing.StartsWith('!! FLEET WATCHDOG crashed')) { $existing = '' }   # keep one crash line, keep any condition banner
    [IO.File]::WriteAllText($fallbackBanner, $crashLine + $existing, (New-Object Text.UTF8Encoding $false))
  } catch {}
  Write-Error $_
  exit 1
}
