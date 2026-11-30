#Requires -Version 7.3
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ArchonRun.ps1')
$watch = Join-Path $PSScriptRoot 'Watch-ArchonRun.ps1'
$getStatus = Join-Path $PSScriptRoot 'Get-ArchonRunStatus.ps1'
$getReport = Join-Path $PSScriptRoot 'Get-ArchonRunReport.ps1'
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$evidence = Join-Path $tempRoot "archon-wait-test-$([guid]::NewGuid())"
$workspace = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..')).FullName
$jobs = [Collections.Generic.List[object]]::new()

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Assert-Event($Run, $Lines, [string]$Type) {
    Assert-True (@($Lines).Count -eq 1 -and $Lines -is [string] -and $Lines -notmatch '[\r\n]') 'Expected a single JSON line.'
    $event = $Lines | ConvertFrom-Json
    Assert-True ($event.RunId -ceq $Run.RunId -and $event.EventId -ceq "$($Run.RunId)/terminal" -and
        $event.Type -ceq $Type -and $event.Transcript -ceq $Run.Transcript) "Unexpected event: $Lines"
    Assert-True ((Get-Content -LiteralPath $Run.Terminal -Raw).TrimEnd() -ceq $Lines) 'The event must be persisted before delivery.'
    & $getReport -Transcript $event.Transcript -Workspace $workspace | ConvertFrom-Json
}

$launch = @{ Workspace = $workspace; Mode = 'implement'; Feature = "Fixture`nrequest" }
$timeline = @(
    @{ At = 0; Start = @('implement'); Done = @() }
    @{ At = 75; Start = @('review_a', 'review_b'); Done = @('implement') }
    @{ At = 220; Start = @(); Done = @('review_a') }
    @{ At = 265; Start = @('cross_check_a', 'cross_check_b'); Done = @('review_b') }
    @{ At = 480; Start = @(); Done = @('cross_check_a') }
    @{ At = 595; Start = @(); Done = @('cross_check_b'); Terminal = $true }
)
$outputs = @{
    implement = @{ status = 'implemented'; summary = 'Fixture implemented'; assumptions = @(); questions = @() }
    review_a = @{ findings = @(@{ id = 'A1'; priority = 'P2'; location = 'fixture.ps1:1'; evidence = 'Fixture evidence'
            impact = 'Fixture impact'; proposed_fix = 'Fixture fix' }) }
    review_b = @{ findings = @() }
    cross_check_a = @{ assessments = @() }
    cross_check_b = @{ assessments = @(@{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'P1'; rationale = 'Fixture rationale' }) }
}

try {
    $run = Get-ArchonRunPaths ([guid]::NewGuid()) $evidence
    $attach = @{ RunId = $run.RunId; EvidenceRoot = $evidence }
    Assert-True ($null -eq (& $watch @attach -TimeoutSeconds 1)) 'An attach before launch should time out silently.'
    $status = & $getStatus @attach | ConvertFrom-Json
    Assert-True ($status.State -ceq 'awaiting_launch' -and ![IO.Directory]::Exists($run.Directory)) 'Attach or status created a run.'

    $lease = Start-ArchonRun $run $launch
    try {
        $status = & $getStatus @attach | ConvertFrom-Json
        Assert-True ($status.State -ceq 'running' -and !$status.Event) 'An active launch without a transcript appeared terminal.'
        Write-ArchonRunStart $run $launch 'fixture guide'
        foreach ($stage in $timeline) {
            foreach ($step in $stage.Done) { Write-ArchonRunRecord $run 'node_complete' @{ step = $step; output = $outputs[$step] } }
            foreach ($step in $stage.Start) { Write-ArchonRunRecord $run 'node_start' @{ step = $step } }
            if ($stage.At -eq 75) {
                $status = & $getStatus @attach | ConvertFrom-Json
                Assert-True ($status.State -ceq 'running' -and ($status.Steps.State -join ',') -ceq 'complete,start,start') 'Status lost parallel step progress.'
                Assert-True ($null -eq (& $watch @attach -TimeoutSeconds 1)) 'The bounded fallback leaked progress.'
                foreach ($i in 1..2) {
                    $jobs.Add((Start-Job -ArgumentList $watch, $attach -ScriptBlock {
                        param($watchPath, $arguments)
                        & $watchPath @arguments -TimeoutSeconds 15
                    }))
                }
            }
            if ($stage.Terminal) { Write-ArchonRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable }
        }
        Assert-True ($null -eq (& $watch @attach -TimeoutSeconds 1)) 'The watcher published while the launcher held its lease.'
    } finally {
        $lease.Dispose()
    }

    $eventLine = Receive-Job $jobs[0] -Wait
    $report = Assert-Event $run $eventLine 'findings_ready'
    Assert-True ($report.Completed -and !$report.MissingReviewOutputs.Count -and $report.Findings.Count -eq 1 -and
        $report.Findings[0].ProposedPriority -ceq 'P2' -and $report.Findings[0].PeerPriority -ceq 'P1' -and
        $report.Findings[0].Verdict -ceq 'confirmed') 'The completion report lost the cross-checked finding.'
    Assert-True ((Receive-Job $jobs[1] -Wait) -ceq $eventLine) 'Concurrent watchers delivered different events.'
    Assert-True ((& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A bounded reconnect did not replay the same event.'
    $status = & $getStatus @attach | ConvertFrom-Json
    Assert-True ($status.State -ceq 'terminal' -and $status.Event.EventId -ceq "$($run.RunId)/terminal") 'Status did not recover the missed event.'
    $duplicateRejected = $false
    try { (Start-ArchonRun $run $launch).Dispose() } catch { $duplicateRejected = $true }
    Assert-True ($duplicateRejected -and (& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A repeated launch changed the run.'

    foreach ($scenario in 'failed', 'early', 'incomplete', 'blocked', 'interrupted_before_start') {
        $run = Get-ArchonRunPaths ([guid]::NewGuid()) $evidence
        $lease = Start-ArchonRun $run $launch
        try {
            if ($scenario -notin 'early', 'interrupted_before_start') { Write-ArchonRunStart $run $launch }
            switch ($scenario) {
                'failed' {
                    Write-ArchonRunRecord $run 'node_failed' @{ step = 'review_a'; message = 'Fixture provider failure.' }
                    Write-ArchonRunFailure $run $launch 'Failed steps: review_a.'
                }
                'early' { Write-ArchonRunFailure $run $launch 'Fixture setup failure.' }
                'incomplete' { Write-ArchonRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable }
                'blocked' {
                    Write-ArchonRunRecord $run 'node_complete' @{
                        step = 'implement'
                        output = @{ status = 'blocked'; summary = 'Fixture decision needed'; assumptions = @(); questions = @('Which option?') }
                    }
                    Write-ArchonRunRecord $run 'workflow_complete' @{ status = 'blocked' } -Durable
                }
            }
        } finally {
            $lease.Dispose()
        }
        $eventLine = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
        $report = Assert-Event $run $eventLine $(if ($scenario -eq 'blocked') { 'implementer_blocked' } else { 'failed' })
        switch ($scenario) {
            'failed' { Assert-True (!$report.Completed -and $report.Problems -match 'Fixture provider failure') 'The failed step evidence is missing.' }
            'early' { Assert-True (!$report.Completed -and $report.Problems -match 'Fixture setup failure') 'The early failure evidence is missing.' }
            'incomplete' { Assert-True ($report.Completed -and $report.MissingReviewOutputs.Count -eq 4 -and
                    ($eventLine | ConvertFrom-Json).Message -match 'cross_check_a') 'The incomplete run lost its missing output details.' }
            'blocked' { Assert-True ($report.Completed -and $report.Implementer.Questions[0] -ceq 'Which option?' -and
                    !$report.MissingReviewOutputs.Count) 'The blocked implementer question is missing.' }
            'interrupted_before_start' { Assert-True (!$report.Completed -and $report.Problems -match 'stopped before recording') 'The preflight interruption evidence is missing.' }
        }
    }

    $run = Get-ArchonRunPaths ([guid]::NewGuid()) $evidence
    $owner = Start-Job -ArgumentList $PSScriptRoot, $run, $launch -ScriptBlock {
        param($scripts, $run, $launch)
        $ErrorActionPreference = 'Stop'
        . (Join-Path $scripts 'ArchonRun.ps1')
        $lease = Start-ArchonRun $run $launch
        Write-ArchonRunStart $run $launch
        Write-ArchonRunRecord $run 'node_start' @{ step = 'review_a' }
        [IO.File]::AppendAllText($run.Transcript, '{"type":"node_comp')
        $PID
        Start-Sleep -Seconds 30
    }
    $jobs.Add($owner)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $fixturePid = Receive-Job $owner
        if (!$fixturePid) { Start-Sleep -Milliseconds 50 }
    } while (!$fixturePid -and $clock.Elapsed.TotalSeconds -lt 10)
    Assert-True ($fixturePid -gt 0 -and $fixturePid -ne $PID -and $owner.State -eq 'Running') 'The interruption fixture did not start.'
    Stop-Process -Id $fixturePid -Force
    $eventLine = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 5
    $report = Assert-Event $run $eventLine 'failed'
    Assert-True (!$report.Completed -and $report.Problems -match 'final transcript line was incomplete') 'Interrupted writes were not recovered.'

    $run = Get-ArchonRunPaths ([guid]::NewGuid()) $evidence
    $lease = Start-ArchonRun $run $launch
    try {
        Write-ArchonRunStart $run $launch
        Write-ArchonRunRecord $run 'node_start' @{ step = 'review_a' }
        [IO.File]::AppendAllText($run.Transcript, '{"type":"node_comp')
        $repairHandle = Open-ArchonRunTranscript $run -Repair
        try {
            $status = & {
                # Finish the repair when status encounters the busy transcript.
                function Start-Sleep {
                    param([int]$Milliseconds)
                    $repairHandle.Dispose()
                    Write-ArchonRunFailure $run $launch 'Fixture interrupted during review.'
                }
                & $getStatus -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
            }
        } finally {
            $repairHandle.Dispose()
        }
        Assert-True ($status.State -ceq 'running' -and !$status.Event -and
            $status.Steps.Step -ceq 'review_a' -and $status.Steps.State -ceq 'start') 'Status lost progress during transcript repair.'
    } finally {
        $lease.Dispose()
    }
    $eventLine = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
    $report = Assert-Event $run $eventLine 'failed'
    Assert-True (!$report.Completed -and $report.Problems -match 'Fixture interrupted during review') 'Status changed the recovered outcome.'

    # Simulate chat wake-ups on the same timeline used for the completion fixture.
    $lastTime = ($timeline | Where-Object Terminal).At
    $results = foreach ($mode in 'Legacy periodic wait', 'Notification', 'Bounded fallback') {
        $interval = switch ($mode) {
            'Legacy periodic wait' { 6 }
            'Notification' { $lastTime }
            'Bounded fallback' { 55 }
        }
        $empty = $total = $previous = 0
        do {
            $until = [math]::Min($previous + $interval, $lastTime)
            $visible = if ($mode -eq 'Legacy periodic wait') {
                $timeline | Where-Object { $_.At -gt $previous -and $_.At -le $until }
            } else { $until -eq $lastTime }
            $total++
            if (!$visible) { $empty++ }
            $previous = $until
        } while ($previous -lt $lastTime)
        [pscustomobject]@{ Mode = $mode; TotalWakeUps = $total; EmptyWakeUps = $empty }
    }
    Assert-True (($results.TotalWakeUps -join ',') -ceq '100,1,11' -and
        ($results.EmptyWakeUps -join ',') -ceq '95,0,10') 'Unexpected simulated wake-up counts.'
    $results | Format-Table
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ($evidence -eq (Join-Path $tempRoot ([IO.Path]::GetFileName($evidence))) -and
        [IO.Path]::GetFileName($evidence) -like 'archon-wait-test-*' -and [IO.Directory]::Exists($evidence)) {
        Remove-Item -LiteralPath $evidence -Recurse -Force
    }
}
