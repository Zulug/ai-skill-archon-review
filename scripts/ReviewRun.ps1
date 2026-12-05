#Requires -Version 7.3

function Read-ReviewTranscript([string]$Path, [string]$Workspace) {
    $root = (Get-Item -LiteralPath $Workspace).FullName
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $log = Get-Item -LiteralPath $Path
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
    if (![guid]::TryParse($start.workflow_id, [ref]$runId)) { throw 'The run ID is missing or invalid.' }
    if (![string]::Equals($root, $start.workspace, $comparison)) {
        throw "The run belongs to a different workspace. Workspace=$($start.workspace)"
    }
    @{
        Path = $log.FullName; Start = $start; RunId = $runId.ToString('D'); Events = $events; Truncated = $truncated
        ReviewerLetters = @(if ($null -eq $start.reviewers) { 'a', 'b' } else { $start.reviewers })
    }
}

function Read-ReviewRoundTranscript([string]$Transcript, [string]$Workspace) {
    $current = Read-ReviewTranscript $Transcript $Workspace
    $round = $current
    $segments = [Collections.Generic.Stack[object]]::new()
    $segments.Push($current)
    $seen = [Collections.Generic.HashSet[string]]::new()
    [void]$seen.Add($current.RunId)
    while ($round.Start.resume_from) {
        $round = Read-ReviewTranscript $round.Start.resume_from $Workspace
        if (!$seen.Add($round.RunId)) { throw "The resume history repeats a run. RunId=$($round.RunId)" }
        if ($round.Truncated -or $round.Events[-1].type -ne 'workflow_paused') {
            throw "The resume history requires a paused run. RunId=$($round.RunId)"
        }
        $segments.Push($round)
    }
    $current.RoundId = $round.RunId
    $current.RoundEvents = @(foreach ($segment in $segments) { $segment.Events })
    $current
}

function Get-ReviewResume([string]$Transcript, [string]$Workspace) {
    $source = Read-ReviewRoundTranscript $Transcript $Workspace
    $pause = $source.Events[-1]
    if ($source.Truncated -or $pause.type -ne 'workflow_paused' -or
        $pause.next_phase -notin 'implement', 'continue', 'reviews', 'cross_checks', 'triage') {
        throw 'Use -ResumeFrom with the transcript of a paused run.'
    }
    $completed = @{}
    $retries = @{}
    foreach ($event in $source.RoundEvents) {
        if ($event.type -eq 'node_complete') {
            $completed[$event.step] = @{ Result = $event.output; SessionId = $event.session_id }
            $retries.Remove($event.step)
        } elseif ($event.type -eq 'node_failed' -and $event.reason -eq 'usage_limit') {
            $retries[$event.step] = $event
        }
    }
    $absent = Get-ReviewAbsences $source.RoundEvents
    Remove-ReviewPhaseAbsences $absent $pause.next_phase
    @{ Source = $source; Pause = $pause; Completed = $completed; Retries = $retries; Absent = $absent }
}

function Remove-ReviewPhaseAbsences($Absent, [string]$Phase) {
    $steps = switch ($Phase) {
        'reviews' { 'review_*' }
        'cross_checks' { 'cross_check_*' }
    }
    if (!$steps) { return }
    foreach ($side in @($Absent.Keys)) {
        if ($Absent[$side].step -clike $steps) { $Absent.Remove($side) }
    }
}

function Get-ReviewAbsences($Events) {
    $absent = @{}
    $previous = $null
    foreach ($event in $Events) {
        if ($event.type -eq 'workflow_start' -and $event.resume_from -and $previous.type -eq 'workflow_paused') {
            Remove-ReviewPhaseAbsences $absent $previous.next_phase
        } elseif ($event.type -eq 'reviewer_absent') {
            $absent[$event.letter] = $event
        } elseif ($event.type -eq 'node_complete' -and $event.step -cmatch '^(review|cross_check)_([a-z])$') {
            $side = $Matches[2]
            if ($absent[$side].step -eq $event.step) { $absent.Remove($side) }
        }
        $previous = $event
    }
    $absent
}

function Get-ReviewReviewerStates([string[]]$Letters, $Models, $Absent, $Nodes, [switch]$HistoryUnavailable) {
    foreach ($side in $Letters) {
        $failure = $Absent[$side]
        $model = $Models.$side
        $binding = $Nodes["review_$side"].execution.binding
        [pscustomobject]@{
            Letter = $side
            Provider = $model.Provider ?? $failure.provider ?? $binding.provider
            Model = $model.Model ?? $failure.model ?? $binding.model.requested
            Status = if ($failure) { 'absent' }
                elseif ($HistoryUnavailable -and !$Nodes.ContainsKey("review_$side") -and !$Nodes.ContainsKey("cross_check_$side")) { 'unavailable' }
                else { 'active' }
            Reason = if ($failure) { ConvertTo-ReviewFailureReason $failure }
            Step = $failure.step
        }
    }
}

function Get-ReviewRecordedSession($Node) {
    if (!$Node) { return }
    $binding = $Node.execution.binding
    @{
        Provider = $binding.provider; Model = $binding.model.requested; Effort = $binding.effort
        SessionId = $Node.session_id; Tokens = $Node.tokens; CostUsd = $Node.cost_usd
    }
}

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
        $absentLetters = @($source.Reviewers | Where-Object Status -eq 'absent' | ForEach-Object Letter)
        $returning = [Collections.Generic.List[string]]::new()
        foreach ($side in $source.ReviewerLetters) {
            $session = $source.ReviewerSessions.$side
            $id = [guid]::Empty
            if (!$session.Provider -or !$session.Model -or !$session.Effort -or
                ![guid]::TryParseExact($session.SessionId, 'D', [ref]$id) -or $id -eq [guid]::Empty) {
                if ($side -cnotin $absentLetters) { throw "The earlier run has no reviewer $side session to continue. RunId=$($source.RunId)" }
                $returning.Add($side)
                $session = $source.ReviewerModels.$side
            }
            if ($session) { $reviewers[$side] = $session }
        }
        $path = $source.ContinueFrom
        $sessionRuns = [Collections.Generic.HashSet[string]]::new($seen)
        while ($returning.Count -and $path) {
            $earlier = Read-ReviewRoundTranscript $path $Workspace
            if (!$sessionRuns.Add($earlier.RunId)) { throw "The continuation history repeats a run. RunId=$($earlier.RunId)" }
            for ($i = $earlier.RoundEvents.Count - 1; $i -ge 0 -and $returning.Count; $i--) {
                $event = $earlier.RoundEvents[$i]
                if ($event.type -ne 'node_complete' -or $event.step -cnotmatch '^(review|cross_check)_([a-z])$') { continue }
                $side = $Matches[2]
                if (!$returning.Contains($side)) { continue }
                $session = Get-ReviewRecordedSession $event
                $id = [guid]::Empty
                if ($session.Provider -and $session.Model -and $session.Effort -and
                    [guid]::TryParseExact($session.SessionId, 'D', [ref]$id) -and $id -ne [guid]::Empty) {
                    $reviewers[$side] = $session
                    [void]$returning.Remove($side)
                }
            }
            $path = $earlier.Start.continue_from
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
                if ($sourceId -cmatch '^[a-z]/') { "$($source.RoundId)/$sourceId" } else { $sourceId }
            })
            foreach ($check in $issue.EvidenceChecks) {
                if ($check.SourceId -cmatch '^[a-z]/') { $check.SourceId = "$($source.RoundId)/$($check.SourceId)" }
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
        TerminalLock = Join-Path $directory 'terminal.lock'
        PauseRequest = Join-Path $directory 'pause.request'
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

function Write-ReviewRunStart($Run, $Launch, [string]$VcsGuide, [string[]]$ReviewerLetters, $ReviewerModels, $Bindings) {
    $entry = [ordered]@{
        type = 'workflow_start'; workflow_id = $Run.RunId; ts = [DateTime]::UtcNow.ToString('o')
        workflow_name = 'feature-review'; runner = 'powershell'; version = 1
        workspace = $Launch.Workspace; mode = $Launch.Mode; feature = $Launch.Feature
        vcs_guide = $VcsGuide; continue_from = if ($Launch.ContinueFrom) { $Launch.ContinueFrom }
    }
    if ($Launch.ResumeFrom) { $entry.resume_from = $Launch.ResumeFrom }
    if ($Launch.Corrections) { $entry.corrections = $Launch.Corrections }
    if ($Bindings) {
        $entry.implementer_model = $Bindings.Implementer
        $entry.implementer_permissions = $Bindings.ImplementerPermissions
        $entry.triage_model = $Bindings.Triage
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

function Invoke-ReviewWorkspaceCommand([string]$Workspace, [string]$Command, [string[]]$Arguments, [switch]$AllowMissingHead) {
    $info = [Diagnostics.ProcessStartInfo]::new($Command)
    $info.WorkingDirectory = $Workspace
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $utf8 = [Text.UTF8Encoding]::new($false)
    $info.StandardOutputEncoding = $utf8
    $info.StandardErrorEncoding = $utf8
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $errorOutput = $process.StandardError.ReadToEndAsync()
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        $message = $errorOutput.GetAwaiter().GetResult().Trim()
        if ($AllowMissingHead -and $process.ExitCode -eq 1) { return }
        if ($process.ExitCode -ne 0) { throw "$Command exited with code $($process.ExitCode). $message" }
        $output
    } finally {
        $process.Dispose()
    }
}

function Get-ReviewWorkspaceFingerprint([string]$Workspace, [switch]$GitSubmodule) {
    $parts = [Collections.Generic.List[string]]::new()
    if (!$GitSubmodule -and [IO.Directory]::Exists((Join-Path $Workspace '.plastic'))) {
        $header = Invoke-ReviewWorkspaceCommand $Workspace cm @('status', '--header', '--machinereadable', '--nomergesinfo')
        # The header identifies the loaded changeset, repository, and server.
        $base = [regex]::Match($header, '(?m)^STATUS[ \t]+-?\d+[ \t]+[^\r\n]+')
        if (!$base.Success) { throw 'Plastic status did not identify the loaded changeset and repository.' }
        $parts.Add($base.Value.TrimEnd())
        $status = Invoke-ReviewWorkspaceCommand $Workspace cm @('status', '--all', '--xml', '--fullpaths')
        $changes = ([xml]$status).StatusOutput.Changes.Change
        $paths = @(foreach ($change in $changes | Sort-Object -Property Path, OldPath, Type -CaseSensitive) {
            $parts.Add([string]$change.Type)
            $parts.Add([string]$change.Path)
            $parts.Add([string]$change.OldPath)
            $change.Path
        })
    } else {
        $head = Invoke-ReviewWorkspaceCommand $Workspace git @('rev-parse', '--verify', '--quiet', 'HEAD') -AllowMissingHead
        $status = Invoke-ReviewWorkspaceCommand $Workspace git @('--no-optional-locks', 'status', '--porcelain=v1', '-z', '-uall', '--ignore-submodules=none')
        $diff = @('--no-optional-locks', 'diff', '--binary', '--no-ext-diff', '--no-textconv', '--no-color', '--ignore-submodules=none')
        $parts.Add($head)
        $parts.Add($status)
        $parts.Add((Invoke-ReviewWorkspaceCommand $Workspace git ($diff + @('--cached', '--'))))
        if ($head) { $diff += 'HEAD' }
        $parts.Add((Invoke-ReviewWorkspaceCommand $Workspace git ($diff + '--')))
        $untracked = Invoke-ReviewWorkspaceCommand $Workspace git @('ls-files', '--others', '--exclude-standard', '-z')
        $paths = $untracked.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
        $index = Invoke-ReviewWorkspaceCommand $Workspace git @('ls-files', '--stage', '-z')
        $submodules = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        # A staged removal can leave the initialized checkout on disk.
        $headTree = if ($head) { Invoke-ReviewWorkspaceCommand $Workspace git @('ls-tree', '-r', '-z', 'HEAD') }
        foreach ($entry in ($index + $headTree).Split([char]0)) {
            if ($entry.StartsWith('160000 ', [StringComparison]::Ordinal)) {
                [void]$submodules.Add(($entry -split "`t", 2)[1])
            }
        }
        foreach ($path in $submodules) {
            $submodule = Get-Item -LiteralPath (Join-Path $Workspace $path) -Force -ErrorAction SilentlyContinue
            if ($submodule.PSIsContainer -and !$submodule.LinkTarget -and
                (Test-Path -LiteralPath (Join-Path $submodule.FullName '.git'))) {
                $parts.Add($path)
                $parts.Add((Get-ReviewWorkspaceFingerprint $submodule.FullName -GitSubmodule))
            }
        }
    }

    foreach ($path in $paths) {
        $fullPath = [IO.Path]::GetFullPath($path, $Workspace)
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
        if (!$item) { continue }
        $content = if ($item.LinkTarget) { $item.LinkTarget }
            elseif (!$item.PSIsContainer) { (Get-FileHash -LiteralPath $fullPath).Hash }
        $parts.Add($path)
        $parts.Add($content)
    }
    $json = ConvertTo-Json -InputObject $parts -Compress
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($json)))
}

function Format-ReviewShellLiteral([string]$Value, [switch]$PowerShell = $IsWindows) {
    if ($PowerShell) {
        return "'" + ($Value -replace "['\u2018-\u201B]", '$0$0') + "'"
    }
    "'" + $Value.Replace("'", "'\''") + "'"
}

function Write-ReviewRunPause($Run, [string]$Workspace, [string]$NextPhase, $Failure) {
    $reason = ConvertTo-ReviewFailureReason $Failure
    $path = Format-ReviewShellLiteral $Run.Transcript
    $workspacePath = Format-ReviewShellLiteral $Workspace
    $command = "Run Invoke-FeatureReview.ps1 with -ResumeFrom $path -Workspace $workspacePath"
    $action = "$command."
    if ($reason.Class -eq 'usage_limit') {
        $when = if ($reason.ResetsAt) { "after $($reason.ResetsAt)" } else { 'when usage is available' }
        $action = "$command $when."
    }
    $fields = @{ Reason = $reason; Recoverable = 'resume'; NextAction = $action; next_phase = $NextPhase }
    try {
        $fields.workspace_fingerprint = Get-ReviewWorkspaceFingerprint $Workspace
    } catch {
        Write-ReviewRunRecord $Run 'workspace_changed' @{ message = "Could not fingerprint the workspace at pause. $($_.Exception.Message)" }
    }
    Write-ReviewRunRecord $Run 'workflow_paused' $fields -Durable
    Write-Host "[workflow] Paused before $NextPhase ($($reason.Class))."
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

function Test-ReviewLauncherEnded($Run) {
    # The launch record is published only after the launcher holds the lease.
    if (![IO.File]::Exists($Run.Launch)) { return $false }
    try {
        $probe = [IO.File]::Open($Run.Lease, 'Open', 'Read', 'ReadWrite')
        try { $true } finally { $probe.Dispose() }
    } catch [IO.IOException] {
        if (![IO.File]::Exists($Run.Lease)) { throw }
        $false
    }
}

function Get-ReviewTerminalEvent($Run) {
    if ([IO.File]::Exists($Run.Terminal)) { return [IO.File]::ReadAllText($Run.Terminal).TrimEnd() }
    if (!(Test-ReviewLauncherEnded $Run)) { return }
    try {
        $verification = [IO.File]::Open($Run.TerminalLock, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        if (![IO.File]::Exists($Run.TerminalLock)) { throw }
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
            'workflow_paused' {
                $type = 'paused'
                $outcome = @{
                    Reason = $last.Reason; Recoverable = $last.Recoverable
                    NextAction = $last.NextAction; NextPhase = $last.next_phase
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
                        !$report.MissingReviewOutputs.Count -and @($report.Reviewers | Where-Object Status -eq 'active').Count -ge 2) {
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
                $entries = @(Get-Content -LiteralPath $Run.Transcript -Encoding UTF8 | ConvertFrom-Json)
                $absentSteps = @((Get-ReviewAbsences $entries).Values | ForEach-Object step)
                foreach ($entry in $entries) {
                    if ($entry.type -eq 'node_start') { $active[$entry.step] = $entry }
                    elseif ($entry.type -in 'node_complete', 'node_failed', 'reviewer_absent') { $active.Remove($entry.step) }
                    if ($entry.type -eq 'node_failed' -and $entry.step -ne 'triage' -and
                        !($entry.reason -eq 'usage_limit' -and $entry.step -cin $absentSteps)) {
                        $failed.Add($entry)
                    }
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
        }
        foreach ($key in $outcome.Keys) { $event[$key] = $outcome[$key] }
        Write-ReviewAtomicJson $Run.Terminal $event
        [IO.File]::ReadAllText($Run.Terminal).TrimEnd()
    } finally {
        $verification.Dispose()
    }
}
