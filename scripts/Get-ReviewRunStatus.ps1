#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$RunId,
    [string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')

$run = Get-ReviewRunPaths $RunId $EvidenceRoot
$status = [ordered]@{
    RunId = $run.RunId
    State = 'awaiting_launch'
    Workspace = $null
    Transcript = $run.Transcript
    Steps = @()
    Event = $null
}

if ([IO.File]::Exists($run.Launch)) {
    $launch = [IO.File]::ReadAllText($run.Launch) | ConvertFrom-Json
    $status.Workspace = $launch.Workspace
    $status.State = 'running'
    $event = Get-ReviewTerminalEvent $run
    if ($event) {
        $status.State = 'terminal'
        $status.Event = $event | ConvertFrom-Json
    }

    $stream = if ([IO.File]::Exists($run.Transcript)) { Open-ReviewRunTranscript $run }
    if ($stream) {
        $reader = [IO.StreamReader]::new($stream)
        try {
            $lines = $reader.ReadToEnd().Split("`n")
        } finally {
            $reader.Dispose()
        }
        $steps = [ordered]@{}
        for ($i = 0; $i -lt $lines.Count - 1; $i++) {
            if (!$lines[$i]) { continue }
            $entry = $lines[$i] | ConvertFrom-Json
            if ($entry.type -in @('node_start', 'node_complete', 'node_failed')) {
                $steps[$entry.step] = [ordered]@{
                    Step = $entry.step
                    State = $entry.type.Substring('node_'.Length)
                    UpdatedAt = $entry.ts
                }
                if ($entry.type -eq 'node_failed') {
                    $steps[$entry.step].Reason = ConvertTo-ReviewFailureReason $entry
                }
            }
        }
        $status.Steps = @($steps.Values)
    }
}

ConvertTo-Json -InputObject $status -Compress -Depth 6
