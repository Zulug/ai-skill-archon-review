---
name: feature-review
description: Run the PowerShell implementation and multi-reviewer pipeline in the current Plastic workspace or git repository, or summarize a completed run. Report the response timeline, token and cost breakdown, and open and resolved findings from triage. Use for requests to run or report on this specific pipeline.
---

# Feature review

Use [Invoke-FeatureReview.ps1](Invoke-FeatureReview.ps1) to run the pipeline in place. PowerShell calls the provider CLIs directly. It supports Plastic SCM workspaces and git repositories. The pipeline leaves changes uncommitted for the user to commit or check in. A request to run the pipeline or an explicit skill invocation with a feature or finding authorizes a run. For a report on a previous run, use its existing transcript.

## Run in the current project

1. Resolve the actual workspace from the user's explicit path or the attached/current project. Find its root: the Plastic workspace root containing `.plastic`, or the git repository's top level. If the chat is projectless and there is no clear target, ask for the workspace path. Never reuse a past project's path merely because it appears in chat history.
2. The agents run in the workspace root and load its instructions natively: Codex reads `AGENTS.md`, Claude reads `CLAUDE.md` or `.claude/CLAUDE.md`, and agy reads `AGENTS.md` or `GEMINI.md`. Report it if the workspace lacks the instruction file one of them needs.
3. For implementation and review, run the command below with the user's feature or finding. Use `-ReviewPending` only for a request to review existing changes, optionally with a feature brief. Preserve unrelated uncommitted changes. Do not commit, check in, stash, shelve, or switch branches. Launch another implementation pass based on the review results only when the user or a calling skill asks for one, and then use continue mode below.

   ```bash
   pwsh -NoProfile -File '<skill dir>/Invoke-FeatureReview.ps1' \
     -Workspace '<workspace root>' -Feature '<feature request>'
   ```

   `<skill dir>` is this skill's base directory. The scripts need PowerShell 7.3 or later (`pwsh`) and run on Windows, macOS, and Linux. The examples use a POSIX shell. Use single quotes around values and keep multiline values inside them. Before the first agent runs, the runner checks that the provider CLIs for this mode are available. Install the required CLI or set `CODEX_BIN_PATH`, `CLAUDE_BIN_PATH`, or `AGY_BIN_PATH` to its executable. Keep [models.yaml](models.yaml) in JSON syntax so PowerShell can read it directly.

   The runner detects the version control system. Plastic takes precedence when a workspace also contains a `.git` folder. Reviewers review the uncommitted changes. Each `@reviewer-<letter>` alias in `models.yaml` defines one reviewer. Use at least two aliases, each with a single lowercase letter from a to z. The default aliases are `@reviewer-a` and `@reviewer-b`. Each reviewer can use Codex, Claude, or Gemini through Antigravity CLI (provider `agy`). The implementer uses Codex or Claude. An agy reviewer runs in agy's auto mode inside its terminal sandbox. agy denies its file-writing tool, MCP tools, and web access. Commands are not restricted. In a git repository, use `-Base <revision>` when the user asks to include the branch's commits since that revision.

   The caller can set `FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS=full-access` in the launcher's environment for each round that needs it. This gives the Codex implementer `danger-full-access` with approvals disabled, or the Claude implementer `bypassPermissions`. The setting applies only to the implementer. The default is `workspace-write` for Codex and `acceptEdits` for Claude.

   In Git and Plastic, each Codex reviewer reads and applies Codex's bundled `review-agent` skill directly. The runner keeps automatic skill instructions disabled. The workspace's version control guide defines the changes to review, and the runner's finding rules, priority scale, and JSON schema apply. Claude uses the runner's plain review prompt.

   Implementers and reviewers look for project instructions at the workspace root and along the paths of files in scope. They narrow code searches to relevant folders. Implementers keep edits within the request. Reviewers cover the full change and require concrete evidence for each finding, including guideline violations and stray edits.

   Reviewers and cross-checkers avoid background or long-running commands. If a check would take longer, they say in the evidence what still needs to be measured. All Claude steps disable background tasks, including auto-backgrounding of timed-out Bash commands.

   **Continue mode.** To have the implementer of an earlier run apply corrections, such as the findings it should fix, and then review the result, pass that run's transcript:

   ```bash
   pwsh -NoProfile -File '<skill dir>/Invoke-FeatureReview.ps1' \
     -Workspace '<workspace root>' -ContinueFrom '<transcript>' -Corrections '<corrections>' -Feature '<feature request>'
   ```

   `-ContinueFrom` takes the PowerShell transcript of a completed implementation or correction run. `-Feature` is the original request, which the reviewers check the changes against. The continue step resumes the implementer's own session with the permission setting for the current launch. It tries the full source reviewer set again, including previously absent reviewers. Each reviewer resumes its latest completed session in this run history or starts fresh if it has none. Every reviewer gets the earlier open issues and corrections and checks the full current change again. Triage resumes its own session from the latest review round when available. Sessions keep their recorded provider, model, and effort.

   For a conditional fix, include its `Outcome`, `Key`, `Votes`, and `EvidenceChecks` in the corrections. Include every listed check, even when either of two checks can support the fix on its own.
   **Pause and resume.** Request a pause with the active run ID. The current phase finishes before the run pauses. A pause request during triage has no effect. A reviewer that hits a usage limit is absent for the round. The run continues with at least two active reviewers. It pauses when a usage limit leaves fewer than two active reviewers or stops the implementer or triage.

   ```bash
   pwsh -NoProfile -File '<skill dir>/scripts/Suspend-ReviewRun.ps1' -RunId '<run ID>'
   pwsh -NoProfile -File '<skill dir>/Invoke-FeatureReview.ps1' \
     -Workspace '<workspace root>' -ResumeFrom '<paused transcript>'
   ```

   Wait for the paused event before resuming. Use its transcript with `-ResumeFrom`. The launcher starts a new run ID and keeps the original request, completed steps, and session bindings. A step that hit a limit in the paused phase retries in its existing session when available. A reviewer absent in an earlier phase stays absent. The caller chooses when to resume. The report lists any workspace changes detected between pause and resume under `Problems`.

4. Wait for a terminal outcome using [the run watcher](#watch-a-run) or keep the existing launcher wait. Save the exact path from the event's `Transcript` or the launcher's `[workflow] Transcript:` line. If the run fails or pauses, report its `Reason`, `Recoverable`, and `NextAction`. For a pause, also give `NextPhase`. Use the transcript to explain what ran and what stayed uncommitted. Keep one active run per workspace. Reattach to the same run when its outcome is unknown. When the implementer reports `blocked`, the run completes without reviews. Rerun after the user clarifies the request. All reviewers start independently and inspect the changes using read-only version control commands. Each reviewer that completes its review resumes its own session to cross-check findings from completed peer reviews. It does not see the finder's priority and gives its own. A cross-check fails if the provider returns a different session ID. Triage receives the completed reviews and cross-checks and the list of absent reviewers.

## Watch a run

Generate a GUID and save it with the evidence root before launch. Pass it as `-RunId` with any launcher mode. The launcher rejects a second launch with the same ID in that evidence root. The existing command also works without `-RunId` and generates its own ID.

```bash
run_id="$(pwsh -NoProfile -Command '[guid]::NewGuid().ToString("D")')"
pwsh -NoProfile -File '<skill dir>/Invoke-FeatureReview.ps1' \
  -Workspace '<workspace root>' -Feature '<feature request>' -RunId "$run_id"
```

Run the launcher in a separate shell or in a host background task that can outlive the watcher. Keep the launcher's output available for diagnosing startup errors. Put only the watcher command in the host's notification tool. Use the same absolute `-EvidenceRoot` on all commands when you override the default.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Watch-ReviewRun.ps1' -RunId '<run ID>'
pwsh -NoProfile -File '<skill dir>/scripts/Get-ReviewRunStatus.ps1' -RunId '<run ID>'
```

- The watcher attaches immediately, including while the launcher is starting. It emits one compact JSON line and exits when an outcome is available. `Type` is `findings_ready`, `failed`, `implementer_blocked`, or `paused`. Each event has `RunId`, `EventId`, and the absolute `Transcript` path. Failures can include a `Message`. Use the report for findings, failure details, or the implementer's questions.
- Failed and paused events carry `Reason`, `Recoverable`, and `NextAction`. `Reason` gives the class, step, and any available provider, model, limit window, ISO 8601 reset time, and message. A paused event has reason `user_pause` or `usage_limit` and `Recoverable: resume`. Its `NextAction` names `-ResumeFrom` and gives the reset time when known. Status reports the pause as terminal.
- Status returns one JSON object with `RunId`, `Workspace`, `Transcript`, `Steps`, `Reviewers`, `Problems`, and `Event`. Each failed step has a `Reason`. `State` is `awaiting_launch`, `running`, or `terminal`. A status check can also recover a terminal event. If resume history is unreadable, status reports the error in `Problems`, keeps current steps and any terminal event, and marks unknown reviewer states `unavailable`. If the launcher exits and status still says `awaiting_launch`, check the launcher's error output for a failure before the launch record was saved.
- The launcher records the run in `launch.json` and holds a lease in the evidence directory while it runs. After the lease is released, the watcher or status check verifies the terminal outcome and saves `terminal.json` before delivery. For an interrupted run, it records a failure in the transcript first. A complete marker with missing required review or cross-check outputs yields `failed`. If the only missing outputs are due to recorded absences and two or more reviewers completed both steps, the event is `findings_ready`.
- Reattach with the same ID and evidence root after a disconnect or timeout. Attach and status never start providers. Concurrent and later watchers can replay the same line. Use `EventId` (the run ID followed by `/terminal`) to deduplicate delivery. Use the report directly when you have a PowerShell transcript.

In Claude Code, run the watcher command with [Monitor](https://code.claude.com/docs/en/tools-reference#monitor-tool) when available. Monitor forwards command output lines. Its default deadline is 5 minutes and its maximum is 30 minutes, or 10 minutes for a single non-interactive `-p` prompt. Reattach after a deadline notice. Monitor uses Bash permissions and requires Git Bash on Windows. Check the host documentation for version and availability constraints.

In Codex Desktop, use the existing launcher wait or call the watcher with `-TimeoutSeconds 55` and collect its result within the host tool's wait window. Use the largest window the host can reliably return. A bounded watch with no outcome exits silently. Repeat with the same run ID. Query status when you need progress. Detached shells and yielded cells on the probed Desktop host require explicit result collection.

Run `pwsh -NoProfile -File scripts/Test-ReviewRunWait.ps1` from a development checkout for the local fixtures. They exercise reporting and monitoring without calling providers.

## Run evidence

The runner saves each run in `$HOME/.feature-review/runs/<run-id>/`. Use `-EvidenceRoot` to choose another directory outside the workspace. The `transcript.jsonl` file records the request, workspace, run status, step outputs, full session IDs, timings, and reported usage. Each step's directory contains the prompt, JSON schema, provider stdout as JSONL, and stderr. Failed steps keep their available output, and the transcript records the error. These files contain the prompts and workspace output that the providers saw.

## Return a concise protocol

Run [Get-ReviewRunReport.ps1](scripts/Get-ReviewRunReport.ps1) with `-Transcript` set to that exact PowerShell JSONL transcript and `-Workspace` set to the run's workspace root. Report every entry in `Problems` before the findings.

The report lists step failures and workspace changes under `Problems`. A successful retry clears the inherited failure from the resumed report. Failed and paused runs keep each completed step's output, session ID, and usage in `Steps`.

- **Implementer.** When the run implemented changes or continued an implementation (`Implementer.Step` is `implement` or `continue`), start with `Implementer.Status`. If it is `blocked`, the implementer found the request or corrections too unclear to implement and the reviews were skipped: give its `Summary`, any files it says it changed, and its `Questions` for the user to answer by rerunning with a clearer feature description or corrections, then stop the protocol there. Otherwise give its `Summary` briefly, then its `Assumptions` and `Questions` as points for the user's own code review. Present each entry in `Implementer.EvidenceResults` with its issue key, result, and evidence.

- **Timeline.** Give wall time, then one row per agent step with provider, response time including tool work, and a short account of what it returned or confirmed. Note overlap for parallel reviews and cross-checks. Include a skipped or failed step only when it helps explain the run.
- **Budget.** Show token usage by step and in total. Use `UncachedInput`, `CachedInput` (cache reads), `InputCacheWrites`, and `Output`. When the user asks for detailed spend, show one table row per model run and combine `UncachedInput` and `InputCacheWrites` in an **Uncached + writes** column. Show cache reads and output in their own columns. Mark a count as `not reported` if any counter it needs is missing. Report each step's cost from `EstimatedUsd` and `CostBasis` as described in [Costs](#costs). Use `UsageNote` to explain derived per-turn figures and any overlap. A cross-check runs even when none of its peers reported findings.
- **Findings.** Present each issue from `Findings` with its median `Priority`, `Status`, current location, impact, proposed fix, and `TriageNote`. Keep its `SourceIds`. Present `Outcome` as fix, fix if evidence is found, or not fixed. For a conditional fix, give the issue key and `EvidenceChecks`, including what to check and the proposed resolution in each case. Explain disputes and requests for evidence using the recorded `Assessments`. Say when a missing verdict leaves the priority unknown. Include any `SuspectedFalsePositive` reason and evidence. When `Problems` says triage output is missing or unusable, present the individual findings from the report.
- **Reviewers.** The report lists every reviewer in `Reviewers` with `Letter`, `Provider`, `Model`, `Status` (`active` or `absent`), `Reason`, and `Step`. Use `Problems` to report each absence and its reset time when known. An absent reviewer's completed findings keep their finder votes. Its votes and verdicts on peer findings are `absent`. The median excludes those votes.
- **Resolved.** Present issues from `Resolved` with their key and the triage note explaining what changed.
- **Ask the implementer.** When the implementer's status is `implemented`, give `Implementer.ResumeCommand` in a code block tagged with `Implementer.ResumeShell` (`powershell` on Windows, `bash` elsewhere) so the user can ask the implementer about its decisions during their code review. The command reopens the implementer's own session read-only. Do not run it yourself. Mention that its answers are its recollection of the work, and that it should re-read files changed since the run. If `ResumeCommand` is empty, give `Implementer.Note` instead.
- End with what is left uncommitted for the user to commit or check in, and any material verification limitation. Keep transcripts and raw tool outputs out of the user-facing protocol.

## Costs

The report prices every step. `CostBasis` says how:

- `recorded`: the provider recorded the cost. `EstimatedUsd` equals `RecordedUsd`.
- `estimated`: the report multiplied the step's tokens by the model's rates in [prices.json](prices.json). Cache writes without a lifetime use the short-lifetime rate. Codex and agy report no cache writes, so they count as zero.
- `unpriced`: the model has no rates in `prices.json`.
- `incomplete`: a token counter is missing, or the tokens are a session total that includes earlier turns.

The run's `EstimatedUsd` adds the recorded and estimated step costs. Label it **estimated API cost** when any step is estimated. When `UnpricedSteps` is not empty, call the total partial and name those steps. `PricesAsOf` is the date of the price snapshot. Codex runs on a ChatGPT plan bill the plan, not these rates, so the estimate shows the equivalent API cost.

Update `prices.json` when providers change prices or `models.yaml` adds a model. Keep the source links and the date in the file.
