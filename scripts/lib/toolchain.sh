# shellcheck shell=bash
# Shape of the optional `pnpm-version` input, shared by validate-inputs.sh (lego-aws-cicd and lego-aws-environment-deploy) and engine-sync.sh
# (lego-engine-sync): one definition, so the workflows that set a project up can never disagree on what they accept.
# The value reaches `version:` of pnpm/action-setup, which resolves it from the network, so it is a closed shape: empty (the `packageManager` field of the
# package.json of the root) or a numeric pnpm version, N, N.N or N.N.N. A dist-tag (`latest`), a range, a URL or a package spec is refused.
# Gate EP-TOOLCHAIN (test/gates/engine-propagation-flow.bats) checks that the declaration and the forwarding of the input are the same everywhere.

TOOLCHAIN_PNPM_RE='^[0-9]+(\.[0-9]+){0,2}$'

# toolchain_shown <string>: the string made safe to print in an error (anything outside a version alphabet becomes '?', 30 characters at most), so a crafted
# value cannot inject a workflow command or reshape a log line.
toolchain_shown() {
  local s=${1//[^A-Za-z0-9._\/:^<>=~ -]/?}
  printf '%s' "${s:0:30}"
}

# pnpm_version_problem <value>: prints one problem (nothing when the value is fine or empty). It never exits: the caller decides what a problem means.
pnpm_version_problem() {
  local v=$1
  [[ -z $v || $v =~ $TOOLCHAIN_PNPM_RE ]] && return 0
  printf '%s\n' "input 'pnpm-version' must be empty (the packageManager field of package.json) or a numeric pnpm version such as 10, 10.4 or 10.4.1 (got '$(toolchain_shown "$v")')"
}
