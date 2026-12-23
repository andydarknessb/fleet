# Task Scheduler entry point for the fleet's daily canaries: the CLI canary (fleet #337: bin/cli-canary.ps1, registered by
# install-cli-canary-task.ps1) and the model canary (fleet #477: bin/model-canary.ps1, registered by
# install-model-canary-task.ps1). -Name is the canary's folder under state/, its log file name and its page kind; -Title and
# -Stays are its page's title and closing sentence. One run a day: its JSON line goes to state/<Name>/<Name>.log. A non-zero
# exit (a step could not run) pages: nobody reads the log, and a silent canary freezes the fleet on its current version. A
# probe fail is an issue, exit 0, no page.
[CmdletBinding()]
param(
  [string]$Canary = "$PSScriptRoot\cli-canary.ps1",
  [string[]]$CanaryArgs = @(),
  [string]$Name = 'cli-canary',
  [string]$Title = 'Fleet CLI canary failed',
  [string]$Stays = 'The fleet stays on its current CLI until it runs clean.',
  [switch]$NoToast   # tests
)
. "$PSScriptRoot\_common.ps1"

$outDir = "$FleetHome\state\$Name"
New-Item -ItemType Directory -Force $outDir | Out-Null
$logPath = "$outDir\$Name.log"

$output = & powershell -NoProfile -ExecutionPolicy Bypass -File $Canary @CanaryArgs 2>&1 | Out-String
$exitCode = $LASTEXITCODE
$level = if ($exitCode -eq 0) { 'INFO' } else { 'ERROR' }
[IO.File]::AppendAllText($logPath, "$(Now-Iso) $level exit=$exitCode`r`n$output`r`n", $Utf8)
if ($exitCode -ne 0) {
  $last = $null
  foreach ($line in @($output -split "`n")) { try { $last = $line | ConvertFrom-Json } catch {} }
  $why = if ($last) { "$($last.outcome): $($last.detail)" } else { "exit $exitCode, no result line: $($output.Trim())" }
  Send-FleetPage -Kind $Name -Title $Title -Body "The daily canary could not finish ($why). $Stays Log: state/$Name/$Name.log" -Priority high -NoToast:$NoToast | Out-Null
  exit $exitCode
}
