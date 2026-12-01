#Requires -Version 7.3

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

function Write-ReviewRunStart($Run, $Launch, [string]$VcsGuide) {
    Write-ReviewAtomicJson $Run.Transcript ([ordered]@{
        type = 'workflow_start'; workflow_id = $Run.RunId; ts = [DateTime]::UtcNow.ToString('o')
        workflow_name = 'feature-review'; runner = 'powershell'; version = 1
        workspace = $Launch.Workspace; mode = $Launch.Mode; feature = $Launch.Feature
        vcs_guide = $VcsGuide; continue_from = if ($Launch.ContinueFrom) { $Launch.ContinueFrom }
    })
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

function Write-ReviewRunFailure($Run, $Launch, [string]$Message) {
    if (![IO.File]::Exists($Run.Transcript)) {
        Write-ReviewRunStart $Run $Launch
    } elseif (Sync-ReviewRunTranscript $Run) {
        $Message += ' The final transcript line was incomplete.'
    }
    Write-ReviewRunRecord $Run 'workflow_failed' @{ message = $Message } -Durable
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
        switch ($last.type) {
            'workflow_failed' { $message = $last.message }
            'workflow_complete' {
                try {
                    $report = & (Join-Path $PSScriptRoot 'Get-ReviewRunReport.ps1') -Transcript $Run.Transcript `
                        -Workspace $launch.Workspace | ConvertFrom-Json
                    if ($report.Completed -and $last.status -eq 'blocked' -and $report.Implementer.Status -eq 'blocked') {
                        $type = 'implementer_blocked'
                    } elseif ($report.Completed -and $last.status -eq 'completed' -and
                        ($launch.Mode -eq 'review' -or $report.Implementer.Status -eq 'implemented') -and
                        !$report.MissingReviewOutputs.Count) {
                        $type = 'findings_ready'
                    } elseif ($report.MissingReviewOutputs.Count) {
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
                Write-ReviewRunRecord $Run 'workflow_failed' @{ message = $message } -Durable
            }
        }
        $event = [ordered]@{
            EventId = "$($Run.RunId)/terminal"
            RunId = $Run.RunId
            Type = $type
            Transcript = $Run.Transcript
        }
        if ($message) { $event.Message = $message }
        Write-ReviewAtomicJson $Run.Terminal $event
        [IO.File]::ReadAllText($Run.Terminal).TrimEnd()
    } finally {
        $lease.Dispose()
    }
}

# Starts the launcher in its own process with its output in a log beside the run directory. Returns
# once the run has started, or throws when the launcher exits first.
function Start-ReviewRunProcess($Run, [string]$Launcher, [hashtable]$Arguments) {
    [void][IO.Directory]::CreateDirectory($Run.EvidenceRoot)
    $request = "$($Run.Directory).$([guid]::NewGuid()).request.json"
    $log = "$($Run.Directory).launcher.log"
    Write-ReviewAtomicJson $request $Arguments
    $pwsh = (Get-Process -Id $PID).Path
    # Keep the log free of color codes. The launcher inherits this environment.
    $env:NO_COLOR = '1'
    $launcherArguments = @('-NoProfile', '-NonInteractive', '-File', $Launcher, '-Request', $request)
    if ($IsWindows) {
        $process = Start-Process -FilePath $pwsh -ArgumentList $launcherArguments -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $log -RedirectStandardError "$log.err"
        $running = { !$process.HasExited }
    } else {
        # The shell exits at once, so the launcher outlives the caller and its output goes only to the log.
        $info = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
        foreach ($argument in @('-c', 'log=$1; shift; nohup "$@" </dev/null >>"$log" 2>&1 & echo $!', 'sh', $log, $pwsh) +
            $launcherArguments) {
            $info.ArgumentList.Add($argument)
        }
        $info.UseShellExecute = $false
        $info.RedirectStandardOutput = $true
        $shell = [Diagnostics.Process]::Start($info)
        $launcherId = [int]$shell.StandardOutput.ReadToEnd().Trim()
        $shell.WaitForExit()
        $shell.Dispose()
        $running = { [bool](Get-Process -Id $launcherId -ErrorAction SilentlyContinue) }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($Run.Launch) -and (& $running) -and $clock.Elapsed.TotalSeconds -lt 120) {
        Start-Sleep -Milliseconds 100
    }
    if ([IO.File]::Exists($Run.Launch)) { return }
    if (& $running) { throw "Run $($Run.RunId) has not started after 120 seconds. Attach to it again or inspect $log." }
    $detail = if ([IO.File]::Exists($log)) { (Get-Content -LiteralPath $log -Tail 20) -join "`n" }
    throw "The launcher exited before run $($Run.RunId) started. See $log.`n$detail"
}

# The host session that the launcher resumes with the terminal event. A later attach can replace it.
function Set-ReviewRunNotification($Run, [hashtable]$Target) {
    [void][IO.Directory]::CreateDirectory($Run.EvidenceRoot)
    $path = "$($Run.Directory).notify.json"
    $temporary = "$path.$([guid]::NewGuid()).tmp"
    [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $Target -Compress))
    [IO.File]::Move($temporary, $path, $true)
}

function Send-ReviewRunNotification($Run) {
    $path = "$($Run.Directory).notify.json"
    if (![IO.File]::Exists($path)) { return }
    try {
        $target = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        $event = Get-ReviewTerminalEvent $Run
        if (!$event) { return }
        . (Join-Path $PSScriptRoot 'ReviewSession.ps1')
        $prompt = "Feature Review run $($Run.RunId) ended. Terminal event: $event`n" +
            'Continue the feature-review skill at "On the event".'
        switch -CaseSensitive ($target.Provider) {
            'codex' {
                $executable = Get-CodexExecutable
                $arguments = @('exec', '--skip-git-repo-check', 'resume', $target.Session, '-')
            }
            'claude' {
                $executable = Get-ClaudeExecutable
                $arguments = @('--print', '--resume', $target.Session)
                # A launcher started from Claude Code must not look like a nested session.
                Remove-Item Env:CLAUDECODE -ErrorAction Ignore
            }
            default { throw "Unsupported provider. Provider=$($target.Provider)" }
        }
        if (!$executable) { throw "Install the $($target.Provider) CLI." }
        $log = "$($Run.Directory).notify.log"
        Push-Location -LiteralPath $target.Workspace
        try {
            $prompt | & $executable @arguments *> $log
        } finally {
            Pop-Location
        }
        if ($LASTEXITCODE) { Write-Warning "Resuming session $($target.Session) failed with exit code $LASTEXITCODE. See $log." }
    } catch {
        Write-Warning "Could not deliver the terminal event of run $($Run.RunId). $($_.Exception.Message)"
    }
}
