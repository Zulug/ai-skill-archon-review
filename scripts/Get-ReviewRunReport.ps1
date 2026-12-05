#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Transcript,
    # Use the workspace the run started in.
    [string]$Workspace = (Get-Location).Path,
    [switch]$IncludeContinuation,
    # Rates for steps whose provider records no cost. USD per million tokens, keyed by model.
    [string]$PriceFile = (Join-Path $PSScriptRoot '../prices.json')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewSession.ps1')
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')

$current = Read-ReviewRoundTranscript $Transcript $Workspace
$start = $current.Start
$events = $current.RoundEvents
$last = $current.Events | Select-Object -Last 1
$done = if ($last.type -eq 'workflow_complete') { $last }
$paused = $last.type -eq 'workflow_paused'
$stepOrder = @{}
foreach ($event in $events) {
    if ($event.type -in 'node_start', 'node_complete' -and !$stepOrder.ContainsKey($event.step)) {
        $stepOrder[$event.step] = $stepOrder.Count
    }
}
$completedNodes = @($events | Where-Object type -eq 'node_complete' | Sort-Object { $stepOrder[$_.step] })
$completedSteps = @($completedNodes | ForEach-Object step)
$failures = @($events | Where-Object {
    $_.type -eq 'node_failed' -and ($_.workflow_id -eq $current.RunId -or $_.step -notin $completedSteps)
})

# Providers bill each kind of token at its own rate, so the report keeps them apart and gives no
# combined input figure. The raw input count includes cache reads and cache writes; uncached
# input is what remains. Codex has no cache writes, so a missing count subtracts nothing.
$script:TokenFields = @('UncachedInput', 'CachedInput', 'InputCacheWrites', 'Output')
function Read-TokenUsage($Tokens) {
    if ($null -eq $Tokens) { return $null }
    $writes = if ($null -ne $Tokens.cacheWrite) { $Tokens.cacheWrite } else { 0 }
    [pscustomobject]@{
        UncachedInput = $(if ($null -ne $Tokens.input -and $null -ne $Tokens.cacheRead) { $Tokens.input - $Tokens.cacheRead - $writes })
        CachedInput = $Tokens.cacheRead
        InputCacheWrites = $Tokens.cacheWrite
        Output = $Tokens.output
    }
}

# Resumed sessions report usage to date, which includes the original review turn.
function Get-UsageDelta($Total, $Prior) {
    $delta = [ordered]@{}
    foreach ($field in $script:TokenFields) {
        if ($null -eq $Total.$field) { $delta[$field] = $null; continue }
        if ($null -eq $Prior.$field -or $Total.$field -lt $Prior.$field) { return $null }
        $delta[$field] = $Total.$field - $Prior.$field
    }
    [pscustomobject]$delta
}

$reviewerLetters = $current.ReviewerLetters
$absent = Get-ReviewAbsences $events
$reviewedLetters = @($reviewerLetters | Where-Object { $absent[$_].step -cnotlike 'review_*' })
$expected = @{}
foreach ($side in $reviewerLetters) {
    $expected["review_$side"] = 'findings'
    $expected["cross_check_$side"] = 'assessments'
}
$outputs = @{}
$nodesByStep = @{}
foreach ($node in $completedNodes) {
    $nodesByStep[$node.step] = $node
    if ($node.output) { $outputs[$node.step] = $node.output }
}

function Get-AssessmentGroups($Outputs, [string[]]$ReviewerLetters) {
    $groups = @{}
    foreach ($checker in $ReviewerLetters) {
        $check = $Outputs["cross_check_$checker"]
        if ($null -eq $check.assessments) { continue }
        $peers = @($ReviewerLetters -cne $checker)
        $groups[$checker] = $check.assessments | Group-Object -CaseSensitive -AsHashTable -Property {
            if ($peers.Count -eq 1 -and $_.peer_id -cnotmatch '^[a-z]/') {
                "$($peers[0])/$($_.peer_id)"
            } else {
                [string]$_.peer_id
            }
        }
        if (!$groups[$checker]) { $groups[$checker] = @{} }
    }
    $groups
}

function Get-SourceFindings($Outputs, [string[]]$ReviewerLetters, $AssessmentGroups, $Absent) {
    foreach ($origin in $ReviewerLetters) {
        foreach ($finding in $Outputs["review_$origin"].findings) {
            $id = "$origin/$($finding.id)"
            $assessments = @(foreach ($peer in $ReviewerLetters -cne $origin) {
                $group = $AssessmentGroups[$peer]
                $assessment = if ($group -and $group[$id].Count -eq 1) { $group[$id][0] }
                [pscustomobject]@{
                    Reviewer = "cross_check_$peer"
                    Verdict = if ($Absent.ContainsKey($peer)) { 'absent' }
                        elseif ($assessment) { $assessment.verdict }
                        elseif ($AssessmentGroups.ContainsKey($peer)) { 'not_assessed' }
                        else { 'cross_check_unavailable' }
                    Priority = $assessment.priority
                    Rationale = $assessment.rationale
                    EvidenceToCheck = $assessment.evidence_to_check
                    IfFound = $assessment.if_found
                    IfNotFound = $assessment.if_not_found
                }
            })
            [pscustomobject]@{
                Id = $id
                Location = $finding.location
                Evidence = $finding.evidence
                Impact = $finding.impact
                ProposedFix = $finding.proposed_fix
                Votes = @($finding.priority; foreach ($assessment in $assessments) {
                    # Older transcripts use unassigned for the finder's priority.
                    $priority = if ($assessment.Priority -ceq 'unassigned') { $finding.priority } else { $assessment.Priority }
                    switch -CaseSensitive ($assessment.Verdict) {
                        'confirmed' { if ($priority -ceq 'none') { 'dispute' } else { $priority } }
                        'disputed' { 'dispute' }
                        'needs_evidence' { if ($priority -ceq 'none') { 'dispute' } else { "needs_evidence:$priority" } }
                        'absent' { 'absent' }
                    }
                })
                ExpectedVotes = $ReviewerLetters.Count - $Absent.Count + [int]$Absent.ContainsKey($origin)
                Assessments = $assessments
            }
        }
    }
}

function Get-MedianPriority([string[]]$Votes, [switch]$Optimistic) {
    $Votes = @($Votes -cne 'absent')
    $rankedVotes = if ($Optimistic) {
        $Votes -creplace '^needs_evidence:', ''
    } else {
        $Votes -creplace '^needs_evidence:.*$', 'needs_evidence'
    }
    $rank = @{ needs_evidence = 0; dispute = 0; P3 = 1; P2 = 2; P1 = 3; P0 = 4 }
    $ordered = @($rankedVotes | Sort-Object { $rank[$_] })
    $median = $ordered[[int][math]::Floor(($ordered.Count - 1) / 2)]
    if ($median -eq 'needs_evidence' -and 'dispute' -in $rankedVotes) { return 'dispute' }
    $median
}

function Get-FindingDecision([string[]]$Votes) {
    $pessimistic = Get-MedianPriority $Votes
    $optimistic = Get-MedianPriority $Votes -Optimistic
    $fixPriorities = @('P0', 'P1', 'P2')
    if ($pessimistic -cin $fixPriorities) {
        return @{ Outcome = 'fix'; Priority = $pessimistic }
    }
    if ($optimistic -cin $fixPriorities) {
        return @{ Outcome = 'fix_if_evidence_found'; Priority = $optimistic }
    }
    @{ Outcome = 'not_fixed'; Priority = $pessimistic }
}

function Get-ConditionalEvidenceChecks($Sources) {
    # A conditional fix needs some of its P0-P2 evidence votes to reach the threshold.
    # Any one can be decisive when enough other checks are found to leave it one vote short.
    foreach ($source in $Sources) {
        foreach ($assessment in $source.Assessments | Where-Object Verdict -ceq 'needs_evidence') {
            $priority = if ($assessment.Priority -ceq 'unassigned') { $source.Votes[0] } else { $assessment.Priority }
            if ($priority -cnotin @('P0', 'P1', 'P2')) { continue }
            [pscustomobject]@{
                SourceId = $source.Id
                Reviewer = $assessment.Reviewer
                EvidenceToCheck = $assessment.EvidenceToCheck
                IfFound = $assessment.IfFound
                IfNotFound = $assessment.IfNotFound
                Priority = $priority
            }
        }
    }
}

function ConvertTo-ReportFinding($Issue, $Sources) {
    $votes = @($Sources | ForEach-Object Votes)
    $completeVotes = @($Sources | Where-Object { @($_.Votes -cne 'absent').Count -ne $_.ExpectedVotes }).Count -eq 0
    $isOpen = $Issue.Status -cne 'resolved'
    $decision = if (!$completeVotes) {
        @{ Outcome = 'not_fixed'; Priority = $null }
    } elseif ($isOpen) {
        Get-FindingDecision $votes
    } else {
        @{ Priority = Get-MedianPriority $votes }
    }
    $finding = [ordered]@{
        Key = $Issue.Key
        SourceIds = @($Issue.SourceIds)
        Location = $Issue.Location
        Evidence = $Issue.Evidence
        Impact = $Issue.Impact
        ProposedFix = $Issue.ProposedFix
        Priority = $decision.Priority
        Votes = $votes
        Assessments = @($Sources | ForEach-Object Assessments)
        Status = $Issue.Status
        TriageNote = $Issue.TriageNote
        SuspectedFalsePositive = $Issue.SuspectedFalsePositive
    }
    if ($isOpen) {
        $finding.Outcome = $decision.Outcome
        if ($decision.Outcome -ceq 'fix_if_evidence_found') {
            $finding.EvidenceChecks = @(Get-ConditionalEvidenceChecks $Sources)
        }
    }
    [pscustomobject]$finding
}

function Get-TriagedFindings($Issues, $CurrentSources, $PreviousOpenSourceIds) {
    $sources = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($source in $CurrentSources) { $sources.Add($source.Id, $source) }

    $sourceIds = @($Issues | ForEach-Object SourceIds)
    $neededRuns = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($id in $sourceIds) {
        if ($id -cmatch '^([0-9a-f-]{36})/[a-z]/') { [void]$neededRuns.Add($Matches[1]) }
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    [void]$seen.Add($current.RunId)
    $path = $start.continue_from
    while ($neededRuns.Count -and $path) {
        $earlier = Read-ReviewRoundTranscript $path $Workspace
        if (!$seen.Add($earlier.RunId)) { throw "The continuation history repeats a run. RunId=$($earlier.RunId)" }
        if ($neededRuns.Remove($earlier.RoundId)) {
            $earlierOutputs = @{}
            foreach ($node in $earlier.RoundEvents) {
                if ($node.type -ceq 'node_complete') { $earlierOutputs[$node.step] = $node.output }
            }
            $earlierAbsent = Get-ReviewAbsences $earlier.RoundEvents
            $earlierReviewed = @($earlier.ReviewerLetters | Where-Object { $earlierAbsent[$_].step -cnotlike 'review_*' })
            $earlierGroups = Get-AssessmentGroups $earlierOutputs $earlierReviewed
            foreach ($source in Get-SourceFindings $earlierOutputs $earlier.ReviewerLetters $earlierGroups $earlierAbsent) {
                $source.Id = "$($earlier.RoundId)/$($source.Id)"
                $sources.Add($source.Id, $source)
            }
        }
        $path = $earlier.Start.continue_from
    }

    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($issue in $Issues) {
        if ([string]::IsNullOrWhiteSpace($issue.Key) -or !$keys.Add($issue.Key) -or !$issue.SourceIds.Count) {
            throw 'Each triage issue needs a unique Key and at least one source ID.'
        }
        $issueSources = @(foreach ($id in $issue.SourceIds) {
            if (!$id -or !$sources.ContainsKey($id)) { throw "Triage referenced unknown source ID '$id'." }
            if (!$seenIds.Add($id)) { throw "Triage repeated source ID '$id'." }
            $sources[$id]
        })
        $earlierIds = @($issue.SourceIds -cnotmatch '^[a-z]/')
        $openIds = @($earlierIds | Where-Object { $_ -cin $PreviousOpenSourceIds })
        $statusProblem = switch -CaseSensitive ($issue.Status) {
            'new' { if ($earlierIds.Count) { 'requires only current-round source IDs' } }
            'still_open' { if (!$openIds.Count) { 'requires a previous open source ID' } }
            'resolved' {
                if ($earlierIds.Count -ne $issue.SourceIds.Count -or !$openIds.Count) {
                    'requires a previous open source ID and no current-round source IDs'
                }
            }
            'regressed' {
                if ($earlierIds.Count -eq $openIds.Count) { 'requires an earlier source ID outside the previous open issues' }
            }
        }
        if ($statusProblem) {
            throw "Triage issue '$($issue.Key)' has status '$($issue.Status)', which $statusProblem."
        }
        ConvertTo-ReportFinding $issue $issueSources
    }
    $requiredIds = @($CurrentSources | ForEach-Object Id) + $PreviousOpenSourceIds
    foreach ($id in $requiredIds) {
        if ($id -and !$seenIds.Contains($id)) { throw "Triage omitted source ID '$id'." }
    }
}

$steps = @(foreach ($node in $completedNodes) {
    $binding = $node.execution.binding
    if (!$binding.provider -and $done) { continue }
    [pscustomobject]@{
        Step = $node.step
        Provider = $binding.provider
        Model = $binding.model.requested
        DurationSeconds = $(if ($null -ne $node.duration_ms) { [math]::Round($node.duration_ms / 1000, 3) })
        Tokens = Read-TokenUsage $node.tokens
        RecordedUsd = $node.cost_usd
        EstimatedUsd = $null
        CostBasis = $null
        FindingsCount = $(if ($outputs[$node.step] -and $expected[$node.step] -eq 'findings') { @($outputs[$node.step].findings).Count }
            elseif ($node.step -eq 'triage' -and $null -ne $node.output.issues) { @($node.output.issues).Count })
        AssessmentsCount = $(if ($outputs[$node.step] -and $expected[$node.step] -eq 'assessments') { @($outputs[$node.step].assessments).Count })
        UsageNote = $null
    }
})

# Codex and agy report session-to-date tokens on resume, and Claude reports session-to-date cost.
# Subtract the session's earlier turns so each resumed step shows its own usage.
$problems = [Collections.Generic.List[string]]::new()
if ($current.Truncated) { $problems.Add('The final transcript record is incomplete. The report uses the complete records.') }
foreach ($problem in $events | Where-Object type -eq 'workspace_changed') { $problems.Add($problem.message) }
$reviewers = @(Get-ReviewReviewerStates $reviewerLetters $start.reviewer_models $absent $nodesByStep)
$absentSteps = @(foreach ($reviewer in $reviewers | Where-Object Status -eq 'absent') {
    $reset = if ($reviewer.Reason.ResetsAt -is [datetime]) { $reviewer.Reason.ResetsAt.ToUniversalTime().ToString('o') }
        elseif ($reviewer.Reason.ResetsAt) { $reviewer.Reason.ResetsAt } else { 'unknown' }
    $problem = "Reviewer $($reviewer.Letter) absent at $($reviewer.Step) ($($reviewer.Reason.Class)). Reset time $reset."
    if ($reviewer.Reason.Message) { $problem += " $($reviewer.Reason.Message)" }
    $problems.Add($problem)
    $reviewer.Step
})
$currentFailureProblems = @(foreach ($failure in $failures) {
    if ($failure.reason -eq 'usage_limit' -and $failure.step -cin $absentSteps) { continue }
    $class = if ($failure.reason) { $failure.reason } else { 'interrupted' }
    $problem = "$($failure.step): ${class}: $($failure.message)"
    $problems.Add($problem)
    if ($failure.workflow_id -eq $current.RunId) { $problem }
})
if ($last.type -eq 'workflow_failed') {
    $problem = if ($last.Reason) {
        "$($last.Reason.Step): $($last.Reason.Class): $($last.Reason.Message)"
    } else { $last.message }
    if ($problem -and $problem -cnotin $currentFailureProblems) { $problems.Add($problem) }
} elseif (!$done -and !$paused -and !$currentFailureProblems.Count -and !$current.Truncated) {
    $problems.Add('The run has no completion event yet.')
}
$assessmentGroups = Get-AssessmentGroups $outputs $reviewedLetters
$currentSources = @(Get-SourceFindings $outputs $reviewerLetters $assessmentGroups $absent)
$triageAvailable = $false
$resolved = @()
if ($outputs.triage -and $null -ne $outputs.triage.issues) {
    try {
        $triaged = @(Get-TriagedFindings $outputs.triage.issues $currentSources $nodesByStep.triage.previous_open_source_ids)
        $findings = @($triaged | Where-Object Status -cne 'resolved')
        $resolved = @($triaged | Where-Object Status -ceq 'resolved')
        $triageAvailable = $true
    } catch {
        $problems.Add("Could not use triage output. $($_.Exception.Message) Returning unmerged findings.")
    }
} elseif ($done.status -eq 'completed') {
    $problems.Add('Missing triage output. Returning unmerged findings.')
}
if (!$triageAvailable) {
    $findings = @(foreach ($source in $currentSources) {
        $issue = @{
            Key = "$($current.RoundId)/$($source.Id)"; SourceIds = @($source.Id); Status = 'new'
            Location = $source.Location; Evidence = $source.Evidence
            Impact = $source.Impact; ProposedFix = $source.ProposedFix
        }
        ConvertTo-ReportFinding $issue @($source)
    })
}
# A repeated ID leaves that finding not_assessed above.
foreach ($checker in $reviewedLetters) {
    $group = $assessmentGroups[$checker]
    if (!$group) { continue }
    $peers = @($reviewedLetters -cne $checker)
    foreach ($origin in $peers) {
        if (!$outputs.ContainsKey("review_$origin")) { continue }
        $ids = @($outputs["review_$origin"].findings | ForEach-Object { "$origin/$($_.id)" })
        $assessed = @($group.Keys -clike "$origin/*" | Sort-Object -CaseSensitive)
        $unknown = @($assessed | Where-Object { $_ -cnotin $ids })
        $repeated = @($assessed | Where-Object { $group[$_].Count -gt 1 })
        if ($unknown.Count) { $problems.Add("cross_check_$checker assessed finding IDs that review_$origin did not report: $($unknown -join ', ').") }
        if ($repeated.Count) { $problems.Add("cross_check_$checker assessed these findings more than once, so they are not_assessed: $($repeated -join ', ').") }
    }
    $invalid = @($group.Keys | Where-Object { $_ -cnotmatch '^[a-z]/' -or $_.Substring(0, 1) -cnotin $peers } | Sort-Object -CaseSensitive)
    if ($invalid.Count) { $problems.Add("cross_check_$checker assessed IDs without a valid peer prefix: $($invalid -join ', ').") }
}
foreach ($source in $currentSources) {
    foreach ($assessment in $source.Assessments) {
        if ($assessment.Verdict -cin @('confirmed', 'needs_evidence') -and $assessment.Priority -ceq 'none') {
            $problems.Add("$($assessment.Reviewer) gave priority none to $($source.Id) with verdict $($assessment.Verdict), so it counts as dispute.")
        }
    }
}
function Set-ResumedTurnUsage($Step, $PriorTokens, $PriorUsd, [string]$PriorLabel) {
    if ($Step.Provider -in @('codex', 'agy')) {
        $turn = if ($PriorTokens) { Get-UsageDelta $Step.Tokens $PriorTokens }
        $below = $PriorTokens -and $Step.Tokens -and @($script:TokenFields | Where-Object {
            $null -ne $Step.Tokens.$_ -and $null -ne $PriorTokens.$_ -and $Step.Tokens.$_ -lt $PriorTokens.$_
        }).Count
        if ($turn) {
            $Step.Tokens = $turn
            $Step.UsageNote = "Tokens derived: session total minus $PriorLabel."
        } elseif ($below) {
            $Step.UsageNote = "Tokens are this turn's own; some counts are below those of $PriorLabel."
        } elseif ($Step.Tokens) {
            $Step.UsageNote = "Tokens are the session total, including $PriorLabel."
            $problems.Add("$($Step.Step) tokens are the session total; token totals also count $PriorLabel.")
        }
    } elseif ($Step.Provider -eq 'claude' -and $null -ne $Step.RecordedUsd) {
        if ($null -ne $PriorUsd -and [decimal]$Step.RecordedUsd -ge [decimal]$PriorUsd) {
            $Step.RecordedUsd = [decimal]$Step.RecordedUsd - [decimal]$PriorUsd
            $Step.UsageNote = "Cost derived: session total minus $PriorLabel."
        } elseif ($null -ne $PriorUsd) {
            $Step.UsageNote = "Cost is this turn's own; it is below the cost of $PriorLabel."
        } else {
            $Step.UsageNote = "Cost is the session total, including $PriorLabel."
            $problems.Add("$($Step.Step) cost is the session total; the cost total also counts $PriorLabel.")
        }
    }
}
foreach ($step in $steps) {
    $node = $nodesByStep[$step.Step]
    if ($step.Step -like 'cross_check_*') {
        $reviewStep = $step.Step.Replace('cross_check_', 'review_')
        $review = $nodesByStep[$reviewStep]
        Set-ResumedTurnUsage $step (Read-TokenUsage $review.tokens) $review.cost_usd $reviewStep
    } elseif ($step.Step -eq 'continue') {
        Set-ResumedTurnUsage $step (Read-TokenUsage $node.prior_tokens) $node.prior_cost_usd 'the earlier implementer turns'
    } elseif ($step.Step -eq 'triage' -and !$node.retry_started_session -and ($node.resume_session_id -or $node.prior_tokens -or $null -ne $node.prior_cost_usd)) {
        Set-ResumedTurnUsage $step (Read-TokenUsage $node.prior_tokens) $node.prior_cost_usd 'the earlier triage turns'
    } elseif ($step.Step -like 'review_*' -and ($node.prior_tokens -or $null -ne $node.prior_cost_usd)) {
        Set-ResumedTurnUsage $step (Read-TokenUsage $node.prior_tokens) $node.prior_cost_usd 'the earlier reviewer turns'
    }
}

# Each step's cost is the provider's record when there is one, and an estimate from the price
# file otherwise. Cache writes without a lifetime use the short-lifetime rate. A step whose
# tokens still include earlier turns, or that lacks a counter, has no estimate.
$prices = if ($PriceFile -and (Test-Path -LiteralPath $PriceFile -PathType Leaf)) {
    Get-Content -LiteralPath $PriceFile -Raw -Encoding UTF8 | ConvertFrom-Json
}
foreach ($step in $steps) {
    if ($null -ne $step.RecordedUsd) {
        $step.EstimatedUsd = [decimal]$step.RecordedUsd
        $step.CostBasis = 'recorded'
        continue
    }
    $rate = if ($prices -and $step.Model) { $prices.Models.($step.Model) }
    $tokens = $step.Tokens
    $writes = if ($null -ne $tokens.InputCacheWrites) { $tokens.InputCacheWrites } elseif ($step.Provider -eq 'codex') { 0 }
    if (!$rate) {
        $step.CostBasis = 'unpriced'
    } elseif (!$tokens -or $null -eq $tokens.UncachedInput -or $null -eq $tokens.CachedInput -or
        $null -eq $tokens.Output -or $null -eq $writes -or $step.UsageNote -like 'Tokens are the session total*') {
        $step.CostBasis = 'incomplete'
    } else {
        $usd = ([decimal]$tokens.UncachedInput * [decimal]$rate.UncachedInput +
            [decimal]$tokens.CachedInput * [decimal]$rate.CachedInput +
            [decimal]$writes * [decimal]$rate.InputCacheWrites +
            [decimal]$tokens.Output * [decimal]$rate.Output) / 1000000
        $step.EstimatedUsd = [math]::Round($usd, 6)
        $step.CostBasis = 'estimated'
    }
}
$estimates = @($steps | ForEach-Object EstimatedUsd | Where-Object { $null -ne $_ })
$estimatedUsd = if ($estimates.Count) {
    $totalEstimate = [decimal]0
    foreach ($estimate in $estimates) { $totalEstimate += [decimal]$estimate }
    $totalEstimate
}

$tokenTotals = [ordered]@{}
$missingTokenSteps = [ordered]@{}
foreach ($field in $script:TokenFields) {
    $known = @($steps | ForEach-Object { $_.Tokens.$field } | Where-Object { $null -ne $_ })
    $tokenTotals[$field] = if ($known.Count) { [long](($known | Measure-Object -Sum).Sum) }
    $missingTokenSteps[$field] = @($steps | Where-Object { $null -eq $_.Tokens.$field } | ForEach-Object Step)
}
$costs = @($steps | ForEach-Object RecordedUsd | Where-Object { $null -ne $_ })
$recordedUsd = if ($costs.Count) {
    $totalCost = [decimal]0
    foreach ($cost in $costs) { $totalCost += [decimal]$cost }
    $totalCost
}

# The transcript records the full session ID for follow-up questions and corrections.
$implementer = $null
$implementNode = $completedNodes | Where-Object step -in @('implement', 'continue') | Select-Object -Last 1
if ($implementNode) {
    $implementOutput = $implementNode.output
    $binding = $implementNode.execution.binding
    # A blocked implementer skips the review; the user answers its questions by rerunning.
    $implementer = [pscustomobject]@{
        Step = $implementNode.step
        Status = $implementOutput.status
        Summary = $implementOutput.summary
        Assumptions = @($implementOutput.assumptions | Where-Object { $_ })
        Questions = @($implementOutput.questions | Where-Object { $_ })
        EvidenceResults = @(foreach ($result in $implementOutput.evidence_results) {
            [pscustomobject]@{ Key = $result.key; Result = $result.result; Evidence = $result.evidence }
        })
        Provider = $binding.provider
        Model = $binding.model.requested
        Effort = $binding.effort
        SessionId = $implementNode.session_id
        # Usage to date of the whole session, which a later continuation subtracts from its own.
        SessionUsage = [pscustomobject]@{
            Tokens = $implementNode.tokens
            CostUsd = $implementNode.cost_usd
        }
        ResumeCommand = $null
        # The shell ResumeCommand is written for: powershell on Windows, bash (or zsh) elsewhere.
        ResumeShell = $null
        Note = $null
    }
    if (!$implementOutput) { $problems.Add('The implementer''s answer is missing, so its status is unknown.') }
    if (!$implementer.SessionId) {
        $implementer.Note = "The $($implementNode.step) step did not record the implementer session."
    }
    if ($implementer.SessionId -and $implementer.Status -ne 'blocked') {
        # The user pastes the command into their own shell: PowerShell on Windows, a POSIX shell elsewhere.
        $shell = if ($IsWindows) { 'powershell' } else { 'bash' }
        $quotedRoot = Format-ReviewShellLiteral $start.workspace
        if ($implementer.Provider -eq 'codex') {
            $codexPath = Get-CodexExecutable
            if (!$codexPath) { $codexPath = 'codex' }
            $call = if ($IsWindows) { '& ' } else { '' }
            $command = "$call$(Format-ReviewShellLiteral $codexPath) resume $($implementer.SessionId) -C $quotedRoot -s read-only"
            if ($implementer.Model) { $command += " -m $($implementer.Model)" }
            if ($implementer.Effort) { $command += " -c model_reasoning_effort=$($implementer.Effort)" }
        } elseif ($implementer.Provider -eq 'claude') {
            # Claude finds a session from the directory it ran in. Plan mode keeps it read-only.
            $cd = if ($IsWindows) { "Set-Location -LiteralPath $quotedRoot;" } else { "cd $quotedRoot &&" }
            $claude = 'claude'
            $claudePath = Get-ClaudeExecutable
            if ($claudePath) {
                $call = if ($IsWindows) { '& ' } else { '' }
                $claude = "$call$(Format-ReviewShellLiteral $claudePath)"
            }
            $command = "$cd $claude --resume $($implementer.SessionId) --permission-mode plan"
            if ($implementer.Model) { $command += " --model $($implementer.Model)" }
            if ($implementer.Effort) { $command += " --effort $($implementer.Effort)" }
        } else {
            $command = $null
            $implementer.Note = "No resume command for provider $($implementer.Provider)."
        }
        $implementer.ResumeCommand = $command
        if ($command) { $implementer.ResumeShell = $shell }
    }
}

$missingOutputs = @(if ($implementer.Status -ne 'blocked') {
    $expected.Keys | Where-Object {
        $side = $_[-1].ToString()
        $null -eq $outputs[$_].($expected[$_]) -and $_ -cnotin $absentSteps -and
            !($_ -clike 'cross_check_*' -and $side -cnotin $reviewedLetters)
    } | Sort-Object
})
if ($done -and $missingOutputs.Count) {
    $problems.Insert(0, "The run completed, but these outputs are missing: $($missingOutputs -join ', '). Their verdicts are unknown.")
}
if (!$done -or $missingOutputs.Count) {
    foreach ($step in $steps) {
        $node = $nodesByStep[$step.Step]
        $step | Add-Member -NotePropertyMembers @{ SessionId = $node.session_id; Output = $node.output }
    }
}

$wallSeconds = if ($done) {
    $elapsed = 0.0
    foreach ($event in $events) {
        if ($event.type -eq 'workflow_start') { $segmentStart = [datetimeoffset]$event.ts }
        elseif ($event.type -in 'workflow_paused', 'workflow_complete') {
            $elapsed += (([datetimeoffset]$event.ts) - $segmentStart).TotalSeconds
        }
    }
    [math]::Round($elapsed, 3)
}

$report = [ordered]@{
    RunId = $start.workflow_id
    Completed = [bool]$done
    WallSeconds = $wallSeconds
    Tokens = $tokenTotals
    RecordedUsd = $recordedUsd
    MissingCostSteps = @($steps | Where-Object { $null -eq $_.RecordedUsd } | ForEach-Object Step)
    # Recorded costs plus estimates for the other steps. UnpricedSteps lists steps in neither.
    EstimatedUsd = $estimatedUsd
    UnpricedSteps = @($steps | Where-Object { $null -eq $_.EstimatedUsd } | ForEach-Object Step)
    PricesAsOf = $(if ($prices) { $prices.AsOf })
    MissingTokenSteps = $missingTokenSteps
    MissingReviewOutputs = $missingOutputs
    Reviewers = $reviewers
    Problems = @($problems)
    Steps = $steps
    Findings = $findings
    Resolved = $resolved
    Implementer = $implementer
    Transcript = $current.Path
}
if ($IncludeContinuation) {
    $report.ContinueFrom = $start.continue_from
    $report.RoundId = $current.RoundId
    $report.ReviewerLetters = $reviewerLetters
    $report.ReviewerModels = $start.reviewer_models
    $report.ReviewerSessions = [ordered]@{}
    $report.TriageAvailable = $triageAvailable
    $report.TriageSession = $null
    foreach ($side in $reviewerLetters + 'triage') {
        $node = if ($side -eq 'triage') { $nodesByStep.triage } else { $nodesByStep["cross_check_$side"] }
        if (!$node -and $absent.ContainsKey($side)) { $node = $nodesByStep["review_$side"] }
        $session = Get-ReviewRecordedSession $node
        if ($side -eq 'triage') { $report.TriageSession = $session }
        else { $report.ReviewerSessions[$side] = $session }
    }
}
$report | ConvertTo-Json -Depth 10
