#!/usr/bin/env bash
# Logic of lego-engine-sync (docs/specs/propagacion-de-releases/SPEC.md): resolve the latest version of a shared component in ECR, validate it with the gate
# of the consumer, rewrite the pin (version + digest) in the data file of the consumer, commit it to ONE branch and dispatch the deploy.
# One subcommand per step so each one is a step of a job and a bats test with `aws`, `gh` and `git` fakes:
#   engine-sync.sh validate [scopes]   shape of the inputs. scopes: a comma list of ring,data,source,deploy,registry,released,toolchain (default: all of them)
#   engine-sync.sh resolve             ECR -> decision (noop|bumped|held|refused-downgrade), changed, previous-version, version, digest, held-versions
#   engine-sync.sh rewrite             VERSION + DIGEST -> the two values of the data file, nothing else; fails with the file intact when the contract is not met
#   engine-sync.sh verify              runs the verify-command of the consumer (the ONLY step that runs code of the consumer)
#   engine-sync.sh commit              rewrite again on a clean checkout, commit to the branch, push without force; output `committed`
#   engine-sync.sh dispatch            gh workflow run <deploy-workflow> on the branch (after a commit, or when the last run on HEAD did not succeed)
# Inputs arrive as INPUT_<NAME> (the composite maps them through env:). The version and the digest NEVER come from the event: `released-version` is
# informational (guard G1). Nothing here prints a role ARN, an account id or a token: every external error goes through `sanitize` (guard G17).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$here/lib/common.sh"
# shellcheck source=lib/safe-text.sh
source "$here/lib/safe-text.sh"
# shellcheck source=lib/semver.sh
source "$here/lib/semver.sh"
# shellcheck source=lib/toolchain.sh
source "$here/lib/toolchain.sh"
# shellcheck source=lib/sanitize.sh
source "$here/lib/sanitize.sh"

cmd="${1:?usage: engine-sync.sh <validate|resolve|rewrite|verify|commit|dispatch>}"

server_url="${GITHUB_SERVER_URL:-}"
[[ -n $server_url ]] || server_url=https://github.com
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

val() { input_env "$1"; }
output() { printf '%s=%s\n' "$1" "$2" >>"${GITHUB_OUTPUT:-/dev/stdout}"; }
summary() { printf '%s\n' "$*" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }

VERSION_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
DIGEST_RE='^sha256:[0-9a-f]{64}$'
REPO_RE='^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$'
ROLE_RE='^arn:aws(-[a-z]+)*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$'
PATH_RE='^[A-Za-z0-9._/-]+$'
BRANCH_RE='^[A-Za-z0-9._/-]+$'
WORKFLOW_RE='^[A-Za-z0-9._-]+\.ya?ml$'
# The contract of the data file (spec D6): exactly one of each. The patterns are the ones the consumer's gate states.
FILE_VERSION_RE="version:[[:space:]]*'[0-9]+\.[0-9]+\.[0-9]+'"
FILE_DIGEST_RE="digest:[[:space:]]*'sha256:[0-9a-f]{64}'"

errs=()
err() { errs+=("$*"); }
finish() { # prints every problem at once, then fails
  local e
  ((${#errs[@]} == 0)) && return 0
  for e in "${errs[@]}"; do printf '::error::%s\n' "$e" >&2; done
  exit 1
}

# safe_relative <input-name> <value>: a path inside the checkout (no absolute path, no `..` segment).
safe_relative() {
  local name=$1 v=$2
  if [[ -z $v ]]; then err "input '$name' must not be empty"; return; fi
  [[ $v =~ $PATH_RE ]] || { err "input '$name' has characters outside [A-Za-z0-9._/-]"; return; }
  [[ $v != /* ]] || err "input '$name' must be relative to the repository root"
  if [[ /$v/ == *"/../"* ]]; then err "input '$name' must not contain '..'"; fi
}

# validate_scopes <comma list>: only the checks of the scopes named. Every check lists ALL its problems; nothing prints a role or a token.
validate_scopes() {
  local scopes=",$1,"
  if [[ $scopes == *,ring,* ]]; then
    local branch current
    branch="$(val branch)"
    if [[ -z $branch ]]; then
      err "input 'branch' is required (the ring that is synchronized has no default)"
    elif [[ ! $branch =~ $BRANCH_RE || $branch == -* || /$branch/ == *"/../"* || $branch == *..* ]]; then
      err "input 'branch' is not a branch name (characters outside [A-Za-z0-9._/-], a leading '-' or '..')"
    else
      current="$(git rev-parse --abbrev-ref HEAD)" || current=""
      [[ $current == "$branch" ]] || err "the checkout is on '$(safe_path "$current")', not on the branch '$(safe_path "$branch")': the ring is explicit and nothing else is read or written"
    fi
  fi
  if [[ $scopes == *,data,* ]]; then
    local df
    df="$(val data-file)"
    safe_relative data-file "$df"
    if [[ $df =~ $PATH_RE && /$df/ != *"/../"* && $df != /* ]]; then
      [[ -f $df ]] || err "data-file '$(safe_path "$df")' does not exist in the checkout"
    fi
  fi
  if [[ $scopes == *,source,* ]]; then
    local repo role region ex
    repo="$(val ecr-repository)"
    role="$(val role-arn)"
    region="$(val aws-region)"
    ex="$(val exclude-versions)"
    ex="${ex:-[]}"
    if [[ -z $repo ]]; then
      err "input 'ecr-repository' is required"
    else
      { [[ $repo =~ $REPO_RE ]] && ((${#repo} <= 256)); } || err "input 'ecr-repository' is not a valid ECR repository name (lower case, a literal name, no placeholders)"
    fi
    # The role comes from a repository variable. Only its shape is checked; the value is never echoed (it carries the account id).
    [[ $role =~ $ROLE_RE ]] || err "input 'role-arn' is not the ARN of an IAM role: pass it from a repository variable (vars.<NAME>), never a literal"
    [[ $region =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || err "input 'aws-region' is not a region name"
    if ! jq -e --arg re "$VERSION_RE" 'type == "array" and all(.[]; type == "string" and test($re))' <<<"$ex" >/dev/null 2>&1; then
      err "input 'exclude-versions' must be a JSON array of X.Y.Z strings, for example [\"1.2.3\"]"
    fi
  fi
  if [[ $scopes == *,deploy,* ]]; then
    [[ $(val deploy-workflow) =~ $WORKFLOW_RE ]] || err "input 'deploy-workflow' must be a workflow file name in this repository (no path), for example ci.yml"
  fi
  if [[ $scopes == *,released,* ]]; then
    local rv
    rv="$(val released-version)"
    [[ -z $rv || $rv =~ $VERSION_RE ]] || err "input 'released-version' must be empty or X.Y.Z (it is informational: the version comes from ECR)"
  fi
  if [[ $scopes == *,registry,* ]]; then
    local given=() missing=() n
    for n in registry-role-arn codeartifact-domain codeartifact-domain-owner codeartifact-repository registry-scope; do
      if [[ -n "$(val "$n")" ]]; then given+=("$n"); else missing+=("$n"); fi
    done
    if ((${#given[@]} > 0 && ${#missing[@]} > 0)); then
      err "the registry login is all or nothing: ${given[*]} set but ${missing[*]} empty"
    fi
  fi
  # the toolchain of the verify job: the same rule as the deploy workflows (scripts/lib/toolchain.sh)
  if [[ $scopes == *,toolchain,* ]]; then
    local problem
    while IFS= read -r problem; do
      [[ -z $problem ]] || err "$problem"
    done < <(pnpm_version_problem "$(val pnpm-version)")
  fi
  finish
}

# read_current: the version and the digest of the data file, or a failure that names the file and how many were found. Never touches the file.
read_current() {
  local f nv nd
  f="$(val data-file)"
  nv="$({ grep -oE "$FILE_VERSION_RE" "$f" || true; } | wc -l | tr -d ' ')"
  nd="$({ grep -oE "$FILE_DIGEST_RE" "$f" || true; } | wc -l | tr -d ' ')"
  [[ $nv == 1 ]] || die "data-file '$(safe_path "$f")': expected exactly one \"version: 'X.Y.Z'\" value, found $nv"
  [[ $nd == 1 ]] || die "data-file '$(safe_path "$f")': expected exactly one \"digest: 'sha256:<64 hex>'\" value, found $nd"
  CUR_VERSION="$({ grep -oE "$FILE_VERSION_RE" "$f" || true; } | sed -E "s/.*'([0-9.]+)'/\1/")"
  CUR_DIGEST="$({ grep -oE "$FILE_DIGEST_RE" "$f" || true; } | sed -E "s/.*'(sha256:[0-9a-f]{64})'/\1/")"
}

# apply_rewrite: writes VERSION and DIGEST into the data file (only those two values). Sets REWRITE_CHANGED=true|false. The file is replaced only after
# the new content is complete, so a failure leaves it byte for byte as it was.
apply_rewrite() {
  require_env VERSION DIGEST
  [[ $VERSION =~ $VERSION_RE ]] || die "VERSION '$(safe_version "$VERSION")' is not X.Y.Z"
  [[ $DIGEST =~ $DIGEST_RE ]] || die "DIGEST is not sha256:<64 hex>"
  read_current
  local f tmp="$work/rewrite.tmp"
  f="$(val data-file)"
  sed -E "s/(version:[[:space:]]*')[0-9]+\.[0-9]+\.[0-9]+(')/\1${VERSION}\2/; s/(digest:[[:space:]]*')sha256:[0-9a-f]{64}(')/\1${DIGEST}\2/" "$f" >"$tmp" || { rm -f "$tmp"; die "could not rewrite data-file '$(safe_path "$f")'"; }
  if cmp -s "$tmp" "$f"; then
    REWRITE_CHANGED=false
  else
    cat "$tmp" >"$f"
    REWRITE_CHANGED=true
  fi
  rm -f "$tmp"
}

resolve() {
  validate_scopes ring,data,source,released
  read_current
  local repo region ex json errtxt cands kept chosen held decision changed rc
  repo="$(val ecr-repository)"
  region="$(val aws-region)"
  ex="$(val exclude-versions)"
  ex="${ex:-[]}"
  errtxt="$work/err"
  json="$(aws ecr describe-images --region "$region" --repository-name "$repo" --output json 2>"$errtxt")" ||
    die "could not read the images of '$(safe_path "$repo")' from ECR (describe-images): $(sanitize "$(cat "$errtxt")")"
  # Candidates: images with SOME tag that is exactly X.Y.Z (latest, 0.1, v0.1.0, 0.2.0-rc1 and untagged images are ignored), sorted NUMERICALLY.
  cands="$(jq -c --arg re "$VERSION_RE" '
    [.imageDetails[]? | . as $i | ($i.imageTags // [])[] | select(test($re)) | {v: ., d: $i.imageDigest}]
    | map(. + {k: (.v | split(".") | map(tonumber))}) | sort_by(.k)' <<<"$json")" || die "ECR returned something that is not the JSON of describe-images"
  kept="$(jq -c --argjson ex "$ex" 'map(select(.v as $v | ($ex | index($v)) | not))' <<<"$cands")"
  if [[ "$(jq 'length' <<<"$kept")" == 0 ]]; then
    die "no candidate version in ECR repository '$(safe_path "$repo")' (tags must be exactly X.Y.Z; $(jq 'length' <<<"$cands") found, $(jq -n --argjson ex "$ex" '$ex | length') excluded)"
  fi
  chosen="$(jq -c 'last' <<<"$kept")"
  LATEST="$(jq -r '.v' <<<"$chosen")"
  LATEST_DIGEST="$(jq -r '.d' <<<"$chosen")"
  [[ $LATEST_DIGEST =~ $DIGEST_RE ]] || die "ECR returned no valid digest for '$(safe_path "$repo"):$LATEST' (got '$(safe_detail "$LATEST_DIGEST")')"
  # held: versions above the chosen one that exist in ECR but are excluded by the caller
  held="$(jq -r --argjson c "$chosen" --argjson ex "$ex" '[.[] | select(.k > $c.k and (.v as $v | $ex | index($v))) | .v] | unique | join(",")' <<<"$cands")"

  rc="$(semver_cmp "$LATEST" "$CUR_VERSION")" || die "cannot compare the versions '$(safe_version "$LATEST")' and '$(safe_version "$CUR_VERSION")' (more than 9 digits in a component?)"
  changed=false
  if [[ $rc == -1 ]]; then
    decision=refused-downgrade
  else
    if [[ $rc == 1 || $LATEST_DIGEST != "$CUR_DIGEST" ]]; then changed=true; decision=bumped; else decision=noop; fi
    [[ -z $held ]] || decision=held
  fi
  output decision "$decision"
  output changed "$changed"
  output previous-version "$CUR_VERSION"
  output version "$LATEST"
  output digest "$LATEST_DIGEST"
  output held-versions "$held"
  summary "### Engine propagation: resolution"
  summary ""
  summary "| | |"
  summary "|---|---|"
  summary "| decision | \`$decision\` |"
  summary "| previous version | \`$CUR_VERSION\` |"
  summary "| latest in ECR | \`$LATEST\` |"
  summary "| digest | \`$LATEST_DIGEST\` |"
  [[ -z $held ]] || summary "| held (excluded) | \`$held\` |"
  summary "| released version (informational) | \`$(safe_version "$(val released-version)")\` |"
  summary ""
  if [[ $decision == refused-downgrade ]]; then
    die "refused downgrade: the latest version in ECR ($LATEST) is lower than the current one ($CUR_VERSION). Going back is a human decision: revert the pin and add the bad version to exclude-versions"
  fi
  log "$decision: $CUR_VERSION -> $LATEST"
}

rewrite() {
  validate_scopes data
  apply_rewrite
  output rewritten "$REWRITE_CHANGED"
  log "data-file rewritten: $REWRITE_CHANGED"
}

verify() {
  local c
  c="$(val verify-command)"
  [[ -n $c ]] || die "input 'verify-command' is required: there is no 'no gate', the new pin is validated by the command of the consumer"
  validate_scopes ring,data
  # The command of the consumer runs here and ONLY here (EP-NOCALLERCODE): $CMD never enters a `run:` block, run-command.sh executes it with bash -c.
  CMD="$c" "$here/run-command.sh" "verify-command"
}

commit() {
  validate_scopes ring,data,released
  apply_rewrite
  if [[ $REWRITE_CHANGED != true ]]; then
    output committed false
    summary "- Nothing to commit: the data file already holds \`$VERSION\`."
    log "nothing to commit"
    return 0
  fi
  local f branch run_url body errtxt="$work/err"
  f="$(val data-file)"
  branch="$(val branch)"
  run_url="$server_url/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-0}"
  body="Previous version: $(safe_version "${PREVIOUS_VERSION:-unknown}")"$'\n'"Digest: $DIGEST"
  [[ -z "$(val released-version)" ]] || body+=$'\n'"Released version (informational): $(safe_version "$(val released-version)")"
  body+=$'\n'"Run: $run_url"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add -- "$f"
  # -c core.hooksPath=/dev/null: no hook of the checkout runs in the job that holds the write permission
  git -c core.hooksPath=/dev/null commit -q -m "chore: Bump the engine to $VERSION" -m "$body"
  # One push, to the branch of the ring and nowhere else, never forced: if the branch moved in the meantime it fails and a re-run resolves it
  git push origin "HEAD:refs/heads/$branch" 2>"$errtxt" || die "could not push the commit to '$(safe_path "$branch")': $(sanitize "$(cat "$errtxt")")"
  output committed true
  summary "- Committed \`$VERSION\` to \`$(safe_path "$branch")\`: ${run_url}"
  log "committed $VERSION to $branch"
}

dispatch() {
  validate_scopes ring,deploy
  require_env GH_TOKEN GITHUB_REPOSITORY
  local wf branch repo errtxt want=false reason runs n status conclusion sha
  wf="$(val deploy-workflow)"
  branch="$(val branch)"
  repo="$GITHUB_REPOSITORY"
  errtxt="$work/err"
  if [[ ${COMMITTED:-} == true ]]; then
    want=true
    reason="a new pin was committed"
  else
    # The reconciler: nothing changed, but the deploy of the HEAD of the ring may never have happened (the notification was lost, or the deploy failed
    # outside the power window of the environment). It is dispatched again only when the last run on HEAD did not succeed and none is running.
    sha="$(git rev-parse HEAD)"
    runs="$(gh run list --repo "$repo" --workflow "$wf" --branch "$branch" --commit "$sha" --limit 1 --json status,conclusion,url 2>"$errtxt")" ||
      die "could not list the runs of '$(safe_path "$wf")': $(sanitize "$(cat "$errtxt")")"
    n="$(jq 'length' <<<"$runs")"
    if ((n == 0)); then
      want=true
      reason="no run of the deploy workflow exists on the HEAD of the ring"
    else
      status="$(jq -r '.[0].status' <<<"$runs")"
      conclusion="$(jq -r '.[0].conclusion // ""' <<<"$runs")"
      if [[ $status != completed ]]; then
        reason="a run is $(safe_detail "$status") on the HEAD of the ring"
      elif [[ $conclusion == success ]]; then
        reason="the last run on the HEAD of the ring succeeded"
      else
        want=true
        reason="the last run on the HEAD of the ring ended in $(safe_detail "${conclusion:-unknown}")"
      fi
    fi
  fi
  if [[ $want == true ]]; then
    gh workflow run "$wf" --repo "$repo" --ref "$branch" 2>"$errtxt" || die "could not dispatch '$(safe_path "$wf")' on '$(safe_path "$branch")': $(sanitize "$(cat "$errtxt")")"
    summary "- Deploy dispatched: \`$(safe_path "$wf")\` on \`$(safe_path "$branch")\` ($reason): $server_url/$repo/actions/workflows/$(safe_path "$wf")"
    log "dispatched $wf on $branch ($reason)"
    output deploy-url "$server_url/$repo/actions/workflows/$(safe_path "$wf")"
  else
    summary "- Deploy not dispatched ($reason)."
    output deploy-url ""
    log "not dispatched ($reason)"
  fi
}

case "$cmd" in
  validate) validate_scopes "${2:-ring,data,source,deploy,registry,released,toolchain}" ;;
  resolve) resolve ;;
  rewrite) rewrite ;;
  verify) verify ;;
  commit) commit ;;
  dispatch) dispatch ;;
  *) die "unknown command '$cmd' (validate, resolve, rewrite, verify, commit or dispatch)" ;;
esac
