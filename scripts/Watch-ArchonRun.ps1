#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$RunId,
    [string]$EvidenceRoot = (Join-Path $HOME '.archon-review/runs'),
    [ValidateRange(0, 86400)][int]$TimeoutSeconds = 0
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ArchonRun.ps1')

$run = Get-ArchonRunPaths $RunId $EvidenceRoot
$clock = [Diagnostics.Stopwatch]::StartNew()
do {
    $event = Get-ArchonTerminalEvent $run
    if ($event) {
        $event
        return
    }
    $delay = if ($TimeoutSeconds) {
        [math]::Min(500, 1000 * $TimeoutSeconds - $clock.ElapsedMilliseconds)
    } else { 500 }
    if ($delay -gt 0) { Start-Sleep -Milliseconds $delay }
} while (!$TimeoutSeconds -or $clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)

# Check once more for an outcome published during the last wait.
Get-ArchonTerminalEvent $run
