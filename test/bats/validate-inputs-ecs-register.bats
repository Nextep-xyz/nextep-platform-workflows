#!/usr/bin/env bats
# validate-inputs.sh — the register-image mode of compute=ecs (docs/specs/ecs-registrar-imagen/SPEC.md, guards ER-V1 and ER-V2),
# and scripts/ecs-image-tag.sh, the one definition of the tag that both validate-inputs and the deploy use.

load 'helpers'

run_validate() { run "$SCRIPTS/validate-inputs.sh" "$1"; }

SHA=0123456789abcdef0123456789abcdef01234567

register_env() {
  cicd_ecs_env
  export INPUT_ECS_DEPLOY_MODE=register-image INPUT_ECS_IMAGE_TAG_PREFIX='{env}-' INPUT_ECS_IMAGE_TAG_SHA_LENGTH=7
}

# ---- ER-V1: the combinations --------------------------------------------------------------------------------------------------

@test "ER-V1: register-image with compute=ecs, a prefix and a sha length passes" {
  register_env
  run_validate cicd
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "ER-V1: register-image with the defaults of the two tag inputs (empty prefix, length 0) passes" {
  cicd_ecs_env
  export INPUT_ECS_DEPLOY_MODE=register-image INPUT_ECS_IMAGE_TAG_PREFIX="" INPUT_ECS_IMAGE_TAG_SHA_LENGTH=0
  run_validate cicd
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "ER-V1: the default mode with the default tag inputs passes, and the inputs may even be absent (callers of v2.4)" {
  cicd_ecs_env
  export INPUT_ECS_IMAGE_TAG_PREFIX="" INPUT_ECS_IMAGE_TAG_SHA_LENGTH=0
  run_validate cicd
  [ "$status" -eq 0 ]
  unset INPUT_ECS_IMAGE_TAG_PREFIX INPUT_ECS_IMAGE_TAG_SHA_LENGTH
  run_validate cicd
  [ "$status" -eq 0 ]
}

@test "ER-V1: an unknown ecs-deploy-mode is rejected naming the input (and so is an empty one)" {
  cicd_ecs_env
  export INPUT_ECS_DEPLOY_MODE=blue-green
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-deploy-mode' must be force-new-deployment or register-image (got 'blue-green')"* ]]
  export INPUT_ECS_DEPLOY_MODE=""
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-deploy-mode'"* ]]
}

@test "ER-V1: register-image is rejected with compute=lambda and with compute=static" {
  cicd_lambda_env
  export INPUT_ECS_DEPLOY_MODE=register-image
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-deploy-mode' register-image only applies when compute=ecs (got compute 'lambda')"* ]]
  static_cicd_env
  export INPUT_ECS_DEPLOY_MODE=register-image
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-deploy-mode' register-image only applies when compute=ecs (got compute 'static')"* ]]
}

@test "ER-V1: the prefix is rejected with force-new-deployment, naming the input" {
  cicd_ecs_env
  export INPUT_ECS_IMAGE_TAG_PREFIX='{env}-'
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-image-tag-prefix' only applies with ecs-deploy-mode=register-image"* ]]
}

@test "ER-V1: the sha length is rejected with force-new-deployment, naming the input" {
  cicd_ecs_env
  export INPUT_ECS_IMAGE_TAG_SHA_LENGTH=7
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-image-tag-sha-length' only applies with ecs-deploy-mode=register-image"* ]]
}

@test "ER-V1: every problem is reported, not only the first (lambda + register-image + prefix with a bad character)" {
  cicd_lambda_env
  export INPUT_ECS_DEPLOY_MODE=register-image INPUT_ECS_IMAGE_TAG_PREFIX='a/b-' INPUT_ECS_IMAGE_TAG_SHA_LENGTH=3
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"register-image only applies when compute=ecs"* ]]
  [[ "$output" == *"input 'ecs-image-tag-sha-length'"* ]]
}

# ---- ER-V2: the length and the resulting tag -----------------------------------------------------------------------------------

@test "ER-V2: the sha length accepts 7 and 40 and rejects 6, 41, a decimal, a negative and text" {
  register_env
  local ok bad
  for ok in 0 7 12 40; do
    export INPUT_ECS_IMAGE_TAG_SHA_LENGTH=$ok
    run_validate cicd
    [ "$status" -eq 0 ] || { echo "length $ok: $output"; return 1; }
  done
  for bad in 6 41 1 7.5 -7 abc 007 08; do
    export INPUT_ECS_IMAGE_TAG_SHA_LENGTH=$bad
    run_validate cicd
    [ "$status" -eq 1 ] || { echo "length $bad passed"; return 1; }
    [[ "$output" == *"input 'ecs-image-tag-sha-length' must be 0 (the full sha) or a whole number from 7 to 40 (got '$bad')"* ]] || { echo "$bad: $output"; return 1; }
  done
}

@test "ER-V2: a prefix with a character a tag cannot have is rejected naming the input and the tag it would produce" {
  register_env
  local bad
  for bad in 'a/b-' 'a b-' 'a:' '-dev-' '.dev-' 'dév-'; do
    export INPUT_ECS_IMAGE_TAG_PREFIX="$bad"
    run_validate cicd
    [ "$status" -eq 1 ] || { echo "prefix '$bad' passed"; return 1; }
    [[ "$output" == *"input 'ecs-image-tag-prefix' produces the image tag"* ]] || { echo "'$bad': $output"; return 1; }
  done
}

@test "ER-V2: a prefix that pushes the tag over 128 characters is rejected" {
  register_env
  export INPUT_ECS_IMAGE_TAG_PREFIX="$(printf 'p%.0s' {1..100})" INPUT_ECS_IMAGE_TAG_SHA_LENGTH=40
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-image-tag-prefix' produces the image tag"* ]]
}

@test "ER-V2: the prefix only admits the known placeholders, naming the placeholder and the input" {
  register_env
  export INPUT_ECS_IMAGE_TAG_PREFIX='{nope}-'
  run_validate cicd
  [ "$status" -eq 1 ]
  [[ "$output" == *"input 'ecs-image-tag-prefix': unknown placeholder '{nope}'"* ]]
  export INPUT_ECS_IMAGE_TAG_PREFIX='{project}-{stage}-{env}-{region}-'
  run_validate cicd
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# ---- ecs-image-tag.sh: the tag the deploy pushes ------------------------------------------------------------------------------

tag() { COMMIT_SHA=$SHA TPL_PROJECT=shop TPL_STAGE=Dev TPL_ENV=dev TPL_REGION=us-east-2 run "$SCRIPTS/ecs-image-tag.sh"; }

@test "ecs-image-tag: no prefix and no length is the full commit sha, exactly what force-new-deployment has always pushed" {
  IMAGE_TAG_PREFIX="" IMAGE_TAG_SHA_LENGTH="" tag
  [ "$status" -eq 0 ]
  [ "$output" = "$SHA" ]
  IMAGE_TAG_PREFIX="" IMAGE_TAG_SHA_LENGTH=0 tag
  [ "$output" = "$SHA" ]
}

@test "ecs-image-tag: the prefix is resolved and the sha is cut to the requested length" {
  IMAGE_TAG_PREFIX='{env}-' IMAGE_TAG_SHA_LENGTH=7 tag
  [ "$status" -eq 0 ]
  [ "$output" = "dev-0123456" ]
  IMAGE_TAG_PREFIX='{project}.{stage}_' IMAGE_TAG_SHA_LENGTH=40 tag
  [ "$output" = "shop.Dev_$SHA" ]
}

@test "ecs-image-tag: a commit sha that is not 40 hex characters is refused" {
  COMMIT_SHA=abc123 IMAGE_TAG_PREFIX="" IMAGE_TAG_SHA_LENGTH=0 TPL_PROJECT=shop TPL_STAGE=Dev TPL_ENV=dev TPL_REGION=us-east-2 run "$SCRIPTS/ecs-image-tag.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"COMMIT_SHA must be a full 40-hex"* ]]
}
