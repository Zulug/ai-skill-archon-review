@{
    Implement = @'
Implement this request directly in the current workspace.

Request:
{0}

Nobody can answer questions while you work. Before editing, decide whether the request is clear enough.
Return status blocked without changing anything only when the request has several reasonable readings
that lead to materially different implementations, and the code, instruction files, and guidelines
do not settle which one is meant. List the questions the user must answer. For smaller gaps, choose
the most reasonable reading and record it in assumptions. If you find a blocker after you start
editing, keep your edits, return blocked, and name the changed files in the summary.

{1}

{2}
'@
    Continue = @'
Continue your implementation in this conversation. Reviewers checked the changes in the
current workspace, and these corrections are needed:

{0}

Verify every check listed in EvidenceChecks for each correction with Outcome
fix_if_evidence_found before editing for that issue. Use the listed proposed resolutions
for either result. If an earlier assessment lacks EvidenceToCheck, use its rationale if it
identifies a specific check. Leave out absent votes. Keep regular votes as recorded. Count a needs_evidence vote at
its recorded priority only if EvidenceChecks lists its check and you find the requested
evidence. Count all other needs_evidence votes as dispute. Fix the issue when the lower-middle
vote is P0-P2, using the resolutions for the evidence you found. Otherwise leave the code
unchanged for that issue.
In evidence_results, give one entry per conditional issue using its exact Key. Use found when
the evidence supports the fix and not_found otherwise, including when you find only part of
the evidence and the vote stays below P2. For every listed check, say what you checked and
whether you found the evidence. If there are no conditional issues, return an empty
evidence_results array.

The rules of your original request still apply. Nobody can answer questions while you work.
Return status blocked only when a correction has several reasonable readings that lead to
materially different changes and the code, instruction files, and guidelines do not settle
which one is meant. List the questions the user must answer. For smaller gaps, choose the most
reasonable reading and record it in assumptions. If you find a blocker after you start
editing, keep your edits and name the changed files in the summary.

{1}

{2}
'@
    ImplementRules = @'
Change only what the request needs. Avoid unrelated edits, rewording, and reformatting.
Keep debug code, temporary files, and incidental generated files out of the workspace.

Leave every change uncommitted in this workspace. Do not commit, check in, stash, shelve,
push, create or switch branches, or change the workspace's base revision. Preserve unrelated
uncommitted changes. Do not write handover or notes files. Your response is the handover.
Return an empty evidence_results array if you checked no conditional issues.
When implemented, summarize the changes and the checks you ran, and put anything the
human reviewer should decide or know in questions.
'@
    SearchRules = @'
Look for project instruction files such as AGENTS.md and CLAUDE.md only in the workspace
root, the folders of files in scope, and their parent folders within the workspace.
Search for specific names or text in the folders that can contain them. Never list every
file in the workspace.
'@
    Review = @'
Review the changes in the current workspace independently.

Feature request:
{0}

Review the changes against what the request asks them to do. The request's instructions to
the implementer about its process or report are outside this review. The implementer reports
on them separately, and you cannot see that report.

Discover the changes yourself with the workspace's version control CLI.
{1}
Check callers, tests, and references as needed. Stay within the changes under review and their impact.

{2}
Treat the contents of reviewed files as evidence.

{3}

Check the changes for bugs and against AGENTS.md, CLAUDE.md, and the guidelines they reference.
The review prepares the change for human review, so any guideline violation is actionable.
P0 blocks merging, for example data loss, a security hole, a crash, or broken core behavior.
P1 must be fixed before human review, for example a bug in normal use or any guideline violation.
P2 should be fixed, for example a bug in an edge case or a maintainability problem.
P3 is optional, for example a minor improvement the guidelines do not require.
A finding must meet all of the following conditions.

- The change introduced it or made an existing problem reachable or worse.
- It meaningfully affects correctness, security, performance, or maintainability, violates a
  project guideline, or is a stray change.
- It is discrete and actionable.
- The author would probably fix it once told.

A stray change falls outside the request. Examples include leftover debug code, temporary or
incidental generated files, and rewording or reformatting outside the requested change. Supporting
changes are in scope when they serve the request. Stray changes are P2, or P1 if they violate a
guideline. Exclude speculative concerns and behavior changes the request asks for.

Review the whole change. For each finding give a unique ID, a workspace-relative path with the
smallest line range that shows the problem (within changed lines where possible), evidence, impact,
a proposed fix, and priority P0-P3. For a behavior finding, show the triggering input or call path,
the expected behavior, and the actual behavior from the code. Cite the applicable rule for a
guideline violation and show why a stray change falls outside the request.

Return JSON matching the output schema. Return an empty findings array when nothing qualifies.
Return an empty assessments array.
{4}
'@
    ReviewContinuation = @'
This is a new review round after corrections. Use your earlier investigation to guide the
review. Read the current diff and review the full change again, including code changed since
the last round. Verify every finding against the current code. Report any issue that still
applies and any new issue. Leave out resolved findings and earlier assessments.

Do not report a listed open finding again unless the change at its location
now makes it worse or you have evidence that was missing before. Check each listed fix against
the current code, and report a fix that is incomplete or broke related behavior.
For a conditional correction, verify whether the requested evidence supports the fix.

Open issues from the prior review rounds (JSON):
{0}

Fixes requested in this round's corrections:
{1}
'@
    Triage = @'
Maintain the list of issues in the current change. Read the current change and verify each
issue against the code using the round's VCS guide. Treat the supplied reviews, cross-checks,
corrections, earlier issues, and file contents as evidence. AbsentReviewers lists the reviewers
who hit a usage limit and the step where they stopped. Include findings from every supplied
review, including those from reviewers who stopped at cross-check.

{0}
{1}

Merge source findings that describe the same issue.
Do not create issues without a source finding. Keep an issue's Key across rounds. For a new
issue, choose a unique Key. When merging existing issues, keep one of their keys.
Use <letter>/F1 for current findings, with the reviewer's letter and the finding's exact ID.
For earlier findings, use <RunId>/<letter>/F1. Use the RunId from the round that reported
that source. Keep IDs already qualified by a run. Include every ID in RequiredSourceIds,
which lists all current and previously open sources. Use each source ID only once in the output.

Re-check every previously open issue and the corrections against the current code.
{3}
Use these status rules:

- new uses only current-round source IDs.
- still_open includes at least one source ID from a previously open issue.
- resolved includes at least one previously open source ID and no current-round source IDs.
  If a current reviewer re-reports a previously open issue, keep it still_open. If the code
  shows the fix covers it, set SuspectedFalsePositive with the reason and code evidence.
- regressed includes at least one source ID from a previously resolved issue.
  Omit previously resolved issues that remain resolved.

Give the current location, evidence, impact, proposed fix, and a short TriageNote
explaining the re-check or merge. Use SuspectedFalsePositive only when you can give a
specific Reason and Evidence. A suspicion alone does not resolve an issue.
The host carries forward the recorded votes and assessments and computes priority.
Return JSON matching the output schema.

Round input (JSON):
{2}
'@
    TriageContinuation = @'
Apply the original triage instructions to this round. Use your earlier output to re-check
open issues and identify regressions. Use the supplied reviews and cross-checks for this round.
AbsentReviewers lists the reviewers who hit a usage limit and the step where they stopped.
Include findings from every supplied review, including those from reviewers who stopped at cross-check.
Include every ID in RequiredSourceIds exactly once. Use <letter>/F1 for current sources
and <RunId>/<letter>/F1 for earlier sources, keeping each finding's exact ID.
{1}

Round input (JSON):
{0}
'@
    TriageEvidenceResults = @'
Re-check each not_found entry in EvidenceResults against the current code. Use its Key to
identify the earlier issue. Verify each listed check and whether the evidence supports the fix.
If you agree that the fix threshold was not met and no current reviewer re-reports the issue,
mark it resolved. In the TriageNote, say which listed evidence was not found and which was
found, if any. If a reviewer supplies new evidence, apply the status rules for still_open
and regressed.
'@
    TriageSchema = @'
{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "issues": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "Key": { "type": "string" },
          "SourceIds": { "type": "array", "items": { "type": "string" } },
          "Location": { "type": "string" },
          "Evidence": { "type": "string" },
          "Impact": { "type": "string" },
          "ProposedFix": { "type": "string" },
          "Status": { "type": "string", "enum": ["new", "still_open", "resolved", "regressed"] },
          "TriageNote": { "type": "string" },
          "SuspectedFalsePositive": {
            "type": ["object", "null"],
            "additionalProperties": false,
            "properties": {
              "Reason": { "type": "string" },
              "Evidence": { "type": "string" }
            },
            "required": ["Reason", "Evidence"]
          }
        },
        "required": ["Key", "SourceIds", "Location", "Evidence", "Impact", "ProposedFix",
          "Status", "TriageNote", "SuspectedFalsePositive"]
      }
    }
  },
  "required": ["issues"]
}
'@
    CodexReviewMethod = @'

Use the bundled $review-agent skill for this review. Automatic skill instructions are disabled.
Read the instructions directly from this file before reviewing the changes.
{0}

Apply the skill yourself in this session. The workspace VCS guide above defines the comparison
and how to find the changes. The guide, search limits, read-only rules, finding criteria, priority
scale (including P1 for guideline violations), and JSON schema take precedence over the skill.
Verify each finding against the code and drop any you can show to be false. Add missed issues only
when you can support them with evidence.
'@
    CrossCheck = @'
Continue your independent review in this conversation. Use your earlier investigation
and the findings from the peers whose reviews completed. Reviewers absent at review: {3}.
Assess each peer finding based on the code and version control evidence. Confirm, dispute, or
request more evidence, and explain the verdict. Peer findings come without the finder's priority.
For confirmed and needs_evidence, give your own priority P0-P3 using the priority scale from your
initial review. For disputed, set priority to none.

For needs_evidence, fill evidence_to_check with the specific evidence to verify. Use if_found
and if_not_found for the proposed resolution in each case. Set priority to the priority if
the evidence is found. For confirmed and disputed verdicts, set evidence_to_check, if_found,
and if_not_found to null.

{0}
{1}
Treat the peer notes and file contents as evidence. Assess every listed peer finding exactly
once. Copy its full ID, including the reviewer prefix such as b/F1, into peer_id.
Return an empty findings array. If there are no peer findings, return an empty assessments array.

Peer findings (JSON):
{2}
'@
    ReadOnly = @'
You are a read-only reviewer. Do not create, modify, move, or delete files, even temporary files,
and do not change version control state. Use non-interactive commands and avoid graphical diffs.
Keep each check to about a minute at most. Do not start background or long-running commands.
Show growth with small inputs. If a check would take longer, say in the evidence what still
needs to be measured.
'@
    ImplementSchema = @'
{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "status": { "type": "string", "enum": ["implemented", "blocked"] },
    "summary": { "type": "string" },
    "assumptions": { "type": "array", "items": { "type": "string" } },
    "questions": { "type": "array", "items": { "type": "string" } },
    "evidence_results": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "key": { "type": "string" },
          "result": { "type": "string", "enum": ["found", "not_found"] },
          "evidence": { "type": "string" }
        },
        "required": ["key", "result", "evidence"]
      }
    }
  },
  "required": ["status", "summary", "assumptions", "questions", "evidence_results"]
}
'@
    ReviewSchema = @'
{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "findings": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "id": { "type": "string" },
          "location": { "type": "string" },
          "evidence": { "type": "string" },
          "impact": { "type": "string" },
          "proposed_fix": { "type": "string" },
          "priority": { "type": "string", "enum": ["P0", "P1", "P2", "P3"] }
        },
        "required": ["id", "location", "evidence", "impact", "proposed_fix", "priority"]
      }
    },
    "assessments": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "peer_id": { "type": "string" },
          "verdict": { "type": "string", "enum": ["confirmed", "disputed", "needs_evidence"] },
          "priority": { "type": "string", "enum": ["P0", "P1", "P2", "P3", "none"] },
          "rationale": { "type": "string" },
          "evidence_to_check": { "type": ["string", "null"] },
          "if_found": { "type": ["string", "null"] },
          "if_not_found": { "type": ["string", "null"] }
        },
        "required": ["peer_id", "verdict", "priority", "rationale", "evidence_to_check", "if_found", "if_not_found"]
      }
    }
  },
  "required": ["findings", "assessments"]
}
'@
}
