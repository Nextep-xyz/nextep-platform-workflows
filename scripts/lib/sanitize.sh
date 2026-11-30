# shellcheck shell=bash
# An error that comes from AWS, git or GitHub is data, never markup, and it can carry what must not be printed: a role ARN, an account id, the token of the run.
# `sanitize` reduces it to something safe for an annotation or the summary (guard G17 of the engine propagation, docs/specs/propagacion-de-releases/SPEC.md).
# Needs lib/safe-text.sh (safe_detail). The token of the run is read from GH_TOKEN, if set.

# sanitize <text>: ARNs, account ids and tokens are replaced BEFORE the alphabet filter; then newlines, `%` and everything outside a small alphabet go,
# and it is cut to 300 characters.
sanitize() {
  local s=${1-}
  [[ -z ${GH_TOKEN:-} ]] || s=${s//"$GH_TOKEN"/token-redacted}
  s="$(sed -E 's/arn:aws[a-z-]*:[^[:space:],;)]*/arn-redacted/g; s/(gh[pousr]_|github_pat_)[A-Za-z0-9_]+/token-redacted/g; s/[0-9]{12}/account-redacted/g' <<<"$s" | tr '\n' ' ')"
  safe_detail "$s"
}
