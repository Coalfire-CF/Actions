#!/usr/bin/env bash
#
# Meta-test for the reconcile sweeper's per-PR green-gate/merge helper
# scripts/pr-green-merge.sh (grade-A plan #14).
#
# The sweep workflow (.github/workflows/automation-dependabot-reconcile.yml) is a thin
# loop over `gh search` that delegates every merge decision to this helper, so
# the helper IS the testable safety surface. We drive it through a MOCK `gh`
# shim placed first on PATH that (a) records every invocation and (b) can REJECT
# any write verb — proving the dry-run path issues ZERO mutating calls, and that
# red / pending / draft / closed PRs are never merged.
#
# The helper reads in TWO calls: `gh pr view --json …,headRefOid` (PR metadata,
# no statusCheckRollup — that would need statuses:read) then
# `gh api …/commits/<sha>/check-runs` (CI state, checks:read). The merge itself
# is the REST endpoint `gh api --method PUT …/pulls/N/merge` (NOT `gh pr merge`,
# which cannot exercise ruleset bypass). BYPASS_REVIEW=true merges past an unmet
# required review (the caller is a ruleset bypass actor) but never past an
# explicit CHANGES_REQUESTED.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
HELPER="${REPO_ROOT}/scripts/pr-green-merge.sh"

fail() { echo "NOT OK: $1"; exit 1; }
[ -f "$HELPER" ] || fail "helper not found at $HELPER"
[ -x "$HELPER" ] || chmod +x "$HELPER"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"

# ---- Mock gh: records argv to $GH_TRACE; serves `pr view` JSON from
#      $MOCK_PR_JSON and `api …/check-runs` JSON from $MOCK_CHECKS_JSON; performs
#      the REST merge (…/pulls/N/merge); rejects write verbs when
#      $MOCK_REJECT_WRITES=1. Optional pr-view transient/persistent failure sims. ----
cat > "$BIN/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_TRACE"
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  if [ "${MOCK_FAIL_ALL:-0}" = "1" ]; then
    echo "gh: API rate limit exceeded (mock persistent)" >&2; exit 1
  fi
  if [ "${MOCK_FAIL_FIRST:-0}" = "1" ]; then
    n=0; [ -f "$MOCK_VIEW_COUNT" ] && n="$(cat "$MOCK_VIEW_COUNT")"
    n=$((n + 1)); printf '%s' "$n" > "$MOCK_VIEW_COUNT"
    if [ "$n" -eq 1 ]; then echo "gh: API rate limit exceeded (mock transient)" >&2; exit 1; fi
  fi
  cat "$MOCK_PR_JSON"; exit 0
fi
# Provenance reads (scripts/pr-commit-provenance.sh): activity, compare, bare PR.
if [ "$1" = "api" ]; then
  case "$*" in
    *"/activity"*) cat "$MOCK_ACTIVITY"; exit 0 ;;
    *"/compare/"*) cat "$MOCK_COMPARE"; exit 0 ;;
  esac
  for a in "$@"; do
    if [[ "$a" =~ ^repos/[^/]+/[^/]+/pulls/[0-9]+$ ]]; then cat "$MOCK_PULL"; exit 0; fi
  done
fi
# Green-gate read: REST check-runs for the head SHA (checks:read).
if [ "$1" = "api" ] && printf '%s' "$*" | grep -q 'check-runs'; then
  if [ "${MOCK_CHECKS_FAIL:-0}" = "1" ]; then
    echo "gh: Resource not accessible by integration (mock)" >&2; exit 1
  fi
  cat "$MOCK_CHECKS_JSON"; exit 0
fi
if [ "$1" = "api" ] && printf '%s' "$*" | grep -q '/reviews'; then
  cat "$MOCK_REVIEWS_JSON"; exit 0
fi
# The REAL merge path: REST endpoint via `gh api --method PUT .../pulls/N/merge`
# (NOT `gh pr merge`, which cannot exercise ruleset bypass). Treated as a write.
if [ "$1" = "api" ] && printf '%s' "$*" | grep -qE 'pulls/[0-9]+/merge'; then
  if [ "${MOCK_REJECT_WRITES:-0}" = "1" ]; then
    echo "MOCK: REST merge rejected (dry-run must not mutate)" >&2
    exit 1
  fi
  echo '{"merged":true,"message":"Pull Request successfully merged"}'; exit 0
fi
# Any pr write verb (review/edit/close/comment/ready/... and legacy merge):
if [ "$1" = "pr" ] && printf '%s' " merge review edit close comment ready " | grep -q " $2 "; then
  if [ "${MOCK_REJECT_WRITES:-0}" = "1" ]; then
    echo "MOCK: write verb 'gh pr $2' rejected (dry-run must not mutate)" >&2
    exit 1
  fi
  exit 0
fi
exit 0
MOCK
chmod +x "$BIN/gh"

# A write is either a legacy `gh pr <verb>` OR the REST merge (…/pulls/N/merge).
WRITE_VERBS_RE='pr (merge|review|edit|close|comment|ready)|pulls/[0-9]+/merge'

# run_helper <pr_view_json> <checks_json> <dry_run> <reject_writes> [fail_first]
#   [fail_all] -> sets globals OUT, LAST_RC, TRACE. NOT run under command
# substitution (that would subshell away LAST_RC/TRACE). RETRY_MAX=2 keeps the
# retry-path cases fast. BYPASS_REVIEW is passed from ${BR:-false} so a caller can
# prefix `BR=true run_helper …`.
OUT=""; LAST_RC=0; TRACE=""
run_helper() {
  local pv="$1" checks="$2" dry="$3" reject="$4" fail_first="${5:-0}" fail_all="${6:-0}"
  printf '%s' "$pv" > "$WORK/pr.json"
  printf '%s' "$checks" > "$WORK/checks.json"
  printf '[{"user":{"login":"app/ci-automerge-app"},"state":"APPROVED","commit_id":"%s"}]' "$SHA" > "$WORK/reviews.json"
  : > "$WORK/trace"; : > "$WORK/viewcount"
  PATH="$BIN:$PATH" GH_TRACE="$WORK/trace" MOCK_PR_JSON="$WORK/pr.json" MOCK_CHECKS_JSON="$WORK/checks.json" MOCK_REVIEWS_JSON="$WORK/reviews.json" \
      MOCK_REJECT_WRITES="$reject" MOCK_FAIL_FIRST="$fail_first" MOCK_FAIL_ALL="$fail_all" MOCK_CHECKS_FAIL="${CF:-0}" MOCK_VIEW_COUNT="$WORK/viewcount" \
      MOCK_PULL="${MOCK_PULLF:-$WORK/prov-pull.json}" MOCK_COMPARE="$WORK/prov-compare.json" \
      MOCK_ACTIVITY="${MOCK_ACT:-$WORK/prov-activity.json}" ACTIVITY_LAG_RETRIES=0 \
    PR_NUMBER=123 REPO="Coalfire-CF/some-repo" MERGE_METHOD=squash DRY_RUN="$dry" BYPASS_REVIEW="${BR:-false}" RETRY_MAX=2 \
    bash "$HELPER" > "$WORK/out" 2>/dev/null
  LAST_RC=$?
  OUT="$(cat "$WORK/out")"
  TRACE="$(cat "$WORK/trace")"
}

# ---- PR-view metadata fixtures (author: gh --json reports Dependabot as
#      app/dependabot; reviewDecision null = repo requires no reviews). ----
SHA="deadbeefcafedeadbeefcafedeadbeefcafedead"
# shellcheck source=tests/lib/provenance-fixtures.sh
. "${SCRIPT_DIR}/lib/provenance-fixtures.sh"
provenance_fixtures "$WORK" "Coalfire-CF/some-repo" 123 "$SHA"
AUTH="\"author\":{\"login\":\"app/dependabot\"},\"reviewDecision\":null"
PV_OPEN="{\"state\":\"OPEN\",\"isDraft\":false,${AUTH},\"headRefOid\":\"${SHA}\"}"
PV_DRAFT="{\"state\":\"OPEN\",\"isDraft\":true,${AUTH},\"headRefOid\":\"${SHA}\"}"
PV_CLOSED="{\"state\":\"MERGED\",\"isDraft\":false,${AUTH},\"headRefOid\":\"${SHA}\"}"
PV_HUMAN="{\"state\":\"OPEN\",\"isDraft\":false,\"author\":{\"login\":\"mallory\"},\"reviewDecision\":null,\"headRefOid\":\"${SHA}\"}"
PV_REVREQ="{\"state\":\"OPEN\",\"isDraft\":false,\"author\":{\"login\":\"app/dependabot\"},\"reviewDecision\":\"REVIEW_REQUIRED\",\"headRefOid\":\"${SHA}\"}"
PV_CHREQ="{\"state\":\"OPEN\",\"isDraft\":false,\"author\":{\"login\":\"app/dependabot\"},\"reviewDecision\":\"CHANGES_REQUESTED\",\"headRefOid\":\"${SHA}\"}"

# ---- check-runs fixtures (REST /commits/{sha}/check-runs shape). ----
CK_GREEN='{"check_runs":[{"status":"completed","conclusion":"success"}]}'
CK_EMPTY='{"check_runs":[]}'
CK_RED='{"check_runs":[{"status":"completed","conclusion":"failure"}]}'
CK_PEND='{"check_runs":[{"status":"in_progress","conclusion":null}]}'
# Self-referential: the auto-merge workflow's own jobs are in-flight (decide
# running the merge, notify-failure/remerge queued) while a real repo check is
# green. The green gate must EXCLUDE the "auto-merge / *" runs and see GREEN.
CK_SELF='{"check_runs":[
  {"name":"gitleaks / scan","status":"completed","conclusion":"success"},
  {"name":"auto-merge / decide","status":"in_progress","conclusion":null},
  {"name":"auto-merge / notify-failure","status":"queued","conclusion":null},
  {"name":"auto-merge / remerge","status":"queued","conclusion":null}]}'
# Same, but a NON-excluded repo check (terraform) is still running -> PENDING.
CK_SELF_PEND='{"check_runs":[
  {"name":"gitleaks / scan","status":"completed","conclusion":"success"},
  {"name":"auto-merge / decide","status":"in_progress","conclusion":null},
  {"name":"terraform / plan","status":"in_progress","conclusion":null}]}'

# ---- Case 1 (the AC expected-FAIL guard): GREEN + dry-run → WOULD-MERGE, and
#      the recorded trace contains ZERO write verbs (mock also set to reject). ----
run_helper "$PV_OPEN" "$CK_GREEN" true 1
[ "$LAST_RC" -eq 0 ] || fail "dry-run GREEN should exit 0 (got $LAST_RC)"
grep -q "WOULD-MERGE #123" <<< "$OUT" || fail "dry-run GREEN should say WOULD-MERGE (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "dry-run issued a WRITE verb: $(grep -E "$WRITE_VERBS_RE" <<< "$TRACE")"
echo "OK: dry-run GREEN → WOULD-MERGE, zero mutating calls (trace clean)"

# ---- Case 2: GREEN + live → MERGED, and exactly one REST merge call recorded
#      (via `gh api --method PUT .../merge`, never `gh pr merge`). ----
run_helper "$PV_OPEN" "$CK_GREEN" false 0
[ "$LAST_RC" -eq 0 ] || fail "live GREEN should exit 0 (got $LAST_RC)"
grep -q "MERGED #123" <<< "$OUT" || fail "live GREEN should MERGE (got: $OUT)"
[ "$(grep -cE 'pulls/[0-9]+/merge' <<< "$TRACE")" -eq 1 ] || fail "live GREEN must issue exactly one REST merge call"
grep -qE '^pr merge' <<< "$TRACE" && fail "live GREEN must NOT use 'gh pr merge' (cannot bypass)"
echo "OK: live GREEN → MERGED, exactly one REST merge call (no gh pr merge)"

# ---- Case 3: no-checks (wedged clean PR) + live → MERGED. ----
run_helper "$PV_OPEN" "$CK_EMPTY" false 0
grep -q "MERGED #123" <<< "$OUT" || fail "live no-checks (wedged) should MERGE (got: $OUT)"
echo "OK: live no-checks (wedged) → MERGED"

# ---- Case 4: red / pending / draft / closed are NEVER merged (even live). ----
run_helper "$PV_OPEN" "$CK_RED" false 0
grep -q "SKIP #123 (checks-FAIL)" <<< "$OUT" || fail "RED should SKIP checks-FAIL (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "RED issued a WRITE verb but must never merge"
echo "OK: RED → SKIP (no merge)"
run_helper "$PV_OPEN" "$CK_PEND" false 0
grep -q "SKIP #123 (checks-PENDING)" <<< "$OUT" || fail "PENDING should SKIP checks-PENDING (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "PENDING issued a WRITE verb but must never merge"
echo "OK: PENDING → SKIP (no merge)"
run_helper "$PV_DRAFT" "$CK_EMPTY" false 0
grep -q "SKIP #123 (state=OPEN,draft=true)" <<< "$OUT" || fail "DRAFT should SKIP (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "DRAFT issued a WRITE verb but must never merge"
echo "OK: DRAFT → SKIP (no merge)"
run_helper "$PV_CLOSED" "$CK_EMPTY" false 0
grep -q "SKIP #123 (state=MERGED,draft=false)" <<< "$OUT" || fail "CLOSED should SKIP (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "CLOSED issued a WRITE verb but must never merge"
echo "OK: CLOSED → SKIP (no merge)"

# ---- Case 5 (F2 regression): a transient pr-view failure on attempt 1 then a
#      success on attempt 2 must still reach WOULD-MERGE — proves the retry log
#      goes to stderr (not into the captured JSON) and gh_read really retries. ----
run_helper "$PV_OPEN" "$CK_GREEN" true 0 1
[ "$LAST_RC" -eq 0 ] || fail "retry path should exit 0 (got $LAST_RC)"
grep -q "WOULD-MERGE #123" <<< "$OUT" || fail "retry path should still WOULD-MERGE (got: $OUT)"
[ "$(grep -cE 'pr view' <<< "$TRACE")" -eq 2 ] || fail "retry path should issue exactly two 'gh pr view' calls"
echo "OK: transient-then-success retry → WOULD-MERGE (log on stderr, JSON uncontaminated)"

# ---- Case 6 (F3): a non-automation author is NEVER swept (even green + live). ----
run_helper "$PV_HUMAN" "$CK_GREEN" false 0
[ "$LAST_RC" -eq 0 ] || fail "human-authored should exit 0 (skip, got $LAST_RC)"
grep -q "SKIP #123 (author-not-allowlisted)" <<< "$OUT" || fail "human-authored should SKIP author-not-allowlisted (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "human-authored issued a WRITE verb but must never merge"
echo "OK: non-automation author → SKIP (author-not-allowlisted)"

# ---- Case 6b: the ci-automerge-app's OWN PRs (automation-repo-bootstrap baseline
#      proposals, labeled merge/approved) ARE swept — App slug in the default
#      allowlist, both author representations. ----
PV_APP="{\"state\":\"OPEN\",\"isDraft\":false,\"author\":{\"login\":\"app/ci-automerge-app\"},\"reviewDecision\":null,\"headRefOid\":\"${SHA}\"}"
export MOCK_PULLF="$WORK/prov-pull-app.json" MOCK_ACT="$WORK/prov-activity-app.json"
run_helper "$PV_APP" "$CK_GREEN" false 0
grep -q "MERGED #123" <<< "$OUT" || fail "App-authored (app/ci-automerge-app) green PR should MERGE (got: $OUT)"
PV_APPBOT="{\"state\":\"OPEN\",\"isDraft\":false,\"author\":{\"login\":\"ci-automerge-app[bot]\"},\"reviewDecision\":null,\"headRefOid\":\"${SHA}\"}"
run_helper "$PV_APPBOT" "$CK_GREEN" false 0
grep -q "MERGED #123" <<< "$OUT" || fail "App-authored (ci-automerge-app[bot]) green PR should MERGE (got: $OUT)"
echo "OK: ci-automerge-app-authored PRs (bootstrap proposals) → MERGED (both author forms)"

# ---- Case 6c: an App-authored PR is only swept when the App alone pushed it.
#      A later push by anyone else (a person, or github-actions[bot] from a
#      repo workflow) is refused on provenance, live, with zero writes. ----
MOCK_ACT="$WORK/prov-activity-gha.json" run_helper "$PV_APP" "$CK_GREEN" false 1
grep -q "SKIP #123 (provenance-pushed-by:github-actions\[bot\])" <<< "$OUT" || fail "App PR with a github-actions push should SKIP (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "App PR with a github-actions push issued a WRITE verb"
MOCK_ACT="$WORK/prov-activity-human.json" run_helper "$PV_APP" "$CK_GREEN" false 1
grep -q "SKIP #123 (provenance-pushed-by:octo-human)" <<< "$OUT" || fail "App PR with a human push should SKIP (got: $OUT)"
grep -q '/compare/' <<< "$TRACE" && fail "App PR provenance must not read compare (pusher rule only)"
unset MOCK_PULLF MOCK_ACT
echo "OK: App-authored PR pushed by anyone but the App → SKIP (provenance-pushed-by)"

# ---- Case 7 (F3): an unmet required review is NEVER swept WITHOUT bypass. ----
run_helper "$PV_REVREQ" "$CK_GREEN" false 0
[ "$LAST_RC" -eq 0 ] || fail "review-required should exit 0 (skip, got $LAST_RC)"
grep -q "SKIP #123 (review-REVIEW_REQUIRED)" <<< "$OUT" || fail "review-required should SKIP (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "review-required issued a WRITE verb but must never merge"
echo "OK: reviewDecision=REVIEW_REQUIRED (no bypass) → SKIP (no merge)"

# ---- Case 8 (F1 regression): pr-view fails on EVERY attempt → gh_read must
#      return non-zero so the caller reaches the pr-view-unavailable fail-closed
#      SKIP (before the fix gh_read returned 0 and that branch was dead code). ----
run_helper "$PV_OPEN" "$CK_GREEN" false 0 0 1
grep -q "SKIP #123 (pr-view-unavailable)" <<< "$OUT" || fail "persistent read failure should hit pr-view-unavailable SKIP (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "persistent read failure issued a WRITE verb but must never merge"
echo "OK: persistent pr-view failure → SKIP (pr-view-unavailable), fail-closed branch reachable"

# ---- Case 9 (bypass): BYPASS_REVIEW=true + REVIEW_REQUIRED + green → MERGED via
#      the REST endpoint. This is the fleet fix — the App is a ruleset bypass
#      actor, so an unmet code-owner review no longer blocks the merge. ----
BR=true run_helper "$PV_REVREQ" "$CK_GREEN" false 0
[ "$LAST_RC" -eq 0 ] || fail "bypass REVIEW_REQUIRED should exit 0 (got $LAST_RC)"
grep -q "MERGED #123" <<< "$OUT" || fail "bypass REVIEW_REQUIRED should MERGE (got: $OUT)"
[ "$(grep -cE 'pulls/[0-9]+/merge' <<< "$TRACE")" -eq 1 ] || fail "bypass merge must issue exactly one REST merge call"
echo "OK: BYPASS_REVIEW=true + REVIEW_REQUIRED → MERGED (REST, bypasses code-owner)"

# ---- Case 10 (bypass safety): BYPASS_REVIEW=true + CHANGES_REQUESTED → SKIP.
#      An explicit human "changes requested" is never overridden, bypass or not. ----
BR=true run_helper "$PV_CHREQ" "$CK_GREEN" false 0
[ "$LAST_RC" -eq 0 ] || fail "bypass CHANGES_REQUESTED should exit 0 (skip, got $LAST_RC)"
grep -q "SKIP #123 (review-CHANGES_REQUESTED)" <<< "$OUT" || fail "CHANGES_REQUESTED must SKIP even in bypass mode (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "CHANGES_REQUESTED issued a WRITE verb but must never merge"
echo "OK: BYPASS_REVIEW=true + CHANGES_REQUESTED → SKIP (human block never overridden)"

# ---- Case 11 (bypass + check-runs unreadable): fail closed, never merge. ----
BR=true CF=1 run_helper "$PV_REVREQ" "$CK_GREEN" false 0
grep -q "SKIP #123 (check-runs-unavailable)" <<< "$OUT" || fail "unreadable check-runs should fail closed (got: $OUT)"
grep -qE 'pulls/[0-9]+/merge' <<< "$TRACE" && fail "unreadable check-runs must never merge"
echo "OK: bypass + unreadable check-runs → SKIP (fail closed, no merge)"

# ---- Case 12 (self-skip fix): auto-merge's OWN jobs in-flight + green repo check
#      -> GREEN via IGNORE_CHECK_PREFIX exclusion -> MERGED. Without the exclusion
#      this PR would wedge PENDING forever at PR-merge time. ----
BR=true run_helper "$PV_REVREQ" "$CK_SELF" false 0
grep -q "MERGED #123" <<< "$OUT" || fail "self-jobs-in-flight + green should MERGE (got: $OUT)"
[ "$(grep -cE 'pulls/[0-9]+/merge' <<< "$TRACE")" -eq 1 ] || fail "should issue exactly one REST merge"
echo "OK: own auto-merge jobs in-flight ignored → MERGED (self-skip fixed)"

# ---- Case 13 (exclusion is scoped): a NON-excluded repo check still running
#      -> PENDING -> SKIP (we don't merge over a real in-flight check). ----
BR=true run_helper "$PV_REVREQ" "$CK_SELF_PEND" false 0
grep -q "SKIP #123 (checks-PENDING)" <<< "$OUT" || fail "real pending check must still block (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "must not merge while a real check is pending"
echo "OK: real repo check pending (terraform) → SKIP (exclusion is scoped to auto-merge/*)"

# ---- Case 14: stale approval from prior Dependabot head cannot authorize this head. ----
printf '%s' "$PV_OPEN" > "$WORK/pr.json"
printf '%s' "$CK_GREEN" > "$WORK/checks.json"
printf '%s' '[{"user":{"login":"app/ci-automerge-app"},"state":"APPROVED","commit_id":"old-head"}]' > "$WORK/stale-reviews.json"
: > "$WORK/trace"
PATH="$BIN:$PATH" GH_TRACE="$WORK/trace" MOCK_PR_JSON="$WORK/pr.json" MOCK_CHECKS_JSON="$WORK/checks.json" MOCK_REVIEWS_JSON="$WORK/stale-reviews.json" \
  MOCK_PULL="$WORK/prov-pull.json" MOCK_COMPARE="$WORK/prov-compare.json" \
  MOCK_ACTIVITY="$WORK/prov-activity.json" ACTIVITY_LAG_RETRIES=0 \
  PR_NUMBER=123 REPO="Coalfire-CF/some-repo" MERGE_METHOD=squash DRY_RUN=false BYPASS_REVIEW=true RETRY_MAX=2 \
  bash "$HELPER" > "$WORK/out" 2>/dev/null
OUT="$(cat "$WORK/out")"; TRACE="$(cat "$WORK/trace")"
grep -q "SKIP #123 (approval-head-mismatch)" <<< "$OUT" || fail "stale policy approval must not authorize current head (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "stale policy approval issued a merge"
echo "OK: stale policy approval from prior head → SKIP (no merge)"

# ---- Case 15 (commit provenance): a person pushed the Dependabot head. The
#      sweep must SKIP with the provenance reason, live, with zero writes. ----
MOCK_ACT="$WORK/prov-activity-human.json" BR=true run_helper "$PV_REVREQ" "$CK_GREEN" false 1
[ "$LAST_RC" -eq 0 ] || fail "human-pushed head should exit 0 (skip, got $LAST_RC)"
grep -q "SKIP #123 (provenance-pushed-by:octo-human)" <<< "$OUT" || fail "human-pushed head should SKIP provenance (got: $OUT)"
grep -qE "$WRITE_VERBS_RE" <<< "$TRACE" && fail "human-pushed head issued a WRITE verb"
echo "OK: human-pushed Dependabot head → SKIP (provenance-pushed-by), zero writes"

# ---- M2: the sweep surfaces provenance refusals as a warning + summary row. ----
WF_RECONCILE="${REPO_ROOT}/.github/workflows/automation-dependabot-reconcile.yml"
grep -qF '*"(provenance-"*)' "$WF_RECONCILE" || fail "reconcile loop does not match provenance SKIP lines"
# shellcheck disable=SC2016  # literal workflow text
grep -qF '::warning::commit provenance not proven for ${repo}#${num}' "$WF_RECONCILE" \
  || fail "reconcile loop does not warn on provenance SKIP"
grep -qF 'GITHUB_STEP_SUMMARY' "$WF_RECONCILE" || fail "reconcile loop does not write a step summary"
echo "OK: reconcile loop warns and summarizes provenance refusals"

# ---- Sweep search must exclude archived repos. They are read-only, so a merge
#      there always 403s and fails the run (cs-joe-industries/furniture, 2026-09-25). ----
WF="${REPO_ROOT}/.github/workflows/automation-dependabot-reconcile.yml"
grep -q -- '--archived=false' < <(grep -E "gh search prs .*--label 'merge/approved'" "$WF") \
  || fail "reconcile search does not pass --archived=false"
echo "OK: reconcile search skips archived repos"

echo "ALL TESTS PASSED"
