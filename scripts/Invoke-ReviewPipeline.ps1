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
        $step.StderrFile = [IO.File]::Open((Join-Path $directory 'stderr.log'), 'CreateNew', 'Write', 'Read')
        $step.Process = [Diagnostics.Process]::Start($info)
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
        Close-ReviewStep $step
        throw
    }
}

function Receive-ReviewStep($Step) {
    [void]$Step.Completion.GetAwaiter().GetResult()
    $Step.StdoutFile.Dispose()
    $Step.StderrFile.Dispose()
    if ($Step.Process.ExitCode -ne 0) {
        throw "$($Step.Spec.Provider) exited with code $($Step.Process.ExitCode). See $($Step.Spec.Id)/stderr.log and stdout.jsonl."
    }
    $response = Get-Content -LiteralPath $Step.StdoutPath -Raw -Encoding UTF8
    $spec = $Step.Spec
    $turn = ConvertFrom-ReviewProviderTurn $spec.Provider $response $spec.SessionId
    $json = ConvertTo-Json -InputObject $turn.Result -Compress -Depth 20
    if (!(Test-Json -Json $json -Schema $spec.Schema -ErrorAction SilentlyContinue)) {
        throw "$($spec.Provider) output failed schema validation. See $($spec.Id)/stdout.jsonl."
    }
    if ($spec.WriteAccess -and [string]::IsNullOrWhiteSpace($turn.Result.summary)) {
        throw 'The implementer returned an empty summary.'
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
    $failed = [Collections.Generic.List[string]]::new()
    try {
        foreach ($spec in $Specs) {
            try {
                $active.Add((Start-ReviewStep $spec))
            } catch {
                $failed.Add($spec.Id)
                Write-ReviewRunRecord $Run 'node_failed' @{ step = $spec.Id; message = $_.Exception.Message }
            }
        }
        while ($active.Count) {
            $index = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($active.Completion), 1000)
            if ($index -lt 0) { continue }
            $step = $active[$index]
            try {
                $results[$step.Spec.Id] = Receive-ReviewStep $step
            } catch {
                $failed.Add($step.Spec.Id)
                Write-ReviewRunRecord $Run 'node_failed' @{ step = $step.Spec.Id; message = $_.Exception.Message }
            } finally {
                $active.RemoveAt($index)
                Close-ReviewStep $step
            }
        }
        if ($failed.Count -and !$Optional) { throw "Failed steps: $($failed -join ', '). See $transcript." }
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
        $executables[$provider] = Resolve-ReviewExecutable $provider
    }
    $prompts = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'FeatureReviewPrompts.psd1')

    if ($Mode -ne 'review') {
        $implementerPermissions = $env:FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS
        if (!$implementerPermissions) { $implementerPermissions = 'default' }
        if ($implementerPermissions -cnotin @('default', 'full-access')) {
            throw 'Set FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS to default or full-access.'
        }
        $implementation = $models.implementer + @{
            Id = $Mode; WriteAccess = $true; Schema = $prompts.ImplementSchema; SessionId = [guid]::Empty
            ImplementerPermissions = $implementerPermissions
            Prompt = $prompts.Implement -f $Feature, $prompts.ImplementRules, $prompts.SearchRules
        }
        if ($Mode -eq 'continue') {
            $implementation.Prompt = $prompts.Continue -f $Corrections, $prompts.ImplementRules, $prompts.SearchRules
            $implementation.SessionId = [guid]::ParseExact($SourceImplementer.SessionId, 'D')
            $implementation.PriorTokens = $SourceImplementer.SessionUsage.Tokens
            $implementation.PriorCostUsd = $SourceImplementer.SessionUsage.CostUsd
        }
        $implementer = (Invoke-ReviewSteps @($implementation))[$Mode]
        if ($implementer.Result.status -eq 'blocked') {
            Write-ReviewRunRecord $Run 'workflow_complete' @{ status = 'blocked' } -Durable
            Write-Host '[workflow] Implementer blocked. Reviews skipped.'
            return
        }
    }

    $reviewContinuation = if ($Mode -eq 'continue') {
        $openJson = ConvertTo-Json -InputObject $PreviousOpen -Depth 20
        $prompts.ReviewContinuation -f $openJson, $Corrections
    }
    $reviewSpecs = foreach ($side in $reviewerLetters) {
        $reviewer = $models["reviewer-$side"]
        $reviewMethod = if ($reviewer.Provider -ceq 'codex') {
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
    $reviews = Invoke-ReviewSteps $reviewSpecs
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
        $models["reviewer-$side"] + @{
            Id = "cross_check_$side"
            Prompt = $prompts.CrossCheck -f $prompts.ReadOnly, $prompts.SearchRules, $peerJson
            Schema = $prompts.ReviewSchema; SessionId = [guid]$reviews["review_$side"].SessionId; WriteAccess = $false
        }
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
        $triageSpec = $triageBinding + @{
            Id = 'triage'; Schema = $prompts.TriageSchema; WriteAccess = $false
            SessionId = [guid]::Empty
            Prompt = $prompts.Triage -f $prompts.ReadOnly, $prompts.SearchRules, $inputJson, $prompts.TriageEvidenceResults
            PreviousOpenSourceIds = @($PreviousOpen | ForEach-Object SourceIds)
        }
        if ($SourceTriage) {
            $triageSpec.Prompt = $prompts.TriageContinuation -f $inputJson, $prompts.TriageEvidenceResults
            $triageSpec.SessionId = [guid]$SourceTriage.SessionId
            $triageSpec.PriorTokens = $SourceTriage.Tokens
            $triageSpec.PriorCostUsd = $SourceTriage.CostUsd
        }
        $null = Invoke-ReviewSteps @($triageSpec) -Optional
    } catch {
        Write-ReviewRunRecord $Run 'node_failed' @{ step = 'triage'; message = $_.Exception.Message }
    }
    Write-ReviewRunRecord $Run 'workflow_complete' @{ status = 'completed' } -Durable
    Write-Host '[workflow] Completed feature-review'
} catch {
    if ($lease) { Write-ReviewRunFailure $Run $launch $_.Exception.Message }
    throw
} finally {
    if ($lease) { $lease.Dispose() }
}
