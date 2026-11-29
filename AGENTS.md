# Archon review

This repository contains the archon-review skill that implements or reviews changes in a Git or Plastic SCM workspace. Two reviewers review the changes independently and then cross-check each other's findings.

- [SKILL.md](SKILL.md) defines how to run the skill and report its results.
- [Invoke-ArchonReview.ps1](Invoke-ArchonReview.ps1) launches the PowerShell pipeline in the target workspace.
- [scripts/Invoke-FeatureReview.ps1](scripts/Invoke-FeatureReview.ps1) runs the provider CLIs and records evidence.
- [scripts/FeatureReviewPrompts.psd1](scripts/FeatureReviewPrompts.psd1) defines the prompts and schemas.
- [.archon/workflows/feature-review.yaml](.archon/workflows/feature-review.yaml) defines the historical Archon workflow.
- [models.yaml](models.yaml) maps workflow aliases to providers, models, and effort settings.
- [scripts/](scripts/) contains shared session helpers, the continuation runner, and the run report.
- [docs/](docs/) contains design notes.

## Dogfooding

Develop in `C:\Develop\archon-review`, with implement-ticket cloned beside it at `C:\Develop\implement-ticket`. Do not rename either folder: implement-ticket's `scripts/Get-RoundFindings.ps1` resolves the report through `..\..\archon-review` relative to its own script folder.

Dogfooding runs use the installed copies in `C:\Users\User\.agents\skills\archon-review` and `C:\Users\User\.agents\skills\implement-ticket`. Claude Code accesses them through the links in `C:\Users\User\.claude\skills`. Treat the installed copies as read-only. The user commits and pushes from the dev clones, then updates the installed copies with `git pull`.

A run uses the installed copy's prompts, `models.yaml`, and scripts, even when the target workspace is `C:\Develop\archon-review`.

## PowerShell compatibility

`Invoke-ArchonReview.ps1` requires PowerShell 7.3 or later. Every script that a workflow bash node runs through `powershell.exe`, and every script it calls or dot-sources, must also run under Windows PowerShell 5.1. Today that means `scripts/Resume-ArchonImplementer.ps1` (the `continue` node) and `scripts/ArchonSession.ps1`, which it dot-sources.

## Report contract with implement-ticket

implement-ticket's `scripts/Get-RoundFindings.ps1` consumes JSON from [scripts/Get-ArchonRunReport.ps1](scripts/Get-ArchonRunReport.ps1). It reads `RunId`, `Completed`, `Transcript`, `Problems`, `MissingReviewOutputs`, `Implementer`, and `Findings`. The whole `Implementer` object is part of the contract and passes through unchanged. The round loop uses `Status` and `Questions`. The handover uses `Summary`, `Assumptions`, and `Questions`.

For each finding in the current two-reviewer report, the consumer reads `Origin`, `AssessedBy`, `Id`, `Location`, `Evidence`, `Impact`, `ProposedFix`, `ProposedPriority`, `Verdict`, `PeerPriority`, and `PeerRationale`. The consumer also accepts findings with a precomputed `Priority`. For that shape it reads `Key`, `Location`, `Evidence`, `Impact`, `ProposedFix`, `Priority`, `Votes`, and `Assessments`.

The fix rule is defined under "Priority of a finding" in [docs/multi-reviewer-design.md](docs/multi-reviewer-design.md): implement-ticket fixes a finding when the median of its votes is P0–P2.

Changes to the report contract or fix rule need a matching change in implement-ticket. Agents in a pipeline run edit only this workspace. If your change affects the report contract or fix rule, name the matching implement-ticket change in your summary or questions. The user makes it in a separate run in the implement-ticket repository.

## Prompt cache

Preserve prompt-cache reuse when changing the pipeline. The initial implementer and each independent review start fresh. A zero cache read on the first model request is expected only for these fresh sessions. Fresh sessions can also hit an existing cache.

Each correction resumes the original implementer session. Each cross-check resumes its own reviewer session. Keep the provider, model, effort, tool settings, and output schema consistent across the two turns.

In pipeline tests, use provider logs to check the first model request of each turn. Record the step, session ID, cached input tokens, and total input tokens for that request. Every continuation and cross-check should read cached input on its first request. Report a zero as a cache miss even if later requests hit. Report missing request-level counters as an unverified check.

## Verification and workspace rules

There is no test suite. Use these checks for the files you change.

- Parse every changed `.ps1` with `[System.Management.Automation.Language.Parser]::ParseFile` and check the parse errors. Repeat under Windows PowerShell 5.1 for scripts that must support it.
- Parse-check every changed YAML file.
- If useful, run `scripts/Get-ArchonRunReport.ps1` read-only with an existing `-Transcript` and the original `-Workspace`. The PowerShell runner saves its transcripts under `$HOME/.archon-review/runs`. Historical Archon transcripts for dev clones are in `C:\Users\User\.archon\workspaces\_folder\<folder name>\logs\*.jsonl`. Their workspace is `C:\Develop\<folder name>`.

List any applicable checks in your response for the user to run.

As an exception to the paid-check rule, a session coordinating a user-authorized pipeline run against this workspace uses the installed launcher, never the dev clone's launcher or runners, for every round. This includes the review-only round after `/simplify`, even when the coordinating session edited files itself. The user can authorize the run through a skill invocation or a request in an existing session.

Preserve unrelated edits. Never commit, push, stash, create or switch branches, or change the base revision.

## Writing

Use plain, short sentences in `SKILL.md`, docs, and comments. Describe the final state. Leave the history of the change to Git.
