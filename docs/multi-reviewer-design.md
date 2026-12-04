# More than two reviewers

The pipeline uses two reviewers today. The priority and duplicate rules also apply to the two-reviewer pipeline.

## Cross-check volume

Each reviewer assesses every finding of every other reviewer, never its own. With *k* reviewers
and *N* findings in total, the cross-checks produce *(k − 1) × N* verdicts: *N* with two
reviewers, *2N* with three. *N* also grows, mostly with duplicates.

## Priority of a finding

A finding's priority is the median of its votes. The finder votes the priority it proposed,
and each peer votes its cross-check verdict.

- A peer that confirms votes its own priority. A confirmation marked `unassigned` votes the
  finder's priority.
- A peer that disputes or asks for evidence votes `dispute` or `needs_evidence`.
- Votes rank **P0 > P1 > P2 > P3 > dispute = needs_evidence**.
- With an even number of votes, the lower of the two middle votes wins.
- When the median is `dispute` or `needs_evidence`, the report says which. A tie between the
  two is reported as `dispute`.
- If a required assessment is missing, the priority is unknown. The report preserves the
  available votes and identifies the missing verdict.

| Votes | Priority |
|---|---|
| P0, P0, P3 | P0 |
| P1, P2, P3 | P2 |
| P1, P3, P3 | P3 |
| P0, P2, dispute | P2 |
| P0, dispute, dispute | dispute |
| P0, P0, needs_evidence | P0 |
| P1 + P2 (two reviewers) | P2 |
| P1 + P3 (two reviewers) | P3 |
| P1 + dispute (two reviewers) | dispute |

The fix threshold for an open issue is a median of P0–P2. For a finding with two votes, the
peer must confirm and both votes must be P0–P2. Priorities of `dispute` and `needs_evidence`
need the user's decision.

## Duplicates

Triage merges findings that describe the same issue. It keeps every current and previously
open source ID and re-checks open issues against the current code each round. The report
pools every vote from every source finding and applies the same median rule to the entire
pool. It preserves the recorded assessments. Triage supplies no votes.

Current source IDs use `a/F1` or `b/F1`. Earlier source IDs use the original run ID as a
prefix, such as `<RunId>/a/F1`. The report follows the continuation history to read
the original votes and assessments.

`Findings` holds open issues with status `new`, `still_open`, or `regressed`. Issues
verified as `resolved` appear in `Resolved`.

- `new` uses only current sources.
- `still_open` needs a previous open source.
- `resolved` needs a previous open source and cannot include a current source.
- `regressed` uses a previously resolved source. The report checks for an earlier source
  outside the previous open issues.

## Suspected false positives

If a current reviewer re-reports a previously open issue, triage keeps it `still_open` with
its votes. When triage verifies that the fix covers the current finding, it sets
`SuspectedFalsePositive` with the reason and evidence. The flag informs the caller and
user. The fix rule remains a median of P0–P2 for open issues.

## Orchestration changes

- Add a review step and a cross-check step per reviewer. Every cross-check depends on every
  review, so the slowest review gates the cross-checks.
- Replace each cross-check step's single peer review and the report's `review_a`/`review_b` mapping with lists.
- Prefix finding IDs with their reviewer, such as `b/F1`, because each reviewer chooses its
  own IDs. Each cross-check must assess every peer finding exactly once.

## Independence and cost

With only two providers in use, a third reviewer repeats a provider and tends to miss
and confirm the same things as its twin. Make it differ on purpose, by model, effort, or
focus, such as guidelines and style only or correctness and concurrency only.

A review costs far more than a cross-check. In one large measured change the reviews read 1.63M
and 1.36M input tokens, and the cross-checks 0.27–0.41M each. A third reviewer adds about one
review, roughly half the current cost again. Cross-checks stay cheap because they resume
cached sessions.

## First experiment

Rerun a past change of realistic size with a third review only and no
cross-checks. Count how many of its findings are new and how many repeat the existing two
reviews. If most repeat, the third reviewer is not worth its cost.
