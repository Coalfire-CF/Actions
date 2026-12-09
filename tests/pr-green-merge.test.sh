#!/usr/bin/env bash
#
# Meta-test for scripts/pr-green-merge.sh (grade-A #14). A mock `gh` shim records
# every invocation and serves PR snapshot + check-runs fixtures, so the full
# green-gate + merge path runs offline. Focus of this suite (M5/#202): the merge
# is a compare-and-swap — the REST merge carries `sha=$HEAD_SHA` (head pinned at
# green-gate time), and a 409 (head moved) is a clean SKIP, never a merge of
# newer/unreviewed code. Commit provenance (scripts/pr-commit-provenance.sh) runs
# for Dependabot PRs before the approval check; its API reads are served from
# tests/lib/provenance-fixtures.sh (real-shape fixtures).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/pr-green-merge.sh"

fail() { echo "NOT OK: $1"; exit 1; }
[ -f "$SCRIPT" ] || fail "pr-green-merge.sh not found at $SCRIPT"
[ -x "$SCRIPT" ] || chmod +x "$SCRIPT"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"
HEAD_SHA="1111111111111111111111111111111111111111"
# shellcheck source=tests/lib/provenance-fixtures.sh
. "${SCRIPT_DIR}/lib/provenance-fixtures.sh"
provenance_fixtures "$WORK" "Coalfire-CF/demo" 7 "$HEAD_SHA"
APPROVED_REVIEWS="$WORK/reviews.approved.json"
printf '[{"user":{"login":"app/ci-automerge-app"},"state":"APPROVED","commit_id":"%s"}]' "$HEAD_SHA" > "$APPROVED_REVIEWS"
STALE_REVIEWS="$WORK/reviews.stale.json"
printf '%s' '[{"user":{"login":"app/ci-automerge-app"},"state":"APPROVED","commit_id":"oldhead000"}]' > "$STALE_REVIEWS"

# ---- mock gh: pr view (snapshot) + api (check-runs GET / merge PUT) + argv trace ----
cat > "$BIN/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_TRACE"
sub="$1 ${2:-}"
case "$sub" in
  "pr view") cat "$MOCK_PRJSON"; exit 0 ;;
  "api "*|"api")
    # Provenance reads (pr-commit-provenance.sh): activity, compare, bare PR.
    case "$*" in
      *"/activity"*) cat "$MOCK_ACTIVITY"; exit 0 ;;
      *"/compare/"*) cat "$MOCK_COMPARE"; exit 0 ;;
    esac
    for a in "$@"; do
      if [[ "$a" =~ ^repos/[^/]+/[^/]+/pulls/[0-9]+$ ]]; then cat "$MOCK_PULL"; exit 0; fi
    done
    # A merge is `gh api --method PUT .../merge …`; anything else is the read.
    for a in "$@"; do
      if [ "$a" = "PUT" ]; then
        if [ -n "${MOCK_MERGE_ERR:-}" ]; then echo "$MOCK_MERGE_ERR" >&2; exit 1; fi
        exit 0
      fi
    done
    if printf '%s' "$*" | grep -q '/reviews'; then
      cat "$MOCK_REVIEWS"; exit 0
    fi
    cat "$MOCK_CHECKS"; exit 0 ;;
esac
exit 0
MOCK
chmod +x "$BIN/gh"

# Fixtures.
GREEN_CHECKS="$WORK/checks.green.json"
printf '%s' '{"check_runs":[{"name":"CI / build","status":"completed","conclusion":"SUCCESS"}]}' > "$GREEN_CHECKS"
FAIL_CHECKS="$WORK/checks.fail.json"
printf '%s' '{"check_runs":[{"name":"CI / build","status":"completed","conclusion":"FAILURE"}]}' > "$FAIL_CHECKS"
NEUTRAL_CHECKS="$WORK/checks.neutral.json"
printf '%s' '{"check_runs":[{"name":"CI / policy","status":"completed","conclusion":"NEUTRAL"}]}' > "$NEUTRAL_CHECKS"
MULTIPAGE_CHECKS="$WORK/checks.multipage.json"
printf '%s\n%s' \
  '{"check_runs":[{"name":"CI / build","status":"completed","conclusion":"SUCCESS"}]}' \
  '{"check_runs":[{"name":"CI / late gate","status":"completed","conclusion":"FAILURE"}]}' > "$MULTIPAGE_CHECKS"
EMPTY_CHECKS="$WORK/checks.empty"
: > "$EMPTY_CHECKS"

prjson() { # <author-login> -> path (state OPEN, not draft, review null, head pinned)
  local out="$WORK/pr.$RANDOM.json"
  printf '{"state":"OPEN","isDraft":false,"author":{"login":"%s"},"reviewDecision":"","headRefOid":"%s"}' \
    "$1" "$HEAD_SHA" > "$out"; echo "$out"
}

OUT=""; RC=0; TRACE=""
run() {
  : > "$WORK/trace"
  set +e
  OUT="$(env "PATH=$BIN:$PATH" "GH_TRACE=$WORK/trace" \
    REPO="Coalfire-CF/demo" PR_NUMBER=7 MERGE_METHOD=squash RETRY_MAX=1 \
    MOCK_REVIEWS="${MOCK_REVIEWS:-$APPROVED_REVIEWS}" \
    MOCK_PULL="$WORK/prov-pull.json" MOCK_COMPARE="$WORK/prov-compare.json" \
    MOCK_ACTIVITY="$WORK/prov-activity.json" ACTIVITY_LAG_RETRIES=0 \
    "$@" bash "${SCRIPT_UNDER_TEST:-$SCRIPT}" 2>/dev/null)"
  RC=$?
  set -e
  TRACE="$(cat "$WORK/trace")"
}
assert_line() { grep -qF "$1" <<< "$OUT" || fail "${CASE}: expected '$1', got '$OUT'"; }
assert_rc0()  { [ "$RC" -eq 0 ] || fail "${CASE}: expected rc 0, got $RC (out: $OUT)"; }
assert_nomerge() { grep -qE 'api --method PUT' <<< "$TRACE" && fail "${CASE}: a merge PUT was issued but must not be"; return 0; }

# ---- happy dry-run → WOULD-MERGE, zero mutations ----
CASE="happy dry-run → WOULD-MERGE (no PUT)"
run TOKEN=x MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "WOULD-MERGE #7"; assert_nomerge
echo "OK: ${CASE}"

# ---- live happy → MERGED, and the PUT carries sha=$HEAD_SHA (M5/#202 CAS) ----
CASE="live happy → MERGED with compare-and-swap sha"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "MERGED #7"
grep -qE 'api --method PUT .*pulls/7/merge' <<< "$TRACE" || fail "${CASE}: merge must go via REST PUT .../pulls/7/merge"
grep -q "sha=${HEAD_SHA}" <<< "$TRACE" || fail "${CASE}: merge must pin the head via sha=${HEAD_SHA} (CAS, #202)"
echo "OK: ${CASE}"

# ---- CAS mismatch: head moved between gate and merge (409) → SKIP head-moved ----
CASE="409 head-moved → SKIP (never merges newer code)"
run DRY_RUN=false MOCK_MERGE_ERR="HTTP 409: Head branch was modified. Review and try the merge again." \
  MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "SKIP #7 (head-moved)"
echo "OK: ${CASE}"

# ---- failing checks → SKIP, no merge ----
CASE="red checks → SKIP checks-FAIL"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$FAIL_CHECKS"
assert_rc0; assert_line "SKIP #7 (checks-FAIL)"; assert_nomerge
echo "OK: ${CASE}"

# ---- stale policy review from head A cannot authorize synchronized head B ----
CASE="stale policy approval → SKIP approval-head-mismatch"
run DRY_RUN=false MOCK_REVIEWS="$STALE_REVIEWS" MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "SKIP #7 (approval-head-mismatch)"; assert_nomerge
echo "OK: ${CASE}"

# ---- neutral is not validation success → fail closed ----
CASE="neutral checks → SKIP checks-FAIL"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$NEUTRAL_CHECKS"
assert_rc0; assert_line "SKIP #7 (checks-FAIL)"; assert_nomerge
echo "OK: ${CASE}"

# ---- a failure on a later paginated response must still block ----
CASE="later check-runs page failure → SKIP checks-FAIL"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$MULTIPAGE_CHECKS"
assert_rc0; assert_line "SKIP #7 (checks-FAIL)"; assert_nomerge
grep -q -- '--paginate' <<< "$TRACE" || fail "${CASE}: check-runs read must paginate"
echo "OK: ${CASE}"

# ---- successful API call with no JSON page is invalid, never green ----
CASE="empty paginated response → SKIP check-runs-invalid"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$EMPTY_CHECKS"
assert_rc0; assert_line "SKIP #7 (check-runs-invalid)"; assert_nomerge
echo "OK: ${CASE}"

# ---- untrusted author → SKIP, no merge ----
CASE="author not allowlisted → SKIP"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'mallory')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "SKIP #7 (author-not-allowlisted)"; assert_nomerge
echo "OK: ${CASE}"

# ---- L6/#212: `dependabot[bot]` is a valid glob ([bot] = char class). With a
# matching file in CWD, an unquoted `for a in $AUTHOR_ALLOWLIST` would expand the
# allowlist token against it and corrupt the match → a trusted author wrongly SKIPs.
CASE="#212 author allowlist is glob-safe (CWD decoy does not corrupt match)"
gdir="$WORK/globtest"; mkdir -p "$gdir"; : > "$gdir/dependabott"   # matches dependabot[bot]
prj="$(prjson 'dependabot[bot]')"
( cd "$gdir"
  env "PATH=$BIN:$PATH" "GH_TRACE=$WORK/trace212" \
    REPO="Coalfire-CF/demo" PR_NUMBER=7 MERGE_METHOD=squash RETRY_MAX=1 DRY_RUN=false \
    MOCK_PRJSON="$prj" MOCK_CHECKS="$GREEN_CHECKS" MOCK_REVIEWS="$APPROVED_REVIEWS" \
    MOCK_PULL="$WORK/prov-pull.json" MOCK_COMPARE="$WORK/prov-compare.json" \
    MOCK_ACTIVITY="$WORK/prov-activity.json" ACTIVITY_LAG_RETRIES=0 bash "$SCRIPT" > "$WORK/out212" 2>/dev/null
)
grep -qF "MERGED #7" "$WORK/out212" \
  || fail "${CASE}: dependabot[bot] author must still MERGE despite a CWD glob-decoy, got: $(cat "$WORK/out212")"
echo "OK: ${CASE}"

# ---- Commit provenance: a person pushed the head → SKIP before any approval
#      or check logic, in live and dry-run, and never a PUT. ----
for mode in false true; do
  CASE="human-pushed Dependabot head → SKIP provenance-pushed-by (DRY_RUN=${mode})"
  run DRY_RUN="$mode" MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS" \
    MOCK_ACTIVITY="$WORK/prov-activity-human.json"
  assert_rc0; assert_line "SKIP #7 (provenance-pushed-by:octo-human)"; assert_nomerge
  grep -q '/check-runs' <<< "$TRACE" && fail "${CASE}: provenance must refuse before the check-runs read"
  echo "OK: ${CASE}"
done

# ---- H1: a tainted PR whose approval is also stale reports the provenance
#      reason (the check runs before the approval check). ----
CASE="tainted PR with stale approval → SKIP provenance (not approval-head-mismatch)"
run DRY_RUN=true MOCK_REVIEWS="$STALE_REVIEWS" MOCK_PRJSON="$(prjson 'app/dependabot')" \
  MOCK_CHECKS="$GREEN_CHECKS" MOCK_ACTIVITY="$WORK/prov-activity-human.json"
assert_rc0; assert_line "SKIP #7 (provenance-pushed-by:octo-human)"; assert_nomerge
grep -q '/reviews' <<< "$TRACE" && fail "${CASE}: provenance must run before the reviews read"
echo "OK: ${CASE}"

CASE="provenance reads are pinned to the gated head and precede the PUT"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "MERGED #7"
grep -q "compare/.*\.\.\.${HEAD_SHA}" <<< "$TRACE" || fail "${CASE}: compare not pinned to ${HEAD_SHA}"
prov_line="$(echo "$TRACE" | grep -n '/activity' | head -1 | cut -d: -f1)"
put_line="$(echo "$TRACE" | grep -n 'api --method PUT' | head -1 | cut -d: -f1)"
[ -n "$prov_line" ] && [ -n "$put_line" ] && [ "$prov_line" -lt "$put_line" ] \
  || fail "${CASE}: provenance read must come before the merge PUT"
echo "OK: ${CASE}"

# ---- L5: the provenance check itself missing / crashing / printing anything
#      but the exact OK line → SKIP, never a PUT. Run a copy of the helper next
#      to a stand-in provenance script (no bypass knob exists in the helper). ----
STUBDIR="$WORK/stub"; mkdir -p "$STUBDIR"
cp "$SCRIPT" "$STUBDIR/pr-green-merge.sh"
cp "${REPO_ROOT}/scripts/retry-lib.sh" "$STUBDIR/retry-lib.sh"
stub_case() { # <label> <stub body or MISSING> <expected line>
  CASE="provenance check $1 → $3"
  rm -f "$STUBDIR/pr-commit-provenance.sh"
  [ "$2" = "MISSING" ] || printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUBDIR/pr-commit-provenance.sh"
  SCRIPT_UNDER_TEST="$STUBDIR/pr-green-merge.sh" run DRY_RUN=false \
    MOCK_PRJSON="$(prjson 'app/dependabot')" MOCK_CHECKS="$GREEN_CHECKS"
  assert_rc0; assert_line "$3"
  [ "$3" = "MERGED #7" ] || assert_nomerge
  echo "OK: ${CASE}"
}
stub_case "missing"                 "MISSING"                                   "SKIP #7 (provenance-error)"
stub_case "crashing (exit 1)"       'echo "PROVENANCE OK"; exit 1'              "SKIP #7 (provenance-error)"
stub_case "printing extra text"     'echo "PROVENANCE OK extra"'                "SKIP #7 (provenance-error)"
stub_case "printing two lines"      'printf "PROVENANCE OK\nPROVENANCE OK\n"'  "SKIP #7 (provenance-error)"
stub_case "printing nothing"        'exit 0'                                    "SKIP #7 (provenance-error)"
stub_case "reporting indeterminate" 'echo "PROVENANCE INDETERMINATE no-anchor"'  "SKIP #7 (provenance-no-anchor)"
stub_case "printing exactly OK"     'echo "PROVENANCE OK"'                      "MERGED #7"

# ---- An allowlisted author with no provenance profile is never merged. ----
CASE="allowlisted author without a provenance profile → SKIP provenance-no-profile"
run DRY_RUN=false AUTHOR_ALLOWLIST="app/other-bot" MOCK_PRJSON="$(prjson 'app/other-bot')" MOCK_CHECKS="$GREEN_CHECKS"
assert_rc0; assert_line "SKIP #7 (provenance-no-profile)"; assert_nomerge
echo "OK: ${CASE}"

# ---- App-authored PR (bootstrap): pusher rule only, App identity. ----
CASE="App-authored PR pushed only by the App → MERGED"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/ci-automerge-app')" MOCK_CHECKS="$GREEN_CHECKS" \
  MOCK_PULL="$WORK/prov-pull-app.json" MOCK_ACTIVITY="$WORK/prov-activity-app.json"
assert_rc0; assert_line "MERGED #7"
echo "OK: ${CASE}"
CASE="App-authored PR with a github-actions push → SKIP provenance-pushed-by"
run DRY_RUN=false MOCK_PRJSON="$(prjson 'app/ci-automerge-app')" MOCK_CHECKS="$GREEN_CHECKS" \
  MOCK_PULL="$WORK/prov-pull-app.json" MOCK_ACTIVITY="$WORK/prov-activity-gha.json"
assert_rc0; assert_line "SKIP #7 (provenance-pushed-by:github-actions[bot])"; assert_nomerge
echo "OK: ${CASE}"

echo "ALL TESTS PASSED"
