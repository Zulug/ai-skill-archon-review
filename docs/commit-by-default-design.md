# Commit by default

Status: design, not implemented. Today every run leaves its changes pending in the workspace.

## Goal

The default run implements a feature in a clean workspace, records the change in version
control, and reviews exactly that change. The result is a visible diff with a history of how
the change was made. Reviews can also target any revision, whatever the workspace holds.
Today's behavior, where changes stay pending, remains available with `-PendingChanges`.

## Modes

| Call | Implements | Records the change | Reviews |
|---|---|---|---|
| `-Feature` (default) | yes, in a clean workspace | the implementer commits (git, not pushed) or checks in (Plastic) | base..new revision |
| `-Feature -PendingChanges` | yes | no, changes stay pending (today's default) | pending changes |
| `-ContinueFrom … -Corrections …` | corrections in the earlier implementer session | yes, one more commit or check-in per round | the first run's base..new revision |
| `-ContinueFrom … -PendingChanges` | corrections | no | pending changes |
| `-ReviewOnly -Diff <spec>` | no | no | the given revisions |
| `-ReviewOnly -PendingChanges` | no | no | pending changes (today's `-ReviewPending`) |

Compatibility: `-ReviewPending` stays as an alias for `-ReviewOnly -PendingChanges`, and
`-Base <rev>` for `-ReviewOnly -Diff '<rev>...HEAD' -PendingChanges`, which covers what it
covers today. Both are git-only combinations of a range with pending changes on top.

## Before implementing

The launcher cannot ask the user anything, so these checks are split between the agent
following SKILL.md and the launcher.

- **Branch.** The change lands on the current branch in both systems. Before launching, the
  agent confirms the branch with the user, unless the user's request names a branch and it
  matches the current one. In git a detached HEAD stops the run. In Plastic the branch comes
  from the workspace's selector.
- **Clean workspace.** The launcher stops before any agent runs when the workspace has
  modified, deleted, or untracked files; ignored files do not count. In git this is
  `git status --porcelain -uall`, in Plastic `cm status --all` with private files. The error
  lists the files. The agent then asks the user whether to run with `-PendingChanges`, to clean
  up the workspace themselves, or to cancel. The skill never stashes, shelves, or commits the
  user's own changes.

The clean check is what makes recording the change safe: everything in the workspace at the
end of the implementer's turn is its own work.

## Recording the change

The implementer records its own change as the last part of its turn, so the pipeline gains no
step between implementation and review. The implement and continue prompts change from "leave
every change uncommitted" to:

- **git:** commit everything in the workspace in one commit, and do not push. The clean check
  guarantees that everything there is the implementer's work.
- **Plastic:** check in everything, including private files, in one changeset. A check-in
  publishes the changeset to the server branch, so in Plastic the change is shared as soon as
  it is recorded.
- **Message:** follow the project's conventions in its instruction files.
- **Hooks and triggers:** if a git hook or a Plastic trigger rejects the change, fix what it
  reports and try once more. Never bypass hooks. If the second attempt fails, or recording
  fails for another reason, such as a missing identity or signing that needs a passphrase,
  leave the changes pending and say why in the summary.

The implementer's output gains a `recorded_revision` field: the commit SHA or changeset
number, or empty when nothing was recorded. In the recording modes the reviews run only when
the status is `implemented` and `recorded_revision` is set, so a failed recording cannot be reviewed as if
it were complete. The launcher passes the base revision (git HEAD, or the Plastic changeset
the workspace is on) as a workflow input, and the report checks afterwards that the recorded
revision follows the base and that the workspace is clean.

- **No change.** If the implementer changed nothing, it reports `implemented` with an empty
  `recorded_revision` and says so; the reviews are skipped.
- **Blocked implementer.** Nothing is recorded, and any edits stay pending, so the next run
  hits the clean check.

A deterministic record step after the implement step was the alternative. It would not depend
on the implementer following the prompt, but it adds a step and a retry path back into the
implementer session. The checks above catch an implementer that does not record its change.

## Continue mode

Each round records one more commit or check-in, so every round's fixes stay a visible diff.
The reviewers review the whole feature from the first run's base, not only the last round:
the report exposes that base, and the continue run reads it from the transcript it continues.

Before a recording continue round, the launcher checks that the workspace is clean and still
on the revision the earlier run recorded. If someone committed or checked in since, the range
would include their work, so the run stops and the agent asks the user.

## Reviewing

Reviewers run in parallel and stay static: they do not build, run, or test anything. They base
findings on the code and its version history. The rule goes into `review_rules`, so the
cross-checks, which resume the reviewers' sessions, follow it too. Only the implementer runs
code.

What the reviewers may read depends on whether the workspace matches the reviewed revision:

- **Matching:** the workspace is clean and on the end revision of the reviewed range. This is
  the default after recording. Reviewers may read workspace files, and in git the Claude
  reviewer runs the `code-review` skill on the range.
- **Not matching:** any other `-ReviewOnly -Diff` run. Reviewers read every file through
  version control, with `git show <rev>:<path>` or `cm cat <path>#<spec>`, never from the
  workspace. The Claude reviewer uses the plain review prompt, because `code-review` reads
  workspace files. Pending changes in the workspace then do not matter, so no question is
  asked, and nothing is copied, which a Plastic workspace of several hundred gigabytes rules
  out.

`-Diff` accepts:

- **git:** a commit (reviewed against its parent), `A..B`, or `A...B` (from their merge base).
- **Plastic:** a changeset, a changeset range, a branch (its changes since it was created), or
  a shelveset (`sh:<id>`).

The launcher resolves the spec before any agent runs and passes the reviewers a `vcs_guide`
naming the exact base and end revisions and the commands to list and read them.

## Implementer checks

Because reviewers no longer run code, the implement and continue prompts say that the
implementer is the only one who runs builds and tests. Across rounds it keeps track of what
each change needs re-tested. Its summary must list the checks it ran and the checks it could
not run and why, for example a Unity test run that failed because the project was open in the
editor. Reviewers still do not see the implementer's report.

## Report and SKILL.md

- The report gains a `Change` object: version control, branch, base, end revision, and the
  commits or changesets the run recorded. A failed recording, a recorded revision that does
  not follow the base, or pending changes left after recording are listed in `Problems`.
- The protocol ends with what was recorded instead of what is left uncommitted: in git the
  commits, not pushed; in Plastic the changesets, already on the server.
- SKILL.md describes the branch confirmation, the clean-workspace question and its options,
  and the static-review rule.

## implement-ticket

- Each archon-review round records its own commit or check-in, so implement-ticket commits
  nothing between rounds.
- The agent confirms the branch once, when the user approves the plan, and names it in the
  brief, so archon-review does not ask again.
- After `/simplify`, if it changed anything, the session records those changes itself in one
  commit or check-in. The review-only round then runs with `-ReviewOnly -Diff` from round 1's
  base to the new revision, which covers the whole feature as that round does today.
- The ground rule "never commit" becomes "commit only the `/simplify` changes", and the
  handover lists the recorded commits or changesets instead of saying the changes are
  uncommitted.

## Open points

- **Review after `/simplify`.** The design reviews the whole feature again, as today. Reviewing
  only the `/simplify` commit would be cheaper but would miss interactions with the earlier
  rounds.
- **Plastic shelvesets.** Check on Windows that `cm diff` and `cm cat` accept `sh:<id>` specs
  as the reviewers' guide assumes.
- **Implementer checks for reviewers.** Passing the implementer's list of checks to the
  reviewers would add no step, but a reviewer may then trust a check it should question. Left
  out.
