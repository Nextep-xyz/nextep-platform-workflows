#!/usr/bin/env bash
# ecs-deploy-mode=register-image (docs/specs/ecs-registrar-imagen/SPEC.md): puts the image that was just pushed into a NEW revision of the task
# definition of the service, points the service to it and waits for the rollout. The task definition is read from the service, so the IaC
# keeps owning its shape; only the image of the containers that use the pushed repository changes (sidecars are not touched).
# Env: AWS_REGION ECS_CLUSTER_PARAM ECS_SERVICE_PARAM (resolved SSM parameter names) IMAGE (registry/repository:tag, what build-push-image.sh printed)
# Idempotent: when every container of that repository already runs exactly IMAGE nothing is registered and the service is not updated; the wait still runs.
# The log carries only `family:revision` (the way back is `update-service --task-definition <that>`), never an ARN or an account id: AWS errors go through `sanitize`.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$here/lib/common.sh"
# shellcheck source=lib/safe-text.sh
source "$here/lib/safe-text.sh"
# shellcheck source=lib/sanitize.sh
source "$here/lib/sanitize.sh"
require_env AWS_REGION ECS_CLUSTER_PARAM ECS_SERVICE_PARAM IMAGE

fields_file="$here/lib/ecs-register-fields"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# aws_run <what> <aws args...>: runs the CLI, keeps stdout, and turns a failure into a sanitized message.
aws_run() {
  local what=$1 out
  shift
  if ! out="$(aws "$@" 2>"$work/err")"; then
    die "$what failed: $(sanitize "$(cat "$work/err")")"
  fi
  printf '%s' "$out"
}
# family:revision of a task definition ARN (the only form that is ever printed)
short() { printf '%s' "${1##*/}"; }

# --- the repository of the pushed image (tag and digest removed; a registry port is not a tag) --------------------------------
[[ $IMAGE =~ ^[A-Za-z0-9._:/@-]+$ ]] || die "invalid IMAGE for the ECS register-image mode"
repo_ref="${IMAGE%%@*}"
last="${repo_ref##*/}"
[[ $last == *:* ]] && repo_ref="${repo_ref%:*}"
repository="${repo_ref#*/}" # without the registry host: the name that is safe to print
[[ -n $repository && $repo_ref != "$repository" ]] || die "IMAGE has no registry and repository (expected <registry>/<repository>:<tag>)"

cluster="$(aws_run "reading the cluster name from '$ECS_CLUSTER_PARAM'" ssm get-parameter --region "$AWS_REGION" --name "$ECS_CLUSTER_PARAM" --query 'Parameter.Value' --output text)"
service="$(aws_run "reading the service name from '$ECS_SERVICE_PARAM'" ssm get-parameter --region "$AWS_REGION" --name "$ECS_SERVICE_PARAM" --query 'Parameter.Value' --output text)"

current_arn="$(aws_run "describe-services for $service" ecs describe-services --region "$AWS_REGION" --cluster "$cluster" --services "$service" \
  --query 'services[0].taskDefinition' --output text)"
[[ -n $current_arn && $current_arn != None ]] || die "service $service on $cluster was not found or has no task definition"
previous="$(short "$current_arn")"

aws_run "describe-task-definition $previous" ecs describe-task-definition --region "$AWS_REGION" --task-definition "$current_arn" --include TAGS \
  --output json >"$work/current.json"

# --- which containers use this repository, and do they already run this image ---------------------------------------------------
# A container belongs to the repository when its image, without tag and digest, is exactly the repository that was pushed.
matching="$(jq -r --arg repo "$repo_ref" '[.taskDefinition.containerDefinitions[] | select((.image | sub("@.*$"; "") | sub(":[^:/]*$"; "")) == $repo) | .name] | length' "$work/current.json")"
((matching > 0)) || die "no container of $previous uses the image repository '$repository': nothing was changed (is ecr-repository the one the task definition runs?)"
stale="$(jq -r --arg repo "$repo_ref" --arg image "$IMAGE" '[.taskDefinition.containerDefinitions[] | select((.image | sub("@.*$"; "") | sub(":[^:/]*$"; "")) == $repo) | select(.image != $image)] | length' "$work/current.json")"

new_short="$previous"
if ((stale == 0)); then
  log "task definition $previous already runs $repository with this image: no new revision"
else
  # The ALLOW list: only these fields reach register-task-definition. `tags` sits beside taskDefinition in the describe output.
  mapfile -t fields < <(sed -e 's/#.*$//' -e 's/[[:space:]]*$//' "$fields_file" | grep -v '^$')
  ((${#fields[@]} > 0)) || die "the field list '$fields_file' is empty"
  jq --arg repo "$repo_ref" --arg image "$IMAGE" --argjson fields "$(printf '%s\n' "${fields[@]}" | jq -R . | jq -s .)" '
    (.taskDefinition + {tags: (.tags // [])})
    | .containerDefinitions |= map(if ((.image | sub("@.*$"; "") | sub(":[^:/]*$"; "")) == $repo) then .image = $image else . end)
    | with_entries(select(.key as $k | $fields | index($k)))
    | if (.tags | length) == 0 then del(.tags) else . end' "$work/current.json" >"$work/register.json"

  new_arn="$(aws_run "register-task-definition for $previous" ecs register-task-definition --region "$AWS_REGION" --cli-input-json "file://$work/register.json" \
    --query 'taskDefinition.taskDefinitionArn' --output text)"
  new_short="$(short "$new_arn")"
  [[ $new_short =~ ^[A-Za-z0-9_-]+:[0-9]+$ ]] || die "register-task-definition returned an unexpected task definition after $previous"
  aws_run "update-service $service" ecs update-service --region "$AWS_REGION" --cluster "$cluster" --service "$service" --task-definition "$new_arn" \
    --query 'service.serviceName' --output text >/dev/null
  log "registered task definition $new_short (previous: $previous) with the new image for $repository"
fi

# --- wait for the rollout (bounded by the CLI: 40 attempts of 15 seconds), then check where the service ended up ------------------
if ! aws ecs wait services-stable --region "$AWS_REGION" --cluster "$cluster" --services "$service" 2>"$work/err"; then
  die "service $service did not become stable on $new_short (previous: $previous): $(sanitize "$(cat "$work/err")")"
fi
final_arn="$(aws_run "describe-services for $service" ecs describe-services --region "$AWS_REGION" --cluster "$cluster" --services "$service" \
  --query 'services[0].taskDefinition' --output text)"
final="$(short "$final_arn")"
# A deployment circuit breaker that rolls back leaves the service "stable" on the OLD revision: that is a failed deploy, not a green one.
[[ $final == "$new_short" ]] || die "service $service ended on $final, not on $new_short (previous: $previous): the rollout was rolled back or replaced"
log "service $service is stable on $new_short (previous: $previous)"
