#!/usr/bin/env bats
# validate-inputs.sh and engine-sync.sh validate - the input pnpm-version (docs/specs/propagacion-de-releases/SPEC.md Q10). One rule for every workflow that sets a
# project up (scripts/lib/toolchain.sh): empty (the packageManager field of package.json) or a numeric pnpm version N, N.N or N.N.N. Anything else (a dist-tag, a
# range, a URL or a package spec) would reach pnpm/action-setup, which resolves it from the network.

load 'helpers'
load 'engine-helpers'

run_validate() { run "$SCRIPTS/validate-inputs.sh" "$1"; }

GOOD_PNPM=(10 10.4 10.4.1 9.15.0 "")
BAD_PNPM=(latest next-10 "^10" ">=9" "10.x" "9.4.1.2" v10 "10 " " 10" "10;echo-x" "github:example/pnpm" "https://example.test/pnpm.tgz" "../pnpm" "10.4.1-rc.1" "10,9")

@test "PNPM1: both deploy flows accept an empty, major, minor or exact pnpm-version" {
  local v
  for v in "${GOOD_PNPM[@]}"; do
    cicd_ecs_env
    export INPUT_PNPM_VERSION="$v"
    run_validate cicd
    [ "$status" -eq 0 ] || { echo "cicd '$v': $output"; return 1; }
    env_deploy_env
    export INPUT_PNPM_VERSION="$v"
    run_validate environment-deploy
    [ "$status" -eq 0 ] || { echo "environment-deploy '$v': $output"; return 1; }
  done
}

@test "PNPM1: both deploy flows refuse a tag, a range, a URL or a package spec, naming the input" {
  local v
  for v in "${BAD_PNPM[@]}"; do
    cicd_ecs_env
    export INPUT_PNPM_VERSION="$v"
    run_validate cicd
    [ "$status" -eq 1 ] || { echo "cicd accepted '$v'"; return 1; }
    [[ "$output" == *"input 'pnpm-version'"* ]] || { echo "cicd '$v': $output"; return 1; }
    env_deploy_env
    export INPUT_PNPM_VERSION="$v"
    run_validate environment-deploy
    [ "$status" -eq 1 ] || { echo "environment-deploy accepted '$v'"; return 1; }
    [[ "$output" == *"input 'pnpm-version'"* ]] || { echo "environment-deploy '$v': $output"; return 1; }
  done
}

@test "PNPM1: a hostile value is not echoed raw (no workflow command, no newline injected into the log)" {
  cicd_ecs_env
  export INPUT_PNPM_VERSION=$'1\n::set-output name=x::y'
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" != *$'\n::set-output'* ]]
}

@test "PNPM2: the engine sync validates the same values with the same rule (scope toolchain)" {
  sync_env
  local v
  for v in "${GOOD_PNPM[@]}"; do
    INPUT_PNPM_VERSION="$v" run "$SCRIPTS/engine-sync.sh" validate toolchain
    [ "$status" -eq 0 ] || { echo "engine-sync '$v': $output"; return 1; }
  done
  for v in "${BAD_PNPM[@]}"; do
    INPUT_PNPM_VERSION="$v" run "$SCRIPTS/engine-sync.sh" validate toolchain
    [ "$status" -eq 1 ] || { echo "engine-sync accepted '$v'"; return 1; }
    [[ "$output" == *"input 'pnpm-version'"* ]] || { echo "engine-sync '$v': $output"; return 1; }
  done
}

@test "PNPM2: the scope toolchain is checked by itself - the other scopes do not look at pnpm-version" {
  sync_env
  INPUT_PNPM_VERSION=latest run "$SCRIPTS/engine-sync.sh" validate source,deploy,registry,released
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "PNPM3: the deploy flows and the engine sync share ONE definition of the rule" {
  [ -f "$SCRIPTS/lib/toolchain.sh" ]
  grep -q 'lib/toolchain.sh' "$SCRIPTS/validate-inputs.sh"
  grep -q 'lib/toolchain.sh' "$SCRIPTS/engine-sync.sh"
}
