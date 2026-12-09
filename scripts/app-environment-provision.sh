#!/usr/bin/env bash
#
# app-environment-provision.sh: provision and drift-check the GitHub
# Environments that hold the org App keys, so the keys are readable only by
# runs on each repo's default branch.
#
# Each environment must have exactly one deployment rule: a branch rule (type
# branch) naming the repo's default branch. The repo must also make reaching
# that branch need review: an effective pull_request rule with at least one
# approval and code-owner review, and a CODEOWNERS owner line that covers
# .github/. Otherwise anyone who can merge to the default branch can read the
# environment's secrets, and the environment protects nothing.
#
# Usage:
#   app-environment-provision.sh [--check] [options]   read-only drift report (default)
#   app-environment-provision.sh --apply [options]     create/fix environments; never touches secrets
#   app-environment-provision.sh --set-secret NAME --value-file PATH --env ENV [options]
#
# Options:
#   --org ORG             default Coalfire-CF
#   --repo NAME           one repo (repeatable)
#   --repos-file FILE     one repo name per line (# comments allowed)
#   --env NAME            environment (repeatable); default mt-automerge mt-release
#   --expect ENV=A,B      expected secret names for ENV (overrides the built-in list)
#   --no-secrets          check: do not require the expected secrets (before keys are placed)
#   --rotated-after DATE  check: expected secrets must be updated after DATE (ISO 8601)
#   --org-secrets STATE   check: organization-level copies of the environment secrets
#                         must be present | zero (selected, 0 repos) | absent
#   --dry-run             apply / set-secret: print the writes, make none
#
# Built-in expected secrets:
#   mt-automerge   AUTOMERGE_CLIENT_ID AUTOMERGE_APP_PRIVATE_KEY
#   mt-release     RELEASE_APP_ID RELEASE_APP_PRIVATE_KEY COSIGN_PRIVATE_KEY COSIGN_PASSWORD
#   mt-bot-access  COALFIRE_BOT_USER_APP_CLIENT_ID COALFIRE_BOT_USER_APP_PRIVATE_KEY COALFIRE_BOT_USER_CLASSIC_PAT
#
# Output: one tab-separated line per finding: STATUS repo env check detail,
# STATUS in OK | DRIFT | FAIL | PLAN | DONE. Exit 1 if any DRIFT or FAIL, 2 on
# a usage error. --set-secret first re-checks the repo prerequisites and the
# environment (policy and branch rule) and refuses on any drift.
# Secret values are never printed. set-secret reads the value from
# --value-file and sends it to `gh secret set` on stdin. For an RSA private key
# it prints the GitHub-style public-key fingerprint, to match against the App
# settings page; other PEM types (for example a cosign key) print
# fingerprint=n/a (<type>). List calls read every page (per_page=100).
#
# The environment protects a key only when it is the only place the secret is
# stored: a same-name organization or repository secret stays readable from
# any branch, and is used when the environment has none.
#
set -euo pipefail

# Associative arrays need bash 4+ (macOS /bin/bash is 3.2; use a newer bash).
[ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo "app-environment-provision: needs bash 4 or newer" >&2; exit 2; }

MODE=check
ORG="Coalfire-CF"
REPOS=(); ENVS=(); DRY_RUN=false REQUIRE_SECRETS=true ROTATED_AFTER="" ORG_SECRETS_STATE=""
SECRET_NAME="" VALUE_FILE=""
declare -A EXPECT=(
  [mt-automerge]="AUTOMERGE_CLIENT_ID AUTOMERGE_APP_PRIVATE_KEY"
  [mt-release]="RELEASE_APP_ID RELEASE_APP_PRIVATE_KEY COSIGN_PRIVATE_KEY COSIGN_PASSWORD"
  [mt-bot-access]="COALFIRE_BOT_USER_APP_CLIENT_ID COALFIRE_BOT_USER_APP_PRIVATE_KEY COALFIRE_BOT_USER_CLASSIC_PAT"
)
# Organization-level copies of the environment secrets, checked by --org-secrets.
ORG_WATCH="AUTOMERGE_CLIENT_ID AUTOMERGE_APP_PRIVATE_KEY RELEASE_APP_ID RELEASE_APP_PRIVATE_KEY COSIGN_PRIVATE_KEY COSIGN_PASSWORD"
# Names that must never be repo-level secrets (repo secrets are branch-readable).
REPO_FORBIDDEN_RE='^(AUTOMERGE_|RELEASE_APP_|COALFIRE_BOT_USER_|COSIGN_)'

die() { echo "app-environment-provision: $*" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --org) ORG="${2:?}"; shift 2 ;;
    --repo) REPOS+=("${2:?}"); shift 2 ;;
    --repos-file) [ -f "${2:-}" ] || die "--repos-file not found: ${2:-}"
      while IFS= read -r l || [ -n "$l" ]; do l="${l%%#*}"; l="$(xargs <<< "$l")"; [ -n "$l" ] && REPOS+=("$l"); done < "$2"; shift 2 ;;
    --env) ENVS+=("${2:?}"); shift 2 ;;
    --expect) v="${2:?}"; EXPECT["${v%%=*}"]="$(tr ',' ' ' <<< "${v#*=}")"; shift 2 ;;
    --no-secrets) REQUIRE_SECRETS=false; shift ;;
    --rotated-after) ROTATED_AFTER="${2:?}"; shift 2 ;;
    --org-secrets) ORG_SECRETS_STATE="${2:?}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --check) MODE=check; shift ;;
    --apply) MODE=apply; shift ;;
    --set-secret) MODE=set-secret; SECRET_NAME="${2:?--set-secret needs a secret name}"; shift 2 ;;
    --value-file) VALUE_FILE="${2:?}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ "${#ENVS[@]}" -gt 0 ] || ENVS=(mt-automerge mt-release)
[ "${#REPOS[@]}" -gt 0 ] || die "no repos: pass --repo or --repos-file"
for e in "${ENVS[@]}"; do [[ "$e" =~ ^[A-Za-z0-9._-]+$ ]] || die "bad environment name: $e"; done
case "$ORG_SECRETS_STATE" in ""|present|zero|absent) ;; *) die "--org-secrets must be present, zero or absent" ;; esac

FINDINGS=0
emit() { # status repo env check detail
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5"
  case "$1" in DRIFT|FAIL) FINDINGS=$((FINDINGS + 1)) ;; esac
}
doing() { if [ "$DRY_RUN" = true ]; then echo PLAN; else echo DONE; fi; }

# Read helpers. Each sets OUT (JSON) and RC: 0 ok, 4 HTTP 404, 1 any other
# error (its message goes to stderr). Callers branch on RC explicitly; nothing
# here relies on errexit.
_gh_get() { # gh api args...
  local err out rc
  err="$(mktemp)"
  set +e; out="$(gh api "$@" 2>"$err")"; rc=$?; set -e
  if [ "$rc" -ne 0 ]; then
    if grep -q 'HTTP 404' "$err"; then rc=4; else cat "$err" >&2; rc=1; fi
  fi
  rm -f "$err"; OUT="$out"; RC="$rc"
}
get() { _gh_get "$1"; }
# list PATH KEY: every page (per_page=100), merged into {"KEY": [...]}. KEY
# "." means the endpoint returns a bare array.
list() {
  local sep='?'; case "$1" in *\?*) sep='&' ;; esac
  _gh_get --paginate "$1${sep}per_page=100"
  [ "$RC" -eq 0 ] || return 0
  local merged
  if [ "$2" = . ]; then merged="$(jq -s 'add // []' <<< "$OUT")" || { RC=1; return 0; }
  else merged="$(jq -s --arg k "$2" '{($k): (map(.[$k] // []) | add // [])}' <<< "$OUT")" || { RC=1; return 0; }; fi
  OUT="$merged"
}
# write METHOD PATH [json body]: rc 0 on success (and always under --dry-run).
write() {
  [ "$DRY_RUN" = true ] && return 0
  if [ -n "${3:-}" ]; then gh api -X "$1" "$2" --input - <<< "$3" >/dev/null
  else gh api -X "$1" "$2" >/dev/null; fi
}

# CODEOWNERS coverage of .github/workflows/: the last line whose pattern covers
# the whole directory decides (CODEOWNERS semantics: last match wins), and an
# ownerless last match means not covered. A later ownerless line for a single
# file under .github/workflows/ also means not covered. Recognises the usual
# patterns; an unrecognised pattern is treated as not matching.
pattern_class() { # prints dir | file | none
  case "$1" in
    # Root-anchored globs match only top-level paths.
    /\*|/\*.yml|/\*.y\*ml|/\*.yaml|/workflows|/workflows/) echo none; return ;;
  esac
  local p="${1#/}"
  case "$p" in
    '*'|'**'|'**/*'|'*.yml'|'**/*.yml'|'*.y*ml') echo dir; return ;;
    .github|.github/|.github/\*\*|\*\*/.github|\*\*/.github/|\*\*/.github/\*\*) echo dir; return ;;
    .github/workflows|.github/workflows/|.github/workflows/\*|.github/workflows/\*\*|.github/workflows/\*.yml) echo dir; return ;;
    workflows|workflows/|\*\*/workflows/|\*\*/workflows) echo dir; return ;;
    .github/workflows/?*) echo file; return ;;
  esac
  echo none
}
codeowners_owner() { # prints the owners when covered; returns 1 when not covered
  local line pat rest owners="" gap=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"; line="${line%$'\r'}"
    read -r pat rest <<< "$line" || true
    [ -n "$pat" ] || continue
    case "$(pattern_class "$pat")" in
      dir) owners="$rest"; gap=0 ;;
      file) [ -n "$rest" ] || gap=1 ;;
    esac
  done <<< "$1"
  [ -n "$owners" ] && [ "$gap" -eq 0 ] || return 1
  printf '%s' "$owners"
}

# Repo-wide prerequisites. Sets DEF (default branch, empty if unreadable) and
# PREREQ_OK (true/false). Always returns 0; findings are emitted.
repo_prereqs() {
  local r="$1" rules co p owners
  DEF=""; PREREQ_OK=false
  get "repos/${ORG}/${r}"
  if [ "$RC" -ne 0 ]; then emit FAIL "$r" - repo "cannot read repo (rc ${RC})"; return 0; fi
  DEF="$(jq -r '.default_branch // empty' <<< "$OUT")" || DEF=""
  [ -n "$DEF" ] || { emit FAIL "$r" - repo "no default branch in repo metadata"; return 0; }
  PREREQ_OK=true
  list "repos/${ORG}/${r}/rules/branches/${DEF}" .
  if [ "$RC" -ne 0 ]; then emit FAIL "$r" - rules "cannot read rules for ${DEF} (rc ${RC})"; PREREQ_OK=false
  else
    rules="$OUT"
    if jq -e '[.[] | select(.type == "pull_request") | .parameters]
              | (map(.required_approving_review_count // 0) | max // 0) >= 1
                and any(.[]; .require_code_owner_review == true)' <<< "$rules" >/dev/null 2>&1; then
      emit OK "$r" - pr-rule "default branch ${DEF} needs 1+ approval and code-owner review"
    else
      emit DRIFT "$r" - pr-rule "default branch ${DEF} lacks a pull_request rule with 1+ approval and code-owner review"; PREREQ_OK=false
    fi
  fi
  co=""; p=""
  for p in .github/CODEOWNERS CODEOWNERS docs/CODEOWNERS; do
    get "repos/${ORG}/${r}/contents/${p}?ref=${DEF}"
    if [ "$RC" -eq 0 ]; then co="$(jq -r '.content' <<< "$OUT" | base64 -d 2>/dev/null)" || co=""; break; fi
    if [ "$RC" -ne 4 ]; then emit FAIL "$r" - codeowners "cannot read ${p} (rc ${RC})"; PREREQ_OK=false; return 0; fi
    p=""
  done
  if [ -z "$p" ]; then
    emit DRIFT "$r" - codeowners "no CODEOWNERS file"; PREREQ_OK=false
  elif ! grep -qvE '^[[:space:]]*(#|$)' <<< "$co"; then
    emit DRIFT "$r" - codeowners "CODEOWNERS has no owner lines"; PREREQ_OK=false
  elif owners="$(codeowners_owner "$co")" && [ -n "$owners" ]; then
    emit OK "$r" - codeowners "last matching line for .github/workflows/ has owners"
  else
    emit DRIFT "$r" - codeowners "no owned CODEOWNERS line covers .github/workflows/ (last match wins)"; PREREQ_OK=false
  fi
  return 0
}

check_repo_secrets() {
  local r="$1" kind bad
  for kind in actions dependabot; do
    list "repos/${ORG}/${r}/${kind}/secrets" secrets
    if [ "$RC" -ne 0 ]; then emit FAIL "$r" - "repo-${kind}-secrets" "cannot list repo ${kind} secrets (rc ${RC})"; continue; fi
    bad="$(jq -r '.secrets[].name' <<< "$OUT" | grep -E "$REPO_FORBIDDEN_RE" | tr '\n' ' ' || true)"
    if [ -n "$bad" ]; then emit DRIFT "$r" - "repo-${kind}-secrets" "repo-level copies: ${bad% }"
    else emit OK "$r" - "repo-${kind}-secrets" "no repo-level key copies"; fi
  done
}

# check_env REPO ENV [secrets-required]. Always returns 0; findings are emitted.
check_env() {
  local r="$1" e="$2" need="${3:-$REQUIRE_SECRETS}" envj sec names missing="" stale="" extra="" n
  get "repos/${ORG}/${r}/environments/${e}"
  case "$RC" in
    0) envj="$OUT" ;;
    4) emit DRIFT "$r" "$e" exists "environment missing"; return 0 ;;
    *) emit FAIL "$r" "$e" exists "cannot read environment (rc ${RC})"; return 0 ;;
  esac
  if jq -e '.deployment_branch_policy == {"protected_branches": false, "custom_branch_policies": true}' <<< "$envj" >/dev/null 2>&1; then
    emit OK "$r" "$e" branch-policy "custom branch policies"
  else
    emit DRIFT "$r" "$e" branch-policy "deployment_branch_policy is $(jq -c '.deployment_branch_policy' <<< "$envj")"
  fi
  list "repos/${ORG}/${r}/environments/${e}/deployment-branch-policies" branch_policies
  case "$RC" in
    0) if jq -e --arg d "$DEF" '[.branch_policies[] | {name, type}] == [{"name": $d, "type": "branch"}]' <<< "$OUT" >/dev/null 2>&1; then
         emit OK "$r" "$e" branch-rule "only branch ${DEF}"
       else
         emit DRIFT "$r" "$e" branch-rule "rules are $(jq -c '[.branch_policies[] | "\(.type):\(.name)"]' <<< "$OUT"), want [\"branch:${DEF}\"]"
       fi ;;
    4) emit DRIFT "$r" "$e" branch-rule "no branch rules" ;;
    *) emit FAIL "$r" "$e" branch-rule "cannot read branch rules (rc ${RC})" ;;
  esac
  list "repos/${ORG}/${r}/environments/${e}/secrets" secrets
  case "$RC" in
    0) sec="$OUT" ;;
    4) sec='{"secrets":[]}' ;;
    *) emit FAIL "$r" "$e" secrets "cannot list environment secrets (rc ${RC})"; return 0 ;;
  esac
  names="$(jq -r '.secrets[].name' <<< "$sec")"
  for n in $names; do case " ${EXPECT[$e]:-} " in *" $n "*) ;; *) extra="$extra $n" ;; esac; done
  [ -z "$extra" ] || emit DRIFT "$r" "$e" unexpected-secrets "not managed here:${extra}"
  if [ "$need" = true ]; then
    for n in ${EXPECT[$e]:-}; do
      if ! grep -qx "$n" <<< "$names"; then missing="$missing $n"
      elif [ -n "$ROTATED_AFTER" ] && ! jq -e --arg n "$n" --arg t "$ROTATED_AFTER" \
             '.secrets[] | select(.name == $n) | .updated_at > $t' <<< "$sec" >/dev/null; then stale="$stale $n"; fi
    done
    [ -z "$missing" ] || emit DRIFT "$r" "$e" secrets "missing:${missing}"
    [ -z "$stale" ] || emit DRIFT "$r" "$e" secrets "not updated after ${ROTATED_AFTER}:${stale}"
    [ -n "$missing$stale" ] || emit OK "$r" "$e" secrets "expected names present"
  fi
  return 0
}

check_org_secrets() {
  local n vis count
  [ -n "$ORG_SECRETS_STATE" ] || return 0
  for n in $ORG_WATCH; do
    get "orgs/${ORG}/actions/secrets/${n}"
    if [ "$RC" -eq 4 ]; then
      if [ "$ORG_SECRETS_STATE" = absent ]; then emit OK org - "$n" "absent"; else emit DRIFT org - "$n" "absent, want ${ORG_SECRETS_STATE}"; fi
      continue
    fi
    [ "$RC" -eq 0 ] || { emit FAIL org - "$n" "cannot read org secret metadata (rc ${RC})"; continue; }
    vis="$(jq -r '.visibility' <<< "$OUT")"; count=""
    if [ "$vis" = selected ]; then
      # Only total_count is read; the repository list is never printed.
      get "orgs/${ORG}/actions/secrets/${n}/repositories?per_page=1"
      [ "$RC" -eq 0 ] || { emit FAIL org - "$n" "cannot read selected repository count (rc ${RC})"; continue; }
      count="$(jq -r '.total_count' <<< "$OUT")"
    fi
    case "$ORG_SECRETS_STATE" in
      present) emit OK org - "$n" "present (${vis})" ;;
      zero) if [ "$vis" = selected ] && [ "$count" = 0 ]; then emit OK org - "$n" "selected, 0 repos"
            else emit DRIFT org - "$n" "visibility ${vis}${count:+, ${count} repos}, want selected with 0 repos"; fi ;;
      absent) emit DRIFT org - "$n" "still present (${vis}), want absent" ;;
    esac
  done
  list "orgs/${ORG}/dependabot/secrets" secrets
  if [ "$RC" -ne 0 ]; then emit FAIL org - dependabot-secrets "cannot list org Dependabot secrets (rc ${RC})"; return 0; fi
  n="$(jq -r '.secrets[].name' <<< "$OUT" | grep -E '^(RELEASE_APP_|AUTOMERGE_)' | tr '\n' ' ' || true)"
  if [ "$ORG_SECRETS_STATE" = absent ] && [ -n "$n" ]; then emit DRIFT org - dependabot-secrets "still present: ${n% }"
  else emit OK org - dependabot-secrets "${n:+present: }${n:-no key copies}"; fi
}

# apply_env REPO ENV. Always returns 0; every failure is emitted as FAIL.
apply_env() {
  local r="$1" e="$2" exists=false put=false pol ids id extra="" n
  get "repos/${ORG}/${r}/environments/${e}"
  case "$RC" in
    0) exists=true
       jq -e '.deployment_branch_policy == {"protected_branches": false, "custom_branch_policies": true}' <<< "$OUT" >/dev/null 2>&1 || put=true ;;
    4) put=true ;;
    *) emit FAIL "$r" "$e" apply "cannot read environment (rc ${RC})"; return 0 ;;
  esac
  if [ "$exists" = true ]; then
    list "repos/${ORG}/${r}/environments/${e}/secrets" secrets
    case "$RC" in
      0) for n in $(jq -r '.secrets[].name' <<< "$OUT"); do
           case " ${EXPECT[$e]:-} " in *" $n "*) ;; *) extra="$extra $n" ;; esac
         done ;;
      4) ;;
      *) emit FAIL "$r" "$e" apply "cannot list environment secrets (rc ${RC})"; return 0 ;;
    esac
    if [ -n "$extra" ]; then emit FAIL "$r" "$e" apply "refused: holds secrets not managed here:${extra} (name collision?)"; return 0; fi
  fi
  if [ "$put" = true ]; then
    if write PUT "repos/${ORG}/${r}/environments/${e}" '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'; then
      emit "$(doing)" "$r" "$e" put-environment "custom branch policies"
    else
      emit FAIL "$r" "$e" put-environment "write failed"; return 0
    fi
  fi
  if [ "$exists" = false ] && [ "$DRY_RUN" = true ]; then
    pol='{"branch_policies":[]}'
  else
    list "repos/${ORG}/${r}/environments/${e}/deployment-branch-policies" branch_policies
    case "$RC" in
      0) pol="$OUT" ;;
      4) pol='{"branch_policies":[]}' ;;
      *) emit FAIL "$r" "$e" apply "cannot read branch rules (rc ${RC})"; return 0 ;;
    esac
  fi
  if ! jq -e --arg d "$DEF" 'any(.branch_policies[]; .name == $d and .type == "branch")' <<< "$pol" >/dev/null; then
    if write POST "repos/${ORG}/${r}/environments/${e}/deployment-branch-policies" "$(jq -nc --arg d "$DEF" '{name: $d, type: "branch"}')"; then
      emit "$(doing)" "$r" "$e" add-branch-rule "branch ${DEF}"
    else
      emit FAIL "$r" "$e" add-branch-rule "write failed"; return 0
    fi
  fi
  ids="$(jq -r --arg d "$DEF" '.branch_policies[] | select(.name != $d or .type != "branch") | .id' <<< "$pol")"
  for id in $ids; do
    if write DELETE "repos/${ORG}/${r}/environments/${e}/deployment-branch-policies/${id}"; then
      emit "$(doing)" "$r" "$e" delete-rule "policy id ${id}"
    else
      emit FAIL "$r" "$e" delete-rule "write failed for policy id ${id}"
    fi
  done
  return 0
}

# pem_kind FILE: "rsa" for an RSA private key (PKCS#1 or PKCS#8 header),
# "other:<label>" for any other PEM block, "none" if the file is not PEM.
pem_kind() {
  local label
  label="$(sed -n 's/^-----BEGIN \(.*\)-----[[:space:]]*$/\1/p' "$1" | head -n 1)"
  case "$label" in
    "") echo none ;;
    "RSA PRIVATE KEY"|"PRIVATE KEY") echo rsa ;;
    *) echo "other:${label}" ;;
  esac
}
# GitHub's App key fingerprint: SHA-256 of the DER public key, base64.
pem_fingerprint() {
  local der
  der="$(openssl rsa -in "$1" -pubout -outform DER 2>/dev/null | openssl base64 -A)" || return 1
  [ -n "$der" ] || return 1
  openssl base64 -d -A <<< "$der" | openssl sha256 -binary | openssl base64
}

case "$MODE" in
  check)
    check_org_secrets
    for r in "${REPOS[@]}"; do
      repo_prereqs "$r"
      [ -n "$DEF" ] || continue
      check_repo_secrets "$r"
      for e in "${ENVS[@]}"; do check_env "$r" "$e"; done
    done ;;
  apply)
    for r in "${REPOS[@]}"; do
      repo_prereqs "$r"
      if [ "$PREREQ_OK" != true ]; then
        [ -z "$DEF" ] || emit FAIL "$r" - apply "refused: fix the pull_request rule and CODEOWNERS first"
        continue
      fi
      for e in "${ENVS[@]}"; do apply_env "$r" "$e"; done
    done ;;
  set-secret)
    [[ "$SECRET_NAME" =~ ^[A-Z0-9_]+$ ]] || die "bad secret name: $SECRET_NAME"
    [ -f "$VALUE_FILE" ] || die "set-secret needs --value-file"
    [ "${#ENVS[@]}" -eq 1 ] || die "set-secret needs exactly one --env"
    e="${ENVS[0]}"
    case " ${EXPECT[$e]:-} " in *" $SECRET_NAME "*) ;; *) die "${SECRET_NAME} is not an expected secret for ${e}" ;; esac
    kind="$(pem_kind "$VALUE_FILE")"; fpnote=""
    case "$kind" in
      rsa) fp="$(pem_fingerprint "$VALUE_FILE")" || fp=""
           [ -n "$fp" ] || die "value file has an RSA private key header but openssl could not read it"
           fpnote=" fingerprint=SHA256:${fp}" ;;
      other:*) fpnote=" fingerprint=n/a (${kind#other:})" ;;
    esac
    for r in "${REPOS[@]}"; do
      before="$FINDINGS"
      repo_prereqs "$r" >/dev/null
      [ "$PREREQ_OK" = true ] && check_env "$r" "$e" false >/dev/null
      if [ "$PREREQ_OK" != true ] || [ "$FINDINGS" -ne "$before" ]; then
        emit FAIL "$r" "$e" set-secret "refused: run --check/--apply first; ${SECRET_NAME} not set"; continue
      fi
      if [ "$DRY_RUN" = true ]; then
        emit PLAN "$r" "$e" set-secret "${SECRET_NAME}${fpnote}"
      elif gh secret set "$SECRET_NAME" --env "$e" --repo "${ORG}/${r}" < "$VALUE_FILE" >/dev/null; then
        emit DONE "$r" "$e" set-secret "${SECRET_NAME}${fpnote}"
      else
        emit FAIL "$r" "$e" set-secret "gh secret set failed for ${SECRET_NAME}"
      fi
    done ;;
esac

[ "$FINDINGS" -eq 0 ] || { echo "findings: ${FINDINGS}" >&2; exit 1; }
