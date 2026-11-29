# Codex prompt cache handover

First-request cache misses remain unresolved. The dev clone uses `codex exec resume`. The installed
archon-review skill has the uncommitted app-server continuation prototype used in the second
smoke test.

The measurements are from 2026-11-29. They used Codex 0.171.0-alpha.13.2 (the desktop app's
`codex.exe`), gpt-6.2-sol, Archon 0.14.0, and ChatGPT sign-in.

## The problem

- **Implementer continuation.** `scripts/Resume-ArchonImplementer.ps1` resumes the original
  implementer thread. The first model request missed in both smoke tests. The next request in
  each turn hit.
- **Cross-check.** Archon forks the review thread. Most Codex forks in the smoke tests missed
  on their first request. One fork read 14,208 cached tokens.

The Claude fork in run `9b2b0ae5` read 30,894 of 30,896 input tokens from cache.

## Cost

These runs counted toward ChatGPT plan limits. A miss can add latency on the first request.

- Earlier implementer continuations sent about 35–60K input tokens on the first request. Each
  smoke test sent about 16K. Input grows with the retained implementation history.
- Each Codex cross-check can send the full review context uncached. Earlier runs sent about
  20–60K input tokens per fork. The smoke tests sent about 17K per fork.

## How Archon and the runner start Codex

Archon's Codex provider is bundled in `~/.archon/plugins/archon-provider-codex.exe`.

- Archon drives `codex app-server` over stdio JSON-RPC, with client name `archon`. A fresh node
  calls `thread/start`. A named resume calls `thread/fork` when `forkSession` is set, otherwise
  `thread/resume`. The workflow's named resumes always fork.
- The thread request sets `sandbox: "danger-full-access"`, `approvalPolicy: "never"`, the model, and a
  `config` object. For our nodes that config sets
  `sandbox_workspace_write.network_access = true` and disables every MCP server from the Codex
  config. It also sets `features.apps = false` and `features.plugins = false`, and in some
  cases `skills.include_instructions = false`.
- The turn request includes the prompt, `effort`, and `outputSchema`. Archon builds the schema
  from the node's `output_format` and leaves `cyberAccessProgram` unset.

The dev clone's continue runner (`Invoke-ArchonSessionTurn` in `scripts/ArchonSession.ps1`) runs
`codex exec --json --output-schema <file> --model <m> -c model_reasoning_effort=<e>
-c sandbox_mode="danger-full-access" <Get-CodexSessionSettings> resume <thread> -`.

The app-server prototype uses Archon's client name and thread settings. It calls `initialize`,
`thread/resume`, and `turn/start` over stdio. It supplies the output schema and effort on the
turn and leaves the access program unset.

## Evidence

- Codex rollouts in `~/.codex/sessions/2026/11/29/` and `~/.codex/archived_sessions/`. Each
  turn's `turn_context` records its settings. Each `token_count` event with new cumulative
  usage gives the request's input and cached tokens in `last_token_usage`.
- Codex's log database `~/.codex/logs_2.sqlite` holds `feedback_tags` when available. These
  include the model, sandbox, auth mode, and feature flags.

### Implementer continuation smoke tests

Each test ran an implementation and its first continuation in a fresh scratch repository. All
roles used gpt-6.2-sol at medium effort. Both continuations completed in their original thread.
The figures below are from individual model requests in the implementer continuation.

| Continuation method | First request cached / input | Second request cached / input |
|---|---:|---:|
| `codex exec resume` with `-c features.cli_daybreak=false` | 0 / 16,055 | 15,872 / 16,372 |
| App-server `thread/resume` with Archon's settings | 0 / 16,049 | 15,872 / 16,345 |

- **CLI test.** Continuation run `46f722ea-4bf7-45e4-bf7f-cadb156460ea`, implementer thread
  `01a22936-d108-79b3-b70f-3df4831cfae5`. The flag left `cyber_access_program` unset, matching
  the original Archon turn.
- **App-server test.** Continuation run `c499615c-55f1-465a-b76a-60da585727d0`, implementer
  thread `01a22940-ca89-7b62-b442-c6b1170490fe`. The access program was unset in both turns.
  The recorded `turn_context` differed only in turn IDs, and all 222 recorded feature tags
  matched.

### Earlier continuation observations

Before the smoke tests, Archon turns recorded an unset `cyber_access_program`. The sampled
`codex exec` turns recorded `standard` with the flag omitted. App-server `turn/start` accepts
`cyberAccessProgram`. Archon leaves it unset. Codex can send the program in the
`x-codex-cyber-access-program` header and the `access_programs` request field.

| Boundary between turns of one thread | Sessions | First request of the later turn |
|---|---|---|
| Archon turn → `codex exec` turn | 21 | 20 fully uncached. One read 13,952 of 44,761. |
| `codex exec` turn → `codex exec` turn | 2 (5 boundaries) | all hit, 96–98% cached, after gaps of up to 9 min |

In implementer session `01a226f1`, turn 2 (first continue) read 0 of 61,658 from cache.
Turns 3, 4, and 5 read 64,896 of 66,745, 68,224 of 70,114, and 71,552 of 73,755.

Nineteen of the 21 sessions are review sessions resumed by the old cross-check script, which also
changed the sandbox to `workspace-write` and used another output schema. The two continue
sessions (`01a226f1`, `01a2284a`) kept the same sandbox, and the schemas match apart from key
order. The access program was the only recorded turn setting that differed in those two
sessions.

**Open question.** Matching the access program and using app-server were each insufficient in
these tests. The earlier correlation leaves open whether the access program affects cache
reuse in other cases. The logs show the recorded settings and usage. Differences in the
assembled request prefix, how Codex restores history, or backend routing remain hypotheses.

### Cross-check forks

Archon used its native app-server forks for both cross-checks in every smoke-test round. The
runner change applied to the implementer continuation.

| Smoke test and round | Cross-check A cached input | Cross-check B cached input |
|---|---:|---:|
| CLI test, initial round | 0 | 0 |
| CLI test, continuation round | 14,208 | 0 |
| App-server test, initial round | 0 | 0 |
| App-server test, continuation round | 0 | 0 |

The hit was Cross-check A's first and only request. It read 14,208 of 16,762 input tokens from
cache, about 85%. Its new session `01a22937-daae-7973-bf7b-86409db99819` points to Review A
`01a22937-9bd8-74e1-b2c1-0ed74d425185` in `history_base`.

The initial Cross-check A in the CLI test also sent 16,762 input tokens. It had the same
appended prompt and recorded turn settings, apart from turn IDs. The two parent reviews had
matching opening instructions and tools. Their tool calls and results differed. The hit's
fork turn started about 3.2 seconds after its parent review's last usage event. The initial
Cross-check A missed after a shorter gap of about 2.3 seconds.

- Review `01a228c6` and fork `01a228c7` have identical `turn_context` apart from turn IDs, and
  identical feature flags in `logs_2.sqlite`. Both have access program null.
- The review's last request was 19,567 input plus 1,102 output. The fork's first request was
  21,616 input. The fork appended the cross-check prompt and the peer findings. The rollout
  records no added tools.
- The fork's `session_meta` has a new `session_id` (`01a228c7…`, equal to its thread ID), with
  `history_base` pointing at the review thread.
- Codex derives its default `prompt_cache_key` from the session identity. OpenAI's Codex
  change for [ephemeral fork cache affinity](https://github.com/openai/codex/pull/44862) also
  identifies the `session-id` header as a factor in ChatGPT cache affinity.

**Open question.** An ordinary fork can read from cache with a new session ID. Seven of the
eight smoke-test forks read zero. The hit is consistent with the request reaching a cache
that already held a matching prefix. The local logs do not identify the request that warmed
that prefix or explain why this fork hit.

## What can be done

### Implementer continuation

Compare the first `codex exec resume` after a fresh `codex exec` turn with the first
`codex exec resume` after a fresh Archon implement turn. Use a new thread for each trial.
Match the model, effort, access-program state, tools, output schema, prompt, and delay.
Record the first model request's cache reads. Repeat the pair to check for variability.

If only the CLI-started threads consistently hit, compare the assembled request prefixes
and session metadata where diagnostics are available. This result would also justify
testing a CLI-started implementer in Archon. If both groups miss, compare a second turn
on an already loaded thread with a second turn after restarting app-server and resuming
the saved thread.

Keep the `Implementer` report contract with implement-ticket. Its rounds use archon-review's
continue mode.

### Cross-check forks

- **Test a native resume if Archon exposes it.** Each reviewer has one continuation, its own
  cross-check. The two can run in parallel in their respective threads. The Codex provider
  calls `thread/resume` when `forkSession` is false. A named workflow resume currently sets
  `forkSession`. An opt-in could look like `context: { resume: review_a, fork: false }`.
  Measure cache reads for both providers with the same review and cross-check schemas.
- **Ask Codex about parent cache affinity for persistent forks.** The upstream change
  cited above covers ephemeral forks. The ordinary persistent forks measured here need
  their own verification.

## Constraints for whoever picks this up

- Archon runs, `Invoke-ArchonReview.ps1`, the `scripts/Resume-*.ps1` runners, and the `codex`
  and `claude` CLIs are paid checks or are off limits to agents. Agents leave them to the user
  unless the user authorizes a run (see `AGENTS.md`). This includes `codex features list` and
  `codex exec --help`, which the user can run.
- Both reviewers must keep identical steps apart from the model alias, so `models.yaml` can
  give either one any provider.

## Reproduce the evidence

Run this in `pwsh` to list the model requests for both implementer threads and both
Cross-check A forks from the CLI test. It reads local rollout files.

```powershell
$threads = @(
    '01a22936-d108-79b3-b70f-3df4831cfae5'
    '01a22940-ca89-7b62-b442-c6b1170490fe'
    '01a22937-3d12-7812-ad82-d62816e8603e'
    '01a22937-daae-7973-bf7b-86409db99819'
)
$day = 'rollout-2026-11-29*.jsonl'
$paths = @((Join-Path $HOME '.codex/sessions/2026/11/29'), (Join-Path $HOME '.codex/archived_sessions'))
$files = Get-ChildItem -LiteralPath $paths -Filter $day |
    Where-Object { ($_.BaseName -replace '^rollout-2026-11-29T\d{2}-\d{2}-\d{2}-', '') -in $threads } |
    Sort-Object Name -Unique
foreach ($file in $files) {
    $events = Get-Content -LiteralPath $file.FullName | ConvertFrom-Json
    $meta = ($events | Where-Object type -eq 'session_meta' | Select-Object -First 1).payload
    $turn = 0
    $previousTotal = $null
    foreach ($event in $events) {
        if ($event.type -eq 'turn_context') {
            $turn++
            $call = 0
            $context = $event.payload
        } elseif ($turn -and $event.type -eq 'event_msg' -and $event.payload.type -eq 'token_count') {
            $usage = $event.payload.info
            if ($usage.last_token_usage.input_tokens -le 0 -or
                $usage.total_token_usage.total_tokens -eq $previousTotal) { continue }
            $previousTotal = $usage.total_token_usage.total_tokens
            $call++
            [pscustomobject]@{
                Thread = $meta.id
                Parent = $meta.history_base.thread_id
                Turn = $turn
                Call = $call
                Input = $usage.last_token_usage.input_tokens
                Cached = $usage.last_token_usage.cached_input_tokens
                AccessProgram = $context.cyber_access_program
            }
        }
    }
}
```

To inspect app-server feature flags, copy the `~/.codex/logs_2.sqlite*` files first. Query the
copy's `logs` table for `target = 'feedback_tags'` and the exact thread ID. The
`tags_json=` part of `feedback_log_body` holds the flags.
