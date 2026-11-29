---
name: archon-review
description: Run the PowerShell implementation and Codex–Claude review pipeline in the current Plastic workspace or git repository, or summarize a completed run. Report the response timeline, token and cost breakdown, and findings triaged by the cross-check verdicts. Use for requests to run or report on this specific pipeline.
---

# Archon review

Use [Invoke-ArchonReview.ps1](Invoke-ArchonReview.ps1) to run the pipeline in place. PowerShell calls the provider CLIs directly. It supports Plastic SCM workspaces and git repositories. The pipeline leaves changes uncommitted for the user to commit or check in. A request to run the pipeline or an explicit skill invocation with a feature or finding authorizes a run. For a report on a previous run, use its existing transcript.

## Run in the current project

1. Resolve the actual workspace from the user's explicit path or the attached/current project. Find its root: the Plastic workspace root containing `.plastic`, or the git repository's top level. If the chat is projectless and there is no clear target, ask for the workspace path. Never reuse a past project's path merely because it appears in chat history.
2. The agents run in the workspace root and load its instructions natively: Codex reads `AGENTS.md`, and Claude reads `CLAUDE.md` or `.claude/CLAUDE.md`. Report it if the workspace lacks the instruction file one of them needs.
3. For implementation and review, run the command below with the user's feature or finding. Use `-ReviewPending` only for a request to review existing changes, optionally with a feature brief. Preserve unrelated uncommitted changes. Do not commit, check in, stash, shelve, or switch branches. Launch another implementation pass based on the review results only when the user or a calling skill asks for one, and then use continue mode below.

   ```bash
   pwsh -NoProfile -File '<skill dir>/Invoke-ArchonReview.ps1' \
     -Workspace '<workspace root>' -Feature '<feature request>'
   ```

   `<skill dir>` is this skill's base directory. The scripts need PowerShell 7.3 or later (`pwsh`) and run on Windows, macOS, and Linux. The examples use a POSIX shell. Use single quotes around values and keep multiline values inside them. Before the first agent runs, the runner checks that the provider CLIs for this mode are available. Install the required CLI or set `CODEX_BIN_PATH` or `CLAUDE_BIN_PATH` to its executable. Keep [models.yaml](models.yaml) in JSON syntax so PowerShell can read it directly.

   The runner detects the version control system. Plastic takes precedence when a workspace also contains a `.git` folder. Reviewers review the uncommitted changes. Either reviewer can use Codex or Claude. In a git repository, use `-Base <revision>` when the user asks to include the branch's commits since that revision.

   In Git and Plastic, each Codex reviewer reads and applies Codex's bundled `review-agent` skill directly. The runner keeps automatic skill instructions disabled. The workspace's version control guide defines the changes to review, and the runner's finding rules, priority scale, and JSON schema apply. Claude uses the runner's plain review prompt.

   Implementers and reviewers look for project instructions at the workspace root and along the paths of files in scope. They narrow code searches to relevant folders. Implementers keep edits within the request. Reviewers cover the full change and require concrete evidence for each finding, including guideline violations and stray edits.

   **Continue mode.** To have the implementer of an earlier run apply corrections, such as the findings it should fix, and then review the result, pass that run's transcript:

   ```bash
   pwsh -NoProfile -File '<skill dir>/Invoke-ArchonReview.ps1' \
     -Workspace '<workspace root>' -ContinueFrom '<transcript>' -Corrections '<corrections>' -Feature '<feature request>'
   ```

   `-ContinueFrom` takes the transcript of a completed implementation or correction run. `-Feature` is the original request, which the reviewers check the changes against. The continue step resumes the implementer's own session with the provider, model, and effort recorded for the original run. It uses the implementation permission mode. A historical Archon transcript can require the Archon CLI to look up the original implementer's full session ID.
4. Keep monitoring the same run until it reaches a terminal outcome. Save the exact path it prints after `[workflow] Transcript:`. If it fails, use that transcript to explain what ran, what stayed uncommitted, and the blocker. Avoid a second launch while the first is active or if its outcome is unknown. When the implementer reports `blocked`, the run completes without reviews. Rerun after the user clarifies the request. The two reviewers start independently and inspect the changes using read-only version control commands. Once both finish, the runner resumes each reviewer's own session with the peer's findings. A cross-check fails if the provider returns a different session ID.

## Run evidence

The runner saves each run in `$HOME/.archon-review/runs/<run-id>/`. Use `-EvidenceRoot` to choose another directory outside the workspace. The `transcript.jsonl` file records the request, workspace, run status, step outputs, full session IDs, timings, and reported usage. Each step's directory contains the prompt, JSON schema, provider stdout as JSONL, and stderr. Failed steps keep their available output, and the transcript records the error. These files contain the prompts and workspace output that the providers saw.

## Return a concise protocol

Run [Get-ArchonRunReport.ps1](scripts/Get-ArchonRunReport.ps1) with `-Transcript` set to that exact JSONL path and `-Workspace` set to the run's workspace root. The report command also reads historical Archon transcripts and artifacts. It keeps the JSON contract used by implement-ticket. Report every entry in `Problems` before the findings.

- **Implementer.** When the run implemented changes or continued an implementation (`Implementer.Step` is `implement` or `continue`), start with `Implementer.Status`. If it is `blocked`, the implementer found the request or corrections too unclear to implement and the reviews were skipped: give its `Summary`, any files it says it changed, and its `Questions` for the user to answer by rerunning with a clearer feature description or corrections, then stop the protocol there. Otherwise give its `Summary` briefly, then its `Assumptions` and `Questions` as points for the user's own code review.

- **Timeline.** Give wall time, then one row per agent step with provider, response time including tool work, and a short account of what it returned or confirmed. Note overlap for parallel reviews and cross-checks. Include a skipped or failed step only when it helps explain the run.
- **Budget.** Show token usage by step and in total. Use `UncachedInput`, `CachedInput` (cache reads), `InputCacheWrites`, and `Output`. When the user asks for detailed spend, show one table row per model run and combine `UncachedInput` and `InputCacheWrites` in an **Uncached + writes** column. Show cache reads and output in their own columns. Mark a count as `not reported` if any counter it needs is missing. Use provider-recorded spend when available. Estimate missing Codex costs with the rates below and label partial totals. Use `UsageNote` to explain derived per-turn figures and any overlap. A cross-check runs even when the peer reported no findings.
- **Findings.** [FeatureReviewPrompts.psd1](scripts/FeatureReviewPrompts.psd1) defines the priority scale. Guideline violations are P1. Triage every finding by the peer's `Verdict`. Merge genuine duplicates across reviewers, keep source finding IDs, and present the location, impact, and proposed fix succinctly.
  - **Agreed:** `confirmed`. Preserve priority disagreements between `ProposedPriority` and `PeerPriority`.
  - **Needs a decision:** `disputed` or `needs_evidence`. Give both sides' reasoning; do not dismiss a finding on your own.
  - **One-sided:** `not_assessed`, when the peer's cross-check completed without assessing it.
  - **Verdict unknown:** `cross_check_unavailable`, when the peer's cross-check output is missing. This is lost evidence, not a peer decision; say the verdict is unknown and do not triage the finding as one-sided.
  - Distinguish completed reviews with no findings, and cross-checks with an empty `assessments` array, from missing evidence (`MissingReviewOutputs`).
- **Ask the implementer.** When the implementer's status is `implemented`, give `Implementer.ResumeCommand` in a code block tagged with `Implementer.ResumeShell` (`powershell` on Windows, `bash` elsewhere) so the user can ask the implementer about its decisions during their code review. The command reopens the implementer's own session read-only. Do not run it yourself. Mention that its answers are its recollection of the work, and that it should re-read files changed since the run. If `ResumeCommand` is empty, give `Implementer.Note` instead.
- End with what is left uncommitted for the user to commit or check in, and any material verification limitation. Keep transcripts and raw tool outputs out of the user-facing protocol.

## Estimate Codex cost

Use this snapshot of Standard short-context API prices from November 29, 2026. Rates are in USD per million tokens. [OpenAI API pricing](https://developers.openai.com/api/docs/pricing?context-length=short)

| Model | Uncached input | Cache read | 30m cache write | 12h cache write | Output |
|---|---:|---:|---:|---:|---:|
| `gpt-6.2-astra` | 8.00 | 0.40 | 10.00 | 20.00 | 40.00 |
| `gpt-6.2-sol` | 2.00 | 0.10 | 2.50 | 5.00 | 10.00 |
| `gpt-6-astra` | 10.00 | 1.00 | 12.50 | 25.00 | 50.00 |
| `gpt-6.1-sol` | 2.00 | 0.10 | 2.50 | 5.00 | 10.00 |

For each Codex step with no `RecordedUsd`, use the row for its `Model` and the per-step token counts from the report. Price `UncachedInput` and `InputCacheWrites` at their respective rates. Multiply each token count by its rate, add the products, and divide by 1,000,000. If positive cache writes have no lifetime breakdown, apply the 30m rate and state that assumption. A reported zero write count contributes zero. Codex can emit zero when the underlying response omits the write count.

Label the result **estimated API cost**. For a combined total, add each step's recorded cost where available and its estimate otherwise. Label the combined total as an estimate when it includes one. If the model has no rate in the table, a token counter is missing, or `UsageNote` indicates that usage includes earlier turns, report the available subtotal as partial and explain the gap.
