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

function Test-ReviewerPipeline {
    # Replace the provider calls in an isolated copy. The pipeline builds the real step specs.
    $fixtureRoot = Join-Path $tempRoot "feature-review-reviewers-$([guid]::NewGuid())"
    $fixtureScripts = Join-Path $fixtureRoot 'scripts'
    [void][IO.Directory]::CreateDirectory($fixtureScripts)
    try {
        foreach ($file in 'ReviewRun.ps1', 'ReviewSession.ps1', 'FeatureReviewPrompts.psd1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $fixtureScripts
        }
        $pipelinePath = Join-Path $PSScriptRoot 'Invoke-ReviewPipeline.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($pipelinePath, [ref]$null, [ref]$null)
        $mockProviderCalls = {
            function Resolve-ReviewExecutable([string]$Provider) { "fixture-$Provider" }

            function Invoke-ReviewSteps([hashtable[]]$Specs, [switch]$Optional) {
                $results = @{}
                $phase = $Specs[0].Id -creplace '_[a-z]$', ''
                if ($phase -cin 'review', 'cross_check') {
                    $expected = @($fixtureLetters | ForEach-Object { "${phase}_$_" })
                    Assert-True (($Specs.Id -join ',') -ceq ($expected -join ',')) "Incorrect $phase batch."
                }
                foreach ($spec in $Specs) {
                    $side = $spec.Id[-1].ToString()
                    $sessionId = if ($spec.SessionId -eq [guid]::Empty) { [guid]::NewGuid() } else { $spec.SessionId }
                    $result = switch ($phase) {
                        { $_ -in 'implement', 'continue' } { $outputs.implement }
                        'review' {
                            if ($Mode -eq 'continue') {
                                $binding = $originalSessions.$side
                                Assert-True ($spec.Provider -ceq $binding.Provider -and $spec.Model -ceq $binding.Model -and
                                    $spec.Effort -ceq $binding.Effort -and $spec.SessionId -eq [guid]$binding.SessionId) "review_$side lost its recorded binding or session."
                            } else {
                                Assert-True ($spec.SessionId -eq [guid]::Empty) "review_$side should start fresh."
                            }
                            $fixtureSessions[$side] = $sessionId
                            $finding = $outputs.review_a.findings[0].Clone()
                            $finding.id = 'F1'
                            if ($side -eq 'c') { $finding.priority = 'P1' }
                            @{ findings = @($finding); assessments = @() }
                        }
                        'cross_check' {
                            Assert-True ($spec.SessionId -eq $fixtureSessions[$side]) "$($spec.Id) resumed another reviewer's session."
                            $others = @($fixtureLetters -cne $side)
                            $peerFindings = ($spec.Prompt -split 'Peer findings \(JSON\):\s*', 2)[1] | ConvertFrom-Json
                            $expectedIds = @($others | ForEach-Object { "$_/F1" })
                            Assert-True (($peerFindings.id -join ',') -ceq ($expectedIds -join ',')) "$($spec.Id) received incorrect peer IDs."
                            if ($fixtureScenario -eq 'missing' -and $side -eq 'c') { continue }
                            @{
                                findings = @()
                                assessments = @(foreach ($peer in $others) {
                                    if ($peer -eq 'c' -and $side -eq 'b') {
                                        $check = $needsEvidence.Clone()
                                        $check.peer_id = 'c/F1'
                                        $check.priority = 'P2'
                                        $check
                                    } else {
                                        @{ peer_id = "$peer/F1"; verdict = 'confirmed'; priority = 'P3' }
                                    }
                                    if ($fixtureScenario -eq 'invalid' -and $side -eq 'a' -and $peer -eq 'c') {
                                        @{ peer_id = 'c/F1'; verdict = 'confirmed'; priority = 'P1' }
                                        @{ peer_id = 'c/F2'; verdict = 'confirmed'; priority = 'P1' }
                                    }
                                })
                            }
                        }
                        'triage' {
                            $roundJson = ($spec.Prompt -split 'Round input \(JSON\):\s*', 2)[1]
                            $round = $roundJson | ConvertFrom-Json
                            $required = @($fixtureLetters | ForEach-Object { "$_/F1" }) + @($PreviousOpen | ForEach-Object SourceIds)
                            Assert-True (($round.RequiredSourceIds -join ',') -ceq ($required -join ',')) 'Triage received incorrect required source IDs.'
                            foreach ($letter in $fixtureLetters) {
                                Assert-True ($round."review_$letter".findings.id -ceq 'F1' -and
                                    ($round.PSObject.Properties.Name -ccontains "cross_check_$letter")) "Triage did not receive both steps for $letter."
                            }
                            if ($fixtureScenario -in 'missing', 'invalid', 'fallback') { continue }
                            @{
                                issues = @(foreach ($letter in $fixtureLetters) {
                                    $issue = $merged.Clone()
                                    $issue.Key = $letter
                                    $issue.SourceIds = @("$letter/F1")
                                    if ($Mode -eq 'continue') {
                                        $issue.Status = 'still_open'
                                        $issue.SourceIds += "$($originalRun.RunId)/$letter/F1"
                                    }
                                    $issue
                                })
                            }
                        }
                    }
                    if ($null -eq $result) { continue }
                    $record = @{
                        step = $spec.Id; output = $result; session_id = $sessionId.ToString('D')
                        execution = @{ binding = @{ provider = $spec.Provider; model = @{ requested = $spec.Model }; effort = $spec.Effort } }
                    }
                    if ($phase -eq 'triage') { $record.previous_open_source_ids = $spec.PreviousOpenSourceIds }
                    Write-ReviewRunRecord $Run 'node_complete' $record
                    $results[$spec.Id] = @{ Result = $result; SessionId = $sessionId }
                }
                $results
            }
        }
        $definitions = $ast.FindAll({
            $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $args[0].Name -cin 'Resolve-ReviewExecutable', 'Invoke-ReviewSteps'
        }, $false)
        $pipeline = $ast.Extent.Text
        foreach ($definition in $definitions | Sort-Object { $_.Extent.StartOffset } -Descending) {
            $pipeline = $pipeline.Remove($definition.Extent.StartOffset, $definition.Extent.Text.Length)
            if ($definition.Name -ceq 'Resolve-ReviewExecutable') {
                $pipeline = $pipeline.Insert($definition.Extent.StartOffset, $mockProviderCalls.ToString())
            }
        }
        $fixturePipeline = Join-Path $fixtureScripts 'Invoke-ReviewPipeline.ps1'
        Set-Content -LiteralPath $fixturePipeline -Value $pipeline
        $modelPath = Join-Path $fixtureRoot 'models.yaml'
        $models = @{ aliases = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal) }
        $models.aliases['@implementer'] = @{ provider = 'codex'; model = 'fixture-implementer'; effort = 'medium' }
        $models.aliases['@reviewer-c'] = @{ provider = 'agy'; model = 'fixture-c'; effort = 'low' }
        $models.aliases['@reviewer-b'] = @{ provider = 'claude'; model = 'fixture-b'; effort = 'high' }
        $models.aliases['@reviewer-a'] = @{ provider = 'codex'; model = 'fixture-a'; effort = 'medium' }
        $models.aliases['@triage'] = @{ provider = 'codex'; model = 'fixture-triage'; effort = 'medium' }
        $fixtureLetters = @('a', 'b', 'c')
        $fixtureSessions = @{}
        foreach ($fixtureScenario in 'plain', 'fallback', 'missing', 'invalid', 'continue', 'two', 'gap', 'one', 'uppercase', 'suffix') {
            $mode = if ($fixtureScenario -eq 'plain') { 'implement' }
                elseif ($fixtureScenario -eq 'continue') { 'continue' }
                else { 'review' }
            $options = @{}
            switch ($fixtureScenario) {
                'continue' {
                    $models.aliases.Remove('@reviewer-c')
                    $models.aliases['@reviewer-a'].model = 'changed-after-source-run'
                    $options = Get-ReviewContinuation $originalRun.Transcript $workspace
                    $options.ContinueFrom = $originalRun.Transcript
                    $options.Corrections = 'Fixture corrections'
                    Assert-True ($options.PreviousOpen[2].EvidenceChecks[0].SourceId -ceq "$($originalRun.RunId)/c/F1") 'Continuation lost the earlier evidence-check source ID.'
                }
                'two' { $fixtureLetters = @('a', 'b') }
                'gap' {
                    $models.aliases.Remove('@reviewer-b')
                    $models.aliases['@reviewer-c'] = @{ provider = 'agy'; model = 'fixture-c'; effort = 'low' }
                    $fixtureLetters = @('a', 'c')
                }
                'one' { $models.aliases.Remove('@reviewer-c') }
                'uppercase' { $models.aliases['@reviewer-A'] = $models.aliases['@reviewer-a'] }
                'suffix' {
                    $models.aliases.Remove('@reviewer-A')
                    $models.aliases['@reviewer-x1'] = $models.aliases['@reviewer-a']
                }
            }
            Set-Content -LiteralPath $modelPath -Value (ConvertTo-Json $models -Depth 6)
            $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
            $fixtureLaunch = @{ Workspace = $workspace; Feature = 'Fixture'; Mode = $mode; ContinueFrom = $options.ContinueFrom }
            $lease = Start-ReviewRun $run $fixtureLaunch
            try {
                $failure = $null
                try {
                    & $fixturePipeline @options -Workspace $workspace -Mode $mode -Feature 'Fixture' -VcsGuide 'Fixture guide' -EvidenceRoot $evidence -Run $run
                } catch {
                    $failure = $_
                }
                $expectedError = switch ($fixtureScenario) {
                    'one' { 'Configure at least two reviewer aliases' }
                    'uppercase' { "Invalid reviewer alias '@reviewer-A'" }
                    'suffix' { "Invalid reviewer alias '@reviewer-x1'" }
                }
                if ($expectedError) {
                    Assert-True ($failure.Exception.Message -clike "$expectedError*") "Incorrect discovery failure for $fixtureScenario."
                    continue
                }
                if ($failure) { throw $failure }
            } finally {
                $lease.Dispose()
            }
            $report = & $getReport -Transcript $run.Transcript -Workspace $workspace -IncludeContinuation | ConvertFrom-Json
            Assert-True (($report.ReviewerLetters -join ',') -ceq ($fixtureLetters -join ',') -and
                $report.Findings.Count -eq $fixtureLetters.Count) "Incorrect report reviewer set for $fixtureScenario."
            switch ($fixtureScenario) {
                'plain' {
                    $originalRun = $run
                    $originalSessions = $report.ReviewerSessions
                    Assert-True ($report.TriageAvailable -and !$report.MissingReviewOutputs.Count -and $report.ReviewerSessions.c.Provider -ceq 'agy' -and
                        $report.Findings[2].Outcome -ceq 'fix_if_evidence_found' -and $report.Findings[2].Priority -ceq 'P2' -and
                        !@($report.Findings | Where-Object { $_.Votes.Count -ne 3 }).Count) 'The three-reviewer report lost votes, priorities, or sessions.'
                    $status = & $getStatus -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                    Assert-True (($status.Steps.Step -join ',') -ceq 'implement,review_a,review_b,review_c,cross_check_a,cross_check_b,cross_check_c,triage') 'Status omitted reviewer steps.'
                }
                'fallback' {
                    Assert-True (!$report.TriageAvailable -and ($report.Findings.Priority -join ',') -ceq 'P3,P3,P2' -and
                        ($report.Findings.SourceIds -join ',') -ceq 'a/F1,b/F1,c/F1') 'Fallback lost findings or their medians.'
                }
                'missing' {
                    Assert-True (($report.MissingReviewOutputs -join ',') -ceq 'cross_check_c' -and
                        'c' -cin $report.ReviewerSessions.PSObject.Properties.Name -and $null -eq $report.ReviewerSessions.c -and
                        $null -eq $report.Findings[0].Priority -and $report.Findings[0].Votes.Count -eq 2 -and
                        $report.Findings[0].Assessments[1].Verdict -ceq 'cross_check_unavailable' -and
                        $report.Findings[2].Priority -ceq 'P2') 'Missing cross-check affected the wrong priorities.'
                }
                'invalid' {
                    Assert-True ($report.Problems -clike '*cross_check_a*review_c*c/F2*' -and
                        $report.Problems -clike '*cross_check_a*more than once*c/F1*' -and
                        $report.Findings[2].Assessments[0].Verdict -ceq 'not_assessed' -and
                        $null -eq $report.Findings[2].Priority) 'Invalid peer IDs were not reported for the right checker and finder.'
                }
                'continue' {
                    Assert-True ($report.TriageAvailable -and $report.Findings[2].Votes.Count -eq 6 -and
                        $report.Findings[2].SourceIds[1] -ceq "$($originalRun.RunId)/c/F1") (
                        "The continued report lost earlier reviewer c votes. $($report.Problems -join ' ')")
                }
                { $_ -in 'two', 'gap' } {
                    Assert-True ($report.TriageAvailable -and !$report.MissingReviewOutputs.Count -and
                        !@($report.Findings | Where-Object { $_.Votes.Count -ne 2 }).Count) "The two-reviewer flow failed for $fixtureScenario."
                }
            }
        }
    } finally {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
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
    implement = @{ status = 'implemented'; summary = 'Fixture implemented'; assumptions = @(); questions = @(); evidence_results = @() }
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

    # Test the median and evidence checks for different vote pools.
    $reportAst = [System.Management.Automation.Language.Parser]::ParseFile($getReport, [ref]$null, [ref]$null)
    foreach ($definition in $reportAst.FindAll({
        $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $args[0].Name -in @('Get-MedianPriority', 'Get-FindingDecision', 'Get-ConditionalEvidenceChecks', 'ConvertTo-ReportFinding')
    }, $false)) {
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $voteCases = @(
        @{ Votes = 'P1', 'P2'; Outcome = 'fix'; Priority = 'P2' }
        @{ Votes = 'P1', 'needs_evidence:P1'; Outcome = 'fix_if_evidence_found'; Priority = 'P1' }
        @{ Votes = 'P1', 'needs_evidence:P3'; Outcome = 'not_fixed'; Priority = 'needs_evidence' }
        @{ Votes = 'needs_evidence:P1', 'needs_evidence:P2'; Outcome = 'fix_if_evidence_found'; Priority = 'P2' }
        @{ Votes = 'needs_evidence:P1', 'needs_evidence:P3'; Outcome = 'not_fixed'; Priority = 'needs_evidence' }
        @{ Votes = 'P1', 'P2', 'needs_evidence:P1'; Outcome = 'fix'; Priority = 'P2' }
        @{ Votes = 'P1', 'needs_evidence:P2', 'P3'; Outcome = 'fix_if_evidence_found'; Priority = 'P2' }
        @{ Votes = 'P1', 'P1', 'P3'; Outcome = 'fix'; Priority = 'P1' }
        @{ Votes = 'needs_evidence:P2', 'needs_evidence:P2', 'P3'; Outcome = 'fix_if_evidence_found'; Priority = 'P2' }
    )
    foreach ($case in $voteCases) {
        $decision = Get-FindingDecision $case.Votes
        Assert-True ($decision.Outcome -ceq $case.Outcome -and $decision.Priority -ceq $case.Priority) (
            "Vote pool $($case.Votes -join ', ') returned $($decision.Outcome) at $($decision.Priority)."
        )
    }

    $sources = @(
        [pscustomobject]@{
            Id = 'a/A1'
            ExpectedVotes = 2
            Votes = @('P1', 'needs_evidence:P2')
            Assessments = @([pscustomobject]@{ Reviewer = 'cross_check_b'; Verdict = 'needs_evidence'; Priority = 'P2' })
        }
        [pscustomobject]@{
            Id = 'b/B1'
            ExpectedVotes = 2
            Votes = @('P2', 'needs_evidence:P3')
            Assessments = @([pscustomobject]@{ Reviewer = 'cross_check_a'; Verdict = 'needs_evidence'; Priority = 'P3' })
        }
    )
    $threeVotes = 'P1', 'needs_evidence:P2', 'needs_evidence:P3'
    $decision = Get-FindingDecision $threeVotes
    $checks = @(Get-ConditionalEvidenceChecks $sources)
    Assert-True ($decision.Outcome -ceq 'fix_if_evidence_found' -and $decision.Priority -ceq 'P2' -and
        $checks.Count -eq 1 -and $checks[0].Priority -ceq 'P2' -and
        $checks[0].Reviewer -ceq 'cross_check_b') 'Only the P2 evidence check should be needed.'
    $fixtureIssue = @{ Key = 'needed_only'; SourceIds = @('a/A1', 'b/B1'); Status = 'new' }
    $finding = ConvertTo-ReportFinding $fixtureIssue $sources
    Assert-True ($finding.Outcome -ceq 'fix_if_evidence_found' -and $finding.Priority -ceq 'P2' -and
        $finding.EvidenceChecks.Count -eq 1 -and $finding.EvidenceChecks[0].Priority -ceq 'P2' -and
        ($finding.Votes -join ',') -ceq 'P1,needs_evidence:P2,P2,needs_evidence:P3') 'The report lost a vote or included an unneeded check.'
    $sources[0].Votes[0] = 'P2'
    $sources[1].Votes = @('P1', 'needs_evidence:P1')
    $sources[1].Assessments[0].Priority = 'P1'
    $finding = ConvertTo-ReportFinding $fixtureIssue $sources
    Assert-True ($finding.Outcome -ceq 'fix_if_evidence_found' -and $finding.Priority -ceq 'P2' -and
        ($finding.Votes -join ',') -ceq 'P2,needs_evidence:P2,P1,needs_evidence:P1' -and
        $finding.EvidenceChecks.Count -eq 2 -and
        ($finding.EvidenceChecks.Priority -join ',') -ceq 'P2,P1') 'Both checks should be kept when either can make the issue fixable.'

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
    $needsEvidence = @{
        peer_id = 'A1'; verdict = 'needs_evidence'; priority = 'unassigned'; rationale = 'Check all callers.'
        evidence_to_check = 'A caller passes an empty string.'
        if_found = 'Handle empty strings before parsing.'
        if_not_found = 'Keep the parser unchanged.'
    }
    $conditionalCheck = @{ findings = @(); assessments = @($needsEvidence) }
    Assert-True (Test-Json -Json (ConvertTo-Json $conditionalCheck -Depth 10) -Schema $prompts.ReviewSchema) 'The conditional assessment fails the review schema.'
    Test-ReviewerPipeline
    $notFound = @{ key = 'old'; result = 'not_found'; evidence = 'Every caller rejects empty strings before parsing.' }
    $sourceTranscript = $null
    foreach ($stage in 'first', 'blocked', 'resumed', 'missing', 'dispute_tie') {
        $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $mode = if ($stage -eq 'first') { 'implement' } else { 'continue' }
        $fixtureLaunch = @{ Workspace = $workspace; Feature = 'Fixture'; Mode = $mode; ContinueFrom = $sourceTranscript }
        $lease = Start-ReviewRun $run $fixtureLaunch
        try {
            Write-ReviewRunStart $run $fixtureLaunch
            $status = if ($stage -eq 'blocked') { 'blocked' } else { 'implemented' }
            $implementOutput = $outputs.implement.Clone()
            $implementOutput.status = $status
            if ($stage -eq 'resumed') { $implementOutput.evidence_results = @($notFound) }
            Assert-True (Test-Json -Json (ConvertTo-Json $implementOutput -Depth 10) -Schema $prompts.ImplementSchema) 'The implementer answer fails the schema.'
            Write-ReviewRunRecord $run 'node_complete' @{
                step = $mode; output = $implementOutput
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
                $checkBOutput = if ($stage -eq 'first') { $conditionalCheck } elseif ($stage -eq 'resumed') {
                    @{ assessments = @(@{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'unassigned'; rationale = 'Agrees' }) }
                } else { $outputs.cross_check_b }
                if ($stage -in 'missing', 'dispute_tie') {
                    $reviewBOutput = $claudeTurn.Result
                    $checkAOutput = @{ assessments = @(@{ peer_id = 'B1'; verdict = 'needs_evidence'; priority = 'unassigned'; rationale = 'Reproduce it' }) }
                }
                if ($stage -eq 'dispute_tie') {
                    $checkAOutput.assessments[0].priority = 'P3'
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
                        $oldIssue.TriageNote = "The requested evidence was not found. $($notFound.evidence)"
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
        if ($stage -eq 'first') {
            $report = & $getReport -Transcript $run.Transcript -Workspace $workspace | ConvertFrom-Json
            $finding = $report.Findings[0]
            $check = $finding.EvidenceChecks[0]
            Assert-True ($finding.Outcome -ceq 'fix_if_evidence_found' -and $finding.Priority -ceq 'P2' -and
                ($finding.Votes -join ',') -ceq 'P2,needs_evidence:P2' -and $finding.EvidenceChecks.Count -eq 1 -and
                $check.SourceId -ceq 'a/A1' -and $check.Reviewer -ceq 'cross_check_b' -and $check.Priority -ceq 'P2' -and
                $check.EvidenceToCheck -ceq $needsEvidence.evidence_to_check -and
                $check.IfFound -ceq $needsEvidence.if_found -and $check.IfNotFound -ceq $needsEvidence.if_not_found -and
                $finding.Assessments[0].Priority -ceq 'unassigned' -and
                $finding.Assessments[0].EvidenceToCheck -ceq $needsEvidence.evidence_to_check -and
                $finding.Assessments[0].IfFound -ceq $needsEvidence.if_found -and
                $finding.Assessments[0].IfNotFound -ceq $needsEvidence.if_not_found) 'The conditional issue lost its evidence checks or its source priority.'
        } elseif ($stage -eq 'blocked') {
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
                $continuation.PreviousOpen[0].EvidenceChecks[0].SourceId -ceq "$firstRunId/a/A1" -and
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
                $report.Resolved[0].Priority -ceq 'needs_evidence' -and
                !$report.Resolved[0].PSObject.Properties['Outcome'] -and
                !$report.Resolved[0].PSObject.Properties['EvidenceChecks'] -and
                ($report.Resolved[0].Votes -join ',') -ceq 'P2,needs_evidence:P2' -and
                $report.Resolved[0].SourceIds[0] -ceq "$firstRunId/a/A1") 'The correct source votes or resolved list were lost across rounds.'
            $result = $report.Implementer.EvidenceResults[0]
            Assert-True ($report.Implementer.EvidenceResults.Count -eq 1 -and $result.Key -ceq $notFound.key -and
                $result.Result -ceq 'not_found' -and $result.Evidence -ceq $notFound.evidence -and
                $report.Resolved[0].Key -ceq $result.Key -and
                $report.Resolved[0].TriageNote -clike 'The requested evidence was not found.*') 'The report lost the evidence result or the matching resolution.'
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
                $report.Findings[1].Priority -ceq 'P2' -and
                $report.Findings[1].Outcome -ceq 'fix_if_evidence_found') 'A triage failure lost the unmerged result or blocked delivery.'
            $continuation = Get-ReviewContinuation $run.Transcript $workspace
            Assert-True (!$continuation.SourceTriage -and $continuation.PreviousOpen.Count -eq 3 -and
                $continuation.PreviousOpen[0].SourceIds[0] -ceq "$($run.RunId)/a/A1" -and
                $continuation.PreviousResolved[0].Key -ceq 'old') 'Fresh triage lost fallback findings or earlier issues.'
        } elseif ($stage -eq 'dispute_tie') {
            $report = & $getReport -Transcript $run.Transcript -Workspace $workspace | ConvertFrom-Json
            Assert-True ($report.Findings.Count -eq 1 -and $report.Findings[0].Priority -ceq 'dispute' -and
                $report.Findings[0].Outcome -ceq 'not_fixed' -and
                ($report.Findings[0].Votes -join ',') -ceq 'P2,dispute,P2,needs_evidence:P3') 'The lowest-rank tie did not resolve to dispute.'
        }
        $sourceTranscript = $run.Transcript
    }

    foreach ($scenario in 'current_resolved', 'omitted_current', 'omitted_earlier', 'recurrence_resolved', 'regressed', 'rereported_fix', 'carried_conditional', 'partial_evidence') {
        $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $fixtureLaunch = $launch.Clone()
        $issue = $merged.Clone()
        $issue.SourceIds = @('a/A1')
        $issues = @($issue)
        $tokens = $triageTokens
        $priorTriage = $null
        $previousIds = @()
        $reviewAOutput = $outputs.review_a
        $checkBOutput = $outputs.cross_check_b
        $implementOutput = $outputs.implement
        if ($scenario -in 'omitted_earlier', 'rereported_fix', 'carried_conditional', 'partial_evidence') {
            $fixtureLaunch.Mode = 'continue'
            $fixtureLaunch.ContinueFrom = if ($scenario -eq 'partial_evidence') { $carriedTranscript } else { $firstTranscript }
            $prior = Get-ReviewContinuation $fixtureLaunch.ContinueFrom $workspace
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
            'carried_conditional' {
                $issue.Key = 'old'
                $issue.SourceIds = $previousIds + 'a/A1'
                $issue.Status = 'still_open'
                $currentFinding = $outputs.review_a.findings[0].Clone()
                $currentFinding.priority = 'P3'
                $reviewAOutput = @{ findings = @($currentFinding) }
                $currentCheck = $needsEvidence.Clone()
                $currentCheck.priority = 'P1'
                $currentCheck.evidence_to_check = 'A caller reads the return value.'
                $checkBOutput = @{ assessments = @($currentCheck) }
            }
            'partial_evidence' {
                $issue.Key = 'old'
                $issue.SourceIds = $previousIds
                $issue.Status = 'resolved'
                $issue.TriageNote = 'The return value is read. An empty-string caller was not found.'
                $reviewAOutput = @{ findings = @() }
                $checkBOutput = @{ assessments = @() }
                $implementOutput = $outputs.implement.Clone()
                $implementOutput.evidence_results = @(@{
                    key = 'old'; result = 'not_found'
                    evidence = 'At fixture.ps1:4 the caller reads the return value. At fixture.ps1:3 it rejects empty strings.'
                })
            }
        }
        $triageOutput = @{ issues = $issues }
        Assert-True (Test-Json -Json (ConvertTo-Json $triageOutput -Depth 10) -Schema $prompts.TriageSchema) 'The triage fixture must pass schema validation.'
        $lease = Start-ReviewRun $run $fixtureLaunch
        try {
            Write-ReviewRunStart $run $fixtureLaunch
            Write-ReviewRunRecord $run 'node_complete' @{
                step = $fixtureLaunch.Mode; output = $implementOutput
                execution = $bindings.a; session_id = $sessions.a
            }
            Write-ReviewRunRecord $run 'node_complete' @{ step = 'review_a'; output = $reviewAOutput }
            Write-ReviewRunRecord $run 'node_complete' @{ step = 'review_b'; output = @{ findings = @() } }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = 'cross_check_a'; output = @{ assessments = @() }; execution = $bindings.a; session_id = $sessions.a
            }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = 'cross_check_b'; output = $checkBOutput; execution = $bindings.b; session_id = $sessions.b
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
        if ($scenario -eq 'carried_conditional') {
            $carriedTranscript = $run.Transcript
            $finding = $report.Findings[0]
            Assert-True (!$report.Problems.Count -and $finding.Outcome -ceq 'fix_if_evidence_found' -and
                $finding.EvidenceChecks.Count -eq 2 -and
                ($finding.EvidenceChecks.SourceId -join ',') -ceq "$firstRunId/a/A1,a/A1") 'The carried evidence check lost its original source ID.'
            continue
        }
        if ($scenario -eq 'partial_evidence') {
            Assert-True (!$report.Problems.Count -and !$report.Findings.Count -and $report.Resolved.Count -eq 1 -and
                ($prior.PreviousOpen[0].EvidenceChecks.SourceId -join ',') -ceq "$firstRunId/a/A1,$($previousIds[1])" -and
                ($report.Resolved[0].SourceIds -join ',') -ceq ($previousIds -join ',') -and
                $report.Resolved[0].TriageNote -ceq $issue.TriageNote -and
                $report.Implementer.EvidenceResults[0].Result -ceq 'not_found' -and
                $report.Implementer.EvidenceResults[0].Evidence -ceq $implementOutput.evidence_results[0].evidence) 'Partial evidence lost the original sources, the result, or the triage note.'
            continue
        }
        if ($scenario -eq 'rereported_fix') {
            $finding = $report.Findings[0]
            Assert-True (!$report.Problems.Count -and !$report.Resolved.Count -and $report.Findings.Count -eq 1 -and
                $finding.Key -ceq 'old' -and $finding.Status -ceq 'still_open' -and
                ($finding.SourceIds -join ',') -ceq "$firstRunId/a/A1,a/A1" -and
                ($finding.Votes -join ',') -ceq 'P2,needs_evidence:P2,P2,P1' -and $finding.Priority -ceq 'P2' -and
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
