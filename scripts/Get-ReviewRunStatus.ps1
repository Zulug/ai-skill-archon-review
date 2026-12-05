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
    Reviewers = @()
    Problems = @()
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
        $nodes = @{}
        $events = @(for ($i = 0; $i -lt $lines.Count - 1; $i++) {
            if ($lines[$i]) { $lines[$i] | ConvertFrom-Json }
        })
        $start = $events | Where-Object type -eq 'workflow_start' | Select-Object -First 1
        $prior = $null
        if ($start.resume_from) {
            try {
                $prior = Read-ReviewRoundTranscript $start.resume_from $launch.Workspace
            } catch {
                $status.Problems = @("Resume history unavailable. $($_.Exception.Message)")
            }
        }
        $absent = Get-ReviewAbsences (@($prior.RoundEvents) + $events)
        foreach ($entry in $events) {
            if ($entry.type -in 'node_start', 'node_complete') { $nodes[$entry.step] = $entry }
            if ($entry.type -in 'node_failed', 'reviewer_absent' -and !$nodes.ContainsKey($entry.step)) {
                $nodes[$entry.step] = $entry
            }
            if ($entry.type -in 'node_start', 'node_complete', 'node_failed', 'reviewer_absent') {
                $steps[$entry.step] = [ordered]@{
                    Step = $entry.step
                    State = if ($entry.type -eq 'reviewer_absent') { 'failed' } else { $entry.type.Substring('node_'.Length) }
                    UpdatedAt = $entry.ts
                }
                if ($entry.type -in 'node_failed', 'reviewer_absent') {
                    $steps[$entry.step].Reason = ConvertTo-ReviewFailureReason $entry
                }
            }
        }
        $status.Steps = @($steps.Values)
        if ($start) {
            $letters = if ($null -eq $start.reviewers) { 'a', 'b' } else { $start.reviewers }
            $historyUnavailable = $start.resume_from -and !$prior
            $status.Reviewers = @(Get-ReviewReviewerStates $letters $start.reviewer_models $absent $nodes -HistoryUnavailable:$historyUnavailable)
        }
    }
}

ConvertTo-Json -InputObject $status -Compress -Depth 6
