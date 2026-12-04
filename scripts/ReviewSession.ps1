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

# Antigravity CLI runs Gemini models.
function Get-AgyExecutable {
    if ($env:AGY_BIN_PATH) { return $env:AGY_BIN_PATH }
    $found = Find-ProviderApplication 'agy'
    if ($found) { return $found }
    if (!$IsWindows) { return }
    # Where the script installer and winget put it. Without symlink rights, winget leaves it in
    # its package folder.
    foreach ($candidate in @((Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\agy.exe'))) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    $packages = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    Get-ChildItem -LiteralPath $packages -Directory -Filter 'Google.AntigravityCLI_*' -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'agy.exe' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
}

function Get-ReviewProviderExecutable([string]$Provider) {
    switch -CaseSensitive ($Provider) {
        'codex' { Get-CodexExecutable }
        'claude' { Get-ClaudeExecutable }
        'agy' { Get-AgyExecutable }
        default { throw "Unsupported provider. Provider=$Provider" }
    }
}

# Reviewer permissions for agy. The file-writing tool, MCP tools, and web access are denied.
# Commands run in auto mode, so the read-only prompt is what keeps them from writing.
$script:AgyReviewerSettings = ConvertTo-Json -Compress -Depth 5 -InputObject @{
    permissions = @{ deny = @('write_file(*)', 'mcp(*)', 'read_url(*)', 'execute_url(*)') }
}

# Each provider reads the prompt from UTF-8 stdin. agy reads it as one stream-json message.
function Get-ReviewProviderInput([string]$Provider, [string]$Prompt) {
    if ($Provider -ceq 'agy') {
        $message = ConvertTo-Json -Compress -Depth 5 -InputObject @{ event = 'user'; message = @{ content = $Prompt } }
        return $message + "`n"
    }
    $Prompt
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
    if ($Provider -ceq 'agy') {
        if ($WriteAccess) { throw 'The agy provider runs reviewers only.' }
        # Print mode runs in auto mode. Where Windows supports it, the terminal sandbox blocks
        # network access and writes to .git for commands.
        $arguments = @('--input-format', 'stream-json', '--output-format', 'stream-json',
            '--model', $Model, '--effort', $Effort, '--json-schema', $SchemaPath,
            '--disable-slash-commands', '--sandbox', '--settings', $script:AgyReviewerSettings)
        if ($SessionId -ne [guid]::Empty) { $arguments += @('--conversation', $SessionId.ToString()) }
        return $arguments
    }
    throw "Unsupported provider. Provider=$Provider"
}

function Get-CodexUsageReset([string]$Message, [datetimeoffset]$FailedAt, [TimeZoneInfo]$TimeZone) {
    if ($Message -notmatch 'try again at\s+(\d{1,2}:\d{2}\s+[AP]M)\b') { return }
    $clock = [DateTime]::MinValue
    if (![DateTime]::TryParseExact($Matches[1], 'h:mm tt', [cultureinfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$clock)) { return }

    $local = [TimeZoneInfo]::ConvertTime($FailedAt, $TimeZone)
    for ($day = 0; $day -le 2; $day++) {
        $candidate = $local.Date.AddDays($day).Add($clock.TimeOfDay)
        if ($TimeZone.IsInvalidTime($candidate)) { continue }
        $offsets = if ($TimeZone.IsAmbiguousTime($candidate)) { $TimeZone.GetAmbiguousTimeOffsets($candidate) }
            else { $TimeZone.GetUtcOffset($candidate) }
        $reset = $offsets | ForEach-Object { [datetimeoffset]::new($candidate, $_) } |
            Where-Object { $_ -gt $FailedAt } | Sort-Object | Select-Object -First 1
        if ($reset) { return $reset.ToString('o') }
    }
}

function Get-ReviewProviderFailure {
    param(
        [string]$Provider, [string]$Model, [string]$Response, [string]$Stderr, [int]$ExitCode,
        [string]$FallbackMessage, [datetimeoffset]$FailedAt = [datetimeoffset]::UtcNow,
        [TimeZoneInfo]$TimeZone = [TimeZoneInfo]::Local
    )

    $failure = @{ reason = 'provider_error'; provider = $Provider; model = $Model; exit_code = $ExitCode }
    $messages = [Collections.Generic.List[string]]::new()
    $completed = $malformed = $reportedError = $modelRan = $false
    $codexError = $codexFailed = $null
    $codexMessages = [Collections.Generic.List[string]]::new()
    $structuredOutputError = $false
    $structuredOutputMessage = $null
    foreach ($line in $Response -split '\r?\n') {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        catch {
            $malformed = $true
            continue
        }
        $detail = switch ($Provider) {
            'codex' {
                if ($event.type -eq 'error') {
                    $codexError = $event
                    if ($event.message) { $codexMessages.Add($event.message.Trim()) }
                }
                if ($event.type -eq 'turn.failed') {
                    $codexFailed = $event
                    if ($event.error.message) { $codexMessages.Add($event.error.message.Trim()) }
                }
                if ($event.type -eq 'turn.completed') { $completed = $true }
                if ($event.type -like 'item.*') { $modelRan = $true }
            }
            'claude' {
                if ($event.type -eq 'rate_limit_event' -and $event.rate_limit_info.status -eq 'rejected') {
                    $failure.reason = 'usage_limit'
                    $limit = $event.rate_limit_info
                    $failure.Remove('limit_window')
                    $failure.Remove('resets_at')
                    if ($limit.rateLimitType) { $failure.limit_window = $limit.rateLimitType }
                    $seconds = 0L
                    if ([long]::TryParse($limit.resetsAt, [ref]$seconds) -and $seconds -ge 0 -and $seconds -le 253402300799) {
                        $failure.resets_at = [datetimeoffset]::FromUnixTimeSeconds($seconds).ToString('o')
                    }
                }
                if ($event.type -eq 'result') {
                    if ($event.is_error -or $event.subtype -ne 'success') {
                        $reportedError = $true
                        $event.errors; $event.error; $event.error.message; $event.message; $event.result
                    } else { $completed = $true }
                }
                if ($event.type -eq 'assistant') { $modelRan = $true }
            }
            'agy' {
                if ($event.event -eq 'result' -and $event.result.status -eq 'ERROR') {
                    $reportedError = $true
                    $event.result.error; $event.result.error.message; $event.result.message
                }
                if ($event.event -eq 'result' -and $event.result.status -eq 'SUCCESS') { $completed = $true }
                if ($event.event -eq 'result' -and $event.result.num_turns -gt 0) { $modelRan = $true }
            }
        }
        $eventMessages = @($detail | Where-Object { $_ -is [string] -and $_.Trim() })
        if ($Provider -eq 'claude' -and $event.type -eq 'result' -and $event.subtype -eq 'error_max_structured_output_retries') {
            $structuredOutputError = $true
            $structuredOutputMessage = $eventMessages | Select-Object -First 1
        } else {
            foreach ($message in $eventMessages) { $messages.Add($message.Trim()) }
        }
    }
    if ($Provider -eq 'codex') {
        $reportedError = $null -ne $codexFailed -or (!$completed -and $null -ne $codexError)
        if ($reportedError) {
            $message = if ($codexFailed.error.message) { $codexFailed.error.message } else { $codexError.message }
            if ($message) { $messages.Add($message.Trim()) }
        }
    }
    $providerMessage = $messages | Select-Object -First 1
    $usagePattern = switch ($Provider) {
        'codex' { '\busage limit\b' }
        'claude' { '\b(?:usage limit|hit your limit)\b' }
        'agy' { '\b(?:quota|RESOURCE_EXHAUSTED|rate limit|usage limit)\b' }
    }
    $diagnostics = @(if ($Provider -eq 'codex' -and $reportedError) { $codexMessages } else { $messages })
    $usageCandidates = $diagnostics
    if ($Stderr.Trim()) {
        $messages.Add($Stderr.Trim())
        $diagnostics += $Stderr.Trim()
        if (!$completed -and $Provider -ne 'claude' -and $Stderr -match $usagePattern) {
            $usageCandidates += $Stderr.Trim()
        }
    }
    $usageMessages = @($usageCandidates | Where-Object { $_ -match $usagePattern })
    $setupMessage = $diagnostics | Where-Object {
        $_ -match '(?:invalid|unsupported|unknown|unrecognized) (?:model|effort)\b|\bmodel\b.*(?:conflicts with --effort|is not supported|is not available|not found)|(?:unexpected|unknown|unrecognized) (?:argument|option)' -or
            ($Provider -eq 'codex' -and $_ -match '\b(?:model_reasoning_effort|Error loading config\.toml)\b')
    } | Select-Object -First 1
    if ($failure.reason -eq 'usage_limit' -or $usageMessages.Count) {
        $failure.reason = 'usage_limit'
        $failure.message = if ($usageMessages.Count) { $usageMessages[0] } elseif ($providerMessage) { $providerMessage }
            else { 'The provider rejected the request because the usage limit was reached.' }
        if ($Provider -eq 'codex') {
            foreach ($message in $usageCandidates) {
                if ($message -notmatch '\btry again at\b') { continue }
                $failure.message = $message
                $reset = Get-CodexUsageReset $message $FailedAt $TimeZone
                if ($reset) {
                    $failure.resets_at = $reset
                    break
                }
            }
        }
    } elseif ($structuredOutputError) {
        $failure.reason = 'invalid_output'
        $failure.message = if ($structuredOutputMessage) { $structuredOutputMessage.Trim() } else { $FallbackMessage }
    } elseif (!$completed -and !$modelRan -and $setupMessage) {
        $failure.reason = 'setup'
        $failure.message = $setupMessage
    } elseif ($ExitCode -eq 0 -and !$reportedError -and ($completed -or $malformed)) {
        $failure.reason = 'invalid_output'
        $failure.message = $FallbackMessage
    } else {
        $failure.message = if ($messages.Count) { $messages[0] } else { $FallbackMessage }
    }
    $failure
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
    } elseif ($Provider -ceq 'agy') {
        $reply = foreach ($line in $Response -split '\r?\n') {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $event = ConvertFrom-Json -InputObject $line
            if ($event.event -ceq 'result') { $event.result }
        }
        if (@($reply).Count -ne 1 -or $reply.status -cne 'SUCCESS' -or
            ![guid]::TryParseExact($reply.conversation_id, 'D', [ref]$actualId)) {
            throw 'agy did not return a completed turn with a session ID.'
        }
        $result = $reply.structured_output
        # Usage is the conversation's total so far. input_tokens excludes cache reads, and
        # output_tokens includes thinking. Gemini's implicit caching has no cache writes.
        $usage = $reply.usage
        $tokens = @{
            input = $(if ($null -ne $usage.input_tokens -and $null -ne $usage.cache_read_tokens) {
                $usage.input_tokens + $usage.cache_read_tokens })
            cacheRead = $usage.cache_read_tokens
            cacheWrite = 0
            output = $usage.output_tokens
            cacheReadOutput = $null
        }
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
