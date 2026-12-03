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
$log = Get-Item -LiteralPath $Transcript
$lines = @(Get-Content -LiteralPath $log.FullName -Encoding UTF8)
$start = $null
$truncated = $false
$events = @(for ($i = 0; $i -lt $lines.Count; $i++) {
    if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
    try {
        $event = ConvertFrom-Json -InputObject $lines[$i]
    } catch {
        if ($start -and $i -eq $lines.Count - 1) {
            $truncated = $true
            break
        }
        throw
    }
    if (!$start -and $event.type -ceq 'workflow_start') {
        if ($event.workflow_name -cne 'feature-review' -or $event.runner -cne 'powershell') {
            throw 'Use the JSONL transcript of a PowerShell feature-review run.'
        }
        if ($event.version -ne 1) { throw "Unsupported PowerShell transcript version. Version=$($event.version)" }
        $start = $event
    }
    $event
})
if (!$start) { throw 'The PowerShell transcript has no run start record.' }
$runId = [guid]::Empty
if (-not [guid]::TryParse($start.workflow_id, [ref]$runId)) { throw 'The run ID is missing or invalid.' }
$done = $events | Where-Object type -eq 'workflow_complete' | Select-Object -Last 1
$root = (Get-Item -LiteralPath $Workspace).FullName
$comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
if (![string]::Equals($root, $start.workspace, $comparison)) {
    throw "The run belongs to a different workspace. Workspace=$($start.workspace)"
}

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

$expected = @{ review_a = 'findings'; review_b = 'findings'; cross_check_a = 'assessments'; cross_check_b = 'assessments' }
$outputs = @{}
$nodesByStep = @{}
$completedNodes = @($events | Where-Object type -eq 'node_complete')
foreach ($node in $completedNodes) {
    $nodesByStep[$node.step] = $node
    if ($node.output) { $outputs[$node.step] = $node.output }
}

# Every finding carries the peer's verdict, so disputed and unassessed findings stay visible.
# A lost cross-check output is not a peer decision, so it gets its own verdict.
$findings = @(foreach ($origin in @('a', 'b')) {
    $peer = if ($origin -eq 'a') { 'b' } else { 'a' }
    $review = $outputs["review_$origin"]
    $check = $outputs["cross_check_$peer"]
    foreach ($finding in $review.findings) {
        $assessments = @($check.assessments | Where-Object { $_.peer_id -ceq $finding.id })
        $assessment = if ($assessments.Count -eq 1) { $assessments[0] }
        $verdict = if ($assessment) { $assessment.verdict } elseif ($check) { 'not_assessed' } else { 'cross_check_unavailable' }
        [pscustomobject]@{
            Origin = "review_$origin"
            AssessedBy = "cross_check_$peer"
            Id = $finding.id
            Location = $finding.location
            Evidence = $finding.evidence
            Impact = $finding.impact
            ProposedFix = $finding.proposed_fix
            ProposedPriority = $finding.priority
            Verdict = $verdict
            PeerPriority = $(if ($assessment) { $assessment.priority })
            PeerRationale = $(if ($assessment) { $assessment.rationale })
        }
    }
})

$steps = @(foreach ($node in $completedNodes) {
    $binding = $node.execution.binding
    if (!$binding.provider) { continue }
    [pscustomobject]@{
        Step = $node.step
        Provider = $binding.provider
        Model = $binding.model.requested
        DurationSeconds = $(if ($null -ne $node.duration_ms) { [math]::Round($node.duration_ms / 1000, 3) })
        Tokens = Read-TokenUsage $node.tokens
        RecordedUsd = $node.cost_usd
        EstimatedUsd = $null
        CostBasis = $null
        FindingsCount = $(if ($outputs[$node.step] -and $expected[$node.step] -eq 'findings') { @($outputs[$node.step].findings).Count })
        AssessmentsCount = $(if ($outputs[$node.step] -and $expected[$node.step] -eq 'assessments') { @($outputs[$node.step].assessments).Count })
        UsageNote = $null
    }
})

# Codex and agy report session-to-date tokens on resume, and Claude reports session-to-date cost.
# Subtract the session's earlier turns so each resumed step shows its own usage.
$problems = [Collections.Generic.List[string]]::new()
if ($truncated) { $problems.Add('The final transcript record is incomplete. The report uses the complete records.') }
if (!$done) {
    $failures = @($events | Where-Object type -eq 'node_failed')
    foreach ($failure in $failures) { $problems.Add("$($failure.step): $($failure.message)") }
    if (!$failures.Count -and !$truncated) {
        $failure = $events | Where-Object type -eq 'workflow_failed' | Select-Object -Last 1
        if ($failure) { $problems.Add($failure.message) } else { $problems.Add('The run has no completion event yet.') }
    }
}
# A repeated ID leaves that finding not_assessed above.
foreach ($origin in @('a', 'b')) {
    $peer = if ($origin -eq 'a') { 'b' } else { 'a' }
    $check = $outputs["cross_check_$peer"]
    if (!$check -or !$outputs.ContainsKey("review_$origin")) { continue }
    $ids = @($outputs["review_$origin"].findings | ForEach-Object id)
    $assessed = @($check.assessments | ForEach-Object peer_id)
    $unknown = @($assessed | Where-Object { $_ -cnotin $ids } | Sort-Object -Unique)
    $repeated = @($assessed | Group-Object -CaseSensitive | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($unknown.Count) { $problems.Add("cross_check_$peer assessed finding IDs that review_$origin did not report: $($unknown -join ', ').") }
    if ($repeated.Count) { $problems.Add("cross_check_$peer assessed these findings more than once, so they are not_assessed: $($repeated -join ', ').") }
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
        function Format-ShellLiteral([string]$Value) {
            if ($IsWindows) { "'" + $Value.Replace("'", "''") + "'" } else { "'" + $Value.Replace("'", "'\''") + "'" }
        }
        $quotedRoot = Format-ShellLiteral $root
        if ($implementer.Provider -eq 'codex') {
            $codexPath = Get-CodexExecutable
            if (!$codexPath) { $codexPath = 'codex' }
            $call = if ($IsWindows) { '& ' } else { '' }
            $command = "$call$(Format-ShellLiteral $codexPath) resume $($implementer.SessionId) -C $quotedRoot -s read-only"
            if ($implementer.Model) { $command += " -m $($implementer.Model)" }
            if ($implementer.Effort) { $command += " -c model_reasoning_effort=$($implementer.Effort)" }
        } elseif ($implementer.Provider -eq 'claude') {
            # Claude finds a session from the directory it ran in. Plan mode keeps it read-only.
            $cd = if ($IsWindows) { "Set-Location -LiteralPath $quotedRoot;" } else { "cd $quotedRoot &&" }
            $claude = 'claude'
            $claudePath = Get-ClaudeExecutable
            if ($claudePath) {
                $call = if ($IsWindows) { '& ' } else { '' }
                $claude = "$call$(Format-ShellLiteral $claudePath)"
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
    $expected.Keys | Where-Object { -not $outputs.ContainsKey($_) } | Sort-Object
})
if ($done -and $missingOutputs.Count) {
    $problems.Insert(0, "The run completed, but these outputs are missing: $($missingOutputs -join ', '). Their verdicts are unknown.")
}

$report = [ordered]@{
    RunId = $start.workflow_id
    Completed = [bool]$done
    WallSeconds = $(if ($done) { [math]::Round((([datetimeoffset]$done.ts) - ([datetimeoffset]$start.ts)).TotalSeconds, 3) })
    Tokens = $tokenTotals
    RecordedUsd = $recordedUsd
    MissingCostSteps = @($steps | Where-Object { $null -eq $_.RecordedUsd } | ForEach-Object Step)
    # Recorded costs plus estimates for the other steps. UnpricedSteps lists steps in neither.
    EstimatedUsd = $estimatedUsd
    UnpricedSteps = @($steps | Where-Object { $null -eq $_.EstimatedUsd } | ForEach-Object Step)
    PricesAsOf = $(if ($prices) { $prices.AsOf })
    MissingTokenSteps = $missingTokenSteps
    MissingReviewOutputs = $missingOutputs
    Problems = @($problems)
    Steps = $steps
    Findings = $findings
    Implementer = $implementer
    Transcript = $log.FullName
}
if ($IncludeContinuation) {
    $report.ContinueFrom = $start.continue_from
    $report.ReviewerSessions = @{}
    foreach ($side in 'a', 'b') {
        $node = $nodesByStep["cross_check_$side"]
        if (!$node) { continue }
        $binding = $node.execution.binding
        $report.ReviewerSessions[$side] = @{
            Provider = $binding.provider; Model = $binding.model.requested; Effort = $binding.effort
            SessionId = $node.session_id; Tokens = $node.tokens; CostUsd = $node.cost_usd
        }
    }
}
$report | ConvertTo-Json -Depth 10
