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

* input: workspace, request, and optional run ID; a run ID that already started attaches to that run
   * implement: the feature or brief
   * continue: the previous run ID, the corrections, and the open findings from earlier runs
   * review only: optional feature brief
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
   * [ID] start [2] `Invoke-FeatureReview.ps1 -Detach` with a run ID; it returns once the run started
   * [ID] wait for the event, then end the turn:
      * [ID] hosts with a notification tool (Claude Code Monitor) arm the waiter [4] `Watch-ReviewRun.ps1`
      * [ID] other hosts (Codex) pass `-NotifySession`; [2] resumes the session with the event
* on the event:
   * read [5] `Get-ReviewRunReport.ps1`
   * implementer blocked → return its summary and questions
   * merge duplicate findings
   * re-check the open findings from earlier runs against the current code
   * return the result
   * [D] timeline, token and cost breakdown, cost estimates, the command to ask the implementer

### [2] Invoke-FeatureReview.ps1 - pwsh script (launcher)

* input: workspace, feature, run ID; optional `-ContinueFrom <run ID>` + `-Corrections`, `-ReviewPending`, `-Base`, `-Detach`, `-NotifySession` + `-NotifyProvider`
* flow:
   * [ID] `-Detach`: starts itself in its own process and returns once `launch.json` exists, or fails with the log
   * [ID] `-Detach` with a started run ID: attaches and starts nothing
   * [ID] rejects a second launch with the same run ID
   * [ID] writes `launch.json` and holds a lease while it runs
   * detects Plastic or git and builds the review scope guide
   * continue mode: finds the implementer's session in the earlier run
   * runs [3] `Invoke-ReviewPipeline.ps1`
   * [ID] after the lease is released, resumes the notified session with the terminal event

### [3] Invoke-ReviewPipeline.ps1 - pwsh script

* reads `models.yaml` for `@implementer`, `@reviewer-a`, `@reviewer-b`
* `implement` (fresh session) or `continue` (resumes the implementer's own session with the corrections)
* if the implementer returns `blocked`, stops; no reviews
* `review_a` and `review_b` in parallel, fresh read-only sessions
* `cross_check_a` and `cross_check_b` in parallel: each resumes its own reviewer session with the peer's findings and gives a verdict (`confirmed`, `disputed`, `needs_evidence`) and priority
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

### [6] [D] Get-ReviewRunStatus.ps1 - pwsh script

* [D] step progress of a running run

## Records

Each run writes to `$HOME/.feature-review/runs/<run ID>/`.

| Record | Mark | Why |
|---|---|---|
| `lease` | [ID] | Held while the launcher runs. Its release is the completion signal. It also blocks a second launch with the same ID. |
| `launch.json` | [ID] | Shows the launcher started. Holds the workspace and mode the outcome check needs. |
| `transcript.jsonl` | Flow | Step outputs and session IDs. The report and continue mode read it. |
| Usage and timing fields in the transcript | [D] | Only the budget and timeline read them. |
| `terminal.json` | [ID] | Verified outcome. Lets a reattach replay the event. |
| `<step>/schema.json` | [ID] | Codex reads the output schema from a file. |
| `<step>/stdout.jsonl` | Flow | The step's result is parsed from it. |
| `<step>/prompt.txt`, `<step>/stderr.log` | [D] | Diagnosis only. |
| `<run ID>.<guid>.request.json` | [ID] | A detached launch's arguments. The launcher deletes it on start. |
| `<run ID>.notify.json` | [ID] | The session to resume with the terminal event. |
| `<run ID>.launcher.log`, `<run ID>.notify.log` | [D] | Launcher and notification output. A failed detached start shows the launcher log. |

Disk writes cost almost nothing. The cost is in agents reading and reporting them, so release skips reading and reporting the [D] records.

## Status

The code matches this README. Not yet verified with real sessions:

- On Codex, resuming the waiting session through `codex exec resume`, including while the Desktop app has it open.
- In Claude Code, the Monitor wait inside a background subagent.
