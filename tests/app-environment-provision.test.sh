#!/usr/bin/env bash
#
# Meta-test for scripts/app-environment-provision.sh against a gh stub. The stub
# serves GET responses from fixture files keyed by API path (missing file = HTTP
# 404) and records every write (gh api -X ..., gh secret set) in a trace. Each
# case builds one repo state, runs the script, and asserts the findings and the
# exact writes. Secret values must never reach stdout or the trace.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROV="${REPO_ROOT}/scripts/app-environment-provision.sh"

fail() { echo "NOT OK: $1"; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"
export FIX="$WORK/fix" GH_TRACE="$WORK/trace"

cat > "$BIN/gh" <<'MOCK'
#!/usr/bin/env bash
# Fixtures: $FIX/<key>.json is the body; <key>.err forces a non-404 error.
# per_page is dropped from the key; without --paginate only page 1 is served. FAIL_WRITE (regex) makes
# matching writes fail.
key() { printf '%s' "$1" | sed -E 's/[?&]per_page=[0-9]+//' | tr '/?=&' '____'; }
if [ "$1" = "api" ] && [ "$2" = "-X" ]; then
  body=""; [ "${5:-}" = "--input" ] && body="$(cat)"
  printf 'WRITE %s %s %s\n' "$3" "$4" "$body" >> "$GH_TRACE"
  if [ -n "${FAIL_WRITE:-}" ] && printf '%s %s' "$3" "$4" | grep -qE "$FAIL_WRITE"; then
    echo "gh: Validation Failed (HTTP 422)" >&2; exit 1
  fi
  exit 0
fi
if [ "$1" = "api" ]; then
  shift; pg=false; [ "$1" = "--paginate" ] && { pg=true; shift; }
  f="$FIX/$(key "$1")"
  if [ -f "$f.err" ]; then cat "$f.err" >&2; exit 1; fi
  # Without --paginate only the first page (first JSON value) comes back.
  if [ -f "$f.json" ]; then if [ "$pg" = true ]; then cat "$f.json"; else jq -c -n input < "$f.json"; fi; exit 0; fi
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
if [ "$1" = "secret" ] && [ "$2" = "set" ]; then
  printf 'SECRET %s %s %s %s %s len=%s\n' "$3" "$4" "$5" "$6" "$7" "$(wc -c | tr -d ' ')" >> "$GH_TRACE"; exit 0
fi
echo "mock gh: unexpected call: $*" >&2; exit 1
MOCK
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

fx() { # fx <api path> <json>
  printf '%s' "$2" > "$FIX/$(printf '%s' "$1" | tr '/?=&' '____').json"
}
rmfx() { rm -f "$FIX/$(printf '%s' "$1" | tr '/?=&' '____').json"; }
errfx() { printf 'gh: Server Error (HTTP 502)\n' > "$FIX/$(printf '%s' "$1" | tr '/?=&' '____').err"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

O=Coalfire-CF; R=mod
good_state() {
  rm -rf "$FIX"; mkdir -p "$FIX"; : > "$GH_TRACE"
  fx "repos/$O/$R" '{"default_branch":"main"}'
  fx "repos/$O/$R/rules/branches/main" '[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":true}},{"type":"deletion"}]'
  fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'# owners\n* @org/team\n')\"}"
  fx "repos/$O/$R/actions/secrets" '{"secrets":[{"name":"JIRA_LABEL"}]}'
  fx "repos/$O/$R/dependabot/secrets" '{"secrets":[]}'
  local e
  for e in mt-automerge mt-release; do
    fx "repos/$O/$R/environments/$e" '{"name":"'"$e"'","deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    fx "repos/$O/$R/environments/$e/deployment-branch-policies" '{"branch_policies":[{"id":7,"name":"main","type":"branch"}]}'
  done
  fx "repos/$O/$R/environments/mt-automerge/secrets" '{"secrets":[{"name":"AUTOMERGE_CLIENT_ID","updated_at":"2026-12-10T00:00:00Z"},{"name":"AUTOMERGE_APP_PRIVATE_KEY","updated_at":"2026-12-10T00:00:00Z"}]}'
  fx "repos/$O/$R/environments/mt-release/secrets" '{"secrets":[{"name":"RELEASE_APP_ID","updated_at":"2026-12-10T00:00:00Z"},{"name":"RELEASE_APP_PRIVATE_KEY","updated_at":"2026-12-10T00:00:00Z"},{"name":"COSIGN_PRIVATE_KEY","updated_at":"2026-12-10T00:00:00Z"},{"name":"COSIGN_PASSWORD","updated_at":"2026-12-10T00:00:00Z"}]}'
}

run() { OUT="$(bash "$PROV" "$@" 2>&1 </dev/null)"; RC=$?; }
want_rc() { [ "$RC" -eq "$1" ] || fail "$2: rc=${RC}, want $1: ${OUT}"; }
want_out() { grep -qF -- "$1" <<< "$OUT" || fail "$2: missing '$1' in: ${OUT}"; }
writes() { grep -c '^WRITE\|^SECRET' "$GH_TRACE" || true; }

# --- check ---
good_state; run --check --repo "$R"; want_rc 0 "check good"
[ "$(grep -c $'^OK\t' <<< "$OUT")" -ge 10 ] || fail "check good: expected OK lines: ${OUT}"
[ "$(writes)" = 0 ] || fail "check good: check must not write"
echo "OK: check good state, no writes"

good_state; rmfx "repos/$O/$R/environments/mt-release"; run --check --repo "$R"
want_rc 1 "missing env"; want_out $'DRIFT\tmod\tmt-release\texists\tenvironment missing' "missing env"
echo "OK: missing environment is drift"

good_state; fx "repos/$O/$R/environments/mt-automerge" '{"name":"mt-automerge","deployment_branch_policy":null}'
rmfx "repos/$O/$R/environments/mt-automerge/deployment-branch-policies"; run --check --repo "$R"
want_rc 1 "auto-created"; want_out "deployment_branch_policy is null" "auto-created"; want_out "no branch rules" "auto-created"
echo "OK: auto-created environment (no rule) is drift"

good_state; fx "repos/$O/$R/environments/mt-automerge/deployment-branch-policies" '{"branch_policies":[{"id":7,"name":"main","type":"branch"},{"id":8,"name":"main","type":"tag"}]}'
run --check --repo "$R"; want_rc 1 "extra tag rule"; want_out 'tag:main' "extra tag rule"
echo "OK: extra tag rule is drift"

good_state; fx "repos/$O/$R/environments/mt-release/deployment-branch-policies" '{"branch_policies":[{"id":7,"name":"feature/*","type":"branch"}]}'
run --check --repo "$R"; want_rc 1 "wrong branch"; want_out 'want ["branch:main"]' "wrong branch"
echo "OK: wrong branch rule is drift"

good_state; fx "repos/$O/$R/rules/branches/main" '[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false}}]'
run --check --repo "$R"; want_rc 1 "no code-owner"; want_out "lacks a pull_request rule" "no code-owner"
echo "OK: missing code-owner review is drift"

good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'# placeholder only\n# nothing here\n')\"}"
run --check --repo "$R"; want_rc 1 "comments-only"; want_out "CODEOWNERS has no owner lines" "comments-only"
echo "OK: comments-only CODEOWNERS is drift"

good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'/docs/ @org/docs\n')\"}"
run --check --repo "$R"; want_rc 1 "no .github cover"; want_out "no owned CODEOWNERS line covers .github/workflows/" "no .github cover"
echo "OK: CODEOWNERS without .github coverage is drift"

good_state; fx "repos/$O/$R/actions/secrets" '{"secrets":[{"name":"AUTOMERGE_APP_PRIVATE_KEY"}]}'
run --check --repo "$R"; want_rc 1 "repo copy"; want_out "repo-level copies: AUTOMERGE_APP_PRIVATE_KEY" "repo copy"
echo "OK: repo-level key copy is drift"

good_state; run --check --repo "$R" --rotated-after 2026-12-11T00:00:00Z
want_rc 1 "stale"; want_out "not updated after 2026-12-11T00:00:00Z" "stale"
echo "OK: --rotated-after flags stale secrets"

good_state; fx "repos/$O/$R/environments/mt-automerge/secrets" '{"secrets":[]}'
run --check --repo "$R"; want_rc 1 "missing secrets"; want_out "missing: AUTOMERGE_CLIENT_ID AUTOMERGE_APP_PRIVATE_KEY" "missing secrets"
run --check --repo "$R" --no-secrets; want_rc 0 "--no-secrets"
echo "OK: missing secrets are drift unless --no-secrets"

# --- --repos-file without a trailing newline reads the last line ---
good_state; printf 'mod\nother' > "$WORK/repos.txt"
fx "repos/$O/other" '{"default_branch":"main"}'
run --check --repos-file "$WORK/repos.txt" --no-secrets
want_out $'\tother\t' "repos-file last line"
echo "OK: --repos-file reads a final line with no newline"

# --- org secrets state ---
good_state
for n in AUTOMERGE_CLIENT_ID AUTOMERGE_APP_PRIVATE_KEY RELEASE_APP_ID RELEASE_APP_PRIVATE_KEY COSIGN_PRIVATE_KEY COSIGN_PASSWORD; do
  fx "orgs/$O/actions/secrets/$n" '{"visibility":"selected"}'
  fx "orgs/$O/actions/secrets/$n/repositories" '{"total_count":0}'
done
fx "orgs/$O/dependabot/secrets" '{"secrets":[{"name":"RELEASE_APP_ID"},{"name":"TF_VALIDATE_APP_CLIENT_ID"}]}'
run --check --repo "$R" --org-secrets zero; want_rc 0 "org zero"; want_out "selected, 0 repos" "org zero"
fx "orgs/$O/actions/secrets/RELEASE_APP_PRIVATE_KEY/repositories" '{"total_count":3}'
run --check --repo "$R" --org-secrets zero; want_rc 1 "org zero drift"; want_out "visibility selected, 3 repos" "org zero drift"
run --check --repo "$R" --org-secrets absent; want_rc 1 "org absent"; want_out "still present: RELEASE_APP_ID" "org absent dependabot"
echo "OK: org secret visibility states and Dependabot copies"

# --- apply ---
good_state; run --apply --repo "$R"; want_rc 0 "apply idempotent"
[ "$(writes)" = 0 ] || fail "apply on good state wrote: $(cat "$GH_TRACE")"
echo "OK: apply is a no-op on a correct repo"

good_state; for e in mt-automerge mt-release; do rmfx "repos/$O/$R/environments/$e"; rmfx "repos/$O/$R/environments/$e/deployment-branch-policies"; rmfx "repos/$O/$R/environments/$e/secrets"; done
run --apply --repo "$R"; want_rc 0 "apply create"
grep -qF 'WRITE PUT repos/Coalfire-CF/mod/environments/mt-automerge {"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' "$GH_TRACE" || fail "apply create: no PUT: $(cat "$GH_TRACE")"
grep -qF 'WRITE POST repos/Coalfire-CF/mod/environments/mt-release/deployment-branch-policies {"name":"main","type":"branch"}' "$GH_TRACE" || fail "apply create: no branch rule POST"
[ "$(writes)" = 4 ] || fail "apply create: expected 4 writes: $(cat "$GH_TRACE")"
grep -q 'secret' "$GH_TRACE" && fail "apply touched secrets"
echo "OK: apply creates environments and the branch rule, never secrets"

good_state; fx "repos/$O/$R/environments/mt-automerge/deployment-branch-policies" '{"branch_policies":[{"id":7,"name":"main","type":"branch"},{"id":9,"name":"*","type":"branch"}]}'
run --apply --repo "$R"; want_rc 0 "apply prune"
grep -qF 'WRITE DELETE repos/Coalfire-CF/mod/environments/mt-automerge/deployment-branch-policies/9' "$GH_TRACE" || fail "apply prune: no DELETE"
[ "$(writes)" = 1 ] || fail "apply prune: expected 1 write: $(cat "$GH_TRACE")"
echo "OK: apply removes extra rules"

good_state; rmfx "repos/$O/$R/environments/mt-release"; run --apply --repo "$R" --dry-run
want_rc 0 "dry-run"; want_out $'PLAN\tmod\tmt-release\tput-environment' "dry-run"
[ "$(writes)" = 0 ] || fail "dry-run wrote: $(cat "$GH_TRACE")"
echo "OK: apply --dry-run plans without writing"

good_state; fx "repos/$O/$R/rules/branches/main" '[]'; rmfx "repos/$O/$R/environments/mt-release"
run --apply --repo "$R"; want_rc 1 "apply refuse rules"; want_out "refused: fix the pull_request rule" "apply refuse rules"
[ "$(writes)" = 0 ] || fail "apply refuse rules: wrote"
echo "OK: apply refuses a repo without a review rule"

good_state; fx "repos/$O/$R/environments/mt-release/secrets" '{"secrets":[{"name":"DEPLOY_TOKEN","updated_at":"2026-01-01T00:00:00Z"}]}'
fx "repos/$O/$R/environments/mt-release" '{"name":"mt-release","deployment_branch_policy":null}'
run --apply --repo "$R"; want_rc 1 "collision"; want_out "holds secrets not managed here: DEPLOY_TOKEN" "collision"
[ "$(writes)" = 0 ] || fail "collision: wrote: $(cat "$GH_TRACE")"
echo "OK: apply refuses an environment that holds foreign secrets"

# --- set-secret ---
KEY="$WORK/key.pem"; openssl genrsa -out "$KEY" 2048 2>/dev/null || fail "openssl genrsa failed"
want_fp="$(openssl pkey -in "$KEY" -pubout -outform DER 2>/dev/null | openssl dgst -sha256 -binary | base64 | tr -d '\n')"
body_marker="$(sed -n 2p "$KEY")"

good_state; run --repo "$R" --env mt-automerge --set-secret AUTOMERGE_APP_PRIVATE_KEY --value-file "$KEY"
want_rc 0 "set-secret"; want_out "fingerprint=SHA256:${want_fp}" "set-secret fingerprint"
grep -qF 'SECRET AUTOMERGE_APP_PRIVATE_KEY --env mt-automerge --repo Coalfire-CF/mod' "$GH_TRACE" || fail "set-secret: no gh secret set: $(cat "$GH_TRACE")"
grep -qF "len=$(wc -c < "$KEY" | tr -d ' ')" "$GH_TRACE" || fail "set-secret: value not sent on stdin: $(cat "$GH_TRACE")"
grep -qF "$body_marker" <<< "$OUT" && fail "set-secret: key material in output"
grep -qF "$body_marker" "$GH_TRACE" && fail "set-secret: key material in trace"
echo "OK: set-secret sends stdin, prints only the public-key fingerprint"

good_state; rmfx "repos/$O/$R/environments/mt-automerge"
run --repo "$R" --env mt-automerge --set-secret AUTOMERGE_APP_PRIVATE_KEY --value-file "$KEY"
want_rc 1 "set-secret refuse"; want_out "refused: run --check/--apply first" "set-secret refuse"
[ "$(writes)" = 0 ] || fail "set-secret refuse: wrote"
echo "OK: set-secret refuses a repo with drift"

good_state; run --repo "$R" --env mt-automerge --set-secret DEPLOY_TOKEN --value-file "$KEY"
[ "$RC" -eq 2 ] || fail "set-secret unexpected name: rc=${RC}"
good_state; run --repo "$R" --env mt-automerge --set-secret AUTOMERGE_CLIENT_ID --value-file "$KEY" --dry-run
want_rc 0 "set-secret dry-run"; [ "$(writes)" = 0 ] || fail "set-secret dry-run wrote"
echo "OK: set-secret rejects unmanaged names; --dry-run writes nothing"

# --- errors other than 404 ---
good_state; errfx "repos/$O/$R/environments/mt-release"; run --check --repo "$R"
want_rc 1 "check env 502"; want_out $'FAIL\tmod\tmt-release\texists\tcannot read environment (rc 1)' "check env 502"
grep -q $'mt-release\texists\tenvironment missing' <<< "$OUT" && fail "check env 502: reported as missing"
echo "OK: check separates a 502 from a missing environment"

good_state; errfx "repos/$O/$R/environments/mt-release"; run --apply --repo "$R"
want_rc 1 "apply env 502"; want_out "cannot read environment (rc 1)" "apply env 502"
grep -q 'mt-release' "$GH_TRACE" && fail "apply env 502: wrote to mt-release: $(cat "$GH_TRACE")"
echo "OK: apply on a 502 environment read fails without writing"

good_state; errfx "repos/$O/$R/environments/mt-automerge/secrets"; fx "repos/$O/$R/environments/mt-automerge" '{"deployment_branch_policy":null}'
run --apply --repo "$R"; want_rc 1 "apply secrets 502"; want_out "cannot list environment secrets" "apply secrets 502"
[ "$(writes)" = 0 ] || fail "apply secrets 502: wrote: $(cat "$GH_TRACE")"
echo "OK: apply fails when the collision check cannot read secret names"

good_state; errfx "repos/$O/$R/environments/mt-automerge/deployment-branch-policies"; run --apply --repo "$R"
want_rc 1 "apply policies 502"; want_out "cannot read branch rules" "apply policies 502"
grep -q 'deployment-branch-policies' "$GH_TRACE" && fail "apply policies 502: wrote a rule"
echo "OK: apply does not treat an unreadable rule list as empty"

good_state; for e in mt-automerge mt-release; do rmfx "repos/$O/$R/environments/$e"; rmfx "repos/$O/$R/environments/$e/deployment-branch-policies"; done
FAIL_WRITE='^PUT .*/mt-automerge$' run --apply --repo "$R"
want_rc 1 "write fail"; want_out $'FAIL\tmod\tmt-automerge\tput-environment\twrite failed' "write fail"
grep -q $'DONE\tmod\tmt-automerge' <<< "$OUT" && fail "write fail: DONE emitted for a failed write"
want_out $'DONE\tmod\tmt-release\tput-environment' "write fail continues with the next environment"
echo "OK: a failed write is FAIL (not DONE), exit 1, other environments continue"

good_state; FAIL_WRITE='^POST ' run --apply --repo "$R" --env mt-release
want_rc 0 "no POST needed"
good_state; fx "repos/$O/$R/environments/mt-release/deployment-branch-policies" '{"branch_policies":[]}'
FAIL_WRITE='^POST ' run --apply --repo "$R" --env mt-release
want_rc 1 "post fail"; want_out "add-branch-rule	write failed" "post fail"
echo "OK: a failed branch-rule write is FAIL"

good_state; errfx "orgs/$O/dependabot/secrets"
for n in AUTOMERGE_CLIENT_ID AUTOMERGE_APP_PRIVATE_KEY RELEASE_APP_ID RELEASE_APP_PRIVATE_KEY COSIGN_PRIVATE_KEY COSIGN_PASSWORD; do fx "orgs/$O/actions/secrets/$n" '{"visibility":"all"}'; done
run --check --repo "$R" --org-secrets present; want_rc 1 "dependabot 502"; want_out "cannot list org Dependabot secrets" "dependabot 502"
echo "OK: unreadable org Dependabot secrets is FAIL"

# --- pagination: a second page is read ---
good_state
fx "repos/$O/$R/environments/mt-release/secrets" '{"secrets":[{"name":"RELEASE_APP_ID","updated_at":"2026-12-10T00:00:00Z"},{"name":"RELEASE_APP_PRIVATE_KEY","updated_at":"2026-12-10T00:00:00Z"}]}{"secrets":[{"name":"COSIGN_PRIVATE_KEY","updated_at":"2026-12-10T00:00:00Z"},{"name":"COSIGN_PASSWORD","updated_at":"2026-12-10T00:00:00Z"}]}'
fx "repos/$O/$R/actions/secrets" '{"secrets":[{"name":"JIRA_LABEL"}]}{"secrets":[{"name":"RELEASE_APP_PRIVATE_KEY"}]}'
run --check --repo "$R"; want_rc 1 "paginate"; want_out "repo-level copies: RELEASE_APP_PRIVATE_KEY" "paginate repo secrets page 2"
grep -q $'mt-release\tsecrets\tmissing' <<< "$OUT" && fail "paginate: page 2 environment secrets ignored: ${OUT}"
echo "OK: list calls merge every page"

# --- CODEOWNERS: last match wins ---
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'* @org/team\n/.github/workflows/\n')\"}"
run --check --repo "$R"; want_rc 1 "ownerless last match"; want_out "no owned CODEOWNERS line covers .github/workflows/" "ownerless last match"
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'/.github/workflows/\n* @org/team\n')\"}"
run --check --repo "$R"; want_rc 0 "owned last match"
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'/docs/ @org/docs\r\n/.github/ @org/team # admins\r\n')\"}"
run --check --repo "$R"; want_rc 0 "CRLF + trailing comment"
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'/* @org/team\n')\"}"
run --check --repo "$R"; want_rc 1 "root-anchored /*"; want_out "no owned CODEOWNERS line covers .github/workflows/" "root-anchored /*"
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'/workflows/ @org/team\n')\"}"
run --check --repo "$R"; want_rc 1 "root-anchored /workflows/"
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'* @org/team\n/.github/workflows/release.yml\n')\"}"
run --check --repo "$R"; want_rc 1 "ownerless file line"; want_out "no owned CODEOWNERS line covers .github/workflows/" "ownerless file line"
good_state; fx "repos/$O/$R/contents/.github/CODEOWNERS?ref=main" "{\"content\":\"$(b64 $'/.github/workflows/release.yml\n* @org/team')\"}"
run --check --repo "$R"; want_rc 0 "later dir line overrides file gap (no trailing newline)"
echo "OK: CODEOWNERS last matching line decides; ownerless match is not covered"

# --- non-RSA PEM ---
# Fixture PEM headers are split so secret scanners do not match them.
PK="PRIVATE KEY"
CK="$WORK/cosign.key"; printf -- '-----BEGIN ENCRYPTED SIGSTORE %s-----\nZm9v\n-----END ENCRYPTED SIGSTORE %s-----\n' "$PK" "$PK" > "$CK"
good_state; run --repo "$R" --env mt-release --set-secret COSIGN_PRIVATE_KEY --value-file "$CK"
want_rc 0 "cosign pem"; want_out "fingerprint=n/a (ENCRYPTED SIGSTORE PRIVATE KEY)" "cosign pem"
grep -q 'Zm9v' <<< "$OUT" && fail "cosign pem: key body printed"
BAD="$WORK/bad.pem"; printf -- '-----BEGIN RSA %s-----\nnotakey\n-----END RSA %s-----\n' "$PK" "$PK" > "$BAD"
good_state; run --repo "$R" --env mt-automerge --set-secret AUTOMERGE_APP_PRIVATE_KEY --value-file "$BAD"
[ "$RC" -eq 2 ] || fail "bad rsa: rc=${RC}: ${OUT}"; want_out "openssl could not read it" "bad rsa"
[ "$(writes)" = 0 ] || fail "bad rsa: wrote"
echo "OK: non-RSA PEM skips the fingerprint; unreadable RSA key dies before any write"

echo "ALL TESTS PASSED"
