#Requires -Version 7.3

function Get-ArchonRunPaths([guid]$RunId, [string]$EvidenceRoot) {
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

function Write-ArchonAtomicJson([string]$Path, $Value) {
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

function Start-ArchonRun($Run, $Launch) {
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
        Write-ArchonAtomicJson $Run.Launch $Launch
        $lease
    } catch {
        $lease.Dispose()
        throw
    }
}

function Write-ArchonRunStart($Run, $Launch, [string]$VcsGuide) {
    Write-ArchonAtomicJson $Run.Transcript ([ordered]@{
        type = 'workflow_start'; workflow_id = $Run.RunId; ts = [DateTime]::UtcNow.ToString('o')
        workflow_name = 'feature-review'; runner = 'powershell'; version = 1
        workspace = $Launch.Workspace; mode = $Launch.Mode; feature = $Launch.Feature
        vcs_guide = $VcsGuide; continue_from = if ($Launch.ContinueFrom) { $Launch.ContinueFrom }
    })
}

function Write-ArchonRunRecord($Run, [string]$Type, [System.Collections.IDictionary]$Fields, [switch]$Durable) {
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

function Open-ArchonRunTranscript($Run, [switch]$Repair) {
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

function Sync-ArchonRunTranscript($Run) {
    # Keep complete records and prevent status from reading across the truncation.
    $stream = Open-ArchonRunTranscript $Run -Repair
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

function Write-ArchonRunFailure($Run, $Launch, [string]$Message) {
    if (![IO.File]::Exists($Run.Transcript)) {
        Write-ArchonRunStart $Run $Launch
    } elseif (Sync-ArchonRunTranscript $Run) {
        $Message += ' The final transcript line was incomplete.'
    }
    Write-ArchonRunRecord $Run 'workflow_failed' @{ message = $Message } -Durable
}

function Get-ArchonTerminalEvent($Run) {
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
        if (![IO.File]::Exists($Run.Transcript)) { Write-ArchonRunStart $Run $launch }

        $partial = Sync-ArchonRunTranscript $Run
        $lastLine = Get-Content -LiteralPath $Run.Transcript -Encoding UTF8 -Tail 1
        $last = if ($lastLine) { $lastLine | ConvertFrom-Json }
        $type = 'failed'
        $message = $null
        switch ($last.type) {
            'workflow_failed' { $message = $last.message }
            'workflow_complete' {
                try {
                    $report = & (Join-Path $PSScriptRoot 'Get-ArchonRunReport.ps1') -Transcript $Run.Transcript `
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
                Write-ArchonRunRecord $Run 'workflow_failed' @{ message = $message } -Durable
            }
        }
        $event = [ordered]@{
            EventId = "$($Run.RunId)/terminal"
            RunId = $Run.RunId
            Type = $type
            Transcript = $Run.Transcript
        }
        if ($message) { $event.Message = $message }
        Write-ArchonAtomicJson $Run.Terminal $event
        [IO.File]::ReadAllText($Run.Terminal).TrimEnd()
    } finally {
        $lease.Dispose()
    }
}
