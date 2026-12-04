#Requires -Version 7.3

function Get-ReviewContinuation([string]$Transcript, [string]$Workspace) {
    $report = Join-Path $PSScriptRoot 'Get-ReviewRunReport.ps1'
    $seen = [Collections.Generic.HashSet[string]]::new()
    $implementer = $null
    do {
        $source = & $report -Transcript $Transcript -Workspace $Workspace -IncludeContinuation | ConvertFrom-Json
        if (!$source.Completed) { throw "The earlier run has not completed. RunId=$($source.RunId)" }
        if (!$seen.Add($source.RunId)) { throw "The continuation history repeats a run. RunId=$($source.RunId)" }
        if (!$implementer) {
            $implementer = $source.Implementer
            if (!$implementer.SessionId -or !$implementer.Provider -or !$implementer.Model -or !$implementer.Effort) {
                throw "The earlier run has no implementer session to continue. RunId=$($source.RunId), Note=$($implementer.Note)"
            }
        }
        $Transcript = $source.ContinueFrom
    } while ($source.Implementer.Status -eq 'blocked' -and $Transcript)

    $reviewers = @{}
    if ($source.Implementer.Status -ne 'blocked') {
        if ($source.MissingReviewOutputs.Count) {
            throw "The earlier run is missing review outputs: $($source.MissingReviewOutputs -join ', '). RunId=$($source.RunId)"
        }
        foreach ($side in $source.ReviewerLetters) {
            $session = $source.ReviewerSessions.$side
            $id = [guid]::Empty
            if (!$session.Provider -or !$session.Model -or !$session.Effort -or
                ![guid]::TryParseExact($session.SessionId, 'D', [ref]$id) -or $id -eq [guid]::Empty) {
                throw "The earlier run has no reviewer $side session to continue. RunId=$($source.RunId)"
            }
            $reviewers[$side] = $session
        }
    } else {
        foreach ($side in $source.ReviewerLetters) {
            $binding = $source.ReviewerModels.$side
            if ($binding) { $reviewers[$side] = $binding }
        }
    }
    $reviewerLetters = $source.ReviewerLetters
    $triage = $source.TriageSession
    $triageNeedsEarlierIssues = !$source.TriageAvailable
    $id = [guid]::Empty
    if ($triage.Provider -cnotin @('codex', 'claude') -or !$triage.Model -or !$triage.Effort -or
        ![guid]::TryParseExact($triage.SessionId, 'D', [ref]$id) -or $id -eq [guid]::Empty) {
        $triage = $null
    }

    $open = [Collections.Generic.List[object]]::new()
    $resolved = @()
    while ($source) {
        foreach ($issue in @($source.Findings) + @($source.Resolved)) {
            $issue.SourceIds = @(foreach ($sourceId in $issue.SourceIds) {
                if ($sourceId -cmatch '^[a-z]/') { "$($source.RunId)/$sourceId" } else { $sourceId }
            })
            foreach ($check in $issue.EvidenceChecks) {
                if ($check.SourceId -cmatch '^[a-z]/') { $check.SourceId = "$($source.RunId)/$($check.SourceId)" }
            }
        }
        $open.AddRange([object[]]$source.Findings)
        if ($source.TriageAvailable) {
            $resolved = @($source.Resolved)
            break
        }
        # A fallback report has only this round's findings. Keep earlier open issues too.
        if (!$source.ContinueFrom) { break }
        $source = & $report -Transcript $source.ContinueFrom -Workspace $Workspace -IncludeContinuation | ConvertFrom-Json
        if (!$seen.Add($source.RunId)) { throw "The continuation history repeats a run. RunId=$($source.RunId)" }
    }
    @{
        SourceImplementer = $implementer; SourceReviewers = $reviewers; SourceReviewerLetters = $reviewerLetters
        SourceTriage = $triage
        TriageNeedsEarlierIssues = $triageNeedsEarlierIssues
        PreviousOpen = @($open); PreviousResolved = $resolved
    }
}

function Get-ReviewRunPaths([guid]$RunId, [string]$EvidenceRoot) {
    if ($RunId -eq [guid]::Empty) { throw 'Use a nonzero GUID for -RunId.' }
    $evidence = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EvidenceRoot)
    $directory = Join-Path $evidence $RunId.ToString('D')
    @{
        RunId = $RunId.ToString('D')
        EvidenceRoot = $evidence
        Directory = $directory
        Lease = Join-Path $directory 'run.lock'
        Launch = Join-Path $directory 'launch.json'
        Transcript = Join-Path $directory 'transcript.jsonl'
        Terminal = Join-Path $directory 'terminal.json'
    }
}

function Write-ReviewAtomicJson([string]$Path, $Value) {
    $line = ConvertTo-Json -InputObject $Value -Compress -Depth 20
    $temporary = "$Path.$([guid]::NewGuid()).tmp"
    try {
        $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($line + "`n")
            $stream.Write($bytes)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        [IO.File]::Move($temporary, $Path)
    } finally {
        [IO.File]::Delete($temporary)
    }
}

function Start-ReviewRun($Run, $Launch) {
    $relative = [IO.Path]::GetRelativePath($Launch.Workspace, $Run.EvidenceRoot)
    if (![IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and
        !$relative.StartsWith("..$([IO.Path]::DirectorySeparatorChar)", [StringComparison]::Ordinal)) {
        throw 'Use an evidence directory outside the workspace so evidence stays out of the review.'
    }

    if ([IO.Directory]::Exists($Run.Directory)) { throw "Run directory already exists. RunId=$($Run.RunId)" }
    [void][IO.Directory]::CreateDirectory($Run.Directory)
    # Keep the file after releasing the lease so the same ID cannot launch twice.
    $lease = [IO.File]::Open($Run.Lease, 'CreateNew', 'ReadWrite', 'None')
    try {
        Write-ReviewAtomicJson $Run.Launch $Launch
        $lease
    } catch {
        $lease.Dispose()
        throw
    }
}

function Write-ReviewRunStart($Run, $Launch, [string]$VcsGuide, [string[]]$ReviewerLetters, $ReviewerModels) {
    $entry = [ordered]@{
        type = 'workflow_start'; workflow_id = $Run.RunId; ts = [DateTime]::UtcNow.ToString('o')
        workflow_name = 'feature-review'; runner = 'powershell'; version = 1
        workspace = $Launch.Workspace; mode = $Launch.Mode; feature = $Launch.Feature
        vcs_guide = $VcsGuide; continue_from = if ($Launch.ContinueFrom) { $Launch.ContinueFrom }
    }
    if ($ReviewerLetters) { $entry.reviewers = $ReviewerLetters }
    if ($ReviewerModels) { $entry.reviewer_models = $ReviewerModels }
    Write-ReviewAtomicJson $Run.Transcript $entry
}

function Write-ReviewRunRecord($Run, [string]$Type, [System.Collections.IDictionary]$Fields, [switch]$Durable) {
    $entry = [ordered]@{ type = $Type; workflow_id = $Run.RunId; ts = [DateTime]::UtcNow.ToString('o') }
    foreach ($key in $Fields.Keys) { $entry[$key] = $Fields[$key] }
    $line = ConvertTo-Json -InputObject $entry -Compress -Depth 20
    $stream = [IO.File]::Open($Run.Transcript, 'Append', 'Write', 'Read')
    try {
        $stream.Write([Text.Encoding]::UTF8.GetBytes($line + "`n"))
        if ($Durable) { $stream.Flush($true) }
    } finally {
        $stream.Dispose()
    }
}

function Open-ReviewRunTranscript($Run, [switch]$Repair) {
    $access = if ($Repair) { 'ReadWrite' } else { 'Read' }
    $share = if ($Repair) { 'None' } else { 'ReadWrite' }
    # Windows sharing violation or Unix EWOULDBLOCK.
    $busy = if ($IsWindows) { 0x80070020 } elseif ($IsMacOS) { 35 } else { 11 }
    for ($attempt = 0; ; $attempt++) {
        try {
            return [IO.File]::Open($Run.Transcript, 'Open', $access, $share)
        } catch [IO.IOException] {
            if ($_.Exception.HResult -ne $busy) { throw }
            if ($attempt -eq 100) {
                if ($Repair) { throw }
                return
            }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Sync-ReviewRunTranscript($Run) {
    # Keep complete records and prevent status from reading across the truncation.
    $stream = Open-ReviewRunTranscript $Run -Repair
    $partial = $false
    try {
        if ($stream.Length) {
            $stream.Position = $stream.Length - 1
            if ($stream.ReadByte() -ne 10) {
                $partial = $true
                $bytes = [byte[]]::new($stream.Length)
                $stream.Position = 0
                $stream.ReadExactly($bytes)
                $stream.SetLength([Array]::LastIndexOf($bytes, [byte]10) + 1)
            }
        }
        $stream.Flush($true)
    } finally {
        $stream.Dispose()
    }
    $partial
}

function ConvertTo-ReviewFailureReason($Failure) {
    $reason = [ordered]@{
        Class = if ($Failure.reason) { $Failure.reason } else { 'interrupted' }
        Step = $Failure.step
    }
    if ($Failure.provider) { $reason.Provider = $Failure.provider }
    if ($Failure.model) { $reason.Model = $Failure.model }
    if ($Failure.limit_window) { $reason.LimitWindow = $Failure.limit_window }
    if ($Failure.resets_at) { $reason.ResetsAt = $Failure.resets_at }
    if ($Failure.message) { $reason.Message = $Failure.message }
    $reason
}

function Get-ReviewFailureOutcome($Failure) {
    $reason = ConvertTo-ReviewFailureReason $Failure
    $recoverable = 'retry'
    $nextAction = "Check the transcript for $($reason.Step) and retry the round."
    switch ($reason.Class) {
        'setup' {
            $recoverable = 'fresh'
            $nextAction = "Fix the setup error for $($reason.Step) and start a new round."
        }
        'usage_limit' {
            $recoverable = 'resume'
            $provider = switch ($reason.Provider) { 'codex' { 'Codex' } 'claude' { 'Claude' } default { $reason.Provider } }
            $nextAction = "Start the round again when the $provider usage limit for $($reason.Model) resets."
            if ($reason.ResetsAt) {
                $local = ([datetimeoffset]$reason.ResetsAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm')
                $nextAction = "Start the round again after $local (local time) because the $provider usage limit for $($reason.Model) stopped $($reason.Step)."
            } elseif ($reason.Message -match '\btry again at\s+[^\r\n]+') {
                $guidance = $Matches[0].Trim().TrimEnd('.', '!', '?')
                $nextAction = "Start the round again when the $provider usage limit for $($reason.Model) resets (the provider says `"$guidance`")."
            } elseif ($reason.Message -and $reason.Message -ne 'The provider rejected the request because the usage limit was reached.') {
                $detail = ($reason.Message -replace '\s+', ' ').TrimEnd('.', '!', '?')
                $nextAction = "Start the round again when usage is available ($detail)."
            }
        }
    }
    @{ Reason = $reason; Recoverable = $recoverable; NextAction = $nextAction }
}

function Select-ReviewStepFailure($Failures) {
    foreach ($class in 'setup', 'usage_limit') {
        foreach ($failure in $Failures) {
            if ($failure.reason -eq $class) { return $failure }
        }
    }
    $Failures | Select-Object -First 1
}

function Write-ReviewRunFailure($Run, $Launch, [string]$Message, $Failure) {
    if (![IO.File]::Exists($Run.Transcript)) {
        Write-ReviewRunStart $Run $Launch
    } elseif (Sync-ReviewRunTranscript $Run) {
        $Message += ' The final transcript line was incomplete.'
    }
    if (!$Failure) {
        $Failure = @{
            reason = if ($Run.ProviderStarted) { 'interrupted' } else { 'setup' }
            step = 'launcher'; message = $Message
        }
    }
    $fields = Get-ReviewFailureOutcome $Failure
    $fields.message = $Message
    Write-ReviewRunRecord $Run 'workflow_failed' $fields -Durable
}

function Get-ReviewTerminalEvent($Run) {
    if ([IO.File]::Exists($Run.Terminal)) { return [IO.File]::ReadAllText($Run.Terminal).TrimEnd() }
    # The launch record is published only after the launcher holds the lease.
    if (![IO.File]::Exists($Run.Launch)) { return }
    try {
        $lease = [IO.File]::Open($Run.Lease, 'Open', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        if (![IO.File]::Exists($Run.Lease)) { throw }
        return
    }
    try {
        if ([IO.File]::Exists($Run.Terminal)) { return [IO.File]::ReadAllText($Run.Terminal).TrimEnd() }
        $launch = [IO.File]::ReadAllText($Run.Launch) | ConvertFrom-Json
        if (![IO.File]::Exists($Run.Transcript)) { Write-ReviewRunStart $Run $launch }

        $partial = Sync-ReviewRunTranscript $Run
        $lastLine = Get-Content -LiteralPath $Run.Transcript -Encoding UTF8 -Tail 1
        $last = if ($lastLine) { $lastLine | ConvertFrom-Json }
        $type = 'failed'
        $message = $null
        $outcome = $null
        $failureStep = 'launcher'
        switch ($last.type) {
            'workflow_failed' {
                $message = $last.message
                if ($last.Reason) {
                    $outcome = @{ Reason = $last.Reason; Recoverable = $last.Recoverable; NextAction = $last.NextAction }
                }
            }
            'workflow_complete' {
                try {
                    $report = & (Join-Path $PSScriptRoot 'Get-ReviewRunReport.ps1') -Transcript $Run.Transcript `
                        -Workspace $launch.Workspace | ConvertFrom-Json
                    if ($report.Completed -and $last.status -eq 'blocked' -and $report.Implementer.Status -eq 'blocked') {
                        $type = 'implementer_blocked'
                    # Missing triage is reported in Problems. Unmerged review findings are still ready.
                    } elseif ($report.Completed -and $last.status -eq 'completed' -and
                        ($launch.Mode -eq 'review' -or $report.Implementer.Status -eq 'implemented') -and
                        !$report.MissingReviewOutputs.Count) {
                        $type = 'findings_ready'
                    } elseif ($report.MissingReviewOutputs.Count) {
                        $failureStep = $report.MissingReviewOutputs[0]
                        $message = "Incomplete review. Missing outputs: $($report.MissingReviewOutputs -join ', ')."
                    } else {
                        $message = 'The terminal record and the run report disagree. Inspect the transcript.'
                    }
                } catch {
                    $message = "Could not read the terminal run report. $($_.Exception.Message)"
                }
            }
            default {
                $message = 'The launcher stopped before recording an outcome. Inspect the transcript and the last step logs.'
                if ($partial) { $message += ' The final transcript line was incomplete.' }
                $active = [ordered]@{}
                $failed = [Collections.Generic.List[object]]::new()
                foreach ($line in Get-Content -LiteralPath $Run.Transcript -Encoding UTF8) {
                    $entry = $line | ConvertFrom-Json
                    if ($entry.type -eq 'node_start') { $active[$entry.step] = $entry }
                    elseif ($entry.type -in 'node_complete', 'node_failed') { $active.Remove($entry.step) }
                    if ($entry.type -eq 'node_failed' -and $entry.step -ne 'triage') { $failed.Add($entry) }
                }
                foreach ($entry in $active.Values) {
                    $binding = $entry.execution.binding
                    $failure = @{
                        reason = 'interrupted'; step = $entry.step; message = $message
                        provider = $binding.provider; model = $binding.model.requested
                    }
                    Write-ReviewRunRecord $Run 'node_failed' $failure
                    $failed.Add($failure)
                }
                $failure = Select-ReviewStepFailure $failed
                if (!$failure) { $failure = @{ reason = 'interrupted'; step = $failureStep; message = $message } }
                $outcome = Get-ReviewFailureOutcome $failure
                Write-ReviewRunFailure $Run $launch $message $failure
            }
        }
        $event = [ordered]@{
            EventId = "$($Run.RunId)/terminal"
            RunId = $Run.RunId
            Type = $type
            Transcript = $Run.Transcript
        }
        if ($message) { $event.Message = $message }
        if ($type -eq 'failed') {
            if (!$outcome) {
                $outcome = Get-ReviewFailureOutcome @{ reason = 'interrupted'; step = $failureStep; message = $message }
            }
            foreach ($key in $outcome.Keys) { $event[$key] = $outcome[$key] }
        }
        Write-ReviewAtomicJson $Run.Terminal $event
        [IO.File]::ReadAllText($Run.Terminal).TrimEnd()
    } finally {
        $lease.Dispose()
    }
}
