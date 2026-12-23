$ErrorActionPreference = 'Stop'
function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

$sourceRoot = Split-Path -Parent $PSScriptRoot
$dry = (& powershell -NoProfile -ExecutionPolicy Bypass -File "$sourceRoot\bin\install-model-canary-task.ps1" -DryRun | Out-String) | ConvertFrom-Json

Assert-True ($dry.taskName -eq 'Fleet model canary') 'the task must be named Fleet model canary'
Assert-True ($dry.schedule -eq '03:30 daily') 'the schedule must be 03:30 daily, after the CLI canary at 03:00'
Assert-True ($dry.arguments -match 'run-cli-canary\.ps1') 'the action must run the wrapper'
Assert-True ($dry.arguments -match '-Canary "[^"]*model-canary\.ps1"') 'the wrapper must run model-canary.ps1'
Assert-True ($dry.arguments -match '-Name model-canary') 'the wrapper must be named model-canary'
Assert-True ($dry.arguments -match '-Title "Fleet model canary failed"') 'the page title must be the model title'
Assert-True ($dry.arguments -match '-Stays "The fleet stays on its current models until it runs clean\."') 'the stays sentence must be the model one'
Assert-True (Test-Path $dry.script) 'the wrapper path must exist'
Assert-True (Test-Path (Join-Path $sourceRoot 'bin\model-canary.ps1')) 'the canary script must exist'

$src = Get-Content "$sourceRoot\bin\install-model-canary-task.ps1" -Raw
Assert-True ($src -match 'MultipleInstances IgnoreNew') 'overlapping runs must be ignored, not queued'

Write-Output 'model-canary task tests passed'
