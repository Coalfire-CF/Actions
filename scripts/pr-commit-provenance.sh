#!/usr/bin/env bash
#
# pr-commit-provenance.sh: decide whether every change on an automation PR's
# branch came from the trusted bot, at one exact head SHA.
#
# The auto-merge pipeline trusts the PR author. The author never changes when
# someone else pushes to the branch, so the author alone does not show who
# produced the code being merged. This script checks two independent signals:
#
#   Rule B, commit identity (PROFILE=dependabot only). Every commit in
#     compare/{base.sha}...{HEAD_SHA} must be authored by dependabot[bot],
#     committed by web-flow, carry a verified signature, and have one parent.
#     The compare is pinned to HEAD_SHA, so the list cannot change under us.
#     base.sha is an ancestor of the current base tip, so the checked set is a
#     superset of what a merge brings in.
#   Rule A, pusher (all profiles). The repository activity log for the head
#     branch must show that only the trusted bot pushed it, from HEAD_SHA back
#     to the bot's last branch_creation or force_push (the anchor). Commit
#     metadata can be forged; the pusher recorded by GitHub cannot.
#
# Outcomes (one line on stdout):
#   PROVENANCE OK
#   PROVENANCE UNTRUSTED <reason>       evidence of a non-bot change
#   PROVENANCE INDETERMINATE <reason>   could not prove provenance
# Both non-OK outcomes mean: do not approve, do not merge. Callers must treat
# anything other than the exact line "PROVENANCE OK" (or a non-zero exit) as
# a refusal. If GITHUB_OUTPUT is set, provenance_ok, provenance_outcome
# (ok|untrusted|indeterminate) and provenance_reason are appended to it.
#
# Exit status: 0 for every outcome above, 2 on a usage error.
#
# Inputs (environment):
#   REPO        required  owner/name
#   PR_NUMBER   required  PR number
#   HEAD_SHA    required  40-hex head commit that will be approved/merged
#   PROFILE     optional  dependabot (default) | app (ci-automerge-app PRs;
#                         Rule A only, because those commits are git-pushed
#                         with an unlinked, unsigned identity)
#   RETRY_MAX   optional  attempts per API read (default 3)
#   ACTIVITY_LAG_RETRIES  optional  extra activity reads while the push that
#                         produced HEAD_SHA is not recorded yet (default 3)
#   ACTIVITY_LAG_DELAY    optional  seconds between those reads (default 5)
#
# The trusted identities are constants on purpose: no caller can weaken them
# through the environment. A trusted actor must match the login, have type
# "Bot", and (for Dependabot, whose id is public) match the numeric id. GitHub
# App bot logins carry the reserved "[bot]" suffix, so no user can take one.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/retry-lib.sh
. "${SCRIPT_DIR}/retry-lib.sh"

readonly WEBFLOW_LOGIN='web-flow'
readonly WEBFLOW_ID=19864447
readonly MAX_PR_COMMITS=250
readonly ACTIVITY_PAGE_SIZE=100
# jq predicate: is this user/actor object the trusted bot? (BOT_ID 0 = login
# and type only.)
# shellcheck disable=SC2016  # jq program
readonly JQ_TRUSTED='def trusted: ((.login // null) == $blogin) and ((.type // null) == "Bot") and ($bid == 0 or (.id // null) == $bid);'

log() { echo "[pr-commit-provenance] $*" >&2; }
usage() { log "usage error: $*"; exit 2; }

REPO="${REPO:-}"
PR_NUMBER="${PR_NUMBER:-}"
HEAD_SHA="${HEAD_SHA:-}"
PROFILE="${PROFILE:-dependabot}"
RETRY_MAX="${RETRY_MAX:-3}"
ACTIVITY_LAG_RETRIES="${ACTIVITY_LAG_RETRIES:-3}"
ACTIVITY_LAG_DELAY="${ACTIVITY_LAG_DELAY:-5}"

[ -n "$REPO" ] || usage "REPO required (owner/name)"
[[ "$PR_NUMBER" =~ ^[0-9]+$ ]] || usage "PR_NUMBER must be a number"
[[ "$RETRY_MAX" =~ ^[1-9][0-9]*$ ]] || usage "RETRY_MAX must be a positive integer"
[[ "$ACTIVITY_LAG_RETRIES" =~ ^[0-9]+$ ]] || usage "ACTIVITY_LAG_RETRIES must be an integer"
[[ "$ACTIVITY_LAG_DELAY" =~ ^[0-9]+$ ]] || usage "ACTIVITY_LAG_DELAY must be an integer"

case "$PROFILE" in
  dependabot) BOT_LOGIN='dependabot[bot]'; BOT_ID=49699333; CHECK_COMMITS=true ;;
  app) BOT_LOGIN='ci-automerge-app[bot]'; BOT_ID=0; CHECK_COMMITS=false ;;
  *) usage "PROFILE must be dependabot or app" ;;
esac

# emit <OK|UNTRUSTED|INDETERMINATE> [reason] : print the decision line, record
# step outputs, exit 0. The reason is reduced to a safe character set so an
# API-supplied value can never inject lines into GITHUB_OUTPUT or a comment.
emit() {
  local outcome="$1" reason="${2:-}" lower
  reason="$(printf '%s' "$reason" | LC_ALL=C tr -c 'A-Za-z0-9._:/@[]-' '_')"
  if [ "$outcome" = "OK" ]; then
    echo "PROVENANCE OK"
    reason=""
  else
    [ -n "$reason" ] || reason="unknown"
    log "${outcome} ${REPO}#${PR_NUMBER} head=${HEAD_SHA}: ${reason}"
    echo "PROVENANCE ${outcome} ${reason}"
  fi
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    lower="$(printf '%s' "$outcome" | tr '[:upper:]' '[:lower:]')"
    {
      echo "provenance_ok=$([ "$outcome" = "OK" ] && echo true || echo false)"
      echo "provenance_outcome=${lower}"
      echo "provenance_reason=${reason}"
    } >> "$GITHUB_OUTPUT"
  fi
  exit 0
}

# emit_result <jq result line> : route "OK" / "UNTRUSTED r" / "INDETERMINATE r".
emit_result() {
  case "$1" in
    OK) emit OK ;;
    "UNTRUSTED "*) emit UNTRUSTED "${1#UNTRUSTED }" ;;
    "INDETERMINATE "*) emit INDETERMINATE "${1#INDETERMINATE }" ;;
    *) emit INDETERMINATE "internal-error" ;;
  esac
}

# shellcheck disable=SC2317,SC2329  # invoked indirectly via with_retry
_gh_read_once() {
  local out errf
  errf="$(mktemp)"
  if out="$(gh "$@" 2>"$errf")"; then
    rm -f "$errf"
    printf '%s' "$out"
    return 0
  fi
  log "gh $* failed: $(tail -n1 "$errf" 2>/dev/null)"
  rm -f "$errf"
  return "$RETRY_TRANSIENT_RC"
}
gh_read() { with_retry "$RETRY_MAX" 1 8 -- _gh_read_once "$@"; }

[[ "$HEAD_SHA" =~ ^[0-9a-f]{40}$ ]] || emit INDETERMINATE "bad-head-sha"

# ---- PR snapshot: head binding, author, same-repo head, commit count ----
if ! PULL="$(gh_read api "repos/${REPO}/pulls/${PR_NUMBER}")"; then
  emit INDETERMINATE "pr-unavailable"
fi
if ! PR_RESULT="$(printf '%s' "$PULL" | jq -r \
    --arg head "$HEAD_SHA" --arg repo "$REPO" --arg blogin "$BOT_LOGIN" \
    --argjson bid "$BOT_ID" --argjson max "$MAX_PR_COMMITS" "${JQ_TRUSTED}"'
  if type != "object" or ((.head.sha // null) | type) != "string" then "INDETERMINATE pr-invalid"
  elif .head.sha != $head then "INDETERMINATE head-moved"
  elif ((.user // {}) | trusted | not) then "UNTRUSTED pr-author"
  elif (.head.repo.full_name // "") != $repo then "UNTRUSTED fork-head"
  elif ((.commits // null) | type) != "number" or .commits < 1 then "INDETERMINATE no-commits"
  elif .commits > $max then "INDETERMINATE too-many-commits"
  elif ((.base.sha // "") | test("^[0-9a-f]{40}$") | not) or ((.head.ref // "") == "") then "INDETERMINATE pr-invalid"
  else "OK" end' 2>/dev/null)"; then
  emit INDETERMINATE "pr-invalid"
fi
[ "$PR_RESULT" = "OK" ] || emit_result "$PR_RESULT"
BASE_SHA="$(printf '%s' "$PULL" | jq -r '.base.sha')"
HEAD_REF="$(printf '%s' "$PULL" | jq -r '.head.ref')"

# ---- Rule B: commit identity over the pinned compare range ----
if [ "$CHECK_COMMITS" = "true" ]; then
  if ! COMPARE_PAGES="$(gh_read api --paginate "repos/${REPO}/compare/${BASE_SHA}...${HEAD_SHA}?per_page=100")"; then
    emit INDETERMINATE "compare-unavailable"
  fi
  if ! COMMIT_RESULT="$(printf '%s' "$COMPARE_PAGES" | jq -rs \
      --arg head "$HEAD_SHA" --arg blogin "$BOT_LOGIN" --argjson bid "$BOT_ID" \
      --arg wlogin "$WEBFLOW_LOGIN" --argjson wid "$WEBFLOW_ID" --argjson max "$MAX_PR_COMMITS" "${JQ_TRUSTED}"'
    if length == 0 or any(.[]; type != "object" or ((.commits // null) | type) != "array"
                               or ((.total_commits // null) | type) != "number")
    then "INDETERMINATE compare-invalid"
    else
      .[0].total_commits as $t
      | [ .[].commits[] ] as $c
      | ([ $c[] | .sha ] | unique | length) as $u
      | if $t < 1 then "INDETERMINATE no-commits"
        elif $t > $max then "INDETERMINATE too-many-commits"
        elif $u != $t or ($c | length) != $t then "INDETERMINATE commit-count-mismatch"
        elif (any($c[]; .sha == $head) | not) then "INDETERMINATE head-not-in-commits"
        else
          (first($c[]
            | (.sha // "" | .[0:12]) as $s
            | if ((.author // {}) | trusted | not) then "UNTRUSTED commit-author:\($s)"
              elif (.committer.id // null) != $wid or (.committer.login // null) != $wlogin then "UNTRUSTED commit-committer:\($s)"
              elif (.commit.verification.verified // false) != true then "UNTRUSTED commit-unverified:\($s)"
              elif ((.parents // []) | length) != 1 then "UNTRUSTED merge-commit:\($s)"
              else empty end) // "OK")
        end
    end' 2>/dev/null)"; then
    emit INDETERMINATE "compare-invalid"
  fi
  [ "$COMMIT_RESULT" = "OK" ] || emit_result "$COMMIT_RESULT"
fi

# ---- Rule A: pusher chain from HEAD_SHA back to the bot's anchor ----
# One page, newest first. The ref goes in as a query field so gh encodes it
# (branch names may contain characters such as + or %). Walking newest to
# oldest, each event must produce the commit the newer event started from:
# expected_after starts at HEAD_SHA and advances to each event's `before`.
# shellcheck disable=SC2016  # jq program: $vars are jq variables
ACTIVITY_JQ='
  if type != "array" then "INDETERMINATE activity-invalid"
  elif length == 0 or ((.[0].after // "") != $head) then "INDETERMINATE push-not-recorded"
  else
    length as $n
    | (reduce .[] as $e ({exp: $head, res: null};
        if .res != null then .
        elif (any(["push", "force_push", "branch_creation"][]; . == $e.activity_type) | not)
          then .res = "UNTRUSTED activity-type:\($e.activity_type // "unknown")"
        elif (($e.actor // {}) | trusted | not)
          then .res = "UNTRUSTED pushed-by:\($e.actor.login // "unknown")"
        elif ($e.after // "") != .exp then .res = "INDETERMINATE push-chain-gap"
        elif $e.activity_type == "branch_creation" or $e.activity_type == "force_push" then .res = "OK"
        else .exp = ($e.before // "") end)).res
    // (if $n >= $page then "INDETERMINATE activity-history-too-long" else "INDETERMINATE no-anchor" end)
  end'

attempt=0
while :; do
  if ! ACTIVITY="$(gh_read api --method GET "repos/${REPO}/activity" \
        -f "ref=refs/heads/${HEAD_REF}" -f direction=desc -f "per_page=${ACTIVITY_PAGE_SIZE}")"; then
    emit INDETERMINATE "activity-unavailable"
  fi
  if ! PUSH_RESULT="$(printf '%s' "$ACTIVITY" | jq -r \
      --arg head "$HEAD_SHA" --arg blogin "$BOT_LOGIN" --argjson bid "$BOT_ID" \
      --argjson page "$ACTIVITY_PAGE_SIZE" "${JQ_TRUSTED}${ACTIVITY_JQ}" 2>/dev/null)"; then
    emit INDETERMINATE "activity-invalid"
  fi
  if [ "$PUSH_RESULT" = "INDETERMINATE push-not-recorded" ] && [ "$attempt" -lt "$ACTIVITY_LAG_RETRIES" ]; then
    attempt=$((attempt + 1))
    log "push for ${HEAD_SHA} not in the activity log yet; re-read ${attempt}/${ACTIVITY_LAG_RETRIES} in ${ACTIVITY_LAG_DELAY}s"
    _retry_sleep "$ACTIVITY_LAG_DELAY"
    continue
  fi
  [ "$attempt" -eq 0 ] || log "activity re-reads used: ${attempt}"
  break
done
emit_result "$PUSH_RESULT"
