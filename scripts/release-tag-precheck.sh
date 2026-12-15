#!/usr/bin/env bash
#
# release-tag-precheck.sh — detect a pre-existing GitHub release/tag before
# release-please publishes, so a hand-cut tag cannot 422 and silently skip the
# clean tarball, cosign bundles, and Trivy/Gitleaks jobs (release-please.yml).
#
# release-please applies `autorelease: tagged` BEFORE it errors on
# already_exists, which wedges that version permanently. This script runs first,
# never calls release-please, and emits skip/collision/supply-chain outputs so
# the workflow can fail loudly, keep labels retryable when no GitHub release
# exists, and still attach signed artifacts when a colliding release points at
# the same commit as this run. A release/tag at a different commit is fail-closed:
# no cosign/scans, so attestations cannot mix two trees.
#
# Manifest repos: the intended tags are those of the packages whose manifest
# version changed in HEAD_SHA (compared with its first parent), built the way
# release-please builds them (component, tag-separator, include-v-in-tag,
# include-component-in-tag). A merged component release PR is checked against
# its own component tag, not the root tag.
#
# Inputs (environment):
#   REPO              required — owner/name
#   HEAD_SHA          required — commit this run would tag (github.sha)
#   MANIFEST_PATH     default .release-please-manifest.json
#   CONFIG_PATH       default release-please-config.json
#   APPLY_LABELS      "true" to mutate autorelease labels (default false)
#   RETRY_MAX         transient-read attempts (default 3)
#   GITHUB_OUTPUT     if set, write workflow outputs
#
# Stdout: one verdict line
#   CLEAR [tag=<tag>]
#   NO_PUBLISH tag=<tag>
#   COLLISION tag=<tag> tag_sha=<sha> head_sha=<sha> release_exists=<bool>
#   UNSTICK tag=<tag> pr=<n>
#   RESUME tag=<tag>
#   ALREADY_RELEASED tag=<tag>   (component tag and Release already at HEAD)
#
# Exit 0 always (the workflow owns job failure from `collision=true`).
set -euo pipefail

# shellcheck source=scripts/retry-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/retry-lib.sh"

REPO="${REPO:?REPO required (owner/name)}"
HEAD_SHA="${HEAD_SHA:?HEAD_SHA required}"
MANIFEST_PATH="${MANIFEST_PATH:-.release-please-manifest.json}"
CONFIG_PATH="${CONFIG_PATH:-release-please-config.json}"
APPLY_LABELS="${APPLY_LABELS:-false}"
RETRY_MAX="${RETRY_MAX:-3}"

TAB=$'\t'

log() { echo "[release-tag-precheck] $*" >&2; }

# shellcheck disable=SC2317,SC2329
_gh_once() {
  local o err rc=0
  err="$(mktemp)"
  o="$(gh "$@" 2>"$err")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f "$err"
    printf '%s' "$o"
    return 0
  fi
  if grep -qiE 'HTTP (429|5[0-9][0-9])|rate limit|timeout|timed out|temporar|connection reset|connection refused|no such host|i/o timeout|EOF' "$err"; then
    rm -f "$err"; return "$RETRY_TRANSIENT_RC"
  fi
  rm -f "$err"; return "$rc"
}
gh_read() { with_retry "$RETRY_MAX" 2 20 -- _gh_once "$@"; }

# Read decoded file content at a ref; empty if missing.
read_file_at() {
  gh_read api "repos/${REPO}/contents/${1}?ref=${2}" --jq '.content' 2>/dev/null | base64 -d 2>/dev/null || true
}

# Print compact JSON if the input is a JSON object; print nothing otherwise
# (missing, malformed, or not an object).
json_object() {
  printf '%s' "$1" | jq -c 'if type == "object" then . else empty end' 2>/dev/null || true
}

write_output() {
  local k="$1" v="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$k" "$v" >> "$GITHUB_OUTPUT"
  fi
}

# Peel annotated tags to the commit SHA; pass through commit tags.
peel_tag_sha() {
  local ref_json="$1" obj_type obj_sha peeled
  obj_type="$(printf '%s' "$ref_json" | jq -r '.object.type // empty' 2>/dev/null || true)"
  obj_sha="$(printf '%s' "$ref_json" | jq -r '.object.sha // empty' 2>/dev/null || true)"
  if [ "$obj_type" = "tag" ] && [ -n "$obj_sha" ]; then
    peeled="$(gh_read api "repos/${REPO}/git/tags/${obj_sha}" --jq '.object.sha' 2>/dev/null || true)"
    if [ -n "$peeled" ]; then
      printf '%s' "$peeled"
      return 0
    fi
  fi
  printf '%s' "$obj_sha"
}

# jq definition shared by the tag helpers. tagfor($cfg; $path; $version) builds
# the tag release-please creates for one package:
#   [component + separator] + [v] + version
# component: packages[path].component, else packages[path]["package-name"].
# include-component-in-tag, tag-separator, include-v-in-tag: package value,
# else top-level value, else true / "-" / true.
# shellcheck disable=SC2016
JQ_TAGFOR='
def tagfor($cfg0; $p; $v):
  (if ($cfg0 | type) == "object" then $cfg0 else {} end) as $cfg
  | (($cfg.packages // {})
      | if type == "object" then (.[$p] // {}) else {} end
      | if type == "object" then . else {} end) as $pkg
  | ([$pkg.component, $pkg["package-name"]]
      | map(select(type == "string" and . != "")) | .[0] // "") as $comp
  | (if ($pkg | has("include-component-in-tag")) then $pkg["include-component-in-tag"]
     elif ($cfg | has("include-component-in-tag")) then $cfg["include-component-in-tag"]
     else true end) as $inc
  | (if ($pkg | has("tag-separator")) then $pkg["tag-separator"]
     elif ($cfg | has("tag-separator")) then $cfg["tag-separator"]
     else "-" end | if type == "string" then . else "-" end) as $sep
  | (if ($pkg | has("include-v-in-tag")) then $pkg["include-v-in-tag"]
     elif ($cfg | has("include-v-in-tag")) then $cfg["include-v-in-tag"]
     else true end) as $incv
  | ($v | tostring | ltrimstr("v")) as $ver
  | (if $comp != "" and $inc != false then $comp + $sep else "" end)
    + (if $incv == false then "" else "v" end)
    + $ver;
'

# tag_for_package <path> <version> — uses the global $config.
tag_for_package() {
  jq -rn --argjson cfg "$config" --arg p "$1" --arg v "$2" "${JQ_TAGFOR}"' tagfor($cfg; $p; $v)' 2>/dev/null || true
}

# Manifest keys in manifest order, one per line.
manifest_keys() {
  [ -n "$manifest" ] || return 0
  printf '%s' "$manifest" | jq -r 'keys_unsorted[]' 2>/dev/null || true
}

manifest_version() {
  [ -n "$manifest" ] || return 0
  printf '%s' "$manifest" | jq -r --arg k "$1" '.[$k] // empty | tostring' 2>/dev/null || true
}

# Keys whose value differs from the parent manifest, or are new; manifest order.
changed_keys() {
  jq -rn --argjson h "$manifest" --argjson p "$parent_manifest" '
    $h | to_entries[] | .key as $k | .value as $v
    | select(($p | has($k) | not) or ($p[$k] != $v)) | $k
  ' 2>/dev/null || true
}

SEMVER_RE='([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?(\+[0-9A-Za-z.]+)?)'

# release-please titles: "release 1.2.3" (no component in the tag) or
# "release <component> 1.2.3". The second form counts only when <component> is
# a configured component or package-name, so "chore: release notes 4.4.0" and
# a bare "chore: release notes" are not releases.
RELEASE_TITLE_RE='^chore(\([^)]+\))?(!)?:[[:space:]]+release[[:space:]]+v?[0-9]+\.[0-9]+\.[0-9]+'
COMPONENT_TITLE_RE='^chore(\([^)]+\))?(!)?:[[:space:]]+release[[:space:]]+([^[:space:]]+)[[:space:]]+v?[0-9]+\.[0-9]+\.[0-9]+'

# Package path whose component or package-name is <name>; empty if none.
path_for_component() {
  # shellcheck disable=SC2016
  jq -rn --argjson cfg "$config" --arg c "$1" '
    ($cfg.packages // {}) | if type == "object" then . else {} end
    | [to_entries[] | select((.value | type) == "object")
       | select(.value.component == $c or .value["package-name"] == $c) | .key]
    | .[0] // empty
  ' 2>/dev/null || true
}

# True when packages[<path>] is an object in the config.
has_package_config() {
  jq -en --argjson cfg "$config" --arg p "$1" \
    '($cfg.packages // {}) | type == "object" and ((.[$p] // null) | type) == "object"' >/dev/null 2>&1
}

is_release_title() {
  local comp
  grep -qiE "$RELEASE_TITLE_RE" <<<"$1" && return 0
  comp="$(sed -nE "s/${COMPONENT_TITLE_RE}.*/\\3/p" <<<"$1" | head -n1)"
  [ -n "$comp" ] && [ -n "$(path_for_component "$comp")" ]
}

# Resolve a release title to "<path><TAB><version>"; print nothing when the
# title names no version, or a component that is not in the config, or does not
# identify exactly one package.
package_from_title() {
  local title="$1" ver comp path=""
  ver="$(printf '%s' "$title" | sed -nE "s/.*release[[:space:]]+v?${SEMVER_RE}([[:space:]].*)?$/\\1/p" | head -n1)"
  if [ -n "$ver" ]; then
    # No component: the sole manifest key, else the one package whose tag
    # carries no component prefix.
    if [ "$key_count" -eq 1 ]; then
      path="$(manifest_keys | head -n1)"
    elif [ "$key_count" -gt 1 ]; then
      # shellcheck disable=SC2016
      path="$(jq -rn --argjson cfg "$config" --argjson m "$manifest" "${JQ_TAGFOR}"'
        [$m | keys_unsorted[]
         | select((($cfg.packages // {}) | type == "object") and ((($cfg.packages[.]) // null) | type) == "object")
         | select(tagfor($cfg; .; "0.0.0") as $t | $t == "v0.0.0" or $t == "0.0.0")]
        | if length == 1 then .[0] else empty end
      ' 2>/dev/null || true)"
    else
      path="."
    fi
  else
    comp="$(printf '%s' "$title" | sed -nE "s/.*release[[:space:]]+([^[:space:]]+)[[:space:]]+v?${SEMVER_RE}([[:space:]].*)?$/\\1/p" | head -n1)"
    ver="$(printf '%s' "$title" | sed -nE "s/.*release[[:space:]]+([^[:space:]]+)[[:space:]]+v?${SEMVER_RE}([[:space:]].*)?$/\\2/p" | head -n1)"
    [ -n "$comp" ] && [ -n "$ver" ] || return 0
    path="$(path_for_component "$comp")"
  fi
  [ -n "$path" ] || return 0
  printf '%s\t%s\n' "$path" "$ver"
}

apply_labels() {
  local pr="$1" add="$2" remove="$3"
  [ "$APPLY_LABELS" = "true" ] || return 0
  [ -n "$pr" ] || return 0
  if [ -n "$add" ]; then
    printf '{"labels":["%s"]}' "$add" | gh api -X POST "repos/${REPO}/issues/${pr}/labels" --input - >/dev/null 2>&1 \
      || log "failed to add label '${add}' on #${pr} (non-fatal)"
  fi
  if [ -n "$remove" ]; then
    # Label names contain ":" and a space — percent-encode.
    local enc
    enc="$(printf '%s' "$remove" | sed 's/ /%20/g; s/:/%3A/g')"
    gh api -X DELETE "repos/${REPO}/issues/${pr}/labels/${enc}" >/dev/null 2>&1 || log "failed to remove label '${remove}' on #${pr} (non-fatal)"
  fi
}

emit() {
  local verdict="$1"
  shift
  printf '%s' "$verdict"
  if [ "$#" -gt 0 ]; then printf ' %s' "$@"; fi
  printf '\n'
}

# Look up one tag. Sets p_exists, p_release, p_sha, p_draft.
probe_tag() {
  local t="$1" ref_json drafts draft_tags
  p_exists=false
  p_release=false
  p_sha=""
  p_draft=false
  if ref_json="$(gh_read api "repos/${REPO}/git/ref/tags/${t}" 2>/dev/null)"; then
    p_exists=true
    p_sha="$(peel_tag_sha "$ref_json")"
  fi
  if gh_read api "repos/${REPO}/releases/tags/${t}" --jq '.id' >/dev/null 2>&1; then
    p_release=true
  fi
  # releases/tags/{tag} never returns drafts. The draft flow (publish_draft) can
  # leave a draft behind when a run fails after release-please created it; look
  # for one so a re-run resumes instead of finding nothing to do.
  if [ "$p_release" != "true" ]; then
    draft_tags="$(gh_read api "repos/${REPO}/releases?per_page=100" \
      --jq '[.[] | select(.draft == true) | .tag_name]' 2>/dev/null || echo '[]')"
    drafts="$(printf '%s' "$draft_tags" | jq -r --arg t "$t" '[.[]? | select(. == $t)] | length' 2>/dev/null || echo 0)"
    if [ "${drafts:-0}" -ge 1 ] 2>/dev/null; then
      p_draft=true
    fi
  fi
}

# ---- read manifest and config at HEAD ----
manifest="$(json_object "$(read_file_at "$MANIFEST_PATH" "$HEAD_SHA")")"
config="$(json_object "$(read_file_at "$CONFIG_PATH" "$HEAD_SHA")")"
[ -n "$config" ] || config='{}'
key_count=0
if [ -n "$manifest" ]; then
  key_count="$(printf '%s' "$manifest" | jq -r 'length' 2>/dev/null || echo 0)"
fi

# ---- is this run a release-please publish attempt? ----
commit_json="$(gh_read api "repos/${REPO}/commits/${HEAD_SHA}" --jq '{message: .commit.message, parent: (.parents[0].sha // "")}' 2>/dev/null || true)"
commit_subject="$(printf '%s' "$commit_json" | jq -r '.message // empty' 2>/dev/null | head -n1 || true)"
parent_sha="$(printf '%s' "$commit_json" | jq -r '.parent // empty' 2>/dev/null || true)"
publish_attempt=false
pr_number=""
pr_title=""

if is_release_title "$commit_subject"; then
  publish_attempt=true
fi

pulls="$(gh_read api "repos/${REPO}/commits/${HEAD_SHA}/pulls" --jq '.' 2>/dev/null || echo '[]')"
# First matching associated PR wins for label repair.
# shellcheck disable=SC2016
comps_json="$(jq -cn --argjson cfg "$config" '
  [($cfg.packages // {}) | if type == "object" then .[] else empty end
   | objects | (.component, .["package-name"]) | strings | select(. != "")]
' 2>/dev/null || echo '[]')"
# shellcheck disable=SC2016
pr_json="$(printf '%s' "$pulls" | jq -c --arg re "$RELEASE_TITLE_RE" --arg cre "$COMPONENT_TITLE_RE" --argjson comps "$comps_json" '
  [.[] | select(
    ((.title // "") | test($re; "i"))
    or ([(.title // "") | match($cre; "i")? | .captures[2].string | strings] | any(IN($comps[])))
    or ([.labels[]?.name] | any(. == "autorelease: pending" or . == "autorelease: tagged"))
  )] | first // empty
' 2>/dev/null || true)"
if [ -n "$pr_json" ]; then
  pr_number="$(printf '%s' "$pr_json" | jq -r '.number // empty' 2>/dev/null || true)"
  pr_title="$(printf '%s' "$pr_json" | jq -r '.title // empty' 2>/dev/null || true)"
fi
if [ -n "$pr_number" ]; then
  publish_attempt=true
fi
if printf '%s' "$pulls" | jq -e '
  [.[] | .labels[]?.name] | any(. == "autorelease: pending" or . == "autorelease: tagged")
' >/dev/null 2>&1; then
  publish_attempt=true
fi

# ---- resolve the intended packages ----
# intended: lines of "<path><TAB><version>", primary first.
intended=""
unresolved_publish=false
if [ -n "$manifest" ]; then
  parent_manifest=""
  if [ -n "$parent_sha" ]; then
    parent_manifest="$(json_object "$(read_file_at "$MANIFEST_PATH" "$parent_sha")")"
  fi
  changed=""
  if [ -n "$parent_manifest" ]; then
    changed="$(changed_keys)"
  fi
  if [ -n "$changed" ]; then
    # Root first when it changed, then the rest in manifest order.
    if grep -qxF '.' <<<"$changed"; then
      intended="$(printf '.\t%s' "$(manifest_version '.')")"
    fi
    while IFS= read -r k; do
      [ -n "$k" ] && [ "$k" != "." ] || continue
      line="$(printf '%s\t%s' "$k" "$(manifest_version "$k")")"
      intended="${intended:+${intended}
}${line}"
    done <<EOF
${changed}
EOF
    # A changed component with no config entry (config unreadable or package
    # missing): its tag format is unknown. Do not guess a prefix-less tag.
    if [ "$key_count" -gt 1 ]; then
      while IFS= read -r k; do
        [ -n "$k" ] && [ "$k" != "." ] || continue
        if ! has_package_config "$k"; then
          log "no config entry for changed package '${k}'; cannot tell its tag"
          intended=""
          if [ "$publish_attempt" = "true" ]; then unresolved_publish=true; fi
          break
        fi
      done <<EOF
${changed}
EOF
    fi
  elif [ "$publish_attempt" = "true" ] && [ "$key_count" -gt 1 ]; then
    # Unknown released package: never guess the root tag. Use the release title.
    intended="$(package_from_title "$pr_title")"
    [ -n "$intended" ] || intended="$(package_from_title "$commit_subject")"
    [ -n "$intended" ] || unresolved_publish=true
  else
    first_key="$(manifest_keys | head -n1)"
    if printf '%s' "$manifest" | jq -e 'has(".")' >/dev/null 2>&1; then
      first_key="."
    fi
    if [ -n "$first_key" ]; then
      intended="$(printf '%s\t%s' "$first_key" "$(manifest_version "$first_key")")"
    fi
  fi
fi

# ---- probe each intended tag ----
n=0
T_TAG=(); T_EXISTS=(); T_REL=(); T_SHA=(); T_DRAFT=(); T_ROOT=()
if [ -n "$intended" ]; then
  while IFS="$TAB" read -r ipath iver; do
    [ -n "$ipath" ] && [ -n "$iver" ] || continue
    itag="$(tag_for_package "$ipath" "$iver")"
    [ -n "$itag" ] || continue
    probe_tag "$itag"
    T_TAG[n]="$itag"; T_EXISTS[n]="$p_exists"; T_REL[n]="$p_release"
    T_SHA[n]="$p_sha"; T_DRAFT[n]="$p_draft"
    # Root: package "." or the only package. Only a root tag runs supply-chain
    # jobs (release-clean-archive.yml cannot handle "/" in tag names).
    if [ "$ipath" = "." ] || [ "$key_count" -le 1 ]; then T_ROOT[n]=true; else T_ROOT[n]=false; fi
    n=$((n + 1))
  done <<EOF
${intended}
EOF
fi

tag=""
tag_exists=false
release_exists=false
tag_sha=""
release_draft=false
tag_root=true
all_released=true
cls="CLEAR"

# Classify one probed tag for a publish attempt.
classify() {
  local i="$1"
  if [ "${T_DRAFT[i]}" = "true" ] && [ -n "${T_SHA[i]}" ] && [ "${T_SHA[i]}" = "$HEAD_SHA" ]; then
    echo RESUME
  elif [ "${T_REL[i]}" = "true" ]; then
    if [ "${T_ROOT[i]}" != "true" ] && [ -n "${T_SHA[i]}" ] && [ "${T_SHA[i]}" = "$HEAD_SHA" ]; then
      echo ALREADY_RELEASED
    else
      echo COLLISION_RELEASE
    fi
  elif [ "${T_EXISTS[i]}" = "true" ] && [ "${T_SHA[i]}" != "$HEAD_SHA" ]; then
    echo COLLISION_TAG
  else
    echo CLEAR
  fi
}

select_tag() {
  local i="$1"
  tag="${T_TAG[i]}"; tag_exists="${T_EXISTS[i]}"; release_exists="${T_REL[i]}"
  tag_sha="${T_SHA[i]}"; release_draft="${T_DRAFT[i]}"; tag_root="${T_ROOT[i]}"
}

if [ "$n" -gt 0 ]; then
  select_tag 0
  i=0
  while [ "$i" -lt "$n" ]; do
    [ "${T_REL[i]}" = "true" ] || all_released=false
    i=$((i + 1))
  done
  if [ "$publish_attempt" = "true" ]; then
    if [ "$n" -eq 1 ]; then
      cls="$(classify 0)"
    else
      # Several packages released by one commit: any collision fails closed;
      # all already released skips; any other mix lets release-please run.
      cls=CLEAR
      all_already=true
      i=0
      while [ "$i" -lt "$n" ]; do
        c="$(classify "$i")"
        case "$c" in
          COLLISION_*) cls="$c"; select_tag "$i"; break ;;
          ALREADY_RELEASED) ;;
          *) all_already=false ;;
        esac
        i=$((i + 1))
      done
      if [ "$cls" = "CLEAR" ] && [ "$all_already" = "true" ]; then
        cls=ALREADY_RELEASED
      fi
    fi
  fi
fi

# Stuck merged PR still labelled pending (a prior 422, or a hand-cut tag while
# the label was never cleared). Any later push would otherwise re-enter
# release-please and 422 again. Always check the stuck PR's own tag; when its
# title does not identify one package, do nothing.
stuck_pr=""
stuck_title=""
if [ "$publish_attempt" != "true" ]; then
  pending_json="$(gh pr list --repo "$REPO" --state merged --label "autorelease: pending" --limit 20 --json number,title 2>/dev/null || echo '[]')"
  stuck_pr="$(printf '%s' "$pending_json" | jq -r '.[0].number // empty' 2>/dev/null || true)"
  stuck_title="$(printf '%s' "$pending_json" | jq -r '.[0].title // empty' 2>/dev/null || true)"
  if [ -n "$stuck_pr" ]; then
    stuck_line="$(package_from_title "$stuck_title")"
    stuck_tag=""
    if [ -n "$stuck_line" ]; then
      stuck_tag="$(tag_for_package "${stuck_line%%"$TAB"*}" "${stuck_line#*"$TAB"}")"
    elif [ "$key_count" -eq 1 ] && [ "$n" -eq 1 ]; then
      # Title with no version (grouped release PR) in a single-package repo:
      # the manifest tag is the PR's tag.
      stuck_tag="${T_TAG[0]}"
    fi
    if [ -n "$stuck_tag" ]; then
      probe_tag "$stuck_tag"
      tag="$stuck_tag"; tag_exists="$p_exists"; release_exists="$p_release"
      tag_sha="$p_sha"; release_draft="$p_draft"
    else
      log "stuck PR #${stuck_pr} title '${stuck_title}' does not identify one package; leaving it alone"
      stuck_pr=""
    fi
  fi
fi

# ---- defaults ----
skip_release_please=false
collision=false
supply_chain=false
verdict="CLEAR"

# No intended version — let release-please surface its own config error. Also
# a publish attempt in a multi-package manifest whose released package cannot
# be identified: never guess, write no labels.
if [ -z "$tag" ]; then
  if [ "$unresolved_publish" = "true" ]; then
    echo "::notice title=Release precheck skipped::Could not tell which package this commit releases; letting release-please run." >&2
  fi
  write_output skip_release_please false
  write_output collision false
  write_output supply_chain false
  write_output tag_name ""
  write_output tag_sha ""
  write_output head_sha "$HEAD_SHA"
  write_output tag_exists false
  write_output release_exists false
  write_output pr_number ""
  write_output verdict CLEAR
  emit CLEAR
  exit 0
fi

if [ "$publish_attempt" = "true" ] && [ "$cls" = "RESUME" ]; then
  # Draft already created for this commit by an earlier run that failed later.
  # Skip release-please (it would find nothing to do) and run the asset and
  # publish jobs against the draft.
  skip_release_please=true
  collision=false
  supply_chain="$tag_root"
  verdict=RESUME
  apply_labels "${pr_number}" "autorelease: tagged" "autorelease: pending"
elif [ "$publish_attempt" = "true" ] && [ "$cls" = "ALREADY_RELEASED" ]; then
  # A component tag and Release already exist at this commit: release-please
  # released this PR in an earlier run (it releases every merged pending PR).
  skip_release_please=true
  collision=false
  supply_chain=false
  verdict=ALREADY_RELEASED
  apply_labels "${pr_number}" "autorelease: tagged" "autorelease: pending"
elif [ "$publish_attempt" = "true" ] && [ "$cls" = "COLLISION_RELEASE" ]; then
  # The 422 case: GitHub Release already exists for this version.
  skip_release_please=true
  collision=true
  verdict=COLLISION
  # Cosign signs the tag tree; Trivy/Gitleaks check out github.sha. Only attach
  # artifacts when those are the same commit — otherwise a hand-cut tag at a
  # different SHA would mix two trees on one release.
  if [ -n "$tag_sha" ] && [ "$tag_sha" = "$HEAD_SHA" ] && [ "$tag_root" = "true" ]; then
    supply_chain=true
  else
    supply_chain=false
  fi
  if [ "$all_released" = "true" ]; then
    # Unstick so later versions can proceed; the published release is real.
    apply_labels "${pr_number}" "autorelease: tagged" "autorelease: pending"
  else
    # Another package of this commit has no Release yet; keep it retryable.
    apply_labels "${pr_number}" "autorelease: pending" "autorelease: tagged"
  fi
elif [ "$publish_attempt" = "true" ] && [ "$cls" = "COLLISION_TAG" ]; then
  # Tag points at a different commit. Creating a GitHub Release would attach
  # to the wrong tree. Fail closed and do not run release-please.
  skip_release_please=true
  collision=true
  supply_chain=false
  verdict=COLLISION
  # No GitHub Release yet — keep pending so deleting the tag self-heals.
  apply_labels "${pr_number}" "autorelease: pending" "autorelease: tagged"
elif [ "$publish_attempt" != "true" ] && [ -n "$stuck_pr" ] && [ "$release_exists" = "true" ]; then
  skip_release_please=true
  collision=false
  supply_chain=false
  verdict=UNSTICK
  pr_number="$stuck_pr"
  apply_labels "$stuck_pr" "autorelease: tagged" "autorelease: pending"
elif [ "$publish_attempt" != "true" ] && [ -n "$stuck_pr" ] && [ "$tag_exists" = "true" ] && [ "$release_exists" != "true" ]; then
  # Tag-only wedge on a later push: skip release-please so it cannot 422 if a
  # Release is also created later, keep pending, do not fail every push.
  skip_release_please=true
  collision=false
  supply_chain=false
  verdict=UNSTICK
  pr_number="$stuck_pr"
else
  if [ "$publish_attempt" = "true" ]; then
    verdict=CLEAR
  else
    verdict=NO_PUBLISH
  fi
fi

write_output skip_release_please "$skip_release_please"
write_output collision "$collision"
write_output supply_chain "$supply_chain"
write_output tag_name "$tag"
write_output tag_sha "$tag_sha"
write_output head_sha "$HEAD_SHA"
write_output tag_exists "$tag_exists"
write_output release_exists "$release_exists"
write_output release_draft "$release_draft"
write_output pr_number "${pr_number}"
write_output verdict "$verdict"

if [ "$verdict" = "COLLISION" ]; then
  short_tag="${tag_sha:0:12}"
  short_head="${HEAD_SHA:0:12}"
  msg="Tag ${tag} already exists at ${short_tag:-unknown} but this run would have tagged ${short_head}."
  msg="${msg} GitHub Release exists: ${release_exists}."
  msg="${msg} Skipping release-please (avoids 422 already_exists and autorelease: tagged-then-error)."
  if [ "$supply_chain" = "true" ]; then
    msg="${msg} Clean tarball, cosign, Trivy, and Gitleaks will still run against ${tag} (tag commit matches this run)."
  elif [ "$release_exists" = "true" ]; then
    msg="${msg} GitHub Release ${tag} points at a different commit than this run — supply-chain jobs will NOT run (cosign would sign the tag tree while scans would see HEAD). Retarget or delete the tag/release, then retry."
  else
    msg="${msg} No GitHub Release for ${tag} — supply-chain jobs cannot attach assets. Delete the tag (and retry) or create a release for it."
  fi
  echo "::error title=Duplicate release tag::${msg}" >&2
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo "## Duplicate release tag"
      echo
      echo "| | |"
      echo "| --- | --- |"
      echo "| Tag | \`${tag}\` |"
      echo "| Existing tag commit | \`${tag_sha:-unknown}\` |"
      echo "| Commit this run would tag | \`${HEAD_SHA}\` |"
      echo "| GitHub Release exists | \`${release_exists}\` |"
      echo "| Supply-chain jobs | \`${supply_chain}\` |"
      echo "| Associated PR | \`${pr_number:-none}\` |"
      echo
      echo "A tag/release created outside release-please collided with the version"
      echo "release-please is about to cut. release-please was **not** invoked,"
      echo "so it cannot apply \`autorelease: tagged\` and then 422."
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  emit COLLISION "tag=${tag}" "tag_sha=${tag_sha:-unknown}" "head_sha=${HEAD_SHA}" "release_exists=${release_exists}"
elif [ "$verdict" = "UNSTICK" ]; then
  echo "::warning title=Stuck release-please PR::Merged PR #${pr_number} is still labelled autorelease: pending while ${tag} already exists. Skipping release-please so later commits cannot 422." >&2
  emit UNSTICK "tag=${tag}" "pr=${pr_number}"
elif [ "$verdict" = "RESUME" ]; then
  if [ "$supply_chain" = "true" ]; then
    echo "::notice title=Resuming draft release::Draft ${tag} already exists at this commit. Skipping release-please; attaching assets and publishing." >&2
  else
    echo "::warning title=Draft release not published::Draft ${tag} already exists at this commit. Skipping release-please. Supply-chain and publish jobs do not run for this tag, so nothing is published automatically; publish the draft by hand." >&2
  fi
  emit RESUME "tag=${tag}"
elif [ "$verdict" = "ALREADY_RELEASED" ]; then
  echo "::notice title=Already released::${tag} and its GitHub Release already exist at this commit. Skipping release-please." >&2
  emit ALREADY_RELEASED "tag=${tag}"
elif [ "$verdict" = "NO_PUBLISH" ]; then
  emit NO_PUBLISH "tag=${tag}"
else
  emit CLEAR "tag=${tag}"
fi
