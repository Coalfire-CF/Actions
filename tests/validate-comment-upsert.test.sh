#!/usr/bin/env bash
#
# Meta-test for the "Upsert PR comment" step in .github/workflows/ci-terraform-validate.yml.
#
# The comment logic lives INLINE in the workflow's github-script body, so this test EXTRACTS it
# from the YAML (it can never drift from what ships) and runs it under node with a stubbed
# github/context/core, then checks which API calls it made.
#
# Invariants:
#   1. pr_comment=always, pass, no earlier comment -> creates one comment, marked per directory.
#   2. An earlier comment for the SAME directory is updated in place, never duplicated.
#   3. A comment for a DIFFERENT directory is not touched (matrix callers get one per directory).
#   4. pr_comment=failure, pass, no earlier comment -> no API write at all (the noise fix).
#   5. pr_comment=failure, pass, earlier comment -> updated to "passed" (no stale failure left).
#   6. pr_comment=failure, fail -> creates a FAILED comment.
#   7. init failed (validate skipped, no output file) -> FAILED with the init-failed text, no crash.
#   8. An invalid pr_comment value fails the step and writes nothing.
#   9. Existing comments are read with github.paginate (a PR with >100 comments still dedupes).
#  10. Output over 60000 chars is truncated so the body stays under GitHub's 65536 cap.
#  11. Duplicate comments for one directory (a create/create race) collapse to the oldest; the
#      rest are deleted.
#  12. pr_comment=never writes nothing, even if the step-level if: were bypassed.
#  13. Any write error (403 on a fork or Dependabot read-only token, 500, and so on) warns instead of failing.
#  14. Output containing ``` gets a longer fence, so it cannot close the code block early.
#  15. A comment-read error warns instead of failing a passing validate.
#  16. "./dir", "dir/" and "dir" share one marker; "./" maps to the "." marker.
#  17. A 404 on a duplicate delete is ignored; other delete errors warn and the loop continues.
#  18. validate has no continue-on-error; the upsert step skips cancelled runs.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WF="${REPO_ROOT}/.github/workflows/ci-terraform-validate.yml"

fail() { echo "NOT OK: $1"; exit 1; }
[ -f "$WF" ] || fail "workflow not found at $WF"
command -v node >/dev/null || fail "node is required"
command -v ruby >/dev/null || fail "ruby is required (YAML extraction)"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

SCRIPT="$WORK/upsert.js"
ruby -ryaml -e '
  d = YAML.load_file(ARGV[0])
  step = d.fetch("jobs").fetch("verify").fetch("steps").find { |s| s["name"] == "Upsert PR comment" }
  abort "upsert step not found" unless step
  print step.fetch("with").fetch("script")
' "$WF" > "$SCRIPT" || fail "could not extract upsert step"
[ -s "$SCRIPT" ] || fail "extracted upsert script is empty"

HARNESS="$WORK/harness.js"
cat > "$HARNESS" <<'JS'
// Runs the extracted github-script body with stubs and prints a JSON record of what it did.
const fs = require('fs');
const body = fs.readFileSync(process.argv[2], 'utf8');
const existing = JSON.parse(process.env.EXISTING || '[]');
const calls = { create: [], update: [], del: [], paginate: 0, paginateOk: false, listDirect: 0, failed: null, warned: null };
const writeErr = process.env.WRITE_STATUS ? Object.assign(new Error('denied'), { status: Number(process.env.WRITE_STATUS) }) : null;
const github = {
  rest: { issues: {
    listComments: async () => { calls.listDirect++; return { data: existing }; },
    createComment: async (a) => { if (writeErr) throw writeErr; calls.create.push(a.body); },
    updateComment: async (a) => { if (writeErr) throw writeErr; calls.update.push({ id: a.comment_id, body: a.body }); },
    deleteComment: async (a) => { calls.del.push(a.comment_id); if (process.env.DEL_STATUS) throw Object.assign(new Error('delete failed'), { status: Number(process.env.DEL_STATUS) }); },
  } },
  paginate: async (fn, args) => {
    calls.paginate++;
    if (process.env.READ_STATUS) throw Object.assign(new Error('read denied'), { status: Number(process.env.READ_STATUS) });
    calls.paginateOk = fn === github.rest.issues.listComments && args.issue_number === 7 && args.repo === 'demo';
    return existing;
  },
};
const context = {
  repo: { owner: 'Coalfire-CF', repo: 'demo' }, issue: { number: 7 },
  serverUrl: 'https://github.com', runId: 42,
};
const core = { setFailed: (m) => { calls.failed = m; }, warning: (m) => { calls.warned = m; } };
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
new AsyncFunction('require', 'github', 'context', 'core', body)(require, github, context, core)
  .then(() => console.log(JSON.stringify(calls)))
  .catch((e) => { console.log(JSON.stringify({ crash: String(e) })); process.exit(3); });
JS

# run <mode> <outcome> <output-or-NONE> <existing-json> ; sets OUT (JSON record) and RC
run() {
  local mode="$1" outcome="$2" output="$3" existing="$4" status="${5:-}" dir="${6:-hub}" readstatus="${7:-}" delstatus="${8:-}"
  local ws="$WORK/ws.$RANDOM"; mkdir -p "$ws"
  [ "$output" = "NONE" ] || printf '%s' "$output" > "$ws/validate_output.txt"
  OUT="$(GITHUB_WORKSPACE="$ws" WORKDIR="$dir" PR_COMMENT="$mode" VALIDATE_OUTCOME="$outcome" \
    EXISTING="$existing" WRITE_STATUS="$status" READ_STATUS="$readstatus" DEL_STATUS="$delstatus" node "$HARNESS" "$SCRIPT" 2>&1)"
  RC=$?
}
q() { node -e 'const r=JSON.parse(process.argv[1]); console.log(eval(process.argv[2]))' "$OUT" "$1"; }

MARK='<!-- org-terraform-validate:hub -->'
OLD_SAME="[{\"id\":11,\"body\":\"${MARK}\\\\nTerraform validate FAILED for hub\"}]"
OLD_OTHER='[{"id":12,"body":"<!-- org-terraform-validate:dns -->\nTerraform validate passed for dns"}]'

echo "== 1. always + pass + none -> create one marked comment =="
run always success "Success! The configuration is valid." '[]'
[ "$RC" -eq 0 ] || fail "1: crashed: $OUT"
[ "$(q 'r.create.length')" = "1" ] || fail "1: expected 1 create, got $OUT"
[ "$(q 'r.update.length')" = "0" ] || fail "1: expected 0 updates"
[ "$(q "r.create[0].startsWith('$MARK')")" = "true" ] || fail "1: body must start with the per-dir marker"
[ "$(q "r.create[0].includes('passed') && r.create[0].includes('Success!')")" = "true" ] || fail "1: body must say passed and carry the output"

echo "== 2. earlier comment for same dir -> update in place =="
run always success "ok" "$OLD_SAME"
[ "$(q 'r.create.length')" = "0" ] || fail "2: must not create a duplicate: $OUT"
[ "$(q 'r.update.length + ":" + r.update[0].id')" = "1:11" ] || fail "2: must update comment 11: $OUT"

echo "== 3. comment for a different dir is left alone =="
run always success "ok" "$OLD_OTHER"
[ "$(q 'r.create.length + ":" + r.update.length')" = "1:0" ] || fail "3: must create its own comment and not touch dns's: $OUT"

echo "== 4. failure + pass + none -> silent =="
run failure success "ok" '[]'
[ "$(q 'r.create.length + r.update.length')" = "0" ] || fail "4: must not write on a pass in failure mode: $OUT"

echo "== 5. failure + pass + earlier comment -> corrected to passed =="
run failure success "ok" "$OLD_SAME"
[ "$(q 'r.update.length')" = "1" ] || fail "5: must update the stale failure comment: $OUT"
[ "$(q "r.update[0].body.includes('passed') && !r.update[0].body.includes('FAILED')")" = "true" ] || fail "5: updated body must say passed"

echo "== 6. failure + fail -> FAILED comment =="
run failure failure "Error: Unsupported argument" '[]'
[ "$(q 'r.create.length')" = "1" ] || fail "6: must create a comment on failure: $OUT"
[ "$(q "r.create[0].includes('FAILED') && r.create[0].includes('Unsupported argument')")" = "true" ] || fail "6: body must say FAILED with the error"

echo "== 7. init failed (skipped, no output file) -> FAILED, no crash =="
run always skipped NONE '[]'
[ "$RC" -eq 0 ] || fail "7: crashed without an output file: $OUT"
[ "$(q "r.create[0].includes('FAILED') && r.create[0].includes('did not run')")" = "true" ] || fail "7: must report FAILED + init failure: $OUT"

echo "== 8. invalid mode -> setFailed, no writes =="
run sometimes failure "x" '[]'
[ "$(q 'r.failed !== null && r.create.length + r.update.length === 0')" = "true" ] || fail "8: invalid mode must fail without writing: $OUT"

echo "== 9. comments read via paginate, not a single page =="
run always success "ok" '[]'
[ "$(q 'r.paginate + ":" + r.listDirect + ":" + r.paginateOk')" = "1:0:true" ] || fail "9: must paginate listComments for this PR: $OUT"

echo "== 10. huge output truncated under the comment cap =="
BIG="$(head -c 70000 /dev/zero | tr '\0' 'x')"
run always failure "$BIG" '[]'
[ "$(q 'r.create[0].length < 65536')" = "true" ] || fail "10: body must stay under 65536 chars"
[ "$(q "r.create[0].includes('truncated')")" = "true" ] || fail "10: truncation must be flagged"

echo "== 11. duplicate comments collapse to the oldest =="
DUPES="[{\"id\":30,\"body\":\"${MARK}\\\\nx\"},{\"id\":21,\"body\":\"${MARK}\\\\ny\"},{\"id\":25,\"body\":\"${MARK}\\\\nz\"}]"
run always success "ok" "$DUPES"
[ "$(q 'r.update.length + ":" + r.update[0].id + ":" + r.create.length')" = "1:21:0" ] || fail "11: must update the oldest (21): $OUT"
[ "$(q 'JSON.stringify(r.del.sort())')" = "[25,30]" ] || fail "11: must delete the duplicates 25 and 30: $OUT"

echo "== 12. never -> no writes =="
run never failure "Error: x" "$OLD_SAME"
[ "$(q 'r.create.length + r.update.length + r.del.length + ":" + r.paginate')" = "0:0" ] || fail "12: never must not read or write: $OUT"

echo "== 13. 403 warns, other errors still fail =="
run always failure "Error: x" '[]' 403
[ "$RC" -eq 0 ] || fail "13: a 403 must not fail the step: $OUT"
[ "$(q 'r.warned !== null')" = "true" ] || fail "13: a 403 must warn: $OUT"
run always failure "Error: x" '[]' 500
[ "$RC" -eq 0 ] || fail "13: a 500 on the write must not fail the job: $OUT"
[ "$(q 'r.warned !== null')" = "true" ] || fail "13: a 500 on the write must warn: $OUT"

echo "== 14. backticks in output get a longer fence =="
run always failure "$(printf 'before\n```\nafter')" '[]'
[ "$(q "r.create[0].includes('\\n\u0060\u0060\u0060\u0060\\n') && r.create[0].trimEnd().endsWith('\u0060\u0060\u0060\u0060')")" = "true" ] || fail "14: fence must be 4 backticks: $OUT"

echo "== 15. a 403 on the comment read warns and passes; other read errors still fail =="
run always success "ok" '[]' "" hub 403
[ "$RC" -eq 0 ] || fail "15: a 403 on the read must not fail a passing validate: $OUT"
[ "$(q 'r.warned !== null && r.create.length + r.update.length === 0')" = "true" ] || fail "15: a 403 on the read must warn and write nothing: $OUT"
run always success "ok" '[]' "" hub 500
[ "$RC" -eq 0 ] || fail "15: a 500 on the read must not fail a passing validate: $OUT"
[ "$(q 'r.warned !== null')" = "true" ] || fail "15: a 500 on the read must warn: $OUT"

echo "== 16. ./dir, dir/ and dir share one marker =="
OLD_HUB='[{"id":40,"body":"<!-- org-terraform-validate:network -->\nTerraform validate passed for network"}]'
run always success "ok" "$OLD_HUB" "" "./network"
[ "$(q 'r.update.length + ":" + r.update[0].id + ":" + r.create.length')" = "1:40:0" ] || fail "16: ./network must update network's comment: $OUT"
run always success "ok" "$OLD_HUB" "" "network/"
[ "$(q 'r.update.length + ":" + r.update[0].id + ":" + r.create.length')" = "1:40:0" ] || fail "16: network/ must update network's comment: $OUT"
run always success "ok" '[]' "" "./"
[ "$(q "r.create[0].startsWith('<!-- org-terraform-validate:. -->')")" = "true" ] || fail "16: ./ must map to the '.' marker: $OUT"

echo "== 17. a 404 on a duplicate delete is ignored; other delete errors only warn =="
DUPES2="[{\"id\":30,\"body\":\"${MARK}\\\\nx\"},{\"id\":21,\"body\":\"${MARK}\\\\ny\"}]"
run always success "ok" "$DUPES2" "" hub "" 404
[ "$RC" -eq 0 ] || fail "17: a 404 on delete must not fail the job: $OUT"
[ "$(q 'r.warned === null && r.update.length === 1')" = "true" ] || fail "17: a 404 on delete must be silent after the update: $OUT"
run always success "ok" "$DUPES2" "" hub "" 500
[ "$RC" -eq 0 ] || fail "17: a 500 on delete must not fail the job: $OUT"
[ "$(q 'r.warned !== null && r.update.length === 1')" = "true" ] || fail "17: a 500 on delete must warn: $OUT"
run always success "ok" "$DUPES" "" hub "" 500
[ "$(q 'r.del.length + ":" + r.update.length')" = "2:1" ] || fail "17: a failed delete must not stop the later deletes: $OUT"

echo "== 18. job-level settings: validate has no continue-on-error; upsert if: skips cancelled runs =="
WF="$WF" ruby -ryaml -e '
  steps = YAML.load_file(ENV["WF"]).fetch("jobs").fetch("verify").fetch("steps")
  v = steps.find { |s| s["id"] == "validate" } or abort "no validate step"
  u = steps.find { |s| s["name"] == "Upsert PR comment" } or abort "no upsert step"
  abort "validate has continue-on-error" if v.key?("continue-on-error")
  abort "upsert if: must start with !cancelled()" unless u["if"].to_s.start_with?("!cancelled()")
' || fail "18: job-level settings changed (validate must fail the job; upsert must skip cancelled runs)"

echo "OK: validate comment upsert (18 invariants)"
