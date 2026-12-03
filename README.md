# feature-review

Implements or reviews a change in a Git or Plastic SCM workspace. An implementer makes the change. Two reviewers review it independently and then cross-check each other's findings. The skill returns one triaged result.

## Requirements

- **Speed, cost, and quality.** Optimize for all three.
- **Provider agnostic.** Work with Claude Code and Codex at minimum, both as the host and as providers. `models.yaml` decides which provider and model run each step.
- **Event-based.** Sessions never poll subsessions or scripts. They end their turn and are resumed by an event. Polling grows the session's context and cache.
- **Release and debug modes.** Release solves the task and drops traces. Debug runs exactly the same instructions as release and adds traces. Release is the default. The caller chooses debug.
- **Encapsulation.** Scripts, run files, and the report shape behind the skill can change without changing a caller.

## Marks

- **[ID]** Implementation detail. Needed for the flow to work, but not part of what the flow does. Agents can change it.
- **[D]** Debug only. Release skips it. Removing it never changes the outcome.

## Interface

* input: workspace, request, and optional run ID
   * implement: the feature or brief
   * continue: the previous run ID, the corrections, and the open findings from earlier runs
   * the request can list findings that are already triaged or fixed. Correction-round reviewers do not report a listed triaged finding again unless the change at its location makes it worse or new evidence appears, and they check each listed fix
   * review only: optional feature brief
   * [ID] `FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS=full-access` gives the implementer full access for implementation and correction rounds
* output: one result
   * status: `findings_ready`, `implementer_blocked`, or `failed` with the cause
   * implementer: status, summary, assumptions, questions
   * findings with duplicates merged: location, evidence, impact, proposed fix, priority (median of the votes), votes, assessments
   * open findings from earlier runs: still open with the current location, or resolved

## Flow

### [1] feature-review - skill

* input and output: see Interface
* flow:
   * find the workspace root
   * [ID] start [2] `Invoke-FeatureReview.ps1` in the background with a run ID
   * [ID] arm the waiter [4] `Watch-ReviewRun.ps1` with the host's notification tool, then end the turn
* on the event:
   * read [5] `Get-ReviewRunReport.ps1`
   * implementer blocked → return its summary and questions
   * merge duplicate findings
   * re-check the open findings from earlier runs against the current code
   * return the result
   * [D] timeline, token and cost breakdown, cost estimates, the command to ask the implementer

### [2] Invoke-FeatureReview.ps1 - pwsh script (launcher)

* input: workspace, feature, run ID; optional `-ContinueFrom` + `-Corrections`, `-ReviewPending`, `-Base`
* flow:
   * [ID] rejects a second launch with the same run ID
   * [ID] writes `launch.json` and holds a lease while it runs
   * detects Plastic or git and builds the review scope guide
   * continue mode: finds the implementer's session and the latest completed reviewer sessions in the run history
   * runs [3] `Invoke-ReviewPipeline.ps1`

### [3] Invoke-ReviewPipeline.ps1 - pwsh script

* reads `models.yaml` for `@implementer`, `@reviewer-a`, `@reviewer-b`
* `implement` (fresh session) or `continue` (resumes the implementer's own session with the corrections)
* [ID] defaults to `workspace-write` for the Codex implementer and `acceptEdits` for the Claude implementer
* [ID] with full access enabled, uses `danger-full-access` for the Codex implementer and `bypassPermissions` for the Claude implementer
* [ID] records the selected implementer policy in the step binding
* [ID] a reviewer can run Gemini through Antigravity CLI (provider `agy`). It runs in agy's auto mode inside its terminal sandbox. Permission rules deny the file-writing tool, MCP tools, and web access. Commands are not restricted, so the read-only prompt keeps them from writing. The implementer cannot use agy
* if the implementer returns `blocked`, stops; no reviews
* `review_a` and `review_b` in parallel, read-only. Each starts fresh on the first review and resumes its own session on correction rounds. Each checks the full current change.
* `cross_check_a` and `cross_check_b` in parallel: each resumes its own reviewer session with the peer's findings and gives a verdict (`confirmed`, `disputed`, `needs_evidence`) and priority
* Reviewers and cross-checkers avoid background or long-running commands. If a check would take longer, they say in the evidence what still needs to be measured.
* [ID] sets `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` for every Claude step to disable background tasks, including auto-backgrounding of timed-out Bash commands in print mode.
* [ID] accepts one or more successful Claude result events with the same valid session ID. The last event supplies structured output and cumulative cost. Token counters are summed across results and remain unreported if any required counter is missing. An error, non-success subtype, or invalid or mismatched session ID fails the step.
* [ID] records `workflow_complete`

### [4] [ID] Watch-ReviewRun.ps1 - pwsh script (waiter)

* [ID] input: run ID, evidence root, optional timeout
* [ID] when the launcher releases its lease, verifies the outcome and saves `terminal.json`
* [ID] prints one JSON line: `findings_ready`, `failed`, or `implementer_blocked`

### [5] Get-ReviewRunReport.ps1 - pwsh script (report)

* reads the transcript
* returns the implementer's answer, findings with verdicts, missing outputs, and problems
* priority of a finding: the median of its votes, ranked P0 > P1 > P2 > P3 > dispute = needs_evidence; with an even count, the lower middle vote
* [D] steps, timings, token usage, costs, resume command
* [D] each step's cost: the provider's record, or an estimate from `prices.json` (USD per million tokens by model) when the provider records none

### [6] [D] Get-ReviewRunStatus.ps1 - pwsh script

* [D] step progress of a running run

## Records

Each run writes to `$HOME/.feature-review/runs/<run ID>/`.

| Record | Mark | Why |
|---|---|---|
| `lease` | [ID] | Held while the launcher runs. Its release is the completion signal. It also blocks a second launch with the same ID. |
| `launch.json` | [ID] | Shows the launcher started. Holds the workspace and mode the outcome check needs. |
| `transcript.jsonl` | Flow | Step outputs and session IDs. The report and continue mode read it. |
| Usage and timing fields in the transcript | [D] | The report uses them for timing and per-turn usage, including across correction rounds. |
| `terminal.json` | [ID] | Verified outcome. Lets a reattach replay the event. |
| `<step>/schema.json` | [ID] | Codex and agy read the output schema from a file. |
| `<step>/stdout.jsonl` | Flow | The step's result is parsed from it. |
| `<step>/prompt.txt`, `<step>/stderr.log` | [D] | Diagnosis only. |

The price snapshot `prices.json` lives in the skill, not in the run records. Update it when prices change or `models.yaml` adds a model.

Disk writes cost almost nothing. The cost is in agents reading and reporting them, so release skips reading and reporting the [D] records.

## Status

The code does not match this README yet:

- The report gives each finding the peer's verdict and priority, not the median priority. implement-ticket computes the median.
- The skill does not merge duplicates or re-check open findings from earlier runs.
- On Codex, the waiter runs with bounded 55-second timeouts and is repeated, which is polling.
- There is no release or debug mode. The skill's protocol always includes the timeline and budget.
- The `@triage` alias in `models.yaml` is not used.
