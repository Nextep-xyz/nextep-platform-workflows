#!/usr/bin/env bats
# G2 — least privilege: no workflow-level permissions, every job declares its own,
# `id-token: write` only in the jobs that assume the role (migration, deploy, infra-deploy, post-deploy), in the telemetry job
# with exact permissions (amendment of SPEC telemetria-dora 3.2), in `publish` of the package and image families (exact permissions too) and,
# with the conditions of the v1.5.0 amendment, in the quality-and-security-gate of the deploy family (registry login, read-only role);
# no `contents: write` -- except the `release` job of lego-package-release.yml (amendment of the cloud-free family, SPEC section 0 "Enmienda
# Paquetes por GitHub Release"), only with exactly {contents: write}; the cloud-free workflows (lego-* that are not lego-aws-*) hold no
# id-token at all. Discovery is every lego-*.yml: the gate sees a workflow whatever its family.

load 'lib/gates'

@test "G2: permissions are declared per job and id-token: write is confined to the jobs that assume the role" {
  gate_require_tools yq jq
  gate_discover_lego_workflows G2
  local wf json job
  for wf in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$wf")"
    jq -e '.permissions == null' <<<"$json" >/dev/null ||
      gate_violation "$wf" "workflow-level 'permissions:' is forbidden; declare them per job"
    while IFS= read -r job; do
      jq -e --arg j "$job" '.jobs[$j].permissions != null' <<<"$json" >/dev/null ||
        gate_violation "$wf" "job '$job' does not declare 'permissions:'"
    done < <(jq -r '.jobs | keys[]' <<<"$json")
    while IFS= read -r job; do
      # Engine family (lego-engine-*, docs/specs/propagacion-de-releases/SPEC.md D3 and H6): `resolve` holds id-token to assume the READ-ONLY ECR role (it
      # runs no code of the caller); `verify` holds it ONLY for the read-only registry login of setup-project (the same conditions as the amendment
      # of v1.5.0 below: no composite that assumes a role or deploys, registry-role-arn from the input in every setup-project). Nothing else.
      if [[ $(basename "$wf") == lego-engine-* ]]; then
        case "$job" in
          resolve | verify)
            jq -e --arg j "$job" '.jobs[$j].permissions == {"contents": "read", "id-token": "write"}' <<<"$json" >/dev/null ||
              gate_violation "$wf" "job '$job' may hold id-token: write only with exactly {contents: read, id-token: write} (got $(jq -c --arg j "$job" '.jobs[$j].permissions' <<<"$json"))"
            ;;&
          verify)
            jq -e '[.jobs.verify.steps[]? | select((.uses // "") | test("/actions/(aws-oidc|infra-deploy|deploy-ecs|deploy-lambda|migrate|ssm-tunnel|post-deploy|telemetry)@"))] | length == 0' <<<"$json" >/dev/null ||
              gate_violation "$wf" "job 'verify' has 'id-token: write' but uses a composite that assumes a role or deploys: it only ever holds the read-only registry role"
            jq -e --arg want '${{ inputs.registry-role-arn }}' '[.jobs.verify.steps[]? | select((.uses // "") | test("/actions/setup-project@"))] | (length > 0) and all(.with["registry-role-arn"] == $want)' <<<"$json" >/dev/null ||
              gate_violation "$wf" "job 'verify' has 'id-token: write' but its setup-project step does not take registry-role-arn from the workflow input: the permission exists only for the registry login"
            ;;
          resolve) ;;
          *) gate_violation "$wf" "job '$job' has 'id-token: write'; in the engine family only 'resolve' (read-only ECR role) and 'verify' (read-only registry login) may" ;;
        esac
        continue
      fi
      # Cloud-free family: no role is assumed and no token is minted, so no job may hold id-token at all.
      if [[ $(basename "$wf") != lego-aws-* ]]; then
        gate_violation "$wf" "job '$job' has 'id-token: write' but this is a cloud-free workflow (lego-* that is not lego-aws-*): it assumes no role and mints no token"
        continue
      fi
      case "$job" in
        database-migration | deploy | infra-deploy | post-deploy) ;;
        # Package and image families: `publish` assumes the publishing role. Allowed ONLY in lego-aws-package-*.yml and lego-aws-image-*.yml and with
        # exactly {contents: read, id-token: write} (it needs nothing else: no pull-requests, no writes).
        publish)
          [[ $(basename "$wf") == lego-aws-package-* || $(basename "$wf") == lego-aws-image-* ]] ||
            gate_violation "$wf" "job 'publish' has 'id-token: write' but this is not a package workflow (lego-aws-package-*.yml) nor an image workflow (lego-aws-image-*.yml)"
          jq -e '.jobs["publish"].permissions == {"contents": "read", "id-token": "write"}' <<<"$json" >/dev/null ||
            gate_violation "$wf" "job 'publish' may hold id-token: write only with exactly {contents: read, id-token: write} (got $(jq -c '.jobs["publish"].permissions' <<<"$json"))"
          ;;
        # G2 amendment (v1.5.0, SPEC section 0 "Enmienda Login del registry"): the quality-and-security-gate job of the DEPLOY family may
        # hold id-token: write so that setup-project can log in to the registry with a READ-ONLY role and install private packages. It is
        # not relaxed in general: exactly {contents: read, pull-requests: write (optional), id-token: write}; no step that assumes a
        # deploy role or deploys; and every setup-project step takes registry-role-arn from the workflow input (the permission exists
        # for that login and for nothing else). The trust policy of that role (repository + job_workflow_ref) is checked in iam-docs.bats.
        quality-and-security-gate)
          if [[ $(basename "$wf") == lego-aws-package-* || $(basename "$wf") == lego-aws-image-* ]]; then
            gate_violation "$wf" "job 'quality-and-security-gate' has 'id-token: write' but the gate of a package workflow holds no cloud credentials (GR-F1)"
            continue
          fi
          jq -e '.jobs["quality-and-security-gate"].permissions | ((keys - ["contents", "pull-requests", "id-token"]) | length == 0) and .contents == "read" and ((.["pull-requests"] // "write") == "write")' <<<"$json" >/dev/null ||
            gate_violation "$wf" "job 'quality-and-security-gate' has 'id-token: write' but its permissions are not exactly {contents: read, pull-requests: write (optional), id-token: write} (got $(jq -c '.jobs["quality-and-security-gate"].permissions' <<<"$json"))"
          jq -e '[.jobs["quality-and-security-gate"].steps[]? | select((.uses // "") | test("/actions/(aws-oidc|infra-deploy|deploy-ecs|deploy-lambda|migrate|ssm-tunnel|post-deploy|telemetry)@"))] | length == 0' <<<"$json" >/dev/null ||
            gate_violation "$wf" "job 'quality-and-security-gate' has 'id-token: write' but uses a composite that assumes a deploy role or deploys: the gate only ever holds the read-only registry role"
          jq -e --arg want '${{ inputs.registry-role-arn }}' '[.jobs["quality-and-security-gate"].steps[]? | select((.uses // "") | test("/actions/setup-project@"))] | (length > 0) and all(.with["registry-role-arn"] == $want)' <<<"$json" >/dev/null ||
            gate_violation "$wf" "job 'quality-and-security-gate' has 'id-token: write' but its setup-project step does not take registry-role-arn from the workflow input: the permission exists only for the registry login"
          ;;
        # G2 amendment (SPEC telemetria-dora 3.2): the telemetry job asks for an id-token to mint a token for the collector
        # (never for a cloud). It is allowed ONLY with exactly {contents: read, id-token: write}; G17/T8 fence what it runs.
        telemetry-phone-home)
          jq -e '.jobs["telemetry-phone-home"].permissions == {"contents": "read", "id-token": "write"}' <<<"$json" >/dev/null ||
            gate_violation "$wf" "job 'telemetry-phone-home' may hold id-token: write only with exactly {contents: read, id-token: write} (got $(jq -c '.jobs["telemetry-phone-home"].permissions' <<<"$json"))"
          ;;
        *) gate_violation "$wf" "job '$job' has 'id-token: write'; only the migration, deploy, infra-deploy and post-deploy jobs (telemetry-phone-home, publish in a package workflow and the registry-login gate job, with exact permissions) may" ;;
      esac
    done < <(jq -r '.jobs | to_entries[] | select(.value.permissions["id-token"]? == "write") | .key' <<<"$json")
    # G2 amendment (cloud-free family): the `release` job of lego-package-release.yml is the one job allowed `contents: write`, with exactly that
    # permission and nothing else. The gate job and every other job stay read-only; CF-REL (cloud-free.bats) fences what the release job runs.
    release_ok=""
    if [[ $(basename "$wf") == lego-package-release.yml ]]; then
      if jq -e '.jobs.release.permissions == {"contents": "write"}' <<<"$json" >/dev/null; then
        release_ok=release
      else
        gate_violation "$wf" "job 'release' may hold contents: write only with exactly {contents: write} (got $(jq -c '.jobs.release.permissions' <<<"$json"))"
      fi
    fi
    # G2 amendment (engine family): the `commit` job of lego-engine-sync.yml is the one job allowed `contents: write` AND `actions: write` (it pushes the new pin and
    # dispatches the deploy), with exactly those two and nothing else. It runs no code of the caller and holds no id-token (EP-NOCALLERCODE, EP-PERM). `actions: write`
    # is allowed nowhere else: before this amendment the gate did not look at it at all.
    if [[ $(basename "$wf") == lego-engine-sync.yml ]]; then
      if jq -e '.jobs.commit.permissions == {"contents": "write", "actions": "write"}' <<<"$json" >/dev/null; then
        release_ok=commit
      else
        gate_violation "$wf" "job 'commit' may hold contents: write and actions: write only with exactly {contents: write, actions: write} (got $(jq -c '.jobs.commit.permissions' <<<"$json"))"
      fi
    fi
    while IFS= read -r job; do
      gate_violation "$wf" "job '$job' holds 'actions: write': only the commit job of lego-engine-sync.yml may"
    done < <(jq -r --arg ok "$release_ok" '.jobs | to_entries[] | select(.key != $ok) | select(.value.permissions | type == "object" and .actions? == "write") | .key' <<<"$json")
    while IFS= read -r job; do
      gate_violation "$wf" "job '$job' grants write-all/read-all or contents: write"
    done < <(jq -r --arg ok "$release_ok" '.jobs | to_entries[] | select(.key != $ok) | select(.value.permissions == "write-all" or .value.permissions == "read-all" or .value.permissions.contents? == "write") | .key' <<<"$json")
  done
  gate_finish G2
}
