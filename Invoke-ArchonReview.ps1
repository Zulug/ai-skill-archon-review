# PowerShell 7.3 passes native command arguments intact on Windows, macOS, and Linux. Windows
# PowerShell strips quotes from them, which would corrupt the feature, corrections, and
# implementer session inputs passed to Archon.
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
    # Git only: also review commits since the branch split from this revision, such as main.
    [string]$Base
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\ArchonSession.ps1')
$root = (Get-Item -LiteralPath $Workspace).FullName

# Windows PowerShell turns native stderr into errors under 'Stop', so probe git leniently.
function Invoke-Git([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & git -C $root @Arguments 2>$null
    if ($LASTEXITCODE -eq 0) { ($output | Select-Object -First 1) }
}

# Check Plastic first: a Plastic workspace can also contain an empty .git folder.
if (Test-Path -LiteralPath (Join-Path $root '.plastic') -PathType Container) {
    if ($Base) { throw 'Use -Base only in a git repository.' }
    $vcsGuide = 'This is a Plastic SCM workspace; review its pending changes. List them with ' +
        'cm status --all --xml. Use cm cat to read base revisions and compare them with the current files ' +
        'in memory. Do not use cm diff with a workspace file path, because it opens a graphical diff.'
} else {
    $topLevel = Invoke-Git @('rev-parse', '--show-toplevel')
    if (-not $topLevel -or [IO.Path]::GetFullPath($topLevel).TrimEnd('\', '/') -ine $root.TrimEnd('\', '/')) {
        throw 'Use the root of a Plastic workspace or a git repository.'
    }
    if ($Base) {
        if ($Base.StartsWith('-')) { throw "Use a revision name for -Base. Base=$Base" }
        $mergeBase = Invoke-Git @('merge-base', 'HEAD', $Base)
        if (-not $mergeBase) { throw "The base revision has no merge base with HEAD. Base=$Base" }
        $vcsGuide = "This is a git repository; review every change since its merge base $mergeBase with $Base, " +
            "committed and uncommitted. git --no-pager diff $mergeBase shows tracked changes against it, " +
            "git --no-pager log $mergeBase..HEAD lists the commits, and git status --porcelain -uall shows " +
            "untracked files. Use git show ${mergeBase}:<path> for base versions."
    } else {
        $vcsGuide = 'This is a git repository; review its uncommitted changes. git status --porcelain -uall ' +
            'lists them, including untracked files, and git --no-pager diff HEAD shows the tracked changes. ' +
            'Use git show HEAD:<path> for base versions.'
    }
    # Claude Code's code-review skill works from git, so Plastic keeps the plain review.
    $claudeReviewMethod = 'Run the code-review skill at level high on exactly these changes, choosing its ' +
        'target to match them. Do not pass --fix or --comment. Use its findings as your review: verify each ' +
        'one, drop any you can show to be false, and add only missed issues you can support with evidence. ' +
        'Set priorities with the scale below, not its own labels: a nit that violates the project''s ' +
        'guidelines or instruction files is P1, and other nits are P3.'
}
# Codex's bundled review-agent skill does not depend on the version control system, but it is
# loaded only when named. The reviewer finds the changes with the guide above, not the
# skill's git commands, and the rules below override its filter and priorities.
$codexReviewMethod = 'Run the $review-agent skill on exactly these changes, finding them with the ' +
    'commands above instead of the git commands in the skill. Use its findings as your review: verify ' +
    'each one, drop any you can show to be false, and add only missed issues you can support with ' +
    'evidence. Where the rules below differ from the skill, follow the rules below: a violation of the ' +
    'project''s guidelines or instruction files is a finding even when the skill would call it a style ' +
    'nit, and priorities follow the scale below, not the skill''s definitions.'

$archon = Get-ArchonExecutable
if (-not (Test-Path -LiteralPath $archon -PathType Leaf)) { throw 'Archon is not installed.' }

if ([string]::IsNullOrWhiteSpace($Feature)) {
    if (-not $ReviewPending) { throw 'Supply a feature description.' }
    $Feature = if ($Base) { "Review the changes since $Base for actionable issues." }
        else { 'Review the existing uncommitted changes for actionable issues.' }
}
$mode = switch ($PSCmdlet.ParameterSetName) { 'Review' { 'review' } 'Continue' { 'continue' } default { 'implement' } }
$settings = Join-Path $PSScriptRoot 'models.yaml'
$crossCheckRunner = Join-Path $PSScriptRoot 'scripts\Resume-ArchonReviewer.ps1'

# The continuation resumes the session with the provider, model, and effort the earlier run
# recorded, so a models.yaml change after that run does not switch the implementer.
$implementerSession = $null
if ($mode -eq 'continue') {
    if ([string]::IsNullOrWhiteSpace($Corrections)) { throw 'Supply the corrections for the implementer.' }
    $source = & (Join-Path $PSScriptRoot 'scripts\Get-ArchonRunReport.ps1') -Transcript $ContinueFrom -Workspace $root |
        ConvertFrom-Json
    $sourceImplementer = $source.Implementer
    if (-not $source.Completed) { throw "The earlier run has not completed. RunId=$($source.RunId)" }
    if (-not $sourceImplementer.SessionId -or -not $sourceImplementer.Provider) {
        throw "The earlier run has no implementer session to continue. RunId=$($source.RunId), Note=$($sourceImplementer.Note)"
    }
    $implementerSession = ConvertTo-Json -Compress -Depth 6 -InputObject @{
        provider = $sourceImplementer.Provider
        model = $sourceImplementer.Model
        effort = $sourceImplementer.Effort
        session_id = $sourceImplementer.SessionId
        prior_tokens = $sourceImplementer.SessionUsage.Tokens
        prior_cost_usd = $sourceImplementer.SessionUsage.CostUsd
    }
}

# Stop before any agent runs when a provider this run uses cannot be found; the cross-check and
# continue runners resume sessions with these same executables.
$providers = @([regex]::Matches((Get-Content -LiteralPath $settings -Raw -Encoding UTF8), 'provider:\s*([\w-]+)') |
    ForEach-Object { $_.Groups[1].Value })
if ($implementerSession) { $providers += $sourceImplementer.Provider }
$codex = Get-CodexExecutable
$claude = Get-ClaudeExecutable
if ('codex' -in $providers -and !$codex) {
    throw 'Codex is not installed. Install the Codex CLI or set CODEX_BIN_PATH.'
}
if ('claude' -in $providers -and !$claude) {
    # Archon also accepts the path from its config, and records it for the runners.
    $configured = @((Join-Path $HOME '.archon/config.yaml'), (Join-Path $root '.archon/config.yaml')) | Where-Object {
        (Test-Path -LiteralPath $_ -PathType Leaf) -and
        (Get-Content -LiteralPath $_ -Raw -Encoding UTF8) -match '(?m)^\s*claudeBinaryPath:\s*\S'
    }
    if (!$configured) { throw 'Claude Code is not installed. Install the Claude Code CLI or set CLAUDE_BIN_PATH.' }
}

$priorCodex = $env:CODEX_BIN_PATH
$priorClaude = $env:CLAUDE_BIN_PATH
$priorBytecode = $env:PYTHONDONTWRITEBYTECODE
$priorPath = $env:PATH
try {
    # Agents that run Python to check code would leave __pycache__ folders in the workspace,
    # including the read-only reviewers. Every agent Archon starts inherits this.
    $env:PYTHONDONTWRITEBYTECODE = '1'
    # Compiled Archon builds find the provider CLIs only through these variables or their config.
    if (-not $priorCodex -and $codex) { $env:CODEX_BIN_PATH = $codex }
    if (-not $priorClaude -and $claude) { $env:CLAUDE_BIN_PATH = $claude }
    # On Windows, Archon runs bash nodes with Git Bash.
    if ($IsWindows) {
        $git = (Get-Command git.exe -ErrorAction Stop).Source
        $gitBin = Join-Path (Split-Path (Split-Path $git)) 'bin'
        if (Test-Path -LiteralPath (Join-Path $gitBin 'bash.exe')) {
            $env:PATH = "$gitBin$([IO.Path]::PathSeparator)$priorPath"
        }
    }

    # The workflow definition stays in the skill, so the workspace gets no .archon folder.
    $inputs = @('--input', "feature=$Feature", '--input', "mode=$mode", '--input', "vcs_guide=$vcsGuide",
        '--input', "cross_check_runner=$crossCheckRunner")
    $inputs += @('--input', "codex_review_method=$codexReviewMethod")
    if ($claudeReviewMethod) { $inputs += @('--input', "claude_review_method=$claudeReviewMethod") }
    if ($implementerSession) {
        $inputs += @('--input', "corrections=$Corrections", '--input', "implementer_session=$implementerSession",
            '--input', "continue_runner=$(Join-Path $PSScriptRoot 'scripts\Resume-ArchonImplementer.ps1')")
    }
    & $archon workflow run feature-review --folder --cwd $root --config $settings `
        --workflow-source $PSScriptRoot @inputs
    if ($LASTEXITCODE -ne 0) { throw 'The Archon workflow failed. Inspect the run before continuing.' }
} finally {
    $env:CODEX_BIN_PATH = $priorCodex
    $env:CLAUDE_BIN_PATH = $priorClaude
    $env:PYTHONDONTWRITEBYTECODE = $priorBytecode
    $env:PATH = $priorPath
}
