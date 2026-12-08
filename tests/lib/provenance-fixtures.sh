#!/usr/bin/env bash
# Shared test helper (sourced, not run): writes provenance API fixtures for
# scripts/pr-commit-provenance.sh, derived from the synthetic fixtures in
# tests/fixtures/pr-commit-provenance/ but rebound to a test repo, PR, and head.
#
# provenance_fixtures <outdir> <repo> <pr> <head-sha>
#   <outdir>/prov-pull.json            Dependabot PR at <head-sha>
#   <outdir>/prov-compare.json         one Dependabot commit at <head-sha>
#   <outdir>/prov-activity.json        branch_creation by Dependabot at <head-sha>
#   <outdir>/prov-activity-human.json  a person pushed <head-sha>
#   <outdir>/prov-pull-app.json        same PR authored by ci-automerge-app[bot]
#   <outdir>/prov-activity-app.json    branch_creation by ci-automerge-app[bot]
#   <outdir>/prov-activity-gha.json    github-actions[bot] pushed <head-sha> after the App created the branch

_PROV_FX="$(cd "$(dirname "${BASH_SOURCE[0]}")/../fixtures/pr-commit-provenance" && pwd)"

provenance_fixtures() {
  local out="$1" repo="$2" pr="$3" head="$4"
  local prev="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" zero="0000000000000000000000000000000000000000"
  jq --arg repo "$repo" --argjson pr "$pr" --arg head "$head" \
    '.number = $pr | .head.sha = $head | .head.repo.full_name = $repo | .commits = 1' \
    "${_PROV_FX}/rebased-pull.json" > "${out}/prov-pull.json"
  jq --arg head "$head" '.total_commits = 1 | .commits = [.commits[0] | .sha = $head]' \
    "${_PROV_FX}/rebased-compare.json" > "${out}/prov-compare.json"
  # shellcheck disable=SC2016  # jq programs below
  jq --arg head "$head" --arg z "$zero" \
    '[.[-1] | .before = $z | .after = $head]' \
    "${_PROV_FX}/rebased-activity.json" > "${out}/prov-activity.json"
  jq --arg head "$head" --arg prev "$prev" --arg z "$zero" \
    '[(.[-1] | .activity_type = "push" | .before = $prev | .after = $head
        | .actor = {login: "octo-human", id: 1000001, type: "User"}),
      (.[-1] | .before = $z | .after = $prev)]' \
    "${_PROV_FX}/rebased-activity.json" > "${out}/prov-activity-human.json"
  jq '.user = {login: "ci-automerge-app[bot]", id: 1000002, type: "Bot"}' \
    "${out}/prov-pull.json" > "${out}/prov-pull-app.json"
  jq --arg head "$head" --arg z "$zero" \
    '[.[-1] | .before = $z | .after = $head]' \
    "${_PROV_FX}/bootstrap-refresh-push-activity.json" > "${out}/prov-activity-app.json"
  jq --arg head "$head" --arg prev "$prev" --arg z "$zero" \
    '[(.[0] | .before = $prev | .after = $head), (.[1] | .before = $z | .after = $prev)]' \
    "${_PROV_FX}/bootstrap-refresh-push-activity.json" > "${out}/prov-activity-gha.json"
}
