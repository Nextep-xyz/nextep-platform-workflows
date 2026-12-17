#!/usr/bin/env bats
# Invariants of the register-image mode of compute=ecs (docs/specs/ecs-registrar-imagen/SPEC.md section 3), discovered on disk:
#   ER-WIRE      every composite that runs ecs-register-image.sh builds with PUSH_LATEST tied to the mode (false in register-image), runs the
#                register step only in register-image and the force step only outside it, and hands the register step the image the build produced;
#   ER-WIRE-WF   every workflow that calls such a composite passes it the mode and both tag inputs from the inputs ecs-*, and its contract declares them;
#   ER-FIELDS    the allow list of the task definition fields has no read-only field and keeps the ones the design needs, and the script reads THAT file.

load 'lib/gates'

READ_ONLY_FIELDS="taskDefinitionArn revision status requiresAttributes compatibilities registeredAt registeredBy deregisteredAt"
REQUIRED_FIELDS="family taskRoleArn executionRoleArn networkMode containerDefinitions volumes placementConstraints requiresCompatibilities cpu memory pidMode ipcMode proxyConfiguration ephemeralStorage runtimePlatform inferenceAccelerators tags"

# the composites that run ecs-register-image.sh (a composite that does not mention it is not a subject of the wiring gate)
discover_register_composites() {
  gate_discover "$1" .github/actions -type f -name action.yml -exec grep -qF 'ecs-register-image.sh' '{}' ';'
}

@test "ER-WIRE: PUSH_LATEST follows the mode, the register and the force steps are mutually exclusive by mode, and the register step gets the image of the build" {
  gate_require_tools yq jq
  discover_register_composites ER-WIRE
  local f json b r d
  for f in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$f")"
    b="$(jq -r '[.runs.steps | to_entries[] | select((.value.run // "") | contains("build-push-image.sh")) | .key] | first // -1' <<<"$json")"
    r="$(jq -r '[.runs.steps | to_entries[] | select((.value.run // "") | contains("ecs-register-image.sh")) | .key] | first // -1' <<<"$json")"
    d="$(jq -r '[.runs.steps | to_entries[] | select((.value.run // "") | contains("ecs-deploy.sh")) | .key] | first // -1' <<<"$json")"
    if ((b < 0 || r < 0 || d < 0)); then
      gate_violation "$f" "lacks a step (indexes: build-push-image=$b ecs-register-image=$r ecs-deploy=$d): the composite must keep the default mode and offer register-image"
      continue
    fi
    ((b < r)) || gate_violation "$f" "the register step must run after the build step (build=$b, register=$r)"
    jq -e --argjson b "$b" '.runs.steps[$b].env.PUSH_LATEST // "" | (test("inputs\\.deploy-mode == .register-image.") and test("false"))' <<<"$json" >/dev/null ||
      gate_violation "$f" "the build step must set PUSH_LATEST from the mode ('false' when inputs.deploy-mode is register-image): that mode never pushes latest (got $(jq -c --argjson b "$b" '.runs.steps[$b].env.PUSH_LATEST' <<<"$json"))"
    jq -e --argjson r "$r" '.runs.steps[$r].if // "" | test("inputs\\.deploy-mode == .register-image.")' <<<"$json" >/dev/null ||
      gate_violation "$f" "the register step must run only when inputs.deploy-mode == 'register-image' (got $(jq -c --argjson r "$r" '.runs.steps[$r].if' <<<"$json"))"
    jq -e --argjson d "$d" '.runs.steps[$d].if // "" | test("inputs\\.deploy-mode != .register-image.")' <<<"$json" >/dev/null ||
      gate_violation "$f" "the force-new-deployment step must run only when inputs.deploy-mode != 'register-image' (got $(jq -c --argjson d "$d" '.runs.steps[$d].if' <<<"$json"))"
    jq -e --argjson r "$r" '.runs.steps[$r].env.IMAGE // "" | test("steps\\.[A-Za-z0-9_-]+\\.outputs\\.image")' <<<"$json" >/dev/null ||
      gate_violation "$f" "the register step must take IMAGE from the output of the build step (steps.<id>.outputs.image), not rebuild the name"
    jq -e '(.inputs["deploy-mode"].default // "") == "force-new-deployment" and (.inputs["image-tag-prefix"].default // "x") == "" and ((.inputs["image-tag-sha-length"].default // "x") | tostring) == "0"' <<<"$json" >/dev/null ||
      gate_violation "$f" "the defaults of deploy-mode, image-tag-prefix and image-tag-sha-length must be force-new-deployment, empty and 0: the mode that exists today must not change"
  done
  gate_finish ER-WIRE
}

@test "ER-WIRE-WF: a workflow that calls the ECS deploy composite passes the mode and both tag inputs from its own inputs, and its contract declares them" {
  gate_require_tools yq jq
  gate_discover ER-WIRE-WF .github/workflows -maxdepth 1 -type f -name 'lego-*.yml' -exec grep -qF '/actions/deploy-ecs@' '{}' ';'
  local wf json name pair key want
  for wf in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$wf")"
    name="$(basename "$wf" .yml)"
    for pair in deploy-mode:ecs-deploy-mode image-tag-prefix:ecs-image-tag-prefix image-tag-sha-length:ecs-image-tag-sha-length; do
      key="${pair%%:*}"
      want="${pair#*:}"
      jq -e --arg k "$key" --arg w "inputs.$want" '[.jobs[].steps[]? | select((.uses // "") | test("/actions/deploy-ecs@")) | .with[$k] // ""] | length > 0 and all(contains($w))' <<<"$json" >/dev/null ||
        gate_violation "$wf" "the deploy-ecs step must pass '$key' from '\${{ inputs.$want }}'"
      jq -e --arg w "$want" '.on.workflow_call.inputs | has($w)' <<<"$json" >/dev/null ||
        gate_violation "$wf" "the workflow does not declare the input '$want'"
      [[ -f $GATES_ROOT/contracts/$name.contract.yml ]] && yq -e ".inputs | has(\"$want\")" "$GATES_ROOT/contracts/$name.contract.yml" >/dev/null 2>&1 ||
        gate_violation "contracts/$name.contract.yml" "the contract does not declare the input '$want' (contract first: the gate G12 compares them)"
    done
  done
  gate_finish ER-WIRE-WF
}

@test "ER-FIELDS: the allow list of task definition fields has no read-only field and keeps the ones the design needs; the script reads that file" {
  gate_discover ER-FIELDS scripts/lib -type f -name 'ecs-register-fields'
  local f field fields
  for f in "${GATE_SUBJECTS[@]}"; do
    fields="$(sed -e 's/#.*$//' -e 's/[[:space:]]*$//' "$GATES_ROOT/$f" | grep -v '^$' || true)"
    for field in $READ_ONLY_FIELDS; do
      grep -qxF "$field" <<<"$fields" && gate_violation "$f" "lists '$field', a read-only field of a task definition: register-task-definition refuses it"
    done
    for field in $REQUIRED_FIELDS; do
      grep -qxF "$field" <<<"$fields" || gate_violation "$f" "does not list '$field': a task definition registered without it would silently drop that setting"
    done
    [[ -z "$(grep -vE '^[A-Za-z][A-Za-z0-9]*$' <<<"$fields" || true)" ]] || gate_violation "$f" "has a line that is not a single field name"
  done
  grep -qF 'lib/ecs-register-fields' "$GATES_ROOT/scripts/ecs-register-image.sh" ||
    gate_violation "scripts/ecs-register-image.sh" "does not read scripts/lib/ecs-register-fields: the allow list would live in two places"
  gate_finish ER-FIELDS
}
