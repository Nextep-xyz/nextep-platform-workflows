#!/usr/bin/env bash
# Logic of lego-engine-notify (docs/specs/propagacion-de-releases/SPEC.md): wake up the repositories that consume a shared component when a new version of
# it is published. The notification is only an alarm clock: it carries the version for the run title and nothing else (guard G1 of the sync).
#   engine-notify.sh validate   reads the registry of consumers (a YAML file of the producer) and checks it BEFORE any token exists; writes `owner` and
#                               `repositories` (one name per line, for the `repositories:` input of the token minting step)
#   engine-notify.sh dispatch   `gh workflow run` of the workflow of every consumer, with the token of a GitHub App (GH_TOKEN) that only reaches those repositories
# Inputs: INPUT_CONSUMERS_FILE and INPUT_RELEASED_VERSION (env:), GITHUB_REPOSITORY_OWNER (the owner of the producer). Nothing here prints a token or an
# ARN: every external error goes through `sanitize` (guard G17). The registry is the ONLY source of who is notified (guard G10).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$here/lib/common.sh"
# shellcheck source=lib/safe-text.sh
source "$here/lib/safe-text.sh"
# shellcheck source=lib/sanitize.sh
source "$here/lib/sanitize.sh"

cmd="${1:?usage: engine-notify.sh <validate|dispatch>}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

val() { input_env "$1"; }
output() { printf '%s=%s\n' "$1" "$2" >>"${GITHUB_OUTPUT:-/dev/stdout}"; }
summary() { printf '%s\n' "$*" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }

VERSION_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
PATH_RE='^[A-Za-z0-9._/-]+$'
REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
WORKFLOW_RE='^[A-Za-z0-9._-]+\.ya?ml$'
REF_RE='^[A-Za-z0-9._/-]+$'

errs=()
err() { errs+=("$*"); }
finish() {
  local e
  ((${#errs[@]} == 0)) && return 0
  for e in "${errs[@]}"; do printf '::error::%s\n' "$e" >&2; done
  exit 1
}

# load_registry: validates the registry file and leaves its entries in $work/entries.tsv (repo, workflow, ref) and the owner in $OWNER. Lists every problem.
load_registry() {
  local f rv owner json n i repo wf ref lower
  f="$(val consumers-file)"
  rv="$(val released-version)"
  owner="${GITHUB_REPOSITORY_OWNER:-}"
  OWNER="$owner"
  [[ -n $owner ]] || err "GITHUB_REPOSITORY_OWNER is empty: the owner of the producer is the only organization the registry may name"
  [[ $rv =~ $VERSION_RE ]] || err "input 'released-version' must be X.Y.Z"
  if [[ -z $f ]]; then
    err "input 'consumers-file' is required"
  elif [[ ! $f =~ $PATH_RE || $f == /* || /$f/ == *"/../"* ]]; then
    err "input 'consumers-file' must be a path inside the checkout (no absolute path, no '..', characters in [A-Za-z0-9._/-])"
  elif [[ -L $f ]]; then
    err "consumers-file '$(safe_path "$f")' is a symbolic link: it could point outside the checkout"
  elif [[ ! -f $f ]]; then
    err "consumers-file '$(safe_path "$f")' does not exist in the checkout"
  fi
  finish
  json="$(yq -o=json '.' "$f" 2>/dev/null)" || die "consumers-file '$(safe_path "$f")' is not valid YAML"
  jq -e '(.consumers | type) == "array"' <<<"$json" >/dev/null 2>&1 || die "consumers-file '$(safe_path "$f")' has no 'consumers:' list"
  n="$(jq '.consumers | length' <<<"$json")"
  ((n > 0)) || die "no consumers in '$(safe_path "$f")': an engine that nobody consumes has nothing to notify (a registry with zero entries is a mistake, not a choice)"
  : >"$work/entries.tsv"
  declare -A seen=()
  for ((i = 0; i < n; i++)); do
    repo="$(jq -r --argjson i "$i" '.consumers[$i].repo // "" | tostring' <<<"$json")"
    wf="$(jq -r --argjson i "$i" '.consumers[$i].workflow // "" | tostring' <<<"$json")"
    ref="$(jq -r --argjson i "$i" '.consumers[$i].ref // "" | tostring' <<<"$json")"
    if [[ ! $repo =~ $REPO_RE ]]; then
      err "consumers[$i]: repo '$(safe_name "$repo")' is not <owner>/<name>"
      continue
    fi
    lower="${repo,,}"
    if [[ ${lower%%/*} != "${owner,,}" ]]; then
      err "consumers[$i]: repo '$(safe_name "$repo")' belongs to another organization (the producer is of '$(safe_path "$owner")'): the token is limited to this owner"
    fi
    if [[ -n ${seen[$lower]:-} ]]; then
      err "consumers[$i]: duplicate repository '$(safe_name "$repo")' (already listed as entry ${seen[$lower]})"
    fi
    seen[$lower]=$i
    [[ $wf =~ $WORKFLOW_RE ]] || err "consumers[$i] ($(safe_name "$repo")): workflow '$(safe_path "$wf")' must be a workflow file name without a path, for example engine-sync.yml"
    if [[ ! $ref =~ $REF_RE || $ref == -* || /$ref/ == *"/../"* || $ref == *..* ]]; then
      err "consumers[$i] ($(safe_name "$repo")): ref '$(safe_path "$ref")' must be a branch name ([A-Za-z0-9._/-], no '..')"
    fi
    printf '%s\t%s\t%s\n' "$repo" "$wf" "$ref" >>"$work/entries.tsv"
  done
  finish
}

validate() {
  load_registry
  local delimiter="EOF_${RANDOM}${RANDOM}${RANDOM}" repo
  output owner "$OWNER"
  {
    printf 'repositories<<%s\n' "$delimiter"
    while IFS=$'\t' read -r repo _ _; do printf '%s\n' "${repo#*/}"; done <"$work/entries.tsv"
    printf '%s\n' "$delimiter"
  } >>"${GITHUB_OUTPUT:-/dev/stdout}"
  log "registry valid: $(wc -l <"$work/entries.tsv" | tr -d ' ') consumer(s) of '$OWNER'"
}

dispatch() {
  require_env GH_TOKEN
  load_registry
  local repo wf ref version errtxt="$work/err" ok=() failed=() row
  version="$(val released-version)"
  summary "### Engine propagation: notification of ${version}"
  summary ""
  summary "| consumer | workflow | ref | result |"
  summary "|---|---|---|---|"
  while IFS=$'\t' read -r repo wf ref; do
    if gh workflow run "$wf" --repo "$repo" --ref "$ref" -f "released-version=$version" 2>"$errtxt"; then
      ok+=("$repo")
      summary "| \`$repo\` | \`$wf\` | \`$ref\` | notified |"
    else
      row="$(sanitize "$(cat "$errtxt")")"
      failed+=("$repo")
      summary "| \`$repo\` | \`$wf\` | \`$ref\` | FAILED |"
      printf '::error::could not notify %s (workflow %s on %s): %s\n' "$repo" "$wf" "$ref" "$row" >&2
    fi
  done <"$work/entries.tsv"
  output notified "$(printf '%s\n' "${ok[@]:-}" | jq -R -s -c 'split("\n") | map(select(length > 0))')"
  summary ""
  if ((${#failed[@]} > 0)); then
    die "${#failed[@]} consumer(s) could not be notified: ${failed[*]}. The release itself is published; the reconciler of each consumer covers the gap, and a re-run of this job retries"
  fi
  log "notified ${#ok[@]} consumer(s)"
}

case "$cmd" in
  validate) validate ;;
  dispatch) dispatch ;;
  *) die "unknown command '$cmd' (validate or dispatch)" ;;
esac
