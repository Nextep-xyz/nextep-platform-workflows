#!/usr/bin/env bats
# scripts/engine-notify.sh (lego-engine-notify) with a `gh` fake (docs/specs/propagacion-de-releases/SPEC.md section 3.1): guards G10 and G17.
# The registry of consumers is read with the real yq and jq. Everything is neutral (example-org, consumer-a): public repo.

load 'helpers'
load 'engine-helpers'

setup() {
  export PATH="$BATS_TEST_DIRNAME/fakes:$PATH"
  export FAKE_LOG="$BATS_TEST_TMPDIR/calls.log"
  : >"$FAKE_LOG"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/gh-output" GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/gh-summary"
  : >"$GITHUB_OUTPUT"
  : >"$GITHUB_STEP_SUMMARY"
  WORK="$BATS_TEST_TMPDIR/work"
  mkdir -p "$WORK"
  cd "$WORK"
  export GITHUB_REPOSITORY=example-org/example-engine GITHUB_REPOSITORY_OWNER=example-org
  export INPUT_CONSUMERS_FILE=consumers.yml INPUT_RELEASED_VERSION=1.2.3
  export GH_TOKEN=ghs_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE0001
  registry '  - repo: example-org/consumer-a
    workflow: engine-sync.yml
    ref: develop
  - repo: example-org/consumer-b
    workflow: engine-sync.yml
    ref: develop'
}

# registry <entries>: writes consumers.yml with the given list items under `consumers:`
registry() { printf 'consumers:\n%s\n' "$1" >"$WORK/consumers.yml"; }

# ---- validate (G10: the token can only point at what the registry declares, and the registry cannot point elsewhere) -------

@test "G10: a valid registry yields the owner and the repository names, one per line, for the repositories: input of the token" {
  run "$SCRIPTS/engine-notify.sh" validate
  [ "$status" -eq 0 ]
  [ "$(out owner)" = example-org ]
  [ "$(awk '/^repositories<</{f=1;next} /^EOF_/{f=0} f' "$GITHUB_OUTPUT")" = "$(printf 'consumer-a\nconsumer-b')" ]
}

@test "G10: an entry of another organization is refused before any token is minted, naming the entry" {
  registry '  - repo: other-org/consumer-x
    workflow: engine-sync.yml
    ref: develop'
  run "$SCRIPTS/engine-notify.sh" validate
  [ "$status" -eq 1 ]
  [[ $output == *"other-org/consumer-x"* && $output == *"example-org"* ]]
  [ ! -s "$GITHUB_OUTPUT" ]
}

@test "G10: zero entries, duplicated repositories, a workflow with a slash and a bad repo, ref or version are all refused, each named" {
  printf 'consumers: []\n' >"$WORK/consumers.yml"
  run "$SCRIPTS/engine-notify.sh" validate
  [ "$status" -eq 1 ]
  [[ $output == *"no consumers"* ]]
  printf 'other: 1\n' >"$WORK/consumers.yml"
  run "$SCRIPTS/engine-notify.sh" validate
  [ "$status" -eq 1 ]
  registry '  - repo: example-org/consumer-a
    workflow: engine-sync.yml
    ref: develop
  - repo: Example-Org/Consumer-A
    workflow: engine-sync.yml
    ref: main
  - repo: example-org/consumer-b
    workflow: ../x/engine-sync.yml
    ref: develop
  - repo: not-a-repo
    workflow: engine-sync.yml
    ref: develop
  - repo: example-org/consumer-c
    workflow: engine-sync.yml
    ref: ""'
  run "$SCRIPTS/engine-notify.sh" validate
  [ "$status" -eq 1 ]
  local frag
  for frag in "duplicate" "consumer-b" "not-a-repo" "consumer-c"; do
    [[ $output == *"$frag"* ]] || { echo "missing '$frag' in: $output"; return 1; }
  done
  INPUT_RELEASED_VERSION=1.2 run "$SCRIPTS/engine-notify.sh" validate
  [ "$status" -eq 1 ]
  [[ $output == *"released-version"* ]]
}

@test "G10: a registry path outside the checkout (absolute or with ..) and a missing file are refused" {
  local p
  for p in /etc/passwd ../consumers.yml nowhere.yml; do
    INPUT_CONSUMERS_FILE="$p" run "$SCRIPTS/engine-notify.sh" validate
    [ "$status" -eq 1 ] || { echo "accepted '$p'"; return 1; }
  done
}

# ---- dispatch ----------------------------------------------------------------------------------------------------------

@test "dispatch: wakes every consumer with its workflow, its ref and the version of the release (informational) and writes the table" {
  run "$SCRIPTS/engine-notify.sh" dispatch
  [ "$status" -eq 0 ]
  grep -qx 'gh workflow run engine-sync.yml --repo example-org/consumer-a --ref develop -f released-version=1.2.3' "$FAKE_LOG"
  grep -qx 'gh workflow run engine-sync.yml --repo example-org/consumer-b --ref develop -f released-version=1.2.3' "$FAKE_LOG"
  grep -q 'consumer-a' "$GITHUB_STEP_SUMMARY"
  [ "$(out notified | jq -r 'length')" = 2 ]
}

@test "dispatch: a consumer that fails (404, it has no caller) fails the job NAMING it, and the other consumers are still woken" {
  FAKE_GH_WORKFLOW_FAIL=example-org/consumer-a run "$SCRIPTS/engine-notify.sh" dispatch
  [ "$status" -eq 1 ]
  [[ $output == *"example-org/consumer-a"* ]]
  grep -qx 'gh workflow run engine-sync.yml --repo example-org/consumer-b --ref develop -f released-version=1.2.3' "$FAKE_LOG"
  [ "$(out notified | jq -r 'length')" = 1 ]
}

@test "dispatch: without a token it refuses to run (the token is the only credential)" {
  GH_TOKEN="" run "$SCRIPTS/engine-notify.sh" dispatch
  [ "$status" -eq 1 ]
  [[ $output == *"GH_TOKEN"* ]]
  refute_grep '^gh ' "$FAKE_LOG"
}

# ---- G17 ---------------------------------------------------------------------------------------------------------------

@test "G17: a dispatch error that carries the token and an ARN never reaches the output or the summary" {
  FAKE_GH_WORKFLOW_FAIL=example-org/consumer-a FAKE_GH_LEAK_TOKEN=1 run "$SCRIPTS/engine-notify.sh" dispatch
  [ "$status" -eq 1 ]
  refute_leak "$output"
  refute_leak "$(cat "$GITHUB_STEP_SUMMARY")"
}

@test "an unknown subcommand is refused" {
  run "$SCRIPTS/engine-notify.sh" frobnicate
  [ "$status" -eq 1 ]
  [[ $output == *"unknown command"* ]]
}
