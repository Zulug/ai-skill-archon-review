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
    @{ At = 595; Start = @('triage'); Done = @('cross_check_b') }
    @{ At = 620; Start = @(); Done = @('triage'); Terminal = $true }
)
$outputs = @{
    implement = @{ status = 'implemented'; summary = 'Fixture implemented'; assumptions = @(); questions = @() }
    review_a = @{ findings = @(@{ id = 'A1'; priority = 'P2'; location = 'fixture.ps1:1'; evidence = 'Fixture evidence'
            impact = 'Fixture impact'; proposed_fix = 'Fixture fix' }) }
    cross_check_a = @{ assessments = @(@{ peer_id = 'B1'; verdict = 'confirmed'; priority = 'P3'; rationale = 'Fixture rationale B' }) }
    cross_check_b = @{ assessments = @(@{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'P1'; rationale = 'Fixture rationale' }) }
}

$merged = @{
    Key = 'merged'; SourceIds = @('a/A1', 'b/B1'); Status = 'new'; Location = 'fixture.ps1:3'
    Evidence = 'Shared evidence'; Impact = 'Shared impact'; ProposedFix = 'Shared fix'
    TriageNote = 'Both findings describe the same issue.'
    SuspectedFalsePositive = @{ Reason = 'Other caller may handle the case'; Evidence = 'fixture.ps1:5' }
}
$outputs.triage = @{ issues = @($merged) }
$triageSession = [guid]::NewGuid().ToString('D')
$triageBinding = @{ binding = @{ provider = 'codex'; model = @{ requested = 'fixture-a' }; effort = 'medium' } }
$triageTokens = @{ input = 100; cacheRead = 50; cacheWrite = 0; output = 10 }

try {
    $prompts = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'FeatureReviewPrompts.psd1')
    $triageJson = ConvertTo-Json -InputObject $outputs.triage -Depth 10
    Assert-True (Test-Json -Json $triageJson -Schema $prompts.TriageSchema) 'The merged issue fails the triage schema.'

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
                } elseif ($step -eq 'triage') {
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = $step; output = $outputs.triage; session_id = $triageSession
                        execution = $triageBinding; tokens = $triageTokens; duration_ms = 25000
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
    Assert-True ($report.Completed -and !$report.MissingReviewOutputs.Count -and $report.Findings.Count -eq 1 -and
        $report.Findings[0].Key -ceq 'merged' -and $report.Findings[0].Priority -ceq 'P2' -and
        ($report.Findings[0].SourceIds -join ',') -ceq 'a/A1,b/B1' -and
        ($report.Findings[0].Votes -join ',') -ceq 'P2,P1,P2,P3' -and
        $report.Findings[0].Assessments[0].Reviewer -ceq 'cross_check_b' -and
        $report.Findings[0].Assessments[1].Priority -ceq 'P3' -and
        $report.Findings[0].TriageNote -ceq $merged.TriageNote -and
        $report.Findings[0].SuspectedFalsePositive.Evidence -ceq 'fixture.ps1:5' -and
        !$report.Resolved.Count) 'The merged finding lost its sources, recorded votes, median, or triage evidence.'
    $claudeStep = $report.Steps | Where-Object Step -eq 'review_b'
    $triageStep = $report.Steps | Where-Object Step -eq 'triage'
    Assert-True ($claudeStep.RecordedUsd -eq 0.2919 -and $claudeStep.Tokens.Output -eq 44 -and
        $report.EstimatedUsd -eq 0.2919 -and $triageStep.DurationSeconds -eq 25 -and
        $triageStep.FindingsCount -eq 1 -and $report.Tokens.Output -eq 54) 'The report lost step timing, usage, or cost.'
    Assert-True ((Receive-Job $jobs[1] -Wait) -ceq $eventLine) 'Concurrent watchers delivered different events.'
    Assert-True ((& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A bounded reconnect did not replay the same event.'
    $status = & $getStatus @attach | ConvertFrom-Json
    Assert-True ($status.State -ceq 'terminal' -and $status.Event.EventId -ceq "$($run.RunId)/terminal") 'Status did not recover the missed event.'
    Assert-True (($status.Steps | Where-Object Step -ceq 'triage').State -ceq 'complete') 'Status lost the triage step.'
    $duplicateRejected = $false
    try { (Start-ReviewRun $run $launch).Dispose() } catch { $duplicateRejected = $true }
    Assert-True ($duplicateRejected -and (& $watch @attach -TimeoutSeconds 1) -ceq $eventLine) 'A repeated launch changed the run.'

    $bindings = @{
        a = @{ binding = @{ provider = 'codex'; model = @{ requested = 'fixture-a' }; effort = 'high' } }
        b = @{ binding = @{ provider = 'claude'; model = @{ requested = 'fixture-b' }; effort = 'low' } }
    }
    $sessions = @{ a = [guid]::NewGuid().ToString('D'); b = [guid]::NewGuid().ToString('D') }
    $sourceTranscript = $null
    foreach ($stage in 'first', 'blocked', 'resumed', 'missing', 'dispute_tie') {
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
                $reviewAOutput = if ($stage -ne 'resumed') { $outputs.review_a } else {
                    $newFinding = $outputs.review_a.findings[0].Clone()
                    $newFinding.priority = 'P0'
                    @{ findings = @($newFinding) }
                }
                $reviewBOutput = @{ findings = @() }
                $checkAOutput = @{ assessments = @() }
                $checkBOutput = if ($stage -eq 'resumed') {
                    @{ assessments = @(@{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'unassigned'; rationale = 'Agrees' }) }
                } else { $outputs.cross_check_b }
                if ($stage -in 'missing', 'dispute_tie') {
                    $reviewBOutput = $claudeTurn.Result
                    $checkAOutput = @{ assessments = @(@{ peer_id = 'B1'; verdict = 'needs_evidence'; priority = 'unassigned'; rationale = 'Reproduce it' }) }
                }
                if ($stage -eq 'dispute_tie') {
                    $checkBOutput = @{ assessments = @(@{ peer_id = 'A1'; verdict = 'disputed'; priority = 'unassigned'; rationale = 'Unreachable' }) }
                }
                foreach ($side in 'a', 'b') {
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = "review_$side"; output = $(if ($side -eq 'a') { $reviewAOutput } else { $reviewBOutput })
                        session_id = $sessions[$side]
                        execution = $bindings[$side]; prior_tokens = $(if ($side -eq 'a') { $priorTokens })
                        prior_cost_usd = $(if ($side -eq 'b') { $priorCost })
                        tokens = @{ input = 130; cacheRead = 60; cacheWrite = 0; output = 14 }; cost_usd = $(if ($side -eq 'b') { 0.4 })
                    }
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = "cross_check_$side"; output = $(if ($side -eq 'a') { $checkAOutput } else { $checkBOutput })
                        session_id = $sessions[$side]
                        execution = $bindings[$side]; tokens = @{ input = 160; cacheRead = 70; cacheWrite = 0; output = 16 }
                        cost_usd = $(if ($side -eq 'b') { 0.45 })
                    }
                }
                if ($stage -eq 'missing') {
                    Write-ReviewRunRecord $run 'node_start' @{ step = 'triage' }
                    Write-ReviewRunRecord $run 'node_failed' @{ step = 'triage'; message = 'Fixture triage failure.' }
                } else {
                    $oldIssue = $merged.Clone()
                    $oldIssue.Key = 'old'
                    $oldIssue.SourceIds = @('a/A1')
                    $issues = @($oldIssue)
                    $tokens = $triageTokens
                    $priorTriage = $null
                    if ($stage -eq 'first') {
                        $firstRunId = $run.RunId
                        $firstTranscript = $run.Transcript
                    }
                    elseif ($stage -eq 'dispute_tie') { $issues = @($merged) }
                    else {
                        $priorTriage = (Get-ReviewContinuation $sourceTranscript $workspace).SourceTriage
                        $oldIssue.SourceIds = @("$firstRunId/a/A1")
                        $oldIssue.Status = 'resolved'
                        $newIssue = $merged.Clone()
                        $newIssue.Key = 'new'
                        $newIssue.SourceIds = @('a/A1')
                        $issues += $newIssue
                        $tokens = @{ input = 120; cacheRead = 65; cacheWrite = 0; output = 13 }
                    }
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = 'triage'; output = @{ issues = $issues }; session_id = $triageSession
                        resume_session_id = $priorTriage.SessionId; prior_tokens = $priorTriage.Tokens
                        previous_open_source_ids = @(if ($stage -eq 'resumed') { "$firstRunId/a/A1" })
                        execution = $triageBinding; tokens = $tokens
                    }
                }
            }
            Write-ReviewRunRecord $run 'workflow_complete' @{
                status = $(if ($status -eq 'blocked') { 'blocked' } else { 'completed' })
            } -Durable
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
                $continuation.SourceReviewers.b.CostUsd -eq 0.45 -and
                $continuation.SourceTriage.SessionId -ceq $triageSession -and
                $continuation.SourceTriage.Effort -ceq 'medium' -and
                $continuation.SourceTriage.Tokens.output -eq 10 -and
                $continuation.PreviousOpen[0].SourceIds[0] -ceq "$firstRunId/a/A1") 'A blocked correction lost the prior reviewer sessions or their usage.'
        } elseif ($stage -eq 'resumed') {
            $resolvedTranscript = $run.Transcript
            $report = & $getReport -Transcript $run.Transcript -Workspace $workspace -IncludeContinuation | ConvertFrom-Json
            $steps = $report.Steps
            $triageStep = $steps | Where-Object Step -eq 'triage'
            Assert-True ($report.TriageSession.SessionId -ceq $triageSession -and
                $report.TriageSession.Tokens.output -eq 13 -and $triageStep.Tokens.Output -eq 3 -and
                $triageStep.Tokens.CachedInput -eq 15 -and $triageStep.Tokens.UncachedInput -eq 5) 'Resumed triage lost its session or counted prior usage.'
            Assert-True ($report.Findings.Count -eq 1 -and $report.Findings[0].Priority -ceq 'P0' -and
                ($report.Findings[0].Votes -join ',') -ceq 'P0,P0' -and
                $report.Findings[0].Assessments[0].Priority -ceq 'unassigned' -and
                $report.Resolved.Count -eq 1 -and $report.Resolved[0].Status -ceq 'resolved' -and
                $report.Resolved[0].Priority -ceq 'P2' -and
                ($report.Resolved[0].Votes -join ',') -ceq 'P2,P1' -and
                $report.Resolved[0].SourceIds[0] -ceq "$firstRunId/a/A1") 'The correct source votes or resolved list were lost across rounds.'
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
                $pricedSteps.continue.CostBasis -ceq 'incomplete' -and $pricedSteps.triage.EstimatedUsd -eq 0.425 -and $priced.EstimatedUsd -eq 1.675 -and
                ($priced.UnpricedSteps -join ',') -ceq 'continue' -and $priced.PricesAsOf -ceq 'fixture') 'Codex cost estimates are wrong.'
            $unpriced = & $getReport -Transcript $run.Transcript -Workspace $workspace -PriceFile (Join-Path $evidence 'missing.json') | ConvertFrom-Json
            Assert-True ($unpriced.EstimatedUsd -eq 0.15 -and ($unpriced.UnpricedSteps -join ',') -ceq 'continue,review_a,cross_check_a,triage') 'A missing price file changed recorded costs.'
        } elseif ($stage -eq 'missing') {
            $eventLine = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
            $report = Assert-Event $run $eventLine 'findings_ready'
            $status = & $getStatus -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
            Assert-True ($report.Problems -match 'Missing triage output.*Fixture triage failure' -and
                ($status.Steps | Where-Object Step -ceq 'triage').State -ceq 'failed' -and
                !$report.MissingReviewOutputs.Count -and $report.Findings.Count -eq 2 -and !$report.Resolved.Count -and
                $report.Findings[0].SourceIds[0] -ceq 'a/A1' -and $report.Findings[0].Status -ceq 'new' -and
                $report.Findings[0].Priority -ceq 'P2' -and $null -eq $report.Findings[0].TriageNote -and
                $null -eq $report.Findings[0].SuspectedFalsePositive -and
                $report.Findings[1].Priority -ceq 'needs_evidence') 'A triage failure lost the unmerged result or blocked delivery.'
            $continuation = Get-ReviewContinuation $run.Transcript $workspace
            Assert-True (!$continuation.SourceTriage -and $continuation.PreviousOpen.Count -eq 3 -and
                $continuation.PreviousOpen[0].SourceIds[0] -ceq "$($run.RunId)/a/A1" -and
                $continuation.PreviousResolved[0].Key -ceq 'old') 'Fresh triage lost fallback findings or earlier issues.'
        } elseif ($stage -eq 'dispute_tie') {
            $report = & $getReport -Transcript $run.Transcript -Workspace $workspace | ConvertFrom-Json
            Assert-True ($report.Findings.Count -eq 1 -and $report.Findings[0].Priority -ceq 'dispute' -and
                ($report.Findings[0].Votes -join ',') -ceq 'P2,dispute,P2,needs_evidence') 'The lowest-rank tie did not resolve to dispute.'
        }
        $sourceTranscript = $run.Transcript
    }

    foreach ($scenario in 'current_resolved', 'omitted_current', 'omitted_earlier', 'recurrence_resolved', 'regressed', 'rereported_fix') {
        $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $fixtureLaunch = $launch.Clone()
        $issue = $merged.Clone()
        $issue.SourceIds = @('a/A1')
        $issues = @($issue)
        $tokens = $triageTokens
        $priorTriage = $null
        $previousIds = @()
        if ($scenario -in 'omitted_earlier', 'rereported_fix') {
            $fixtureLaunch.Mode = 'continue'
            $fixtureLaunch.ContinueFrom = $firstTranscript
            $prior = Get-ReviewContinuation $firstTranscript $workspace
            $priorTriage = $prior.SourceTriage
            $previousIds = @($prior.PreviousOpen | ForEach-Object SourceIds)
            $tokens = @{ input = 120; cacheRead = 65; cacheWrite = 0; output = 13 }
        }
        if ($scenario -in 'recurrence_resolved', 'regressed') {
            $fixtureLaunch.Mode = 'continue'
            $fixtureLaunch.ContinueFrom = $resolvedTranscript
            $prior = Get-ReviewContinuation $resolvedTranscript $workspace
            $priorTriage = $prior.SourceTriage
            $previousIds = @($prior.PreviousOpen | ForEach-Object SourceIds)
            $tokens = @{ input = 140; cacheRead = 80; cacheWrite = 0; output = 16 }
            $issue.Key = 'old'
            $issue.SourceIds = @($prior.PreviousResolved[0].SourceIds) + 'a/A1'
            $issue.Status = if ($scenario -eq 'regressed') { 'regressed' } else { 'resolved' }
            $openIssue = $merged.Clone()
            $openIssue.Key = 'new'
            $openIssue.SourceIds = $previousIds
            $openIssue.Status = 'still_open'
            $issues += $openIssue
            $problem = "Triage issue 'old' has status 'resolved', which requires a previous open source ID and no current-round source IDs."
        }
        switch ($scenario) {
            'current_resolved' {
                $issue.Status = 'resolved'
                $problem = 'requires a previous open source ID and no current-round source IDs'
            }
            'omitted_current' {
                $issues = @()
                $problem = "Triage omitted source ID 'a/A1'."
            }
            'omitted_earlier' {
                $problem = "Triage omitted source ID '$firstRunId/a/A1'."
            }
            'rereported_fix' {
                $issue.Key = 'old'
                $issue.SourceIds = $previousIds + 'a/A1'
                $issue.Status = 'still_open'
                $issue.SuspectedFalsePositive = @{
                    Reason = 'The fix handles the input before the reported call.'
                    Evidence = 'fixture.ps1:5 checks the input and returns early.'
                }
            }
        }
        $triageOutput = @{ issues = $issues }
        Assert-True (Test-Json -Json (ConvertTo-Json $triageOutput -Depth 10) -Schema $prompts.TriageSchema) 'The triage fixture must pass schema validation.'
        $lease = Start-ReviewRun $run $fixtureLaunch
        try {
            Write-ReviewRunStart $run $fixtureLaunch
            Write-ReviewRunRecord $run 'node_complete' @{
                step = $fixtureLaunch.Mode; output = $outputs.implement
                execution = $bindings.a; session_id = $sessions.a
            }
            Write-ReviewRunRecord $run 'node_complete' @{ step = 'review_a'; output = $outputs.review_a }
            Write-ReviewRunRecord $run 'node_complete' @{ step = 'review_b'; output = @{ findings = @() } }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = 'cross_check_a'; output = @{ assessments = @() }; execution = $bindings.a; session_id = $sessions.a
            }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = 'cross_check_b'; output = $outputs.cross_check_b; execution = $bindings.b; session_id = $sessions.b
            }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = 'triage'; output = $triageOutput; session_id = $triageSession; duration_ms = 25
                resume_session_id = $priorTriage.SessionId; prior_tokens = $priorTriage.Tokens
                execution = $triageBinding; tokens = $tokens; previous_open_source_ids = $previousIds
            }
            Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
        } finally {
            $lease.Dispose()
        }

        $eventLine = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
        $report = Assert-Event $run $eventLine 'findings_ready'
        if ($scenario -eq 'rereported_fix') {
            $finding = $report.Findings[0]
            Assert-True (!$report.Problems.Count -and !$report.Resolved.Count -and $report.Findings.Count -eq 1 -and
                $finding.Key -ceq 'old' -and $finding.Status -ceq 'still_open' -and
                ($finding.SourceIds -join ',') -ceq "$firstRunId/a/A1,a/A1" -and
                ($finding.Votes -join ',') -ceq 'P2,P1,P2,P1' -and $finding.Priority -ceq 'P2' -and
                $finding.SuspectedFalsePositive.Reason -ceq $issue.SuspectedFalsePositive.Reason -and
                $finding.SuspectedFalsePositive.Evidence -ceq $issue.SuspectedFalsePositive.Evidence) 'Triage lost a re-reported fix, its votes, or its false-positive flag.'
            continue
        }
        if ($scenario -eq 'regressed') {
            Assert-True (!$report.Problems.Count -and !$report.Resolved.Count -and $report.Findings.Count -eq 2 -and
                $report.Findings[0].Key -ceq 'old' -and $report.Findings[0].Status -ceq 'regressed' -and
                ($report.Findings[0].SourceIds -join ',') -ceq "$firstRunId/a/A1,a/A1" -and
                $report.Findings[0].Priority -ceq 'P2' -and $report.Findings[1].Status -ceq 'still_open') 'Triage dropped a correctly classified recurrence or its previously open issue.'
            continue
        }
        Assert-True ($report.Problems -match [regex]::Escape($problem) -and !$report.MissingReviewOutputs.Count -and
            !$report.Resolved.Count -and $report.Findings.Count -eq 1 -and $report.Findings[0].Status -ceq 'new' -and
            $report.Findings[0].SourceIds[0] -ceq 'a/A1' -and $report.Findings[0].Priority -ceq 'P2' -and
            $null -eq $report.Findings[0].TriageNote) "Invalid triage output did not fall back for $scenario."
        $priced = & $getReport -Transcript $run.Transcript -Workspace $workspace -PriceFile $priceFile -IncludeContinuation | ConvertFrom-Json
        $triageStep = $priced.Steps | Where-Object Step -eq 'triage'
        $expectedOutput = if ($priorTriage) { 3 } else { 10 }
        $expectedCost = if ($priorTriage) { 0.425 } else { 1.75 }
        Assert-True (!$priced.TriageAvailable -and $priced.TriageSession.SessionId -ceq $triageSession -and
            $triageStep.DurationSeconds -eq 0.025 -and $triageStep.Tokens.Output -eq $expectedOutput -and
            $priced.Tokens.Output -eq $expectedOutput -and $priced.EstimatedUsd -eq $expectedCost) "Rejected triage output lost usage, timing, or its session for $scenario."
        $continuation = Get-ReviewContinuation $run.Transcript $workspace
        Assert-True ($continuation.SourceTriage.SessionId -ceq $triageSession -and $continuation.TriageNeedsEarlierIssues -and
            $continuation.PreviousOpen[0].SourceIds[0] -ceq "$($run.RunId)/a/A1" -and
            (!$priorTriage -or $continuation.PreviousOpen[1].SourceIds[0] -ceq $previousIds[0])) "Continuation lost the session or earlier open issues for $scenario."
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
    # Kill the child process directly so teardown can reap it without a PowerShell job protocol.
    $ownerScript = {
        $ErrorActionPreference = 'Stop'
        $inputData = [Console]::ReadLine() | ConvertFrom-Json -AsHashtable
        . (Join-Path $inputData.Scripts 'ReviewRun.ps1')
        $lease = Start-ReviewRun $inputData.Run $inputData.Launch
        Write-ReviewRunStart $inputData.Run $inputData.Launch
        Write-ReviewRunRecord $inputData.Run 'node_start' @{ step = 'review_a' }
        [IO.File]::AppendAllText($inputData.Run.Transcript, '{"type":"node_comp')
        [Console]::WriteLine('ready')
        Start-Sleep -Seconds 30
    }
    $processInfo = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })))
    $processInfo.UseShellExecute = $false
    $processInfo.RedirectStandardInput = $true
    $processInfo.RedirectStandardOutput = $true
    $childCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ownerScript.ToString()))
    foreach ($argument in '-NoProfile', '-EncodedCommand', $childCommand) { $processInfo.ArgumentList.Add($argument) }
    $owner = [Diagnostics.Process]::Start($processInfo)
    try {
        $inputJson = @{ Scripts = $PSScriptRoot; Run = $run; Launch = $launch } | ConvertTo-Json -Compress -Depth 6
        $owner.StandardInput.WriteLine($inputJson)
        $owner.StandardInput.Close()
        $ready = $owner.StandardOutput.ReadLineAsync()
        Assert-True ($ready.Wait(10000) -and $ready.Result -ceq 'ready' -and !$owner.HasExited) 'The interruption fixture did not start.'
    } finally {
        if (!$owner.HasExited) { $owner.Kill() }
        $owner.WaitForExit()
        $owner.Dispose()
    }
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
    Assert-True (($results.TotalWakeUps -join ',') -ceq '1,12' -and
        ($results.EmptyWakeUps -join ',') -ceq '0,11') 'Unexpected simulated wake-up counts.'
    $results | Format-Table
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ($evidence -eq (Join-Path $tempRoot ([IO.Path]::GetFileName($evidence))) -and
        [IO.Path]::GetFileName($evidence) -like 'feature-review-wait-test-*' -and [IO.Directory]::Exists($evidence)) {
        Remove-Item -LiteralPath $evidence -Recurse -Force
    }
}
