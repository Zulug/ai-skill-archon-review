# Feature review

This repository contains the feature-review skill that implements or reviews changes in a Git or Plastic SCM workspace. Two reviewers review the changes independently and then cross-check each other's findings.

- [SKILL.md](SKILL.md) defines how to run the skill and report its results.
- [Invoke-FeatureReview.ps1](Invoke-FeatureReview.ps1) launches the PowerShell pipeline in the target workspace.
- [scripts/Invoke-ReviewPipeline.ps1](scripts/Invoke-ReviewPipeline.ps1) runs the provider CLIs and records evidence.
- [scripts/FeatureReviewPrompts.psd1](scripts/FeatureReviewPrompts.psd1) defines the prompts and schemas.
- [models.yaml](models.yaml) maps workflow aliases to providers, models, and effort settings.
- [scripts/](scripts/) contains the provider helpers and run reporting and monitoring commands.
- [docs/](docs/) contains design notes.

## README

[README.md](README.md) holds the requirements and the flow. Reflect every change to this repository there. Agents can decide the details marked [ID] (implementation detail) and [D] (debug). The requirements and the rest of the flow change only at the user's request or by the user's decision.

## Dogfooding

Runs and tests use the copy installed in the host's skill folder and find it by the skill's name. A test runner installs the copy under test there before it starts the agent. Nothing resolves a development checkout by its location.

Use the existing development checkout under `C:\Develop`. Dogfooding runs use the existing installed checkouts under `C:\Users\User\.agents\skills`. Claude Code accesses them through the links in `C:\Users\User\.claude\skills`. Treat the installed copies as read-only. The user commits and pushes from the dev clones, then updates the installed copies with `git pull`.

A run uses the installed copy's prompts, `models.yaml`, and scripts, even when the target workspace is the development checkout.

## PowerShell compatibility

The launcher and scripts require PowerShell 7.3 or later.

## Result contract

Callers use only the skill and the result that [SKILL.md](SKILL.md) defines. This skill knows nothing about its callers. Scripts, run files, and the report shape behind the skill can change freely. Change the result only by the user's decision, and update the README with it.

## Prompt cache

Preserve prompt-cache reuse when changing the pipeline. The initial implementer and each independent review start fresh. A zero cache read on the first model request is expected only for these fresh sessions. Fresh sessions can also hit an existing cache.

Each correction resumes the original implementer session. Each cross-check resumes its own reviewer session. Keep the provider, model, effort, tool settings, and output schema consistent across the two turns.

In pipeline tests, use provider logs to check the first model request of each turn. Record the step, session ID, cached input tokens, and total input tokens for that request. Every continuation and cross-check should read cached input on its first request. Report a zero as a cache miss even if later requests hit. Report missing request-level counters as an unverified check.

## Verification and workspace rules

Use these checks for the files you change.

- Parse every changed `.ps1` with `[System.Management.Automation.Language.Parser]::ParseFile` and check the parse errors.
- Parse-check every changed YAML file.
- Run `pwsh -NoProfile -File scripts/Test-ReviewRunWait.ps1` for the local monitoring, launch, notification, and report fixtures. It uses a fake provider and calls no paid service.
- If useful, run `scripts/Get-ReviewRunReport.ps1` read-only with an existing PowerShell `-Transcript` and the original `-Workspace`. New runs save transcripts under `$HOME/.feature-review/runs`.

List any applicable checks in your response for the user to run.

As an exception to the paid-check rule, a session coordinating a user-authorized pipeline run against this workspace uses the installed launcher, never the dev clone's launcher or runners, for every round. This includes the review-only round after `/simplify`, even when the coordinating session edited files itself. The user can authorize the run through a skill invocation or a request in an existing session.

Preserve unrelated edits. Never commit, push, stash, create or switch branches, or change the base revision.

## Writing

Use plain, short sentences in `SKILL.md`, docs, and comments. Describe the final state. Leave the history of the change to Git.
