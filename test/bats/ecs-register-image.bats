#!/usr/bin/env bats
# scripts/ecs-register-image.sh — ecs-deploy-mode=register-image (docs/specs/ecs-registrar-imagen/SPEC.md, guards ER-R, ER-W, ER-I, ER-T, ER-S),
# against the fake `aws` and a realistic describe-task-definition (test/fixtures/ecs): a sidecar, a repository whose name starts like the
# pushed one, tags, and every read-only field the real CLI returns.

load 'helpers'

setup() {
  export PATH="$BATS_TEST_DIRNAME/fakes:$PATH"
  export FAKE_LOG="$BATS_TEST_TMPDIR/calls.log"
  : >"$FAKE_LOG"
  export AWS_REGION=us-east-2
  export ECS_CLUSTER_PARAM=/shop/api/Dev/ecs-cluster-name ECS_SERVICE_PARAM=/shop/api/Dev/ecs-service-name
  ACCOUNT="$(printf '%012d' 7)"
  export ACCOUNT
  export IMAGE="$ACCOUNT.dkr.ecr.us-east-2.amazonaws.com/shop-api-dev:dev-9f8e7d6"
  export FAKE_ECS_TD_JSON="$REPO_ROOT/test/fixtures/ecs/describe-task-definition.json"
  export FAKE_ECS_STATE="$BATS_TEST_TMPDIR/state" FAKE_ECS_REGISTERED="$BATS_TEST_TMPDIR/registered.json"
}

READ_ONLY='["taskDefinitionArn","revision","status","requiresAttributes","compatibilities","registeredAt","registeredBy","deregisteredAt"]'

@test "ER-R: only the containers of the pushed repository get the new image; the sidecar and the repository that merely starts alike are untouched" {
  run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local f="$FAKE_ECS_REGISTERED"
  [ "$(jq -r '.containerDefinitions[] | select(.name == "api") | .image' "$f")" = "$IMAGE" ]
  [ "$(jq -r '.containerDefinitions[] | select(.name == "worker") | .image' "$f")" = "$IMAGE" ]
  [ "$(jq -r '.containerDefinitions[] | select(.name == "otel-collector") | .image' "$f")" = "public.ecr.aws/aws-observability/aws-otel-collector:v0.40.0" ]
  [ "$(jq -r '.containerDefinitions[] | select(.name == "migrator") | .image' "$f")" = "$ACCOUNT.dkr.ecr.us-east-2.amazonaws.com/shop-api-dev-migrator:dev-0a1b2c3" ]
  # nothing else of the containers changes
  [ "$(jq -c '[.containerDefinitions[] | del(.image)]' "$f")" = "$(sed "s/<ACCOUNT>/$ACCOUNT/g" "$FAKE_ECS_TD_JSON" | jq -c '[.taskDefinition.containerDefinitions[] | del(.image)]')" ]
}

@test "ER-R: the service is pointed to the new revision, then waited on; the log names only family:revision (previous and new)" {
  run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  grep -q "ecs update-service --region us-east-2 --cluster shop-cluster --service shop-service --task-definition arn:aws:ecs:us-east-2:$ACCOUNT:task-definition/shop-api:42" "$FAKE_LOG"
  ! grep -q 'force-new-deployment' "$FAKE_LOG"
  grep -q 'ecs wait services-stable --region us-east-2 --cluster shop-cluster --services shop-service' "$FAKE_LOG"
  [[ "$output" == *"registered task definition shop-api:42 (previous: shop-api:41)"* ]]
  [[ "$output" == *"service shop-service is stable on shop-api:42 (previous: shop-api:41)"* ]]
  # the order: register, update, wait
  [ "$(grep -n 'register-task-definition\|update-service\|ecs wait' "$FAKE_LOG" | sed 's/^[0-9]*:aws ecs //; s/ --region.*//' | paste -sd,)" = "register-task-definition,update-service,wait services-stable" ]
}

@test "ER-R: when no container runs the pushed repository it fails naming the repository (not the registry) and changes nothing" {
  export IMAGE="$ACCOUNT.dkr.ecr.us-east-2.amazonaws.com/shop-other-dev:dev-9f8e7d6"
  run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no container of shop-api:41 uses the image repository 'shop-other-dev'"* ]]
  ! grep -q 'register-task-definition\|update-service\|ecs wait' "$FAKE_LOG"
}

@test "ER-R: a registry with a port and an image pinned by digest are read as repository and tag, not as a tag" {
  sed "s#<ACCOUNT>.dkr.ecr.us-east-2.amazonaws.com#reg.example.com:5000#g" "$FAKE_ECS_TD_JSON" >"$BATS_TEST_TMPDIR/td.json"
  export FAKE_ECS_TD_JSON="$BATS_TEST_TMPDIR/td.json"
  export IMAGE="reg.example.com:5000/shop-api-dev:dev-9f8e7d6"
  run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.containerDefinitions[] | select(.name == "api") | .image' "$FAKE_ECS_REGISTERED")" = "$IMAGE" ]
  [ "$(jq -r '.containerDefinitions[] | select(.name == "migrator") | .image' "$FAKE_ECS_REGISTERED")" = "reg.example.com:5000/shop-api-dev-migrator:dev-0a1b2c3" ]
  # a container pinned by digest to the same repository is also replaced
  jq '.taskDefinition.containerDefinitions[0].image = "reg.example.com:5000/shop-api-dev@sha256:0000000000000000000000000000000000000000000000000000000000000000"' "$BATS_TEST_TMPDIR/td.json" >"$BATS_TEST_TMPDIR/td2.json"
  FAKE_ECS_TD_JSON="$BATS_TEST_TMPDIR/td2.json" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.containerDefinitions[0].image' "$FAKE_ECS_REGISTERED")" = "$IMAGE" ]
}

@test "ER-R: an IMAGE without a registry and a repository is refused without printing it" {
  IMAGE="shop-api-dev:dev-9f8e7d6" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"IMAGE has no registry and repository"* ]]
  [[ "$output" != *"shop-api-dev:dev-9f8e7d6"* ]]
}

# ---- ER-W: the allow list --------------------------------------------------------------------------------------------------------

@test "ER-W: no read-only field reaches register-task-definition and every field of the allow list that the task definition has is kept" {
  run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  local f="$FAKE_ECS_REGISTERED"
  jq -e --argjson ro "$READ_ONLY" '[keys[] | select(. as $k | $ro | index($k))] | length == 0' "$f" >/dev/null
  # only allow-listed keys
  local allowed
  allowed="$(sed -e 's/#.*$//' -e 's/[[:space:]]*$//' "$REPO_ROOT/scripts/lib/ecs-register-fields" | grep -v '^$' | jq -R . | jq -sc .)"
  jq -e --argjson a "$allowed" '[keys[] | select(. as $k | $a | index($k) | not)] | length == 0' "$f" >/dev/null
  # kept as they were
  local src
  src="$(sed "s/<ACCOUNT>/$ACCOUNT/g" "$FAKE_ECS_TD_JSON")"
  for k in family taskRoleArn executionRoleArn networkMode volumes placementConstraints requiresCompatibilities cpu memory runtimePlatform ephemeralStorage; do
    [ "$(jq -c --arg k "$k" '.[$k]' "$f")" = "$(jq -c --arg k "$k" '.taskDefinition[$k]' <<<"$src")" ] || { echo "field $k changed"; return 1; }
  done
  [ "$(jq -c '.tags' "$f")" = '[{"key":"project","value":"shop"},{"key":"environment","value":"dev"}]' ]
}

@test "ER-W: a task definition without tags registers without a tags field" {
  jq 'del(.tags)' "$FAKE_ECS_TD_JSON" >"$BATS_TEST_TMPDIR/notags.json"
  FAKE_ECS_TD_JSON="$BATS_TEST_TMPDIR/notags.json" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  jq -e 'has("tags") | not' "$FAKE_ECS_REGISTERED" >/dev/null
}

@test "ER-W: a field the CLI returns that is not on the allow list never reaches the register call (a future read-only field)" {
  jq '.taskDefinition.someFutureReadOnlyField = "x"' "$FAKE_ECS_TD_JSON" >"$BATS_TEST_TMPDIR/future.json"
  FAKE_ECS_TD_JSON="$BATS_TEST_TMPDIR/future.json" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  jq -e 'has("someFutureReadOnlyField") | not' "$FAKE_ECS_REGISTERED" >/dev/null
}

# ---- ER-I: idempotence -----------------------------------------------------------------------------------------------------------

@test "ER-I: when the task definition already runs exactly this image nothing is registered nor updated, and the wait still runs" {
  sed 's#shop-api-dev:dev-0a1b2c3#shop-api-dev:dev-9f8e7d6#g' "$FAKE_ECS_TD_JSON" >"$BATS_TEST_TMPDIR/same.json"
  FAKE_ECS_TD_JSON="$BATS_TEST_TMPDIR/same.json" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q 'register-task-definition\|update-service' "$FAKE_LOG"
  grep -q 'ecs wait services-stable' "$FAKE_LOG"
  [[ "$output" == *"task definition shop-api:41 already runs shop-api-dev with this image: no new revision"* ]]
  [[ "$output" == *"service shop-service is stable on shop-api:41"* ]]
}

@test "ER-I: a run after a partial failure (one container still on the old image) does register" {
  jq '(.taskDefinition.containerDefinitions[] | select(.name == "api") | .image) |= sub("dev-0a1b2c3"; "dev-9f8e7d6")' "$FAKE_ECS_TD_JSON" >"$BATS_TEST_TMPDIR/partial.json"
  FAKE_ECS_TD_JSON="$BATS_TEST_TMPDIR/partial.json" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  grep -q 'register-task-definition' "$FAKE_LOG"
}

# ---- ER-T: the rollout -----------------------------------------------------------------------------------------------------------

@test "ER-T: a service that does not become stable fails naming family:revision, previous and new, for the manual way back" {
  FAKE_ECS_WAIT_FAIL=1 run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"service shop-service did not become stable on shop-api:42 (previous: shop-api:41)"* ]]
}

@test "ER-T: a service that is stable but on the OLD revision (a circuit breaker rolled it back) is a failed deploy" {
  FAKE_ECS_ROLLBACK=1 run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"service shop-service ended on shop-api:41, not on shop-api:42 (previous: shop-api:41)"* ]]
}

# ---- ER-S: nothing that must not be printed ---------------------------------------------------------------------------------------

@test "ER-S: a successful run prints no ARN and no account id, even though the fake ARNs and the registry carry one" {
  run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"arn:"* ]]
  [[ "$output" != *"$ACCOUNT"* ]]
}

@test "ER-S: an AWS error that quotes the role ARN and the account is sanitized before it is printed, and the run stops there" {
  FAKE_ECS_REGISTER_ERROR="An error occurred (AccessDeniedException) when calling the RegisterTaskDefinition operation: User: arn:aws:sts::$ACCOUNT:assumed-role/shop-deploy/session is not authorized to perform: ecs:RegisterTaskDefinition" \
    run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"register-task-definition for shop-api:41 failed"* ]]
  [[ "$output" == *"arn-redacted"* ]]
  [[ "$output" != *"arn:aws"* ]]
  [[ "$output" != *"$ACCOUNT"* ]]
  ! grep -q 'update-service' "$FAKE_LOG"
}

@test "ER-S: an error reading the current task definition is sanitized and nothing is changed" {
  FAKE_ECS_DESCRIBE_ERROR="AccessDeniedException: User arn:aws:sts::$ACCOUNT:assumed-role/shop-deploy/session cannot describe" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"describe-task-definition shop-api:41 failed"* ]]
  [[ "$output" != *"$ACCOUNT"* ]]
  ! grep -q 'register-task-definition\|update-service' "$FAKE_LOG"
}

@test "ecs-register-image: a missing variable is named, and an unreadable cluster parameter stops before ECS is touched" {
  ECS_SERVICE_PARAM="" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ECS_SERVICE_PARAM"* ]]
  FAKE_MISSING="$ECS_CLUSTER_PARAM" run "$SCRIPTS/ecs-register-image.sh"
  [ "$status" -eq 1 ]
  ! grep -q 'aws ecs' "$FAKE_LOG"
}
