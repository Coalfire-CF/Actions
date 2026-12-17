#!/usr/bin/env bash
#
# Tests .github/workflows/ci-ansible-lint.yml by running the run: blocks of its
# steps against the fixtures in tests/fixtures/ansible-lint. The test reads the
# blocks from the workflow file, so it tests the reusable's own commands, not a
# copy. Each case copies a fixture into a fresh git repo, the way a caller repo
# looks after checkout, and runs the block with bash -eo pipefail, the shell
# GitHub uses for shell: bash.
#
# The input checks need no tools and always run. The lint cases need yamllint
# and ansible-lint on PATH. Without them they are skipped, unless
# REQUIRE_TOOLS=1, which internal-ansible-lint-selftest.yml sets after it
# installs tests/fixtures/ansible-lint/requirements.txt. Reading the workflow
# needs PyYAML or yq.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WF="${REPO_ROOT}/.github/workflows/ci-ansible-lint.yml"
FIX="${REPO_ROOT}/tests/fixtures/ansible-lint"

fail() { echo "NOT OK: $1"; exit 1; }
ok() { echo "OK: $1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# step_field <step name> <field>: print a field of a lint job step.
step_field() {
  if python3 -c 'import yaml' >/dev/null 2>&1; then
    python3 - "$WF" "$1" "$2" <<'PY'
import sys, yaml
wf, name, field = sys.argv[1:4]
steps = yaml.safe_load(open(wf))["jobs"]["lint"]["steps"]
match = [s for s in steps if s.get("name") == name]
if len(match) != 1:
    sys.exit(f"expected one step named {name!r}, found {len(match)}")
print(match[0].get(field, ""), end="")
PY
  elif command -v yq >/dev/null 2>&1; then
    STEP="$1" FIELD="$2" yq eval \
      '.jobs.lint.steps[] | select(.name == strenv(STEP)) | .[strenv(FIELD)] // ""' "$WF"
  else
    fail "reading the workflow needs PyYAML (python3 -c 'import yaml') or yq"
  fi
}

# The reusable must have no soft-fail path.
grep -q 'continue-on-error' "$WF" && fail "ci-ansible-lint.yml must not use continue-on-error"
grep -qE '\|\|[[:space:]]*(true|:|exit[[:space:]]+0)([^[:alnum:]_-]|$)' "$WF" \
  && fail "ci-ansible-lint.yml must not mask an exit code (|| true, || :, || exit 0)"
grep -qE '^        shell: bash$' <<< "$(grep -A2 '^    defaults:' "$WF")" \
  || fail "lint job must set defaults.run.shell: bash (the shell this test emulates)"

for step in "Check inputs" "Run yamllint" "Run ansible-lint"; do
  f="${WORK}/$(echo "$step" | tr ' A-Z' '-a-z').sh"
  step_field "$step" run > "$f" || fail "could not read step '${step}'"
  [ -s "$f" ] || fail "step '${step}' has no run: block"
done
for step in "Run yamllint" "Run ansible-lint"; do
  wd="$(step_field "$step" working-directory)"
  # shellcheck disable=SC2016 # the literal workflow expression is expected
  [ "$wd" = '${{ inputs.working_directory }}' ] || fail "step '${step}' must run in inputs.working_directory, found '${wd}'"
done
# A step condition could skip a lint step and pass the job, so pin them.
for step in "Check inputs" "Run yamllint"; do
  cond="$(step_field "$step" if)"
  [ -z "$cond" ] || fail "step '${step}' must have no if:, found '${cond}'"
done
cond="$(step_field "Run ansible-lint" if)"
# shellcheck disable=SC2016 # the literal workflow expression is expected
want='${{ !cancelled() && steps.install.outcome == '"'success'"' }}'
[ "$cond" = "$want" ] || fail "step 'Run ansible-lint' must have if: ${want}, found '${cond}'"
CHECK_SH="${WORK}/check-inputs.sh"
YAMLLINT_SH="${WORK}/run-yamllint.sh"
ANSIBLE_LINT_SH="${WORK}/run-ansible-lint.sh"

# new_repo <name> [fixture]: a git repo holding a copy of the fixture, all
# files tracked, plus a caller requirements file at the root.
new_repo() {
  local repo="${WORK}/repos/$1"
  mkdir -p "$repo"
  [ -n "${2:-}" ] && cp -R "${FIX}/$2/." "$repo/"
  cp "${FIX}/requirements.txt" "${repo}/requirements.txt"
  git -C "$repo" init -q
  git -C "$repo" add -A
  echo "$repo"
}

# run_block <script> <dir> [VAR=value...]: run a step block, print its exit code.
run_block() {
  local script="$1" dir="$2"; shift 2
  (cd "$dir" && env "$@" bash --noprofile --norc -eo pipefail "$script") > "${WORK}/last.log" 2>&1
  echo $?
}

expect() { # <case> <got> <want>
  if [ "$2" != "$3" ]; then
    sed 's/^/    /' "${WORK}/last.log"
    fail "$1: exit $2, want $3"
  fi
  ok "$1: exit $2"
}

expect_nonzero() { # <case> <got>
  if [ "$2" -eq 0 ]; then
    sed 's/^/    /' "${WORK}/last.log"
    fail "$1: exit 0, want nonzero"
  fi
  ok "$1: exit $2 (nonzero)"
}

# --- Input checks (no tools needed) -----------------------------------------

repo="$(new_repo inputs good)"
expect "inputs: good fixture at the repo root" \
  "$(run_block "$CHECK_SH" "$repo" WORKING_DIRECTORY=. REQUIREMENTS_FILE=requirements.txt)" 0
expect_nonzero "inputs: missing working_directory" \
  "$(run_block "$CHECK_SH" "$repo" WORKING_DIRECTORY=no-such-dir REQUIREMENTS_FILE=requirements.txt)"
expect_nonzero "inputs: missing requirements_file" \
  "$(run_block "$CHECK_SH" "$repo" WORKING_DIRECTORY=. REQUIREMENTS_FILE=no-such-requirements.txt)"

# A directory whose only YAML file is untracked has nothing to lint.
mkdir -p "${repo}/empty"
echo "not yaml" > "${repo}/empty/notes.txt"
git -C "$repo" add empty/notes.txt
printf -- '---\nkey: value\n' > "${repo}/empty/untracked.yml"
expect_nonzero "inputs: directory with no tracked YAML" \
  "$(run_block "$CHECK_SH" "$repo" WORKING_DIRECTORY=empty REQUIREMENTS_FILE=requirements.txt)"
grep -q 'No tracked .yml or .yaml files' "${WORK}/last.log" \
  || fail "inputs: no-YAML case failed for the wrong reason"

repo="$(new_repo inputs-subdir subdir)"
expect "inputs: subdirectory working_directory" \
  "$(run_block "$CHECK_SH" "$repo" WORKING_DIRECTORY=ansible REQUIREMENTS_FILE=requirements.txt)" 0

# --- Lint cases (need the real tools) ----------------------------------------

if ! command -v yamllint >/dev/null 2>&1 || ! command -v ansible-lint >/dev/null 2>&1; then
  if [ "${REQUIRE_TOOLS:-0}" = "1" ]; then
    fail "REQUIRE_TOOLS=1 but yamllint or ansible-lint is not on PATH"
  fi
  echo "SKIP: yamllint or ansible-lint not on PATH; lint cases run in internal-ansible-lint-selftest.yml"
  echo "ALL TESTS PASSED"
  exit 0
fi
yamllint --version
ansible-lint --version 2>/dev/null | head -1

# lint <case> <fixture> <working_directory> <yamllint exit|nonzero> <ansible-lint exit|nonzero>
lint() {
  local repo dir got
  repo="$(new_repo "lint-$1" "$2")"
  dir="${repo}/$3"
  got="$(run_block "$YAMLLINT_SH" "$dir")"
  if [ "$4" = nonzero ]; then expect_nonzero "$1: yamllint" "$got"; else expect "$1: yamllint" "$got" "$4"; fi
  got="$(run_block "$ANSIBLE_LINT_SH" "$dir")"
  if [ "$5" = nonzero ]; then expect_nonzero "$1: ansible-lint" "$got"; else expect "$1: ansible-lint" "$got" "$5"; fi
}

lint good good . 0 0
# yamllint passes, so the ansible-lint failure (exit 2) is a rule finding.
lint bad-ansible bad-ansible . 0 2
# The only finding is a warn_list rule (jinja[spacing]). It fails only under
# ansible-lint --strict (exit 2).
lint warn-only warn-only . 0 2
lint bad-yaml bad-yaml . 1 nonzero
# A yamllint warning fails only under --strict (exit 2).
lint yaml-warning yaml-warning . 2 nonzero
# A broken config is a tool error, not a pass: yamllint crashes on the missing
# preset (exit 1) and ansible-lint rejects the profile (exit 3).
lint bad-config bad-config . 1 3

# The working directory has no config of its own.
#   yamllint reads the parent .yamllint (line-length 120).
#   ansible-lint reads the parent .ansible-lint (profile production).
#   ansible-lint's own yaml rule reads .yamllint only from the working
#   directory, so it does not apply the parent .yamllint.
# Both tools lint only the working directory, which leaves out
# outside/playbook.yml.
lint subdir subdir ansible 0 0
repo="${WORK}/repos/lint-subdir"
expect "subdir: control, ansible-lint from the parent reaches outside/" \
  "$(run_block "$ANSIBLE_LINT_SH" "$repo")" 2
grep -q 'outside/playbook.yml' "${WORK}/last.log" || fail "subdir control: expected a finding in outside/playbook.yml"
expect_nonzero "subdir: control, yamllint without the parent config" \
  "$(cd "${repo}/ansible" && yamllint --strict -d default . > "${WORK}/last.log" 2>&1; echo $?)"

# A broken parent .ansible-lint must change the outcome, so the parent config
# is really read.
cp "${repo}/.ansible-lint" "${WORK}/ansible-lint.keep"
printf -- '---\nprofile: no-such-profile\n' > "${repo}/.ansible-lint"
expect "subdir: control, broken parent .ansible-lint" \
  "$(run_block "$ANSIBLE_LINT_SH" "${repo}/ansible")" 3
cp "${WORK}/ansible-lint.keep" "${repo}/.ansible-lint"

# A parent .yamllint with line-length 60 fails the yamllint step but not the
# ansible-lint step, which matches the documented split.
cp "${repo}/.yamllint" "${WORK}/yamllint.keep"
sed 's/max: 120/max: 60/' "${WORK}/yamllint.keep" > "${repo}/.yamllint"
expect "subdir: control, parent .yamllint line-length 60, yamllint" \
  "$(run_block "$YAMLLINT_SH" "${repo}/ansible")" 1
expect "subdir: control, parent .yamllint line-length 60, ansible-lint" \
  "$(run_block "$ANSIBLE_LINT_SH" "${repo}/ansible")" 0
cp "${WORK}/yamllint.keep" "${repo}/.yamllint"

echo "ALL TESTS PASSED"
