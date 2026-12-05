# feature-review

Implements or reviews a change in a Git or Plastic SCM workspace. An implementer makes the change. The reviewers configured in `models.yaml` review it independently and cross-check each other's findings. The skill returns one triaged result.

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
   * continue: the previous run ID and the corrections, with the outcome, key, votes, and evidence checks for each conditional fix
   * review only: optional feature brief
   * resume: the paused transcript via `-ResumeFrom`
   * [ID] `FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS=full-access` gives the implementer full access for implementation and correction rounds
* pause request: `scripts/Suspend-ReviewRun.ps1 -RunId <id> [-EvidenceRoot <path>]`
* output: one result
   * status: `findings_ready`, `implementer_blocked`, `paused`, or `failed` with the cause
   * implementer: status, summary, assumptions, questions, and evidence results by issue key
   * `Reviewers`: each configured reviewer's letter, provider, model, status, reason, and step
   * `Findings`: one entry per open issue, with its key, source IDs, current location, evidence, impact, proposed fix, median priority, votes, assessments, status, triage note, and suspected false-positive flag. `Outcome` is `fix`, `fix_if_evidence_found`, or `not_fixed`. Conditional fixes include `EvidenceChecks`.
   * `Resolved`: issues triage verified as resolved, with source votes and assessments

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
   * paused → return the reason, next phase, and resume instruction
   * present the report’s open and resolved issues
   * [D] timeline, token and cost breakdown, cost estimates, the command to ask the implementer

### [2] Invoke-FeatureReview.ps1 - pwsh script (launcher)

* input: workspace, feature, run ID; optional `-ContinueFrom` + `-Corrections`, `-ReviewPending`, `-Base`, or the separate `-ResumeFrom` mode
* flow:
   * [ID] rejects a second launch with the same run ID
   * [ID] writes `launch.json` and holds a lease while it runs
   * detects Plastic or git and builds the review scope guide
   * continue mode: finds the implementer's session, the latest completed reviewer sessions, and the triage session from the last review round
   * resume mode: starts a new run ID, keeps the request, corrections, review scope, reviewer set, and bindings, and links to the paused transcript. It checks the workspace fingerprint. A difference is recorded under `Problems` and the run proceeds. The caller decides whether to proceed with the resulting review.
   * runs [3] `Invoke-ReviewPipeline.ps1`

### [3] Invoke-ReviewPipeline.ps1 - pwsh script

* implement and review-only runs take the reviewer set from `models.yaml`. Each `@reviewer-<letter>` alias uses one lowercase letter from a to z. The runner requires at least two reviewers and rejects invalid reviewer aliases. It takes the reviewers in letter order and allows gaps. The default set is a and b.
* [ID] records the reviewer letters and bindings in `workflow_start`. Continue keeps the source run's reviewer set and each reviewer's provider, model, and effort. Transcripts that predate reviewer lists use a and b.
* A pause request is checked before each phase. Calls in the current phase finish. A request received during triage has no effect.
* Resume starts at the saved phase. It reuses finished steps' outputs, sessions, and usage. Reviewers absent in an earlier phase stay absent. Reviewers retrying the saved phase are active again. An unfinished step that exhausted usage in the saved phase retries in its recorded session when it has one. Otherwise, it starts fresh.
* `implement` (fresh session) or `continue` (resumes the implementer's own session with the corrections)
* for a conditional correction, the implementer checks each entry in `EvidenceChecks` before editing. A needs-evidence vote counts at its priority only if its check is listed and the evidence is found. Other needs-evidence votes count as dispute. The implementer excludes `absent` votes and fixes the issue if the resulting median meets the fix threshold. It records `found` or `not_found` by issue key and describes what it checked and found for each entry.
* [ID] defaults to `workspace-write` for the Codex implementer and `acceptEdits` for the Claude implementer
* [ID] with full access enabled, uses `danger-full-access` for the Codex implementer and `bypassPermissions` for the Claude implementer
* [ID] records the selected implementer policy in the step binding
* [ID] a reviewer can run Gemini through Antigravity CLI (provider `agy`). It runs in agy's auto mode inside its terminal sandbox. Permission rules deny the file-writing tool, MCP tools, and web access. Commands are not restricted, so the read-only prompt keeps them from writing. The implementer and triage use Codex or Claude
* if the implementer returns `blocked`, stops; no reviews
* runs one read-only `review_<letter>` per reviewer in parallel. Each checks the full current change. Continue tries every reviewer again, including previously absent reviewers. Each resumes its latest completed reviewer session in the run history or starts fresh if it has none. Every reviewer gets the earlier open issues and corrections. Reviewers check each fix and report a listed open issue again only if the change makes it worse or they have new evidence.
* waits for the reviews, then runs one `cross_check_<letter>` per reviewer that completed its review. Each resumes its own reviewer session and assesses every completed peer's findings exactly once using IDs such as `b/F1`. A cross-check runs even when none of its peers reported findings. Peer findings omit the finder's priority. Each assessment gives a verdict (`confirmed`, `disputed`, `needs_evidence`) and priority. For `confirmed` and `needs_evidence`, the cross-checker gives its own priority, P0–P3. For `disputed`, it gives `none`. A `needs_evidence` assessment gives the evidence to check and both proposed resolutions. Its priority applies when the evidence is found.
* `triage` starts after the cross-checks. It uses `@triage` and reads the current change, completed reviews and cross-checks, the list of absent reviewers, and any corrections. It merges duplicates and re-checks earlier open issues against the code.
* triage re-checks the implementer's `not_found` results against the code. When it agrees that the fix threshold was missed and the issue has no current findings, it resolves the issue. The `TriageNote` says which listed checks found their evidence and which did not. Reviewers can raise the issue again with new evidence.
* Triage is read-only. Implementation and review-only runs start a new triage session. Continue resumes triage with the recorded provider, model, effort, and schema. If the preceding review round has no usable triage session, a fresh session receives earlier issues from the reports. A resumed session also receives these issues when its previous output was rejected.
* Reviewers, cross-checkers, and triage avoid background or long-running commands. If a check would take longer, they say in the evidence what still needs to be measured.
* [ID] sets `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` for every Claude step to disable background tasks, including auto-backgrounding of timed-out Bash commands in print mode.
* [ID] accepts one or more successful Claude result events with the same valid session ID. The last event supplies structured output and cumulative cost. Token counters are summed across results and remain unreported if any required counter is missing. An error, non-success subtype, or invalid or mismatched session ID fails the step.
* records a reason on every `node_failed` event. The classes are `setup` for preflight errors and rejected CLI configuration, `usage_limit` for exhausted provider usage, `provider_error` for other provider failures, `invalid_output` for unusable turn output, and `interrupted` for a stopped launcher or interrupted evidence.
* [ID] checks that each required prompt entry is nonblank before formatting. It records preparation failures as setup errors for the affected step.
* [ID] checks provider failure events and stderr even when the CLI exits nonzero. Stderr usage warnings leave completed turns subject to output validation. Codex checks all error and failure messages for usage limits and reset times. For other provider errors it prefers the terminal failure message, then the last error if the turn did not complete. Codex configuration-load errors before a model turn are setup errors. A local clock reset time uses the next occurrence after the failure. Claude uses the window and Unix reset time from the same rejected `rate_limit_event`. Claude error results can also name an exhausted usage limit. Generic Claude API rate errors are provider errors, and exhausted structured-output retries are invalid output. agy reports quota and usage limits in its result error text.
* A usage limit on a review or cross-check marks the reviewer absent for the round. The run continues with at least two active reviewers. The failure that brings the count below two pauses the run. A usage limit on the implementer or triage also pauses the run. A review or cross-check batch with another failure class fails the run. Other triage failures fall back to unmerged findings.
* [ID] records each dropout in a durable `reviewer_absent` event when the step fails. The batch finishes before the runner decides whether to pause.
* [ID] records `workflow_paused` with the next phase and fingerprint before releasing the lease. Workspace command output is decoded as UTF-8. The Git fingerprint covers HEAD, status, staged and working changes, and untracked file contents, including in initialized submodules listed in HEAD or the index. The Plastic fingerprint covers the repository, loaded changeset, pending change types, paths, and file contents. [Plastic status reference](https://docs.unity.com/en-us/unity-version-control/uvcs-cli/workspacestatus)
* [ID] records `workflow_complete` when the run finishes.

### [4] [ID] Watch-ReviewRun.ps1 - pwsh script (waiter)

* [ID] input: run ID, evidence root, optional timeout
* [ID] when the launcher releases its lease, verifies the outcome and saves `terminal.json`
* [ID] prints one JSON line with a type of `findings_ready`, `failed`, `implementer_blocked`, or `paused`. Status includes the current round's `Reviewers` list. When resume history cannot be read, status keeps current steps and the terminal event when available, records the error in `Problems`, and marks unknown reviewer states `unavailable`.
* Failed and paused events carry `Reason`, `Recoverable`, and `NextAction`. `Reason` includes the class and step and any available provider, model, limit window, ISO 8601 reset time, and message. A paused event has class `user_pause` or `usage_limit`, `Recoverable: resume`, and `NextPhase`. Its action names `-ResumeFrom` and `-Workspace` and includes the reset time when known. Pause and report commands quote paths for PowerShell on Windows and POSIX shells elsewhere. PowerShell quoting doubles straight and typographic single quotes. Resume is a caller command.
* Setup failures give `Recoverable: fresh`. Other failures give `retry`. Setup takes precedence within a failed batch.

### [5] Get-ReviewRunReport.ps1 - pwsh script (report)

* reads the transcript
* returns the implementer's answer, open and resolved issues, missing review outputs, and problems. `Reviewers` lists `Letter`, `Provider`, `Model`, `Status` (`active` or `absent`), `Reason`, and `Step`. Each absent reviewer has one `Problems` entry with its step, failure class, provider message, and reset time when known.
* excludes skipped steps and usage-limited reviewer steps from `MissingReviewOutputs`. It checks received cross-checks for unknown or repeated assessed IDs and accepts a legacy unprefixed ID when the cross-checker has one peer. A `confirmed` or `needs_evidence` assessment with priority `none` counts as dispute and is listed under `Problems`. A legacy `unassigned` priority counts as the finder's priority.
* records an `absent` vote and assessment verdict on every peer finding for a reviewer that dropped out. A reviewer that completed its review keeps its findings and finder votes. Both medians exclude `absent` votes. The optimistic median counts `needs_evidence:<Px>` at `Px`. The pessimistic median ranks it with dispute, below P3, and favors dispute in a tie. Both medians use the lower middle vote for an even count.
* sets `Outcome` to `fix` when the pessimistic median is P0–P2, `fix_if_evidence_found` when only the optimistic median is P0–P2, and `not_fixed` otherwise. `Priority` is the pessimistic median, or the optimistic median for conditional fixes. A missing assessment leaves priority unknown and yields `not_fixed`.
* lists a check in `EvidenceChecks` if finding its evidence can bring the median to P0–P2 for at least one combination of results from the other checks. This includes checks that can substitute for each other. All votes retain their recorded priorities.
* copies votes and assessments from the source records, including earlier transcripts in the continuation history. Continue qualifies the source IDs on earlier issues and their evidence checks with the original run ID.
* lists missing or invalid triage output under `Problems` and returns the current source findings individually in the same report shape
* follows `resume_from` links to include earlier steps of the same round and `continue_from` links to read earlier review rounds. Earlier source IDs keep their original round ID.
* lists step failures and workspace fingerprint changes in `Problems`. If resume clears a reviewer absence and the step still has no completed output, the report lists the inherited usage-limit failure. A successful retry clears the inherited failure from this report. The attempt remains in its source transcript. Failed and paused reports include each completed step's output, session ID, and usage in `Steps`.
* checks that triage includes the current findings and earlier open sources. A `new` issue uses only current sources. A `still_open` issue needs a previous open source. A `resolved` issue needs a previous open source and cannot include a current source. Triage uses a previously resolved source for a `regressed` issue. The report checks for an earlier source outside the previous open issues.
* keeps a re-reported open issue `still_open` with its votes. If triage verifies that the fix covers the current finding, it records the reason and evidence in `SuspectedFalsePositive`.
* keeps a completed triage turn's usage and session for continuation even if its output fails these checks
* [D] steps, timings, token usage, costs, resume command
* [D] each step's cost: the provider's record, or an estimate from `prices.json` (USD per million tokens by model) when the provider records none

### [6] [D] Get-ReviewRunStatus.ps1 - pwsh script

* [D] step progress and the reason for each failed step. A paused run returns `State: terminal` with `Event.Type: paused`.

### [7] Suspend-ReviewRun.ps1 - pwsh script

* writes one pause request for an active run. Repeated requests and requests for an ended run leave its records alone. A missing run directory is an error.
* prints one JSON line with `RunId` and `Result` (`requested`, `already_requested`, or `ended`).

## Records

Each run writes to `$HOME/.feature-review/runs/<run ID>/`.

| Record | Mark | Why |
|---|---|---|
| `run.lock` | [ID] | Held while the launcher runs. Its release is the completion signal. It also blocks a second launch with the same ID. |
| `launch.json` | [ID] | Shows the launcher started. Holds the workspace and mode the outcome check needs. |
| `pause.request` | [ID] | Tells the active launcher to stop before the next phase. |
| `transcript.jsonl` | Flow | Step outputs and sessions, including triage. `workflow_paused` records the next phase and fingerprint. `workflow_start` links the source transcript through `resume_from` or `continue_from`. |
| Usage and timing fields in the transcript | [D] | The report uses them for timing and per-turn usage, including across correction rounds. |
| `terminal.lock` | [ID] | Serializes terminal verification after the launcher releases its lease. |
| `terminal.json` | [ID] | Verified outcome. Lets a reattach replay the event. |
| `<step>/schema.json` | [ID] | Codex and agy read the output schema from a file. |
| `<step>/stdout.jsonl` | Flow | The step's result is parsed from it. |
| `<step>/prompt.txt`, `<step>/stderr.log` | [D] | Diagnosis only. |

The price snapshot `prices.json` lives in the skill, not in the run records. Update it when prices change or `models.yaml` adds a model.

Disk writes cost almost nothing. The cost is in agents reading and reporting them, so release skips reading and reporting the [D] records.

## Status

The code does not match this README yet:

- On Codex, the waiter runs with bounded 55-second timeouts and is repeated, which is polling.
- There is no release or debug mode. The skill's protocol always includes the timeline and budget.
