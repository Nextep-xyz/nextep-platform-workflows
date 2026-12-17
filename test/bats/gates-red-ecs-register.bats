#!/usr/bin/env bats
# The gates of the register-image mode (test/gates/ecs-register-image.bats), verified IN RED (same method as gates-red.bats): each test builds a broken tree under
# a temporary GATES_ROOT, runs the real gate against it and checks that it fails AND names the culprit file. The real tree is never touched.

load 'helpers'

setup() {
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$FX/.github/workflows" "$FX/.github/actions/deploy-ecs" "$FX/contracts" "$FX/scripts/lib"
  export GATES_ROOT="$FX"
  ACTION="$FX/.github/actions/deploy-ecs/action.yml"
}

red() { # red <expected fragment>
  run bats "$REPO_ROOT/test/gates/ecs-register-image.bats"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$1"* ]] || { echo "expected '$1' in:"; echo "$output"; return 1; }
}

@test "ER-WIRE, ER-WIRE-WF and ER-FIELDS fail with '0 subjects' on an empty tree (a gate that finds nothing proves nothing)" {
  local t
  for t in ER-WIRE ER-WIRE-WF ER-FIELDS; do
    run bats --filter "^$t:" "$REPO_ROOT/test/gates/ecs-register-image.bats"
    [ "$status" -ne 0 ]
    [[ "$output" == *"0 subjects discovered"* ]] || { echo "$t: $output"; return 1; }
  done
}

@test "ER-WIRE red: PUSH_LATEST not tied to the mode, steps without their if, an IMAGE that is not the build output and a changed default are named" {
  cat >"$ACTION" <<'YAML'
name: deploy-ecs
inputs:
  deploy-mode: { default: register-image }
  image-tag-prefix: { default: "dev-" }
  image-tag-sha-length: { default: "7" }
runs:
  using: composite
  steps:
    - name: Build and push the image
      shell: bash
      env:
        IMAGE_TAG: abc
      run: |
        "$SCRIPTS/build-push-image.sh"
    - name: Force
      shell: bash
      run: |
        "$SCRIPTS/ecs-deploy.sh"
    - name: Register
      shell: bash
      env:
        IMAGE: some-registry/some-repo:tag
      run: |
        "$SCRIPTS/ecs-register-image.sh"
YAML
  red ".github/actions/deploy-ecs/action.yml: the build step must set PUSH_LATEST from the mode"
  [[ "$output" == *".github/actions/deploy-ecs/action.yml: the register step must run only when inputs.deploy-mode == 'register-image'"* ]]
  [[ "$output" == *".github/actions/deploy-ecs/action.yml: the force-new-deployment step must run only when inputs.deploy-mode != 'register-image'"* ]]
  [[ "$output" == *".github/actions/deploy-ecs/action.yml: the register step must take IMAGE from the output of the build step"* ]]
  [[ "$output" == *".github/actions/deploy-ecs/action.yml: the defaults of deploy-mode, image-tag-prefix and image-tag-sha-length must be force-new-deployment, empty and 0"* ]]
}

@test "ER-WIRE red: a composite that no longer has the force step (the default mode was lost) is named" {
  cat >"$ACTION" <<'YAML'
name: deploy-ecs
runs:
  using: composite
  steps:
    - name: Build
      shell: bash
      run: |
        "$SCRIPTS/build-push-image.sh"
    - name: Register
      shell: bash
      run: |
        "$SCRIPTS/ecs-register-image.sh"
YAML
  red ".github/actions/deploy-ecs/action.yml: lacks a step"
}

@test "ER-WIRE-WF red: a workflow that does not pass the mode and the tag inputs, does not declare them, and whose contract lacks them is named" {
  cat >"$FX/.github/workflows/lego-aws-bad.yml" <<'YAML'
on:
  workflow_call:
    inputs:
      project: { type: string }
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: example-org/nextep-platform-workflows/.github/actions/deploy-ecs@main
        with:
          project: shop
YAML
  printf 'workflow: lego-aws-bad\ninputs:\n  project: {type: string}\n' >"$FX/contracts/lego-aws-bad.contract.yml"
  red ".github/workflows/lego-aws-bad.yml: the deploy-ecs step must pass 'deploy-mode' from"
  [[ "$output" == *".github/workflows/lego-aws-bad.yml: the deploy-ecs step must pass 'image-tag-sha-length'"* ]]
  [[ "$output" == *".github/workflows/lego-aws-bad.yml: the workflow does not declare the input 'ecs-image-tag-prefix'"* ]]
  [[ "$output" == *"contracts/lego-aws-bad.contract.yml: the contract does not declare the input 'ecs-deploy-mode'"* ]]
}

@test "ER-FIELDS red: a read-only field on the list, a missing field, a bad line and a script that does not read the file are named" {
  printf 'family\nrevision\ntaskDefinitionArn  # a comment does not hide it\nnot a field name\n' >"$FX/scripts/lib/ecs-register-fields"
  printf '#!/usr/bin/env bash\necho "a script with its own list"\n' >"$FX/scripts/ecs-register-image.sh"
  red "scripts/lib/ecs-register-fields: lists 'revision', a read-only field"
  [[ "$output" == *"scripts/lib/ecs-register-fields: lists 'taskDefinitionArn', a read-only field"* ]]
  [[ "$output" == *"scripts/lib/ecs-register-fields: does not list 'tags'"* ]]
  [[ "$output" == *"scripts/lib/ecs-register-fields: has a line that is not a single field name"* ]]
  [[ "$output" == *"scripts/ecs-register-image.sh: does not read scripts/lib/ecs-register-fields"* ]]
}
