#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$RunId,
    [string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs'),
    [ValidateRange(0, 86400)][int]$TimeoutSeconds = 0
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')

$run = Get-ReviewRunPaths $RunId $EvidenceRoot
$clock = [Diagnostics.Stopwatch]::StartNew()
do {
    $event = Get-ReviewTerminalEvent $run
    if ($event) {
        $event
        return
    }
    $delay = if ($TimeoutSeconds) {
        [math]::Min(500, 1000 * $TimeoutSeconds - $clock.ElapsedMilliseconds)
    } else { 500 }
    if ($delay -gt 0) { Start-Sleep -Milliseconds $delay }
} while (!$TimeoutSeconds -or $clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)

# Replay the persisted terminal JSON, including failure details, after the last wait.
Get-ReviewTerminalEvent $run
