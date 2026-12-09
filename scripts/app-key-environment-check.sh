#!/usr/bin/env bash
#
# app-key-environment-check.sh: every job that reads a GitHub App private key
# (or the release signing key) must run in the matching GitHub Environment, so
# the key is readable only by runs on the default branch.
#
# Rules, per job in each workflow file:
#   - A key read is secrets.NAME, secrets['NAME'] or toJSON(secrets). A read
#     outside a job (workflow-level env:) is an error.
#   - A job that references secrets.AUTOMERGE_APP_PRIVATE_KEY must set
#       environment: { name: mt-automerge, deployment: false }
#     or name: ${{ inputs.automerge_environment }} where the file declares that
#     workflow_call input with default 'mt-automerge'.
#   - A job that references secrets.RELEASE_APP_PRIVATE_KEY or
#     secrets.COSIGN_PRIVATE_KEY must do the same with mt-release /
#     inputs.release_environment.
#   - deployment: false is required (no deployment records for CI jobs).
#   - A job that reads keys from both groups is an error (one environment each).
#   - A job that calls a local reusable (uses: ./.github/workflows/<f>) and passes
#     a key (secrets: inherit, or by name) requires <f> to exist in the checked
#     directory. <f> is checked by the same rules, which covers nested callers.
#   - A by-name pass must keep the key's name (KEY: ${{ secrets.KEY }}), and a
#     key may go to a non-local reusable only if it is in REMOTE_KEY_ALLOW.
#     Names and toJSON are matched case-insensitively.
#   - Per file, every non-comment line that reads a key must be attributed to a
#     job; a mismatch means an unrecognised layout and fails.
#
# Usage: app-key-environment-check.sh [dir]   (default .github/workflows)
# Env:   AUTOMERGE_ENV (default mt-automerge), RELEASE_ENV (default mt-release)
# Prints one line per violation and exits 1 if any; otherwise prints the number
# of key-reading jobs checked and exits 0. A directory with no workflows is an
# error.
#
set -euo pipefail

DIR="${1:-.github/workflows}"
AUTOMERGE_ENV="${AUTOMERGE_ENV:-mt-automerge}"
RELEASE_ENV="${RELEASE_ENV:-mt-release}"

shopt -s nullglob
files=("$DIR"/*.yml "$DIR"/*.yaml)
[ "${#files[@]}" -gt 0 ] || { echo "no workflows found in ${DIR}"; exit 1; }

# Emit one record per job, separated by \037 (unit separator; a tab IFS would
# merge empty fields, and "|" can occur in expressions):
#   job env_name deployment groups uses passes
# groups: comma list of automerge,release read directly in the job body.
# passes: "inherit", or a comma list of groups passed by name in secrets:.
# Two extra record types:
#   __OUTSIDE__ line groups     a key read outside any job (workflow-level env:)
#   __RENAME__ line job name    a by-name pass under a different name
#   __COUNT__ total attributed  key-reading lines in the file vs lines parsed
# A key read is secrets.NAME, secrets['NAME'] / secrets["NAME"], or
# toJSON(secrets) (which exposes every secret, so it counts as both groups).
# The awk is POSIX (runs under mawk, gawk and BSD awk); the single quote comes
# in through -v so no escape sequence is needed.
parse_jobs() {
  awk -v q="'" '
    BEGIN {
      # Lower case: grp() matches tolower(line), because secret names and
      # expression function names are case-insensitive.
      ak = "automerge_app_private_key"; rk = "(release_app_private_key|cosign_private_key)"
      br = "secrets\\[[ \t]*[\"" q "]"
      re_a = "secrets\\." ak "|" br ak "[\"" q "]"
      re_r = "secrets\\." rk "|" br rk "[\"" q "]"
      re_all = "tojson\\([ \t]*secrets[ \t]*\\)"
      nk = split("automerge_app_private_key release_app_private_key cosign_private_key", keys, " ")
      S = "\037"
    }
    function flush() {
      if (job != "") printf "%s" S "%s" S "%s" S "%s" S "%s" S "%s\n", job, envname, deploy, groups, uses, passes
      job=""; envname=""; deploy=""; groups=""; uses=""; passes=""; inenv=0; insec=0
    }
    function addgrp(cur, g) { return (index("," cur ",", "," g ",") ? cur : (cur == "" ? g : cur "," g)) }
    function addall(cur, g,   n, a, i) { n=split(g, a, ","); for (i = 1; i <= n; i++) cur=addgrp(cur, a[i]); return cur }
    function grp(line,   g) {
      g=""; line=tolower(line)
      if (line ~ re_all) return "automerge,release"
      if (line ~ re_a) g=addgrp(g, "automerge")
      if (line ~ re_r) g=addgrp(g, "release")
      return g
    }
    function unquote(v,   c) {
      gsub(/^[ \t]+/, "", v); gsub(/[ \t]+$/, "", v)
      c=substr(v, 1, 1)
      if ((c == "\"" || c == q) && substr(v, length(v), 1) == c) v=substr(v, 2, length(v) - 2)
      return v
    }
    # Value after "key:", without a trailing " # comment" (not inside ${{ }}).
    function val(line, prefix,   v) {
      v=line; sub(prefix, "", v); sub(/[ \t]+#.*$/, "", v); return unquote(v)
    }
    { sub(/\r$/, "") }
    # A YAML comment is not evaluated, but ${{ }} on a "#" line inside a run:
    # block is, so such a line still counts as a read.
    /^[ \t]*#/ && !($0 ~ /\$\{\{/ && grp($0) != "") { next }
    { g=grp($0); if (g != "") total++ }
    /^jobs:[ \t]*(#.*)?$/ { injobs=1; next }
    injobs && /^[^ #]/ { flush(); injobs=0 }
    !injobs { if (g != "") { attributed++; printf "__OUTSIDE__" S "%d" S "%s\n", NR, g }; next }
    /^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$/ { flush(); job=$0; sub(/^  /, "", job); sub(/:.*$/, "", job); next }
    job == "" { next }
    /^    [A-Za-z_-]+:/ { inenv=0; insec=0 }
    /^    environment:/ {
      v=val($0, "^    environment:[ \t]*")
      if (v == "") { inenv=1; next }
      if (substr(v, 1, 1) == "{") {
        n=v; sub(/.*name:[ \t]*/, "", n)
        c=substr(n, 1, 1)
        if (c == "\"" || c == q) { n=substr(n, 2); n=substr(n, 1, index(n, c) - 1) }
        else if (substr(n, 1, 3) == "${{") { n=substr(n, 1, index(n, "}}") + 1) }
        else { sub(/[,}].*/, "", n) }
        envname=unquote(n)
        if (v ~ /deployment:[ \t]*false/) deploy="false"
      } else { envname=v }
      next
    }
    inenv && /^      name:/ { envname=val($0, "^      name:[ \t]*"); next }
    inenv && /^      deployment:/ { deploy=val($0, "^      deployment:[ \t]*"); next }
    /^    uses:/ { uses=val($0, "^    uses:[ \t]*"); next }
    /^    secrets:[ \t]*inherit/ { passes="inherit"; next }
    /^    secrets:[ \t]*(#.*)?$/ { insec=1; next }
    insec && /^      [A-Za-z0-9_]+:/ {
      if (g != "") {
        attributed++; if (passes != "inherit") passes=addall(passes, g)
        # By-name pass: the receiving name must equal the key it carries.
        lhs=$0; sub(/^[ \t]+/, "", lhs); sub(/:.*$/, "", lhs); lhs=tolower(lhs)
        rhs=tolower($0); sub(/^[^:]*:/, "", rhs)
        bad=(rhs ~ re_all)
        for (i = 1; i <= nk; i++) if (index(rhs, keys[i]) && keys[i] != lhs) bad=1
        if (bad) printf "__RENAME__" S "%d" S "%s" S "%s\n", NR, job, lhs
      }
      next
    }
    { if (g != "") { attributed++; groups=addall(groups, g) } }
    END { flush(); printf "__COUNT__" S "%d" S "%d\n", total, attributed }
  ' "$1"
}

# Default of a workflow_call input, or empty when the input is not declared.
input_default() {
  awk -v want="$2" -v q="'" '
    { sub(/\r$/, "") }
    /^on:/ { inon=1; next }
    inon && /^[^ #]/ { inon=0 }
    inon && /^  workflow_call:/ { inwc=1; next }
    inwc && /^  [^ ]/ { inwc=0 }
    inwc && /^    inputs:/ { inin=1; next }
    inin && /^    [^ ]/ { inin=0 }
    inin && /^      [A-Za-z0-9_-]+:/ { cur=$1; sub(/:.*$/, "", cur); next }
    inin && cur == want && /^        default:/ {
      v=$0; sub(/^        default:[ \t]*/, "", v); sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
      c=substr(v, 1, 1)
      if ((c == "\"" || c == q) && substr(v, length(v), 1) == c) v=substr(v, 2, length(v) - 2)
      print v; exit
    }
  ' "$1"
}

# Non-local reusables (owner/repo/.github/workflows/file.yml, without @ref)
# allowed to receive app keys, after review that their receiving job sets the
# right environment. Empty by default.
REMOTE_KEY_ALLOW=()
remote_allowed() {
  local a
  for a in "${REMOTE_KEY_ALLOW[@]}"; do [ "${1%%@*}" = "$a" ] && return 0; done
  return 1
}

errors=0
checked=0
err() { echo "$1"; errors=$((errors + 1)); }

for f in "${files[@]}"; do
  base="$(basename "$f")"
  while IFS=$'\037' read -r job envname deploy groups uses passes; do
    if [ "$job" = "__COUNT__" ]; then
      # envname=total, deploy=attributed for this record type.
      [ "$envname" = "$deploy" ] || err "${base}: ${envname} key-reading line(s) but only ${deploy} attributed to a job; the parser missed a layout, review this file by hand"
      continue
    fi
    if [ "$job" = "__RENAME__" ]; then
      # envname=line, deploy=job, groups=receiving name.
      err "${base}:${envname}: job ${deploy} passes an app key under the name ${groups}; pass it under its own name"
      continue
    fi
    if [ "$job" = "__OUTSIDE__" ]; then
      err "${base}:${envname}: reads the ${deploy} key outside a job (workflow-level env: or similar); read it in a job that sets its environment"
      continue
    fi
    if [ -n "$uses" ]; then
      [ -n "$passes" ] || continue
      if [[ "$uses" == ./.github/workflows/* ]]; then
        target="${DIR}/$(basename "${uses%%@*}")"
        [ -f "$target" ] || err "${base}: job ${job} passes app keys to ${uses}, which is not in ${DIR}"
      elif ! remote_allowed "$uses"; then
        err "${base}: job ${job} passes app keys (${passes}) to non-local reusable ${uses}; this check cannot see its environment (add it to REMOTE_KEY_ALLOW only after review)"
      fi
      continue
    fi
    [ -n "$groups" ] || continue
    checked=$((checked + 1))
    if [ "$groups" != "automerge" ] && [ "$groups" != "release" ]; then
      err "${base}: job ${job} reads both automerge and release keys; split it so each job uses one environment"
      continue
    fi
    if [ "$groups" = "automerge" ]; then want="$AUTOMERGE_ENV"; input="automerge_environment"; else want="$RELEASE_ENV"; input="release_environment"; fi
    if [ -z "$envname" ]; then
      err "${base}: job ${job} reads the ${groups} key but sets no environment (want ${want})"
      continue
    fi
    if [ "$envname" = "\${{ inputs.${input} }}" ]; then
      def="$(input_default "$f" "$input")"
      [ "$def" = "$want" ] || err "${base}: job ${job} uses inputs.${input}, whose workflow_call default is '${def}' (want '${want}')"
    elif [ "$envname" != "$want" ]; then
      err "${base}: job ${job} reads the ${groups} key in environment '${envname}' (want '${want}' or inputs.${input})"
    fi
    [ "$deploy" = "false" ] || err "${base}: job ${job} environment must set deployment: false"
  done < <(parse_jobs "$f")
done

if [ "$errors" -gt 0 ]; then
  echo "FAIL: ${errors} violation(s)"
  exit 1
fi
echo "OK: ${checked} key-reading job(s) run in an environment across ${#files[@]} workflow file(s)"
