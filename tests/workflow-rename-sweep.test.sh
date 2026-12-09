#!/usr/bin/env bash
#
# Meta-test for scripts/workflow-rename-sweep.sh MODE=rewrite (offline). Builds
# a fake fleet checkout with bootstrap-named callers, a custom-named caller, a
# commented example and an unrelated workflow, then asserts the exact result.
# Also covers the same-name repin rule (REPIN_NAMES) used for rollbacks.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SWEEP="${REPO_ROOT}/scripts/workflow-rename-sweep.sh"

fail() { echo "NOT OK: $1"; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

OLD=d06776a5840b53ff374f80f3c45e84181425b6d6
PIN=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2
REPO="$WORK/repo"; WF="$REPO/.github/workflows"; mkdir -p "$WF"
git -C "$REPO" init -q

cat > "$WF/org-release.yml" <<EOF
name: Org Release
on:
  push:
jobs:
  create-release:
    uses: Coalfire-CF/Actions/.github/workflows/org-release.yml@${OLD} # v0.18.2
    secrets: inherit
EOF
cat > "$WF/org-dependabot-auto-merge.yml" <<EOF
name: Dependabot Auto-Merge
on:
  pull_request_target:
jobs:
  auto-merge:
    uses: Coalfire-CF/Actions/.github/workflows/org-dependabot-auto-merge.yml@${OLD} # v0.18.2
    with:
      actions_ref: ${OLD} # v0.18.2
    secrets: inherit
EOF
cat > "$WF/security.yml" <<EOF
name: Security
on:
  pull_request:
jobs:
  trivy:
    uses: Coalfire-CF/Actions/.github/workflows/org-trivy-pr.yml@${OLD}
  gitleaks:
    uses: Coalfire-CF/Actions/.github/workflows/org-gitleaks-pr.yml@v0.18.2 # tag pin
  # uses: Coalfire-CF/Actions/.github/workflows/org-opa.yml@${OLD}
EOF
# Historical names that map onto one new file: the second must not clobber the first.
cat > "$WF/org-gitleaks.yml" <<EOF
name: Gitleaks
on:
  pull_request:
jobs:
  gitleaks:
    uses: Coalfire-CF/Actions/.github/workflows/org-gitleaks-pr.yml@${OLD} # v0.18.2
EOF
cp "$WF/org-gitleaks.yml" "$WF/org-gitleaks-pr.yml"
cat > "$WF/unrelated.yml" <<'EOF'
name: Unrelated
on: push
jobs:
  x:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
EOF
cp "$WF/unrelated.yml" "$WORK/unrelated.orig"
git -C "$REPO" add -A && git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm init

run() { MODE=rewrite TARGET_DIR="$REPO" ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.0.0 bash "$SWEEP"; }
out="$(run 2>&1)" || fail "rewrite exited non-zero: $out"

# Bootstrap-named callers are renamed and retitled.
[ -f "$WF/release-please.yml" ] && [ ! -e "$WF/org-release.yml" ] || fail "org-release.yml not renamed: $(ls "$WF")"
[ -f "$WF/automation-dependabot-auto-merge.yml" ] || fail "auto-merge caller not renamed"
grep -qx 'name: "Release: Release Please"' "$WF/release-please.yml" || fail "release caller name not set"
grep -qF "workflows/release-please.yml@${PIN} # v1.0.0" "$WF/release-please.yml" || fail "release uses: not rewritten"
grep -qF "workflows/automation-dependabot-auto-merge.yml@${PIN} # v1.0.0" "$WF/automation-dependabot-auto-merge.yml" || fail "auto-merge uses: not rewritten"
grep -qF "actions_ref: ${PIN} # v1.0.0" "$WF/automation-dependabot-auto-merge.yml" || fail "actions_ref not repinned"
grep -q '^  auto-merge:$' "$WF/automation-dependabot-auto-merge.yml" || fail "caller job id changed"
echo "OK: bootstrap callers renamed, retitled, repinned; job id kept"

# Custom-named caller keeps its filename and name; every org-* ref rewritten.
[ -f "$WF/security.yml" ] || fail "custom caller was renamed"
grep -qx 'name: Security' "$WF/security.yml" || fail "custom caller name changed"
grep -qF "workflows/ci-security-trivy.yml@${PIN} # v1.0.0" "$WF/security.yml" || fail "unpinned-comment ref not rewritten"
grep -qF "workflows/ci-security-gitleaks.yml@${PIN} # v1.0.0" "$WF/security.yml" || fail "tag-pinned ref not rewritten"
grep -q 'tag pin' "$WF/security.yml" && fail "old trailing comment kept"
grep -qF "# uses: Coalfire-CF/Actions/.github/workflows/org-opa.yml@${OLD}" "$WF/security.yml" || fail "commented example was touched"
echo "OK: custom caller rewritten in place; commented example untouched"

cmp -s "$WF/unrelated.yml" "$WORK/unrelated.orig" || fail "unrelated workflow modified"
changed="$(grep -cE '^(renamed|rewrote) ' <<< "$out")"
[ "$changed" = "5" ] || fail "expected 5 changed files, got ${changed}: ${out}"
echo "OK: exactly 5 caller files changed, unrelated untouched"

# Two historical names for one new file: one renamed, the other kept and repinned.
[ -f "$WF/ci-security-gitleaks.yml" ] || fail "gitleaks caller not renamed"
n_gl=0; for g in org-gitleaks org-gitleaks-pr ci-security-gitleaks; do [ -f "$WF/$g.yml" ] && n_gl=$((n_gl + 1)); done
[ "$n_gl" = "2" ] || fail "expected 2 gitleaks callers after rename, got ${n_gl}: $(ls "$WF")"
grep -l "org-gitleaks-pr.yml@" "$WF"/*.yml >/dev/null 2>&1 && fail "a gitleaks caller still calls org-gitleaks-pr.yml"
grep -q "already exists" <<< "$out" || fail "collision was not reported"
echo "OK: colliding historical names keep one old filename, both repinned"

# Second run: nothing left to rewrite -> rc 3.
MODE=rewrite TARGET_DIR="$REPO" ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.0.0 bash "$SWEEP" >/dev/null 2>&1
[ $? -eq 3 ] || fail "second run should report nothing to rewrite (rc 3)"
echo "OK: idempotent (second run rc=3)"

# Auto-merge callers without actions_ref stay without it: the reusable loads
# scripts from its own commit (job.workflow_sha), so the input is deprecated.
for variant in bare with; do
  R2="$WORK/r2-$variant"; mkdir -p "$R2/.github/workflows"
  {
    echo "name: Dependabot Auto-Merge"
    echo "jobs:"
    echo "  auto-merge:"
    echo "    uses: Coalfire-CF/Actions/.github/workflows/org-dependabot-auto-merge.yml@${OLD} # v0.18.0"
    [ "$variant" = with ] && { echo "    with:"; echo "      auto_merge_method: squash"; }
    echo "    secrets: inherit"
  } > "$R2/.github/workflows/org-dependabot-auto-merge.yml"
  out2="$(MODE=rewrite TARGET_DIR="$R2" ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.0.0 bash "$SWEEP" 2>&1)" || fail "${variant}: rewrite failed: $out2"
  f2="$R2/.github/workflows/automation-dependabot-auto-merge.yml"
  grep -qF "automation-dependabot-auto-merge.yml@${PIN} # v1.0.0" "$f2" || fail "${variant}: uses: not repinned: $(cat "$f2")"
  grep -q 'actions_ref:' "$f2" && fail "${variant}: actions_ref was added: $(cat "$f2")"
  if [ "$variant" = with ]; then
    grep -qx "      auto_merge_method: squash" "$f2" || fail "with: existing input lost"
  else
    grep -q '^    with:' "$f2" && fail "bare: empty with: block added: $(cat "$f2")"
  fi
  echo "OK: actions_ref not added (${variant})"
done

# Same-name repin (rollback): REPIN_NAMES moves current-name callers to another
# release; other reusables and commented examples stay put.
R3="$WORK/r3"; mkdir -p "$R3/.github/workflows"
NEWPIN=b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3
cat > "$R3/.github/workflows/release-please.yml" <<EOF
name: "Release: Release Please"
jobs:
  create-release:
    uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@${NEWPIN} # v1.8.0
    secrets: inherit
  # uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@${NEWPIN} # v1.8.0
EOF
cat > "$R3/.github/workflows/ci-markdown.yml" <<EOF
name: "CI: Markdown"
jobs:
  md:
    uses: Coalfire-CF/Actions/.github/workflows/ci-markdown.yml@${NEWPIN} # v1.8.0
EOF
cp "$R3/.github/workflows/ci-markdown.yml" "$WORK/md.orig"
out3="$(MODE=rewrite REPIN_NAMES="release-please,automation-dependabot-auto-merge" TARGET_DIR="$R3" ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.7.4 bash "$SWEEP" 2>&1)" || fail "repin: rewrite failed: $out3"
f3="$R3/.github/workflows/release-please.yml"
[ -f "$f3" ] || fail "repin: caller renamed"
grep -qF "    uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@${PIN} # v1.7.4" "$f3" || fail "repin: uses: not repinned: $(cat "$f3")"
grep -qF "  # uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@${NEWPIN} # v1.8.0" "$f3" || fail "repin: commented example touched"
cmp -s "$R3/.github/workflows/ci-markdown.yml" "$WORK/md.orig" || fail "repin: unlisted reusable was repinned"
[ "$(grep -c '^rewrote ' <<< "$out3")" = "1" ] || fail "repin: expected 1 rewritten file: $out3"
echo "OK: same-name repin rewrites only listed reusables"

MODE=rewrite REPIN_NAMES="release-please" TARGET_DIR="$R3" ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.7.4 bash "$SWEEP" >/dev/null 2>&1 \
  || fail "repin: second run failed"
grep -qF "release-please.yml@${PIN} # v1.7.4" "$f3" || fail "repin: second run changed the pin"
echo "OK: repin second run keeps the target pin"

MODE=rewrite REPIN_NAMES="Release_Please" TARGET_DIR="$R3" ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.7.4 bash "$SWEEP" >/dev/null 2>&1 \
  && fail "repin: invalid REPIN_NAMES accepted"
echo "OK: invalid REPIN_NAMES refused"

# apply (dry run, stubbed clone): a repin defaults to its own branch name, and
# an explicit BRANCH still wins.
SBIN="$WORK/sbin"; mkdir -p "$SBIN"
cat > "$SBIN/gh" <<'MOCK'
#!/usr/bin/env bash
if [ "$1" = repo ] && [ "$2" = clone ]; then cp -R "$SRC_REPO" "$4" && exit 0; fi
echo "mock gh: unexpected call: $*" >&2; exit 1
MOCK
chmod +x "$SBIN/gh"
git -C "$R3" init -q && git -C "$R3" add -A && git -C "$R3" -c user.name=t -c user.email=t@t commit -qm init
printf 'mod\n' > "$WORK/repos.txt"
out4="$(PATH="$SBIN:$PATH" SRC_REPO="$R3" MODE=apply REPIN_NAMES=release-please REPOS_FILE="$WORK/repos.txt" WORKDIR="$WORK/wd" \
  ACTIONS_PIN="$NEWPIN" ACTIONS_TAG=v1.8.0 bash "$SWEEP" 2>&1)" || fail "repin apply dry-run failed: $out4"
grep -qF "PLAN mod (branch chore/actions-repin-v1.8.0)" <<< "$out4" || fail "repin branch default: $out4"
out5="$(PATH="$SBIN:$PATH" SRC_REPO="$R3" MODE=apply REPIN_NAMES=release-please REPOS_FILE="$WORK/repos.txt" WORKDIR="$WORK/wd" \
  BRANCH=ops/rollback ACTIONS_PIN="$NEWPIN" ACTIONS_TAG=v1.8.0 bash "$SWEEP" 2>&1)" || fail "repin apply with BRANCH failed: $out5"
grep -qF "PLAN mod (branch ops/rollback)" <<< "$out5" || fail "explicit BRANCH ignored: $out5"
echo "OK: repin apply uses chore/actions-repin-<tag> unless BRANCH is set"
# A repo already at the target pin is skipped, not planned.
out6="$(PATH="$SBIN:$PATH" SRC_REPO="$R3" MODE=apply REPIN_NAMES=release-please REPOS_FILE="$WORK/repos.txt" WORKDIR="$WORK/wd" \
  ACTIONS_PIN="$PIN" ACTIONS_TAG=v1.7.4 bash "$SWEEP" 2>&1)" || fail "repin at-pin apply failed: $out6"
grep -qF "SKIP mod (already at v1.7.4)" <<< "$out6" || fail "already-at-pin repo not skipped: $out6"
grep -q "PLAN mod" <<< "$out6" && fail "already-at-pin repo was planned: $out6"
echo "OK: repin skips a repo already at the target pin"

# Without REPIN_NAMES, current-name callers do not match (rc 3).
MODE=rewrite TARGET_DIR="$R3" ACTIONS_PIN="$NEWPIN" ACTIONS_TAG=v1.8.0 bash "$SWEEP" >/dev/null 2>&1
[ $? -eq 3 ] || fail "no REPIN_NAMES: current-name callers should not match"
echo "OK: current names ignored without REPIN_NAMES"

# Guard: a bad pin is refused.
MODE=rewrite TARGET_DIR="$REPO" ACTIONS_PIN=main ACTIONS_TAG=v1.0.0 bash "$SWEEP" >/dev/null 2>&1 && fail "non-SHA pin accepted"
echo "OK: non-SHA pin refused"
echo "ALL TESTS PASSED"
