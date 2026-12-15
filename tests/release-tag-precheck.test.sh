#!/usr/bin/env bash
#
# Meta-test for scripts/release-tag-precheck.sh. A mock `gh` shim records every
# invocation and serves fixtures, so collision / clear / unstick paths run
# offline. Every case asserts the exact verdict line, GITHUB_OUTPUT keys, and
# that label mutations happen only when APPLY_LABELS=true.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/release-tag-precheck.sh"

fail() { echo "NOT OK: $1"; exit 1; }
[ -x "$SCRIPT" ] || chmod +x "$SCRIPT"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"

HEAD_SHA="def5678aaa111bbbb222cccc333dddd444eeee55"
TAG_SHA="abc1234aaa111bbbb222cccc333dddd444eeee55"

cat > "$BIN/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_TRACE"
sub="$1 ${2:-}"
# Endpoint = first non-flag arg after `api`
if [ "$1" = "api" ]; then
  shift
  method="GET"
  ep=""
  jqx=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -X) method="$2"; shift 2 ;;
      --jq) jqx="$2"; shift 2 ;;
      --input) shift 2 ;;
      -f) shift 2 ;;
      -*) shift ;;
      *) [ -n "$ep" ] || ep="$1"; shift ;;
    esac
  done
  case "$method:$ep" in
    GET:*/contents/.release-please-manifest.json*)
      # Parent manifests are served by ref (keyed by commit SHA).
      ref="${ep##*ref=}"
      if [ -n "${MOCK_PARENT_SHA:-}" ] && [ "$ref" = "${MOCK_PARENT_SHA}" ]; then
        if [ -z "${MOCK_PARENT_MANIFEST_B64:-}" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
        printf '%s' "${MOCK_PARENT_MANIFEST_B64}"; exit 0
      fi
      if [ -n "${MOCK_OTHER_PARENT_SHA:-}" ] && [ "$ref" = "${MOCK_OTHER_PARENT_SHA}" ]; then
        if [ -z "${MOCK_OTHER_PARENT_MANIFEST_B64:-}" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
        printf '%s' "${MOCK_OTHER_PARENT_MANIFEST_B64}"; exit 0
      fi
      if [ "${MOCK_NO_MANIFEST:-0}" = "1" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
      # gh --jq '.content' expects the raw JSON with .content; the script pipes
      # through --jq inside gh, so print the decoded payload as if --jq already
      # ran... but the real gh applies --jq. Our mock dropped --jq above and
      # must print the jq result: base64 content.
      printf '%s' "${MOCK_MANIFEST_B64}"
      exit 0 ;;
    GET:*/contents/release-please-config.json*)
      if [ -z "${MOCK_CONFIG_B64:-}" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
      printf '%s' "${MOCK_CONFIG_B64}"
      exit 0 ;;
    GET:*/git/ref/tags/*)
      # Keyed lookup first: MOCK_TAGS is a space-separated list of tag=sha.
      t="${ep#*/git/ref/tags/}"
      for kv in ${MOCK_TAGS:-}; do
        if [ "${kv%%=*}" = "$t" ]; then
          printf '{"object":{"type":"commit","sha":"%s"}}' "${kv#*=}"; exit 0
        fi
      done
      if [ "${MOCK_TAG_EXISTS:-0}" != "1" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
      if [ "${MOCK_ANNOTATED:-0}" = "1" ]; then
        printf '{"object":{"type":"tag","sha":"%s"}}' "${MOCK_ANNOTATED_OBJ:-eeeeffff00001111222233334444555566667777}"
      else
        printf '{"object":{"type":"commit","sha":"%s"}}' "${MOCK_TAG_SHA}"
      fi
      exit 0 ;;
    GET:*/git/tags/*)
      # Script always uses --jq '.object.sha'
      printf '%s' "${MOCK_TAG_SHA}"
      exit 0 ;;
    GET:*/releases/tags/*)
      # Keyed lookup first: MOCK_RELEASE_TAGS is a space-separated tag list.
      t="${ep#*/releases/tags/}"
      for r in ${MOCK_RELEASE_TAGS:-}; do
        if [ "$r" = "$t" ]; then echo '12345'; exit 0; fi
      done
      if [ "${MOCK_RELEASE_EXISTS:-0}" != "1" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
      echo '12345'
      exit 0 ;;
    GET:*/releases?per_page=*)
      # Draft lookup: serve a raw release list and apply the caller's --jq.
      # MOCK_DRAFT_EXISTS=1 adds a draft for MOCK_DRAFT_DEFAULT_TAG (v4.4.0).
      dts="${MOCK_DRAFT_TAGS:-}"
      if [ "${MOCK_DRAFT_EXISTS:-0}" = "1" ]; then dts="$dts ${MOCK_DRAFT_DEFAULT_TAG:-v4.4.0}"; fi
      raw="$(jq -cn --arg ds "$dts" \
        '[$ds | splits(" ") | select(. != "") | {tag_name: ., draft: true}] + [{tag_name: "v0.0.1", draft: false}]')"
      if [ -n "$jqx" ]; then printf '%s' "$raw" | jq -c "$jqx"; else printf '%s' "$raw"; fi
      exit 0 ;;
    GET:*/commits/*/pulls)
      printf '%s' "${MOCK_PULLS:-[]}"
      exit 0 ;;
    GET:*/commits/*)
      # Serve the raw commit payload and apply the caller's --jq, like gh.
      raw="$(jq -cn --arg m "${MOCK_COMMIT_MSG:-feat: something}" --arg ps "${MOCK_PARENTS:-}" \
        '{commit: {message: $m}, parents: [$ps | splits(" ") | select(. != "") | {sha: .}]}')"
      if [ -n "$jqx" ]; then printf '%s' "$raw" | jq -c "$jqx"; else printf '%s' "$raw"; fi
      exit 0 ;;
    POST:*/issues/*/labels|DELETE:*/issues/*/labels/*)
      if [ "${MOCK_REJECT_LABELS:-0}" = "1" ]; then echo "MOCK: label mutation rejected" >&2; exit 90; fi
      exit 0 ;;
  esac
  echo "gh: unexpected api ${method} ${ep}" >&2
  exit 1
fi
if [ "$sub" = "pr list" ]; then
  printf '%s' "${MOCK_PENDING_PRS:-[]}"
  exit 0
fi
echo "gh: unexpected $*" >&2
exit 1
MOCK
chmod +x "$BIN/gh"

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

MANIFEST_B64="$(b64 '{".": "4.4.0"}')"
CONFIG_NO_V_B64="$(b64 '{"packages":{".":{"release-type":"simple","include-v-in-tag":false}}}')"

RELEASE_PR='[{"number":338,"title":"chore(main): release 4.4.0","labels":[{"name":"autorelease: pending"}]}]'
FEAT_PR='[{"number":12,"title":"feat: add widgets","labels":[]}]'

OUT=""; RC=0; TRACE=""; GOUT=""
run() {
  local label="$1"
  : > "$WORK/trace"
  : > "$WORK/ghout"
  set +e
  OUT="$(env "PATH=$BIN:$PATH" "GH_TRACE=$WORK/trace" \
    REPO="Coalfire-CF/demo" HEAD_SHA="$HEAD_SHA" \
    RETRY_MAX=1 APPLY_LABELS="${APPLY_LABELS:-false}" \
    GITHUB_OUTPUT="$WORK/ghout" \
    MOCK_MANIFEST_B64="${MOCK_MANIFEST_B64:-$MANIFEST_B64}" \
    MOCK_CONFIG_B64="${MOCK_CONFIG_B64:-}" \
    MOCK_TAG_EXISTS="${MOCK_TAG_EXISTS:-0}" \
    MOCK_RELEASE_EXISTS="${MOCK_RELEASE_EXISTS:-0}" \
    MOCK_TAG_SHA="${MOCK_TAG_SHA:-$TAG_SHA}" \
    MOCK_ANNOTATED="${MOCK_ANNOTATED:-0}" \
    MOCK_NO_MANIFEST="${MOCK_NO_MANIFEST:-0}" \
    MOCK_PULLS="${MOCK_PULLS:-[]}" \
    MOCK_COMMIT_MSG="${MOCK_COMMIT_MSG:-feat: something}" \
    MOCK_PENDING_PRS="${MOCK_PENDING_PRS:-[]}" \
    MOCK_REJECT_LABELS="${MOCK_REJECT_LABELS:-0}" \
    MOCK_DRAFT_EXISTS="${MOCK_DRAFT_EXISTS:-0}" \
    MOCK_PARENTS="${MOCK_PARENTS:-}" \
    MOCK_PARENT_SHA="${MOCK_PARENT_SHA:-}" \
    MOCK_PARENT_MANIFEST_B64="${MOCK_PARENT_MANIFEST_B64:-}" \
    MOCK_OTHER_PARENT_SHA="${MOCK_OTHER_PARENT_SHA:-}" \
    MOCK_OTHER_PARENT_MANIFEST_B64="${MOCK_OTHER_PARENT_MANIFEST_B64:-}" \
    MOCK_TAGS="${MOCK_TAGS:-}" \
    MOCK_RELEASE_TAGS="${MOCK_RELEASE_TAGS:-}" \
    MOCK_DRAFT_TAGS="${MOCK_DRAFT_TAGS:-}" \
    bash "$SCRIPT" 2>"$WORK/err")"
  RC=$?
  set -e
  TRACE="$(cat "$WORK/trace")"
  GOUT="$(cat "$WORK/ghout")"
  echo "CASE ${label}: rc=${RC} out=${OUT}"
}

out_key() { printf '%s' "$GOUT" | awk -F= -v k="$1" '$1==k {print substr($0, index($0,"=")+1)}' | tail -n1; }

# ---- CLEAR: publish attempt, no tag ----
MOCK_COMMIT_MSG="chore(main): release 4.4.0"
MOCK_PULLS="$RELEASE_PR"
MOCK_TAG_EXISTS=0
MOCK_RELEASE_EXISTS=0
run "clear-publish"
[ "$RC" -eq 0 ] || fail "CLEAR should exit 0, got $RC"
grep -qE '^CLEAR tag=v4.4.0$' <<<"$OUT" || fail "expected CLEAR tag=v4.4.0, got: $OUT"
[ "$(out_key skip_release_please)" = "false" ] || fail "CLEAR must not skip release-please"
[ "$(out_key collision)" = "false" ] || fail "CLEAR collision should be false"
[ "$(out_key supply_chain)" = "false" ] || fail "CLEAR supply_chain should be false"
echo "OK: CLEAR when publishing a version with no existing tag"

# mutation: a tag appearing must flip CLEAR → COLLISION
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=1
run "clear-mutates-to-collision"
grep -qE '^COLLISION ' <<<"$OUT" || fail "adding a release must collide, got: $OUT"
[ "$(out_key collision)" = "true" ] || fail "collision output not true"
echo "OK: mutation — existing GitHub Release flips CLEAR to COLLISION"

# ---- RESUME: draft left by a failed run, tag at this commit ----
MOCK_COMMIT_MSG="chore(main): release 4.4.0"
MOCK_PULLS="$RELEASE_PR"
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=0
MOCK_DRAFT_EXISTS=1
MOCK_TAG_SHA="$HEAD_SHA"
APPLY_LABELS=true run "resume-draft"
[ "$RC" -eq 0 ] || fail "RESUME should exit 0, got $RC"
grep -qE '^RESUME tag=v4.4.0$' <<<"$OUT" || fail "expected RESUME tag=v4.4.0, got: $OUT"
[ "$(out_key skip_release_please)" = "true" ] || fail "RESUME must skip release-please"
[ "$(out_key collision)" = "false" ] || fail "RESUME is not a collision"
[ "$(out_key supply_chain)" = "true" ] || fail "RESUME must run supply-chain jobs"
[ "$(out_key release_draft)" = "true" ] || fail "release_draft output should be true"
grep -q 'issues/338/labels' <<<"$TRACE" || fail "RESUME should repair labels on #338"
echo "OK: RESUME skips release-please and runs asset jobs for a same-commit draft"

# mutation: draft at a DIFFERENT commit must fail closed, not resume
MOCK_TAG_SHA="$TAG_SHA"
run "draft-other-commit"
grep -qE '^COLLISION ' <<<"$OUT" || fail "draft at another commit must collide, got: $OUT"
[ "$(out_key supply_chain)" = "false" ] || fail "draft at another commit must not run supply-chain"
echo "OK: mutation — draft at another commit is a COLLISION"

# mutation: no draft, tag at this commit, no release -> CLEAR (release-please runs)
MOCK_DRAFT_EXISTS=0
MOCK_TAG_EXISTS=0
run "no-draft-clear"
grep -qE '^CLEAR ' <<<"$OUT" || fail "no draft and no tag should be CLEAR, got: $OUT"
echo "OK: mutation — without a draft the run is CLEAR"
MOCK_DRAFT_EXISTS=0
MOCK_TAG_SHA="$TAG_SHA"

# ---- COLLISION: release exists at a DIFFERENT commit — skip RP, no supply-chain ----
MOCK_COMMIT_MSG="chore(main): release 4.4.0"
MOCK_PULLS="$RELEASE_PR"
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=1
run "collision-release-mismatch-sha"
[ "$RC" -eq 0 ] || fail "script must exit 0 (workflow owns the fail)"
grep -q "tag=v4.4.0" <<<"$OUT" || fail "collision missing tag: $OUT"
grep -q "tag_sha=${TAG_SHA}" <<<"$OUT" || fail "collision missing tag_sha: $OUT"
grep -q "head_sha=${HEAD_SHA}" <<<"$OUT" || fail "collision missing head_sha: $OUT"
grep -q "release_exists=true" <<<"$OUT" || fail "collision missing release_exists: $OUT"
[ "$(out_key skip_release_please)" = "true" ] || fail "collision must skip release-please"
[ "$(out_key supply_chain)" = "false" ] || fail "mismatched tag SHA must NOT enable supply-chain (would mix trees)"
[ "$(out_key tag_name)" = "v4.4.0" ] || fail "tag_name should be v4.4.0"
[ "$(out_key pr_number)" = "338" ] || fail "pr_number should be 338"
echo "OK: COLLISION names tag, existing commit, and would-tag commit"

# mutation: aligning the tag SHA with HEAD must enable supply-chain
MOCK_TAG_SHA="$HEAD_SHA"
run "collision-release-same-sha"
grep -qE '^COLLISION ' <<<"$OUT" || fail "same-SHA existing release is still a collision, got: $OUT"
[ "$(out_key supply_chain)" = "true" ] || fail "same-SHA GitHub Release must enable supply-chain"
echo "OK: mutation — tag SHA == HEAD enables supply-chain on an existing GitHub Release"
MOCK_TAG_SHA="$TAG_SHA"

# ---- labels: APPLY_LABELS=false must not mutate ----
grep -qE 'issues/.*/labels' <<<"$TRACE" && fail "APPLY_LABELS=false must not hit labels API: $TRACE"
echo "OK: mutation — APPLY_LABELS=false performs zero label writes"

APPLY_LABELS=true
run "collision-applies-tagged"
grep -qE 'POST .*/issues/338/labels' <<<"$TRACE" || fail "expected POST add tagged: $TRACE"
grep -qE 'DELETE .*/issues/338/labels/autorelease%3A%20pending' <<<"$TRACE" || fail "expected DELETE pending: $TRACE"
echo "OK: COLLISION with GitHub Release applies autorelease: tagged (unstick next versions)"
APPLY_LABELS=false

# ---- tag exists at a different commit, no GitHub Release: still collision, no supply-chain ----
MOCK_RELEASE_EXISTS=0
MOCK_TAG_EXISTS=1
run "collision-wrong-commit-tag-only"
grep -qE '^COLLISION ' <<<"$OUT" || fail "mismatched tag SHA must collide, got: $OUT"
[ "$(out_key supply_chain)" = "false" ] || fail "tag-only mismatch must not enable supply-chain"
[ "$(out_key skip_release_please)" = "true" ] || fail "mismatched tag must skip release-please"
echo "OK: tag at a different commit with no GitHub Release is a closed collision"

# restore pending (self-heal) when APPLY_LABELS and no release
APPLY_LABELS=true
run "collision-restores-pending"
grep -qE 'POST .*/issues/338/labels' <<<"$TRACE" || fail "expected POST pending: $TRACE"
grep -qE 'DELETE .*/issues/338/labels/autorelease%3A%20tagged' <<<"$TRACE" || fail "expected DELETE tagged: $TRACE"
echo "OK: tag-only collision restores autorelease: pending so a later run can self-heal"
APPLY_LABELS=false

# ---- same-commit tag, no GitHub Release: let release-please create the release ----
MOCK_TAG_SHA="$HEAD_SHA"
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=0
run "same-commit-tag-only"
grep -qE '^CLEAR tag=v4.4.0$' <<<"$OUT" || fail "same-commit tag-only should CLEAR, got: $OUT"
[ "$(out_key skip_release_please)" = "false" ] || fail "same-commit tag-only must not skip release-please"
echo "OK: existing tag pointing at HEAD with no GitHub Release lets release-please publish"

# ---- NO_PUBLISH: later feat commit, tag exists for current manifest version ----
MOCK_TAG_SHA="$TAG_SHA"
MOCK_COMMIT_MSG="feat: add widgets"
MOCK_PULLS="$FEAT_PR"
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=1
MOCK_PENDING_PRS='[]'
run "no-publish"
grep -qE '^NO_PUBLISH tag=v4.4.0$' <<<"$OUT" || fail "expected NO_PUBLISH, got: $OUT"
[ "$(out_key skip_release_please)" = "false" ] || fail "NO_PUBLISH must still run release-please (new PR / no-op)"
[ "$(out_key collision)" = "false" ] || fail "NO_PUBLISH must not be a collision"
echo "OK: existing tag on a non-release commit is NO_PUBLISH, not a collision"

# Bugbot: "chore: release …" without a semver is not a release-please publish.
# After v4.4.0 exists, "chore: release notes" must not collide or skip RP.
MOCK_COMMIT_MSG="chore: release notes"
MOCK_PULLS='[{"number":99,"title":"chore: release notes","labels":[]}]'
MOCK_PENDING_PRS='[]'
run "release-notes-not-publish"
grep -qE '^NO_PUBLISH tag=v4.4.0$' <<<"$OUT" || fail "expected NO_PUBLISH for 'chore: release notes', got: $OUT"
[ "$(out_key collision)" = "false" ] || fail "'chore: release notes' must not be a collision"
[ "$(out_key skip_release_please)" = "false" ] || fail "'chore: release notes' must not skip release-please"
echo "OK: 'chore: release notes' is not a publish attempt"

# mutation: a real release-please title on the same tree must collide
MOCK_COMMIT_MSG="chore(main): release 4.4.0"
MOCK_PULLS="$RELEASE_PR"
run "release-notes-mutates-to-collision"
grep -qE '^COLLISION ' <<<"$OUT" || fail "semver release title must collide, got: $OUT"
echo "OK: mutation — adding a semver to the title flips NO_PUBLISH to COLLISION"

# mutation: pending merged PR on that later push → UNSTICK, skip RP
MOCK_COMMIT_MSG="feat: add widgets"
MOCK_PULLS="$FEAT_PR"
MOCK_PENDING_PRS='[{"number":338,"title":"chore(main): release 4.4.0"}]'
run "unstick-later-push"
grep -qE '^UNSTICK tag=v4.4.0 pr=338$' <<<"$OUT" || fail "expected UNSTICK, got: $OUT"
[ "$(out_key skip_release_please)" = "true" ] || fail "UNSTICK must skip release-please"
[ "$(out_key collision)" = "false" ] || fail "UNSTICK must not fail the job"
echo "OK: later push with a stuck pending merged PR unsticks without failing"

APPLY_LABELS=true
run "unstick-labels"
grep -qE 'POST .*/issues/338/labels' <<<"$TRACE" || fail "UNSTICK should apply tagged: $TRACE"
echo "OK: UNSTICK applies autorelease: tagged"
APPLY_LABELS=false

# ---- annotated tag peels to the commit SHA ----
MOCK_COMMIT_MSG="chore(main): release 4.4.0"
MOCK_PULLS="$RELEASE_PR"
MOCK_PENDING_PRS='[]'
MOCK_ANNOTATED=1
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=1
run "annotated-tag"
grep -q "tag_sha=${TAG_SHA}" <<<"$OUT" || fail "annotated tag must peel to commit, got: $OUT"
grep -qE 'git/tags/' <<<"$TRACE" || fail "annotated tag must fetch git/tags: $TRACE"
echo "OK: annotated tag is peeled to the commit SHA"
MOCK_ANNOTATED=0

# ---- include-v-in-tag: false ----
MOCK_CONFIG_B64="$CONFIG_NO_V_B64"
MOCK_RELEASE_EXISTS=1
MOCK_TAG_EXISTS=1
run "no-v-prefix"
grep -q "tag=4.4.0" <<<"$OUT" || fail "include-v-in-tag false should use 4.4.0, got: $OUT"
grep -qE 'git/ref/tags/4.4.0' <<<"$TRACE" || fail "should query tags/4.4.0: $TRACE"
echo "OK: include-v-in-tag false omits the v prefix"
MOCK_CONFIG_B64=""

# ---- missing manifest: CLEAR, do not skip ----
MOCK_NO_MANIFEST=1
MOCK_COMMIT_MSG="chore(main): release 4.4.0"
run "no-manifest"
grep -qE '^CLEAR$' <<<"$OUT" || fail "missing manifest should CLEAR, got: $OUT"
[ "$(out_key skip_release_please)" = "false" ] || fail "missing manifest must not skip release-please"
echo "OK: missing manifest is CLEAR (release-please reports its own error)"
MOCK_NO_MANIFEST=0

# ---- publish detected from associated PR labels even with a merge-commit subject ----
MOCK_COMMIT_MSG="Merge pull request #338 from Coalfire-CF/release-please--branches--main"
MOCK_PULLS="$RELEASE_PR"
MOCK_TAG_EXISTS=1
MOCK_RELEASE_EXISTS=1
run "merge-commit-subject"
grep -qE '^COLLISION ' <<<"$OUT" || fail "merge-commit + autorelease PR must collide, got: $OUT"
echo "OK: publish attempt is detected from associated PR labels, not only the subject"

# =====================================================================
# Manifest repos with component packages (issue #410). Tag and Release
# existence is keyed by tag name (MOCK_TAGS / MOCK_RELEASE_TAGS).
# =====================================================================
MOCK_TAG_EXISTS=0
MOCK_RELEASE_EXISTS=0
MOCK_ANNOTATED=0
MOCK_DRAFT_EXISTS=0
MOCK_PENDING_PRS='[]'
MOCK_NO_MANIFEST=0
PARENT_SHA="aaaa000011112222333344445555666677778888"
OTHER_PARENT_SHA="bbbb000011112222333344445555666677778888"
MOCK_PARENTS="$PARENT_SHA"
MOCK_PARENT_SHA="$PARENT_SHA"

no_label_writes() { ! grep -qE 'issues/.*/labels' <<<"$TRACE"; }

# Shape of ansible-aws: root has a component but include-component-in-tag
# false; top-level tag-separator "/" and include-component-in-tag true.
AA_CONFIG_B64="$(b64 '{"separate-pull-requests":true,"include-component-in-tag":true,"tag-separator":"/","packages":{".":{"release-type":"simple","component":"ansible-aws","include-component-in-tag":false},"roles/active_directory":{"release-type":"simple","component":"active-directory"},"roles/audit":{"release-type":"simple","component":"audit"}}}')"
AA_PARENT_B64="$(b64 '{".": "2.4.0", "roles/active_directory": "0.1.1", "roles/audit": "0.1.1"}')"
AA_AD_B64="$(b64 '{".": "2.4.0", "roles/active_directory": "0.1.2", "roles/audit": "0.1.1"}')"
AA_BOTH_B64="$(b64 '{".": "2.4.0", "roles/active_directory": "0.1.2", "roles/audit": "0.1.2"}')"
AA_ROOT_B64="$(b64 '{".": "2.5.0", "roles/active_directory": "0.1.1", "roles/audit": "0.1.1"}')"
AD_PR='[{"number":465,"title":"chore(main): release active-directory 0.1.2","labels":[{"name":"autorelease: pending"}]}]'
ROOT_TAGS="v2.4.0=${TAG_SHA}"

MOCK_CONFIG_B64="$AA_CONFIG_B64"
MOCK_PARENT_MANIFEST_B64="$AA_PARENT_B64"
MOCK_MANIFEST_B64="$AA_AD_B64"

# ---- 1. component release merge, root tag + Release at an older commit ----
MOCK_COMMIT_MSG="chore(main): release active-directory 0.1.2 (#465)"
MOCK_PULLS="$AD_PR"
MOCK_TAGS="$ROOT_TAGS"
MOCK_RELEASE_TAGS="v2.4.0"
APPLY_LABELS=true run "component-merge-clear"
[ "$RC" -eq 0 ] || fail "component merge should exit 0, got $RC"
[ "$OUT" = "CLEAR tag=active-directory/v0.1.2" ] || fail "expected CLEAR tag=active-directory/v0.1.2, got: $OUT"
[ "$(out_key tag_name)" = "active-directory/v0.1.2" ] || fail "tag_name should be the component tag"
[ "$(out_key skip_release_please)" = "false" ] || fail "component merge must run release-please"
[ "$(out_key collision)" = "false" ] || fail "component merge must not collide on the root tag"
grep -q 'git/ref/tags/active-directory/v0.1.2' <<<"$TRACE" || fail "should look up the component tag: $TRACE"
grep -q 'git/ref/tags/v2.4.0' <<<"$TRACE" && fail "must not look up the unchanged root tag: $TRACE"
no_label_writes || fail "CLEAR must not write labels: $TRACE"
echo "OK: component release merge checks its own tag, not the root tag"

# mutation: without the parent manifest AND without a resolvable title the
# script must not fall back to the root tag (would be COLLISION v2.4.0).
MOCK_PARENT_MANIFEST_B64=""
MOCK_PULLS='[{"number":465,"title":"Merge stuff","labels":[{"name":"autorelease: pending"}]}]'
MOCK_COMMIT_MSG="Merge pull request #465 from Coalfire-CF/release-please--branches--main"
APPLY_LABELS=true run "fallback-unresolved"
[ "$OUT" = "CLEAR" ] || fail "unresolved multi-package publish must be bare CLEAR, got: $OUT"
[ "$(out_key collision)" = "false" ] || fail "unresolved publish must not collide"
no_label_writes || fail "unresolved publish must not write labels: $TRACE"
echo "OK: unknown released package in a multi-package manifest is CLEAR with no label write"

# ---- Rev 2 fallback: parent manifest unreadable, resolve from PR title ----
MOCK_PULLS="$AD_PR"
run "fallback-pr-title"
[ "$OUT" = "CLEAR tag=active-directory/v0.1.2" ] || fail "PR title fallback should give the component tag, got: $OUT"
echo "OK: unreadable parent manifest falls back to the release PR title"

# changed set empty (parent == head) also falls back to the title
MOCK_PARENT_MANIFEST_B64="$AA_AD_B64"
MOCK_PULLS='[]'
MOCK_COMMIT_MSG="chore(main): release active-directory 0.1.2 (#465)"
run "fallback-commit-subject"
[ "$OUT" = "CLEAR tag=active-directory/v0.1.2" ] || fail "commit subject fallback should give the component tag, got: $OUT"
echo "OK: unchanged manifest falls back to the release commit subject"

# unknown component in the title: never the root tag
MOCK_COMMIT_MSG="chore(main): release mystery 1.0.0"
MOCK_PULLS='[{"number":470,"title":"chore(main): release mystery 1.0.0","labels":[{"name":"autorelease: pending"}]}]'
APPLY_LABELS=true run "fallback-unknown-component"
[ "$OUT" = "CLEAR" ] || fail "unknown component must be bare CLEAR, got: $OUT"
no_label_writes || fail "unknown component must not write labels: $TRACE"
echo "OK: unknown component in the release title is CLEAR with no label write"
MOCK_PARENT_MANIFEST_B64="$AA_PARENT_B64"
MOCK_COMMIT_MSG="chore(main): release active-directory 0.1.2 (#465)"
MOCK_PULLS="$AD_PR"

# ---- 2. component tag + Release at another commit ----
MOCK_TAGS="$ROOT_TAGS active-directory/v0.1.2=${TAG_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 active-directory/v0.1.2"
APPLY_LABELS=true run "component-collision"
grep -qE '^COLLISION tag=active-directory/v0.1.2 tag_sha='"${TAG_SHA}"' ' <<<"$OUT" || fail "expected COLLISION on the component tag, got: $OUT"
[ "$(out_key collision)" = "true" ] || fail "component collision output not true"
[ "$(out_key supply_chain)" = "false" ] || fail "component collision at another commit must not run supply-chain"
grep -qE 'POST .*/issues/465/labels' <<<"$TRACE" || fail "release collision should apply tagged: $TRACE"
echo "OK: component tag and Release at another commit is a COLLISION on that tag"

# component tag only (no Release) at another commit
MOCK_RELEASE_TAGS="v2.4.0"
APPLY_LABELS=true run "component-tag-only-collision"
grep -qE '^COLLISION tag=active-directory/v0.1.2 .* release_exists=false$' <<<"$OUT" || fail "expected tag-only COLLISION, got: $OUT"
grep -qE 'DELETE .*/issues/465/labels/autorelease%3A%20tagged' <<<"$TRACE" || fail "tag-only collision should restore pending: $TRACE"
echo "OK: component tag at another commit without a Release is a COLLISION and keeps pending"

# ---- 3. component tag + Release already at HEAD: ALREADY_RELEASED ----
MOCK_TAGS="$ROOT_TAGS active-directory/v0.1.2=${HEAD_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 active-directory/v0.1.2"
APPLY_LABELS=true run "component-already-released"
[ "$RC" -eq 0 ] || fail "ALREADY_RELEASED should exit 0"
[ "$OUT" = "ALREADY_RELEASED tag=active-directory/v0.1.2" ] || fail "expected ALREADY_RELEASED, got: $OUT"
[ "$(out_key verdict)" = "ALREADY_RELEASED" ] || fail "verdict output should be ALREADY_RELEASED"
[ "$(out_key skip_release_please)" = "true" ] || fail "ALREADY_RELEASED must skip release-please"
[ "$(out_key collision)" = "false" ] || fail "ALREADY_RELEASED must not fail the job"
[ "$(out_key supply_chain)" = "false" ] || fail "non-root tag must not run supply-chain"
grep -qE 'POST .*/issues/465/labels' <<<"$TRACE" || fail "ALREADY_RELEASED should apply tagged: $TRACE"
grep -qE 'DELETE .*/issues/465/labels/autorelease%3A%20pending' <<<"$TRACE" || fail "ALREADY_RELEASED should remove pending: $TRACE"
echo "OK: component tag and Release already at HEAD is ALREADY_RELEASED"

# mutation: component tag at HEAD but no Release lets release-please create it
MOCK_RELEASE_TAGS="v2.4.0"
run "component-tag-at-head-no-release"
[ "$OUT" = "CLEAR tag=active-directory/v0.1.2" ] || fail "component tag at HEAD without Release should CLEAR, got: $OUT"
echo "OK: mutation — component tag at HEAD without a Release is CLEAR"

# ---- 4. two components changed in one commit ----
MOCK_MANIFEST_B64="$AA_BOTH_B64"
MOCK_COMMIT_MSG="chore: release main"
MOCK_PULLS='[{"number":480,"title":"chore: release main","labels":[{"name":"autorelease: pending"}]}]'
MOCK_TAGS="$ROOT_TAGS audit/v0.1.2=${TAG_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 audit/v0.1.2"
APPLY_LABELS=true run "two-components-one-collides"
grep -qE '^COLLISION tag=audit/v0.1.2 ' <<<"$OUT" || fail "expected COLLISION naming audit/v0.1.2, got: $OUT"
[ "$(out_key tag_name)" = "audit/v0.1.2" ] || fail "tag_name should name the colliding tag"
grep -qE 'DELETE .*/issues/480/labels/autorelease%3A%20tagged' <<<"$TRACE" || fail "not every tag has a Release; must keep pending: $TRACE"
grep -qE 'DELETE .*/issues/480/labels/autorelease%3A%20pending' <<<"$TRACE" && fail "must not mark tagged while a tag has no Release: $TRACE"
echo "OK: two packages in one commit, one colliding, is a COLLISION naming that tag"

# both released at HEAD: ALREADY_RELEASED, relabel tagged
MOCK_TAGS="$ROOT_TAGS audit/v0.1.2=${HEAD_SHA} active-directory/v0.1.2=${HEAD_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 audit/v0.1.2 active-directory/v0.1.2"
APPLY_LABELS=true run "two-components-both-released"
[ "$OUT" = "ALREADY_RELEASED tag=active-directory/v0.1.2" ] || fail "expected ALREADY_RELEASED on the primary tag, got: $OUT"
grep -qE 'DELETE .*/issues/480/labels/autorelease%3A%20pending' <<<"$TRACE" || fail "all released: should mark tagged: $TRACE"
echo "OK: two packages both already released at HEAD is ALREADY_RELEASED"

# one released at HEAD, the other absent: let release-please run
MOCK_TAGS="$ROOT_TAGS audit/v0.1.2=${HEAD_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 audit/v0.1.2"
APPLY_LABELS=true run "two-components-mixed"
[ "$OUT" = "CLEAR tag=active-directory/v0.1.2" ] || fail "mixed released/absent should CLEAR on the primary tag, got: $OUT"
no_label_writes || fail "mixed CLEAR must not write labels: $TRACE"
echo "OK: two packages, one released and one absent, is CLEAR"

# ---- 5. root release merge in a manifest repo (ansible-aws root shape) ----
MOCK_MANIFEST_B64="$AA_ROOT_B64"
MOCK_COMMIT_MSG="chore(main): release 2.5.0"
MOCK_PULLS='[{"number":490,"title":"chore(main): release 2.5.0","labels":[{"name":"autorelease: pending"}]}]'
MOCK_TAGS="$ROOT_TAGS"
MOCK_RELEASE_TAGS="v2.4.0"
run "root-release-clear"
[ "$OUT" = "CLEAR tag=v2.5.0" ] || fail "root release should CLEAR tag=v2.5.0 (component excluded from tag), got: $OUT"
echo "OK: root release with include-component-in-tag false gives v2.5.0"

MOCK_TAGS="$ROOT_TAGS v2.5.0=${HEAD_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 v2.5.0"
run "root-release-at-head"
grep -qE '^COLLISION tag=v2.5.0 ' <<<"$OUT" || fail "root tag and Release at HEAD keeps COLLISION, got: $OUT"
[ "$(out_key supply_chain)" = "true" ] || fail "root tag at HEAD keeps supply_chain=true"
echo "OK: root tag and Release at HEAD stays COLLISION with supply-chain"

# ansible-aws root shape on its own: the manifest root is v2.4.0
MOCK_MANIFEST_B64="$AA_PARENT_B64"
MOCK_COMMIT_MSG="feat: add role"
MOCK_PULLS='[{"number":491,"title":"feat: add role","labels":[]}]'
MOCK_TAGS="$ROOT_TAGS"
MOCK_RELEASE_TAGS="v2.4.0"
run "ordinary-push-multi"
# ---- 7. ordinary push, manifest unchanged: same verdict as today ----
[ "$OUT" = "NO_PUBLISH tag=v2.4.0" ] || fail "ordinary push should be NO_PUBLISH tag=v2.4.0, got: $OUT"
echo "OK: ordinary push in a manifest repo is NO_PUBLISH on the root tag (v2.4.0)"

# ---- 8. stuck component PR ----
MOCK_PENDING_PRS='[{"number":465,"title":"chore(main): release active-directory 0.1.2"}]'
APPLY_LABELS=true run "stuck-component-absent"
[ "$OUT" = "NO_PUBLISH tag=active-directory/v0.1.2" ] || fail "stuck component without its tag should be NO_PUBLISH, got: $OUT"
[ "$(out_key skip_release_please)" = "false" ] || fail "stuck component without tag must let release-please run"
no_label_writes || fail "stuck component without its tag must not be relabelled: $TRACE"
echo "OK: stuck component PR without its tag is NO_PUBLISH and keeps its label"

MOCK_TAGS="$ROOT_TAGS active-directory/v0.1.2=${TAG_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 active-directory/v0.1.2"
APPLY_LABELS=true run "stuck-component-released"
[ "$OUT" = "UNSTICK tag=active-directory/v0.1.2 pr=465" ] || fail "expected UNSTICK on the component tag, got: $OUT"
grep -qE 'POST .*/issues/465/labels' <<<"$TRACE" || fail "UNSTICK should apply tagged: $TRACE"
echo "OK: stuck component PR with its tag and Release is UNSTICK on that tag"

# unknown component in the stuck title: nothing, never the root tag
MOCK_TAGS="$ROOT_TAGS"
MOCK_RELEASE_TAGS="v2.4.0"
MOCK_PENDING_PRS='[{"number":470,"title":"chore(main): release mystery 1.0.0"}]'
APPLY_LABELS=true run "stuck-unknown-component"
[ "$OUT" = "NO_PUBLISH tag=v2.4.0" ] || fail "unknown stuck component should be NO_PUBLISH, got: $OUT"
no_label_writes || fail "unknown stuck component must not be relabelled: $TRACE"
echo "OK: stuck PR naming an unknown component is left alone"

# grouped stuck title in a multi-package manifest: nothing
MOCK_PENDING_PRS='[{"number":480,"title":"chore: release main"}]'
APPLY_LABELS=true run "stuck-grouped-multi"
[ "$OUT" = "NO_PUBLISH tag=v2.4.0" ] || fail "grouped stuck title in a multi-package repo should be NO_PUBLISH, got: $OUT"
no_label_writes || fail "grouped stuck title must not be relabelled: $TRACE"
echo "OK: grouped stuck title in a multi-package manifest is left alone"

# grouped stuck title in a single-package manifest: the manifest tag
MOCK_CONFIG_B64=""
MOCK_MANIFEST_B64="$MANIFEST_B64"
MOCK_PARENT_MANIFEST_B64="$MANIFEST_B64"
MOCK_TAGS="v4.4.0=${TAG_SHA}"
MOCK_RELEASE_TAGS="v4.4.0"
MOCK_PENDING_PRS='[{"number":338,"title":"chore: release main"}]'
run "stuck-grouped-single"
[ "$OUT" = "UNSTICK tag=v4.4.0 pr=338" ] || fail "grouped stuck title in a single-package repo should use the manifest tag, got: $OUT"
echo "OK: grouped stuck title in a single-package manifest uses the manifest tag"
MOCK_PENDING_PRS='[]'

# ---- 6. per-package include-v-in-tag false and a custom tag-separator ----
MOCK_CONFIG_B64="$(b64 '{"include-v-in-tag":true,"packages":{"pkgs/a":{"component":"a","include-v-in-tag":false,"tag-separator":"@"},"pkgs/b":{"package-name":"bee"}}}')"
MOCK_PARENT_MANIFEST_B64="$(b64 '{"pkgs/a": "1.0.0", "pkgs/b": "0.3.0"}')"
MOCK_MANIFEST_B64="$(b64 '{"pkgs/a": "1.0.1", "pkgs/b": "0.3.0"}')"
MOCK_COMMIT_MSG="chore(main): release a 1.0.1"
MOCK_PULLS='[{"number":500,"title":"chore(main): release a 1.0.1","labels":[{"name":"autorelease: pending"}]}]'
MOCK_TAGS=""
MOCK_RELEASE_TAGS=""
run "per-package-tag-format"
[ "$OUT" = "CLEAR tag=a@1.0.1" ] || fail "per-package include-v false and separator @ should give a@1.0.1, got: $OUT"
echo "OK: per-package include-v-in-tag and tag-separator are honoured"

# ---- manifest with no "." key: package-name component, default separator ----
MOCK_MANIFEST_B64="$(b64 '{"pkgs/a": "1.0.0", "pkgs/b": "0.4.0"}')"
MOCK_COMMIT_MSG="chore(main): release bee 0.4.0"
MOCK_PULLS='[{"number":501,"title":"chore(main): release bee 0.4.0","labels":[{"name":"autorelease: pending"}]}]'
run "no-root-key"
[ "$OUT" = "CLEAR tag=bee-v0.4.0" ] || fail "manifest with no root key should give bee-v0.4.0, got: $OUT"
echo "OK: manifest with no \".\" key resolves the changed package"

# ---- root package with a component and default include-component-in-tag ----
MOCK_CONFIG_B64="$(b64 '{"packages":{".":{"release-type":"simple","component":"widget"}}}')"
MOCK_MANIFEST_B64="$MANIFEST_B64"
MOCK_PARENT_MANIFEST_B64="$(b64 '{".": "4.3.0"}')"
MOCK_COMMIT_MSG="chore(main): release widget 4.4.0"
MOCK_PULLS='[{"number":502,"title":"chore(main): release widget 4.4.0","labels":[{"name":"autorelease: pending"}]}]'
run "root-with-component"
[ "$OUT" = "CLEAR tag=widget-v4.4.0" ] || fail "root package with component should give widget-v4.4.0, got: $OUT"
echo "OK: root package with a component and default include-component-in-tag gives widget-v4.4.0"

# single key, root tag + Release at HEAD: today's COLLISION with supply-chain
MOCK_TAGS="widget-v4.4.0=${HEAD_SHA}"
MOCK_RELEASE_TAGS="widget-v4.4.0"
run "single-key-at-head"
grep -qE '^COLLISION tag=widget-v4.4.0 ' <<<"$OUT" || fail "single-package tag at HEAD keeps COLLISION, got: $OUT"
[ "$(out_key supply_chain)" = "true" ] || fail "single-package tag at HEAD keeps supply_chain=true"
echo "OK: single-package tag and Release at HEAD stays COLLISION with supply-chain"

# ---- two-parent merge commit: diff against the first parent only ----
MOCK_CONFIG_B64="$AA_CONFIG_B64"
MOCK_MANIFEST_B64="$AA_AD_B64"
MOCK_PARENTS="$PARENT_SHA $OTHER_PARENT_SHA"
MOCK_PARENT_MANIFEST_B64="$AA_PARENT_B64"
MOCK_OTHER_PARENT_SHA="$OTHER_PARENT_SHA"
# The PR branch parent already has the new version; diffing against it would
# find no change and fall back to the title.
MOCK_OTHER_PARENT_MANIFEST_B64="$AA_AD_B64"
MOCK_COMMIT_MSG="Merge pull request #465 from Coalfire-CF/release-please--branches--main--components--active-directory"
MOCK_PULLS='[{"number":465,"title":"Merge it","labels":[{"name":"autorelease: pending"}]}]'
MOCK_TAGS="$ROOT_TAGS"
MOCK_RELEASE_TAGS="v2.4.0"
run "two-parent-merge"
[ "$OUT" = "CLEAR tag=active-directory/v0.1.2" ] || fail "merge commit should diff against its first parent, got: $OUT"
grep -q "ref=${PARENT_SHA}" <<<"$TRACE" || fail "should read the first parent's manifest: $TRACE"
grep -q "ref=${OTHER_PARENT_SHA}" <<<"$TRACE" && fail "must not read the second parent's manifest: $TRACE"
echo "OK: two-parent merge commit compares the manifest with its first parent"
MOCK_PARENTS="$PARENT_SHA"
MOCK_OTHER_PARENT_SHA=""
MOCK_OTHER_PARENT_MANIFEST_B64=""

# ---- non-root RESUME: draft at HEAD, supply-chain stays off ----
MOCK_PULLS="$AD_PR"
MOCK_TAGS="$ROOT_TAGS active-directory/v0.1.2=${HEAD_SHA}"
MOCK_DRAFT_TAGS="active-directory/v0.1.2"
run "component-resume"
[ "$OUT" = "RESUME tag=active-directory/v0.1.2" ] || fail "component draft at HEAD should RESUME, got: $OUT"
[ "$(out_key supply_chain)" = "false" ] || fail "non-root RESUME must not run supply-chain"
echo "OK: component draft at HEAD resumes without supply-chain jobs"
MOCK_DRAFT_TAGS=""

# ---- malformed input: exit 0 ----
MOCK_MANIFEST_B64="$(b64 'not json {')"
run "malformed-manifest"
[ "$RC" -eq 0 ] || fail "malformed manifest must exit 0, got $RC"
[ "$OUT" = "CLEAR" ] || fail "malformed manifest should be bare CLEAR, got: $OUT"
MOCK_MANIFEST_B64="$AA_AD_B64"
MOCK_CONFIG_B64="$(b64 '{"packages": [1,2')"
MOCK_PARENT_MANIFEST_B64="$(b64 '["array"]')"
MOCK_PULLS='not json'
run "malformed-config-parent-pulls"
[ "$RC" -eq 0 ] || fail "malformed config/parent/pulls must exit 0, got $RC"
grep -qE '^(CLEAR|NO_PUBLISH)( |$)' <<<"$OUT" || fail "malformed inputs should not collide, got: $OUT"
MOCK_CONFIG_B64="$(b64 '{"packages":{"roles/active_directory":"oops"},"tag-separator":5}')"
MOCK_PARENT_MANIFEST_B64="$AA_PARENT_B64"
MOCK_PULLS="$AD_PR"
MOCK_COMMIT_MSG="chore(main): release active-directory 0.1.2"
APPLY_LABELS=true run "malformed-package-entry"
[ "$RC" -eq 0 ] || fail "malformed package entry must exit 0, got $RC"
[ "$OUT" = "CLEAR" ] || fail "changed component with a non-object config entry must be bare CLEAR, got: $OUT"
no_label_writes || fail "unresolved component must not write labels: $TRACE"
echo "OK: malformed manifest, config, parent manifest, and pulls keep exit 0"

# ---- config unreadable: a changed component's tag is unknown ----
MOCK_CONFIG_B64=""
MOCK_TAGS="v2.4.0=${TAG_SHA}"
MOCK_RELEASE_TAGS="v2.4.0"
APPLY_LABELS=true run "config-unreadable"
[ "$RC" -eq 0 ] || fail "unreadable config must exit 0, got $RC"
[ "$OUT" = "CLEAR" ] || fail "unreadable config with a changed component must be bare CLEAR, got: $OUT"
[ "$(out_key collision)" = "false" ] || fail "unreadable config must not collide"
no_label_writes || fail "unreadable config must not write labels: $TRACE"
grep -q 'git/ref/tags/' <<<"$TRACE" && fail "must not probe a guessed tag: $TRACE"
echo "OK: unreadable config with a changed component is bare CLEAR with no label write"

# ---- root and one component changed in the same commit ----
MOCK_CONFIG_B64="$AA_CONFIG_B64"
MOCK_PARENT_MANIFEST_B64="$AA_PARENT_B64"
MOCK_MANIFEST_B64="$(b64 '{".": "2.5.0", "roles/active_directory": "0.1.2", "roles/audit": "0.1.1"}')"
MOCK_COMMIT_MSG="chore: release main"
MOCK_PULLS='[{"number":495,"title":"chore: release main","labels":[{"name":"autorelease: pending"}]}]'
MOCK_TAGS="v2.4.0=${TAG_SHA}"
MOCK_RELEASE_TAGS="v2.4.0"
APPLY_LABELS=true run "root-and-component-clear"
[ "$OUT" = "CLEAR tag=v2.5.0" ] || fail "root + component, both absent, should CLEAR on the root tag, got: $OUT"
grep -q 'git/ref/tags/v2.5.0' <<<"$TRACE" || fail "should probe the root tag: $TRACE"
grep -q 'git/ref/tags/active-directory/v0.1.2' <<<"$TRACE" || fail "should probe the component tag: $TRACE"
no_label_writes || fail "CLEAR must not write labels: $TRACE"
echo "OK: root and component changed together, both absent, is CLEAR on the root tag"

MOCK_TAGS="v2.4.0=${TAG_SHA} active-directory/v0.1.2=${TAG_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 active-directory/v0.1.2"
APPLY_LABELS=true run "root-and-component-collide"
grep -qE '^COLLISION tag=active-directory/v0.1.2 ' <<<"$OUT" || fail "component collision should be named, got: $OUT"
[ "$(out_key supply_chain)" = "false" ] || fail "component collision must not run supply-chain"
grep -qE 'DELETE .*/issues/495/labels/autorelease%3A%20tagged' <<<"$TRACE" || fail "root has no Release; must keep pending: $TRACE"
grep -qE 'DELETE .*/issues/495/labels/autorelease%3A%20pending' <<<"$TRACE" && fail "must not mark tagged while the root has no Release: $TRACE"
echo "OK: root and component changed together, component colliding, keeps pending"

MOCK_TAGS="v2.4.0=${TAG_SHA} v2.5.0=${HEAD_SHA} active-directory/v0.1.2=${HEAD_SHA}"
MOCK_RELEASE_TAGS="v2.4.0 v2.5.0 active-directory/v0.1.2"
APPLY_LABELS=true run "root-and-component-released"
grep -qE '^COLLISION tag=v2.5.0 ' <<<"$OUT" || fail "root at HEAD keeps COLLISION, got: $OUT"
[ "$(out_key supply_chain)" = "true" ] || fail "root tag at HEAD keeps supply_chain=true"
grep -qE 'DELETE .*/issues/495/labels/autorelease%3A%20pending' <<<"$TRACE" || fail "all released: should mark tagged: $TRACE"
echo "OK: root and component both released at HEAD is COLLISION on the root with supply-chain and tagged"

# ---- single package: "chore: release notes 4.4.0" is not a publish ----
MOCK_CONFIG_B64=""
MOCK_MANIFEST_B64="$MANIFEST_B64"
MOCK_PARENT_MANIFEST_B64="$MANIFEST_B64"
MOCK_TAGS="v4.4.0=${TAG_SHA}"
MOCK_RELEASE_TAGS="v4.4.0"
MOCK_COMMIT_MSG="chore: release notes 4.4.0"
MOCK_PULLS='[{"number":99,"title":"chore: release notes 4.4.0","labels":[]}]'
MOCK_PENDING_PRS='[]'
APPLY_LABELS=true run "release-notes-with-semver"
[ "$OUT" = "NO_PUBLISH tag=v4.4.0" ] || fail "'chore: release notes 4.4.0' must be NO_PUBLISH, got: $OUT"
[ "$(out_key collision)" = "false" ] || fail "'release notes 4.4.0' must not collide"
[ "$(out_key pr_number)" = "" ] || fail "'release notes 4.4.0' PR must not be selected for labels"
no_label_writes || fail "'release notes 4.4.0' must not write labels: $TRACE"
echo "OK: 'chore: release notes 4.4.0' is not a publish attempt in a single-package repo"

# mutation: a configured component in the same position is a publish
MOCK_CONFIG_B64="$(b64 '{"packages":{".":{"component":"notes"}}}')"
run "release-component-with-semver"
grep -qE '^COLLISION tag=notes-v4.4.0|^CLEAR tag=notes-v4.4.0' <<<"$OUT" || fail "configured component title must be a publish, got: $OUT"
echo "OK: mutation — the same title with a configured component is a publish attempt"

# ---- drift guard: release-please.yml must invoke this script ----
WF="${REPO_ROOT}/.github/workflows/release-please.yml"
[ -f "$WF" ] || fail "release-please.yml not found"
grep -q 'scripts/release-tag-precheck.sh' "$WF" || fail "release-please.yml must invoke scripts/release-tag-precheck.sh"
grep -q 'steps.precheck.outputs.skip_release_please' "$WF" || fail "release-please.yml must skip release-please on precheck.skip_release_please"
grep -q 'steps.precheck.outputs.collision' "$WF" || fail "release-please.yml must fail the job on precheck.collision"
grep -q 'needs.release.outputs.supply_chain' "$WF" || fail "release-please.yml must gate clean/scan jobs on supply_chain"
echo "OK: release-please.yml is wired to the precheck (drift-guarded)"

echo "ALL TESTS PASSED"
