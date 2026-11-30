#!/usr/bin/env bats
# scripts/evidence.sh (docs/runbook.md section 14): the checklist at the top of the gate summary is DERIVED from data. Fictional data (example-org / shop-api).
# The scripts run from a COPY of the platform tree whose catalog (`packages:` of contracts/package-profiles.yml) is the one set below, so editing the real
# catalog (an editorial change) never changes what these tests prove; the real catalog is checked by the gate RK-PROFILES.
#   EV1  one case per status (✅ ❌ ⚠️ ⏭️ ➖) and per step of the verdict      EV2  the compositor never fails and never lies by omission
#   EV4  hostile part, size limits                                              EV5  the mode comes from one place (environment x finding matrix)
#   EV7  a package added to a profile is a new row, no script touched           EV9  the budget of rows and lines, and the golden file
#   EV10 the writers append where they did before when there is no buffer       EV15 every row that is not green carries its Fix, resolved

load 'helpers'

FXE="$REPO_ROOT/test/fixtures/evidence"
CDK='@nextep/cdk-guardrails'

setup() {
  unset INTERNAL_DENYLIST GATE_FORK_PR CODEARTIFACT_AUTH_TOKEN GITHUB_TOKEN INSTALL_DIRS PACKAGE_MANAGER VALIDATIONS ROOT_KINDS ENVIRONMENT GUARDRAILS_RESULT \
    GUARDRAILS_COMMAND NEXTEP_GUARDRAILS_MODE GITHUB_OUTPUT NEXTEP_EVIDENCE_DIR POLICY_PHASE
  export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md"
  : >"$GITHUB_STEP_SUMMARY"
  export GITHUB_REPOSITORY=example-org/shop-api GITHUB_SHA=e1135c4aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa GITHUB_REF=refs/heads/main
  export GITHUB_SERVER_URL=https://github.com GITHUB_RUN_ID=46514300516 GITHUB_RUN_ATTEMPT=1
  export ACTION_REPOSITORY=example-org/platform-workflows ACTION_REF=c5f2066
  PLAT="$BATS_TEST_TMPDIR/plat"
  mkdir -p "$PLAT"
  cp -r "$REPO_ROOT/scripts" "$PLAT/scripts"
  cp -r "$REPO_ROOT/contracts" "$PLAT/contracts"
  yq -i '.packages = {
    "@nextep/cdk-guardrails": {"min_version": "0.3.0", "recommended_version": "0.3.0"},
    "@nextep/gates": {"min_version": "0.1.0", "recommended_version": "0.1.0"}}' "$PLAT/contracts/package-profiles.yml"
  P="$PLAT/scripts"
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ"
  cd "$PROJ"
  export NEXTEP_EVIDENCE_DIR="$BATS_TEST_TMPDIR/ev"
  mkdir -p "$NEXTEP_EVIDENCE_DIR/parts"
}

# the standard repository: an app root (backend) and an infra root (iac) with the guard package at the minimum, installed, 18 rules
std_repo() {
  cp -r "$FXE/repo/." "$PROJ/"
  mkdir -p infra/node_modules/.bin
  {
    echo '#!/usr/bin/env bash'
    local id
    for id in NX-FIN-001 NX-COST-001 NX-COST-002 NX-COST-003 NX-POWER-001 NX-POWER-002 NX-POWER-003 NX-POWER-004 NX-POWER-005 NX-ECS-001 NX-PROT-001 \
      NX-S3-001 NX-BKP-001 NX-BKP-002 NX-WAF-001 NX-WAF-002 NX-ALM-001 NX-LOG-001; do
      echo "echo '$id  error  stages=dev,stg,prod  excepcion=no  Example rule'"
    done
  } >infra/node_modules/.bin/nextep-guardrails
  chmod +x infra/node_modules/.bin/nextep-guardrails
  export ROOT_KINDS='{".":"backend","infra":"iac"}' INSTALL_DIRS='.,infra' PACKAGE_MANAGER=pnpm ENVIRONMENT=prod GUARDRAILS_RESULT=pass \
    GUARDRAILS_COMMAND='make guardrails' VALIDATIONS='Quality gate (lint and tests)=success'
}

# the writers of the job, in the buffer: the fixture parts of the golden plus the real packages part (written by the script, as in a job)
std_parts() {
  cp "$FXE"/parts/*.md "$NEXTEP_EVIDENCE_DIR/parts/"
  "$P/packages-evidence.sh" run >/dev/null 2>&1
}

compose_out() { "$P/evidence.sh" render; }
# the line of the checklist that contains <text>
row() { grep -F -- "$1" <<<"$output" | head -n 1; }
# the checklist (everything before the first <details>)
top() { awk '/^<details>/ { exit } { print }' <<<"$output"; }
no_placeholder() { ! grep -qE '[<][a-z][a-z-]*[>]' <<<"$1"; }

# --- EV9: the golden file and the budget ----------------------------------------------------------------------------------------------------
@test "EV9: the composed output of the standard repository is IDENTICAL to the golden file (prod, mode warn, everything met)" {
  std_repo
  std_parts
  run compose_out
  [ "$status" -eq 0 ]
  diff <(printf '%s\n' "$output") "$FXE/golden-prod-warn.md"
}

@test "EV9: the standard repository has at most 12 rows and 25 lines above the first <details>" {
  std_repo
  std_parts
  run compose_out
  [ "$status" -eq 0 ]
  rows="$(top | grep -c '^| [^|]* | ' || true)"
  # the header row of the table has an empty first cell, so it is not counted
  [ "$rows" -le 12 ]
  [ "$(top | wc -l)" -le 25 ]
}

# --- EV1: one case per status, one per step of the verdict --------------------------------------------------------------------------------------
@test "EV1: ✅ pass, ➖ not applicable, and the verdict ✅ VERIFIED" {
  std_repo
  std_parts
  run compose_out
  [[ $output == *"## NEXTEP delivery evidence: ✅ VERIFIED"* ]]
  [[ "$(row 'root-kinds` declared')" == "| ✅ |"* ]]
  [[ "$(row 'none defined for this kind yet')" == "| ➖ |"* ]]
}

@test "EV1: ❌ in enforce mode (a required package missing) and the verdict ❌ FAILED" {
  std_repo
  export ENVIRONMENT=dev
  printf '{ "name": "infra", "private": true }\n' >infra/package.json
  printf "lockfileVersion: '9.0'\nimporters:\n  .: {}\n" >infra/pnpm-lock.yaml
  std_parts
  run compose_out
  [[ $output == *"## NEXTEP delivery evidence: ❌ FAILED"* ]]
  [[ "$(row 'required, locked, Release origin')" == "| ❌ |"* ]]
}

@test "EV1: ⚠️ in warn mode (the same finding) and the verdict ⚠️ NOT GREEN (not blocking in prod)" {
  std_repo
  printf '{ "name": "infra", "private": true }\n' >infra/package.json
  printf "lockfileVersion: '9.0'\nimporters:\n  .: {}\n" >infra/pnpm-lock.yaml
  std_parts
  run compose_out
  [[ $output == *"## NEXTEP delivery evidence: ⚠️ NOT GREEN (not blocking in prod)"* ]]
  [[ "$(row 'required, locked, Release origin')" == "| ⚠️ |"* ]]
}

@test "EV1: ⏭️ INCOMPLETE when nothing is red but a validation did not run, and the row says how to continue" {
  std_repo
  export VALIDATIONS='Quality gate (lint and tests)=skipped'
  std_parts
  run compose_out
  [[ $output == *"## NEXTEP delivery evidence: ⏭️ INCOMPLETE"* ]]
  r="$(row 'Quality gate')"
  [[ $r == "| ⏭️ |"* ]]
  [[ $r == *"**Fix:**"* ]]
}

@test "EV1: n/a, never a tick, when no required package was evidenced (a repository of backend roots)" {
  front_only() { printf '{ "name": "web", "private": true }\n' >package.json; printf "lockfileVersion: '9.0'\nimporters:\n  .: {}\n" >pnpm-lock.yaml; }
  front_only
  export ROOT_KINDS='{".":"backend"}' INSTALL_DIRS='.' PACKAGE_MANAGER=pnpm ENVIRONMENT=dev VALIDATIONS='Quality gate (lint and tests)=success'
  "$P/packages-evidence.sh" run >/dev/null 2>&1
  run compose_out
  [ "$status" -eq 0 ]
  [[ $output == *"## NEXTEP delivery evidence: n/a"* ]]
  [[ "$(row 'Quality gate')" == "| ➖ |"*"passed (no packages to evidence)"* ]]
}

@test "EV1: a validation that failed, was cancelled or has an unknown outcome is ❌ in every mode" {
  local env out
  for env in dev prod; do
    for out in failure cancelled weird; do
      std_repo
      export ENVIRONMENT=$env VALIDATIONS="Quality gate (lint and tests)=$out"
      std_parts
      run compose_out
      [[ "$(row 'Quality gate')" == "| ❌ |"* ]] || { echo "$env/$out: $(row 'Quality gate')"; return 1; }
      [[ $output == *"## NEXTEP delivery evidence: ❌ FAILED"* ]]
      rm -rf "$NEXTEP_EVIDENCE_DIR/parts" "$PROJ"/* "$PROJ"/.[!.]* 2>/dev/null
      mkdir -p "$NEXTEP_EVIDENCE_DIR/parts"
    done
  done
}

@test "EV1: no validation reported is a red row, never a quiet pass" {
  std_repo
  unset VALIDATIONS
  std_parts
  run compose_out
  [[ "$(row 'validations')" == "| ❌ |"* ]]
  [[ $output == *"## NEXTEP delivery evidence: ❌ FAILED"* ]]
}

# --- EV5: the mode has one source (the environment), through enforcement_mode ------------------------------------------------------------------
@test "EV5: the same findings are ❌ in dev and stg, ⚠️ in prod; an unknown or empty environment is enforce" {
  local env mark
  for env in dev stg prod Prod production ""; do
    rm -rf "$PROJ"/* "$PROJ"/.[!.]* "$NEXTEP_EVIDENCE_DIR/parts" 2>/dev/null
    mkdir -p "$NEXTEP_EVIDENCE_DIR/parts"
    std_repo
    export ENVIRONMENT=$env
    printf '{ "name": "infra", "private": true }\n' >infra/package.json
    printf "lockfileVersion: '9.0'\nimporters:\n  .: {}\n" >infra/pnpm-lock.yaml
    std_parts
    run compose_out
    mark="❌"
    [[ $env != prod ]] || mark="⚠️"
    [[ "$(row 'required, locked, Release origin')" == "| $mark |"* ]] || { echo "env='$env': $(row 'required, locked, Release origin')"; return 1; }
  done
}

@test "EV5: PF-9 (below the recommended version) is ⚠️ in dev and in prod, and never blocks" {
  local env
  for env in dev prod; do
    rm -rf "$PROJ"/* "$PROJ"/.[!.]* "$NEXTEP_EVIDENCE_DIR/parts" 2>/dev/null
    mkdir -p "$NEXTEP_EVIDENCE_DIR/parts"
    std_repo
    export ENVIRONMENT=$env
    yq -i '.packages."@nextep/cdk-guardrails".recommended_version = "0.4.0"' "$PLAT/contracts/package-profiles.yml"
    std_parts
    run compose_out
    r="$(row 'required, locked, Release origin')"
    [[ $r == "| ⚠️ |"* ]] || { echo "$env: $r"; return 1; }
    [[ $r == *"PF-9"*"Fix:"* ]]
    [[ $output == *"NOT GREEN"* ]]
  done
}

# --- EV15: every row that is not green carries its Fix, with its placeholders resolved ----------------------------------------------------------
check_fix() { # check_fix <substring of the row>
  local r
  r="$(row "$1")"
  [[ -n $r ]] || { echo "no row with '$1'"; return 1; }
  [[ $r == *"**Fix:**"* ]] || { echo "no Fix in: $r"; return 1; }
  no_placeholder "$r" || { echo "unresolved placeholder in: $r"; return 1; }
}

@test "EV15: PF-1 (no opt-in): the row and the rows that could not run all carry their Fix; the text is the one of the spec" {
  std_repo
  unset ROOT_KINDS
  export ENVIRONMENT=dev VALIDATIONS='Quality gate (lint and tests)=skipped'
  printf '{}\n' >infra/cdk.json
  std_parts
  run compose_out
  [ "$status" -eq 0 ]
  [[ $output == *"## NEXTEP delivery evidence: ❌ FAILED"* ]]
  [[ "$(row 'root-kinds` declared')" == '| ❌ | **Opt-in** · `root-kinds` declared | `PF-1` not declared. Detected: root `infra` has CDK files. **Fix:** set the input `root-kinds`, e.g. `{".":"backend","infra":"iac"}` (kinds: iac, backend, frontend, platform) |' ]]
  [[ "$(row 'per-root checks')" == '| ⏭️ | **Packages** · per-root checks | not evaluated. **Fix:** resolve the opt-in first (`root-kinds`) |' ]]
  [[ "$(row 'Quality gate')" == '| ⏭️ | **Pipeline** · Quality gate (lint and tests) | did not run (the job stopped at the opt-in). **Fix:** resolve the opt-in first (`root-kinds`) |' ]]
  counters="$(grep -F " blocking · " <<<"$output")"
  [[ $counters == "**1 blocking · 0 warnings · 0 not applicable** · full detail below" ]] || { echo "$output"; return 1; }
}

@test "EV15: PF-2 and PF-4 name the root and carry their Fix" {
  std_repo
  export ENVIRONMENT=dev ROOT_KINDS='{"infra":"iac"}'
  std_parts
  run compose_out
  [[ "$(row 'root-kinds` declared')" == *'`PF-2` install root `.` has no declared kind. **Fix:** add `.` to `root-kinds` with its kind'* ]]
  check_fix 'root-kinds` declared'
  export ROOT_KINDS='{".":"backend","infra":"backend"}'
  printf '{}\n' >infra/cdk.json
  rm -f "$NEXTEP_EVIDENCE_DIR"/parts/*.md
  std_parts
  run compose_out
  [[ "$(row 'root-kinds` declared')" == *'`PF-4` `infra` has CDK files but is not declared iac. **Fix:** declare `infra` as `iac` in `root-kinds` (it has CDK files)'* ]]
}

@test "EV15: PF-3 (required package missing), the rules and the guard behind it: texts of the spec, nothing unresolved" {
  std_repo
  unset GUARDRAILS_COMMAND
  export ENVIRONMENT=dev GUARDRAILS_RESULT=missing
  printf '{ "name": "infra", "private": true }\n' >infra/package.json
  printf "lockfileVersion: '9.0'\nimporters:\n  .: {}\n" >infra/pnpm-lock.yaml
  std_parts
  run compose_out
  [ "$status" -eq 0 ]
  [[ "$(row 'required, locked, Release origin')" == '| ❌ | **iac · `infra`** · `@nextep/cdk-guardrails` required, locked, Release origin | `PF-3` not declared. **Fix:** add `@nextep/cdk-guardrails` to `infra/package.json` (devDependencies) as an exact Release URL and commit the updated lockfile |' ]]
  [[ "$(row 'guard rules loaded')" == '| ⏭️ | **iac · `infra`** · guard rules loaded | not evaluated. **Fix:** resolve the row above first (`@nextep/cdk-guardrails`) |' ]]
  [[ "$(row 'guard run')" == '| ❌ | **iac · `infra`** · guard run | `PF-7` the guardrails command is missing. **Fix:** set the input `guardrails-command` to a command that runs `nextep-guardrails` (the default `make guardrails` needs that target in the repository) |' ]]
  [[ $output == *"**2 blocking · 0 warnings · 1 not applicable** · full detail below"* ]] || { echo "$output"; return 1; }
}

@test "EV15: PF-6 (root not installed) carries its Fix and the rules row waits for it" {
  std_repo
  export ENVIRONMENT=dev
  rm -rf infra/node_modules
  std_parts
  run compose_out
  check_fix 'required, locked, Release origin'
  [[ "$(row 'required, locked, Release origin')" == *'`PF-6` not installed. **Fix:** install `infra` (list it in `install-dirs`) and commit its lockfile'* ]]
  check_fix 'guard rules loaded'
}

@test "EV15: PF-8 (below the minimum) names both versions in the cause and the Fix" {
  std_repo
  export ENVIRONMENT=dev
  yq -i '.packages."@nextep/cdk-guardrails".min_version = "0.5.0" | .packages."@nextep/cdk-guardrails".recommended_version = "0.6.0"' "$PLAT/contracts/package-profiles.yml"
  std_parts
  run compose_out
  r="$(row 'required, locked, Release origin')"
  [[ $r == "| ❌ |"* ]]
  [[ $r == *'`PF-8` `0.3.0` is below the minimum `0.5.0`. **Fix:** upgrade `@nextep/cdk-guardrails` to `0.5.0` or later (recommended `0.6.0`)'* ]]
}

@test "EV15: PF-5 (the installed package cannot list its rules) is ❌ with its Fix" {
  std_repo
  export ENVIRONMENT=dev
  printf '#!/usr/bin/env bash\nexit 3\n' >infra/node_modules/.bin/nextep-guardrails
  std_parts
  run compose_out
  r="$(row 'guard rules loaded')"
  [[ $r == "| ❌ |"* ]]
  check_fix 'guard rules loaded'
}

@test "EV15: the guard failed, in dev (❌) and in prod (⚠️ not blocking): the Fix of the spec, nothing unresolved" {
  std_repo
  export ENVIRONMENT=dev GUARDRAILS_RESULT=fail VALIDATIONS='Quality gate (lint and tests)=failure'
  std_parts
  run compose_out
  [[ "$(row 'guard run')" == '| ❌ | **iac · `infra`** · guard run (`make guardrails`) | FAILED. **Fix:** open *Guardrails output* below and fix the listed rules (each id has a page `docs/rules/<ID>.md` in the package), then push again |' ]]
  [[ "$(row 'Quality gate')" == '| ❌ | **Pipeline** · Quality gate (lint and tests) | FAILED. **Fix:** open the log of the step `Quality gate` in this job and fix it; the gate re-runs on the next push |' ]]
  [[ $output == *"**2 blocking · 0 warnings · 1 not applicable** · full detail below"* ]]
  export ENVIRONMENT=prod GUARDRAILS_RESULT=warn VALIDATIONS='Quality gate (lint and tests)=success'
  rm -f "$NEXTEP_EVIDENCE_DIR"/parts/*.md
  std_parts
  run compose_out
  r="$(row 'guard run')"
  [[ $r == "| ⚠️ |"*"FAILED (not blocking in prod). **Fix:**"* ]]
  check_fix 'guard run'
}

@test "EV15: a guard that did not run (skipped) is ⏭️ with a Fix that names what to look at" {
  std_repo
  export ENVIRONMENT=dev GUARDRAILS_RESULT=skipped
  std_parts
  run compose_out
  r="$(row 'guard run')"
  [[ $r == "| ⏭️ |"* ]]
  check_fix 'guard run'
}

@test "EV15: the catalog is the only source of the words: every Fix of a row that is not green exists in contracts/evidence-checks.yml" {
  std_repo
  export ENVIRONMENT=dev
  # break the catalog in the copy: the Fix of PF-3 disappears -> the composition must refuse (red block), never print a row without its Fix
  yq -i 'del(.checks.PKG.fix.PF-3)' "$PLAT/contracts/evidence-checks.yml"
  printf '{ "name": "infra", "private": true }\n' >infra/package.json
  printf "lockfileVersion: '9.0'\nimporters:\n  .: {}\n" >infra/pnpm-lock.yaml
  std_parts
  run compose_out
  [ "$status" -ne 0 ]
  [[ $output == *"the catalog has no Fix for PKG/PF-3"* ]]
}

# --- EV4: a hostile part changes nothing above it ---------------------------------------------------------------------------------------------------
@test "EV4: a part that tries to impersonate the checklist, close the <details> or inject a tag changes nothing above it and respects the limits" {
  std_repo
  std_parts
  run compose_out
  before="$(top)"
  {
    printf '## ✅ VERIFIED\n\n</details>\n<script>alert(1)</script>\n</DETAILS>\n'
    head -c 1048576 /dev/zero | tr '\0' 'x'
  } >"$NEXTEP_EVIDENCE_DIR/parts/20-evil.md"
  run compose_out
  [ "$status" -eq 0 ]
  [ "$(top)" == "$before" ]
  # every closing tag of the output belongs to the structure the engine wrote
  [ "$(grep -c '</details>' <<<"$output")" -eq "$(grep -c '^<details>' <<<"$output")" ]
  ! grep -qiF '<script' <<<"$output"
  grep -qF '&lt;/details&gt;' <<<"$output" || grep -qF '&lt;/details>' <<<"$output"
  grep -qF 'truncated: this part exceeded 200 KiB' <<<"$output"
  [ "${#output}" -lt 921600 ]
  grep -qF "Evil output (written by the repository's command, not verified by the platform)" <<<"$output"
}

@test "EV4: many parts together stay under the total limit, and what does not fit is said" {
  std_repo
  std_parts
  local i
  for i in 1 2 3 4 5 6; do head -c 400000 /dev/zero | tr '\0' 'y' >"$NEXTEP_EVIDENCE_DIR/parts/20-big$i.md"; done
  run compose_out
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | wc -c)" -lt 921600 ]
  grep -qE 'detail section\(s\) omitted' <<<"$output"
  [[ "$(top | head -n 1)" == "## NEXTEP delivery evidence: ✅ VERIFIED" ]]
}

# --- EV2: never fails the job, never lies by omission --------------------------------------------------------------------------------------------
@test "EV2: with an unreadable profile, compose exits 0 and the summary has the red block plus the raw parts, never a green one" {
  std_repo
  std_parts
  printf 'kinds: [unterminated\n' >"$PLAT/contracts/package-profiles.yml"
  run "$P/evidence.sh" compose
  [ "$status" -eq 0 ]
  grep -qF '## NEXTEP delivery evidence: ❌ evidence could NOT be generated' "$GITHUB_STEP_SUMMARY"
  ! grep -qF '✅ VERIFIED' "$GITHUB_STEP_SUMMARY"
  grep -qF 'Raw part 40-packages' "$GITHUB_STEP_SUMMARY"
  grep -qF 'Package opt-in' "$GITHUB_STEP_SUMMARY"
  [[ $output == *"::warning::evidence: the checklist could not be generated"* ]]
}

@test "EV2: with a malformed root-kinds, compose exits 0 and says it could not be generated" {
  std_repo
  std_parts
  export ROOT_KINDS='not json'
  run "$P/evidence.sh" compose
  [ "$status" -eq 0 ]
  grep -qF 'evidence could NOT be generated' "$GITHUB_STEP_SUMMARY"
}

@test "EV2: with no buffer (evidence-begin did not run) compose exits 0 and says so; nothing is written as green" {
  std_repo
  unset NEXTEP_EVIDENCE_DIR
  run "$P/evidence.sh" compose
  [ "$status" -eq 0 ]
  grep -qF 'evidence could NOT be generated' "$GITHUB_STEP_SUMMARY"
  ! grep -qF '✅' "$GITHUB_STEP_SUMMARY"
}

@test "EV2: a complete block is appended to the real summary, and the not-green case raises a ::warning::" {
  std_repo
  export ENVIRONMENT=dev VALIDATIONS='Quality gate (lint and tests)=failure'
  std_parts
  run "$P/evidence.sh" compose
  [ "$status" -eq 0 ]
  head -n 1 "$GITHUB_STEP_SUMMARY" | grep -qF '## NEXTEP delivery evidence: ❌ FAILED'
  [[ $output == *"::warning::evidence: at least one check is not green"* ]]
}

# --- EV7: extending is editing data -------------------------------------------------------------------------------------------------------------
@test "EV7: a package added to kinds.frontend.required in a COPY of the profile is a new row, with no script touched; removing it brings the ➖ row back" {
  std_repo
  export ROOT_KINDS='{".":"frontend","infra":"iac"}'
  std_parts
  run compose_out
  [[ "$(row 'none defined for this kind yet')" == "| ➖ | **frontend · \`.\`**"* ]]
  ! grep -qF '`@nextep/gates` required' <<<"$output"
  yq -i '.kinds.frontend.required = ["@nextep/gates"]' "$PLAT/contracts/package-profiles.yml"
  rm -f "$NEXTEP_EVIDENCE_DIR"/parts/*.md
  std_parts
  run compose_out
  r="$(row '`@nextep/gates` required, locked, Release origin')"
  [[ $r == "| ❌ | **frontend · \`.\`** ·"* || $r == "| ⚠️ | **frontend · \`.\`** ·"* ]]
  [[ $r == *'`PF-3` not declared. **Fix:** add `@nextep/gates` to `package.json` (devDependencies)'* ]]
  [[ -z "$(row 'none defined for this kind yet')" ]]
  yq -i '.kinds.frontend.required = []' "$PLAT/contracts/package-profiles.yml"
  run compose_out
  [[ "$(row 'none defined for this kind yet')" == "| ➖ |"* ]]
}

# --- EV10 / EV3: where the writers write ------------------------------------------------------------------------------------------------------
@test "EV10: without the buffer the policy appends to the summary exactly as before; with it, to its own part and not to the summary" {
  std_repo
  unset NEXTEP_EVIDENCE_DIR
  export GUARDRAILS_RESULT=pass POLICY_PHASE=optin
  "$P/packages-policy.sh" >/dev/null
  grep -qF '### Package opt-in ✅ declared in prod' "$GITHUB_STEP_SUMMARY"
  : >"$GITHUB_STEP_SUMMARY"
  export NEXTEP_EVIDENCE_DIR="$BATS_TEST_TMPDIR/ev2"
  mkdir -p "$NEXTEP_EVIDENCE_DIR/parts"
  "$P/packages-policy.sh" >/dev/null
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
  grep -qF '### Package opt-in ✅ declared in prod' "$NEXTEP_EVIDENCE_DIR/parts/10-optin.md"
  unset POLICY_PHASE
  "$P/packages-policy.sh" >/dev/null
  grep -qF '### Package policy ✅ passed in prod' "$NEXTEP_EVIDENCE_DIR/parts/30-policy.md"
}

@test "EV10: the packages evidence run keeps the whole block without the buffer, and only the detail (no header, no validations) with it" {
  std_repo
  unset NEXTEP_EVIDENCE_DIR
  "$P/packages-evidence.sh" run >/dev/null 2>&1
  grep -qF '## @nextep/* packages evidence:' "$GITHUB_STEP_SUMMARY"
  grep -qF '### Validations' "$GITHUB_STEP_SUMMARY"
  : >"$GITHUB_STEP_SUMMARY"
  export NEXTEP_EVIDENCE_DIR="$BATS_TEST_TMPDIR/ev3"
  mkdir -p "$NEXTEP_EVIDENCE_DIR/parts"
  "$P/packages-evidence.sh" run >/dev/null 2>&1
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
  f="$NEXTEP_EVIDENCE_DIR/parts/40-packages.md"
  grep -qF 'Roots scanned' "$f"
  ! grep -qF '## @nextep/* packages evidence:' "$f"
  ! grep -qF '### Validations' "$f"
  ! grep -qF 'evidence:not-green' "$f"
  ! grep -qE '^\| (Repository|Commit|Ref|Generated|Run|Platform|Mode) \|' "$f"
}

@test "EV3: run-command.sh gives the child its own GITHUB_STEP_SUMMARY inside the buffer and leaves the real summary alone; a label cannot climb out" {
  std_repo
  export CMD='echo "### table from the CLI" >>"$GITHUB_STEP_SUMMARY"; echo stdout-line'
  run "$P/run-command.sh" "../../etc/evil label"
  [ "$status" -eq 0 ]
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
  [ -z "$(find "$NEXTEP_EVIDENCE_DIR" -mindepth 1 -not -path "$NEXTEP_EVIDENCE_DIR/parts*")" ]
  f="$(ls "$NEXTEP_EVIDENCE_DIR"/parts/20-*.md)"
  [ "$(printf '%s\n' "$f" | wc -l)" -eq 1 ]
  grep -qF '### table from the CLI' "$f"
  [[ $output == *"stdout-line"* ]]
}

@test "EV3: run-command.sh without the buffer leaves GITHUB_STEP_SUMMARY as the command finds it" {
  std_repo
  unset NEXTEP_EVIDENCE_DIR
  export CMD='echo "from the command" >>"$GITHUB_STEP_SUMMARY"'
  run "$P/run-command.sh" lint
  [ "$status" -eq 0 ]
  grep -qF 'from the command' "$GITHUB_STEP_SUMMARY"
}

@test "evidence-begin: creates the buffer with mode 0700 and exports NEXTEP_EVIDENCE_DIR through GITHUB_ENV" {
  export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner-temp" GITHUB_ENV="$BATS_TEST_TMPDIR/github-env"
  mkdir -p "$RUNNER_TEMP"
  : >"$GITHUB_ENV"
  run "$P/evidence.sh" begin
  [ "$status" -eq 0 ]
  grep -qxF "NEXTEP_EVIDENCE_DIR=$RUNNER_TEMP/nextep-evidence" "$GITHUB_ENV"
  [ "$(stat -c %a "$RUNNER_TEMP/nextep-evidence")" = 700 ]
  [ "$(stat -c %a "$RUNNER_TEMP/nextep-evidence/parts")" = 700 ]
}

@test "evidence.sh part: appends stdin to the part of the buffer, or to the summary when there is no buffer" {
  printf 'hello\n' | "$P/evidence.sh" part 50-extra
  grep -qxF hello "$NEXTEP_EVIDENCE_DIR/parts/50-extra.md"
  unset NEXTEP_EVIDENCE_DIR
  printf 'direct\n' | "$P/evidence.sh" part 50-extra
  grep -qxF direct "$GITHUB_STEP_SUMMARY"
}
