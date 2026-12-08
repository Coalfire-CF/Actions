#!/usr/bin/env bash
# shellcheck disable=SC2016  # ${{ }} strings below are literal workflow text
#
# Structural test: the commit provenance gate is wired into the Dependabot
# auto-merge workflow so that approval and merge both depend on it.
#   - the decide job runs scripts/pr-commit-provenance.sh bound to the event head
#     SHA (the SHA the approval is bound to), with the App token
#   - the decide gate receives its outcome and reason
#   - "Approve and merge" requires both decision == approve AND provenance_ok
#   - labels and the blocking comment skip on decision == skip
#   - the stale provenance label is cleared on re-evaluation and its absence in
#     a repo is tolerated
#   - label sync defines the label
# Grep-based on purpose: no YAML parser is needed on the runner.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WF="${REPO_ROOT}/.github/workflows/automation-dependabot-auto-merge.yml"
LABELS="${REPO_ROOT}/.github/workflows/automation-label-sync.yml"

fail() { echo "NOT OK: $1"; exit 1; }
[ -f "$WF" ] || fail "workflow not found: $WF"

# step_block <step name> : print one step of the decide job, from its
# "- name:" line up to the next step.
step_block() {
  awk -v want="      - name: $1" '
    $0 == want { on = 1; print; next }
    on && /^      - name: / { exit }
    on && /^  [a-z]/ { exit }
    on { print }' "$WF"
}
decide_job() { awk '/^  decide:$/ { on = 1 } on && /^  [a-z-]+:$/ && !/^  decide:$/ { exit } on { print }' "$WF"; }

DECIDE="$(decide_job)"
[ -n "$DECIDE" ] || fail "decide job not found"

PROV="$(step_block 'Verify commit provenance')"
[ -n "$PROV" ] || fail "decide job has no 'Verify commit provenance' step"
grep -q 'id: provenance' <<< "$PROV" || fail "provenance step id is not 'provenance'"
grep -q 'actions-tools/scripts/pr-commit-provenance.sh' <<< "$PROV" || fail "provenance step does not run pr-commit-provenance.sh"
grep -qF 'HEAD_SHA: ${{ github.event.pull_request.head.sha }}' <<< "$PROV" || fail "provenance not bound to the event head SHA"
grep -qF 'GH_TOKEN: ${{ steps.app-token.outputs.token }}' <<< "$PROV" || fail "provenance step does not use the App token"
grep -q 'continue-on-error' <<< "$PROV" && fail "provenance step must not continue on error"
echo "OK: decide job runs the provenance check at the event head"

# The provenance step must come before the decision and the approval.
order="$(grep -nE '^      - name: (Verify commit provenance|Evaluate checks and decide|Approve and merge)$' <<< "$DECIDE" | cut -d: -f2-)"
want="$(printf '      - name: %s\n' 'Verify commit provenance' 'Evaluate checks and decide' 'Approve and merge')"
[ "$order" = "$want" ] || fail "step order is wrong: $order"
echo "OK: provenance runs before the decision and the approval"

EVAL="$(step_block 'Evaluate checks and decide')"
grep -qF 'PROVENANCE_OUTCOME: ${{ steps.provenance.outputs.provenance_outcome }}' <<< "$EVAL" || fail "decide gate does not receive PROVENANCE_OUTCOME"
grep -qF 'PROVENANCE_REASON: ${{ steps.provenance.outputs.provenance_reason }}' <<< "$EVAL" || fail "decide gate does not receive PROVENANCE_REASON"
echo "OK: decide gate receives the provenance outcome"

APPROVE="$(step_block 'Approve and merge')"
grep -qF "steps.decision.outputs.decision == 'approve'" <<< "$APPROVE" || fail "approve step lost its decision gate"
grep -qF "steps.provenance.outputs.provenance_ok == 'true'" <<< "$APPROVE" || fail "approve step is not gated on provenance_ok"
grep -qF 'HEAD_SHA: ${{ github.event.pull_request.head.sha }}' <<< "$APPROVE" || fail "approve step does not take HEAD_SHA from the event head via env"
grep -qF 'commit_id="${HEAD_SHA}"' <<< "$APPROVE" || fail "approval not bound to HEAD_SHA"
grep -qF 'commit_id="${{' <<< "$APPROVE" && fail "approve step interpolates \${{ }} into run: (use env)"
echo "OK: approval needs decision=approve AND provenance_ok=true, bound to the checked head"

LBL="$(step_block 'Apply decision labels')"
grep -qF "steps.decision.outputs.decision != 'skip'" <<< "$LBL" || fail "labels step does not skip on decision=skip"
grep -qF "'blocked/untrusted-commit'" <<< "$LBL" || fail "labels step does not clear blocked/untrusted-commit"
grep -q 'catch (err)' <<< "$LBL" || fail "labels step does not tolerate a missing provenance label"
echo "OK: labels skip on head move, clear the stale label, tolerate a missing label"

CMT="$(step_block 'Add review comment for blocked PRs')"
grep -qF "steps.decision.outputs.decision != 'skip'" <<< "$CMT" || fail "comment step does not skip on decision=skip"
grep -qF "steps.decision.outputs.comment == 'true'" <<< "$CMT" || fail "comment step ignores the comment output"
grep -qF 'PROVENANCE_REASON: ${{ steps.provenance.outputs.provenance_reason }}' <<< "$CMT" || fail "comment step does not get the provenance reason via env"
echo "OK: blocking comment respects skip/comment and names the provenance reason"

grep -qF "name: 'blocked/untrusted-commit'" "$LABELS" || fail "label sync does not define blocked/untrusted-commit"
echo "OK: label sync defines blocked/untrusted-commit"

echo "ALL TESTS PASSED"
