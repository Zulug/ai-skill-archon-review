#Requires -Version 7.3
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')
$watch = Join-Path $PSScriptRoot 'Watch-ReviewRun.ps1'
$getStatus = Join-Path $PSScriptRoot 'Get-ReviewRunStatus.ps1'
$getReport = Join-Path $PSScriptRoot 'Get-ReviewRunReport.ps1'
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$evidence = Join-Path $tempRoot "feature-review-wait-test-$([guid]::NewGuid())"
$workspace = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..')).FullName
$jobs = [Collections.Generic.List[object]]::new()

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Assert-Event($Run, $Lines, [string]$Type, [string]$Root = $workspace) {
    Assert-True (@($Lines).Count -eq 1 -and $Lines -is [string] -and $Lines -notmatch '[\r\n]') 'Expected a single JSON line.'
    $event = $Lines | ConvertFrom-Json
    Assert-True ($event.RunId -ceq $Run.RunId -and $event.EventId -ceq "$($Run.RunId)/terminal" -and
        $event.Type -ceq $Type -and $event.Transcript -ceq $Run.Transcript) "Unexpected event: $Lines"
    Assert-True ((Get-Content -LiteralPath $Run.Terminal -Raw).TrimEnd() -ceq $Lines) 'The event must be persisted before delivery.'
    & $getReport -Transcript $event.Transcript -Workspace $Root | ConvertFrom-Json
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
    $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
    $attach = @{ RunId = $run.RunId; EvidenceRoot = $evidence }
    Assert-True ($null -eq (& $watch @attach -TimeoutSeconds 1)) 'An attach before launch should time out silently.'
    $status = & $getStatus @attach | ConvertFrom-Json
    Assert-True ($status.State -ceq 'awaiting_launch' -and ![IO.Directory]::Exists($run.Directory)) 'Attach or status created a run.'

    [void][IO.Directory]::CreateDirectory($evidence)
    $unsupportedTranscript = Join-Path $evidence 'unsupported.jsonl'
    $start = @{ type = 'workflow_start'; workflow_id = $run.RunId; workflow_name = 'feature-review' }
    Set-Content -LiteralPath $unsupportedTranscript -Value (ConvertTo-Json -InputObject $start -Compress)
    $reportError = try { & $getReport -Transcript $unsupportedTranscript -Workspace $workspace } catch { $_.Exception.Message }
    Assert-True ($reportError -ceq 'Use the JSONL transcript of a PowerShell feature-review run.') 'The report accepted a transcript from another runner.'

    $lease = Start-ReviewRun $run $launch
    try {
        $status = & $getStatus @attach | ConvertFrom-Json
        Assert-True ($status.State -ceq 'running' -and !$status.Event) 'An active launch without a transcript appeared terminal.'
        Write-ReviewRunStart $run $launch 'fixture guide'
        foreach ($stage in $timeline) {
            foreach ($step in $stage.Done) { Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = $outputs[$step] } }
            foreach ($step in $stage.Start) { Write-ReviewRunRecord $run 'node_start' @{ step = $step } }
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
            if ($stage.Terminal) { Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable }
        }
        Assert-True ($null -eq (& $watch @attach -TimeoutSeconds 1)) 'The watcher published while the launcher held its lease.'
    } finally {
        $lease.Dispose()
    }

    $eventLine = Receive-Job $jobs[0] -Wait
    $report = Assert-Event $run $eventLine 'findings_ready'
    Assert-True ($report.Completed -and !$report.MissingReviewOutputs.Count -and $report.Findings.Count -eq 1 -and
        $report.Findings[0].ProposedPriority -ceq 'P2' -and $report.Findings[0].PeerPriority -ceq 'P1' -and
        $report.Findings[0].Verdict -ceq 'confirmed' -and $report.Findings[0].Priority -ceq 'P2' -and
        ($report.Findings[0].Votes -join ',') -ceq 'P2,P1') 'The completion report lost the cross-checked finding.'
    Assert-True (!$report.PSObject.Properties['Steps'] -and !$report.Implementer.PSObject.Properties['ResumeCommand']) 'Release reports must omit traces.'
    $traced = & $getReport -Transcript $run.Transcript -Workspace $workspace -Traces | ConvertFrom-Json
    Assert-True ($traced.PSObject.Properties['Steps'] -and $traced.Implementer.PSObject.Properties['ResumeCommand']) 'Debug reports must include traces.'
    Assert-True ((Receive-Job $jobs[1] -Wait) -ceq $eventLine) 'Concurrent watchers delivered different events.'
    Assert-True ((& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A bounded reconnect did not replay the same event.'
    $status = & $getStatus @attach | ConvertFrom-Json
    Assert-True ($status.State -ceq 'terminal' -and $status.Event.EventId -ceq "$($run.RunId)/terminal") 'Status did not recover the missed event.'
    $duplicateRejected = $false
    try { (Start-ReviewRun $run $launch).Dispose() } catch { $duplicateRejected = $true }
    Assert-True ($duplicateRejected -and (& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A repeated launch changed the run.'

    foreach ($scenario in 'failed', 'early', 'incomplete', 'blocked', 'interrupted_before_start') {
        $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $lease = Start-ReviewRun $run $launch
        try {
            if ($scenario -notin 'early', 'interrupted_before_start') { Write-ReviewRunStart $run $launch }
            switch ($scenario) {
                'failed' {
                    Write-ReviewRunRecord $run 'node_failed' @{ step = 'review_a'; message = 'Fixture provider failure.' }
                    Write-ReviewRunFailure $run $launch 'Failed steps: review_a.'
                }
                'early' { Write-ReviewRunFailure $run $launch 'Fixture setup failure.' }
                'incomplete' { Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable }
                'blocked' {
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = 'implement'
                        output = @{ status = 'blocked'; summary = 'Fixture decision needed'; assumptions = @(); questions = @('Which option?') }
                    }
                    Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'blocked' } -Durable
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

    $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
    $owner = Start-Job -ArgumentList $PSScriptRoot, $run, $launch -ScriptBlock {
        param($scripts, $run, $launch)
        $ErrorActionPreference = 'Stop'
        . (Join-Path $scripts 'ReviewRun.ps1')
        $lease = Start-ReviewRun $run $launch
        Write-ReviewRunStart $run $launch
        Write-ReviewRunRecord $run 'node_start' @{ step = 'review_a' }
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

    $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch
        Write-ReviewRunRecord $run 'node_start' @{ step = 'review_a' }
        [IO.File]::AppendAllText($run.Transcript, '{"type":"node_comp')
        $repairHandle = Open-ReviewRunTranscript $run -Repair
        try {
            $status = & {
                # Finish the repair when status encounters the busy transcript.
                function Start-Sleep {
                    param([int]$Milliseconds)
                    $repairHandle.Dispose()
                    Write-ReviewRunFailure $run $launch 'Fixture interrupted during review.'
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

    # A detached launch returns once the run starts and resumes the notified session with its terminal event.
    # The workspace is not a repository, so the launcher fails before any provider runs.
    $plain = Join-Path $evidence 'plain-workspace'
    [void][IO.Directory]::CreateDirectory($plain)
    $fakeLog = Join-Path $evidence 'fake-provider.log'
    # The fake provider records its arguments and the prompt it receives on stdin.
    $fakeCommand = if ($IsWindows) {
        $cmd = Join-Path $evidence 'fake-codex.cmd'
        Set-Content -LiteralPath $cmd -Value "@echo ARGS %*>>`"$fakeLog`"`r`n@findstr `"^`">>`"$fakeLog`""
        $cmd
    } else {
        $sh = Join-Path $evidence 'fake-codex'
        Set-Content -LiteralPath $sh -Value "#!/bin/sh`necho `"ARGS `$*`" >> '$fakeLog'`ncat >> '$fakeLog'"
        & chmod +x $sh
        $sh
    }
    $launcher = Join-Path $PSScriptRoot '../Invoke-FeatureReview.ps1'
    $session = [guid]::NewGuid().ToString()
    $previousCodex = $env:CODEX_BIN_PATH
    $env:CODEX_BIN_PATH = $fakeCommand
    try {
        $started = & $launcher -Workspace $plain -Feature "Fixture 'quoted'`nrequest" -EvidenceRoot $evidence -Detach `
            -NotifySession $session -NotifyProvider codex | ConvertFrom-Json
    } finally {
        $env:CODEX_BIN_PATH = $previousCodex
    }
    Assert-True ($started.State -cin @('running', 'terminal')) "Unexpected detached start: $started"
    $run = Get-ReviewRunPaths $started.RunId $evidence
    $eventLine = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 30
    $report = Assert-Event $run $eventLine 'failed' $plain
    Assert-True (@($report.Problems -match 'Plastic workspace or a git repository').Count -gt 0) 'The detached failure is missing.'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (!(Test-Path -LiteralPath $fakeLog) -and $clock.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
    $delivered = if (Test-Path -LiteralPath $fakeLog) { Get-Content -LiteralPath $fakeLog -Raw }
        else { Get-Content -LiteralPath "$($run.Directory).notify.log" -Raw -ErrorAction SilentlyContinue }
    Assert-True ($delivered -match "ARGS exec --skip-git-repo-check resume $session -" -and
        $delivered.Contains("$($run.RunId)/terminal")) "The terminal event did not resume the session: $delivered"
    $replay = & $launcher -Workspace $plain -Feature 'Fixture' -EvidenceRoot $evidence -RunId $run.RunId -Detach | ConvertFrom-Json
    Assert-True ($replay.State -ceq 'terminal' -and $replay.Event.EventId -ceq "$($run.RunId)/terminal") 'A detached attach did not replay the event.'
    $earlyError = try {
        & $launcher -Workspace $plain -Feature 'Fixture' -EvidenceRoot (Join-Path $plain 'runs') -Detach
    } catch { $_.Exception.Message }
    Assert-True ($earlyError -match 'exited before run .* started') 'A launcher that failed before the run started was not reported.'
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ($evidence -eq (Join-Path $tempRoot ([IO.Path]::GetFileName($evidence))) -and
        [IO.Path]::GetFileName($evidence) -like 'feature-review-wait-test-*' -and [IO.Directory]::Exists($evidence)) {
        Remove-Item -LiteralPath $evidence -Recurse -Force
    }
}
