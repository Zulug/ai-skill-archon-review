# More than two reviewers

Implemented. The pipeline uses every `@reviewer-<letter>` alias in `models.yaml`, with a minimum of two reviewers. The default configuration uses a and b.

## Cross-check volume

Each active cross-checker assesses every finding from completed peer reviews. If all *k* reviewers
complete both steps with *N* findings in total, the cross-checks produce *(k − 1) × N* verdicts: *N* with two
reviewers, *2N* with three. *N* also grows, mostly with duplicates.

## Priority of a finding

The finder votes its proposed priority. Each peer contributes a cross-check vote. Cross-checkers
do not see the finder's priority, so each judges the priority on its own.

- A peer that confirms votes its own priority, P0–P3.
- A peer that disputes sets priority to `none` and votes `dispute`. A dispute with any other
  priority also votes `dispute`.
- A peer that asks for evidence names what to check and proposes a resolution for each result.
  Its vote is recorded as `needs_evidence:<Px>` with its own priority, P0–P3. The priority
  applies if the evidence is found.
- A confirmation or needs-evidence assessment with priority `none` counts as `dispute`. The
  report lists it under problems, and it creates no evidence check.
- Older transcripts can hold `unassigned` instead of a priority. The report reads it as the
  finder's priority.
- A reviewer absent at review or cross-check contributes an `absent` vote and verdict to
  each peer finding. If it completed its review, its findings keep their finder votes and
  the working peers assess them.

The report excludes `absent` votes from both medians. A completed round has at least two
working reviewers, so each finding has at least two expected votes. Priorities rank
P0 > P1 > P2 > P3 > dispute.
The optimistic median counts a needs-evidence vote at its recorded priority. The pessimistic
median ranks it with dispute. When both vote types tie at the median, the report uses `dispute`.
Both medians use the lower middle vote for an even count.

- If the pessimistic median is P0–P2, the outcome is `fix`.
- If only the optimistic median is P0–P2, the outcome is `fix_if_evidence_found`. The report
  gives the optimistic priority and the evidence checks with their proposed resolutions.
- Otherwise the outcome is `not_fixed`.

The report gives the pessimistic priority for other issues. If a required assessment is
missing, the report keeps the available votes and leaves priority unknown. The outcome is
`not_fixed`.

| Votes | Outcome | Priority |
|---|---|---|
| P1, P2 | `fix` | P2 |
| P1, P2, absent | `fix` | P2 |
| P1, needs_evidence:P2, absent, absent | `fix_if_evidence_found` | P2 |
| P1, P3, absent | `not_fixed` | P3 |
| P1, needs_evidence:P1 | `fix_if_evidence_found` | P1 |
| P1, needs_evidence:P3 | `not_fixed` | needs_evidence |
| needs_evidence:P1, needs_evidence:P2 | `fix_if_evidence_found` | P2 |
| needs_evidence:P1, needs_evidence:P3 | `not_fixed` | needs_evidence |
| P1, P2, needs_evidence:P1 | `fix` | P2 |
| P1, needs_evidence:P2, P3 | `fix_if_evidence_found` | P2 |
| P1, P1, P3 | `fix` | P1 |
| needs_evidence:P2, needs_evidence:P2, P3 | `fix_if_evidence_found` | P2 |
| P1, needs_evidence:P2, needs_evidence:P3 | `fix_if_evidence_found` | P2 |

For a conditional fix, the report keeps a check if its evidence can bring the median to P0–P2
for at least one combination of results from the other checks. A P3 vote can never do this.
Any P0–P2 check can do it if enough other checks succeed to leave the issue one vote short.
In the last example, the report keeps the P2 check. With P2, needs_evidence:P2, P1, and
needs_evidence:P1, the report keeps both checks because either one can bring the median to P2
or higher. Every conditional fix has at least one check. The report retains all votes and
their priorities.

The implementer verifies the listed checks before editing and excludes `absent` votes. A listed vote counts at its priority
when the evidence is found. All other needs-evidence votes count as dispute. The implementer fixes
the issue when the resulting median is P0–P2. It reports `not_found` when the median falls below P2
and records what it checked and found for each listed check.

Triage re-checks a `not_found` result against the code. If it agrees that the median fell below P2
and the issue has no current findings, it resolves the issue. Its note says which listed evidence
was missing and which was found. Reviewers can raise the issue again with new evidence.

## Duplicates

Triage merges findings that describe the same issue. It keeps every current and previously
open source ID and re-checks open issues against the current code each round. The report
pools every vote from every source finding and applies the same median rule to the entire
pool. It preserves the recorded assessments. Triage supplies no votes.

Current source IDs use the reviewer's letter as a prefix, such as `c/F1`. Earlier source IDs
also include the original run ID, such as `<RunId>/c/F1`. The report follows the continuation history to read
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
user. The report still computes the outcome from the source votes.

## Orchestration changes

- The pipeline marks a reviewer absent for the round when its review or cross-check hits
  a usage limit. It continues with at least two active reviewers and pauses below two.
- Cross-checks run among reviewers that completed their reviews. Each assesses every finding
  from those peers exactly once. It uses the reviewer's prefix in the finding ID, such as
  `b/F1`. Triage receives the completed reviews and cross-checks and the list of absences.
- Continue tries the full reviewer set again with the recorded bindings. A returning reviewer
  resumes its latest completed session in the run history or starts fresh with the earlier issues.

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
