#!/usr/bin/env bats
# The gates of the engine family, verified IN RED (same method as gates-red-image.bats): each test builds a broken tree under a temporary GATES_ROOT, runs the real
# gate against it and checks that it fails AND names the culprit file. The real tree is never touched. Fixtures are neutral (example-org, example-engine).

load 'helpers'

setup() {
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$FX/.github/workflows" "$FX/.github/actions/engine-sync" "$FX/.github/actions/engine-notify" "$FX/.github/actions/setup-project" "$FX/contracts" "$FX/docs" "$FX/scripts" "$FX/test/sandbox/callers"
  export GATES_ROOT="$FX"
  SYNC="$FX/.github/workflows/lego-engine-sync.yml"
  NOTIFY="$FX/.github/workflows/lego-engine-notify.yml"
}

red() { # red <gate file> <expected fragment>
  run bats "$REPO_ROOT/test/gates/$1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$2"* ]] || { echo "expected '$2' in:"; echo "$output"; return 1; }
}

@test "an engine gate fails with '0 subjects' when no lego-engine workflow exists" {
  local t
  for t in EP-FAMILY EP-PERM EP-ORDER EP-NOCALLERCODE EP-TOKEN EP-NOSECRET EP-NOREWRITE EP-TOOLCHAIN EP-CALLER; do
    run bats --filter "^$t:" "$REPO_ROOT/test/gates/engine-propagation-flow.bats"
    [ "$status" -ne 0 ]
    [[ "$output" == *"0 subjects discovered"* ]] || { echo "$t: $output"; return 1; }
  done
}

@test "EP-FAMILY red: a workflow without contract, composite and script, one outside the closed list, and a stale entry are named" {
  printf 'on: { workflow_call: {} }\njobs: { x: { runs-on: ubuntu-latest, permissions: { contents: read }, steps: [{ run: echo }] } }\n' >"$FX/.github/workflows/lego-engine-bad.yml"
  red engine-propagation-flow.bats "lego-engine-bad.yml: has no contract contracts/lego-engine-bad.contract.yml"
  [[ "$output" == *"lego-engine-bad.yml: has no composite .github/actions/engine-bad/action.yml"* ]]
  [[ "$output" == *"lego-engine-bad.yml: has no script scripts/engine-bad.sh"* ]]
  [[ "$output" == *"lego-engine-bad.yml: is not in the closed list of engine workflows of this gate"* ]]
  [[ "$output" == *"lego-engine-sync.yml: is in the EP_JOBS list of the gate but does not exist (stale entry)"* ]]
}

@test "EP-PERM red: wrong permissions, an extra permission, a job outside the closed set and workflow-level permissions are named" {
  cat >"$SYNC" <<'YAML'
on: { workflow_call: {} }
permissions: { contents: read }
jobs:
  resolve:
    runs-on: ubuntu-latest
    permissions: { contents: read }
    steps: [{ run: echo }]
  verify:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write, pull-requests: write }
    steps: [{ run: echo }]
  commit:
    runs-on: ubuntu-latest
    permissions: { contents: write }
    steps: [{ run: echo }]
  deploy:
    runs-on: ubuntu-latest
    permissions: { contents: read }
    steps: [{ run: echo }]
YAML
  red engine-propagation-flow.bats "lego-engine-sync.yml: workflow-level 'permissions:' is forbidden"
  [[ "$output" == *"lego-engine-sync.yml: job 'resolve' must hold exactly"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'verify' must hold exactly"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'commit' must hold exactly"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'deploy' is not one of the jobs of lego-engine-sync"* ]]
}

@test "EP-ORDER red: always(), continue-on-error, a verify that always runs, a commit that does not need both, no serialization and a cancelling one are named" {
  cat >"$SYNC" <<'YAML'
on: { workflow_call: {} }
jobs:
  resolve:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    concurrency: { group: whatever, cancel-in-progress: false }
    steps: [{ run: echo }]
  verify:
    needs: [resolve]
    if: ${{ always() }}
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps: [{ run: echo, continue-on-error: true }]
  commit:
    needs: [verify]
    runs-on: ubuntu-latest
    permissions: { contents: write, actions: write }
    concurrency: { group: other, cancel-in-progress: true }
    steps: [{ run: echo }]
YAML
  red engine-propagation-flow.bats "lego-engine-sync.yml: uses always()"
  [[ "$output" == *"lego-engine-sync.yml: has continue-on-error"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job verify must run only when resolve says changed == 'true'"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job commit must need exactly resolve and verify"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job commit must run only when resolve succeeded and verify succeeded"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job commit needs an 'engine-sync-*' concurrency group with cancel-in-progress: false"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job resolve must not carry a concurrency group"* ]]
}

@test "EP-NOCALLERCODE red: the command reaching resolve, an inline step in commit, a composite that installs the consumer and a checkout that keeps the credential are named" {
  cat >"$SYNC" <<'YAML'
on: { workflow_call: {} }
jobs:
  resolve:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
      - uses: example-org/nextep-platform-workflows/.github/actions/engine-sync@main
        with: { command: resolve, verify-command: "${{ inputs.verify-command }}" }
  verify:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with: { persist-credentials: true }
      - run: ${{ inputs.verify-command }}
  commit:
    runs-on: ubuntu-latest
    permissions: { contents: write, actions: write }
    steps:
      - uses: example-org/nextep-platform-workflows/.github/actions/setup-project@main
      - run: echo inline
YAML
  red engine-propagation-flow.bats "lego-engine-sync.yml: job 'resolve' receives inputs.verify-command"
  [[ "$output" == *"lego-engine-sync.yml: inputs.verify-command must appear in exactly one step of the verify job"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'commit' has an inline run: step"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'commit' uses a composite that installs or runs the code of the consumer"* ]]
  [[ "$output" == *"lego-engine-sync.yml: the checkout of job 'resolve' must set persist-credentials: false"* ]]
  [[ "$output" == *"lego-engine-sync.yml: the checkout of job 'verify' must set persist-credentials: false"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job verify has no setup-project step"* ]]
}

@test "EP-TOKEN red: the App key in a run, the token in an env, another permission, a literal repository list, a validation after the mint and a PAT in a script are named" {
  cat >"$NOTIFY" <<'YAML'
on:
  workflow_call:
    secrets: { app-private-key: { required: true } }
jobs:
  notify:
    runs-on: ubuntu-latest
    permissions: { contents: read }
    steps:
      - id: app-token
        uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510
        with:
          app-id: "1"
          private-key: ${{ secrets.app-private-key }}
          owner: example-org
          repositories: consumer-a
          permission-actions: write
          permission-contents: write
      - run: echo "${{ secrets.app-private-key }}"
        env: { GH_TOKEN: "${{ steps.app-token.outputs.token }}" }
      - uses: example-org/nextep-platform-workflows/.github/actions/engine-notify@main
        with: { command: validate }
YAML
  printf '#!/usr/bin/env bash\nTOKEN=ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE0001\n' >"$FX/scripts/engine-notify.sh"
  red engine-propagation-flow.bats "lego-engine-notify.yml: the secret app-private-key must feed ONLY the private-key of the actions/create-github-app-token step"
  [[ "$output" == *"lego-engine-notify.yml: the token minted by step 'app-token' must feed ONLY the token input of the engine-notify step with command: dispatch"* ]]
  [[ "$output" == *"lego-engine-notify.yml: the token of the dispatch must request exactly permission-actions: write and no other permission"* ]]
  [[ "$output" == *"lego-engine-notify.yml: owner and repositories of the token must come from the outputs of the validation of the registry"* ]]
  [[ "$output" == *"lego-engine-notify.yml: the registry must be validated (engine-notify, command: validate) BEFORE the token is minted"* ]]
  [[ "$output" == *"scripts/engine-notify.sh: mentions a personal access token or 'secrets: inherit'"* ]]
}

@test "EP-TOKEN red: the App key or an App token in a workflow that is not notify is named" {
  printf 'on: { workflow_call: {} }\njobs: { commit: { runs-on: ubuntu-latest, permissions: { contents: write, actions: write }, steps: [{ run: echo, env: { K: "${{ secrets.app-private-key }}" } }] } }\n' >"$SYNC"
  red engine-propagation-flow.bats "lego-engine-sync.yml: uses the App key or an App token but is not the notify workflow"
}

@test "EP-NOSECRET red: a secret in the sync, a wrong secret in notify and credential, telemetry or skip inputs are named" {
  cat >"$SYNC" <<'YAML'
on:
  workflow_call:
    inputs:
      access-token: { type: string }
      skip-verify: { type: boolean }
    secrets: { NPM_TOKEN: { required: false } }
jobs: { commit: { runs-on: ubuntu-latest, permissions: { contents: write, actions: write }, steps: [{ run: echo }] } }
YAML
  cat >"$NOTIFY" <<'YAML'
on:
  workflow_call:
    secrets: { app-private-key: { required: false }, other: { required: true } }
jobs: { notify: { runs-on: ubuntu-latest, permissions: { contents: read }, steps: [{ run: echo }] } }
YAML
  red engine-propagation-flow.bats "lego-engine-sync.yml: declares workflow_call secrets"
  [[ "$output" == *"lego-engine-sync.yml: has an input that looks like a credential"* ]]
  [[ "$output" == *"lego-engine-sync.yml: has an input named telemetry, environment, runner, force or skip"* ]]
  [[ "$output" == *"lego-engine-notify.yml: must declare exactly one secret, app-private-key, required: true"* ]]
}

@test "EP-NOREWRITE red: a force push, a push of tags, a git tag, a release and a push that names no branch are named" {
  printf 'on: { workflow_call: {} }\njobs: { commit: { runs-on: ubuntu-latest, permissions: { contents: write, actions: write }, steps: [{ run: echo }] } }\n' >"$SYNC"
  printf '#!/usr/bin/env bash\n# git push --force is fine in a comment\ngit push --force origin HEAD:refs/heads/x\ngit push origin --tags\ngit tag v1\ngh release create v1\ngit push origin HEAD\n' >"$FX/scripts/engine-sync.sh"
  red engine-propagation-flow.bats "scripts/engine-sync.sh: line 3 force-pushes, deletes or pushes tags"
  [[ "$output" == *"scripts/engine-sync.sh: line 4 force-pushes, deletes or pushes tags"* ]]
  [[ "$output" == *"scripts/engine-sync.sh: line 5 touches a git tag"* ]]
  [[ "$output" == *"scripts/engine-sync.sh: line 6 touches a GitHub release"* ]]
  [[ "$output" == *"scripts/engine-sync.sh: the push must be 'git push origin HEAD:refs/heads/<branch>'"* ]]
  [[ "$output" != *"scripts/engine-sync.sh: line 2 "* ]]
}

@test "EP-CALLER red: a caller on a pull request, pinned to a branch, with the wrong permissions, a literal role, inherited secrets and no branch is named" {
  printf 'on: { workflow_call: {} }\njobs: { commit: { runs-on: ubuntu-latest, permissions: { contents: write, actions: write }, steps: [{ run: echo }] } }\n' >"$SYNC"
  cat >"$FX/test/sandbox/callers/engine-sync-bad.yml" <<'YAML'
on:
  pull_request:
  push:
permissions: { contents: write }
jobs:
  sync:
    uses: example-org/nextep-platform-workflows/.github/workflows/lego-engine-sync.yml@main
    with:
      role-arn: arn:aws:iam::<ACCOUNT>:role/literal
    secrets: inherit
YAML
  red engine-propagation-flow.bats "engine-sync-bad.yml: the workflow lego-engine-sync must be pinned by an EXACT tag"
  [[ "$output" == *"engine-sync-bad.yml: job 'sync' calls lego-engine-sync and must grant exactly"* ]]
  [[ "$output" == *"engine-sync-bad.yml: job 'sync' passes 'secrets: inherit'"* ]]
  [[ "$output" == *"engine-sync-bad.yml: a caller of lego-engine-sync must not run on pull_request or pull_request_target"* ]]
  [[ "$output" == *"engine-sync-bad.yml: the caller of lego-engine-sync must fire on workflow_dispatch"* ]]
  [[ "$output" == *"engine-sync-bad.yml: the caller of lego-engine-sync must name the branch"* ]]
  [[ "$output" == *"engine-sync-bad.yml: role-arn must come from a repository variable"* ]]
}

@test "EP-CALLER red: a notify caller that does not need the publishing job, uses always(), or has a literal App id and key is named" {
  printf 'on: { workflow_call: {} }\njobs: { notify: { runs-on: ubuntu-latest, permissions: { contents: read }, steps: [{ run: echo }] } }\n' >"$NOTIFY"
  cat >"$FX/test/sandbox/callers/engine-notify-bad.yml" <<'YAML'
on:
  push:
    tags: ["v*"]
permissions: { contents: read }
jobs:
  notify:
    if: ${{ always() }}
    permissions: { contents: read }
    uses: example-org/nextep-platform-workflows/.github/workflows/lego-engine-notify.yml@v2.2.0
    with:
      app-id: "12345"
    secrets:
      app-private-key: literal-key
YAML
  red engine-propagation-flow.bats "engine-notify-bad.yml: the notify job must need the job that publishes the release and never use always()"
  [[ "$output" == *"engine-notify-bad.yml: app-id must come from a repository variable"* ]]
  [[ "$output" == *"engine-notify-bad.yml: app-private-key must come from a repository secret"* ]]
}

@test "G2 red (engine amendment): an id-token in a job outside resolve and verify, a verify that assumes a role, actions: write outside commit and a commit with extra permissions are named" {
  cat >"$SYNC" <<'YAML'
on: { workflow_call: {} }
jobs:
  resolve:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps: [{ run: echo }]
  verify:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps:
      - uses: example-org/nextep-platform-workflows/.github/actions/aws-oidc@main
      - uses: example-org/nextep-platform-workflows/.github/actions/setup-project@main
        with: { registry-role-arn: "literal" }
  other:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps: [{ run: echo }]
  trigger:
    runs-on: ubuntu-latest
    permissions: { contents: read, actions: write }
    steps: [{ run: echo }]
  commit:
    runs-on: ubuntu-latest
    permissions: { contents: write, actions: write, pull-requests: write }
    steps: [{ run: echo }]
YAML
  red permissions.bats "lego-engine-sync.yml: job 'verify' has 'id-token: write' but uses a composite that assumes a role or deploys"
  [[ "$output" == *"lego-engine-sync.yml: job 'verify' has 'id-token: write' but its setup-project step does not take registry-role-arn from the workflow input"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'other' has 'id-token: write'; in the engine family only 'resolve'"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'trigger' holds 'actions: write': only the commit job of lego-engine-sync.yml may"* ]]
  [[ "$output" == *"lego-engine-sync.yml: job 'commit' may hold contents: write and actions: write only with exactly"* ]]
}

@test "G2 red (engine amendment): an engine workflow cannot ride the cloud-free exception, and the cloud-free gates leave it alone" {
  # the same bad file under a cloud-free name IS judged as cloud-free (id-token forbidden); under lego-engine-* it is judged by the engine rules instead
  printf 'on: { workflow_call: {} }\njobs: { resolve: { runs-on: ubuntu-latest, permissions: { contents: read, id-token: write }, steps: [{ run: echo }] } }\n' >"$FX/.github/workflows/lego-other-thing.yml"
  red permissions.bats "lego-other-thing.yml: job 'resolve' has 'id-token: write' but this is a cloud-free workflow"
  rm "$FX/.github/workflows/lego-other-thing.yml"
  printf 'on: { workflow_call: {} }\njobs: { resolve: { runs-on: ubuntu-latest, permissions: { contents: read, id-token: write }, steps: [{ run: echo }] } }\n' >"$SYNC"
  run bats "$REPO_ROOT/test/gates/permissions.bats"
  [[ "$output" != *"is a cloud-free workflow"* ]]
}

@test "the gates that discover every .github file see an engine workflow too: an inline interpolation of an input and an unpinned third-party action are named" {
  cat >"$SYNC" <<'YAML'
on: { workflow_call: {} }
jobs:
  commit:
    runs-on: ubuntu-latest
    permissions: { contents: write, actions: write }
    steps:
      - uses: someone/some-action@v1
      - run: echo "${{ inputs.branch }}"
YAML
  red no-interpolation-in-run.bats "lego-engine-sync.yml"
  red pinned-actions.bats "lego-engine-sync.yml"
}

# ---- EP-TOOLCHAIN and the parity of the callers with the contract ------------------------------------------------------------

# the reference: two deploy workflows that declare pnpm-version, and the composite that hands it to pnpm/action-setup
toolchain_reference() {
  local w
  for w in lego-aws-cicd lego-aws-environment-deploy; do
    cat >"$FX/.github/workflows/$w.yml" <<'YAML'
on:
  workflow_call:
    inputs:
      pnpm-version:
        description: "pnpm version. Empty means the packageManager field of package.json."
        type: string
        default: ""
jobs: {}
YAML
  done
  cat >"$FX/.github/actions/setup-project/action.yml" <<'YAML'
name: setup-project
inputs:
  pnpm-version: { description: x, required: false, default: "" }
runs:
  using: composite
  steps:
    - uses: pnpm/action-setup@73e46992e05b19abd31f2f3c20e0e7370d762115
      with:
        version: ${{ inputs.pnpm-version }}
YAML
  printf 'workflow: lego-engine-sync\ninputs:\n  pnpm-version:\n    type: string\n    default: ""\n' >"$FX/contracts/lego-engine-sync.contract.yml"
}

@test "EP-TOOLCHAIN red: a sync that does not declare pnpm-version, a setup-project step that does not forward it and a contract without it are named" {
  toolchain_reference
  printf 'workflow: lego-engine-sync\ninputs: {}\n' >"$FX/contracts/lego-engine-sync.contract.yml"
  cat >"$SYNC" <<'YAML'
on:
  workflow_call:
    inputs:
      package-manager: { type: string, default: pnpm }
jobs:
  verify:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps:
      - name: Set up the project
        uses: example-org/nextep-platform-workflows/.github/actions/setup-project@main
        with: { package-manager: "${{ inputs.package-manager }}" }
YAML
  red engine-propagation-flow.bats "lego-engine-sync.yml: must declare the input pnpm-version exactly as the deploy workflows do"
  [[ "$output" == *"lego-engine-sync.yml: job 'verify', step 'Set up the project': does not pass pnpm-version"* ]]
  [[ "$output" == *"contracts/lego-engine-sync.contract.yml: must declare pnpm-version as"* ]]
  [[ "$output" == *"lego-engine-sync.yml: a job that sets the project up must first validate pnpm-version"* ]]
}

@test "EP-TOOLCHAIN red: a different description or default, a hard-coded value and the input reaching another step are named" {
  toolchain_reference
  cat >"$SYNC" <<'YAML'
on:
  workflow_call:
    inputs:
      pnpm-version: { description: "my own text", type: string, default: "9" }
jobs:
  verify:
    runs-on: ubuntu-latest
    permissions: { contents: read, id-token: write }
    steps:
      - name: Set up the project
        uses: example-org/nextep-platform-workflows/.github/actions/setup-project@main
        with: { pnpm-version: "9" }
      - name: Somewhere else
        run: echo
        env: { V: "${{ inputs.pnpm-version }}" }
YAML
  red engine-propagation-flow.bats "lego-engine-sync.yml: must declare the input pnpm-version exactly as the deploy workflows do"
  [[ "$output" == *"lego-engine-sync.yml: job 'verify', step 'Set up the project': does not pass pnpm-version"* ]]
  [[ "$output" == *"lego-engine-sync.yml: inputs.pnpm-version reaches something other than the setup-project and engine-sync validate steps"* ]]
}

@test "EP-TOOLCHAIN red: deploy workflows that disagree on pnpm-version leave no reference, and a composite that rewrites the value is named" {
  toolchain_reference
  sed -i 's/default: ""/default: "10"/' "$FX/.github/workflows/lego-aws-environment-deploy.yml"
  sed -i 's/version: ${{ inputs.pnpm-version }}/version: "9"/' "$FX/.github/actions/setup-project/action.yml"
  printf 'on: { workflow_call: {} }\njobs: { verify: { runs-on: ubuntu-latest, permissions: { contents: read, id-token: write }, steps: [{ name: s, uses: "example-org/nextep-platform-workflows/.github/actions/setup-project@main" }] } }\n' >"$SYNC"
  red engine-propagation-flow.bats ".github/workflows: every deploy workflow must declare pnpm-version with one and the same type, default and description"
  [[ "$output" == *"setup-project/action.yml: must hand inputs.pnpm-version verbatim to its pnpm/action-setup step"* ]]
}

@test "EP-TOOLCHAIN red: an engine tree with no workflow that sets a project up fails instead of passing" {
  toolchain_reference
  printf 'on: { workflow_call: {} }\njobs: { commit: { runs-on: ubuntu-latest, permissions: { contents: write, actions: write }, steps: [{ run: echo }] } }\n' >"$SYNC"
  red engine-propagation-flow.bats "EP-TOOLCHAIN: no engine workflow with a setup-project step was found"
}

@test "EP-CALLER red: a caller that passes an input the contract does not declare, or leaves a required one out, is named" {
  printf 'on: { workflow_call: {} }\njobs: { commit: { runs-on: ubuntu-latest, permissions: { contents: write, actions: write }, steps: [{ run: echo }] } }\n' >"$SYNC"
  printf 'workflow: lego-engine-sync\ninputs:\n  branch: { type: string, required: true }\n  data-file: { type: string, required: true }\n  pnpm-version: { type: string, default: "" }\n' >"$FX/contracts/lego-engine-sync.contract.yml"
  cat >"$FX/test/sandbox/callers/engine-sync-drift.yml" <<'YAML'
on:
  workflow_dispatch:
  schedule: [{ cron: "17 14 * * *" }]
permissions: { id-token: write, contents: write, actions: write }
jobs:
  sync:
    uses: example-org/nextep-platform-workflows/.github/workflows/lego-engine-sync.yml@v2.3.0
    with:
      branch: develop
      pnpm-versoin: "10.0.0"
      role-arn: ${{ vars.EXAMPLE_ROLE }}
YAML
  red engine-propagation-flow.bats "engine-sync-drift.yml: the caller of lego-engine-sync passes an input the contract does not declare: pnpm-versoin"
  [[ "$output" == *"engine-sync-drift.yml: the caller of lego-engine-sync passes an input the contract does not declare: role-arn"* ]]
  [[ "$output" == *"engine-sync-drift.yml: the caller of lego-engine-sync does not pass the required input: data-file"* ]]
}
