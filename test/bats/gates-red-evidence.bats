#!/usr/bin/env bats
# The gates of the evidence checklist (test/gates/evidence.bats), verified IN RED (same method as gates-red-engine.bats): each test copies the real tree under
# a temporary GATES_ROOT, breaks ONE thing on purpose, runs the real gate against the copy and checks that it fails AND names the culprit file. The real tree
# is never touched.

load 'helpers'

setup() {
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$FX/docs"
  cp -r "$REPO_ROOT/.github" "$FX/.github"
  cp -r "$REPO_ROOT/contracts" "$FX/contracts"
  cp -r "$REPO_ROOT/scripts" "$FX/scripts"
  cp "$REPO_ROOT/docs/evidence-surface.yml" "$REPO_ROOT/docs/exceptions.yml" "$FX/docs/"
  export GATES_ROOT="$FX"
  CICD="$FX/.github/workflows/lego-aws-cicd.yml"
  SURFACE="$FX/docs/evidence-surface.yml"
  CATALOG="$FX/contracts/evidence-checks.yml"
}

red() { # red <gate id> <expected fragment>
  run bats --filter "^$1:" "$REPO_ROOT/test/gates/evidence.bats"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$2"* ]] || { echo "expected '$2' in:"; echo "$output"; return 1; }
}
green() { # the same gate on the unbroken copy passes (the red tests would prove nothing if it never did)
  run bats --filter "^$1:" "$REPO_ROOT/test/gates/evidence.bats"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "the evidence gates are green on an unbroken copy of the tree" {
  local g
  for g in EV-CATALOG EV-FIX EV-NOLITERAL EV-WIRING EV-OUTCOME EV-SINGLE-WRITER EV-SURFACE EV-SAFE; do green "$g"; done
}

@test "every evidence gate fails with '0 subjects' on an empty tree (a gate that finds nothing proves nothing)" {
  rm -rf "$FX/.github" "$FX/contracts" "$FX/scripts" "$FX/docs"
  mkdir -p "$FX/docs"
  local g
  for g in EV-CATALOG EV-FIX EV-NOLITERAL EV-WIRING EV-OUTCOME EV-SINGLE-WRITER EV-SURFACE EV-SAFE; do
    run bats --filter "^$g:" "$REPO_ROOT/test/gates/evidence.bats"
    [ "$status" -ne 0 ]
    [[ "$output" == *"0 subjects discovered"* ]] || { echo "$g: $output"; return 1; }
  done
}

@test "EV-CATALOG red: an id that is not in the catalog names the script, and a catalog id without producer names the catalog" {
  printf '#!/usr/bin/env bash\nev_add BOGUS a b c d e f\n' >"$FX/scripts/rogue.sh"
  yq -i '.checks.GHOST = {"title": "x", "group": "root", "fix": {"A": "b"}}' "$CATALOG"
  red EV-CATALOG "scripts/rogue.sh: emits the check id 'BOGUS', which is not in contracts/evidence-checks.yml"
  [[ "$output" == *"contracts/evidence-checks.yml: the check 'GHOST' has no producer in scripts/ (stale entry)"* ]]
}

@test "EV-CATALOG red: a Fix key a producer asks for that the catalog does not define names the script" {
  printf '#!/usr/bin/env bash\nev_fix OPTIN PF-99 x\n' >"$FX/scripts/rogue.sh"
  red EV-CATALOG "scripts/rogue.sh: asks for the Fix 'PF-99' of OPTIN, which the catalog does not define"
}

@test "EV-FIX red: a check that can fail without a Fix, and a Fix that is empty, name the catalog" {
  yq -i 'del(.checks.PKG.fix) | .checks.GUARD.fix.FAIL = "  "' "$CATALOG"
  red EV-FIX "contracts/evidence-checks.yml: the check 'PKG' can fail and has no fix"
  [[ "$output" == *"contracts/evidence-checks.yml: the check 'GUARD' has a Fix that is empty or not a string"* ]]
}

@test "EV-NOLITERAL red: a script that writes a pass status of its own is named" {
  printf '#!/usr/bin/env bash\nstatus="pass"\nev_add OPTIN g t pass false ok ""\n' >"$FX/scripts/rogue.sh"
  red EV-NOLITERAL "scripts/rogue.sh: line"
  [[ "$output" == *"writes a pass status literal"* ]]
}

@test "EV-WIRING red: a begin step that is not right after the checkout and a summary step without always() are named" {
  yq -i 'del(.jobs.quality-and-security-gate.steps[] | select(.name == "Evidence buffer"))' "$CICD"
  yq -i '.jobs.quality-and-security-gate.steps |= (.[0:3] + [{"name": "Evidence buffer", "if": "${{ inputs.packages-evidence }}", "uses": "Nextep-xyz/nextep-platform-workflows/.github/actions/evidence-begin@main"}] + .[3:])' "$CICD"
  yq -i '(.jobs.quality-and-security-gate.steps[] | select(.name == "Evidence summary") | .if) = "${{ inputs.packages-evidence }}"' "$CICD"
  red EV-WIRING "lego-aws-cicd.yml: the evidence-begin step must be the first step after the checkout"
  [[ "$output" == *"lego-aws-cicd.yml: the nextep-evidence-summary step has no always() in its 'if:'"* ]]
}

@test "EV-WIRING red: a step between the summary step and the end stamp is named" {
  yq -i '.jobs.quality-and-security-gate.steps |= (.[0:-1] + [{"name": "Late step", "run": "echo late"}] + .[-1:])' "$CICD"
  red EV-WIRING "lego-aws-cicd.yml: 1 step(s) sit between the nextep-evidence-summary step and the end stamp"
}

@test "EV-WIRING red: a writer that runs after the summary step is named" {
  yq -i 'del(.jobs.quality-and-security-gate.steps[] | select(.name == "Packages policy"))' "$CICD"
  yq -i '.jobs.quality-and-security-gate.steps |= (.[0:-1] + [{"name": "Packages policy", "uses": "Nextep-xyz/nextep-platform-workflows/.github/actions/nextep-packages-policy@main"}] + .[-1:])' "$CICD"
  red EV-WIRING "lego-aws-cicd.yml: the step that uses nextep-packages-policy"
  [[ "$output" == *"comes AFTER the nextep-evidence-summary step"* ]]
}

@test "EV-WIRING red: continue-on-error on the summary step and a missing packages-evidence guard on the begin step are named" {
  yq -i '(.jobs.quality-and-security-gate.steps[] | select(.name == "Evidence summary") | ."continue-on-error") = true
    | (.jobs.quality-and-security-gate.steps[] | select(.name == "Evidence buffer") | .if) = "${{ true }}"' "$CICD"
  red EV-WIRING "lego-aws-cicd.yml: the nextep-evidence-summary step sets continue-on-error"
  [[ "$output" == *"lego-aws-cicd.yml: the evidence-begin step is not conditioned on inputs.packages-evidence"* ]]
}

@test "EV-WIRING red: the packages-evidence input that is no longer a boolean with default true is named, in the workflow and in the contract" {
  yq -i '.on.workflow_call.inputs.packages-evidence.default = false' "$CICD"
  yq -i '.inputs.packages-evidence.default = false' "$FX/contracts/lego-aws-cicd.contract.yml"
  red EV-WIRING "lego-aws-cicd.yml: input 'packages-evidence' must be a boolean, not required, with default true"
  [[ "$output" == *"contracts/lego-aws-cicd.contract.yml: input 'packages-evidence' must be a boolean with default true"* ]]
}

@test "EV-OUTCOME red: a fixed validation, an outcome of a step that does not exist, a validation step left out and a fixed guard result are named" {
  yq -i '(.jobs.quality-and-security-gate.steps[] | select(.name == "Evidence summary") | .with.validations) = "Quality gate (lint and tests)=success\nGhost=${{ steps.ghost.outcome }}"
    | (.jobs.quality-and-security-gate.steps[] | select(.name == "Evidence summary") | .with.guardrails-result) = "pass"' "$CICD"
  red EV-OUTCOME "lego-aws-cicd.yml: the validation line 'Quality gate (lint and tests)=success' is not '<label>=\${{ steps.<id>.outcome }}'"
  [[ "$output" == *"lego-aws-cicd.yml: the validation 'Ghost' reads steps.ghost.outcome but no step of the job has that id"* ]]
  [[ "$output" == *"lego-aws-cicd.yml: the validation step 'quality-gate' (quality-gate) is not reported by the summary step"* ]]
  [[ "$output" == *"lego-aws-cicd.yml: guardrails-result must be \${{ steps.<id>.outputs.result }}"* ]]
}

@test "EV-OUTCOME red: validations that drift from those of the packages evidence step are named" {
  yq -i '(.jobs.quality-and-security-gate.steps[] | select(.name == "Packages evidence") | .with.validations) = "Other check=${{ steps.quality-gate.outcome }}\nPackage guardrails=${{ steps.package-guardrails.outputs.result }}"' "$CICD"
  red EV-OUTCOME "lego-aws-cicd.yml: the validations of the summary step differ from those of the packages evidence step"
}

@test "EV-SINGLE-WRITER red: a script that names the real summary and is not declared is named, and a stale writer entry is named" {
  printf '#!/usr/bin/env bash\necho x >>"$GITHUB_STEP_SUMMARY"\n' >"$FX/scripts/rogue.sh"
  yq -i '.writers += [{"file": "scripts/package-guardrails.sh", "workflow": "lego-engine-sync"}, {"file": "scripts/engine-sync.sh", "workflow": "lego-aws-cicd"}]' "$SURFACE"
  red EV-SINGLE-WRITER "scripts/rogue.sh: names GITHUB_STEP_SUMMARY in code and is neither the engine nor declared under 'writers'"
  [[ "$output" == *"docs/evidence-surface.yml: the writer 'scripts/package-guardrails.sh' no longer names GITHUB_STEP_SUMMARY in code (stale entry)"* ]]
  [[ "$output" == *"docs/evidence-surface.yml: the writer 'scripts/engine-sync.sh' belongs to 'lego-aws-cicd', which is 'compose' and not exempt"* ]]
}

@test "EV-SINGLE-WRITER red: a composite that appends to the real summary is named" {
  mkdir -p "$FX/.github/actions/rogue"
  printf 'name: rogue\nruns:\n  using: composite\n  steps:\n    - shell: bash\n      run: echo hi >> "$GITHUB_STEP_SUMMARY"\n' >"$FX/.github/actions/rogue/action.yml"
  red EV-SINGLE-WRITER ".github/actions/rogue/action.yml: names GITHUB_STEP_SUMMARY in code"
}

@test "EV-SURFACE red: a workflow that is not declared, an exempt one without reason, an unknown adoption and a stale entry are named" {
  printf 'on: { workflow_call: {} }\njobs: { x: { runs-on: ubuntu-latest, steps: [{ run: echo }] } }\n' >"$FX/.github/workflows/lego-new-thing.yml"
  yq -i 'del(.workflows.lego-node-ci.reason) | .workflows.lego-engine-sync.adopts = "maybe" | .workflows.lego-gone = {"adopts": "exempt", "reason": "x"}' "$SURFACE"
  red EV-SURFACE ".github/workflows/lego-new-thing.yml: is not declared in docs/evidence-surface.yml"
  [[ "$output" == *"docs/evidence-surface.yml: 'lego-node-ci' is exempt without a reason"* ]]
  [[ "$output" == *"docs/evidence-surface.yml: 'lego-engine-sync' has the unknown adoption 'maybe'"* ]]
  [[ "$output" == *"docs/evidence-surface.yml: declares 'lego-gone', whose workflow no longer exists (stale entry)"* ]]
}

@test "EV-SURFACE red: the declaration must match the disk, both ways" {
  yq -i '.workflows.lego-aws-cicd.adopts = "exempt" | .workflows.lego-aws-cicd.reason = "x" | .workflows.lego-node-ci.adopts = "compose"' "$SURFACE"
  red EV-SURFACE ".github/workflows/lego-aws-cicd.yml: carries the nextep-evidence-summary composite but docs/evidence-surface.yml declares it 'exempt'"
  [[ "$output" == *".github/workflows/lego-node-ci.yml: is declared compose in docs/evidence-surface.yml but does not carry the nextep-evidence-summary composite"* ]]
}

@test "EV-SAFE red: a network call, a secret and an environment dump in the engine, and a variable the composite should not hand over, are named" {
  printf '\ncurl -s https://example.org/x\necho "$GITHUB_TOKEN"\nprintenv\n' >>"$FX/scripts/evidence.sh"
  yq -i '.runs.steps[0].env.SECRET_TOKEN = "${{ secrets.TOKEN }}"' "$FX/.github/actions/nextep-evidence-summary/action.yml"
  red EV-SAFE "scripts/evidence.sh: line"
  [[ "$output" == *"runs a network, install or package-manager command"* ]]
  [[ "$output" == *"reads a secret, dumps the environment, traces the shell"* ]]
  [[ "$output" == *".github/actions/nextep-evidence-summary/action.yml: hands the variable 'SECRET_TOKEN' to the script"* ]]
}

@test "G4 red (amended for the engine): evidence.sh writing anything but NEXTEP_EVIDENCE_DIR to GITHUB_ENV, and any other script doing it, are named" {
  printf '\necho "TOKEN=x" >>"$GITHUB_ENV"\n' >>"$FX/scripts/evidence.sh"
  printf '#!/usr/bin/env bash\necho a >>"$GITHUB_ENV"\n' >"$FX/scripts/rogue.sh"
  run bats --filter '^G4:' "$REPO_ROOT/test/gates/env-contract.bats"
  [ "$status" -ne 0 ]
  [[ "$output" == *"scripts/evidence.sh: writes to GITHUB_ENV something other than NEXTEP_EVIDENCE_DIR"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"scripts/rogue.sh: references GITHUB_ENV"* ]]
}
