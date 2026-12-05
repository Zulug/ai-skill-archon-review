# Feature review

This repository contains the feature-review skill that implements or reviews changes in a Git or Plastic SCM workspace. Reviewers work independently, then cross-check findings from completed peer reviews. The run continues after reviewer usage limits while at least two reviewers remain active.

- [SKILL.md](SKILL.md) defines how to run the skill and report its results.
- [Invoke-FeatureReview.ps1](Invoke-FeatureReview.ps1) launches the PowerShell pipeline in the target workspace.
- [scripts/Invoke-ReviewPipeline.ps1](scripts/Invoke-ReviewPipeline.ps1) runs the provider CLIs and records evidence.
- [scripts/FeatureReviewPrompts.psd1](scripts/FeatureReviewPrompts.psd1) defines the prompts and schemas.
- [models.yaml](models.yaml) maps workflow aliases to providers (`codex`, `claude`, or `agy` for reviewers), models, and effort settings. Each `@reviewer-<letter>` alias defines one reviewer for a fresh run. Continue uses the source run's reviewer set and bindings.
- [prices.json](prices.json) holds the API price snapshot the run report uses to estimate costs the provider does not record.
- [scripts/](scripts/) contains the provider helpers and run reporting and monitoring commands.
- [docs/](docs/) contains design notes.

## README

[README.md](README.md) holds the requirements and the flow. Reflect every change to this repository there. Agents can decide the details marked [ID] (implementation detail) and [D] (debug). The requirements and the rest of the flow change only at the user's request or by the user's decision.

## Dogfooding

Use the existing development checkouts. The `feature-review` and `implement-ticket` checkouts sit side by side in one folder, for example `C:\Develop` on Windows or `~/Develop/ai-skills` on macOS. Keep both folder names. implement-ticket's `scripts/Get-RoundFindings.ps1` resolves the report relative to its own script folder.

Dogfooding runs use the existing installed checkouts under `~/.agents/skills`. Claude Code accesses them through the links in `~/.claude/skills`. Treat the installed copies as read-only. The user commits and pushes from the dev clones, then updates the installed copies with `git pull`.

A run uses the installed copy's prompts, `models.yaml`, and scripts, even when the target workspace is the development checkout.

## PowerShell compatibility

The launcher and scripts require PowerShell 7.3 or later.

## Report contract with implement-ticket

implement-ticket's `scripts/Get-RoundFindings.ps1` consumes JSON from [scripts/Get-ReviewRunReport.ps1](scripts/Get-ReviewRunReport.ps1). It reads `RunId`, `Completed`, `Transcript`, `Problems`, `MissingReviewOutputs`, `Implementer`, and `Findings`. The whole `Implementer` object is part of the contract and passes through unchanged. The round loop uses `Status` and `Questions`. The handover uses `Summary`, `Assumptions`, and `Questions`. `Implementer.EvidenceResults` contains `Key`, `Result` (`found` or `not_found`), and `Evidence` for each conditional correction.

`Findings` contains open issues. Each entry has `Key`, `Location`, `Evidence`, `Impact`, `ProposedFix`, `Priority`, `Votes`, `Assessments`, `SourceIds`, `Status`, `TriageNote`, `SuspectedFalsePositive`, and `Outcome`. `Votes` is a string array. A needs-evidence vote uses `needs_evidence:<Px>` with the effective priority. Assessment entries have `Reviewer`, `Verdict`, `Priority`, `Rationale`, `EvidenceToCheck`, `IfFound`, and `IfNotFound`. `Resolved` contains resolved issues and retains their votes and assessments. Only open issues have an `Outcome`. Missing triage output appears under `Problems` and the report returns individual source findings in `Findings`.

The fix rule is defined under "Priority of a finding" in [docs/multi-reviewer-design.md](docs/multi-reviewer-design.md). `Outcome` is `fix`, `fix_if_evidence_found`, or `not_fixed`. Conditional fixes carry a nonempty `EvidenceChecks` list. It includes a check if finding its evidence can bring the median to P0–P2 for at least one combination of results from the other checks. Each check has `SourceId`, `Reviewer`, `EvidenceToCheck`, `IfFound`, `IfNotFound`, and the effective `Priority`. Earlier check source IDs use the original run ID. The suspected false-positive flag is informational.

IMP-3 updates implement-ticket to use the precomputed shape, read `Status`, `SourceIds`, `Resolved`, and `SuspectedFalsePositive`, and leave the open issues and fixes lists to feature-review. It uses `Outcome` to select corrections and passes the issue's `Outcome`, `Key`, `Votes`, and `EvidenceChecks` for conditional fixes.

IMP-8 adds `Reviewers` to every report. Each entry has `Letter`, `Provider`, `Model`, `Status` (`active` or `absent`), `Reason`, and `Step`. An absence adds a `Problems` entry naming the reviewer, step, and reset time when known. `MissingReviewOutputs` excludes outputs skipped or lost to a recorded absence. An absent reviewer's completed findings keep their finder votes. Its peer votes and assessment verdicts are `absent`. Both medians exclude `absent` votes. The implement-ticket consumer needs to pass through `Reviewers` and preserve `absent` votes and verdicts while excluding those votes from any conditional fix median.

Changes to the report contract or fix rule need a matching change in implement-ticket. Agents in a pipeline run edit only this workspace. If your change affects the report contract or fix rule, name the matching implement-ticket change in your summary or questions. The user makes it in a separate run in the implement-ticket repository.

Failed terminal events include `Reason`, `Recoverable`, and `NextAction`. `Reason` has `Class` and `Step`, plus `Provider`, `Model`, `LimitWindow`, `ResetsAt`, and `Message` when available. `Recoverable` is `fresh`, `resume`, or `retry`. The implement-ticket round helper passes all three fields from the terminal event into its compact result. `Problems` lists each failed step by name, class, and message, including a failed triage step in a completed run. On failed runs, `Steps` keeps each completed step's output, session ID, and usage.

IMP-9 consumes the terminal event `Type: paused` with `Reason`, `Recoverable: resume`, `NextAction`, and `NextPhase`. The reason class is `user_pause` or `usage_limit`. Request a pause with `scripts/Suspend-ReviewRun.ps1 -RunId [-EvidenceRoot]`. Resume with the paused event's transcript via `Invoke-FeatureReview.ps1 -ResumeFrom` and a new run ID. A changed workspace appears in `Problems`. The report follows `resume_from` for the steps of the same round and `continue_from` for earlier review rounds.

## Prompt cache

Preserve prompt-cache reuse when changing the pipeline. The initial implementer and the first independent reviews start fresh. A returning reviewer starts fresh when it has no completed session in the round history. A zero cache read on the first model request is expected only for fresh sessions. Fresh sessions can also hit an existing cache.

Each correction resumes the original implementer session. Later reviews and each cross-check resume their own reviewer sessions. Continue resumes the previous triage session when available. Keep the provider, model, effort, tool settings, and output schema consistent across turns.

In pipeline tests, use provider logs to check the first model request of each turn. Record the step, session ID, cached input tokens, and total input tokens for that request. Every continuation and cross-check should read cached input on its first request. Report a zero as a cache miss even if later requests hit. Report missing request-level counters as an unverified check.

## Verification and workspace rules

Use these checks for the files you change.

- Parse every changed `.ps1` with `[System.Management.Automation.Language.Parser]::ParseFile` and check the parse errors.
- Parse-check every changed YAML file.
- Run `pwsh -NoProfile -File scripts/Test-ReviewRunWait.ps1` for the local monitoring and report fixtures.
- If useful, run `scripts/Get-ReviewRunReport.ps1` read-only with an existing PowerShell `-Transcript` and the original `-Workspace`. New runs save transcripts under `$HOME/.feature-review/runs`.

List any applicable checks in your response for the user to run.

As an exception to the paid-check rule, a session coordinating a user-authorized pipeline run against this workspace uses the installed launcher, never the dev clone's launcher or runners, for every round. This includes the review-only round after `/simplify`, even when the coordinating session edited files itself. The user can authorize the run through a skill invocation or a request in an existing session.

Preserve unrelated edits. Never commit, push, stash, create or switch branches, or change the base revision.

## Writing

Use plain, short sentences in `SKILL.md`, docs, and comments. Describe the final state. Leave the history of the change to Git.
