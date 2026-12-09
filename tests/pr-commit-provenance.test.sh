#!/usr/bin/env bash
#
# Meta-test for scripts/pr-commit-provenance.sh. A mock `gh` serves PR,
# compare, and activity responses and records every argument, so both rules
# (commit identity and pusher chain) run offline.
#
# Base fixtures under tests/fixtures/pr-commit-provenance/ are synthetic (example
# repos, SHAs, users) but keep the field set and event structure of real GitHub
# responses for these situations:
#   rebased-*        a Dependabot PR rebased six times (force_push chain)
#   update-branch-*  a Dependabot PR where a person pressed "Update branch"
#                    (human-authored merge commit, committer web-flow, verified)
#   bootstrap-*      an App-authored bootstrap PR with a github-actions push
# Variations are derived from them with jq so every case keeps the real shape.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/pr-commit-provenance.sh"
FX="${SCRIPT_DIR}/fixtures/pr-commit-provenance"

fail() { echo "NOT OK: ${CASE:-setup}: $1"; exit 1; }
[ -f "$SCRIPT" ] || fail "script not found at $SCRIPT"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"

# ---- mock gh: one "CALL" line per invocation, then one "ARG:" line per arg ----
cat > "$BIN/gh" <<'MOCK'
#!/usr/bin/env bash
{ echo "CALL"; for a in "$@"; do printf 'ARG:%s\n' "$a"; done; } >> "$GH_TRACE"
all="$*"
case "$all" in
  *"/activity"*)
    [ "${MOCK_FAIL:-}" = "activity" ] && { echo "HTTP 502 (mock)" >&2; exit 1; }
    if [ -n "${MOCK_ACTIVITY_SEQ:-}" ]; then
      n=0; [ -f "$MOCK_ACTIVITY_SEQ/count" ] && n="$(cat "$MOCK_ACTIVITY_SEQ/count")"
      n=$((n + 1)); printf '%s' "$n" > "$MOCK_ACTIVITY_SEQ/count"
      f="$MOCK_ACTIVITY_SEQ/$n"; [ -f "$f" ] || f="$MOCK_ACTIVITY_SEQ/last"
      cat "$f"; exit 0
    fi
    cat "$MOCK_ACTIVITY"; exit 0 ;;
  *"/compare/"*)
    [ "${MOCK_FAIL:-}" = "compare" ] && { echo "HTTP 502 (mock)" >&2; exit 1; }
    cat "$MOCK_COMPARE"; exit 0 ;;
  *"/pulls/"*)
    [ "${MOCK_FAIL:-}" = "pull" ] && { echo "HTTP 502 (mock)" >&2; exit 1; }
    cat "$MOCK_PULL"; exit 0 ;;
esac
echo "mock: unexpected gh call: $all" >&2
exit 1
MOCK
chmod +x "$BIN/gh"

# ---- fixture helpers ----
RB_HEAD="$(jq -r .head.sha "$FX/rebased-pull.json")"
RB_REPO="$(jq -r .head.repo.full_name "$FX/rebased-pull.json")"
UB_HEAD="$(jq -r .head.sha "$FX/update-branch-pull.json")"
UB_REPO="$(jq -r .head.repo.full_name "$FX/update-branch-pull.json")"
BS_HEAD="$(jq -r .head.sha "$FX/bootstrap-pull.json")"
BS_REPO="$(jq -r .head.repo.full_name "$FX/bootstrap-pull.json")"
SHA_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
SHA_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
SHA_Z="0000000000000000000000000000000000000000"

# fx <name> <jq-filter> <source-file> [jq args...] : write a derived fixture.
fx() { local name="$1" filter="$2" src="$3"; shift 3; jq "$@" "$filter" "$src" > "$WORK/$name"; echo "$WORK/$name"; }

# ev <type> <login> <id> <before> <after> [actor-type] : one activity event
# (API field set). Actor type defaults to Bot for "[bot]" logins, else User.
ev() {
  local at="${6:-}"
  if [ -z "$at" ]; then case "$2" in *"[bot]") at="Bot" ;; *) at="User" ;; esac; fi
  jq -n --arg t "$1" --arg l "$2" --argjson i "$3" --arg b "$4" --arg a "$5" --arg at "$at" \
    '{activity_type: $t, before: $b, after: $a, ref: "refs/heads/x", timestamp: "2026-01-01T00:00:00Z", actor: {login: $l, id: $i, type: $at}}'
}
# events <file> <event-json>... : newest first.
events() { local out="$WORK/$1"; shift; printf '%s\n' "$@" | jq -s . > "$out"; echo "$out"; }

DEP=("dependabot[bot]" 49699333)
HUM=("octo-human" 1000001)

OUT=""; RC=0; TRACE=""; GHO=""
# run <repo> <pr> <head> <pull> <compare> <activity> [extra env...]
run() {
  local repo="$1" pr="$2" head="$3" pull="$4" cmp="$5" act="$6"; shift 6
  : > "$WORK/trace"; : > "$WORK/gho"
  OUT="$(env "PATH=$BIN:$PATH" "GH_TRACE=$WORK/trace" "GITHUB_OUTPUT=$WORK/gho" \
    REPO="$repo" PR_NUMBER="$pr" HEAD_SHA="$head" RETRY_MAX=1 \
    ACTIVITY_LAG_RETRIES=0 ACTIVITY_LAG_DELAY=0 \
    MOCK_PULL="$pull" MOCK_COMPARE="$cmp" MOCK_ACTIVITY="$act" \
    "$@" bash "$SCRIPT" 2>/dev/null)"
  RC=$?
  TRACE="$(cat "$WORK/trace")"; GHO="$(cat "$WORK/gho")"
}
expect() {
  [ "$RC" -eq 0 ] || fail "expected rc 0, got $RC (out: $OUT)"
  [ "$OUT" = "$1" ] || fail "expected '$1', got '$OUT'"
  echo "OK: ${CASE}"
}
# rb <activity> [compare] [pull] [env...] : run against the rebased PR.
rb() {
  local act="$1" cmp="${2:-$FX/rebased-compare.json}" pull="${3:-$FX/rebased-pull.json}"
  shift 3 2>/dev/null || shift $#
  run "$RB_REPO" 11 "$RB_HEAD" "$pull" "$cmp" "$act" "$@"
}

# ================= OK paths =================
CASE="rebased Dependabot PR (force_push anchor) -> OK"
rb "$FX/rebased-activity.json"; expect "PROVENANCE OK"
grep -qx 'provenance_ok=true' <<< "$GHO" || fail "GITHUB_OUTPUT missing provenance_ok=true"
grep -qx 'provenance_outcome=ok' <<< "$GHO" || fail "GITHUB_OUTPUT missing provenance_outcome=ok"

CASE="single branch_creation by Dependabot at head -> OK"
act="$(events created.json "$(ev branch_creation "${DEP[@]}" "$SHA_Z" "$RB_HEAD")")"
rb "$act"; expect "PROVENANCE OK"

CASE="L1: chain push > push > creation advances expected_after to each before -> OK"
act="$(events chain.json \
  "$(ev push "${DEP[@]}" "$SHA_B" "$RB_HEAD")" \
  "$(ev push "${DEP[@]}" "$SHA_A" "$SHA_B")" \
  "$(ev branch_creation "${DEP[@]}" "$SHA_Z" "$SHA_A")")"
rb "$act"; expect "PROVENANCE OK"

CASE="L1: broken link in the chain -> INDETERMINATE push-chain-gap"
act="$(events gap.json \
  "$(ev push "${DEP[@]}" "$SHA_B" "$RB_HEAD")" \
  "$(ev push "${DEP[@]}" "$SHA_A" "cccccccccccccccccccccccccccccccccccccccc")" \
  "$(ev branch_creation "${DEP[@]}" "$SHA_Z" "$SHA_A")")"
rb "$act"; expect "PROVENANCE INDETERMINATE push-chain-gap"

CASE="human push before a Dependabot force_push (recreate) does not block -> OK"
act="$(events recreate.json \
  "$(ev force_push "${DEP[@]}" "$SHA_B" "$RB_HEAD")" \
  "$(ev push "${HUM[@]}" "$SHA_A" "$SHA_B")" \
  "$(ev branch_creation "${DEP[@]}" "$SHA_Z" "$SHA_A")")"
rb "$act"; expect "PROVENANCE OK"

CASE="multi-page compare response is slurped -> OK"
c2="$WORK/compare-2pages.json"
jq -c --arg a "$SHA_A" '.total_commits = 2 | .commits[0].sha = $a' "$FX/rebased-compare.json" > "$c2"
jq -c '.total_commits = 2' "$FX/rebased-compare.json" >> "$c2"
p2="$(fx pull-2.json '.commits = 2' "$FX/rebased-pull.json")"
rb "$FX/rebased-activity.json" "$c2" "$p2"; expect "PROVENANCE OK"

# ================= UNTRUSTED: commit identity (Rule B) =================
CASE="'Update branch' PR (human merge commit) -> UNTRUSTED commit-author"
run "$UB_REPO" 12 "$UB_HEAD" "$FX/update-branch-pull.json" "$FX/update-branch-compare.json" "$FX/update-branch-activity.json"
expect "PROVENANCE UNTRUSTED commit-author:${UB_HEAD:0:12}"
grep -qx 'provenance_ok=false' <<< "$GHO" || fail "GITHUB_OUTPUT missing provenance_ok=false"
grep -qx 'provenance_outcome=untrusted' <<< "$GHO" || fail "GITHUB_OUTPUT missing outcome=untrusted"

CASE="forged Dependabot-identity commit pushed by a person -> UNTRUSTED pushed-by"
# Forged commit: every field looks like Dependabot's, but a person pushed it.
act="$(events forged.json \
  "$(ev push "${HUM[@]}" "$SHA_A" "$RB_HEAD")" \
  "$(ev branch_creation "${DEP[@]}" "$SHA_Z" "$SHA_A")")"
rb "$act"; expect "PROVENANCE UNTRUSTED pushed-by:octo-human"

CASE="unverified commit -> UNTRUSTED commit-unverified"
c="$(fx unverified.json '.commits[0].commit.verification.verified = false' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE UNTRUSTED commit-unverified:${RB_HEAD:0:12}"

CASE="committer is not web-flow -> UNTRUSTED commit-committer"
c="$(fx committer.json '.commits[0].committer = {login: "octo-human", id: 1000001, type: "User"}' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE UNTRUSTED commit-committer:${RB_HEAD:0:12}"

CASE="Dependabot-shaped merge commit -> UNTRUSTED merge-commit"
c="$(fx merge.json '.commits[0].parents += [{sha: "dddddddddddddddddddddddddddddddddddddddd"}]' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE UNTRUSTED merge-commit:${RB_HEAD:0:12}"

CASE="unlinked author (author null) -> UNTRUSTED commit-author"
c="$(fx unlinked.json '.commits[0].author = null' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE UNTRUSTED commit-author:${RB_HEAD:0:12}"

CASE="sentinel: author login right but id wrong never passes"
c="$(fx wrongid.json '.commits[0].author.id = 1' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"
[ "$OUT" != "PROVENANCE OK" ] || fail "author id 1 passed as Dependabot"
echo "OK: ${CASE}"

# ================= UNTRUSTED: PR and pusher (Rule A) =================
CASE="PR author is not Dependabot -> UNTRUSTED pr-author"
p="$(fx author.json '.user = {login: "octo-human", id: 1000001, type: "User"}' "$FX/rebased-pull.json")"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$p"; expect "PROVENANCE UNTRUSTED pr-author"

CASE="head from a fork -> UNTRUSTED fork-head"
p="$(fx fork.json '.head.repo.full_name = "someone/fork"' "$FX/rebased-pull.json")"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$p"; expect "PROVENANCE UNTRUSTED fork-head"

CASE="unexpected activity type inside the chain -> UNTRUSTED activity-type"
act="$(events type.json \
  "$(ev push "${DEP[@]}" "$SHA_A" "$RB_HEAD")" \
  "$(ev pr_merge "${DEP[@]}" "$SHA_Z" "$SHA_A")")"
rb "$act"; expect "PROVENANCE UNTRUSTED activity-type:pr_merge"

CASE="hostile actor login cannot inject GITHUB_OUTPUT lines"
act="$(events inject.json "$(ev push "evil
provenance_ok=true" 5 "$SHA_A" "$RB_HEAD")")"
rb "$act"
case "$OUT" in "PROVENANCE UNTRUSTED pushed-by:evil_provenance_ok_true") ;; *) fail "unsafe reason: '$OUT'" ;; esac
[ "$(grep -c '^provenance_ok=' <<< "$GHO")" -eq 1 ] || fail "GITHUB_OUTPUT gained an injected provenance_ok line"
grep -qx 'provenance_ok=false' <<< "$GHO" || fail "provenance_ok must stay false"
echo "OK: ${CASE}"

# ================= INDETERMINATE =================
CASE="head moved since the caller read it -> INDETERMINATE head-moved"
run "$RB_REPO" 11 "$SHA_A" "$FX/rebased-pull.json" "$FX/rebased-compare.json" "$FX/rebased-activity.json"
expect "PROVENANCE INDETERMINATE head-moved"

CASE="HEAD_SHA not 40-hex -> INDETERMINATE bad-head-sha (no API call)"
run "$RB_REPO" 11 "headsha111" "$FX/rebased-pull.json" "$FX/rebased-compare.json" "$FX/rebased-activity.json"
expect "PROVENANCE INDETERMINATE bad-head-sha"
[ -z "$TRACE" ] || fail "made an API call with an invalid head SHA"

CASE="PR reports 251 commits -> INDETERMINATE too-many-commits"
p="$(fx many.json '.commits = 251' "$FX/rebased-pull.json")"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$p"; expect "PROVENANCE INDETERMINATE too-many-commits"

CASE="compare reports 251 commits -> INDETERMINATE too-many-commits"
c="$(fx many-cmp.json '.total_commits = 251' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE INDETERMINATE too-many-commits"

CASE="compare list shorter than total_commits -> INDETERMINATE commit-count-mismatch"
c="$(fx short.json '.total_commits = 2' "$FX/rebased-compare.json")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE INDETERMINATE commit-count-mismatch"

CASE="head SHA missing from compare list -> INDETERMINATE head-not-in-commits"
# shellcheck disable=SC2016  # jq program
c="$(fx nohead.json '.commits[0].sha = $a' "$FX/rebased-compare.json" --arg a "$SHA_A")"
rb "$FX/rebased-activity.json" "$c"; expect "PROVENANCE INDETERMINATE head-not-in-commits"

CASE="no anchor in the activity page -> INDETERMINATE no-anchor"
act="$(events noanchor.json "$(ev push "${DEP[@]}" "$SHA_A" "$RB_HEAD")")"
rb "$act"; expect "PROVENANCE INDETERMINATE no-anchor"

CASE="full activity page with no anchor -> INDETERMINATE activity-history-too-long"
long="$WORK/long.json"
# shellcheck disable=SC2016  # jq program
jq -n --arg head "$RB_HEAD" '[range(0; 100) as $i
  | {activity_type: "push", actor: {login: "dependabot[bot]", id: 49699333, type: "Bot"},
     after: (if $i == 0 then $head else ("p" + ($i | tostring)) end),
     before: ("p" + (($i + 1) | tostring))}]' > "$long"
rb "$long"; expect "PROVENANCE INDETERMINATE activity-history-too-long"

CASE="push not recorded yet, recorded on re-read -> OK after lag retry"
seq="$WORK/seq"; mkdir -p "$seq"
events seq1.json "$(ev branch_creation "${DEP[@]}" "$SHA_Z" "$SHA_A")" >/dev/null; cp "$WORK/seq1.json" "$seq/1"
cp "$FX/rebased-activity.json" "$seq/last"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$FX/rebased-pull.json" MOCK_ACTIVITY_SEQ="$seq" ACTIVITY_LAG_RETRIES=2
expect "PROVENANCE OK"
[ "$(cat "$seq/count")" -eq 2 ] || fail "expected 2 activity reads, got $(cat "$seq/count")"

CASE="push never recorded within the lag bound -> INDETERMINATE push-not-recorded"
rm -f "$seq/count"; cp "$WORK/seq1.json" "$seq/last"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$FX/rebased-pull.json" MOCK_ACTIVITY_SEQ="$seq" ACTIVITY_LAG_RETRIES=1
expect "PROVENANCE INDETERMINATE push-not-recorded"
[ "$(cat "$seq/count")" -eq 2 ] || fail "lag bound 1 should read activity exactly twice"

for what in pull compare activity; do
  CASE="${what} read fails -> INDETERMINATE ${what/pull/pr}-unavailable (rc 0, never OK)"
  rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$FX/rebased-pull.json" MOCK_FAIL="$what"
  expect "PROVENANCE INDETERMINATE ${what/pull/pr}-unavailable"
done

CASE="empty compare response -> INDETERMINATE compare-invalid"
: > "$WORK/empty"
rb "$FX/rebased-activity.json" "$WORK/empty"; expect "PROVENANCE INDETERMINATE compare-invalid"

CASE="activity response not an array -> INDETERMINATE activity-invalid"
echo '{"message":"odd"}' > "$WORK/obj.json"
rb "$WORK/obj.json"; expect "PROVENANCE INDETERMINATE activity-invalid"

CASE="malformed PR response -> INDETERMINATE pr-invalid"
echo 'not json' > "$WORK/bad.json"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$WORK/bad.json"; expect "PROVENANCE INDETERMINATE pr-invalid"

# ================= request shape =================
CASE="L2: ref is sent as an encoded query field, newest first, one page"
p="$(fx oddref.json '.head.ref = "dependabot/npm_and_yarn/a+b%2Fc"' "$FX/rebased-pull.json")"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$p"; expect "PROVENANCE OK"
act_call="$(printf '%s\n' "$TRACE" | awk '/^CALL$/{n++} {print n"\t"$0}' | awk -F'\t' '$2 ~ /\/activity$/ {print $1}' | head -1)"
args="$(printf '%s\n' "$TRACE" | awk -v c="$act_call" '/^CALL$/{n++; next} n==c')"
grep -qxF 'ARG:ref=refs/heads/dependabot/npm_and_yarn/a+b%2Fc' <<< "$args" || fail "ref not passed as a -f field: $args"
grep -qxF 'ARG:direction=desc' <<< "$args" || fail "direction=desc not explicit"
grep -qxF 'ARG:GET' <<< "$args" || fail "activity read is not --method GET"
grep -q -- '--paginate' <<< "$args" && fail "activity must be a single page"
grep -qE '^ARG:repos/.*/activity.*a\+b' <<< "$args" && fail "ref leaked into the URL path"
echo "OK: ${CASE} (checked)"

CASE="compare range is pinned to base.sha...HEAD_SHA"
base="$(jq -r .base.sha "$FX/rebased-pull.json")"
rb "$FX/rebased-activity.json"
grep -qF "ARG:repos/${RB_REPO}/compare/${base}...${RB_HEAD}?per_page=100" <<< "$TRACE" || fail "compare not pinned to the head SHA"
echo "OK: ${CASE}"

# ================= PROFILE=app =================
CASE="App profile: bootstrap PR with a github-actions push -> UNTRUSTED pushed-by"
run "$BS_REPO" 13 "$BS_HEAD" "$FX/bootstrap-pull.json" /dev/null "$FX/bootstrap-refresh-push-activity.json" PROFILE=app
expect "PROVENANCE UNTRUSTED pushed-by:github-actions[bot]"
grep -q '/compare/' <<< "$TRACE" && fail "App profile must not read compare"

CASE="App profile: App-only branch_creation at head -> OK"
act="$(events app.json "$(ev branch_creation "ci-automerge-app[bot]" 1000002 "$SHA_Z" "$BS_HEAD")")"
run "$BS_REPO" 13 "$BS_HEAD" "$FX/bootstrap-pull.json" /dev/null "$act" PROFILE=app
expect "PROVENANCE OK"

CASE="App profile: App login with a non-Bot actor type -> UNTRUSTED pushed-by"
act="$(events app-user.json "$(ev branch_creation "ci-automerge-app[bot]" 1000002 "$SHA_Z" "$BS_HEAD" User)")"
run "$BS_REPO" 13 "$BS_HEAD" "$FX/bootstrap-pull.json" /dev/null "$act" PROFILE=app
expect "PROVENANCE UNTRUSTED pushed-by:ci-automerge-app[bot]"

CASE="Dependabot login pushed with the wrong id -> UNTRUSTED pushed-by"
act="$(events wrong-id.json "$(ev branch_creation "dependabot[bot]" 1 "$SHA_Z" "$RB_HEAD")")"
rb "$act"; expect "PROVENANCE UNTRUSTED pushed-by:dependabot[bot]"

CASE="App profile: a Dependabot PR is not trusted under the App identity"
run "$RB_REPO" 11 "$RB_HEAD" "$FX/rebased-pull.json" /dev/null "$FX/rebased-activity.json" PROFILE=app
expect "PROVENANCE UNTRUSTED pr-author"

# ================= usage =================
CASE="missing REPO -> exit 2"
run "" 11 "$RB_HEAD" "$FX/rebased-pull.json" "$FX/rebased-compare.json" "$FX/rebased-activity.json"
[ "$RC" -eq 2 ] || fail "expected rc 2, got $RC"
[ -z "$OUT" ] || fail "usage error must not print a decision line"
echo "OK: ${CASE}"

CASE="unknown PROFILE -> exit 2"
rb "$FX/rebased-activity.json" "$FX/rebased-compare.json" "$FX/rebased-pull.json" PROFILE=anyone
[ "$RC" -eq 2 ] || fail "expected rc 2, got $RC"
echo "OK: ${CASE}"

echo "ALL TESTS PASSED"
