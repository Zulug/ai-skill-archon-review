#Requires -Version 7.3
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')
. (Join-Path $PSScriptRoot 'ReviewSession.ps1')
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
    cross_check_a = @{ assessments = @() }
    cross_check_b = @{ assessments = @(@{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'P1'; rationale = 'Fixture rationale' }) }
}

try {
    $claudeSession = [guid]::NewGuid().ToString()
    $firstResult = @{
        type = 'result'; subtype = 'success'; is_error = $false; session_id = $claudeSession
        structured_output = @{ findings = @(); assessments = @() }
        total_cost_usd = 0.2401
        usage = @{ input_tokens = 10; cache_read_input_tokens = 20; cache_creation_input_tokens = 0
            output_tokens = 40; cache_read_output_tokens = 50 }
    }
    $lastResult = $firstResult.Clone()
    $lastResult.structured_output = @{ findings = @(@{ id = 'B1'; priority = 'P2'; location = 'fixture.ps1:2'
                evidence = 'Claude evidence'; impact = 'Fixture impact'; proposed_fix = 'Fixture fix' }); assessments = @() }
    $lastResult.total_cost_usd = 0.2919
    $lastResult.usage = @{ input_tokens = 1; cache_read_input_tokens = 2; cache_creation_input_tokens = 3
        output_tokens = 4; cache_read_output_tokens = 5 }
    $firstLine = ConvertTo-Json -InputObject $firstResult -Depth 6 -Compress
    $lastLine = ConvertTo-Json -InputObject $lastResult -Depth 6 -Compress
    $single = ConvertFrom-ReviewProviderTurn 'claude' $firstLine $claudeSession
    Assert-True ($single.SessionId -ceq $claudeSession -and $single.CostUsd -eq 0.2401 -and
        $single.Result.findings.Count -eq 0 -and $single.Tokens.input -eq 30 -and $single.Tokens.cacheRead -eq 20 -and
        $single.Tokens.cacheWrite -eq 0 -and $single.Tokens.output -eq 40 -and $single.Tokens.cacheReadOutput -eq 50) 'Single Claude result changed.'
    $claudeTurn = ConvertFrom-ReviewProviderTurn 'claude' "$firstLine`n$lastLine" ([guid]::Empty)
    Assert-True ($claudeTurn.SessionId -ceq $claudeSession -and $claudeTurn.CostUsd -eq 0.2919 -and
        $claudeTurn.Result.findings[0].id -ceq 'B1' -and $claudeTurn.Tokens.input -eq 36 -and
        $claudeTurn.Tokens.cacheRead -eq 22 -and $claudeTurn.Tokens.cacheWrite -eq 3 -and
        $claudeTurn.Tokens.output -eq 44 -and $claudeTurn.Tokens.cacheReadOutput -eq 55) 'Repeated Claude results lost output, cost, or tokens.'

    $firstResult.usage.Remove('cache_read_output_tokens')
    $lastResult.usage.Remove('cache_read_input_tokens')
    $firstMissingLine = ConvertTo-Json -InputObject $firstResult -Depth 6 -Compress
    $lastMissingLine = ConvertTo-Json -InputObject $lastResult -Depth 6 -Compress
    $missing = ConvertFrom-ReviewProviderTurn 'claude' "$firstMissingLine`n$lastMissingLine" $claudeSession
    Assert-True ($null -eq $missing.Tokens.input -and $null -eq $missing.Tokens.cacheRead -and
        $null -eq $missing.Tokens.cacheReadOutput -and $missing.Tokens.cacheWrite -eq 3 -and
        $missing.Tokens.output -eq 44) 'Missing Claude counters changed unrelated totals or were treated as zero.'

    foreach ($override in @(@{ session_id = [guid]::NewGuid().ToString() }, @{ session_id = 'invalid' },
            @{ is_error = $true }, @{ subtype = 'error_during_execution' })) {
        $invalid = $lastResult.Clone()
        foreach ($field in $override.Keys) { $invalid[$field] = $override[$field] }
        $invalidLine = ConvertTo-Json -InputObject $invalid -Depth 6 -Compress
        $parseError = try { ConvertFrom-ReviewProviderTurn 'claude' "$firstLine`n$invalidLine" $claudeSession } catch { $_.Exception.Message }
        Assert-True ($parseError -ceq 'Claude did not return a completed turn with a session ID.') "Claude accepted an invalid second result: $invalidLine"
    }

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
            foreach ($step in $stage.Done) {
                if ($step -eq 'review_b') {
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = $step; output = $claudeTurn.Result; session_id = $claudeTurn.SessionId
                        tokens = $claudeTurn.Tokens; cost_usd = $claudeTurn.CostUsd
                        execution = @{ binding = @{ provider = 'claude'; model = @{ requested = 'fixture-b' } } }
                    }
                } else {
                    Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = $outputs[$step] }
                }
            }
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
    Assert-True ($report.Completed -and !$report.MissingReviewOutputs.Count -and $report.Findings.Count -eq 2 -and
        $report.Findings[0].ProposedPriority -ceq 'P2' -and $report.Findings[0].PeerPriority -ceq 'P1' -and
        $report.Findings[0].Verdict -ceq 'confirmed') 'The completion report lost the cross-checked finding.'
    $claudeStep = $report.Steps | Where-Object Step -eq 'review_b'
    Assert-True ($report.Findings[1].Origin -ceq 'review_b' -and $report.Findings[1].Id -ceq 'B1' -and
        $claudeStep.RecordedUsd -eq 0.2919 -and $claudeStep.Tokens.Output -eq 44 -and
        $report.EstimatedUsd -eq 0.2919) 'The completion report lost the Claude finding, cumulative cost, or summed usage.'
    Assert-True ((Receive-Job $jobs[1] -Wait) -ceq $eventLine) 'Concurrent watchers delivered different events.'
    Assert-True ((& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A bounded reconnect did not replay the same event.'
    $status = & $getStatus @attach | ConvertFrom-Json
    Assert-True ($status.State -ceq 'terminal' -and $status.Event.EventId -ceq "$($run.RunId)/terminal") 'Status did not recover the missed event.'
    $duplicateRejected = $false
    try { (Start-ReviewRun $run $launch).Dispose() } catch { $duplicateRejected = $true }
    Assert-True ($duplicateRejected -and (& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A repeated launch changed the run.'

    $bindings = @{
        a = @{ binding = @{ provider = 'codex'; model = @{ requested = 'fixture-a' }; effort = 'high' } }
        b = @{ binding = @{ provider = 'claude'; model = @{ requested = 'fixture-b' }; effort = 'low' } }
    }
    $sessions = @{ a = [guid]::NewGuid().ToString('D'); b = [guid]::NewGuid().ToString('D') }
    $sourceTranscript = $null
    foreach ($stage in 'first', 'blocked', 'resumed') {
        $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $mode = if ($stage -eq 'first') { 'implement' } else { 'continue' }
        $fixtureLaunch = @{ Workspace = $workspace; Feature = 'Fixture'; Mode = $mode; ContinueFrom = $sourceTranscript }
        $lease = Start-ReviewRun $run $fixtureLaunch
        try {
            Write-ReviewRunStart $run $fixtureLaunch
            $status = if ($stage -eq 'blocked') { 'blocked' } else { 'implemented' }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = $mode; output = @{ status = $status; summary = 'Fixture' }
                session_id = $sessions.a; execution = $bindings.a
            }
            if ($stage -ne 'blocked') {
                $priorTokens = if ($stage -eq 'resumed') { @{ input = 100; cacheRead = 50; cacheWrite = 0; output = 10 } }
                $priorCost = if ($stage -eq 'resumed') { 0.30 }
                foreach ($side in 'a', 'b') {
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = "review_$side"; output = @{ findings = @() }; session_id = $sessions[$side]
                        execution = $bindings[$side]; prior_tokens = $(if ($side -eq 'a') { $priorTokens })
                        prior_cost_usd = $(if ($side -eq 'b') { $priorCost })
                        tokens = @{ input = 130; cacheRead = 60; cacheWrite = 0; output = 14 }; cost_usd = $(if ($side -eq 'b') { 0.4 })
                    }
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = "cross_check_$side"; output = @{ assessments = @() }; session_id = $sessions[$side]
                        execution = $bindings[$side]; tokens = @{ input = 160; cacheRead = 70; cacheWrite = 0; output = 16 }
                        cost_usd = $(if ($side -eq 'b') { 0.45 })
                    }
                }
            }
            Write-ReviewRunRecord $run 'workflow_complete' @{ status = $status } -Durable
        } finally {
            $lease.Dispose()
        }
        if ($stage -eq 'blocked') {
            $continuation = Get-ReviewContinuation $run.Transcript $workspace
            Assert-True ($continuation.SourceImplementer.Step -ceq 'continue' -and
                $continuation.SourceReviewers.a.SessionId -ceq $sessions.a -and
                $continuation.SourceReviewers.a.Tokens.input -eq 160 -and
                $continuation.SourceReviewers.b.SessionId -ceq $sessions.b -and
                $continuation.SourceReviewers.b.Effort -ceq 'low' -and
                $continuation.SourceReviewers.b.CostUsd -eq 0.45) 'A blocked correction lost the prior reviewer sessions or their usage.'
        } elseif ($stage -eq 'resumed') {
            $steps = (& $getReport -Transcript $run.Transcript -Workspace $workspace | ConvertFrom-Json).Steps
            $reviewA = $steps | Where-Object Step -eq 'review_a'
            $checkA = $steps | Where-Object Step -eq 'cross_check_a'
            $reviewB = $steps | Where-Object Step -eq 'review_b'
            $checkB = $steps | Where-Object Step -eq 'cross_check_b'
            Assert-True ($reviewA.Tokens.Output -eq 4 -and $checkA.Tokens.Output -eq 2 -and
                $reviewB.RecordedUsd -eq 0.10 -and $checkB.RecordedUsd -eq 0.05) 'Resumed reviewer usage includes earlier turns.'
            $priceFile = Join-Path $evidence 'prices.json'
            @{ AsOf = 'fixture'; Models = @{ 'fixture-a' = @{
                UncachedInput = 10000; CachedInput = 5000; InputCacheWrites = 20000; InputCacheWritesLong = 40000; Output = 100000
            } } } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $priceFile -Encoding UTF8
            $priced = & $getReport -Transcript $run.Transcript -Workspace $workspace -PriceFile $priceFile | ConvertFrom-Json
            $pricedSteps = @{}
            foreach ($step in $priced.Steps) { $pricedSteps[$step.Step] = $step }
            Assert-True ($pricedSteps.review_a.CostBasis -ceq 'estimated' -and $pricedSteps.review_a.EstimatedUsd -eq 0.65 -and
                $pricedSteps.cross_check_a.EstimatedUsd -eq 0.45 -and $pricedSteps.review_b.CostBasis -ceq 'recorded' -and
                $pricedSteps.continue.CostBasis -ceq 'incomplete' -and $priced.EstimatedUsd -eq 1.25 -and
                ($priced.UnpricedSteps -join ',') -ceq 'continue' -and $priced.PricesAsOf -ceq 'fixture') 'Codex cost estimates are wrong.'
            $unpriced = & $getReport -Transcript $run.Transcript -Workspace $workspace -PriceFile (Join-Path $evidence 'missing.json') | ConvertFrom-Json
            Assert-True ($unpriced.EstimatedUsd -eq 0.15 -and ($unpriced.UnpricedSteps -join ',') -ceq 'continue,review_a,cross_check_a') 'A missing price file changed recorded costs.'
        }
        $sourceTranscript = $run.Transcript
    }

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

    # Simulate chat wake-ups on the same timeline used for the completion fixture.
    $lastTime = ($timeline | Where-Object Terminal).At
    $results = foreach ($mode in 'Notification', 'Bounded fallback') {
        $interval = switch ($mode) {
            'Notification' { $lastTime }
            'Bounded fallback' { 55 }
        }
        $empty = $total = $previous = 0
        do {
            $until = [math]::Min($previous + $interval, $lastTime)
            $total++
            if ($until -lt $lastTime) { $empty++ }
            $previous = $until
        } while ($previous -lt $lastTime)
        [pscustomobject]@{ Mode = $mode; TotalWakeUps = $total; EmptyWakeUps = $empty }
    }
    Assert-True (($results.TotalWakeUps -join ',') -ceq '1,11' -and
        ($results.EmptyWakeUps -join ',') -ceq '0,10') 'Unexpected simulated wake-up counts.'
    $results | Format-Table
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ($evidence -eq (Join-Path $tempRoot ([IO.Path]::GetFileName($evidence))) -and
        [IO.Path]::GetFileName($evidence) -like 'feature-review-wait-test-*' -and [IO.Directory]::Exists($evidence)) {
        Remove-Item -LiteralPath $evidence -Recurse -Force
    }
}
