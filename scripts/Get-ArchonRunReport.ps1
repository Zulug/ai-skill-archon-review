#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Transcript,
    # Archon finds the run record only from the workspace it ran in.
    [string]$Workspace = (Get-Location).Path
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ArchonSession.ps1')
$log = Get-Item -LiteralPath $Transcript
$events = @(Get-Content -LiteralPath $log.FullName -Encoding UTF8 | ForEach-Object {
    if (-not [string]::IsNullOrWhiteSpace($_)) { ConvertFrom-Json -InputObject $_ }
})
$start = $events | Where-Object type -eq 'workflow_start' | Select-Object -First 1
if (-not $start -or $start.workflow_name -ne 'feature-review') {
    throw 'Use the JSONL transcript of a feature-review run.'
}
$runId = [guid]::Empty
if (-not [guid]::TryParse($start.workflow_id, [ref]$runId)) { throw 'The Archon run ID is missing or invalid.' }
$done = $events | Where-Object type -eq 'workflow_complete' | Select-Object -Last 1
$artifactDir = Join-Path $log.Directory.Parent.FullName "artifacts\runs\$runId"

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
# Older runs ran cross-checks through a script that saved its full result here.
foreach ($id in @('cross_check_a', 'cross_check_b')) {
    $file = Join-Path $artifactDir "cross-checks\$id.json"
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $saved = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.PSObject.Properties['assessments']) { $outputs[$id] = $saved }
    }
}
# The continue step saves its full result too, because a blocked answer starts no later node.
$continueFile = Join-Path $artifactDir 'implementer\continue.json'
if (Test-Path -LiteralPath $continueFile -PathType Leaf) {
    $saved = Get-Content -LiteralPath $continueFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($saved.PSObject.Properties['status']) { $outputs['continue'] = $saved }
}
# Archon records the structured outputs of its agent steps, including the cross-checks, in
# cumulative node snapshots. It writes a snapshot when a later node starts, so the
# record_outputs step captures the final cross-checks.
$implementOutput = $null
$snapshotDir = Join-Path $artifactDir '.archon\node-outcomes'
if (Test-Path -LiteralPath $snapshotDir -PathType Container) {
    foreach ($file in (Get-ChildItem -LiteralPath $snapshotDir -File -Filter '*.json' | Sort-Object LastWriteTimeUtc -Descending)) {
        $snapshot = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($snapshot.run_id -ne $start.workflow_id) { continue }
        foreach ($node in $snapshot.nodes) {
            $id = $node.node_id
            if ($id -eq 'implement' -and !$implementOutput -and $node.state -eq 'completed' -and
                $node.output.PSObject.Properties['status']) {
                $implementOutput = $node.output
            }
            if ($id -and $expected.ContainsKey($id) -and -not $outputs.ContainsKey($id) -and
                $node.state -eq 'completed' -and $null -ne $node.output -and $node.output.PSObject.Properties[$expected[$id]]) {
                $outputs[$id] = $node.output
            }
        }
        if ($outputs.Count -eq $expected.Count -and $implementOutput) { break }
    }
}
# A blocked run starts no node after implement, so no snapshot holds its answer. Codex sends
# its structured answer as the step's last message.
if (!$implementOutput) {
    $lastMessage = ($events | Where-Object { $_.step -eq 'implement' -and $_.event.type -eq 'agent_message_chunk' } |
        Select-Object -Last 1).event.text
    if ($lastMessage) {
        try { $parsed = $lastMessage | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
        if ($parsed -and $parsed.PSObject.Properties['status']) { $implementOutput = $parsed }
    }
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

$steps = @(foreach ($node in ($events | Where-Object type -eq 'node_complete')) {
    $binding = $node.execution.binding
    $resumeTurn = $outputs[$node.step].telemetry
    if (!$binding.provider -and !$resumeTurn) { continue }
    $model = $binding.model
    $durationMs = if ($resumeTurn) { $resumeTurn.duration_ms } else { $node.duration_ms }
    [pscustomobject]@{
        Step = $node.step
        Provider = if ($resumeTurn) { $resumeTurn.provider } else { $binding.provider }
        Model = if ($resumeTurn) { $resumeTurn.model } elseif ($model.resolved.value) { $model.resolved.value } else { $model.requested }
        DurationSeconds = $(if ($null -ne $durationMs) { [math]::Round($durationMs / 1000, 3) })
        Tokens = if ($resumeTurn) { Read-TokenUsage $resumeTurn.tokens } else { Read-TokenUsage $node.tokens }
        RecordedUsd = if ($resumeTurn) { $resumeTurn.cost_usd } else { $node.cost_usd }
        FindingsCount = $(if ($outputs[$node.step] -and $expected[$node.step] -eq 'findings') { @($outputs[$node.step].findings).Count })
        AssessmentsCount = $(if ($outputs[$node.step] -and $expected[$node.step] -eq 'assessments') { @($outputs[$node.step].assessments).Count })
        UsageNote = $null
    }
})

# Codex reports session-to-date tokens on resume, and Claude reports session-to-date cost.
# Subtract the session's earlier turns so each resumed step shows its own usage.
$problems = [Collections.Generic.List[string]]::new()
# Archon checks a cross-check's schema but not its IDs. A repeated ID leaves that finding
# not_assessed above.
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
    if ($Step.Provider -eq 'codex') {
        $turn = if ($PriorTokens) { Get-UsageDelta $Step.Tokens $PriorTokens }
        $below = $PriorTokens -and $Step.Tokens -and @($script:TokenFields | Where-Object {
            $null -ne $Step.Tokens.$_ -and $null -ne $PriorTokens.$_ -and $Step.Tokens.$_ -lt $PriorTokens.$_
        }).Count
        if ($turn) {
            $Step.Tokens = $turn
            $Step.UsageNote = "Tokens derived: session total minus $PriorLabel."
        } elseif ($below) {
            # A forked session can report only its own turn, which then uses less than the review.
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
            # A forked session can report only its own turn, which then costs less than the review.
            $Step.UsageNote = "Cost is this turn's own; it is below the cost of $PriorLabel."
        } else {
            $Step.UsageNote = "Cost is the session total, including $PriorLabel."
            $problems.Add("$($Step.Step) cost is the session total; the cost total also counts $PriorLabel.")
        }
    }
}
foreach ($check in @($steps | Where-Object { $_.Step -like 'cross_check_*' })) {
    if ($outputs[$check.Step].telemetry.skipped) {
        $check.UsageNote = 'Skipped: the peer reported no findings, so no provider turn ran.'
        continue
    }
    $reviewStep = 'review_' + $check.Step.Substring($check.Step.Length - 1)
    $review = $steps | Where-Object Step -eq $reviewStep | Select-Object -First 1
    Set-ResumedTurnUsage $check $review.Tokens $review.RecordedUsd $reviewStep
}
# The continue step's earlier turns ran in earlier runs, so it recorded their usage itself.
$continueTelemetry = $outputs['continue'].telemetry
foreach ($step in @($steps | Where-Object Step -eq 'continue')) {
    Set-ResumedTurnUsage $step (Read-TokenUsage $continueTelemetry.prior_tokens) $continueTelemetry.prior_cost_usd 'the earlier implementer turns'
}

$tokenTotals = Read-TokenUsage $done.tokens
$recordedUsd = $done.cost_usd
$tokenFields = $script:TokenFields
$missingTokenSteps = [ordered]@{}
foreach ($field in $tokenFields) {
    $missingTokenSteps[$field] = @($steps | Where-Object { $null -eq $_.Tokens.$field } | ForEach-Object Step)
}
if ($done -and @($steps | Where-Object { $_.Step -like 'cross_check_*' -or $_.Step -eq 'continue' }).Count) {
    # Archon's workflow totals omit provider turns executed by bash nodes, and can count a
    # resumed session's earlier turns. The steps carry each turn's own usage.
    $tokenTotals = [ordered]@{}
    foreach ($field in $tokenFields) {
        $known = @($steps | ForEach-Object { $_.Tokens.$field } | Where-Object { $null -ne $_ })
        $tokenTotals[$field] = if ($known.Count) { [long](($known | Measure-Object -Sum).Sum) }
    }
    $costs = @($steps | ForEach-Object RecordedUsd | Where-Object { $null -ne $_ })
    $recordedUsd = if ($costs.Count) {
        $totalCost = [decimal]0
        foreach ($cost in $costs) { $totalCost += [decimal]$cost }
        $totalCost
    }
}

# Resuming the implementer's own session lets the user ask why it wrote the code as it did, and
# lets a later run continue it with corrections. A continue step recorded its session itself;
# for the implement step, the transcript keeps only a session ID prefix, so the full ID comes
# from Archon's run record.
$implementer = $null
$implementNode = $events | Where-Object { $_.type -eq 'node_complete' -and $_.step -in @('implement', 'continue') } |
    Select-Object -Last 1
if ($implementNode) {
    $root = (Get-Item -LiteralPath $Workspace).FullName
    $continued = $implementNode.step -eq 'continue'
    if ($continued) { $implementOutput = $outputs['continue'] }
    $binding = $implementNode.execution.binding
    # A blocked implementer skips the review; the user answers its questions by rerunning.
    $implementer = [pscustomobject]@{
        Step = $implementNode.step
        Status = $implementOutput.status
        Summary = $implementOutput.summary
        Assumptions = @($implementOutput.assumptions | Where-Object { $_ })
        Questions = @($implementOutput.questions | Where-Object { $_ })
        Provider = if ($continued) { $continueTelemetry.provider } else { $binding.provider }
        Model = if ($continued) { $continueTelemetry.model } else { $binding.model.requested }
        Effort = if ($continued) { $continueTelemetry.effort } else { $binding.effort }
        SessionId = $(if ($continued) { $continueTelemetry.session_id })
        # Usage to date of the whole session, which a later continuation subtracts from its own.
        SessionUsage = [pscustomobject]@{
            Tokens = if ($continued) { $continueTelemetry.tokens } else { $implementNode.tokens }
            CostUsd = if ($continued) { $continueTelemetry.cost_usd } else { $implementNode.cost_usd }
        }
        ResumeCommand = $null
        # The shell ResumeCommand is written for: powershell on Windows, bash (or zsh) elsewhere.
        ResumeShell = $null
        Note = $null
    }
    if (!$implementOutput) { $problems.Add('The implementer''s answer is missing, so its status is unknown.') }
    if (!$continued) {
        $run = Get-ArchonRunRecord $runId $root
        if (!$run) {
            $implementer.Note = "Archon has no record of this run for the workspace. Workspace=$root"
        } else {
            $node = $run.nodes | Where-Object nodeId -ceq 'implement' | Select-Object -First 1
            $implementer.SessionId = Find-ArchonSessionId $node $binding
            if (!$implementer.SessionId) { $implementer.Note = 'The implementer session ID is missing or ambiguous.' }
        }
    } elseif (!$implementer.SessionId) {
        $implementer.Note = 'The continue step did not record the implementer session.'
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
            $command = "$cd claude --resume $($implementer.SessionId) --permission-mode plan"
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

[pscustomobject]@{
    RunId = $start.workflow_id
    Completed = [bool]$done
    WallSeconds = $(if ($done) { [math]::Round((([datetimeoffset]$done.ts) - ([datetimeoffset]$start.ts)).TotalSeconds, 3) })
    Tokens = $tokenTotals
    RecordedUsd = $recordedUsd
    MissingCostSteps = @($steps | Where-Object { $null -eq $_.RecordedUsd } | ForEach-Object Step)
    MissingTokenSteps = $missingTokenSteps
    MissingReviewOutputs = $missingOutputs
    Problems = @($problems)
    Steps = $steps
    Findings = $findings
    Implementer = $implementer
    Transcript = $log.FullName
} | ConvertTo-Json -Depth 10
