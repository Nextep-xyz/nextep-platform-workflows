#!/usr/bin/env bats
# scripts/engine-sync.sh (lego-engine-sync) with `aws`, `gh` and `git` fakes (docs/specs/propagacion-de-releases/SPEC.md section 3.1): guards G1-G9 and G17.
# `jq` stays the REAL one on purpose: it is the parser under test, and a fake jq would re-implement it. Everything is neutral (example-*): public repo.

load 'helpers'
load 'engine-helpers'

setup() {
  export PATH="$BATS_TEST_DIRNAME/fakes:$PATH"
  export FAKE_LOG="$BATS_TEST_TMPDIR/calls.log"
  : >"$FAKE_LOG"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/gh-output" GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/gh-summary"
  : >"$GITHUB_OUTPUT"
  : >"$GITHUB_STEP_SUMMARY"
  REPO="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO/infra"
  cd "$REPO"
  DATA="$REPO/infra/engine.ts"
  sync_env
  write_data 0.1.1 a
}

# ---- validate ----------------------------------------------------------------------------------------------------------

@test "validate: a valid call passes and prints neither the role nor the account" {
  run "$SCRIPTS/engine-sync.sh" validate
  [ "$status" -eq 0 ]
  refute_leak "$output"
}

@test "validate: every bad input is listed at once and a role that is not an ARN is refused WITHOUT echoing its value" {
  INPUT_ROLE_ARN=NOT-AN-ARN-SECRET-LOOKING INPUT_ECR_REPOSITORY='example-{env}' INPUT_AWS_REGION=mars INPUT_DATA_FILE=/etc/passwd \
    INPUT_DEPLOY_WORKFLOW='../evil.yml' INPUT_EXCLUDE_VERSIONS='not json' INPUT_RELEASED_VERSION=9.9 \
    run "$SCRIPTS/engine-sync.sh" validate
  [ "$status" -eq 1 ]
  local frag
  for frag in "input 'role-arn'" "input 'ecr-repository'" "input 'aws-region'" "input 'data-file' must be relative" "input 'deploy-workflow'" \
    "input 'exclude-versions'" "input 'released-version'"; do
    [[ $output == *"$frag"* ]] || { echo "missing '$frag' in: $output"; return 1; }
  done
  [[ $output != *"NOT-AN-ARN-SECRET-LOOKING"* ]]
}

@test "verify: an empty verify-command is refused (there is no 'no gate': the command is required)" {
  INPUT_VERIFY_COMMAND="" run "$SCRIPTS/engine-sync.sh" verify
  [ "$status" -eq 1 ]
  [[ $output == *"input 'verify-command'"* ]]
}

@test "validate: the registry login is all or nothing (one of the five inputs alone is refused, naming the ones that are missing)" {
  INPUT_REGISTRY_ROLE_ARN="arn:aws:iam::${ACCT}:role/example-registry-read" run "$SCRIPTS/engine-sync.sh" validate
  [ "$status" -eq 1 ]
  [[ $output == *"codeartifact-domain"* && $output == *"registry-scope"* ]]
}

# ---- G1: the event is only an alarm clock ------------------------------------------------------------------------------

@test "G1: the sync never takes the version from the event: released-version=9.9.9 and ECR says 0.2.0 -> the file ends in 0.2.0" {
  images '0.2.0=b' '0.1.1=a'
  INPUT_RELEASED_VERSION=9.9.9 run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out version)" = 0.2.0 ]
  [ "$(out digest)" = "$(dig b)" ]
  VERSION="$(out version)" DIGEST="$(out digest)" run "$SCRIPTS/engine-sync.sh" rewrite
  [ "$status" -eq 0 ]
  grep -qF "version: '0.2.0'" "$DATA"
  grep -qF "$(dig b)" "$DATA"
  refute_grep '9\.9\.9' "$DATA"
}

# ---- G2: only X.Y.Z tags are candidates --------------------------------------------------------------------------------

@test "G2: latest, 0.1, v0.1.0, 0.2.0-rc1 and untagged images are ignored; a tag list that mixes latest and X.Y.Z still counts for the X.Y.Z" {
  images 'latest=c' '0.1=d' 'v0.9.0=e' '0.8.0-rc1=f' '=1' 'latest,0.3.0=b' '0.1.5=a'
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out version)" = 0.3.0 ]
  [ "$(out digest)" = "$(dig b)" ]
}

@test "G2: with no X.Y.Z tag at all it fails with 'no candidate' and changes nothing" {
  images 'latest=c' '0.1=d' 'v0.9.0=e' '0.2.0-rc1=f' '=1'
  before="$(sha256sum "$DATA")"
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 1 ]
  [[ $output == *"no candidate version"* ]]
  [ "$(sha256sum "$DATA")" = "$before" ]
}

# ---- G3: numeric order and no downgrade --------------------------------------------------------------------------------

@test "G3: the order is numeric, not lexical (0.10.0 beats 0.9.0 and 0.2.0)" {
  images '0.9.0=a' '0.10.0=b' '0.2.0=c'
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out version)" = 0.10.0 ]
  [ "$(out decision)" = bumped ]
  [ "$(out changed)" = true ]
}

@test "G3: a latest lower than the current version is refused (refused-downgrade) and the file stays byte for byte" {
  write_data 0.5.0 a
  images '0.4.0=b' '0.3.0=c'
  before="$(sha256sum "$DATA")"
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 1 ]
  [[ $output == *"refused downgrade"* && $output == *"0.4.0"* && $output == *"0.5.0"* ]]
  [ "$(out decision)" = refused-downgrade ]
  [ "$(sha256sum "$DATA")" = "$before" ]
}

# ---- G4: strict edit of the data file ----------------------------------------------------------------------------------

@test "G4: zero or two matches of version or digest fail (naming which and how many) and the file is byte for byte the same" {
  local variant
  for variant in no-version two-versions no-digest two-digests; do
    write_data 0.1.1 a
    case $variant in
      no-version) sed -i "/version:/d" "$DATA" ;;
      two-versions) printf "const other = { version: '0.0.9' };\n" >>"$DATA" ;;
      no-digest) sed -i "/digest:/d" "$DATA" ;;
      two-digests) printf "const other = { digest: '%s' };\n" "$(dig c)" >>"$DATA" ;;
    esac
    before="$(sha256sum "$DATA")"
    VERSION=0.2.0 DIGEST="$(dig b)" run "$SCRIPTS/engine-sync.sh" rewrite
    [ "$status" -eq 1 ] || { echo "rewrite accepted: $variant"; return 1; }
    [[ $output == *"data-file"* ]] || { echo "did not name the data file ($variant): $output"; return 1; }
    [ "$(sha256sum "$DATA")" = "$before" ] || { echo "the file changed ($variant)"; return 1; }
    images '0.2.0=b'
    run "$SCRIPTS/engine-sync.sh" resolve
    [ "$status" -eq 1 ] || { echo "resolve accepted: $variant"; return 1; }
    [ "$(sha256sum "$DATA")" = "$before" ]
  done
}

@test "G4: a version or a digest that is not well formed is refused by rewrite before the file is touched" {
  before="$(sha256sum "$DATA")"
  VERSION=0.2 DIGEST="$(dig b)" run "$SCRIPTS/engine-sync.sh" rewrite
  [ "$status" -eq 1 ]
  VERSION=0.2.0 DIGEST=sha256:short run "$SCRIPTS/engine-sync.sh" rewrite
  [ "$status" -eq 1 ]
  [ "$(sha256sum "$DATA")" = "$before" ]
}

@test "G4: rewrite changes only the two values; everything else in the file is preserved" {
  printf "// header kept\nexport const engine = {\n  name: 'x',\n  version: '0.1.1', // pinned\n  digest: '%s',\n  other: 1,\n};\n" "$(dig a)" >"$DATA"
  VERSION=0.2.0 DIGEST="$(dig b)" run "$SCRIPTS/engine-sync.sh" rewrite
  [ "$status" -eq 0 ]
  run diff <(printf "// header kept\nexport const engine = {\n  name: 'x',\n  version: '0.2.0', // pinned\n  digest: '%s',\n  other: 1,\n};\n" "$(dig b)") "$DATA"
  [ "$status" -eq 0 ]
}

# ---- G5: no commit when the gate of the consumer is red ----------------------------------------------------------------

@test "G5: a verify-command that exits 1 fails the run naming the check and nothing is committed" {
  INPUT_VERIFY_COMMAND='exit 1' run "$SCRIPTS/engine-sync.sh" verify
  [ "$status" -eq 1 ]
  [[ $output == *"'verify-command' failed"* ]]
  refute_grep '^git commit\|^git push' "$FAKE_LOG"
}

@test "G5: a verify-command that passes is run once, as the caller wrote it" {
  INPUT_VERIFY_COMMAND='echo gate-ran >"$BATS_TEST_TMPDIR/gate.txt"' run "$SCRIPTS/engine-sync.sh" verify
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/gate.txt")" = gate-ran ]
}

# ---- G6: idempotence ----------------------------------------------------------------------------------------------------

@test "G6: the same latest twice gives ONE commit; the second run is a noop that commits nothing" {
  images '0.2.0=b' '0.1.1=a'
  cycle() {
    : >"$GITHUB_OUTPUT"
    "$SCRIPTS/engine-sync.sh" resolve || return 1
    VERSION="$(out version)" DIGEST="$(out digest)" PREVIOUS_VERSION="$(out previous-version)" "$SCRIPTS/engine-sync.sh" commit || return 1
  }
  run cycle
  [ "$status" -eq 0 ]
  [ "$(grep -c '^git commit\|^git -c [^ ]* commit' "$FAKE_LOG")" -eq 1 ]
  run cycle
  [ "$status" -eq 0 ]
  [ "$(grep -c '^git commit\|^git -c [^ ]* commit' "$FAKE_LOG")" -eq 1 ]
  [ "$(out decision)" = noop ]
  [ "$(out changed)" = false ]
}

# ---- G7: the ring is explicit -------------------------------------------------------------------------------------------

@test "G7: an empty branch, and a checkout that is on another branch, are refused BEFORE any call to AWS" {
  images '0.2.0=b'
  INPUT_BRANCH="" run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 1 ]
  [[ $output == *"input 'branch'"* ]]
  FAKE_GIT_BRANCH=feature-x run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 1 ]
  [[ $output == *"'feature-x'"* && $output == *"'develop'"* ]]
  refute_grep '^aws ' "$FAKE_LOG"
}

@test "G7: a branch with characters outside a branch name (or '..') is refused" {
  local b
  for b in 'a b' 'x;y' '../main' 'a..b' '-rf'; do
    INPUT_BRANCH="$b" run "$SCRIPTS/engine-sync.sh" validate
    [ "$status" -eq 1 ] || { echo "accepted '$b'"; return 1; }
  done
}

@test "G7: the commit goes to the branch and ONLY there (HEAD:refs/heads/<branch>, never --force); on another branch nothing is pushed" {
  VERSION=0.2.0 DIGEST="$(dig b)" PREVIOUS_VERSION=0.1.1 run "$SCRIPTS/engine-sync.sh" commit
  [ "$status" -eq 0 ]
  grep -qx 'git push origin HEAD:refs/heads/develop' "$FAKE_LOG"
  [ "$(grep -c '^git push' "$FAKE_LOG")" -eq 1 ]
  refute_grep 'force\|--delete\|:refs/tags' "$FAKE_LOG"
  : >"$FAKE_LOG"
  write_data 0.1.1 a
  FAKE_GIT_BRANCH=main VERSION=0.2.0 DIGEST="$(dig b)" PREVIOUS_VERSION=0.1.1 run "$SCRIPTS/engine-sync.sh" commit
  [ "$status" -eq 1 ]
  refute_grep '^git push\|commit' "$FAKE_LOG"
}

@test "commit: the message is 'chore: Bump the engine to X.Y.Z' and the body carries the previous version, the digest and the run" {
  INPUT_RELEASED_VERSION=0.2.0 VERSION=0.2.0 DIGEST="$(dig b)" PREVIOUS_VERSION=0.1.1 run "$SCRIPTS/engine-sync.sh" commit
  [ "$status" -eq 0 ]
  grep -q 'commit .*-m chore: Bump the engine to 0.2.0' "$FAKE_LOG"
  grep -q "$(dig b)" "$FAKE_LOG"
  grep -q '0.1.1' "$FAKE_LOG"
  grep -q 'https://git.example.com/example-org/consumer-a/actions/runs/42' "$FAKE_LOG"
  grep -q 'core.hooksPath=/dev/null' "$FAKE_LOG"
  [ "$(out committed)" = true ]
}

# ---- G8: exclude-versions ----------------------------------------------------------------------------------------------

@test "G8: the highest version is excluded -> the next one is taken and the decision is held" {
  images '0.3.0=c' '0.2.0=b' '0.1.1=a'
  INPUT_EXCLUDE_VERSIONS='["0.3.0"]' run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out version)" = 0.2.0 ]
  [ "$(out decision)" = held ]
  [ "$(out held-versions)" = 0.3.0 ]
  [ "$(out changed)" = true ]
}

@test "G8: an excluded version that is not the highest changes nothing; excluding everything is 'no candidate'" {
  images '0.3.0=c' '0.2.0=b'
  INPUT_EXCLUDE_VERSIONS='["0.2.0"]' run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out version)" = 0.3.0 ]
  [ "$(out decision)" = bumped ]
  INPUT_EXCLUDE_VERSIONS='["0.2.0","0.3.0"]' run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 1 ]
  [[ $output == *"no candidate version"* ]]
}

@test "resolve: the current version is the latest and the digest matches -> noop, and nothing is rewritten" {
  images '0.1.1=a'
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out decision)" = noop ]
  [ "$(out changed)" = false ]
  [ "$(out previous-version)" = 0.1.1 ]
}

@test "resolve: the same version with another digest in ECR is corrected to what ECR says (ECR is the source of truth)" {
  images '0.1.1=b'
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  [ "$(out decision)" = bumped ]
  [ "$(out changed)" = true ]
  [ "$(out digest)" = "$(dig b)" ]
}

@test "resolve: writes the decision, the versions and the digest to the summary" {
  images '0.2.0=b'
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  grep -q 'bumped' "$GITHUB_STEP_SUMMARY"
  grep -q '0.1.1' "$GITHUB_STEP_SUMMARY"
  grep -q '0.2.0' "$GITHUB_STEP_SUMMARY"
  grep -q "$(dig b)" "$GITHUB_STEP_SUMMARY"
}

# ---- G9: the digest is the one the release emits -----------------------------------------------------------------------

@test "G9: the digest of the sync is the digest lego-aws-image-publish emits for the same image (same describe-images)" {
  images '0.2.0=b'
  export FAKE_ECR_DIGEST="$(dig b)"
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 0 ]
  sync_digest="$(out digest)"
  : >"$GITHUB_OUTPUT"
  INPUTS_JSON="$(jq -n '{project: "shop", "ecr-repository": "example-engine", "aws-region": "us-east-2"}')" VERSION=0.2.0 REGISTRY=reg.example.com \
    run "$SCRIPTS/image-publish.sh" digest
  [ "$status" -eq 0 ]
  [ "$(out digest)" = "$sync_digest" ]
}

# ---- dispatch of the deploy ---------------------------------------------------------------------------------------------

@test "dispatch: after a commit it dispatches the deploy workflow on the branch with the token of the run" {
  COMMITTED=true run "$SCRIPTS/engine-sync.sh" dispatch
  [ "$status" -eq 0 ]
  grep -qx 'gh workflow run ci.yml --repo example-org/consumer-a --ref develop' "$FAKE_LOG"
  grep -q 'ci.yml' "$GITHUB_STEP_SUMMARY"
}

@test "dispatch: a noop re-dispatches only when the last run of the deploy workflow on HEAD did not succeed (and not while one is running)" {
  local case
  for case in 'completed success 0' 'in_progress - 0' 'queued - 0' 'completed failure 1' 'completed cancelled 1'; do
    read -r st concl want <<<"$case"
    [[ $concl != - ]] || concl=""
    : >"$FAKE_LOG"
    printf '[{"status":"%s","conclusion":"%s","url":"https://git.example.com/x/runs/1"}]' "$st" "$concl" >"$BATS_TEST_TMPDIR/runs.json"
    FAKE_GH_RUNS_JSON="$BATS_TEST_TMPDIR/runs.json" COMMITTED=false run "$SCRIPTS/engine-sync.sh" dispatch
    [ "$status" -eq 0 ]
    [ "$(grep -c '^gh workflow run' "$FAKE_LOG")" -eq "$want" ] || { echo "case '$case': $(cat "$FAKE_LOG")"; return 1; }
  done
  : >"$FAKE_LOG"
  COMMITTED=false run "$SCRIPTS/engine-sync.sh" dispatch # no run at all on HEAD
  [ "$status" -eq 0 ]
  [ "$(grep -c '^gh workflow run' "$FAKE_LOG")" -eq 1 ]
}

# ---- G17: errors do not leak internals ----------------------------------------------------------------------------------

@test "G17: an AWS failure that carries the role ARN, the account and a token never reaches the output or the summary" {
  export FAKE_ECR_ERROR="AccessDenied: User arn:aws:sts::${ACCT}:assumed-role/example-secret-role/x is not authorized (token $GH_TOKEN)"
  run "$SCRIPTS/engine-sync.sh" resolve
  [ "$status" -eq 1 ]
  [[ $output == *"could not read"* ]]
  refute_leak "$output"
  refute_leak "$(cat "$GITHUB_STEP_SUMMARY")"
}

@test "G17: a failed push and a failed dispatch do not leak the token or the ARN either" {
  FAKE_GIT_PUSH_FAIL=1 VERSION=0.2.0 DIGEST="$(dig b)" PREVIOUS_VERSION=0.1.1 run "$SCRIPTS/engine-sync.sh" commit
  [ "$status" -eq 1 ]
  [[ $output == *"push"* ]]
  refute_leak "$output"
  FAKE_GH_WORKFLOW_FAIL=example-org/consumer-a FAKE_GH_LEAK_TOKEN=1 COMMITTED=true run "$SCRIPTS/engine-sync.sh" dispatch
  [ "$status" -eq 1 ]
  refute_leak "$output"
  refute_leak "$(cat "$GITHUB_STEP_SUMMARY")"
}

@test "an unknown subcommand is refused" {
  run "$SCRIPTS/engine-sync.sh" frobnicate
  [ "$status" -eq 1 ]
  [[ $output == *"unknown command"* ]]
}
