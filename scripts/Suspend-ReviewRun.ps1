#Requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$RunId,
    [string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReviewRun.ps1')

$run = Get-ReviewRunPaths $RunId $EvidenceRoot
if (![IO.Directory]::Exists($run.Directory)) { throw "Run directory does not exist. RunId=$($run.RunId)" }

$ended = [IO.File]::Exists($run.Terminal) -or (Test-ReviewLauncherEnded $run)

$result = 'requested'
if ($ended) {
    $result = 'ended'
} elseif ([IO.File]::Exists($run.PauseRequest)) {
    $result = 'already_requested'
} else {
    try {
        [IO.File]::Open($run.PauseRequest, 'CreateNew', 'Write', 'None').Dispose()
    } catch [IO.IOException] {
        if (![IO.File]::Exists($run.PauseRequest)) { throw }
        $result = 'already_requested'
    }
}
ConvertTo-Json -InputObject ([ordered]@{ RunId = $run.RunId; Result = $result }) -Compress
