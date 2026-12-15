# Windows PowerShell 5.1. No live route, task or runtime-file operations.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\platform-core-windows-health.ps1')
$script:probes = 0
$script:repairs = 0
$script:starts = 0
$script:status = "healthy"
$script:action = "forward-down"
$script:stack = "Ready"
$script:signature = "A"
$script:running = "running"
$script:online = $true
$epoch = [datetime]::UtcNow
function Write-HealthLog { param($Message) }
function Save-RouteState {}
function Get-StackTask { $script:stack }
function Get-OllamaState { @{ok=$script:online} }
function Get-OllamaExeSignature { $script:signature }
function Start-ScheduledTask {
  param($TaskName, $TaskPath)
  if ($TaskName -ne 'PlatformCoreHostStack' -or $TaskPath -ne '\') { throw "Task scope" }
  $script:starts++
}
function Invoke-RouteProcess {
  param($Mode)
  if ($Mode -eq 'running') { return $script:running }
  if ($Mode -eq 'probe') { $script:probes++; return $script:status }
  $script:repairs++
  $script:lastAction = $Mode
  return $script:action
}
function Check($Seconds, $Expected, $Probes, $Repairs=0, $Starts=0, $Ok=$true) {
  Update-OllamaRoute @{ok=$Ok} $epoch.AddSeconds($Seconds)
  if ($routeState.routeStatus -ne $Expected -or $script:probes -ne $Probes -or
      $script:repairs -ne $Repairs -or $script:starts -ne $Starts) {
    throw "At $Seconds got $($routeState.routeStatus), $script:probes probes, $script:repairs repairs and $script:starts starts"
  }
}
Check 0 healthy 1
foreach ($i in 1..19) { Check ($i*30) healthy 1 }
Check 600 healthy 2
$script:signature = 'B'
Check 630 healthy 3
Check 660 offline 3 0 0 $false
Check 690 healthy 4
$script:running = 'inactive'
Check 1290 inactive 4
$script:running = 'running'
$script:status = 'unrecognized'
Check 1890 unknown 5
Check 1920 unknown 5
$script:status = 'wsl-down'
Check 1980 wsl-down 6
$script:status = 'unknown'
Check 2070 unknown 7
$script:status = 'wsl-down'
Check 2160 wsl-down 8
$script:stack = 'Running'
Check 2250 wsl-down 9
$script:stack = 'Ready'
$script:online = $false
Check 2340 wsl-down 10
$script:online = $true
Check 2430 forward-requested 11 1 1
if ($script:lastAction -ne 'repair-wsl' -or $routeState.lastRepairUtc) { throw 'Premature recovery' }
Check 2520 wsl-down 12 1 1
Check 2610 wsl-down 13 1 1
$script:status = 'gateway-down'
$script:action = 'dns-updated'
Check 2700 gateway-down 14 1 1
Check 2790 dns-updated 15 2 1
if ($script:lastAction -ne 'repair-dns' -or $routeState.lastRepairUtc) { throw 'DNS scope' }
$script:status = 'healthy'
Check 2880 healthy 16 2 1
if (-not $routeState.lastRepairUtc) { throw 'Missing verification' }
Check 2910 healthy 16 2 1
$script:status = 'wsl-down'
$script:action = 'unknown'
Check 3480 wsl-down 17 2 1
Check 3570 unknown 18 3 1
Check 3660 wsl-down 19 3 1
Check 3750 wsl-down 20 3 1
'PASS Windows monitor schedule, safety and recovery'
