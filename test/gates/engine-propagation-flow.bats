#!/usr/bin/env bats
# Flow invariants of the engine family (lego-engine-*), discovered on disk (docs/specs/propagacion-de-releases/SPEC.md section 3.2). The family is carved out of
# the cloud-free one BY NAME (gate_discover_engine_workflows); every gate fails when it finds no subject and is verified in red by test/bats/gates-red-engine.bats.
#   EP-FAMILY        every engine workflow has its contract, its composite and its script, and none of them is judged as a cloud-free workflow;
#   EP-PERM          exact permissions per job; the job names are a closed set (they are part of the required checks of every consumer);
#   EP-ORDER         resolve -> verify (only when something changed) -> commit; no always(), no continue-on-error; only `commit` serializes;
#   EP-NOCALLERCODE  the command of the consumer reaches ONE step of ONE job (`verify`), which holds no write permission; resolve and commit run no `run:` step;
#   EP-TOKEN         the App key feeds only the step that mints the token; the token feeds only the dispatch; nothing that looks like a PAT, anywhere;
#   EP-NOSECRET      notify declares exactly `app-private-key` (required); sync declares no secret;
#   EP-NOREWRITE     the scripts never force-push, delete, tag or release;
#   EP-TOOLCHAIN     pnpm-version (Q10) is declared like the deploy workflows declare it, in workflow and contract, and reaches only the setup-project steps;
#   EP-CALLER        the sandbox callers pin the reusable by an exact tag, grant the permissions of the callee's ceiling, pass nothing inherited and
#                    stay in parity with the contract (no input it does not declare, every required one present).

load 'lib/gates'

# the closed set of jobs of each engine workflow and the exact permissions each one holds
declare -gA EP_JOBS=(
  [lego-engine-notify]='notify'
  [lego-engine-sync]='resolve verify commit'
)
ep_permissions() { # ep_permissions <job> -> the exact permission object as compact JSON
  case "$1" in
    notify) echo '{"contents":"read"}' ;;
    resolve | verify) echo '{"contents":"read","id-token":"write"}' ;;
    commit) echo '{"actions":"write","contents":"write"}' ;;
    *) echo 'null' ;;
  esac
}

@test "EP-FAMILY: every engine workflow has its contract, its composite and its script, and none is discovered as a cloud-free workflow" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-FAMILY
  local workflows=("${GATE_SUBJECTS[@]}") wf name base cloudfree=()
  # discovery resets the violations: the cloud-free set is read first (it may be empty in a tree with only engine workflows)
  gate_discover_cloudfree_workflows EP-FAMILY 2>/dev/null && cloudfree=("${GATE_SUBJECTS[@]}")
  GATE_VIOLATIONS=()
  for wf in "${workflows[@]}"; do
    name="$(basename "$wf" .yml)"
    base="${name#lego-}"
    [[ -f $GATES_ROOT/contracts/$name.contract.yml ]] || gate_violation "$wf" "has no contract contracts/$name.contract.yml"
    [[ -f $GATES_ROOT/.github/actions/$base/action.yml ]] || gate_violation "$wf" "has no composite .github/actions/$base/action.yml (the scripts are only reachable through one)"
    [[ -f $GATES_ROOT/scripts/$base.sh ]] || gate_violation "$wf" "has no script scripts/$base.sh"
    [[ -n ${EP_JOBS[$name]:-} ]] || gate_violation "$wf" "is not in the closed list of engine workflows of this gate (EP_JOBS): declare it there and in the spec"
  done
  for wf in "${cloudfree[@]}"; do
    [[ $wf != */lego-engine-* ]] || gate_violation "$wf" "an engine workflow is being judged as a cloud-free workflow (the carve-out by name is broken)"
  done
  # a stale entry of the closed list is a gate that stopped looking at something
  for name in "${!EP_JOBS[@]}"; do
    [[ -f $GATES_ROOT/.github/workflows/$name.yml ]] || gate_violation ".github/workflows/$name.yml" "is in the EP_JOBS list of the gate but does not exist (stale entry)"
  done
  GATE_SUBJECTS=("${workflows[@]}")
  gate_finish EP-FAMILY
}

@test "EP-PERM: the jobs of an engine workflow are a closed set and each holds EXACTLY its permissions; no workflow-level permissions" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-PERM
  local wf json name job want got
  for wf in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$wf")"
    name="$(basename "$wf" .yml)"
    jq -e '.permissions == null' <<<"$json" >/dev/null || gate_violation "$wf" "workflow-level 'permissions:' is forbidden; declare them per job"
    while IFS= read -r job; do
      want="$(ep_permissions "$job")"
      if [[ $want == null || " ${EP_JOBS[$name]:-} " != *" $job "* ]]; then
        gate_violation "$wf" "job '$job' is not one of the jobs of $name ($(printf '%s' "${EP_JOBS[$name]:-none}")): job names are part of the required checks and are irreversible"
        continue
      fi
      got="$(jq -cS --arg j "$job" '.jobs[$j].permissions // null' <<<"$json")"
      [[ $got == "$want" ]] || gate_violation "$wf" "job '$job' must hold exactly $want (got $got)"
    done < <(jq -r '.jobs | keys[]' <<<"$json")
    for job in ${EP_JOBS[$name]:-}; do
      jq -e --arg j "$job" '.jobs | has($j)' <<<"$json" >/dev/null || gate_violation "$wf" "lacks the job '$job' (the closed set of $name is: ${EP_JOBS[$name]})"
    done
  done
  gate_finish EP-PERM
}

@test "EP-ORDER: resolve, then verify only when something changed, then commit; no always(), no continue-on-error; only commit serializes, never cancelling" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-ORDER
  local wf json job
  for wf in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$wf")"
    jq -e '[.. | strings | select(test("always\\(\\)"))] | length == 0' <<<"$json" >/dev/null ||
      gate_violation "$wf" "uses always(): a job of the engine family never runs after a failed one"
    jq -e '[.. | objects | select(has("continue-on-error"))] | length == 0' <<<"$json" >/dev/null ||
      gate_violation "$wf" "has continue-on-error: the gate, the commit and the dispatch fail for real"
    jq -e '[.jobs[] | .["runs-on"]] | all(. == "ubuntu-latest")' <<<"$json" >/dev/null || gate_violation "$wf" "a job does not run on ubuntu-latest"
    jq -e '.jobs | has("commit")' <<<"$json" >/dev/null || continue
    jq -e '.jobs.verify.needs == ["resolve"] or .jobs.verify.needs == "resolve"' <<<"$json" >/dev/null || gate_violation "$wf" "job verify must need exactly resolve"
    jq -e '(.jobs.verify.if // "") | contains("needs.resolve.outputs.changed == '"'true'"'")' <<<"$json" >/dev/null ||
      gate_violation "$wf" "job verify must run only when resolve says changed == 'true' (a noop does not pay for the gate of the consumer)"
    jq -e '(.jobs.commit.needs | sort) == ["resolve", "verify"]' <<<"$json" >/dev/null || gate_violation "$wf" "job commit must need exactly resolve and verify"
    jq -e '(.jobs.commit.if // "") | contains("needs.resolve.result == '"'success'"'") and contains("needs.verify.result == '"'success'"'") and contains("needs.verify.result == '"'skipped'"'") and contains("needs.resolve.outputs.changed == '"'false'"'")' <<<"$json" >/dev/null ||
      gate_violation "$wf" "job commit must run only when resolve succeeded and verify succeeded (or was skipped because nothing changed)"
    jq -e '.jobs.commit.concurrency | type == "object" and (.group | startswith("engine-sync-")) and (."cancel-in-progress" == false)' <<<"$json" >/dev/null ||
      gate_violation "$wf" "job commit needs an 'engine-sync-*' concurrency group with cancel-in-progress: false (got $(jq -c '.jobs.commit.concurrency' <<<"$json"))"
    for job in resolve verify; do
      jq -e --arg j "$job" '(.jobs[$j].concurrency // null) == null' <<<"$json" >/dev/null ||
        gate_violation "$wf" "job $job must not carry a concurrency group: a pending resolve or verify replaced by a newer run would show as cancelled; only commit serializes"
    done
  done
  gate_finish EP-ORDER
}

@test "EP-NOCALLERCODE: the command of the consumer reaches one step of the verify job; resolve and commit run no inline step and no composite that runs a caller command" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-NOCALLERCODE
  local wf json job
  for wf in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$wf")"
    while IFS= read -r job; do
      [[ $job != verify ]] || continue
      jq -e --arg j "$job" '.jobs[$j] | tostring | contains("inputs.verify-command") | not' <<<"$json" >/dev/null ||
        gate_violation "$wf" "job '$job' receives inputs.verify-command: the command of the consumer only reaches the verify job"
    done < <(jq -r '.jobs | keys[]' <<<"$json")
    # the verify job: the command only as the `verify-command` of the engine-sync step with command: verify
    jq -e '.jobs | has("verify")' <<<"$json" >/dev/null || continue
    jq -e '[.jobs.verify.steps[] | select(tostring | contains("inputs.verify-command"))] | length == 1 and all((.uses // "") | test("/actions/engine-sync@")) and all(.with.command == "verify") and all(.with["verify-command"] == "${{ inputs.verify-command }}")' <<<"$json" >/dev/null ||
      gate_violation "$wf" "inputs.verify-command must appear in exactly one step of the verify job: the engine-sync step with command: verify and with.verify-command"
    for job in resolve commit; do
      jq -e --arg j "$job" '[.jobs[$j].steps[] | select(has("run"))] | length == 0' <<<"$json" >/dev/null ||
        gate_violation "$wf" "job '$job' has an inline run: step; the logic lives in scripts/engine-sync.sh behind the composite"
      jq -e --arg j "$job" '[.jobs[$j].steps[].uses // ""] | any(test("/actions/(run-project-command|setup-project|quality-gate|infra-deploy|deploy-ecs|deploy-lambda|migrate|ssm-tunnel|post-deploy)@")) | not' <<<"$json" >/dev/null ||
        gate_violation "$wf" "job '$job' uses a composite that installs or runs the code of the consumer"
    done
    # a checkout that does not need to push must not keep the credential
    for job in resolve verify; do
      jq -e --arg j "$job" '[.jobs[$j].steps[] | select((.uses // "") | startswith("actions/checkout@")) | .with["persist-credentials"]] | length > 0 and all(. == false)' <<<"$json" >/dev/null ||
        gate_violation "$wf" "the checkout of job '$job' must set persist-credentials: false (only commit pushes)"
    done
    # the job that holds the registry login is the only one that may install the code of the consumer
    jq -e '[.jobs.verify.steps[].uses // ""] | any(test("/actions/setup-project@"))' <<<"$json" >/dev/null ||
      gate_violation "$wf" "job verify has no setup-project step: the command of the consumer would run without its toolchain"
  done
  gate_finish EP-NOCALLERCODE
}

@test "EP-TOKEN: the App key feeds only the step that mints the token, the token feeds only the dispatch, and nothing looks like a personal token" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-TOKEN
  local workflows=("${GATE_SUBJECTS[@]}") wf json id f files=()
  gate_discover EP-TOKEN .github/workflows .github/actions scripts contracts test/sandbox/callers -type f '(' -name 'lego-engine-*' -o -name 'engine-*' -o -path '.github/actions/engine-*/*' ')'
  files=("${GATE_SUBJECTS[@]}")
  GATE_VIOLATIONS=()
  for wf in "${workflows[@]}"; do
    json="$(gate_json "$wf")"
    jq -e '.jobs | has("notify")' <<<"$json" >/dev/null || {
      jq -e '[.. | strings | select(contains("app-private-key") or contains("steps.app-token"))] | length == 0' <<<"$json" >/dev/null ||
        gate_violation "$wf" "uses the App key or an App token but is not the notify workflow"
      continue
    }
    id="$(jq -r '[.jobs.notify.steps[] | select((.uses // "") | startswith("actions/create-github-app-token@")) | (.id // "")] | .[0] // empty' <<<"$json")"
    if [[ -z $id ]]; then
      gate_violation "$wf" "no step with an id uses actions/create-github-app-token: nothing mints the token of the dispatch"
      continue
    fi
    # the App key: only the private-key of the minting step
    jq -e '[.jobs.notify.steps[] | select(tostring | contains("secrets.app-private-key"))] | length == 1 and all((.uses // "") | startswith("actions/create-github-app-token@")) and all(.with["private-key"] == "${{ secrets.app-private-key }}") and all((del(.with["private-key"]) | tostring | contains("app-private-key")) | not)' <<<"$json" >/dev/null ||
      gate_violation "$wf" "the secret app-private-key must feed ONLY the private-key of the actions/create-github-app-token step"
    # the minted token: only the with.token of the dispatch step of the engine-notify composite
    jq -e --arg id "$id" '[.jobs.notify.steps[] | select(tostring | contains("steps." + $id + ".outputs.token"))] | length == 1 and all((.uses // "") | test("/actions/engine-notify@")) and all(.with.command == "dispatch") and all(.with.token == "${{ steps." + $id + ".outputs.token }}")' <<<"$json" >/dev/null ||
      gate_violation "$wf" "the token minted by step '$id' must feed ONLY the token input of the engine-notify step with command: dispatch"
    # what it mints: this owner, the repositories of the registry, and ONLY Actions: write
    jq -e --arg id "$id" '[.jobs.notify.steps[] | select(.id == $id) | .with | to_entries[] | select(.key | startswith("permission-")) | "\(.key)=\(.value)"] == ["permission-actions=write"]' <<<"$json" >/dev/null ||
      gate_violation "$wf" "the token of the dispatch must request exactly permission-actions: write and no other permission"
    jq -e --arg id "$id" '[.jobs.notify.steps[] | select(.id == $id) | .with | (.owner // "") , (.repositories // "")] | all(test("^\\$\\{\\{ steps\\.[a-z0-9-]+\\.outputs\\.(owner|repositories) \\}\\}$"))' <<<"$json" >/dev/null ||
      gate_violation "$wf" "owner and repositories of the token must come from the outputs of the validation of the registry, never from an input or a literal"
    # the validation of the registry runs BEFORE the token is minted
    jq -e --arg id "$id" '[.jobs.notify.steps[] | {u: (.uses // ""), c: (.with.command // ""), i: (.id // "")}] as $s | ([range(0; $s | length) | select($s[.].c == "validate" and ($s[.].u | test("/actions/engine-notify@")))] | first // -1) as $v | ([range(0; $s | length) | select($s[.].i == $id)] | first // -1) as $m | $v >= 0 and $m > $v' <<<"$json" >/dev/null ||
      gate_violation "$wf" "the registry must be validated (engine-notify, command: validate) BEFORE the token is minted"
  done
  # nothing that looks like a personal access token or an inherited secret in the family (workflows, composites, scripts, contracts)
  for f in "${files[@]}"; do
    if grep -vE '^[[:space:]]*#' "$GATES_ROOT/$f" | grep -qE 'ghp_|github_pat_|RELEASE_TOKEN|secrets:[[:space:]]*inherit|GITHUB_PAT|PERSONAL_ACCESS'; then
      gate_violation "$f" "mentions a personal access token or 'secrets: inherit': the only credential of the family is the token of a GitHub App minted per run"
    fi
  done
  GATE_SUBJECTS=("${workflows[@]}")
  gate_finish EP-TOKEN
}

@test "EP-NOSECRET: notify declares exactly the secret app-private-key (required); sync declares none and has no input that looks like a credential" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-NOSECRET
  local wf json name
  for wf in "${GATE_SUBJECTS[@]}"; do
    json="$(gate_json "$wf")"
    name="$(basename "$wf" .yml)"
    if [[ $name == lego-engine-notify ]]; then
      jq -e '(.on.workflow_call.secrets // {}) | keys == ["app-private-key"] and .["app-private-key"].required == true' <<<"$json" >/dev/null ||
        gate_violation "$wf" "must declare exactly one secret, app-private-key, required: true (got $(jq -c '.on.workflow_call.secrets // {}' <<<"$json"))"
    else
      jq -e '((.on.workflow_call.secrets // {}) | length) == 0' <<<"$json" >/dev/null ||
        gate_violation "$wf" "declares workflow_call secrets: the sync takes its role from OIDC and its token from the run"
    fi
    jq -e '(.on.workflow_call.inputs // {}) | keys | map(select(test("token|password|secret|credential|access-key|private-key"; "i"))) | length == 0' <<<"$json" >/dev/null ||
      gate_violation "$wf" "has an input that looks like a credential: a secret travels as a secret, never as an input"
    jq -e '(.on.workflow_call.inputs // {}) | keys | map(select(test("telemetry|environment|runner|force|skip"; "i"))) | length == 0' <<<"$json" >/dev/null ||
      gate_violation "$wf" "has an input named telemetry, environment, runner, force or skip: this family has none of those and nothing that weakens the gate"
  done
  gate_finish EP-NOSECRET
}

@test "EP-NOREWRITE: the scripts never force-push, delete, tag or release, and the push goes to HEAD:refs/heads/<branch>" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-NOREWRITE
  local workflows=("${GATE_SUBJECTS[@]}") name base f line n
  GATE_VIOLATIONS=()
  for f in "${workflows[@]}"; do
    name="$(basename "$f" .yml)"
    base="${name#lego-}"
    f="scripts/$base.sh"
    [[ -f $GATES_ROOT/$f ]] || { gate_violation "$f" "does not exist"; continue; }
    n=0
    while IFS= read -r line || [[ -n $line ]]; do
      n=$((n + 1))
      [[ $line =~ ^[[:space:]]*# ]] && continue
      if [[ $line =~ git.*push && $line =~ (--force|--force-with-lease|--delete|--mirror|[[:space:]]-f[[:space:]]|:refs/tags|--tags) ]]; then
        gate_violation "$f" "line $n force-pushes, deletes or pushes tags"
      fi
      [[ $line =~ git[[:space:]].*tag ]] && gate_violation "$f" "line $n touches a git tag: releases are cut by release.yml only"
      [[ $line =~ gh[[:space:]]+release || $line =~ --clobber ]] && gate_violation "$f" "line $n touches a GitHub release"
    done <"$GATES_ROOT/$f"
    if [[ $base == engine-sync ]]; then
      grep -qE 'push origin "HEAD:refs/heads/\$\{?[A-Za-z_]+\}?"|push origin HEAD:refs/heads/' "$GATES_ROOT/$f" ||
        gate_violation "$f" "the push must be 'git push origin HEAD:refs/heads/<branch>' (a push that names no branch could land anywhere)"
    fi
  done
  GATE_SUBJECTS=("${workflows[@]}")
  gate_finish EP-NOREWRITE
}

# the shape of the input pnpm-version as a workflow declares it (type, default, description) or `null` when it does not declare it
EP_PNPM_SHAPE='.on.workflow_call.inputs["pnpm-version"] // null | if . == null then null else {type, default, description} end'

@test "EP-TOOLCHAIN: pnpm-version is declared in the engine workflow and its contract exactly as the deploy workflows declare it, and the only thing that receives it is setup-project" {
  gate_require_tools yq jq
  gate_discover EP-TOOLCHAIN .github/actions -type f -path '*/setup-project/action.yml'
  local composites=("${GATE_SUBJECTS[@]}")
  gate_discover_deploy_workflows EP-TOOLCHAIN
  local reference=("${GATE_SUBJECTS[@]}")
  gate_discover_engine_workflows EP-TOOLCHAIN
  local workflows=("${GATE_SUBJECTS[@]}") shapes shape_ok=1 f wf name json got want found=0 job step value total via
  GATE_VIOLATIONS=()
  # The reference is what the deploy workflows already declare: the name is a contract (irreversible) and the text is COPIED, never reinvented. They must agree
  # among themselves, or there is no reference to copy.
  shapes="$(for f in "${reference[@]}"; do gate_json "$f" | jq -cS "$EP_PNPM_SHAPE"; done | sort -u)"
  if [[ -z $shapes || $shapes == null || $shapes == *$'\n'* ]]; then
    shape_ok=0
    gate_violation ".github/workflows" "every deploy workflow must declare pnpm-version with one and the same type, default and description (got: $(tr '\n' ' ' <<<"$shapes"))"
  fi
  # the single validation of the value is the composite: it hands the input verbatim to pnpm/action-setup, for every workflow alike
  for f in "${composites[@]}"; do
    json="$(gate_json "$f")"
    jq -e '(.inputs["pnpm-version"].default // null) == ""' <<<"$json" >/dev/null ||
      gate_violation "$f" "must declare the input pnpm-version with default \"\" (empty means the packageManager field of package.json)"
    jq -e '[.runs.steps[] | select((.uses // "") | test("^pnpm/action-setup@"))] | (length == 1) and all(.with.version == "${{ inputs.pnpm-version }}")' <<<"$json" >/dev/null ||
      gate_violation "$f" "must hand inputs.pnpm-version verbatim to its pnpm/action-setup step: that step is the only validation of the value, the same for every workflow"
  done
  for wf in "${workflows[@]}"; do
    json="$(gate_json "$wf")"
    name="$(basename "$wf" .yml)"
    # the subjects: the engine workflows that set a project up (today, the verify job of the sync)
    jq -e '[.jobs[].steps[]? | select((.uses // "") | test("/actions/setup-project@"))] | length > 0' <<<"$json" >/dev/null || continue
    found=$((found + 1))
    if ((shape_ok)); then
      got="$(jq -cS "$EP_PNPM_SHAPE" <<<"$json")"
      [[ $got == "$shapes" ]] || gate_violation "$wf" "must declare the input pnpm-version exactly as the deploy workflows do (want $shapes, got $got)"
      want="$(jq -cS '{type, default}' <<<"$shapes")"
      if [[ -f $GATES_ROOT/contracts/$name.contract.yml ]]; then
        got="$(gate_json "contracts/$name.contract.yml" | jq -cS '.inputs["pnpm-version"] // null | if . == null then null else {type, default} end')"
        [[ $got == "$want" ]] || gate_violation "contracts/$name.contract.yml" "must declare pnpm-version as $want (got $got)"
      fi
    fi
    # every setup-project step forwards it from the input: a consumer whose root is not Node has no packageManager field, so a step that forgets it fails before
    # the gate of the consumer runs
    while IFS=$'\t' read -r job step value; do
      [[ $value == '${{ inputs.pnpm-version }}' ]] ||
        gate_violation "$wf" "job '$job', step '$step': does not pass pnpm-version: \${{ inputs.pnpm-version }} to setup-project (got '${value:-<missing>}')"
    done < <(jq -r '.jobs | to_entries[] | .key as $j | (.value.steps // [])[] | select((.uses // "") | test("/actions/setup-project@")) | [$j, (.name // "?"), (.with["pnpm-version"] // "")] | @tsv' <<<"$json")
    # the value is validated BEFORE the project is set up: the engine-sync step with command: validate and the toolchain scope, in the same job, earlier than setup-project
    jq -e '[.jobs[] | select([.steps[]? | select((.uses // "") | test("/actions/setup-project@"))] | length > 0) | [.steps[] | {u: (.uses // ""), c: (.with.command // ""), k: ((.with.checks // "") | split(",")), p: (.with["pnpm-version"] // "")}] as $s | ([range(0; $s | length) | select($s[.].u | test("/actions/engine-sync@")) | select($s[.].c == "validate" and ($s[.].k | index("toolchain") != null) and $s[.].p == "${{ inputs.pnpm-version }}")] | first // -1) as $v | ([range(0; $s | length) | select($s[.].u | test("/actions/setup-project@"))] | first // -1) as $p | ($v >= 0 and $v < $p)] | length > 0 and all' <<<"$json" >/dev/null ||
      gate_violation "$wf" "a job that sets the project up must first validate pnpm-version (engine-sync, command: validate, checks with toolchain, pnpm-version: \${{ inputs.pnpm-version }}): an invalid value would reach pnpm/action-setup"
    # and nothing else receives it: every mention of the input is the pnpm-version of a setup-project step or of that validation
    total="$(jq '[.jobs | .. | strings | select(contains("inputs.pnpm-version"))] | length' <<<"$json")"
    via="$(jq '[.jobs[].steps[]? | select((.uses // "") | test("/actions/(setup-project|engine-sync)@")) | .with["pnpm-version"] // empty | select(contains("inputs.pnpm-version"))] | length' <<<"$json")"
    [[ $total == "$via" ]] || gate_violation "$wf" "inputs.pnpm-version reaches something other than the setup-project and engine-sync validate steps ($total mentions, $via of them there)"
  done
  ((found > 0)) || gate_fail "EP-TOOLCHAIN: no engine workflow with a setup-project step was found (a gate that finds nothing proves nothing)"
  GATE_SUBJECTS=("${workflows[@]}")
  gate_finish EP-TOOLCHAIN
}

@test "EP-CALLER: the sandbox callers of an engine workflow pin it by an exact tag, grant the ceiling of the callee and pass nothing inherited" {
  gate_require_tools yq jq
  gate_discover_engine_workflows EP-CALLER
  local workflows=("${GATE_SUBJECTS[@]}") wf name f json job want msg
  gate_discover EP-CALLER test/sandbox/callers -maxdepth 1 -type f -name '*.yml'
  local callers=("${GATE_SUBJECTS[@]}") found=0
  GATE_VIOLATIONS=()
  for wf in "${workflows[@]}"; do
    name="$(basename "$wf" .yml)"
    case "$name" in
      lego-engine-notify) want='{"contents":"read"}' ;;
      lego-engine-sync) want='{"actions":"write","contents":"write","id-token":"write"}' ;;
      *) gate_violation "$wf" "has no caller ceiling declared in this gate"; continue ;;
    esac
    for f in "${callers[@]}"; do
      grep -qE "uses:.*/$name\.yml@" "$GATES_ROOT/$f" || continue
      found=$((found + 1))
      json="$(gate_json "$f")"
      jq -e --arg n "$name" '[.jobs[] | select((.uses // "") | test("/" + $n + "\\.yml@")) | .uses] | all(test("@v[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<<"$json" >/dev/null ||
        gate_violation "$f" "the workflow $name must be pinned by an EXACT tag (@vX.Y.Z), never a branch, a SHA or the alias @vN: the role and the App key trust that file at that tag"
      while IFS= read -r job; do
        [[ "$(jq -cS --arg j "$job" '.jobs[$j].permissions // .permissions // {}' <<<"$json")" == "$want" ]] ||
          gate_violation "$f" "job '$job' calls $name and must grant exactly $want (got $(jq -c --arg j "$job" '.jobs[$j].permissions // .permissions // {}' <<<"$json"))"
        jq -e --arg j "$job" '(.jobs[$j].secrets // {}) | (type != "string")' <<<"$json" >/dev/null ||
          gate_violation "$f" "job '$job' passes 'secrets: inherit': pass the secret by name"
      done < <(jq -r --arg n "$name" '.jobs | to_entries[] | select((.value.uses // "") | test("/" + $n + "\\.yml@")) | .key' <<<"$json")
      jq -e '(.on | type == "object") and (.on | has("pull_request_target") | not) and (.on | has("pull_request") | not)' <<<"$json" >/dev/null ||
        gate_violation "$f" "a caller of $name must not run on pull_request or pull_request_target: it holds write permissions"
      # parity with the contract: an input the contract does not declare is an error of the caller at run time, and so is a required input left out
      if [[ -f $GATES_ROOT/contracts/$name.contract.yml ]]; then
        while IFS= read -r msg; do
          gate_violation "$f" "the caller of $name $msg"
        done < <(jq -r --argjson c "$(gate_json "contracts/$name.contract.yml")" --arg n "$name" '
          [.jobs[] | select((.uses // "") | test("/" + $n + "\\.yml@"))][] | (.with // {}) as $w
          | ((($w | keys) - ($c.inputs | keys)) | map("passes an input the contract does not declare: " + .)[]),
            ([$c.inputs | to_entries[] | select(.value.required == true and ($w[.key] == null)) | .key] | map("does not pass the required input: " + .)[])' <<<"$json")
      fi
      if [[ $name == lego-engine-sync ]]; then
        jq -e '(.on | has("workflow_dispatch")) and (.on | has("schedule")) and (.on.push == null)' <<<"$json" >/dev/null ||
          gate_violation "$f" "the caller of $name must fire on workflow_dispatch (the wake-up) and schedule (the reconciler), never on push"
        jq -e '[.jobs[] | select((.uses // "") | test("lego-engine-sync")) | .with.branch] | all(. != null and . != "")' <<<"$json" >/dev/null ||
          gate_violation "$f" "the caller of $name must name the branch (the ring) explicitly"
        jq -e '[.jobs[] | select((.uses // "") | test("lego-engine-sync")) | .with["role-arn"]] | all(. != null and test("^\\$\\{\\{ vars\\.[A-Z0-9_]+ \\}\\}$"))' <<<"$json" >/dev/null ||
          gate_violation "$f" "role-arn must come from a repository variable (\${{ vars.NAME }}), never a literal"
      else
        jq -e '[.jobs[] | select((.uses // "") | test("lego-engine-notify"))] | all((.needs // null) != null and ((.if // "") | contains("always()") | not))' <<<"$json" >/dev/null ||
          gate_violation "$f" "the notify job must need the job that publishes the release and never use always(): a failed publication notifies nobody"
        jq -e '[.jobs[] | select((.uses // "") | test("lego-engine-notify")) | .with["app-id"]] | all(. != null and test("^\\$\\{\\{ vars\\.[A-Z0-9_]+ \\}\\}$"))' <<<"$json" >/dev/null ||
          gate_violation "$f" "app-id must come from a repository variable (\${{ vars.NAME }}), never a literal"
        jq -e '[.jobs[] | select((.uses // "") | test("lego-engine-notify")) | .secrets["app-private-key"]] | all(. != null and test("^\\$\\{\\{ secrets\\.[A-Z0-9_]+ \\}\\}$"))' <<<"$json" >/dev/null ||
          gate_violation "$f" "app-private-key must come from a repository secret (\${{ secrets.NAME }}), never a literal"
      fi
    done
  done
  ((found > 0)) || gate_fail "EP-CALLER: no sandbox caller of an engine workflow was found (a gate that finds nothing proves nothing)"
  GATE_SUBJECTS=("${workflows[@]}")
  gate_finish EP-CALLER
}
