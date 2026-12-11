<#
.SYNOPSIS
  Starts Claude Code with Remote Control in a project, so you can steer it from the Claude mobile app,
  and keeps this PC awake (but lets the screen turn off) for as long as Claude runs.

.DESCRIPTION
  Work stays on this PC: your files, Codex sign-in and the usage data limit-router plans with.
  The phone only steers: read progress, answer questions, approve actions, run /gateway-mode.

  Default: an interactive session here that you can also open from the Claude app (claude --remote-control).
  -Server:  Remote Control server mode (claude remote-control): start new sessions from the phone.
  -Continue: with -Server, reattach to the session last recorded for this folder.

  Sleep is held off with SetThreadExecutionState for this process only; it ends when Claude exits or this
  window closes. No admin rights, no power-plan changes.

.EXAMPLE
  .\start-remote.ps1 -Project C:\Users\me\code\my-app
.EXAMPLE
  .\start-remote.ps1 -Project . -Server -Name my-app
#>
[CmdletBinding()]
param(
  [string]$Project = (Get-Location).Path,
  [string]$Name = '',
  [switch]$Server,
  [switch]$Continue
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
  throw 'claude is not on PATH. Install Claude Code first: https://code.claude.com'
}
$Project = (Resolve-Path -LiteralPath $Project).Path
if ($Name -eq '') { $Name = Split-Path -Leaf $Project }

if (-not ('LimitRouter.Power' -as [type])) {
  Add-Type -Namespace LimitRouter -Name Power -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
}
$ES_CONTINUOUS = [uint32]'0x80000000'
$ES_SYSTEM_REQUIRED = [uint32]'0x00000001'

if (-not (Test-Path -LiteralPath (Join-Path $Project '.claude\gateway-router.json'))) {
  Write-Warning "limit-router is not set up in $Project yet. Start the session, then run /gateway-router:init."
}

$previous = [LimitRouter.Power]::SetThreadExecutionState($ES_CONTINUOUS -bor $ES_SYSTEM_REQUIRED)
Push-Location -LiteralPath $Project
try {
  Write-Host "Keeping this PC awake while Claude runs. Open the session in the Claude app (or claude.ai/code) to steer it."
  if ($Server) {
    $claudeArgs = @('remote-control', '--name', $Name)
    if ($Continue) { $claudeArgs += '--continue' }
  } else {
    $claudeArgs = @('--remote-control', $Name)
  }
  & claude @claudeArgs
} finally {
  Pop-Location
  [void][LimitRouter.Power]::SetThreadExecutionState($ES_CONTINUOUS)
  Write-Host 'Sleep settings restored.'
}
