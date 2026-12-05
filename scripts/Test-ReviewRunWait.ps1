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
    if ($Type -in 'failed', 'paused') {
        Assert-True ($event.Reason.Class -and $event.Reason.Step -and $event.Recoverable -and $event.NextAction) 'The event is missing its failure outcome.'
    } else {
        Assert-True (!$event.PSObject.Properties['Reason'] -and !$event.PSObject.Properties['Recoverable'] -and
            !$event.PSObject.Properties['NextAction']) 'A successful event contains failure fields.'
    }
    & $getReport -Transcript $event.Transcript -Workspace $workspace | ConvertFrom-Json
}

function Test-ReviewerPipeline {
    # Replace the provider calls in an isolated copy. The pipeline builds the real step specs.
    $fixtureRoot = Join-Path $tempRoot "feature-review-reviewers-$([guid]::NewGuid())"
    $fixtureScripts = Join-Path $fixtureRoot 'scripts'
    [void][IO.Directory]::CreateDirectory($fixtureScripts)
    try {
        foreach ($file in 'ReviewRun.ps1', 'ReviewSession.ps1', 'FeatureReviewPrompts.psd1', 'Get-ReviewRunReport.ps1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $fixtureScripts
        }
        foreach ($file in 'Invoke-FeatureReview.ps1', 'prices.json') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot "../$file") -Destination $fixtureRoot
        }
        $fixtureLauncher = Join-Path $fixtureRoot 'Invoke-FeatureReview.ps1'
        $pipelinePath = Join-Path $PSScriptRoot 'Invoke-ReviewPipeline.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($pipelinePath, [ref]$null, [ref]$null)
        $mockProviderCalls = {
            function Resolve-ReviewExecutable([string]$Provider) { "fixture-$Provider" }

            function Import-PowerShellDataFile([string]$LiteralPath) {
                if ($fixtureScenario -eq 'resume_setup') { throw 'Fixture resume setup failed.' }
                $data = Microsoft.PowerShell.Utility\Import-PowerShellDataFile -LiteralPath $LiteralPath
                if ($fixtureScenario -eq 'review_setup') { $data.Review = '{99}' }
                if ($fixtureScenario -eq 'cross_check_setup') { $data.CrossCheck = '{99}' }
                if ($fixtureScenario -eq 'implement_rules_missing') { $data.Remove('ImplementRules') }
                if ($fixtureScenario -eq 'review_missing') { $data.Remove('Review') }
                if ($fixtureScenario -eq 'review_continuation_blank') { $data.ReviewContinuation = " `n " }
                if ($fixtureScenario -eq 'cross_check_missing') { $data.Remove('CrossCheck') }
                if ($fixtureScenario -eq 'triage_missing') { $data.Remove('Triage') }
                $data
            }

            function Start-ReviewStep([hashtable]$Spec) {
                Write-ReviewRunRecord $Run 'node_start' @{ step = $Spec.Id }
                @{ Spec = $Spec; Completion = [Threading.Tasks.Task]::CompletedTask }
            }

            function Receive-ReviewStep($Step) {
                $spec = $Step.Spec
                $phase = $spec.Id -creplace '_[a-z]$', ''
                $side = $spec.Id[-1].ToString()
                $sessionId = if ($spec.SessionId -ne [guid]::Empty) { $spec.SessionId }
                    elseif ($stableSessions) { $stableSessions[$spec.Id] }
                    else { [guid]::NewGuid() }
                if ($pauseAt -eq $spec.Id) {
                    $request = & $suspend -RunId $Run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                    $repeat = & $suspend -RunId $Run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                    Assert-True ($request.RunId -eq $Run.RunId -and $request.Result -eq 'requested' -and
                        $repeat.Result -eq 'already_requested') 'The pause request was not idempotent.'
                }
                if ($statusProbe -and $spec.Id -eq $statusProbe.Step) {
                    $live = & $getStatus -RunId $Run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                    $statusProbe.Result = $live
                }
                $failureClass = $fixtureFailures[$spec.Id]
                if ($failureClass) {
                    $exception = [InvalidOperationException]::new('Fixture provider failure.')
                    $exception.Data['ReviewFailure'] = @{
                        reason = $failureClass; message = $exception.Message
                        resets_at = '2026-12-05T00:00:00+00:00'; limit_window = 'five_hour'
                        session_id = if ($spec.Id -ne $freshRetry) { $sessionId.ToString('D') }
                    }
                    throw $exception
                }
                $result = switch ($phase) {
                    { $_ -in 'implement', 'continue' } { $outputs.implement }
                    'review' {
                        if ($Mode -eq 'continue') {
                            $binding = $originalSessions.$side
                            $expectedSession = if ($binding.SessionId) { [guid]$binding.SessionId } else { [guid]::Empty }
                            Assert-True ($spec.Provider -ceq $binding.Provider -and $spec.Model -ceq $binding.Model -and
                                $spec.Effort -ceq $binding.Effort -and $spec.SessionId -eq $expectedSession) "review_$side lost its recorded binding or session."
                            if (!$binding.SessionId) {
                                Assert-True ($spec.Prompt.Contains($Corrections) -and $spec.Prompt.Contains($PreviousOpen[0].SourceIds[0])) 'A fresh returning reviewer did not receive corrections and earlier issues.'
                            }
                        } else {
                            Assert-True ($spec.SessionId -eq [guid]::Empty -or $spec.Id -in $retryStep) "review_$side should start fresh."
                        }
                        $fixtureSessions[$side] = $sessionId
                        $finding = $outputs.review_a.findings[0].Clone()
                        $finding.id = 'F1'
                        if ($side -eq 'c') { $finding.priority = 'P1' }
                        @{ findings = @($finding); assessments = @() }
                    }
                    'cross_check' {
                        Assert-True ($spec.SessionId -eq $fixtureSessions[$side]) "$($spec.Id) resumed another reviewer's session."
                        Assert-True ($side -cnotin $fixtureReviewAbsent) "An absent reviewer started $($spec.Id)."
                        $others = @($fixtureLetters | Where-Object { $_ -cne $side -and $_ -cnotin $fixtureReviewAbsent })
                        $absentText = if ($fixtureReviewAbsent) { $fixtureReviewAbsent -join ', ' } else { 'none' }
                        Assert-True ($spec.Prompt.Contains("Reviewers absent at review: $absentText.")) "$($spec.Id) omitted the absent reviewers."
                        $peerFindings = ($spec.Prompt -split 'Peer findings \(JSON\):\s*', 2)[1] | ConvertFrom-Json
                        $expectedIds = @($others | ForEach-Object { "$_/F1" })
                        Assert-True (($peerFindings.id -join ',') -ceq ($expectedIds -join ',')) "$($spec.Id) received incorrect peer IDs."
                        Assert-True (!($peerFindings | Where-Object { $_.PSObject.Properties.Name -ccontains 'priority' })) "$($spec.Id) received a finder's priority."
                        Assert-True ($spec.Prompt -cnotmatch 'unassigned') "$($spec.Id) mentions unassigned."
                        if ($fixtureScenario -eq 'missing' -and $side -eq 'c') { return }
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
                        $reviewed = @($fixtureLetters | Where-Object { $_ -cnotin $fixtureReviewAbsent })
                        $required = @($reviewed | ForEach-Object { "$_/F1" }) + @($PreviousOpen | ForEach-Object SourceIds)
                        Assert-True (($round.RequiredSourceIds -join ',') -ceq ($required -join ',')) 'Triage received incorrect required source IDs.'
                        foreach ($letter in $fixtureLetters) {
                            Assert-True (($round.PSObject.Properties.Name -ccontains "review_$letter") -eq ($letter -cin $reviewed) -and
                                ($round.PSObject.Properties.Name -ccontains "cross_check_$letter") -eq
                                ($letter -cin $reviewed -and $letter -cnotin $fixtureCheckAbsent)) "Triage received the wrong steps for $letter."
                        }
                        $absentSteps = @(foreach ($letter in $fixtureLetters) {
                            if ($letter -cin $fixtureReviewAbsent) { "review_$letter" }
                            if ($letter -cin $fixtureCheckAbsent) { "cross_check_$letter" }
                        })
                        Assert-True (($round.AbsentReviewers.Step -join ',') -ceq ($absentSteps -join ',')) 'Triage received the wrong absences.'
                        if ($fixtureScenario -in 'missing', 'invalid', 'fallback') { return }
                        @{
                            issues = @(foreach ($letter in $fixtureLetters) {
                                $issue = $merged.Clone()
                                $issue.Key = $letter
                                $issue.SourceIds = @(if ($letter -cin $reviewed) { "$letter/F1" })
                                $earlierIds = @($PreviousOpen | ForEach-Object SourceIds | Where-Object { $_ -clike "*/$letter/F1" })
                                if ($earlierIds.Count) {
                                    $issue.Status = 'still_open'
                                    $issue.SourceIds += $earlierIds
                                }
                                if (!$issue.SourceIds.Count) { continue }
                                $issue
                            })
                        }
                    }
                }
                if ($spec.Id -in $retryStep) {
                    $expectedSession = if ($spec.Id -eq $freshRetry) { [guid]::Empty } else { $stableSessions[$spec.Id] }
                    Assert-True ($spec.SessionId -eq $expectedSession) "$($spec.Id) did not retry with its recorded session."
                }
                $record = @{
                    step = $spec.Id; output = $result; session_id = $sessionId.ToString('D')
                    execution = @{ binding = @{ provider = $spec.Provider; model = @{ requested = $spec.Model }; effort = $spec.Effort } }
                }
                if ($stableSessions) {
                    $record.tokens = @{ input = 100; cacheRead = 50; cacheWrite = 0; output = 40 }
                    $record.cost_usd = 0.02
                    $record.retry_started_session = $spec.RetryStartedSession
                    $record.prior_tokens = $spec.PriorTokens
                    $record.prior_cost_usd = $spec.PriorCostUsd
                    if ($spec.SessionId -ne [guid]::Empty) { $record.resume_session_id = $spec.SessionId.ToString('D') }
                }
                if ($phase -eq 'triage') { $record.previous_open_source_ids = $spec.PreviousOpenSourceIds }
                Write-ReviewRunRecord $Run 'node_complete' $record
                @{ Result = $result; SessionId = $sessionId }
            }
        }
        $definitions = $ast.FindAll({
            $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $args[0].Name -cin 'Resolve-ReviewExecutable', 'Start-ReviewStep', 'Receive-ReviewStep'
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
        $fixtureFailures = @{}
        $fixtureReviewAbsent = @()
        $fixtureCheckAbsent = @()
        $promptFailures = @{
            review_setup = @{ Step = 'review_a'; Model = 'fixture-a'; Completed = 0 }
            cross_check_setup = @{ Step = 'cross_check_a'; Model = 'fixture-a'; Completed = 3 }
            implement_rules_missing = @{ Step = 'implement'; Model = 'fixture-implementer'; Completed = 0; Entry = 'ImplementRules' }
            review_missing = @{ Step = 'review_a'; Model = 'fixture-a'; Completed = 1; Entry = 'Review' }
            review_continuation_blank = @{ Step = 'review_a'; Model = 'fixture-a'; Completed = 1; Entry = 'ReviewContinuation' }
            cross_check_missing = @{ Step = 'cross_check_a'; Model = 'fixture-a'; Completed = 3; Entry = 'CrossCheck' }
        }
        foreach ($fixtureScenario in 'plain', 'fallback', 'missing', 'invalid', 'triage_missing',
            'review_setup', 'cross_check_setup', 'implement_rules_missing', 'review_missing', 'review_continuation_blank', 'cross_check_missing',
            'continue', 'two', 'gap', 'one', 'uppercase', 'suffix') {
            $mode = if ($fixtureScenario -in 'plain', 'implement_rules_missing') { 'implement' }
                elseif ($fixtureScenario -in 'continue', 'review_missing', 'review_continuation_blank') { 'continue' }
                else { 'review' }
            $options = @{}
            switch ($fixtureScenario) {
                'continue' {
                    $models.aliases.Remove('@reviewer-c')
                    $models.aliases['@reviewer-a'].model = 'changed-after-source-run'
                }
                { $mode -eq 'continue' } {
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
            $promptFailure = $promptFailures[$fixtureScenario]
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
                if ($promptFailure) {
                    Assert-True ($null -ne $failure) "The prompt did not fail for $fixtureScenario."
                    Write-ReviewRunFailure $run $fixtureLaunch $failure.Exception.Message $failure.Exception.Data['ReviewFailure']
                } elseif ($failure) { throw $failure }
            } finally {
                $lease.Dispose()
            }
            if ($promptFailure) {
                $line = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
                $report = Assert-Event $run $line 'failed'
                $terminal = $line | ConvertFrom-Json
                Assert-True ($terminal.Reason.Class -eq 'setup' -and $terminal.Reason.Step -eq $promptFailure.Step -and
                    $terminal.Reason.Provider -eq 'codex' -and $terminal.Reason.Model -eq $promptFailure.Model -and
                    $terminal.Recoverable -eq 'fresh' -and $report.Steps.Count -eq $promptFailure.Completed -and
                    $report.Problems -clike "$($promptFailure.Step): setup: *") "The prompt setup failure lost its step or evidence for $fixtureScenario."
                if ($promptFailure.Entry) {
                    Assert-True ($terminal.Reason.Message.Contains("'$($promptFailure.Entry)'")) 'The setup message omitted the missing prompt entry.'
                }
                continue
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
                'triage_missing' {
                    $line = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
                    $triageReport = Assert-Event $run $line 'findings_ready'
                    Assert-True ($triageReport.Problems -contains "triage: setup: FeatureReviewPrompts.psd1 requires a nonblank 'Triage' entry.") 'A missing triage prompt should report a setup problem.'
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

        $sourceRepository = $workspace
        $workspace = Join-Path $fixtureRoot "O'Brien review workspace"
        git init --quiet $workspace
        if ($LASTEXITCODE) { throw 'Could not initialize the pause fixture workspace.' }
        $workspace = git -C $workspace rev-parse --show-toplevel
        if ($LASTEXITCODE) { throw 'Could not resolve the pause fixture workspace.' }
        $workspace = (Get-Item -LiteralPath $workspace).FullName
        $pendingFile = Join-Path $workspace 'pending-é.txt'
        [IO.File]::WriteAllText($pendingFile, 'Before')
        $submodulePath = Join-Path $workspace 'sub module'
        git clone --quiet --local --shared $sourceRepository $submodulePath
        if ($LASTEXITCODE) { throw 'Could not clone the submodule fixture.' }
        $submoduleHead = git -C $submodulePath rev-parse HEAD
        if ($LASTEXITCODE) { throw 'Could not read the submodule fixture HEAD.' }
        git -C $workspace update-index --add --cacheinfo "160000,$submoduleHead,sub module"
        if ($LASTEXITCODE) { throw 'Could not stage the submodule fixture.' }
        # Seed HEAD in the temporary repo so the gitlink can be removed from its index.
        $fixtureTree = git -C $workspace write-tree
        if ($LASTEXITCODE) { throw 'Could not write the submodule fixture tree.' }
        $fixtureHead = git -C $workspace -c 'user.name=Feature Review Fixture' -c 'user.email=fixture@example.invalid' `
            -c commit.gpgsign=false commit-tree $fixtureTree -m 'Submodule fixture base'
        if ($LASTEXITCODE) { throw 'Could not create the submodule fixture base.' }
        git -C $workspace update-ref --no-deref HEAD $fixtureHead
        if ($LASTEXITCODE) { throw 'Could not set the submodule fixture base.' }
        $submoduleFile = Join-Path $submodulePath 'README.md'
        [IO.File]::AppendAllText($submoduleFile, "`nFirst pending edit.`n")

        $plastic = Join-Path $fixtureRoot 'plastic'
        [void][IO.Directory]::CreateDirectory((Join-Path $plastic '.plastic'))
        $plasticFile = Join-Path $plastic 'pending.txt'
        [IO.File]::WriteAllText($plasticFile, 'Pending content.')
        & {
            function Invoke-ReviewWorkspaceCommand($Workspace, $Command, $Arguments) {
                if ($Arguments -contains '--header') { return "STATUS $loadedChangeset $repository localhost:8084" }
                $moved = '<Change><Type>MV</Type><Path>moved.txt</Path><OldPath>old.txt</OldPath></Change>'
                $edited = "<Change><Type>CH</Type><Path>pending.txt</Path><PrintableLastModified>$age</PrintableLastModified></Change>"
                "<StatusOutput><Changes>$($editedFirst ? ($edited + $moved) : ($moved + $edited))</Changes></StatusOutput>"
            }
            $loadedChangeset = 23
            $repository = 'fixture'
            $editedFirst = $true
            $age = '3 minutes ago'
            $fingerprint = Get-ReviewWorkspaceFingerprint $plastic
            $editedFirst = $false
            $age = '2 days ago'
            Assert-True ((Get-ReviewWorkspaceFingerprint $plastic) -ceq $fingerprint) 'Plastic status age or order changed the fingerprint.'
            $loadedChangeset = 24
            Assert-True ((Get-ReviewWorkspaceFingerprint $plastic) -cne $fingerprint) 'Moving the loaded Plastic changeset did not change the fingerprint.'
            $loadedChangeset = 23
            $repository = 'another-repo'
            Assert-True ((Get-ReviewWorkspaceFingerprint $plastic) -cne $fingerprint) 'Changing the Plastic repository did not change the fingerprint.'
            $repository = 'fixture'
            [IO.File]::WriteAllText($plasticFile, 'Updated content.')
            Assert-True ((Get-ReviewWorkspaceFingerprint $plastic) -cne $fingerprint) 'Plastic pending contents did not change the fingerprint.'
        }
        $suspend = Join-Path $PSScriptRoot 'Suspend-ReviewRun.ps1'
        $unknownRun = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        try {
            & $suspend -RunId $unknownRun.RunId -EvidenceRoot $evidence
            throw 'Suspend accepted an unknown run.'
        } catch {
            Assert-True ($_.Exception.Message -like 'Run directory does not exist.*') 'Suspend returned the wrong error for an unknown run.'
        }

        $fixtureLetters = @('a', 'b', 'c')
        $models.aliases.Remove('@reviewer-x1')
        $models.aliases['@reviewer-b'] = @{ provider = 'claude'; model = 'fixture-b'; effort = 'high' }
        $models.aliases['@reviewer-c'] = @{ provider = 'agy'; model = 'fixture-c'; effort = 'low' }
        $modelJson = ConvertTo-Json $models -Depth 6
        Set-Content -LiteralPath $modelPath -Value $modelJson
        $steps = @('implement', 'review_a', 'review_b', 'review_c', 'cross_check_a', 'cross_check_b', 'cross_check_c', 'triage')
        $stableSessions = @{}
        foreach ($step in $steps) { $stableSessions[$step] = [guid]::NewGuid() }
        foreach ($letter in $fixtureLetters) { $stableSessions["cross_check_$letter"] = $stableSessions["review_$letter"] }
        $fixtureScenario = 'baseline'
        $baseRun = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $launchArgs = @{ Workspace = $workspace; EvidenceRoot = $evidence }
        & $fixtureLauncher @launchArgs -Feature 'Fixture' -RunId $baseRun.RunId
        $verificationProbe = @{ Ran = $false }
        $baseEvent = & {
            $syncTranscript = ${function:Sync-ReviewRunTranscript}
            function Sync-ReviewRunTranscript($Run) {
                $verificationProbe.Ran = $true
                Assert-True (![IO.File]::Exists($Run.Terminal)) 'The terminal verification fixture ran after publication.'
                $request = & $suspend -RunId $Run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                Assert-True ($request.Result -eq 'ended' -and ![IO.File]::Exists($Run.PauseRequest)) 'Suspend requested a pause during terminal verification.'
                & $syncTranscript $Run
            }
            Get-ReviewTerminalEvent $baseRun
        }
        Assert-True $verificationProbe.Ran 'The fixture did not send a request during terminal verification.'
        $baseline = Assert-Event $baseRun $baseEvent 'findings_ready'
        $claudeRun = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $models.aliases['@implementer'].provider = 'claude'
        Set-Content -LiteralPath $modelPath -Value (ConvertTo-Json $models -Depth 6)
        & $fixtureLauncher @launchArgs -Feature 'Fixture' -RunId $claudeRun.RunId
        $models.aliases['@implementer'].provider = 'codex'
        Set-Content -LiteralPath $modelPath -Value $modelJson
        Push-Location -LiteralPath $fixtureRoot
        try {
            $codex = & $getReport -Transcript $baseRun.Transcript -Workspace $workspace | ConvertFrom-Json
            $claude = & $getReport -Transcript $claudeRun.Transcript -Workspace $workspace | ConvertFrom-Json
            $quotedWorkspace = if ($IsWindows) { "'" + $workspace.Replace("'", "''") + "'" }
                else { "'" + $workspace.Replace("'", "'\''") + "'" }
            $claudeDirectory = if ($IsWindows) { "Set-Location -LiteralPath $quotedWorkspace;" } else { "cd $quotedWorkspace &&" }
            Assert-True ($codex.Implementer.Provider -eq 'codex' -and
                $codex.Implementer.ResumeCommand.Contains("-C $quotedWorkspace")) 'The Codex report command lost its workspace.'
            Assert-True ($claude.Implementer.Provider -eq 'claude' -and
                $claude.Implementer.ResumeCommand.StartsWith($claudeDirectory)) 'The Claude report command lost its workspace.'
        } finally {
            Pop-Location
        }
        $cases = @(
            @{ Pause = 'implement'; Next = 'reviews'; Completed = 1 }
            @{ Pause = 'review_a'; Next = 'cross_checks'; Completed = 4; Change = $true }
            @{ Pause = 'review_a'; Next = 'cross_checks'; Completed = 4; SubmoduleChange = $true }
            @{ Pause = 'review_a'; Next = 'cross_checks'; Completed = 4; SubmoduleChange = $true; RemoveGitlink = $true }
            @{ Pause = 'triage'; Completed = 8 }
            @{ Limit = 'implement'; Next = 'implement'; Completed = 0; ResumeSetup = $true }
            @{ Limit = 'implement'; Next = 'implement'; Completed = 0; Fresh = $true }
            @{ Limit = 'review_c'; ExtraLimit = 'review_b'; Next = 'reviews'; Completed = 2; ResumeSetup = $true }
            @{ Limit = 'cross_check_c'; ExtraLimit = 'cross_check_b'; Next = 'cross_checks'; Completed = 5 }
            @{ Limit = 'triage'; Next = 'triage'; Completed = 7 }
        )
        foreach ($case in $cases) {
            if ($case.RemoveGitlink) {
                git -C $workspace rm --quiet --cached -- 'sub module'
                if ($LASTEXITCODE) { throw 'Could not stage removal of the submodule gitlink.' }
                Assert-True ([IO.File]::Exists($submoduleFile)) 'The removed gitlink fixture lost its checkout.'
            }
            $pauseAt = $case.Pause
            $retryStep = $null
            $freshRetry = if ($case.Fresh) { $case.Limit }
            if ($case.Limit) { $fixtureFailures[$case.Limit] = 'usage_limit' }
            if ($case.ExtraLimit) { $fixtureFailures[$case.ExtraLimit] = 'usage_limit' }
            $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
            & $fixtureLauncher @launchArgs -Feature 'Fixture' -RunId $run.RunId
            $ended = & $suspend -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
            Assert-True ($ended.Result -eq 'ended' -and !(Test-Path -LiteralPath $run.Terminal) -and
                [IO.File]::Exists($run.PauseRequest) -eq [bool]$case.Pause) 'Suspend changed an ended run.'
            $line = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
            if (!$case.Next) {
                $null = Assert-Event $run $line 'findings_ready'
                continue
            }
            $pausedReport = Assert-Event $run $line 'paused'
            $event = $line | ConvertFrom-Json
            $status = & $getStatus -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
            Assert-True (!$pausedReport.Completed -and $pausedReport.Steps.Count -eq $case.Completed -and
                $event.NextPhase -eq $case.Next -and $event.Recoverable -eq 'resume' -and $event.NextAction.Contains('-ResumeFrom') -and
                $status.State -eq 'terminal' -and $status.Event.Type -eq 'paused' -and
                @($status.Steps | Where-Object State -eq 'start').Count -eq 0) "The $($case.Next) pause lost steps or terminal details."
            if ($case.Limit) {
                Assert-True ($event.Reason.Class -eq 'usage_limit' -and $event.Reason.Step -eq $case.Limit -and
                    $event.Reason.Provider -and $event.Reason.Model -and $event.Reason.LimitWindow -eq 'five_hour' -and
                    $event.Reason.ResetsAt -and $event.NextAction.Contains('2026-12-05')) 'The usage pause lost its provider or reset.'
            } else {
                Assert-True ($event.Reason.Class -eq 'user_pause') 'The terminal event lost the user pause reason.'
            }
            $paused = Get-ReviewResume $run.Transcript $workspace
            Assert-True ($paused.Pause.workspace_fingerprint -match '^[0-9A-F]{64}$') 'The pause did not save its fingerprint.'
            $pending = @($steps | Where-Object { !$paused.Completed.ContainsKey($_) })
            if ($case.Change) { [IO.File]::WriteAllText($pendingFile, 'Edited') }
            if ($case.SubmoduleChange) {
                $statusBefore = git -C $workspace status --porcelain=v1 -uall | Out-String
                [IO.File]::AppendAllText($submoduleFile, "Another pending edit.`n")
                $statusAfter = git -C $workspace status --porcelain=v1 -uall | Out-String
                Assert-True ($statusBefore -ceq $statusAfter) 'The submodule fixture changed the parent status.'
            }
            $pauseAt = $null
            $retryStep = @($case.Limit, $case.ExtraLimit)
            $fixtureFailures.Clear()
            if ($case.ResumeSetup) {
                $fixtureScenario = 'resume_setup'
                $failedResume = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
                try {
                    & $fixtureLauncher @launchArgs -ResumeFrom $run.Transcript -RunId $failedResume.RunId
                    throw 'The resume setup failure did not stop the launcher.'
                } catch {
                    Assert-True ($_.Exception.Message -eq 'Fixture resume setup failed.') 'Resume failed for the wrong reason.'
                } finally {
                    $fixtureScenario = 'baseline'
                }
                $failedReport = Assert-Event $failedResume (& $watch -RunId $failedResume.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'failed'
                Assert-True ($failedReport.Problems -ccontains 'launcher: setup: Fixture resume setup failed.' -and
                    $failedReport.Steps.Count -eq $case.Completed) 'The resume report lost the setup failure or recorded steps that did not run.'
                foreach ($limitedStep in $retryStep | Where-Object { $_ }) {
                    Assert-True ($failedReport.Problems -ccontains "${limitedStep}: usage_limit: Fixture provider failure.") "A setup failure hid the inherited usage limit for $limitedStep."
                }
                if ($case.Next -eq 'reviews') {
                    Assert-True (($failedReport.Reviewers.Status -join ',') -ceq 'active,active,active' -and
                        'review_b' -cin $failedReport.MissingReviewOutputs -and 'review_c' -cin $failedReport.MissingReviewOutputs) 'The setup failure left stale reviewer absences.'
                }
            }
            # Resume must not need the fresh-run alias configuration.
            Remove-Item -LiteralPath $modelPath
            $resumed = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
            $literal = if ($IsWindows) { "'(?:[^']|'')*'" } else { "'[^']*'(?:\\''[^']*')*" }
            $action = [regex]::Match($event.NextAction, "-ResumeFrom (?<transcript>$literal) -Workspace (?<workspace>$literal)(?=[ .])")
            Assert-True ($action.Success) 'The paused event did not quote both paths for the shell.'
            $transcriptLiteral = $action.Groups['transcript'].Value
            $workspaceLiteral = $action.Groups['workspace'].Value
            $paths = if ($IsWindows) {
                $transcriptLiteral.Substring(1, $transcriptLiteral.Length - 2).Replace("''", "'")
                $workspaceLiteral.Substring(1, $workspaceLiteral.Length - 2).Replace("''", "'")
            } else {
                sh -c "printf '%s\n' $transcriptLiteral $workspaceLiteral"
                if ($LASTEXITCODE) { throw 'The shell could not read the paused event paths.' }
            }
            Assert-True ($paths.Count -eq 2 -and $paths[0] -ceq $run.Transcript -and
                $paths[1] -ceq $workspace) 'The paused event changed the transcript or workspace path.'
            Push-Location -LiteralPath $fixtureRoot
            try {
                & $fixtureLauncher -Workspace $paths[1] -ResumeFrom $paths[0] -EvidenceRoot $evidence -RunId $resumed.RunId
            } finally {
                Pop-Location
            }
            Set-Content -LiteralPath $modelPath -Value $modelJson
            $resumedLog = Read-ReviewTranscript $resumed.Transcript $workspace
            $started = @($resumedLog.Events | Where-Object type -eq 'node_start' | ForEach-Object step)
            Assert-True (($started -join ',') -ceq ($pending -join ',') -and $resumedLog.Start.resume_from -ceq $run.Transcript) 'Resume started the wrong steps or lost the link.'
            $report = Assert-Event $resumed (& $watch -RunId $resumed.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
            foreach ($field in 'Findings', 'Resolved', 'Implementer', 'Steps', 'Tokens', 'RecordedUsd', 'EstimatedUsd') {
                $actual = ConvertTo-Json -InputObject $report.$field -Depth 15 -Compress
                $expectedReport = ConvertTo-Json -InputObject $baseline.$field -Depth 15 -Compress
                Assert-True ($actual -ceq $expectedReport) "Resume differed from the uninterrupted report for $field ($($case.Next))."
            }
            if ($case.Change) {
                Assert-True (@($report.Problems -clike "Workspace changed since run $($run.RunId) paused.*").Count -eq 1) 'Resume did not detect changed contents in the untracked file with a non-ASCII path.'
                $originalRun = $resumed
                $originalRoundId = $run.RunId
            } elseif ($case.SubmoduleChange) {
                Assert-True (@($report.Problems -clike "Workspace changed since run $($run.RunId) paused.*").Count -eq 1) 'Resume missed a second edit in an already-dirty submodule.'
            } else {
                Assert-True (($report.Problems -join ',') -ceq ($baseline.Problems -join ',')) 'Resume added unexpected report problems.'
            }
            if ($case.Next -eq 'cross_checks' -and $case.ExtraLimit) {
                $statusProbe = @{ Step = 'cross_check_b' }
                $fixtureFailures.cross_check_b = 'provider_error'
                $failedRetry = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
                try {
                    & $fixtureLauncher @launchArgs -ResumeFrom $run.Transcript -RunId $failedRetry.RunId
                    throw 'The resumed cross-check did not fail.'
                } catch {
                    Assert-True ($_.Exception.Data['ReviewFailure'].reason -eq 'provider_error') 'The retry failed for the wrong reason.'
                }
                $failedReport = Assert-Event $failedRetry (& $watch -RunId $failedRetry.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'failed'
                Assert-True ($statusProbe.Result.State -eq 'running' -and
                    ($statusProbe.Result.Reviewers.Status -join ',') -ceq 'active,active,active') 'Status kept the paused phase absences during a retry.'
                Assert-True (($failedReport.Reviewers.Status -join ',') -ceq 'active,active,active' -and
                    ($failedReport.MissingReviewOutputs -join ',') -ceq 'cross_check_b' -and
                    ($failedReport.Problems -join ',') -ceq 'cross_check_b: usage_limit: Fixture provider failure.,cross_check_b: provider_error: Fixture provider failure.' -and
                    $null -eq $failedReport.Findings[0].Priority -and $failedReport.Findings[0].Outcome -eq 'not_fixed' -and
                    $failedReport.Findings[0].Assessments[0].Verdict -eq 'cross_check_unavailable') 'A failed retry retained a stale absence or produced a known priority.'
                $fixtureFailures.Clear()
                $statusProbe = $null

                $unavailablePath = "$($run.Transcript).unavailable"
                Move-Item -LiteralPath $run.Transcript -Destination $unavailablePath
                try {
                    $status = & $getStatus -RunId $resumed.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                    Assert-True ($status.State -eq 'terminal' -and $status.Event.Type -eq 'findings_ready' -and
                        ($status.Steps.Step -join ',') -ceq 'cross_check_b,cross_check_c,triage' -and
                        ($status.Reviewers.Status -join ',') -ceq 'unavailable,active,active' -and
                        $status.Problems[0] -like 'Resume history unavailable.*') 'Missing resume history hid the saved outcome, current steps, or unavailable reviewer state.'
                } finally {
                    Move-Item -LiteralPath $unavailablePath -Destination $run.Transcript
                }
            }
        }

        $pauseAt = $null
        $retryStep = $null
        $originalSessions = (& $getReport -Transcript $originalRun.Transcript -Workspace $workspace -IncludeContinuation |
            ConvertFrom-Json).ReviewerSessions
        $continuation = Get-ReviewContinuation $originalRun.Transcript $workspace
        Assert-True ($continuation.SourceTriage.SessionId -eq $stableSessions.triage -and
            $continuation.PreviousOpen[2].SourceIds[0] -eq "$originalRoundId/c/F1") 'Continue lost the resumed round sources or triage session.'
        $continued = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $pauseAt = 'continue'
        & $fixtureLauncher @launchArgs -ContinueFrom $originalRun.Transcript -Corrections 'Fixture corrections' -Feature 'Fixture' -RunId $continued.RunId
        $pauseAt = 'review_b'
        $firstResume = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ResumeFrom $continued.Transcript -RunId $firstResume.RunId
        $pauseAt = $null
        $lastResume = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ResumeFrom $firstResume.Transcript -RunId $lastResume.RunId
        $report = Assert-Event $lastResume (& $watch -RunId $lastResume.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
        $history = Read-ReviewRoundTranscript $lastResume.Transcript $workspace
        Assert-True ($history.Start.continue_from -eq $originalRun.Transcript -and $history.Start.corrections -eq 'Fixture corrections' -and
            $report.Steps.Count -eq 8 -and $report.Findings[2].Votes.Count -eq 6 -and
            $report.Findings[2].SourceIds[1] -eq "$originalRoundId/c/F1") 'The resumed continue chain lost earlier steps, votes, or source IDs.'

        $fixtureFailures.review_a = 'usage_limit'
        $fixtureFailures.review_b = 'provider_error'
        $statusProbe = @{ Step = 'review_b' }
        $mixed = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        try {
            & $fixtureLauncher @launchArgs -ReviewPending -RunId $mixed.RunId
            throw 'A mixed failure batch finished.'
        } catch {
            Assert-True ($_.Exception.Data['ReviewFailure'].reason -eq 'provider_error') 'A usage limit hid another failure.'
        }
        Assert-True ($statusProbe.Result.State -eq 'running' -and $statusProbe.Result.Reviewers[0].Status -eq 'absent' -and
            $statusProbe.Result.Steps[1].State -eq 'start') 'The dropout was not visible while its peers were still running.'
        $statusProbe = $null
        $null = Assert-Event $mixed (& $watch -RunId $mixed.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'failed'
        $fixtureFailures.Clear()

        $models.aliases.Remove('@reviewer-c')
        $fixtureLetters = @('a', 'b')
        Set-Content -LiteralPath $modelPath -Value (ConvertTo-Json $models -Depth 6)
        $twoRun = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ReviewPending -RunId $twoRun.RunId
        $two = Assert-Event $twoRun (& $watch -RunId $twoRun.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
        Assert-True (($two.Reviewers.Status -join ',') -ceq 'active,active') 'The report omitted active reviewer states.'

        $fixtureFailures.review_b = 'usage_limit'
        $essential = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ReviewPending -RunId $essential.RunId
        $line = & $watch -RunId $essential.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
        $essentialReport = Assert-Event $essential $line 'paused'
        $event = $line | ConvertFrom-Json
        Assert-True ($event.Reason.Step -eq 'review_b' -and $event.NextPhase -eq 'reviews' -and
            $essentialReport.Reviewers[1].Status -eq 'absent' -and ($essentialReport.Steps.Step -join ',') -ceq 'review_a') 'Losing one of two reviewers did not pause before cross-check.'
        $fixtureFailures.Clear()

        $fixtureLetters = @('a', 'b', 'c')
        Set-Content -LiteralPath $modelPath -Value $modelJson
        $fixtureReviewAbsent = @('c')
        $fixtureFailures.review_c = 'usage_limit'
        $reviewDrop = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -Feature 'Fixture' -RunId $reviewDrop.RunId
        $dropped = Assert-Event $reviewDrop (& $watch -RunId $reviewDrop.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
        $status = & $getStatus -RunId $reviewDrop.RunId -EvidenceRoot $evidence | ConvertFrom-Json
        $reviewer = $dropped.Reviewers[2]
        Assert-True (!$dropped.MissingReviewOutputs.Count -and $dropped.Findings.Count -eq 2 -and
            $reviewer.Letter -eq 'c' -and $reviewer.Provider -eq 'agy' -and $reviewer.Model -eq 'fixture-c' -and
            $reviewer.Status -eq 'absent' -and $reviewer.Step -eq 'review_c' -and $reviewer.Reason.Class -eq 'usage_limit' -and
            $status.Reviewers[2].Status -eq 'absent' -and $dropped.Problems.Count -eq 1 -and
            $dropped.Problems[0] -cmatch '^Reviewer c absent at review_c .*Reset time 2026-12-05.*Fixture provider failure\.$') 'The report or status lost the absence, reset time, or provider message.'
        for ($i = 0; $i -lt $two.Findings.Count; $i++) {
            $finding = $dropped.Findings[$i]
            Assert-True (@($finding.Votes -ceq 'absent').Count -eq 1 -and
                @($finding.Assessments | Where-Object { $_.Verdict -eq 'absent' -and $_.Reviewer -eq 'cross_check_c' }).Count -eq 1) 'A peer finding lost the absent vote or assessment.'
            $finding.Votes = @($finding.Votes -cne 'absent')
            $finding.Assessments = @($finding.Assessments | Where-Object Verdict -ne 'absent')
            Assert-True ((ConvertTo-Json $finding -Depth 10 -Compress) -ceq
                (ConvertTo-Json $two.Findings[$i] -Depth 10 -Compress)) 'A review dropout changed the equivalent two-reviewer finding.'
        }

        # Use the source binding even if the alias was removed. Then look past an absent round
        # for the reviewer's most recent completed session.
        $models.aliases.Remove('@reviewer-c')
        Set-Content -LiteralPath $modelPath -Value (ConvertTo-Json $models -Depth 6)
        $sourceRun = $reviewDrop
        foreach ($round in 'fresh return', 'absent again', 'cached return') {
            $originalSessions = [pscustomobject](Get-ReviewContinuation $sourceRun.Transcript $workspace).SourceReviewers
            $fixtureFailures.Clear()
            $fixtureReviewAbsent = @()
            if ($round -eq 'absent again') {
                $fixtureFailures.review_c = 'usage_limit'
                $fixtureReviewAbsent = @('c')
            }
            if ($round -eq 'fresh return') {
                Assert-True (!$originalSessions.c.SessionId) 'The returning reviewer used a session from a failed turn.'
            } elseif ($round -eq 'cached return') {
                Assert-True ($originalSessions.c.SessionId -eq $stableSessions.review_c) 'The returning reviewer lost its completed session in the round history.'
            }
            $next = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
            & $fixtureLauncher @launchArgs -ContinueFrom $sourceRun.Transcript -Corrections 'Fixture corrections' -Feature 'Fixture' -RunId $next.RunId
            $report = Assert-Event $next (& $watch -RunId $next.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
            $expectedStatus = if ($fixtureReviewAbsent) { 'absent' } else { 'active' }
            Assert-True ($report.Findings[0].TriageNote -and !$report.MissingReviewOutputs.Count -and $report.Reviewers[2].Status -eq $expectedStatus -and
                @($report.Findings[0].Votes -ceq 'absent').Count -ge 1) "Continue lost current reviewer status or prior votes for $round."
            $sourceRun = $next
        }

        Set-Content -LiteralPath $modelPath -Value $modelJson
        $fixtureCheckAbsent = @('c')
        $fixtureFailures.cross_check_c = 'usage_limit'
        $pauseAt = 'cross_check_a'
        $checkDrop = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -Feature 'Fixture' -RunId $checkDrop.RunId
        $null = Assert-Event $checkDrop (& $watch -RunId $checkDrop.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'paused'
        $pauseAt = $null
        $fixtureFailures.Clear()
        $resumed = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ResumeFrom $checkDrop.Transcript -RunId $resumed.RunId
        $report = Assert-Event $resumed (& $watch -RunId $resumed.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
        $status = & $getStatus -RunId $resumed.RunId -EvidenceRoot $evidence | ConvertFrom-Json
        $continuation = Get-ReviewContinuation $resumed.Transcript $workspace
        Assert-True (!$report.MissingReviewOutputs.Count -and $report.Problems.Count -eq 1 -and
            $report.Reviewers[2].Status -eq 'absent' -and $status.Reviewers[2].Step -eq 'cross_check_c' -and
            ($status.Steps.Step -join ',') -ceq 'triage' -and $continuation.SourceReviewers.c.SessionId -eq $stableSessions.review_c -and
            $report.Findings[0].Votes -ccontains 'absent' -and
            ($report.Findings[2].Votes -join ',') -ceq 'P1,P3,needs_evidence:P2' -and
            $report.Findings[2].Priority -eq 'P2' -and $report.Findings[2].Outcome -eq 'fix_if_evidence_found') 'A cross-check dropout lost its finder vote, peer assessments, or completed review session across resume.'

        $fixtureReviewAbsent = @('c')
        $fixtureCheckAbsent = @()
        $fixtureFailures.review_c = 'usage_limit'
        $fixtureFailures.cross_check_b = 'usage_limit'
        $phasePause = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ReviewPending -RunId $phasePause.RunId
        $line = & $watch -RunId $phasePause.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
        $null = Assert-Event $phasePause $line 'paused'
        Assert-True (($line | ConvertFrom-Json).Reason.Step -eq 'cross_check_b') 'The pause did not identify the limit that dropped the count below two.'
        $fixtureFailures.Clear()
        $retryStep = 'cross_check_b'
        $resumed = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        & $fixtureLauncher @launchArgs -ResumeFrom $phasePause.Transcript -RunId $resumed.RunId
        $report = Assert-Event $resumed (& $watch -RunId $resumed.RunId -EvidenceRoot $evidence -TimeoutSeconds 1) 'findings_ready'
        Assert-True (($report.Reviewers.Status -join ',') -ceq 'active,active,absent' -and
            $report.Problems.Count -eq 1 -and $report.Findings[0].TriageNote) 'Resume did not retry only the usage limit from the paused phase.'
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
    foreach ($quote in [char[]]@(0x27, 0x2018, 0x2019, 0x201A, 0x201B)) {
        $path = "C:\repos\O${quote}Brien"
        $literal = Format-ReviewShellLiteral $path -PowerShell
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($literal, [ref]$tokens, [ref]$parseErrors)
        Assert-True (!$parseErrors.Count -and $tokens.Count -eq 2 -and
            $tokens[0].Kind -eq 'StringLiteral' -and $tokens[0].Value -ceq $path) "The PowerShell path literal did not round-trip for $path."
    }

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
        @{ Votes = 'P1', 'P2', 'absent'; Outcome = 'fix'; Priority = 'P2' }
        @{ Votes = 'P1', 'needs_evidence:P2', 'absent', 'absent'; Outcome = 'fix_if_evidence_found'; Priority = 'P2' }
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
    # needs_evidence with priority none votes dispute and never becomes an evidence check.
    $noneSources = @(
        [pscustomobject]@{
            Id = 'a/A1'
            ExpectedVotes = 2
            Votes = @('P2', 'needs_evidence:P2')
            Assessments = @([pscustomobject]@{ Reviewer = 'cross_check_b'; Verdict = 'needs_evidence'; Priority = 'P2' })
        }
        [pscustomobject]@{
            Id = 'a/A3'
            ExpectedVotes = 2
            Votes = @('P2', 'dispute')
            Assessments = @([pscustomobject]@{ Reviewer = 'cross_check_b'; Verdict = 'needs_evidence'; Priority = 'none' })
        }
    )
    $finding = ConvertTo-ReportFinding @{ Key = 'none_check'; SourceIds = @('a/A1', 'a/A3'); Status = 'new' } $noneSources
    Assert-True ($finding.Outcome -ceq 'fix_if_evidence_found' -and $finding.Priority -ceq 'P2' -and
        $finding.EvidenceChecks.Count -eq 1 -and $finding.EvidenceChecks[0].SourceId -ceq 'a/A1' -and
        $finding.EvidenceChecks[0].Priority -ceq 'P2' -and
        !@($finding.EvidenceChecks | Where-Object Priority -ceq 'none').Count) 'A needs_evidence assessment with priority none became an evidence check.'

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
    Assert-True (!(Test-Json -Json (ConvertTo-Json $conditionalCheck -Depth 10) -Schema $prompts.ReviewSchema -ErrorAction SilentlyContinue)) 'The review schema accepts the legacy unassigned priority.'
    $currentCheck = @{ findings = @(); assessments = @(
        $needsEvidence.Clone() | ForEach-Object { $_.priority = 'P2'; $_ }
        @{ peer_id = 'A2'; verdict = 'disputed'; priority = 'none'; rationale = 'Unreachable'; evidence_to_check = $null; if_found = $null; if_not_found = $null }
    ) }
    Assert-True (Test-Json -Json (ConvertTo-Json $currentCheck -Depth 10) -Schema $prompts.ReviewSchema) 'The review schema rejects an own priority or none.'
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
                    Write-ReviewRunRecord $run 'node_failed' @{ step = 'triage'; reason = 'invalid_output'; message = 'Fixture triage failure.' }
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
            Assert-True ($report.Problems -match 'Missing triage output' -and $report.Problems -contains
                'triage: invalid_output: Fixture triage failure.' -and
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

    # A cross-checker that gives none votes dispute. none on confirmed or needs_evidence is a problem.
    $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch
        Write-ReviewRunRecord $run 'node_complete' @{ step = 'implement'; output = $outputs.implement; session_id = $sessions.a; execution = $bindings.a }
        $noneFindings = @(foreach ($id in 'A1', 'A2', 'A3') {
            $noneFinding = $outputs.review_a.findings[0].Clone()
            $noneFinding.id = $id
            $noneFinding
        })
        $noneChecks = @(
            @{ peer_id = 'A1'; verdict = 'disputed'; priority = 'none'; rationale = 'Unreachable' }
            @{ peer_id = 'A2'; verdict = 'confirmed'; priority = 'none'; rationale = 'Agrees' }
            $needsEvidence.Clone() | ForEach-Object { $_.peer_id = 'A3'; $_.priority = 'none'; $_ }
        )
        $noneOutputs = @{
            review_a = @{ findings = $noneFindings }; review_b = @{ findings = @() }
            cross_check_a = @{ assessments = @() }; cross_check_b = @{ assessments = $noneChecks }
        }
        foreach ($step in 'review_a', 'review_b', 'cross_check_a', 'cross_check_b') {
            $side = $step[-1].ToString()
            Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = $noneOutputs[$step]; session_id = $sessions[$side]; execution = $bindings[$side] }
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }
    $report = & $getReport -Transcript $run.Transcript -Workspace $workspace | ConvertFrom-Json
    $noneProblems = @($report.Problems -clike 'cross_check_b gave priority none*')
    Assert-True ($report.Findings.Count -eq 3 -and
        (@($report.Findings | ForEach-Object { $_.Votes -join ',' }) -join ';') -ceq 'P2,dispute;P2,dispute;P2,dispute' -and
        (@($report.Findings | ForEach-Object Outcome) -join ',') -ceq 'not_fixed,not_fixed,not_fixed' -and
        (@($report.Findings | ForEach-Object { $_.Assessments[0].Priority }) -join ',') -ceq 'none,none,none' -and
        !@($report.Findings | Where-Object { $_.EvidenceChecks }).Count) 'A none priority did not vote dispute.'
    Assert-True ($noneProblems.Count -eq 2 -and $noneProblems[0] -clike '*a/A2*confirmed*' -and
        $noneProblems[1] -clike '*a/A3*needs_evidence*') "A none priority on a confirmed or needs_evidence verdict was not reported. $($report.Problems -join ' ')"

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

    # Codex captured output, run fc8f4b3d, and agy captured output, run a3ced01f.
    $codexLimitOutput = @'
{"type":"error","message":"You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 8:29 PM."}
{"type":"turn.failed","error":{"message":"You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 8:29 PM."}}
'@
    $agySetupOutput = @'
{"event":"result","result":{"conversation_id":"","status":"ERROR","response":"","error":"invalid model selection (--model \"gemini-4-hydrogen-low\" --effort \"high\"): --model gemini-4-hydrogen-low conflicts with --effort=high","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"finished_reason":"error"}}
'@
    $berlin = [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Berlin')
    $codexLimit = Get-ReviewProviderFailure -Provider codex -Model gpt-6.2-sol -Response $codexLimitOutput -ExitCode 1 `
        -FailedAt '2026-12-04T19:21:18Z' -TimeZone $berlin
    Assert-True ($codexLimit.reason -eq 'usage_limit' -and $codexLimit.resets_at -eq '2026-12-04T20:29:00.0000000+01:00' -and
        $codexLimit.message -match 'try again at 8:29 PM') 'Codex usage limit evidence was lost.'
    $earlierLimit = '{"type":"error","message":"You hit your usage limit. Try again at 8:29 PM."}'
    $laterError = '{"type":"error","message":"Connection closed."}'
    foreach ($terminalMessage in 'The turn failed.', 'You hit your usage limit.') {
        $failedTurn = '{"type":"turn.failed","error":{"message":"' + $terminalMessage + '"}}'
        $codexEarlierLimit = Get-ReviewProviderFailure -Provider codex -Model gpt-6.2-sol -ExitCode 1 `
            -Response "$earlierLimit`n$laterError`n$failedTurn" -FailedAt '2026-12-04T19:21:18Z' -TimeZone $berlin
        Assert-True ($codexEarlierLimit.reason -eq 'usage_limit' -and $codexEarlierLimit.resets_at -eq $codexLimit.resets_at -and
            $codexEarlierLimit.message -match 'try again at 8:29 PM') 'Codex lost usage evidence from before turn.failed.'
    }
    $resetOnly = '{"type":"error","message":"Try again at 8:29 PM."}'
    $limitOnly = '{"type":"turn.failed","error":{"message":"You hit your usage limit."}}'
    $codexSplitLimit = Get-ReviewProviderFailure -Provider codex -Model gpt-6.2-sol -ExitCode 1 `
        -Response "$resetOnly`n$limitOnly" -FailedAt '2026-12-04T19:21:18Z' -TimeZone $berlin
    Assert-True ($codexSplitLimit.reason -eq 'usage_limit' -and $codexSplitLimit.resets_at -eq $codexLimit.resets_at) 'Codex lost a reset from a separate error event.'
    $nextDay = Get-CodexUsageReset $codexLimit.message '2026-12-04T20:00:00Z' $berlin
    Assert-True ($nextDay -eq '2026-12-05T20:29:00.0000000+01:00') 'Codex reset time should roll forward to the next day.'
    $unknownReset = Get-ReviewProviderFailure -Provider codex -Model gpt-6.2-sol -ExitCode 1 `
        -Response '{"type":"error","message":"You hit your usage limit. Try again at a later time."}'
    $unknownReset.step = 'review_a'
    $unknownOutcome = Get-ReviewFailureOutcome $unknownReset
    Assert-True (!$unknownOutcome.Reason.Contains('ResetsAt') -and $unknownOutcome.NextAction -match 'try again at a later time') 'An unparseable reset lost its provider wording.'

    $claudeWarning = @'
{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1796340000,"rateLimitType":"five_hour","utilization":0.92,"overageStatus":"rejected","overageDisabledReason":"org_level_disabled","isUsingOverage":false,"surpassedThreshold":0.9,"unifiedWindows":{"five_hour":{"utilization":0.92,"resetsAt":1796340000,"status":"allowed_warning"},"seven_day":{"utilization":0.17,"resetsAt":1796655600,"status":"allowed"}}},"session_id":"<guid>"}
'@
    $warning = Get-ReviewProviderFailure -Provider claude -Model fixture-claude -Response $claudeWarning -ExitCode 1
    Assert-True ($warning.reason -eq 'provider_error') 'An overage rejection alone should stay a warning.'
    $claudeRejection = $claudeWarning -replace '^(.+?"status":)"allowed_warning"', '$1"rejected"'
    $claudeLimit = Get-ReviewProviderFailure -Provider claude -Model fixture-claude -Response $claudeRejection
    $claudeReset = [datetimeoffset]::FromUnixTimeSeconds(1796340000)
    Assert-True ($claudeLimit.reason -eq 'usage_limit' -and $claudeLimit.limit_window -eq 'five_hour' -and
        $claudeLimit.resets_at -eq $claudeReset.ToString('o')) 'Claude reset time or limit window was lost.'
    & {
        $pipelinePath = Join-Path $PSScriptRoot 'Invoke-ReviewPipeline.ps1'
        $pipelineAst = [System.Management.Automation.Language.Parser]::ParseFile($pipelinePath, [ref]$null, [ref]$null)
        $definition = $pipelineAst.Find({
            $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $args[0].Name -eq 'Get-ReviewStepFailure'
        }, $false)
        . ([scriptblock]::Create($definition.Extent.Text))
        $session = [guid]::NewGuid()
        $step = @{
            Spec = @{ Provider = 'claude'; Model = 'fixture-claude'; SessionId = [guid]::Empty }
            Process = @{ ExitCode = 1; ExitTime = [datetime]::Now }
            StdoutPath = Join-Path $evidence 'claude-limit.stdout'
            StderrPath = Join-Path $evidence 'claude-limit.stderr'
        }
        [IO.File]::WriteAllText($step.StdoutPath, $claudeRejection.Replace('<guid>', $session.ToString('D')))
        [IO.File]::WriteAllText($step.StderrPath, '')
        $failure = Get-ReviewStepFailure $step 'Fixture provider failure.'
        Assert-True ($failure.reason -eq 'usage_limit' -and $failure.session_id -eq $session.ToString('D')) 'A Claude rejection without a system or result event lost its session.'
    }
    $weeklyRejection = '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"seven_day"}}'
    $claudeLatest = Get-ReviewProviderFailure -Provider claude -Model fixture-claude -Response "$claudeRejection`n$weeklyRejection"
    Assert-True ($claudeLatest.reason -eq 'usage_limit' -and $claudeLatest.limit_window -eq 'seven_day' -and
        !$claudeLatest.ContainsKey('resets_at')) 'The weekly limit retained the earlier five-hour reset time.'
    $claudeText = Get-ReviewProviderFailure -Provider claude -Model fixture-claude `
        -Response '{"type":"result","is_error":true,"subtype":"error_during_execution","errors":["You have hit your limit"]}'
    Assert-True ($claudeText.reason -eq 'usage_limit') 'The Claude error result did not classify as a usage limit.'
    $claude429 = Get-ReviewProviderFailure -Provider claude -Model fixture-claude -ExitCode 1 `
        -Response '{"type":"result","is_error":true,"subtype":"error_during_execution","errors":["429: This request would exceed the rate limit for your organization."]}'
    Assert-True ($claude429.reason -eq 'provider_error' -and $claude429.message -match '^429:') 'A Claude API 429 should be retryable.'
    $claudeInvalid = Get-ReviewProviderFailure -Provider claude -Model fixture-claude -ExitCode 1 `
        -Response '{"type":"result","is_error":true,"subtype":"error_max_structured_output_retries","errors":["Structured output failed schema validation."]}'
    Assert-True ($claudeInvalid.reason -eq 'invalid_output' -and
        $claudeInvalid.message -eq 'Structured output failed schema validation.') 'Claude structured-output retries lost the schema failure.'
    $claudeCompleted = Get-ReviewProviderFailure -Provider claude -Model fixture-claude -Response $lastLine `
        -Stderr 'Warning: usage limit approaching.' -FallbackMessage 'Fixture output failed schema validation.'
    Assert-True ($claudeCompleted.reason -eq 'invalid_output') 'A Claude stderr warning masked invalid output.'
    $claudeCompletedWithRejection = Get-ReviewProviderFailure -Provider claude -Model fixture-claude `
        -Response "$lastLine`n$claudeRejection" -FallbackMessage 'Fixture output failed schema validation.'
    Assert-True ($claudeCompletedWithRejection.reason -eq 'usage_limit') 'A completed result hid a structured Claude rejection.'

    $agyLimit = Get-ReviewProviderFailure -Provider agy -Model fixture-agy -ExitCode 1 `
        -Response '{"event":"result","result":{"status":"ERROR","message":"RESOURCE_EXHAUSTED: quota exceeded."}}'
    Assert-True ($agyLimit.reason -eq 'usage_limit' -and !$agyLimit.resets_at -and
        $agyLimit.message -match 'quota exceeded') 'agy quota text did not classify as a usage limit.'
    $agySetup = Get-ReviewProviderFailure -Provider agy -Model gemini-4-hydrogen-low -Response $agySetupOutput -ExitCode 1
    Assert-True ($agySetup.reason -eq 'setup' -and $agySetup.message -match 'conflicts with --effort=high') 'agy rejected configuration did not classify as setup.'
    foreach ($diagnostic in 'unknown variant "hig" in model_reasoning_effort', 'Error loading config.toml: expected a string') {
        $codexSetup = Get-ReviewProviderFailure -Provider codex -Model fixture-codex -ExitCode 1 -Stderr $diagnostic
        Assert-True ($codexSetup.reason -eq 'setup' -and $codexSetup.message -eq $diagnostic) 'A Codex config-load error should be a setup failure.'
    }
    $reconnect = '{"type":"error","message":"Reconnecting... 1/5"}'
    $failedTurn = '{"type":"turn.failed","error":{"message":"Fixture provider failure."}}'
    $providerError = Get-ReviewProviderFailure -Provider codex -Model fixture-codex -ExitCode 1 -Response "$reconnect`n$failedTurn"
    $lastError = '{"type":"error","message":"Final provider error."}'
    $codexNoTurn = Get-ReviewProviderFailure -Provider codex -Model fixture-codex -ExitCode 1 -Response "$reconnect`n$lastError"
    Assert-True ($codexNoTurn.reason -eq 'provider_error' -and $codexNoTurn.message -eq 'Final provider error.') 'Codex should report the last error when no turn ended.'
    $completedTurn = '{"type":"turn.completed","usage":{}}'
    $invalidOutput = Get-ReviewProviderFailure -Provider codex -Model fixture-codex `
        -Response "$reconnect`n$completedTurn" -Stderr 'Warning: usage limit approaching.' `
        -FallbackMessage 'Fixture output failed schema validation.'
    $invalidJson = Get-ReviewProviderFailure -Provider codex -Model fixture-codex `
        -Response '{"type":' -FallbackMessage 'Fixture JSON parse failure.'
    $stderrError = Get-ReviewProviderFailure -Provider codex -Model fixture-codex -ExitCode 1 -Stderr 'Fixture CLI crash.'
    Assert-True ($providerError.reason -eq 'provider_error' -and $providerError.message -eq 'Fixture provider failure.' -and
        $stderrError.reason -eq 'provider_error' -and $stderrError.message -eq 'Fixture CLI crash.' -and
        $invalidOutput.reason -eq 'invalid_output' -and $invalidJson.reason -eq 'invalid_output') 'Provider failure or invalid output was misclassified.'

    foreach ($scenario in 'usage', 'mixed', 'failed', 'early', 'incomplete', 'blocked', 'interrupted_before_start', 'interrupted_after_dropout') {
        $run = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $lease = Start-ReviewRun $run $launch
        try {
            if ($scenario -notin 'early', 'interrupted_before_start', 'interrupted_after_dropout') { Write-ReviewRunStart $run $launch }
            switch ($scenario) {
                { $_ -in 'usage', 'mixed' } {
                    $completedSession = [guid]::NewGuid().ToString()
                    Write-ReviewRunRecord $run 'node_complete' @{
                        step = 'review_b'; session_id = $completedSession; output = @{ findings = @(); assessments = @() }
                        execution = @{ binding = @{ provider = 'codex'; model = @{ requested = 'fixture-codex' } } }
                        tokens = @{ input = 10; cacheRead = 0; output = 7 }
                    }
                    $codexLimit.step = 'review_a'
                    $claudeLimit.step = 'review_c'
                    $invalidOutput.step = 'review_d'
                    $failures = @($invalidOutput, $claudeLimit, $codexLimit)
                    if ($scenario -eq 'mixed') {
                        $agySetup.step = 'review_e'
                        $failures += $agySetup
                    }
                    foreach ($failure in $failures) { Write-ReviewRunRecord $run 'node_failed' $failure }
                    $selected = Select-ReviewStepFailure $failures
                    Write-ReviewRunFailure $run $launch $selected.message $selected
                }
                'failed' {
                    $providerError.step = 'review_a'
                    Write-ReviewRunRecord $run 'node_failed' $providerError
                    Write-ReviewRunFailure $run $launch $providerError.message $providerError
                }
                'early' { Write-ReviewRunFailure $run $launch 'Fixture setup failure.' }
                'interrupted_after_dropout' {
                    $limit = @{ step = 'review_c'; reason = 'usage_limit'; message = 'Try again after the usage window resets.' }
                    Write-ReviewRunStart $run $launch '' @('a', 'b', 'c')
                    Write-ReviewRunRecord $run 'node_start' @{ step = 'review_c' }
                    Write-ReviewRunRecord $run 'reviewer_absent' ($limit + @{ letter = 'c' }) -Durable
                    Write-ReviewRunRecord $run 'node_start' @{ step = 'cross_check_a' }
                }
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
        $terminal = $eventLine | ConvertFrom-Json
        switch ($scenario) {
            { $_ -in 'usage', 'mixed' } {
                Assert-True (!$report.Completed -and $report.Problems.Count -eq $failures.Count -and
                    $report.Steps[0].SessionId -eq $completedSession -and $null -ne $report.Steps[0].Output.findings -and
                    $report.Steps[0].Tokens.Output -eq 7) 'The failed run lost completed step evidence or failure details.'
                if ($scenario -eq 'usage') {
                    $localReset = $claudeReset.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
                    Assert-True ($terminal.Reason.Class -eq 'usage_limit' -and $terminal.Reason.Step -eq 'review_c' -and
                        $terminal.Reason.Provider -eq 'claude' -and $terminal.Reason.Model -eq 'fixture-claude' -and
                        $terminal.Reason.LimitWindow -eq 'five_hour' -and [datetimeoffset]$terminal.Reason.ResetsAt -eq $claudeReset -and
                        $terminal.Recoverable -eq 'resume' -and $terminal.NextAction.Contains($localReset)) 'The terminal event lost the first usage limit or reset.'
                } else {
                    Assert-True ($terminal.Recoverable -eq 'fresh' -and $terminal.Reason.Class -eq 'setup' -and
                        $terminal.Reason.Step -eq 'review_e') 'Setup should take precedence over a usage limit.'
                }
                $status = & $getStatus -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
                $failedStep = $status.Steps | Where-Object Step -eq 'review_d'
                Assert-True ($failedStep.Reason.Class -eq 'invalid_output' -and $failedStep.Reason.Message -eq $invalidOutput.message) 'Status lost the failed step reason.'
            }
            'failed' { Assert-True (!$report.Completed -and $report.Problems -contains 'review_a: provider_error: Fixture provider failure.' -and
                    $terminal.Recoverable -eq 'retry') 'The failed step evidence is missing.' }
            'early' { Assert-True (!$report.Completed -and $report.Problems -match 'Fixture setup failure' -and
                    $terminal.Reason.Class -eq 'setup' -and $terminal.Recoverable -eq 'fresh') 'The early failure evidence is missing.' }
            'incomplete' { Assert-True ($report.Completed -and $report.MissingReviewOutputs.Count -eq 4 -and
                    ($eventLine | ConvertFrom-Json).Message -match 'cross_check_a') 'The incomplete run lost its missing output details.' }
            'interrupted_after_dropout' {
                Assert-True ($terminal.Reason.Class -eq 'interrupted' -and $terminal.Reason.Step -eq 'cross_check_a' -and
                    $report.Reviewers[2].Status -eq 'absent' -and
                    $report.Problems -ccontains 'Reviewer c absent at review_c (usage_limit). Reset time unknown. Try again after the usage window resets.') 'An earlier dropout hid the interrupted step or lost the provider guidance.'
            }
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
    $terminal = $eventLine | ConvertFrom-Json
    Assert-True (!$report.Completed -and $report.Problems -match 'final transcript line was incomplete' -and
        $terminal.Reason.Class -eq 'interrupted' -and $terminal.Reason.Step -eq 'review_a' -and
        $terminal.Recoverable -eq 'retry') 'Interrupted writes were not recovered.'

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
