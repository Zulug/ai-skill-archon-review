# Shared provider CLI helpers and session lookup for historical Archon runs.
# Every script runs under PowerShell 7 on Windows, macOS, and Linux.
#Requires -Version 7.3

$script:ArchonUtf8 = [Text.UTF8Encoding]::new($false)

# Windows keeps looking for the native .exe only, so an npm .cmd shim earlier on PATH does not
# replace it. Elsewhere executables have no extension.
function Find-ArchonApplication([string]$Name) {
    $file = if ($IsWindows) { "$Name.exe" } else { $Name }
    $command = Get-Command $file -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { $command.Source }
}

function Get-ArchonExecutable {
    $found = Find-ArchonApplication 'archon'
    if ($found) { return $found }
    # The Archon installer records where it put the binary.
    $install = Join-Path $HOME '.archon/install.json'
    if (Test-Path -LiteralPath $install -PathType Leaf) {
        $binary = (Get-Content -LiteralPath $install -Raw -Encoding UTF8 | ConvertFrom-Json).binary
        if ($binary) { return $binary }
    }
    Join-Path $HOME ".archon/bin/$(if ($IsWindows) { 'archon.exe' } else { 'archon' })"
}

function Get-CodexExecutable {
    if ($env:CODEX_BIN_PATH) { return $env:CODEX_BIN_PATH }
    $found = Find-ArchonApplication 'codex'
    if ($found) { return $found }
    # Archon's own fallback location for the Codex binary.
    $vendor = Join-Path $HOME ".archon/vendor/codex/$(if ($IsWindows) { 'codex.exe' } else { 'codex' })"
    if (Test-Path -LiteralPath $vendor -PathType Leaf) { return $vendor }
    if ($IsWindows -and (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) {
        $app = Get-AppxPackage -Name OpenAI.Codex -ErrorAction SilentlyContinue
        if ($app) { return Join-Path $app.InstallLocation 'app\resources\codex.exe' }
    }
}

function Get-ClaudeExecutable {
    if ($env:CLAUDE_BIN_PATH) { return $env:CLAUDE_BIN_PATH }
    $found = Find-ArchonApplication 'claude'
    if ($found) { return $found }
    # Where Claude Code's native installer puts it.
    $local = Join-Path $HOME ".local/bin/$(if ($IsWindows) { 'claude.exe' } else { 'claude' })"
    if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }
}

# Returns $null when Archon has no record of the run for this workspace.
function Get-ArchonRunRecord([guid]$RunId, [string]$Workspace) {
    $archon = Get-ArchonExecutable
    if (!(Test-Path -LiteralPath $archon -PathType Leaf)) { return $null }
    # Windows PowerShell turns redirected native stderr into errors under 'Stop'.
    $runJson = & { $ErrorActionPreference = 'Continue'; & $archon workflow get $RunId.ToString() --verbose --json --cwd $Workspace 2>$null }
    if ($LASTEXITCODE -ne 0 -or !$runJson) { return $null }
    $run = ($runJson -join [Environment]::NewLine) | ConvertFrom-Json
    if ($run.id -ne $RunId -or $run.working_path -ine $Workspace) { return $null }
    $run
}

# Transcripts and bindings keep only a session ID prefix; the run record node has full IDs.
# Returns $null when the ID is missing or ambiguous.
function Find-ArchonSessionId($RunNode, $Binding) {
    if (!$Binding.sessionPreview) { return $null }
    $ids = @($RunNode.sessionIds | Where-Object {
        $_ -is [string] -and $_.StartsWith($Binding.sessionPreview, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($ids.Count -eq 1) { $ids[0] }
}

# ArgumentList passes each argument intact on every platform; .NET quotes it for Windows.
# The prompt goes over UTF-8 stdin, so its text cannot become command arguments.
function New-ArchonProviderProcessInfo([string]$Provider, [string]$Executable, [string[]]$Arguments,
    [string]$Workspace) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Executable
    $info.WorkingDirectory = $Workspace
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $script:ArchonUtf8
    $info.StandardErrorEncoding = $script:ArchonUtf8
    $info.EnvironmentVariables['PYTHONDONTWRITEBYTECODE'] = '1'
    if ($Provider -ceq 'claude') {
        $info.EnvironmentVariables.Remove('CLAUDECODE')
        # Archon's Claude steps run without the claude.ai MCP connectors. A resumed turn that
        # loads them gets a different prompt prefix and misses the session's prompt cache.
        $info.EnvironmentVariables['ENABLE_CLAUDEAI_MCP_SERVERS'] = 'false'
    }
    $info
}

function Invoke-ArchonProviderProcess([string]$Provider, [string]$Executable, [string[]]$Arguments,
    [string]$Prompt, [string]$Workspace) {
    $info = New-ArchonProviderProcessInfo $Provider $Executable $Arguments $Workspace
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $bytes = $script:ArchonUtf8.GetBytes($Prompt)
        $stdin = $process.StandardInput.BaseStream
        try {
            $stdin.Write($bytes, 0, $bytes.Length)
        } finally {
            $stdin.Close()
        }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            throw "$Provider failed to resume its original session (exit $($process.ExitCode)). $($stderr.GetAwaiter().GetResult().Trim())"
        }
        $stdout.GetAwaiter().GetResult()
    } finally {
        $process.Dispose()
    }
}

# Archon starts Codex steps without skill instructions, apps, plugins, or the MCP servers in the
# Codex config. A resumed turn needs the same settings. Otherwise Codex adds these instructions
# and tools to the session, and every call in the turn sends them.
function Get-CodexSessionSettings([string]$Workspace) {
    $settings = @('-c', 'skills.include_instructions=false', '-c', 'features.apps=false', '-c', 'features.plugins=false')
    $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $servers = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($config in @((Join-Path $codexHome 'config.toml'), (Join-Path $Workspace '.codex/config.toml'))) {
        if (!(Test-Path -LiteralPath $config -PathType Leaf)) { continue }
        $text = Get-Content -LiteralPath $config -Raw -Encoding UTF8
        foreach ($match in [regex]::Matches($text, '(?m)^\s*\[\s*mcp_servers\.(?:"([^"]+)"|([A-Za-z0-9_-]+))\s*\]')) {
            [void]$servers.Add($(if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }))
        }
    }
    foreach ($server in $servers) {
        $key = if ($server -match '^[A-Za-z0-9_-]+$') { $server } else { ConvertTo-Json -InputObject $server }
        $settings += @('-c', "mcp_servers.$key.enabled=false")
    }
    $settings
}

function Get-ArchonProviderArguments {
    param(
        [string]$Provider,
        [guid]$SessionId,
        [string]$Model,
        [string]$Effort,
        [string]$Workspace,
        [string]$Schema,
        [string]$SchemaPath,
        [switch]$Legacy,
        [switch]$WriteAccess
    )

    if ($Provider -ceq 'codex') {
        $arguments = @('--ask-for-approval', 'never', 'exec', '--skip-git-repo-check', '--json',
            '--output-schema', $SchemaPath, '--model', $Model, '-c', "model_reasoning_effort=$Effort")
        if (!$Legacy) {
            $sandbox = if ($WriteAccess) { 'workspace-write' } else { 'read-only' }
            $arguments += @('--sandbox', $sandbox)
        } elseif ($WriteAccess) {
            $arguments += @('-c', 'sandbox_mode="danger-full-access"')
        }
        $arguments += Get-CodexSessionSettings $Workspace
        if ($SessionId -ne [guid]::Empty) { $arguments += @('resume', $SessionId.ToString()) }
        return $arguments + '-'
    }
    if ($Provider -ceq 'claude') {
        $format = if ($Legacy) { 'json' } else { 'stream-json' }
        $permission = if ($Legacy) { 'bypassPermissions' } elseif ($WriteAccess) { 'acceptEdits' } else { 'plan' }
        $arguments = @('--print', '--output-format', $format, '--json-schema', $Schema,
            '--model', $Model, '--effort', $Effort, '--setting-sources', 'project,user',
            '--permission-mode', $permission, '--strict-mcp-config')
        if ($SessionId -ne [guid]::Empty) { $arguments += @('--resume', $SessionId.ToString()) }
        if (!$Legacy) {
            $arguments += @('--verbose', '--permission-prompts', 'none')
            if (!$WriteAccess) { $arguments += @('--tools', 'Read,Grep,Glob,Bash') }
        }
        return $arguments
    }
    throw "Unsupported provider. Provider=$Provider"
}

function ConvertFrom-ArchonProviderTurn([string]$Provider, [string]$Response, [guid]$SessionId, [switch]$Legacy) {
    $cost = $null
    $actualId = [guid]::Empty
    if ($Provider -ceq 'codex') {
        $events = @(foreach ($line in $Response -split '\r?\n') {
            if (![string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line }
        })
        $threads = @($events | Where-Object type -ceq 'thread.started')
        $completed = $events | Where-Object type -ceq 'turn.completed' | Select-Object -Last 1
        if ($threads.Count -ne 1 -or ![guid]::TryParseExact($threads[0].thread_id, 'D', [ref]$actualId) -or !$completed) {
            throw 'Codex did not return a completed turn with a session ID.'
        }
        $lastMessage = $events | Where-Object { $_.type -ceq 'item.completed' -and $_.item.type -ceq 'agent_message' } |
            Select-Object -Last 1
        $result = $lastMessage.item.text | ConvertFrom-Json
        $usage = $completed.usage
        $tokens = @{
            input = $usage.input_tokens
            cacheRead = $usage.cached_input_tokens
            # Missing from older Codex releases, which then show it as not reported.
            cacheWrite = $usage.cache_write_input_tokens
            output = $usage.output_tokens
            cacheReadOutput = $usage.cached_output_tokens
        }
    } elseif ($Provider -ceq 'claude') {
        $reply = if ($Legacy) { ConvertFrom-Json -InputObject $Response } else {
            foreach ($line in $Response -split '\r?\n') {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $event = ConvertFrom-Json -InputObject $line
                if ($event.type -ceq 'result') { $event }
            }
        }
        if (@($reply).Count -ne 1 -or $reply.is_error -or $reply.subtype -cne 'success' -or
            ![guid]::TryParseExact($reply.session_id, 'D', [ref]$actualId)) {
            throw 'Claude did not return a completed turn with a session ID.'
        }
        $result = $reply.structured_output
        $usage = $reply.usage
        $inputTotal = $null
        if ($null -ne $usage.input_tokens -and $null -ne $usage.cache_read_input_tokens -and
            $null -ne $usage.cache_creation_input_tokens) {
            $inputTotal = $usage.input_tokens + $usage.cache_read_input_tokens + $usage.cache_creation_input_tokens
        }
        $tokens = @{
            input = $inputTotal
            cacheRead = $usage.cache_read_input_tokens
            cacheWrite = $usage.cache_creation_input_tokens
            output = $usage.output_tokens
            cacheReadOutput = $usage.cache_read_output_tokens
        }
        $cost = $reply.total_cost_usd
    } else {
        throw "Unsupported provider. Provider=$Provider"
    }
    if ($SessionId -ne [guid]::Empty -and $actualId -ne $SessionId) {
        throw "$Provider returned a different session. Expected=$SessionId Actual=$actualId"
    }

    [pscustomobject]@{
        Result = $result
        SessionId = $actualId.ToString()
        Tokens = $tokens
        CostUsd = $cost
    }
}

# The historical workflow's continuation uses the same CLI adapter.
function Invoke-ArchonSessionTurn {
    param(
        [Parameter(Mandatory)][string]$Provider,
        [Parameter(Mandatory)][guid]$SessionId,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][string]$Effort,
        [Parameter(Mandatory)][string]$Workspace,
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][string]$Schema,
        [Parameter(Mandatory)][string]$SchemaDirectory,
        [string]$ClaudeExecutable,
        [switch]$WriteAccess
    )

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $schemaPath = $null
    try {
        $executable = if ($Provider -ceq 'codex') {
            [void][IO.Directory]::CreateDirectory($SchemaDirectory)
            $schemaPath = Join-Path $SchemaDirectory "session-turn-$([guid]::NewGuid()).schema.json"
            [IO.File]::WriteAllText($schemaPath, $Schema, $script:ArchonUtf8)
            Get-CodexExecutable
        } elseif ($Provider -ceq 'claude') {
            if ($ClaudeExecutable) { $ClaudeExecutable } else { Get-ClaudeExecutable }
        }
        if (!$executable) { throw "No executable configured for $Provider." }
        $arguments = Get-ArchonProviderArguments -Provider $Provider -SessionId $SessionId -Model $Model `
            -Effort $Effort -Workspace $Workspace -Schema $Schema -SchemaPath $schemaPath -Legacy -WriteAccess:$WriteAccess
        $response = Invoke-ArchonProviderProcess $Provider $executable $arguments $Prompt $Workspace
        $result = ConvertFrom-ArchonProviderTurn $Provider $response $SessionId -Legacy
        $result | Add-Member -NotePropertyName DurationMs -NotePropertyValue $timer.ElapsedMilliseconds -PassThru
    } finally {
        if ($schemaPath -and [IO.File]::Exists($schemaPath)) { Remove-Item -LiteralPath $schemaPath -Force }
    }
}
