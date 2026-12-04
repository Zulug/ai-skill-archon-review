#Requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Implement')]
param(
    [string]$Workspace = (Get-Location).Path,
    # In continue mode, the original request the reviewers check the changes against.
    [Parameter(Mandatory, ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(Mandatory, ParameterSetName = 'Continue')]
    [string]$Feature,
    [Parameter(Mandatory, ParameterSetName = 'Review')][switch]$ReviewPending,
    # The transcript of an earlier run in this workspace whose implementer session applies the
    # corrections before the review: the run that implemented, or a later continue run.
    [Parameter(Mandatory, ParameterSetName = 'Continue')][string]$ContinueFrom,
    [Parameter(Mandatory, ParameterSetName = 'Continue')][string]$Corrections,
    [Parameter(Mandatory, ParameterSetName = 'Resume')][string]$ResumeFrom,
    # Git only: also review commits since the branch split from this revision, such as main.
    [Parameter(ParameterSetName = 'Implement')]
    [Parameter(ParameterSetName = 'Review')]
    [Parameter(ParameterSetName = 'Continue')]
    [string]$Base,
    [string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs'),
    [guid]$RunId = [guid]::NewGuid()
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/ReviewRun.ps1')

$mode = switch ($PSCmdlet.ParameterSetName) { 'Review' { 'review' } 'Continue' { 'continue' } default { 'implement' } }
$workspacePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Workspace)
$resume = if ($ResumeFrom) { Get-ReviewResume $ResumeFrom $workspacePath }
if ($resume) {
    if ($RunId.ToString('D') -in $resume.Source.RoundEvents.workflow_id) {
        throw 'Use a new run ID to resume a paused run.'
    }
    $start = $resume.Source.Start
    $mode = $start.mode
    $Feature = $start.feature
    $Corrections = $start.corrections
    $ContinueFrom = $start.continue_from
    $ResumeFrom = $resume.Source.Path
}
$run = Get-ReviewRunPaths $RunId $EvidenceRoot
$launch = @{ Workspace = $workspacePath; Mode = $mode; Feature = $Feature; ContinueFrom = $ContinueFrom; ResumeFrom = $ResumeFrom }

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
    if ($resume) {
        $vcsGuide = $start.vcs_guide
    } elseif (Test-Path -LiteralPath (Join-Path $root '.plastic') -PathType Container) {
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
    $continuation = @{}
    if ($mode -eq 'continue') {
        if ([string]::IsNullOrWhiteSpace($Corrections)) { throw 'Supply the corrections for the implementer.' }
        $continuation = Get-ReviewContinuation $ContinueFrom $root
    }

    & (Join-Path $PSScriptRoot 'scripts/Invoke-ReviewPipeline.ps1') @continuation -Workspace $root -Mode $mode `
        -Feature $Feature -VcsGuide $vcsGuide -Corrections $Corrections `
        -ContinueFrom $ContinueFrom -Resume $resume -EvidenceRoot $EvidenceRoot -Run $run
} catch {
    Write-ReviewRunFailure $run $launch $_.Exception.Message $_.Exception.Data['ReviewFailure']
    throw
} finally {
    $lease.Dispose()
}
