#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory)][ValidateSet('implement', 'continue', 'review')][string]$Mode,
    [Parameter(Mandatory)][string]$Feature,
    [Parameter(Mandatory)][string]$VcsGuide,
    [Parameter(Mandatory)][string]$EvidenceRoot,
    [string]$Corrections,
    $SourceImplementer,
    [hashtable]$SourceReviewers = @{},
    [string[]]$SourceReviewerLetters = @(),
    $SourceTriage,
    [switch]$TriageNeedsEarlierIssues,
    [object[]]$PreviousOpen = @(),
    [object[]]$PreviousResolved = @(),
    [string]$ContinueFrom,
    [hashtable]$Run
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewSession.ps1')
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')

function Read-ReviewModelAliases {
    $settings = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../models.yaml') -Raw | ConvertFrom-Json -AsHashtable
    $settings.aliases
}

function Get-ReviewerLetters($Aliases) {
    $letters = @(foreach ($alias in $Aliases.Keys | Where-Object { $_ -like '@reviewer-*' } | Sort-Object) {
        if ($alias -cnotmatch '^@reviewer-([a-z])\z') {
            throw "Invalid reviewer alias '$alias' in models.yaml. Use @reviewer- followed by one lowercase letter a-z."
        }
        $Matches[1]
    })
    if ($letters.Count -lt 2) { throw 'Configure at least two reviewer aliases in models.yaml.' }
    $letters
}

function Get-ReviewModels($Aliases, [string[]]$Names) {
    $models = @{}
    foreach ($alias in $Names) {
        $model = $Aliases."@$alias"
        if ($model.provider -cnotin @('codex', 'claude', 'agy') -or $model.model -isnot [string] -or
            $model.effort -isnot [string] -or !$model.model.Trim() -or !$model.effort.Trim()) {
            throw "Set a provider, model, and effort for @$alias in models.yaml."
        }
        if ($model.provider -ceq 'agy' -and $alias -cnotlike 'reviewer-*') {
            throw "The agy provider runs reviewers only. Choose codex or claude for @$alias in models.yaml."
        }
        $models[$alias] = @{
            Provider = $model.provider; Model = $model.model; Effort = $model.effort
        }
    }
    $models
}

function Close-ReviewStep($Step) {
    try {
        if ($Step.Process) {
            if (!$Step.Process.HasExited) {
                $Step.Process.Kill($true)
                $Step.Process.WaitForExit()
            }
        }
        if ($Step.Completion) {
            try { [void]$Step.Completion.GetAwaiter().GetResult() } catch { Write-Verbose $_.Exception.Message }
        }
    } finally {
        $Step.Process?.Dispose()
        $Step.StdoutFile?.Dispose()
        $Step.StderrFile?.Dispose()
    }
}

function Start-ReviewStep([hashtable]$Spec) {
    if ([string]::IsNullOrWhiteSpace($Spec.Prompt) -or [string]::IsNullOrWhiteSpace($Spec.Schema)) {
        throw "The prompt or output schema for $($Spec.Id) is missing."
    }
    $directory = Join-Path $runDirectory $Spec.Id
    [void][IO.Directory]::CreateDirectory($directory)
    $schemaPath = Join-Path $directory 'schema.json'
    [IO.File]::WriteAllText((Join-Path $directory 'prompt.txt'), $Spec.Prompt, $script:ReviewUtf8)
    [IO.File]::WriteAllText($schemaPath, $Spec.Schema, $script:ReviewUtf8)
    $started = [DateTime]::UtcNow
    $binding = @{
        provider = $Spec.Provider
        model = @{ requested = $Spec.Model }
        effort = $Spec.Effort
    }
    if ($Spec.WriteAccess) { $binding.implementer_permissions = $Spec.ImplementerPermissions }
    Write-ReviewRunRecord $Run 'node_start' @{
        step = $Spec.Id; execution = @{ binding = $binding }; evidence = $Spec.Id
        resume_session_id = if ($Spec.SessionId -ne [guid]::Empty) { $Spec.SessionId.ToString() }
    }
    Write-Host "[workflow] Started $($Spec.Id) ($($Spec.Provider))"

    $step = @{
        Spec = $Spec; Started = $started; Binding = $binding
        StdoutPath = Join-Path $directory 'stdout.jsonl'
        StderrPath = Join-Path $directory 'stderr.log'
    }
    try {
        $executable = if ($executables.ContainsKey($Spec.Provider)) { $executables[$Spec.Provider] }
            else { Resolve-ReviewExecutable $Spec.Provider }
        $arguments = Get-ReviewProviderArguments -Provider $Spec.Provider -SessionId $Spec.SessionId `
            -Model $Spec.Model -Effort $Spec.Effort -Workspace $Workspace -Schema $Spec.Schema `
            -SchemaPath $schemaPath -WriteAccess:$Spec.WriteAccess `
            -FullAccess:($Spec.ImplementerPermissions -ceq 'full-access')
        $info = New-ReviewProviderProcessInfo $Spec.Provider $executable $arguments $Workspace
        $step.StdoutFile = [IO.File]::Open($step.StdoutPath, 'CreateNew', 'Write', 'Read')
        $step.StderrFile = [IO.File]::Open($step.StderrPath, 'CreateNew', 'Write', 'Read')
        $step.Process = [Diagnostics.Process]::Start($info)
        $Run.ProviderStarted = $true
        $step.Completion = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@(
            $step.Process.WaitForExitAsync()
            $step.Process.StandardOutput.BaseStream.CopyToAsync($step.StdoutFile)
            $step.Process.StandardError.BaseStream.CopyToAsync($step.StderrFile)
        ))
        $bytes = $script:ReviewUtf8.GetBytes((Get-ReviewProviderInput $Spec.Provider $Spec.Prompt))
        $stdin = $step.Process.StandardInput.BaseStream
        try {
            $stdin.Write($bytes, 0, $bytes.Length)
        } finally {
            $stdin.Close()
        }
        $step
    } catch {
        $errorRecord = $_
        try {
            # A CLI can exit before it reads stdin. Keep its failure evidence in that case.
            if ($step.Process -and ($step.Process.HasExited -or $step.Process.WaitForExit(250))) {
                if ($step.Completion) {
                    try { [void]$step.Completion.GetAwaiter().GetResult() } catch { Write-Verbose $_.Exception.Message }
                }
                $step.StdoutFile.Dispose()
                $step.StderrFile.Dispose()
                $errorRecord.Exception.Data['ReviewFailure'] = Get-ReviewStepFailure $step $errorRecord.Exception.Message
            } elseif ($step.Process) {
                $errorRecord.Exception.Data['ReviewFailure'] = @{ reason = 'interrupted'; message = $errorRecord.Exception.Message }
            }
        } finally {
            Close-ReviewStep $step
        }
        throw
    }
}

function Get-ReviewStepFailure($Step, [string]$Message) {
    Get-ReviewProviderFailure -Provider $Step.Spec.Provider -Model $Step.Spec.Model `
        -Response ([IO.File]::ReadAllText($Step.StdoutPath)) -Stderr ([IO.File]::ReadAllText($Step.StderrPath)) `
        -ExitCode $Step.Process.ExitCode -FailedAt $Step.Process.ExitTime.ToUniversalTime() -FallbackMessage $Message
}

function Receive-ReviewStep($Step) {
    [void]$Step.Completion.GetAwaiter().GetResult()
    $Step.StdoutFile.Dispose()
    $Step.StderrFile.Dispose()
    $spec = $Step.Spec
    $response = [IO.File]::ReadAllText($Step.StdoutPath)
    try {
        if ($Step.Process.ExitCode -ne 0) {
            throw "$($spec.Provider) exited with code $($Step.Process.ExitCode). See $($spec.Id)/stderr.log and stdout.jsonl."
        }
        $turn = ConvertFrom-ReviewProviderTurn $spec.Provider $response $spec.SessionId
        $json = ConvertTo-Json -InputObject $turn.Result -Compress -Depth 20
        if (!(Test-Json -Json $json -Schema $spec.Schema -ErrorAction SilentlyContinue)) {
            throw "$($spec.Provider) output failed schema validation. See $($spec.Id)/stdout.jsonl."
        }
        if ($spec.WriteAccess -and [string]::IsNullOrWhiteSpace($turn.Result.summary)) {
            throw 'The implementer returned an empty summary.'
        }
    } catch {
        $_.Exception.Data['ReviewFailure'] = Get-ReviewStepFailure $Step $_.Exception.Message
        throw
    }
    $record = @{
        step = $spec.Id; execution = @{ binding = $Step.Binding }; evidence = $spec.Id
        duration_ms = [math]::Round(($Step.Process.ExitTime.ToUniversalTime() - $Step.Started).TotalMilliseconds)
        session_id = $turn.SessionId; output = $turn.Result; tokens = $turn.Tokens; cost_usd = $turn.CostUsd
        resume_session_id = if ($spec.SessionId -ne [guid]::Empty) { $spec.SessionId.ToString() }
        prior_tokens = $spec.PriorTokens; prior_cost_usd = $spec.PriorCostUsd
    }
    if ($spec.Id -eq 'triage') { $record.previous_open_source_ids = $spec.PreviousOpenSourceIds }
    Write-ReviewRunRecord $Run 'node_complete' $record
    Write-Host "[workflow] Completed $($spec.Id)"
    $turn
}

function Invoke-ReviewSteps([hashtable[]]$Specs, [switch]$Optional) {
    $active = [Collections.Generic.List[hashtable]]::new()
    $results = @{}
    $failed = [Collections.Generic.List[hashtable]]::new()
    try {
        foreach ($spec in $Specs) {
            try {
                $active.Add((Start-ReviewStep $spec))
            } catch {
                $failure = $_.Exception.Data['ReviewFailure']
                if (!$failure) { $failure = @{ reason = 'setup'; message = $_.Exception.Message } }
                $failure.step = $spec.Id
                $failure.provider = $spec.Provider
                $failure.model = $spec.Model
                $failed.Add($failure)
                Write-ReviewRunRecord $Run 'node_failed' $failure
            }
        }
        while ($active.Count) {
            $index = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($active.Completion), 1000)
            if ($index -lt 0) { continue }
            $step = $active[$index]
            try {
                $results[$step.Spec.Id] = Receive-ReviewStep $step
            } catch {
                $failure = $_.Exception.Data['ReviewFailure']
                if (!$failure) { $failure = @{ reason = 'interrupted'; message = $_.Exception.Message } }
                $failure.step = $step.Spec.Id
                $failure.provider = $step.Spec.Provider
                $failure.model = $step.Spec.Model
                $failed.Add($failure)
                Write-ReviewRunRecord $Run 'node_failed' $failure
            } finally {
                $active.RemoveAt($index)
                Close-ReviewStep $step
            }
        }
        if ($failed.Count -and !$Optional) {
            $failure = Select-ReviewStepFailure $failed
            $exception = [InvalidOperationException]::new(
                "$($failure.step): $($failure.reason): $($failure.message) See $transcript.")
            $exception.Data['ReviewFailure'] = $failure
            throw $exception
        }
        $results
    } finally {
        foreach ($step in $active) { Close-ReviewStep $step }
    }
}

function Resolve-ReviewExecutable([string]$Provider) {
    $executable = Get-ReviewProviderExecutable $Provider
    if (!$executable -or !(Test-Path -LiteralPath $executable -PathType Leaf)) {
        throw "Install the $Provider CLI or set $($Provider.ToUpperInvariant())_BIN_PATH to its executable."
    }
    $executable
}

function Write-ReviewStepSetupFailure([string]$Step, $Binding, [System.Management.Automation.ErrorRecord]$Failure) {
    $record = @{
        step = $Step; reason = 'setup'; message = $Failure.Exception.Message
        provider = $Binding.Provider; model = $Binding.Model
    }
    Write-ReviewRunRecord $Run 'node_failed' $record
    $Failure.Exception.Data['ReviewFailure'] = $record
}

function Assert-ReviewPromptEntries([hashtable]$Prompts, [string[]]$Names) {
    foreach ($name in $Names) {
        if ($Prompts[$name] -isnot [string] -or [string]::IsNullOrWhiteSpace($Prompts[$name])) {
            throw "FeatureReviewPrompts.psd1 requires a nonblank '$name' entry."
        }
    }
}

$lease = $null
$launch = @{ Workspace = $Workspace; Mode = $Mode; Feature = $Feature; ContinueFrom = $ContinueFrom }
if (!$Run) {
    $launch.Workspace = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Workspace)
    $Run = Get-ReviewRunPaths ([guid]::NewGuid()) $EvidenceRoot
    $lease = Start-ReviewRun $Run $launch
}
$runDirectory = $Run.Directory
$transcript = $Run.Transcript

try {
    if ($lease) { Write-Host "[workflow] Transcript: $transcript" }
    if ($ContinueFrom) { $launch.ContinueFrom = (Get-Item -LiteralPath $ContinueFrom).FullName }
    $modelAliases = if ($Mode -ne 'continue') { Read-ReviewModelAliases }
    $reviewerLetters = @(if ($Mode -eq 'continue') { $SourceReviewerLetters } else { Get-ReviewerLetters $modelAliases })
    $aliases = @(foreach ($side in $reviewerLetters) {
        if ($Mode -ne 'continue' -or !$SourceReviewers[$side]) { "reviewer-$side" }
    })
    if ($Mode -eq 'implement') { $aliases += 'implementer' }
    if ($aliases.Count -and $Mode -eq 'continue') { $modelAliases = Read-ReviewModelAliases }
    $models = Get-ReviewModels $modelAliases $aliases
    if ($SourceImplementer) {
        $models.implementer = @{
            Provider = $SourceImplementer.Provider; Model = $SourceImplementer.Model; Effort = $SourceImplementer.Effort
        }
    }
    $reviewerModels = [ordered]@{}
    foreach ($side in $reviewerLetters) {
        $session = $SourceReviewers[$side]
        if ($Mode -eq 'continue' -and $session) {
            $models["reviewer-$side"] = @{
                Provider = $session.Provider; Model = $session.Model; Effort = $session.Effort
            }
        }
        $reviewerModels[$side] = $models["reviewer-$side"]
    }
    Write-ReviewRunStart $Run $launch $VcsGuide $reviewerLetters $reviewerModels
    $executables = @{}
    foreach ($provider in @($models.Values.Provider | Sort-Object -Unique)) {
        try {
            $executables[$provider] = Resolve-ReviewExecutable $provider
        } catch {
            $alias = if ($models.implementer.Provider -eq $provider) { 'implementer' }
                else { $reviewerLetters | Where-Object { $reviewerModels[$_].Provider -eq $provider } | Select-Object -First 1 }
            $step = if ($alias -eq 'implementer') { $Mode } else { "review_$alias" }
            $binding = if ($alias -eq 'implementer') { $models.implementer } else { $reviewerModels[$alias] }
            Write-ReviewStepSetupFailure $step $binding $_
            throw
        }
    }
    $prompts = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'FeatureReviewPrompts.psd1')

    if ($Mode -ne 'review') {
        $implementerPermissions = $env:FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS
        if (!$implementerPermissions) { $implementerPermissions = 'default' }
        if ($implementerPermissions -cnotin @('default', 'full-access')) {
            throw 'Set FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS to default or full-access.'
        }
        try {
            Assert-ReviewPromptEntries $prompts @($Mode, 'ImplementSchema', 'ImplementRules', 'SearchRules')
            $request = if ($Mode -eq 'continue') { $Corrections } else { $Feature }
            $implementation = $models.implementer + @{
                Id = $Mode; WriteAccess = $true; Schema = $prompts.ImplementSchema; SessionId = [guid]::Empty
                ImplementerPermissions = $implementerPermissions
                Prompt = $prompts[$Mode] -f $request, $prompts.ImplementRules, $prompts.SearchRules
            }
            if ($Mode -eq 'continue') {
                $implementation.SessionId = [guid]::ParseExact($SourceImplementer.SessionId, 'D')
                $implementation.PriorTokens = $SourceImplementer.SessionUsage.Tokens
                $implementation.PriorCostUsd = $SourceImplementer.SessionUsage.CostUsd
            }
        } catch {
            Write-ReviewStepSetupFailure $Mode $models.implementer $_
            throw
        }
        $implementer = (Invoke-ReviewSteps @($implementation))[$Mode]
        if ($implementer.Result.status -eq 'blocked') {
            Write-ReviewRunRecord $Run 'workflow_complete' @{ status = 'blocked' } -Durable
            Write-Host '[workflow] Implementer blocked. Reviews skipped.'
            return
        }
    }

    $side = $reviewerLetters[0]
    try {
        Assert-ReviewPromptEntries $prompts @('Review', 'ReviewSchema', 'ReadOnly', 'SearchRules')
        $reviewContinuation = if ($Mode -eq 'continue') {
            Assert-ReviewPromptEntries $prompts 'ReviewContinuation'
            $openJson = ConvertTo-Json -InputObject $PreviousOpen -Depth 20
            $prompts.ReviewContinuation -f $openJson, $Corrections
        }
        $reviewSpecs = foreach ($side in $reviewerLetters) {
            $reviewer = $reviewerModels[$side]
            $reviewMethod = if ($reviewer.Provider -ceq 'codex') {
                Assert-ReviewPromptEntries $prompts 'CodexReviewMethod'
                $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
                $prompts.CodexReviewMethod -f (Join-Path $codexHome 'skills/.system/review-agent/SKILL.md')
            }
            $spec = $reviewer + @{
                Id = "review_$side"; Schema = $prompts.ReviewSchema
                Prompt = $prompts.Review -f $Feature, $VcsGuide, $prompts.ReadOnly, $prompts.SearchRules, $reviewMethod
                SessionId = [guid]::Empty; WriteAccess = $false
            }
            $session = $SourceReviewers[$side]
            if ($reviewContinuation) { $spec.Prompt = $reviewContinuation + "`n`n" + $spec.Prompt }
            if ($session.SessionId) {
                $spec.SessionId = [guid]$session.SessionId
                $spec.PriorTokens = $session.Tokens
                $spec.PriorCostUsd = $session.CostUsd
            }
            $spec
        }
    } catch {
        Write-ReviewStepSetupFailure "review_$side" $reviewerModels[$side] $_
        throw
    }
    $reviews = Invoke-ReviewSteps $reviewSpecs
    try {
        $side = $reviewerLetters[0]
        Assert-ReviewPromptEntries $prompts 'CrossCheck'
        $crossCheckSpecs = foreach ($side in $reviewerLetters) {
            $peerFindings = @(foreach ($peer in $reviewerLetters -cne $side) {
                foreach ($finding in $reviews["review_$peer"].Result.findings) {
                    [pscustomobject]@{
                        id = "$peer/$($finding.id)"; location = $finding.location; evidence = $finding.evidence
                        impact = $finding.impact; proposed_fix = $finding.proposed_fix; priority = $finding.priority
                    }
                }
            })
            $peerJson = ConvertTo-Json -InputObject $peerFindings -Depth 20
            $reviewerModels[$side] + @{
                Id = "cross_check_$side"
                Prompt = $prompts.CrossCheck -f $prompts.ReadOnly, $prompts.SearchRules, $peerJson
                Schema = $prompts.ReviewSchema; SessionId = [guid]$reviews["review_$side"].SessionId; WriteAccess = $false
            }
        }
    } catch {
        Write-ReviewStepSetupFailure "cross_check_$side" $reviewerModels[$side] $_
        throw
    }
    $crossChecks = Invoke-ReviewSteps $crossCheckSpecs
    try {
        if ($Mode -ne 'continue') { $SourceTriage = $null }
        $triageBinding = if ($SourceTriage) {
            @{
                Provider = $SourceTriage.Provider; Model = $SourceTriage.Model; Effort = $SourceTriage.Effort
            }
        } else {
            if ($null -eq $modelAliases) { $modelAliases = Read-ReviewModelAliases }
            (Get-ReviewModels $modelAliases @('triage')).triage
        }
        if ($triageBinding.Provider -cnotin @('codex', 'claude')) { throw 'Triage requires Codex or Claude.' }
        $triageTemplate = if ($SourceTriage) { 'TriageContinuation' } else { 'Triage' }
        Assert-ReviewPromptEntries $prompts @($triageTemplate, 'TriageSchema', 'TriageEvidenceResults')
        $roundInput = [ordered]@{
            RunId = $Run.RunId; VcsGuide = $VcsGuide; Corrections = $Corrections
            EvidenceResults = $implementer.Result.evidence_results
            RequiredSourceIds = @(foreach ($side in $reviewerLetters) {
                foreach ($finding in $reviews["review_$side"].Result.findings) { "$side/$($finding.id)" }
            }) + @($PreviousOpen | ForEach-Object SourceIds)
        }
        foreach ($side in $reviewerLetters) {
            $roundInput["review_$side"] = $reviews["review_$side"].Result
            $roundInput["cross_check_$side"] = $crossChecks["cross_check_$side"].Result
        }
        if (!$SourceTriage -or $TriageNeedsEarlierIssues) {
            $roundInput.PreviousOpen = $PreviousOpen
            $roundInput.PreviousResolved = $PreviousResolved
        }
        if ($SourceTriage -and $TriageNeedsEarlierIssues) {
            $roundInput.PreviousIssuesNote = 'The previous triage output was rejected. Use PreviousOpen and PreviousResolved as the earlier issue lists for this round.'
        }
        $inputJson = ConvertTo-Json -InputObject $roundInput -Depth 20
        $triagePrompt = if ($SourceTriage) {
            $prompts.TriageContinuation -f $inputJson, $prompts.TriageEvidenceResults
        } else {
            $prompts.Triage -f $prompts.ReadOnly, $prompts.SearchRules, $inputJson, $prompts.TriageEvidenceResults
        }
        $triageSpec = $triageBinding + @{
            Id = 'triage'; Schema = $prompts.TriageSchema; WriteAccess = $false
            SessionId = [guid]::Empty
            Prompt = $triagePrompt
            PreviousOpenSourceIds = @($PreviousOpen | ForEach-Object SourceIds)
        }
        if ($SourceTriage) {
            $triageSpec.SessionId = [guid]$SourceTriage.SessionId
            $triageSpec.PriorTokens = $SourceTriage.Tokens
            $triageSpec.PriorCostUsd = $SourceTriage.CostUsd
        }
        $null = Invoke-ReviewSteps @($triageSpec) -Optional
    } catch {
        Write-ReviewRunRecord $Run 'node_failed' @{
            step = 'triage'; reason = 'setup'; message = $_.Exception.Message
            provider = $triageBinding.Provider; model = $triageBinding.Model
        }
    }
    Write-ReviewRunRecord $Run 'workflow_complete' @{ status = 'completed' } -Durable
    Write-Host '[workflow] Completed feature-review'
} catch {
    if ($lease) { Write-ReviewRunFailure $Run $launch $_.Exception.Message $_.Exception.Data['ReviewFailure'] }
    throw
} finally {
    if ($lease) { $lease.Dispose() }
}
