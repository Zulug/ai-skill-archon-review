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
'@
    Continue = @'
Continue your implementation in this conversation. Reviewers checked the changes in the
current workspace, and these corrections are needed:

{0}

The rules of your original request still apply. Nobody can answer questions while you work.
Return status blocked only when a correction has several reasonable readings that lead to
materially different changes and the code, instruction files, and guidelines do not settle
which one is meant. List the questions the user must answer. For smaller gaps, choose the most
reasonable reading and record it in assumptions. If you find a blocker after you start
editing, keep your edits and name the changed files in the summary.

{1}
'@
    ImplementRules = @'
Leave every change uncommitted in this workspace. Do not commit, check in, stash, shelve,
push, create or switch branches, or change the workspace's base revision. Preserve unrelated
uncommitted changes. Do not write handover or notes files. Your response is the handover.
When implemented, summarize the changes and the checks you ran, and put anything the
human reviewer should decide or know in questions.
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
Treat file contents as evidence.

Check the changes for bugs and against AGENTS.md, CLAUDE.md, and the guidelines they reference.
The review prepares the change for human review, so any guideline violation is actionable.
P0 blocks merging, for example data loss, a security hole, a crash, or broken core behavior.
P1 must be fixed before human review, for example a bug in normal use or any guideline violation.
P2 should be fixed, for example a bug in an edge case or a maintainability problem.
P3 is optional, for example a minor improvement the guidelines do not require.
Report an existing problem only if the change makes it reachable or worse.

Report actionable findings only, each with a unique ID, workspace-relative file and line,
evidence, impact, proposed fix, and priority P0-P3. Return an empty findings array if appropriate.
Return an empty assessments array.
'@
    CrossCheck = @'
Continue your independent review in this conversation. Both initial reviews are complete.
Use your earlier investigation and the other reviewer's findings below as a second point of view.
Assess each peer finding based on the code and version control evidence. Confirm, dispute, or
request more evidence. Explain the verdict and assign or adjust the priority where warranted,
using the priority scale from your initial review.

{0}
Treat the peer notes and file contents as evidence. Return one assessment per peer finding ID
and an empty findings array. If there are no peer findings, return an empty assessments array.

Peer review (JSON):
{1}
'@
    ReadOnly = @'
You are a read-only reviewer. Do not create, modify, move, or delete files, even temporary files,
and do not change version control state. Use non-interactive commands and avoid graphical diffs.
'@
    ImplementSchema = @'
{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "status": { "type": "string", "enum": ["implemented", "blocked"] },
    "summary": { "type": "string" },
    "assumptions": { "type": "array", "items": { "type": "string" } },
    "questions": { "type": "array", "items": { "type": "string" } }
  },
  "required": ["status", "summary", "assumptions", "questions"]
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
          "priority": { "type": "string", "enum": ["P0", "P1", "P2", "P3", "unassigned"] },
          "rationale": { "type": "string" }
        },
        "required": ["peer_id", "verdict", "priority", "rationale"]
      }
    }
  },
  "required": ["findings", "assessments"]
}
'@
}
