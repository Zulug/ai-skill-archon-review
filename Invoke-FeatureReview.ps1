#Requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Implement')]
param(
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [string]$Workspace = (Get-Location).Path,
    # In continue mode, the original request the reviewers check the changes against.
    [Parameter(Mandatory, ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(Mandatory, ParameterSetName = 'Continue')]
    [string]$Feature,
    [Parameter(Mandatory, ParameterSetName = 'Review')][switch]$ReviewPending,
    # The run ID or transcript of an earlier run in this workspace whose implementer session applies
    # the corrections before the review: the run that implemented, or a later continue run.
    [Parameter(Mandatory, ParameterSetName = 'Continue')][string]$ContinueFrom,
    [Parameter(Mandatory, ParameterSetName = 'Continue')][string]$Corrections,
    # Git only: also review commits since the branch split from this revision, such as main.
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [string]$Base,
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs'),
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [guid]$RunId = [guid]::NewGuid(),
    # Start the run in its own process and return once it has started. With an existing run ID,
    # attach to that run instead of starting another.
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [switch]$Detach,
    # The host session to resume with the terminal event when the run ends.
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [string]$NotifySession,
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [ValidateSet('codex', 'claude')][string]$NotifyProvider,
    # Internal: the saved arguments of a detached launch.
    [Parameter(Mandatory, ParameterSetName = 'Request')][string]$Request
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/ReviewRun.ps1')

if ($Request) {
    $saved = [IO.File]::ReadAllText($Request) | ConvertFrom-Json -AsHashtable
    [IO.File]::Delete($Request)
    & $PSCommandPath @saved
    return
}

if ([bool]$NotifySession -ne [bool]$NotifyProvider) { throw 'Supply both -NotifySession and -NotifyProvider.' }
$run = Get-ReviewRunPaths $RunId $EvidenceRoot
$workspacePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Workspace)
if ($NotifySession) {
    Set-ReviewRunNotification $run @{ Provider = $NotifyProvider; Session = $NotifySession; Workspace = $workspacePath }
}

if ($Detach) {
    if (![IO.File]::Exists($run.Launch)) {
        $saved = @{}
        foreach ($key in $PSBoundParameters.Keys) {
            if ($key -cnotin @('Detach', 'NotifySession', 'NotifyProvider')) { $saved[$key] = $PSBoundParameters[$key] }
        }
        $saved.Workspace = $workspacePath
        $saved.EvidenceRoot = $run.EvidenceRoot
        $saved.RunId = $run.RunId
        if ($ReviewPending) { $saved.ReviewPending = $true }
        Start-ReviewRunProcess $run $PSCommandPath $saved
    }
    $event = Get-ReviewTerminalEvent $run
    [ordered]@{
        RunId = $run.RunId
        State = if ($event) { 'terminal' } else { 'running' }
        Event = if ($event) { $event | ConvertFrom-Json }
    } | ConvertTo-Json -Compress -Depth 5
    return
}

$mode = switch ($PSCmdlet.ParameterSetName) { 'Review' { 'review' } 'Continue' { 'continue' } default { 'implement' } }
if ($ContinueFrom) {
    $earlierRun = [guid]::Empty
    if ([guid]::TryParse($ContinueFrom, [ref]$earlierRun)) {
        $ContinueFrom = (Get-ReviewRunPaths $earlierRun $EvidenceRoot).Transcript
    }
}
$launch = @{ Workspace = $workspacePath; Mode = $mode; Feature = $Feature; ContinueFrom = $ContinueFrom }

# Missing revisions and failed repository probes are handled by the caller.
function Invoke-Git([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & git -C $root @Arguments 2>$null
    if ($LASTEXITCODE -eq 0) { ($output | Select-Object -First 1) }
}

$lease = Start-ReviewRun $run $launch
try {
    Write-Host "[workflow] Transcript: $($run.Transcript)"
    $root = (Get-Item -LiteralPath $workspacePath).FullName

    # Check Plastic first: a Plastic workspace can also contain an empty .git folder.
    if (Test-Path -LiteralPath (Join-Path $root '.plastic') -PathType Container) {
        if ($Base) { throw 'Use -Base only in a git repository.' }
        $vcsGuide = 'This is a Plastic SCM workspace. Review every pending change, including added, moved, ' +
            'and deleted files. Do not use cm diff with a workspace file path because it opens a graphical diff. ' +
            'cm cat reads base revisions.'
    } else {
        $topLevel = Invoke-Git @('rev-parse', '--show-toplevel')
        if (-not $topLevel -or [IO.Path]::GetFullPath($topLevel).TrimEnd('\', '/') -ine $root.TrimEnd('\', '/')) {
            throw 'Use the root of a Plastic workspace or a git repository.'
        }
        if ($Base) {
            if ($Base.StartsWith('-')) { throw "Use a revision name for -Base. Base=$Base" }
            $mergeBase = Invoke-Git @('merge-base', 'HEAD', $Base)
            if (-not $mergeBase) { throw "The base revision has no merge base with HEAD. Base=$Base" }
            $vcsGuide = "This is a git repository. Review every change since merge base $mergeBase with $Base, " +
                'committed and uncommitted, including untracked files, changes inside submodules, and submodule ' +
                'commits since the pointer recorded at the merge base.'
        } else {
            $vcsGuide = 'This is a git repository. Review every uncommitted change against HEAD: tracked edits, ' +
                'untracked files, and changes inside submodules, including new files there.'
        }
        $vcsGuide += ' Plain git diff omits untracked files, and git status and git diff show a changed submodule ' +
            'as a single line.'
    }

    if ([string]::IsNullOrWhiteSpace($Feature)) {
        if (-not $ReviewPending) { throw 'Supply a feature description.' }
        $Feature = if ($Base) { "Review the changes since $Base for actionable issues." }
            else { 'Review the existing uncommitted changes for actionable issues.' }
    }
    $sourceImplementer = $null
    if ($mode -eq 'continue') {
        if ([string]::IsNullOrWhiteSpace($Corrections)) { throw 'Supply the corrections for the implementer.' }
        $source = & (Join-Path $PSScriptRoot 'scripts/Get-ReviewRunReport.ps1') -Transcript $ContinueFrom -Workspace $root -Traces |
            ConvertFrom-Json
        $sourceImplementer = $source.Implementer
        if (-not $source.Completed) { throw "The earlier run has not completed. RunId=$($source.RunId)" }
        if (-not $sourceImplementer.SessionId -or -not $sourceImplementer.Provider -or
            -not $sourceImplementer.Model -or -not $sourceImplementer.Effort) {
            throw "The earlier run has no implementer session to continue. RunId=$($source.RunId), Note=$($sourceImplementer.Note)"
        }
    }

    & (Join-Path $PSScriptRoot 'scripts/Invoke-ReviewPipeline.ps1') -Workspace $root -Mode $mode `
        -Feature $Feature -VcsGuide $vcsGuide -Corrections $Corrections -SourceImplementer $sourceImplementer `
        -ContinueFrom $ContinueFrom -EvidenceRoot $EvidenceRoot -Run $run
} catch {
    Write-ReviewRunFailure $run $launch $_.Exception.Message
    throw
} finally {
    $lease.Dispose()
    Send-ReviewRunNotification $run
}
