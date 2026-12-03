# Shared provider CLI helpers.
#Requires -Version 7.3

$script:ReviewUtf8 = [Text.UTF8Encoding]::new($false)

# Windows keeps looking for the native .exe only, so an npm .cmd shim earlier on PATH does not
# replace it. Elsewhere executables have no extension.
function Find-ProviderApplication([string]$Name) {
    $file = if ($IsWindows) { "$Name.exe" } else { $Name }
    $command = Get-Command $file -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { $command.Source }
}

function Get-CodexExecutable {
    if ($env:CODEX_BIN_PATH) { return $env:CODEX_BIN_PATH }
    $found = Find-ProviderApplication 'codex'
    if ($found) { return $found }
    if ($IsWindows -and (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) {
        $app = Get-AppxPackage -Name OpenAI.Codex -ErrorAction SilentlyContinue
        if ($app) { return Join-Path $app.InstallLocation 'app\resources\codex.exe' }
    }
}

function Get-ClaudeExecutable {
    if ($env:CLAUDE_BIN_PATH) { return $env:CLAUDE_BIN_PATH }
    $found = Find-ProviderApplication 'claude'
    if ($found) { return $found }
    # Where Claude Code's native installer puts it.
    $local = Join-Path $HOME ".local/bin/$(if ($IsWindows) { 'claude.exe' } else { 'claude' })"
    if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }
}

# ArgumentList passes each argument intact on every platform; .NET quotes it for Windows.
# The prompt goes over UTF-8 stdin, so its text cannot become command arguments.
function New-ReviewProviderProcessInfo([string]$Provider, [string]$Executable, [string[]]$Arguments,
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
    $info.StandardOutputEncoding = $script:ReviewUtf8
    $info.StandardErrorEncoding = $script:ReviewUtf8
    $info.EnvironmentVariables['PYTHONDONTWRITEBYTECODE'] = '1'
    $info.EnvironmentVariables.Remove('FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS') | Out-Null
    if ($Provider -ceq 'claude') {
        $info.EnvironmentVariables.Remove('CLAUDECODE')
        # Keep the Claude prompt prefix consistent across fresh and resumed turns.
        $info.EnvironmentVariables['ENABLE_CLAUDEAI_MCP_SERVERS'] = 'false'
        $info.EnvironmentVariables['CLAUDE_CODE_DISABLE_BACKGROUND_TASKS'] = '1'
    }
    $info
}

# Keep skill instructions, apps, plugins, and configured MCP servers disabled on every turn.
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

function Get-ReviewProviderArguments {
    param(
        [string]$Provider,
        [guid]$SessionId,
        [string]$Model,
        [string]$Effort,
        [string]$Workspace,
        [string]$Schema,
        [string]$SchemaPath,
        [switch]$WriteAccess,
        [switch]$FullAccess
    )

    if ($Provider -ceq 'codex') {
        $arguments = @('--ask-for-approval', 'never', 'exec', '--skip-git-repo-check', '--json',
            '--output-schema', $SchemaPath, '--model', $Model, '-c', "model_reasoning_effort=$Effort")
        $sandbox = if (!$WriteAccess) { 'read-only' }
            elseif ($FullAccess) { 'danger-full-access' }
            else { 'workspace-write' }
        $arguments += @('--sandbox', $sandbox)
        $arguments += Get-CodexSessionSettings $Workspace
        if ($SessionId -ne [guid]::Empty) { $arguments += @('resume', $SessionId.ToString()) }
        return $arguments + '-'
    }
    if ($Provider -ceq 'claude') {
        $permission = if (!$WriteAccess) { 'plan' }
            elseif ($FullAccess) { 'bypassPermissions' }
            else { 'acceptEdits' }
        $arguments = @('--print', '--output-format', 'stream-json', '--json-schema', $Schema,
            '--model', $Model, '--effort', $Effort, '--setting-sources', 'project,user',
            '--permission-mode', $permission, '--strict-mcp-config')
        if ($SessionId -ne [guid]::Empty) { $arguments += @('--resume', $SessionId.ToString()) }
        $arguments += @('--verbose', '--permission-prompts', 'none')
        if (!$WriteAccess) { $arguments += @('--tools', 'Read,Grep,Glob,Bash') }
        return $arguments
    }
    throw "Unsupported provider. Provider=$Provider"
}

function ConvertFrom-ReviewProviderTurn([string]$Provider, [string]$Response, [guid]$SessionId) {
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
        $replies = @(foreach ($line in $Response -split '\r?\n') {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $event = ConvertFrom-Json -InputObject $line
            if ($event.type -ceq 'result') { $event }
        })
        if (!$replies.Count -or ![guid]::TryParseExact($replies[0].session_id, 'D', [ref]$actualId)) {
            throw 'Claude did not return a completed turn with a session ID.'
        }

        # Usage is per result. Cost is cumulative.
        $usageFields = @{
            uncachedInput = 'input_tokens'
            cacheRead = 'cache_read_input_tokens'
            cacheWrite = 'cache_creation_input_tokens'
            output = 'output_tokens'
            cacheReadOutput = 'cache_read_output_tokens'
        }
        $tokens = @{}
        foreach ($field in $usageFields.Keys) { $tokens[$field] = 0L }
        foreach ($reply in $replies) {
            $replyId = [guid]::Empty
            if ($reply.is_error -or $reply.subtype -cne 'success' -or
                ![guid]::TryParseExact($reply.session_id, 'D', [ref]$replyId) -or $replyId -ne $actualId) {
                throw 'Claude did not return a completed turn with a session ID.'
            }
            foreach ($field in $usageFields.Keys) {
                $count = $reply.usage.($usageFields[$field])
                if ($null -eq $count) { $tokens[$field] = $null }
                elseif ($null -ne $tokens[$field]) { $tokens[$field] += $count }
            }
        }
        $tokens.input = if ($null -ne $tokens.uncachedInput -and $null -ne $tokens.cacheRead -and $null -ne $tokens.cacheWrite) {
            $tokens.uncachedInput + $tokens.cacheRead + $tokens.cacheWrite
        }
        $tokens.Remove('uncachedInput')
        $result = $replies[-1].structured_output
        $cost = $replies[-1].total_cost_usd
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
