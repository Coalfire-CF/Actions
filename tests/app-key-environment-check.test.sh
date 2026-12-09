#!/usr/bin/env bash
#
# Meta-test for scripts/app-key-environment-check.sh. Builds a passing set of
# workflows (a direct key reader, an input-named environment, and the nested
# shape where a caller job passes keys by name to a local reusable), then
# single-defect variants that must each fail with their own message. Ends with
# the real .github/workflows passing.

# The sed expressions below match and insert literal ${{ }} text.
# shellcheck disable=SC2016
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECK="${REPO_ROOT}/scripts/app-key-environment-check.sh"

fail() { echo "NOT OK: $1"; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# A literal-name automerge reader (block form).
direct() {
  cat <<'EOF'
name: "Automation: Sweep"
on:
  schedule:
    - cron: '0 0 * * *'
jobs:
  sweep:
    name: Sweep
    runs-on: ubuntu-latest
    environment:
      name: mt-automerge
      deployment: false
    steps:
      - uses: actions/create-github-app-token@0000000000000000000000000000000000000000 # v0.0.0
        with:
          client-id: ${{ secrets.AUTOMERGE_CLIENT_ID }}
          private-key: ${{ secrets.AUTOMERGE_APP_PRIVATE_KEY }}
EOF
}

# The release-please shape: an input-named environment on a key reader, and a
# caller job that passes keys by name to a local reusable.
outer() {
  cat <<'EOF'
name: "Release: Outer"
on:
  workflow_call:
    inputs:
      release_environment:
        required: false
        type: string
        default: 'mt-release'
jobs:
  release:
    name: Release
    runs-on: ubuntu-latest
    environment:
      name: ${{ inputs.release_environment }}
      deployment: false
    steps:
      - run: echo "${KEY:0:0}"
        env:
          KEY: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
  clean:
    needs: release
    uses: ./.github/workflows/release-inner.yml
    with:
      release_environment: ${{ inputs.release_environment }}
    secrets:
      RELEASE_APP_ID: ${{ secrets.RELEASE_APP_ID }}
      RELEASE_APP_PRIVATE_KEY: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
      COSIGN_PRIVATE_KEY: ${{ secrets.COSIGN_PRIVATE_KEY }}
EOF
}

# The nested reusable (release-clean-archive shape), flow-style environment.
inner() {
  cat <<'EOF'
name: "Release: Inner"
on:
  workflow_call:
    inputs:
      release_environment:
        required: false
        type: string
        default: 'mt-release'
jobs:
  clean:
    name: Clean
    runs-on: ubuntu-latest
    environment: { name: "${{ inputs.release_environment }}", deployment: false }
    steps:
      - run: echo "${KEY:0:0}"
        env:
          KEY: ${{ secrets.COSIGN_PRIVATE_KEY }}
EOF
}

# case <label> <expected message or empty> <file to perturb> <sed expression or empty> [rm <file>]
case_run() {
  local label="$1" want="$2" target="$3" expr="$4" drop="${5:-}" dir="$WORK/$1" out rc
  mkdir -p "$dir"
  direct > "$dir/automation-sweep.yml"
  outer > "$dir/release-outer.yml"
  inner > "$dir/release-inner.yml"
  if [ -n "$expr" ]; then
    sed -e "$expr" "$dir/$target" > "$dir/$target.tmp" && mv "$dir/$target.tmp" "$dir/$target"
  fi
  [ -z "$drop" ] || rm -f "$dir/$drop"
  out="$(bash "$CHECK" "$dir" 2>&1)"; rc=$?
  if [ -z "$want" ]; then
    [ "$rc" -eq 0 ] || fail "${label}: expected pass, got rc=${rc}: ${out}"
    grep -qF "OK: 3 key-reading job(s)" <<< "$out" || fail "${label}: expected 3 key-reading jobs: ${out}"
  else
    [ "$rc" -ne 0 ] || fail "${label}: expected failure, passed: ${out}"
    grep -qF "$want" <<< "$out" || fail "${label}: missing '${want}' in: ${out}"
  fi
  echo "OK: ${label}"
}

case_run good "" "" ""
case_run missing-env      "job sweep reads the automerge key but sets no environment" \
  automation-sweep.yml '/^    environment:/,/^      deployment:/d'
case_run wrong-name       "in environment 'production' (want 'mt-automerge'" \
  automation-sweep.yml 's/name: mt-automerge/name: production/'
case_run cross-name       "in environment 'mt-release' (want 'mt-automerge'" \
  automation-sweep.yml 's/name: mt-automerge/name: mt-release/'
case_run no-deploy-false  "job sweep environment must set deployment: false" \
  automation-sweep.yml '/deployment: false/d'
case_run inline-scalar    "job sweep environment must set deployment: false" \
  automation-sweep.yml 's/^    environment:$/    environment: mt-automerge/; /^      name: mt-automerge/d; /deployment: false/d'
case_run input-default    "whose workflow_call default is 'release'" \
  release-outer.yml "s/default: 'mt-release'/default: 'release'/"
case_run input-undeclared "whose workflow_call default is ''" \
  release-outer.yml '/^      release_environment:$/,/^        default:/d'
case_run other-expression "in environment '\${{ inputs.env }}'" \
  release-outer.yml 's/name: \${{ inputs.release_environment }}/name: ${{ inputs.env }}/'
case_run nested-no-env    "job clean reads the release key but sets no environment" \
  release-inner.yml '/^    environment:/d'
case_run nested-missing   "passes app keys to ./.github/workflows/release-inner.yml, which is not in" \
  "" "" release-inner.yml
case_run both-groups      "job sweep reads both automerge and release keys" \
  automation-sweep.yml 's/secrets.AUTOMERGE_CLIENT_ID/secrets.RELEASE_APP_PRIVATE_KEY/'
case_run cosign-only      "job sweep reads the release key in environment 'mt-automerge'" \
  automation-sweep.yml 's/secrets.AUTOMERGE_APP_PRIVATE_KEY/secrets.COSIGN_PRIVATE_KEY/; s/secrets.AUTOMERGE_CLIENT_ID/x/'

# Layout variants that must still pass: CRLF line endings, trailing comments
# on the jobs: and job id lines, and the bracket read form.
dir="$WORK/layout-ok"; mkdir -p "$dir"
direct | sed -e 's/^jobs:$/jobs: # all jobs/' -e 's/^  sweep:$/  sweep: # the sweeper/' \
  -e "s/secrets.AUTOMERGE_APP_PRIVATE_KEY/secrets['AUTOMERGE_APP_PRIVATE_KEY']/" -e 's/$/\r/' > "$dir/automation-sweep.yml"
out="$(bash "$CHECK" "$dir" 2>&1)" || fail "layout-ok: expected pass: ${out}"
grep -qF "OK: 1 key-reading job(s)" <<< "$out" || fail "layout-ok: job not found: ${out}"
echo "OK: layout-ok (CRLF, trailing comments, bracket form)"

# single_case <label> <expected message> <sed expression on direct()>
single_case() {
  local dir="$WORK/$1" out
  mkdir -p "$dir"; direct | sed -e "$3" > "$dir/automation-sweep.yml"
  if out="$(bash "$CHECK" "$dir" 2>&1)"; then fail "$1: expected failure: ${out}"; fi
  grep -qF -- "$2" <<< "$out" || fail "$1: missing '$2' in: ${out}"
  echo "OK: $1"
}
single_case bracket-no-env  "job sweep reads the automerge key but sets no environment" \
  "/^    environment:/,/^      deployment:/d; s/secrets.AUTOMERGE_APP_PRIVATE_KEY/secrets[\"AUTOMERGE_APP_PRIVATE_KEY\"]/"
single_case tojson          "job sweep reads both automerge and release keys" \
  's/private-key: .*/private-key: ${{ toJSON(secrets) }}/'
single_case workflow-env    "reads the release key outside a job" \
  's/^jobs:$/env:\n  K: ${{ secrets.COSIGN_PRIVATE_KEY }}\njobs:/'
single_case crlf-no-env     "job sweep reads the automerge key but sets no environment" \
  '/^    environment:/,/^      deployment:/d; s/$/\r/'
single_case run-comment     "job sweep reads both automerge and release keys" \
  's/^    steps:$/    steps:\n      - run: |\n          # ${{ secrets.RELEASE_APP_PRIVATE_KEY }}\n          true/'
single_case unparsed        "1 attributed to a job" \
  's/^jobs:$/jobs:\n  odd: ${{ secrets.AUTOMERGE_APP_PRIVATE_KEY }}/'

# Separator: "|" inside an environment name or expression must not shift fields.
single_case pipe-in-name    "in environment 'mt-automerge || x'" \
  's/name: mt-automerge/name: mt-automerge || x/'
single_case pipe-in-expr    "in environment '\${{ inputs.x || '' }}'" \
  "s/name: mt-automerge/name: \${{ inputs.x || '' }}/"
# Case-insensitive names and functions.
single_case tojson-case     "job sweep reads both automerge and release keys" \
  's/private-key: .*/private-key: ${{ toJson(secrets) }}/'
single_case lower-name      "job sweep reads the automerge key but sets no environment" \
  '/^    environment:/,/^      deployment:/d; s/secrets.AUTOMERGE_APP_PRIVATE_KEY/secrets.automerge_app_private_key/'

# pass_case <label> <expected message or empty> <sed expression on outer()>
pass_case() {
  local dir="$WORK/$1" out
  mkdir -p "$dir"; outer | sed -e "$3" > "$dir/release-outer.yml"; inner > "$dir/release-inner.yml"
  if [ -z "$2" ]; then
    out="$(bash "$CHECK" "$dir" 2>&1)" || fail "$1: expected pass: ${out}"
  else
    if out="$(bash "$CHECK" "$dir" 2>&1)"; then fail "$1: expected failure: ${out}"; fi
    grep -qF -- "$2" <<< "$out" || fail "$1: missing '$2' in: ${out}"
  fi
  echo "OK: $1"
}
pass_case rename          "passes an app key under the name key_a; pass it under its own name" \
  's/      COSIGN_PRIVATE_KEY: \${{ secrets.COSIGN_PRIVATE_KEY }}/      KEY_A: ${{ secrets.COSIGN_PRIVATE_KEY }}/'
pass_case rename-swap     "passes an app key under the name cosign_private_key" \
  's/      COSIGN_PRIVATE_KEY: \${{ secrets.COSIGN_PRIVATE_KEY }}/      COSIGN_PRIVATE_KEY: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}/'
pass_case remote          "passes app keys (release) to non-local reusable" \
  's#uses: ./.github/workflows/release-inner.yml#uses: example-org/shared/.github/workflows/release-inner.yml@v1#'
pass_case remote-inherit  "passes app keys (inherit) to non-local reusable" \
  's#uses: ./.github/workflows/release-inner.yml#uses: example-org/shared/.github/workflows/release-inner.yml@v1#; /^      RELEASE_APP_ID:/,/^      COSIGN_PRIVATE_KEY:/d; s/^    secrets:$/    secrets: inherit/'
pass_case remote-no-keys  "" \
  's#uses: ./.github/workflows/release-inner.yml#uses: example-org/shared/.github/workflows/release-inner.yml@v1#; /^    secrets:$/,/^      COSIGN_PRIVATE_KEY:/d'

# A comment that mentions a key is not a read.
dir="$WORK/comment-only"; mkdir -p "$dir"
cat > "$dir/ci-x.yml" <<'EOF'
name: "CI: X"
on: pull_request
jobs:
  x:
    name: X
    runs-on: ubuntu-latest
    steps:
      # secrets.AUTOMERGE_APP_PRIVATE_KEY is not read here
      - run: echo ok
EOF
out="$(bash "$CHECK" "$dir" 2>&1)" || fail "comment-only: expected pass: ${out}"
grep -qF "OK: 0 key-reading job(s)" <<< "$out" || fail "comment-only: ${out}"
echo "OK: comment-only"

# An empty directory is an error, not a pass.
mkdir -p "$WORK/empty"
if bash "$CHECK" "$WORK/empty" >/dev/null 2>&1; then fail "empty dir: expected failure"; fi
echo "OK: empty-dir"

# The repo's own workflows pass.
out="$(bash "$CHECK" "${REPO_ROOT}/.github/workflows" 2>&1)" || fail "repo workflows: ${out}"
grep -qF "OK: 12 key-reading job(s)" <<< "$out" || fail "repo workflows: expected 12 key-reading jobs: ${out}"
echo "OK: repo workflows (${out})"
