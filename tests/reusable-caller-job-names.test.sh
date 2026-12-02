#!/usr/bin/env bash
#
# Freezes the check names that org rulesets require from bootstrap callers.
# GitHub names a reusable-workflow check "<caller job name or id> / <reusable
# job name>". Ruleset org-markdown-required requires
# "check-markdown / Lint Markdown files", so:
#   - template jobs that call an org reusable set no job name: (the id is used)
#   - the markdown caller job id stays check-markdown
#   - the reusable ci-markdown.yml lint job stays named "Lint Markdown files"
# The first rule is checked by running scripts/workflow-naming-check.sh on the
# rendered templates, so templates and this repo's workflows share one rule.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECK="${REPO_ROOT}/scripts/workflow-naming-check.sh"
TEMPLATES="${REPO_ROOT}/templates/bootstrap"

fail() { echo "NOT OK: $1"; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# 1. Render each template directory and run the naming check on it. Only the
#    org-caller rule is asserted here; other naming rules for templates are
#    out of scope for this test.
callers=0
for dir in "$TEMPLATES"/*/; do
  set_name="$(basename "$dir")"
  out_dir="${WORK}/${set_name}"
  mkdir -p "$out_dir"
  for t in "$dir".github/workflows/*.tmpl; do
    [ -f "$t" ] || continue
    sed -e 's/__ACTIONS_SHA__/0000000000000000000000000000000000000000/g' \
        -e 's/__ACTIONS_VERSION__/v0.0.0/g' "$t" > "${out_dir}/$(basename "${t%.tmpl}")"
    n="$(grep -cE '^    uses: *Coalfire-CF/Actions/\.github/workflows/' "$t")"
    callers=$((callers + n))
  done
  ls "$out_dir"/*.yml >/dev/null 2>&1 || continue
  out="$(bash "$CHECK" "$out_dir" 2>&1)"
  if grep -q 'calls an org reusable and must not set a name' <<< "$out"; then
    fail "templates/bootstrap/${set_name}: $(grep 'must not set a name' <<< "$out")"
  fi
  # Self-proof: insert a job name before every org caller in a copy. The check
  # must flag each one, so a caller the parser cannot see fails here.
  set_callers="$(cat "$out_dir"/*.yml | grep -cE '^    uses: *Coalfire-CF/Actions/\.github/workflows/')"
  if [ "$set_callers" -gt 0 ]; then
    named_dir="${WORK}/named-${set_name}"; mkdir -p "$named_dir"
    for y in "$out_dir"/*.yml; do
      awk '/^    uses: *Coalfire-CF\/Actions\/\.github\/workflows\// { print "    name: Injected name" } { print }' \
        "$y" > "${named_dir}/$(basename "$y")"
    done
    flagged="$(bash "$CHECK" "$named_dir" 2>&1 | grep -c 'calls an org reusable and must not set a name')"
    [ "$flagged" -eq "$set_callers" ] \
      || fail "templates/bootstrap/${set_name}: check flagged ${flagged} of ${set_callers} injected caller names"
  fi
  echo "OK: templates/bootstrap/${set_name} org callers set no job name (${set_callers} proven visible)"
done
# Non-vacuous: the bootstrap bundle has 9 org callers today.
[ "$callers" -ge 9 ] || fail "found ${callers} org reusable callers in templates, expected at least 9"
echo "OK: ${callers} org reusable callers checked"

# 2. Markdown caller job id.
md_tmpl="${TEMPLATES}/common/.github/workflows/ci-markdown.yml.tmpl"
[ -f "$md_tmpl" ] || fail "missing ${md_tmpl#"$REPO_ROOT"/}"
grep -qE '^  check-markdown:$' "$md_tmpl" || fail "markdown caller job id is not 'check-markdown'"
echo "OK: markdown caller job id is check-markdown"

# 3. Reusable lint job name.
reusable="${REPO_ROOT}/.github/workflows/ci-markdown.yml"
lint_name="$(awk '/^  lint-markdown:$/ { f = 1; next } f && /^  [a-z]/ { f = 0 } f && /^    name:/ { sub(/^    name:[[:space:]]*/, ""); print; exit }' "$reusable")"
[ "$lint_name" = "Lint Markdown files" ] \
  || fail "reusable ci-markdown.yml lint-markdown job name is '${lint_name}', expected 'Lint Markdown files'"
echo "OK: reusable lint job is named 'Lint Markdown files'"

echo "ALL TESTS PASSED"
