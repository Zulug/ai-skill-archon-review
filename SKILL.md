---
name: feature-review
description: Run the PowerShell implementation and two-reviewer review pipeline in the current Plastic workspace or git repository, continue an earlier run with corrections, or summarize a completed run. Returns findings triaged by the reviewers' cross-check votes, with duplicates merged. Debug mode adds the response timeline and the token and cost breakdown. Use for requests to run or report on this specific pipeline.
---

# Feature review

[Invoke-FeatureReview.ps1](Invoke-FeatureReview.ps1) runs the pipeline in place. An implementer makes the change. Two reviewers review it independently and then cross-check each other's findings. PowerShell calls the provider CLIs directly, and [models.yaml](models.yaml) decides which provider and model run each step. The pipeline supports Plastic SCM workspaces and git repositories and leaves changes uncommitted. A request to run the pipeline, or an explicit skill invocation with a feature or finding, authorizes a run. For a report on a previous run, use its run ID.

## Modes

Release is the default. It returns the result and skips traces. Debug runs exactly the same steps and adds traces: pass `-Traces` to the report, and add the timeline, budget, and the command to ask the implementer to the protocol. Use debug only when the user or the caller asks for it.

## Input

- The workspace and one request:
  - **Implement:** the feature or brief.
  - **Continue:** the earlier run ID, the corrections for its implementer, and the original feature or brief. Optionally, the open findings from earlier runs to re-check.
  - **Review only:** optionally, a feature brief.
- Optionally, a run ID. A caller that may need to reattach later chooses it.

## 1. Start or attach

1. Resolve the actual workspace from the user's explicit path or the attached/current project. Find its root: the Plastic workspace root containing `.plastic`, or the git repository's top level. If there is no clear target, ask for the workspace path. Never reuse a past project's path merely because it appears in chat history.
2. The agents run in the workspace root and load its instructions natively: Codex reads `AGENTS.md`, and Claude reads `CLAUDE.md` or `.claude/CLAUDE.md`. Report it if the workspace lacks the instruction file one of them needs.
3. Start the run. Use a new GUID as the run ID unless the caller gave one.

   ```bash
   pwsh -NoProfile -File '<skill dir>/Invoke-FeatureReview.ps1' \
     -Workspace '<workspace root>' -Feature '<feature>' -RunId '<run ID>' -Detach
   ```

   - **Continue:** add `-ContinueFrom '<earlier run ID>' -Corrections '<corrections>'`. `-Feature` stays the original request, which the reviewers check the changes against. The implementer's own session applies the corrections.
   - **Review only:** use `-ReviewPending` and an optional `-Feature`. In a git repository, add `-Base <revision>` when the user asks to include the branch's commits since that revision.
   - `<skill dir>` is this skill's base directory. The scripts need PowerShell 7.3 or later (`pwsh`). Use single quotes around values and keep multiline values inside them. Install the provider CLIs or set `CODEX_BIN_PATH` or `CLAUDE_BIN_PATH`.

   The command returns once the run has started. It prints one JSON line with `RunId`, `State` (`running` or `terminal`), and `Event`. With a run ID that already started, it attaches to that run and starts nothing. If the launcher fails before the run starts, the command fails with the launcher's log. Report that error; there is no run to wait for.

4. Wait for the terminal event. Never poll.
   - **Claude Code:** run `pwsh -NoProfile -File '<skill dir>/scripts/Watch-ReviewRun.ps1' -RunId '<run ID>'` with the Monitor tool, then end the turn. Monitor delivers one JSON line. After a Monitor deadline notice, arm it again with the same run ID.
   - **Codex, or any host without a notification tool:** add `-NotifySession "$CODEX_THREAD_ID" -NotifyProvider codex` (`$env:CODEX_THREAD_ID` in PowerShell) to the start command, then end the turn. When the run ends, the launcher resumes this session with the terminal event. A Claude CLI session uses `-NotifyProvider claude` with its session ID.

   If `State` was already `terminal`, continue at once. The event has `RunId`, `EventId`, `Type` (`findings_ready`, `failed`, or `implementer_blocked`), the transcript path, and sometimes `Message`. Keep one active run per workspace. When the outcome is unknown, run the start command again with the same run ID and notification settings to attach.

## 2. On the event

1. Read the report:

   ```bash
   pwsh -NoProfile -File '<skill dir>/scripts/Get-ReviewRunReport.ps1' -RunId '<run ID>' -Workspace '<workspace root>'
   ```

2. **Failed:** return the event's `Message` and the report's `Problems`. Stop.
3. **Implementer blocked:** the request or corrections were too unclear to implement, and the reviews were skipped. Return its `Summary` and `Questions`. Stop.
4. **Findings ready:** triage the findings.
   - Each finding has `Votes` (the finder's proposed priority and the peer's verdict) and `Priority`, their median. `dispute` and `needs_evidence` rank below P3. `unknown` means the peer did not assess it: `Verdict` is `not_assessed` when the cross-check skipped it, or `cross_check_unavailable` when its output is lost. Report a lost output as lost evidence, not as a peer decision.
   - Merge genuine duplicates across reviewers into one finding. Keep every source ID and vote, and use the highest priority among them.
   - Re-check each open finding from earlier runs against the current code. Mark it `resolved`, or `open` with its current location.

## Result

When another agent or skill asked for the result, return one JSON object:

```json
{
  "RunId": "<run ID>",
  "Status": "findings_ready | implementer_blocked | failed",
  "Message": "<failure cause, or null>",
  "Problems": [],
  "Implementer": { "Status": "", "Summary": "", "Assumptions": [], "Questions": [] },
  "Findings": [
    { "Ids": ["a/F1"], "Location": "", "Evidence": "", "Impact": "", "ProposedFix": "", "Priority": "P0-P3 | dispute | needs_evidence | unknown", "Votes": [], "Rationale": "" }
  ],
  "EarlierFindings": [ { "Id": "", "Status": "open | resolved", "Location": "" } ]
}
```

`Ids` prefix each reviewer's finding ID with its reviewer, `a` or `b`. `Rationale` is the peer's reasoning.

When a user ran the skill, give a concise protocol instead:

- **Problems.** Every entry in `Problems` first.
- **Implementer.** Its status, then a short summary. When it is `blocked`, give its questions for the user to answer by rerunning with a clearer feature or corrections, and stop there. Otherwise give its assumptions and questions as points for the user's own code review.
- **Findings.** Group them by priority. P0–P3 are agreed: keep any disagreement between the finder's and the peer's priority. `dispute` and `needs_evidence` need the user's decision: give both sides' reasoning, and do not dismiss a finding on your own. `unknown` findings are one-sided or lost evidence. Distinguish completed reviews with no findings from missing evidence (`MissingReviewOutputs`). Give the location, impact, and proposed fix succinctly. [FeatureReviewPrompts.psd1](scripts/FeatureReviewPrompts.psd1) defines the priority scale. Guideline violations are P1.
- **[Debug] Timeline.** Wall time, then one row per agent step with provider, response time including tool work, and what it returned. Note overlap for parallel reviews and cross-checks.
- **[Debug] Budget.** Token usage by step and in total: `UncachedInput`, `CachedInput` (cache reads), `InputCacheWrites`, and `Output`. Mark a count `not reported` if a counter it needs is missing. Use recorded spend when available, and estimate missing Codex costs as described below. Use `UsageNote` to explain derived per-turn figures.
- **[Debug] Ask the implementer.** When the implementer's status is `implemented`, give `Implementer.ResumeCommand` in a code block tagged with `Implementer.ResumeShell`. It reopens the implementer's session read-only. Do not run it yourself. If it is empty, give `Implementer.Note`.
- End with what is left uncommitted and any material verification limitation. Keep transcripts and raw tool outputs out of the protocol.

## Run evidence

Each run is saved in `$HOME/.feature-review/runs/<run ID>/`. Use `-EvidenceRoot` with the same absolute path on every command to choose another directory outside the workspace. `transcript.jsonl` records the request, workspace, step outputs, session IDs, timings, and usage. Each step's directory holds its prompt, JSON schema, provider stdout, and stderr. The launcher log and the notification log sit beside the run directory. `scripts/Get-ReviewRunStatus.ps1 -RunId '<run ID>'` shows the progress of a running run.

## Estimate Codex cost

Debug only. Use this snapshot of Standard short-context API prices from November 29, 2026. Rates are in USD per million tokens. [OpenAI API pricing](https://developers.openai.com/api/docs/pricing?context-length=short)

| Model | Uncached input | Cache read | 30m cache write | 12h cache write | Output |
|---|---:|---:|---:|---:|---:|
| `gpt-6.2-astra` | 8.00 | 0.40 | 10.00 | 20.00 | 40.00 |
| `gpt-6.2-sol` | 2.00 | 0.10 | 2.50 | 5.00 | 10.00 |
| `gpt-6-astra` | 10.00 | 1.00 | 12.50 | 25.00 | 50.00 |
| `gpt-6.1-sol` | 2.00 | 0.10 | 2.50 | 5.00 | 10.00 |

For each Codex step with no `RecordedUsd`, use the row for its `Model` and the per-step token counts from the report. Price `UncachedInput` and `InputCacheWrites` at their respective rates. Multiply each token count by its rate, add the products, and divide by 1,000,000. If positive cache writes have no lifetime breakdown, apply the 30m rate and state that assumption. A reported zero write count contributes zero.

Label the result **estimated API cost**. For a combined total, add each step's recorded cost where available and its estimate otherwise, and label the total as an estimate when it includes one. If the model has no rate in the table, a token counter is missing, or `UsageNote` says usage includes earlier turns, report the available subtotal as partial and explain the gap.
