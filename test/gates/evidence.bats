#!/usr/bin/env bats
# Gates of the evidence checklist (scripts/evidence.sh, composites evidence-begin and nextep-evidence-summary, docs/runbook.md section 14). The checklist
# people screenshot as proof must be honest and extensible by data, so the rules that make it so are tests, not prose. Subjects are discovered ON DISK,
# a gate that finds none fails, and every gate is verified in red by test/bats/gates-red-evidence.bats.
#   EV-CATALOG        every id a script emits is in contracts/evidence-checks.yml and every id of the catalog has a producer (EV6)
#   EV-FIX            every id that can fail defines a Fix for every cause, never empty (EV15)
#   EV-NOLITERAL      no script writes a `pass` status outside the function that derives it (EV1)
#   EV-WIRING         the begin step is the first after the checkout, the summary step is always() and after every writer and before the end stamp (EV2, EV11)
#   EV-OUTCOME        the validations of the summary step are real outcomes of validation steps, none left out; the guard result is its output (EV1, EV11)
#   EV-SINGLE-WRITER  nobody but the engine names the real summary in code, unless declared in docs/evidence-surface.yml (EV3)
#   EV-SURFACE        every lego-*.yml is declared in docs/evidence-surface.yml with a valid adoption, and the declaration matches the disk (EV8)
#   EV-SAFE           the engine and its composites: no network, no install, no secret, no environment dump, the buffer is private (EV13)

load 'lib/gates'

EV_SURFACE=docs/evidence-surface.yml
EV_CATALOG=contracts/evidence-checks.yml
EV_BEGIN=evidence-begin
EV_SUMMARY=nextep-evidence-summary
# the engine: the files that may name the real summary because they ARE the mechanism (compositor, summary_target, the redirection of the child)
EV_ENGINE_FILES=(scripts/evidence.sh scripts/lib/evidence.sh scripts/run-command.sh)
# the composites whose steps write to the summary or the buffer before the compositor, and the steps that are validations
EV_WRITER_COMPOSITES=(nextep-packages-optin nextep-packages-policy package-guardrails nextep-packages-evidence quality-gate setup-project)
EV_VALIDATION_COMPOSITES=(node-ci quality-gate)
EV_RESULT_COMPOSITES=(package-guardrails)
EV_SUMMARY_ENV=(SCRIPTS INSTALL_DIRS PACKAGE_MANAGER ROOT_KINDS ENVIRONMENT GUARDRAILS_RESULT GUARDRAILS_COMMAND VALIDATIONS ACTION_REPOSITORY ACTION_REF)

code_lines() { grep -vE '^[[:space:]]*#' "$GATES_ROOT/$1" || true; }
composite_of() { sed -nE 's#.*/\.github/actions/([a-z0-9-]+)@.*#\1#p' <<<"$1"; }

# step_index <workflow json> <job> <composite>: the index of the first step of the job that uses the composite (-1 when none)
step_index() {
  jq -r --arg j "$2" --arg c "$3" '(.jobs[$j].steps // []) | map(.uses // "" | test("/\\.github/actions/" + $c + "@")) | index(true) // -1' <<<"$1"
}

# the workflows that declare `adopts: compose`, from the surface file
compose_workflows() { gate_json "$EV_SURFACE" | jq -r '.workflows | to_entries[] | select(.value.adopts == "compose") | .key'; }

@test "EV-CATALOG: every check id a script emits is in the catalog, and every id of the catalog has a producer (found on disk)" {
  gate_require_tools yq jq
  gate_discover EV-CATALOG scripts -type f -name '*.sh'
  local scripts=("${GATE_SUBJECTS[@]}") s id key producers="" ids found=0
  GATE_VIOLATIONS=()
  [[ -f $GATES_ROOT/$EV_CATALOG ]] || gate_violation "$EV_CATALOG" "the catalog does not exist"
  ids="$(gate_json "$EV_CATALOG" | jq -r '.checks | keys[]')"
  for s in "${scripts[@]}"; do
    # ev_add <ID> / ev_add_skip <ID> / ev_title <ID> / ev_fix <ID> <KEY>: the id is the first argument, upper case
    while IFS= read -r id; do
      [[ -n $id ]] || continue
      found=$((found + 1))
      producers+=" $id"
      grep -qxF "$id" <<<"$ids" || gate_violation "$s" "emits the check id '$id', which is not in $EV_CATALOG"
    done < <(code_lines "$s" | grep -oE '(^|[^A-Za-z_])ev_(add|add_skip|title|fix)[[:space:]]+[A-Z]+' | awk '{print $2}' | sort -u)
    # a Fix key that a producer names must exist in the catalog (ev_fix <ID> <KEY>, literal)
    while IFS= read -r key; do
      [[ -n $key ]] || continue
      id="${key%% *}"
      grep -qxF "$id" <<<"$ids" || continue
      gate_json "$EV_CATALOG" | jq -e --arg i "$id" --arg k "${key#* }" '.checks[$i].fix | has($k)' >/dev/null ||
        gate_violation "$s" "asks for the Fix '${key#* }' of $id, which the catalog does not define"
    done < <(code_lines "$s" | grep -oE '(^|[^A-Za-z_])ev_fix[[:space:]]+[A-Z]+[[:space:]]+[A-Za-z0-9_-]+' | awk '{print $2 " " $3}' | sort -u)
  done
  ((found > 0)) || gate_violation "scripts" "no script emits a check id (a gate that finds nothing proves nothing)"
  for id in $ids; do
    [[ " $producers " == *" $id "* ]] || gate_violation "$EV_CATALOG" "the check '$id' has no producer in scripts/ (stale entry)"
  done
  gate_finish EV-CATALOG
}

@test "EV-FIX: every check that can fail defines a non-empty Fix for each cause, and every group a row can use exists" {
  gate_require_tools yq jq
  gate_discover EV-FIX contracts -maxdepth 1 -type f -name 'evidence-checks.yml'
  GATE_VIOLATIONS=()
  local id n
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    if gate_json "$EV_CATALOG" | jq -e --arg i "$id" '.checks[$i].can_fail == false' >/dev/null; then continue; fi
    n="$(gate_json "$EV_CATALOG" | jq -r --arg i "$id" '(.checks[$i].fix // {}) | length')"
    ((n > 0)) || gate_violation "$EV_CATALOG" "the check '$id' can fail and has no fix (every row that is not green carries its Fix)"
    gate_json "$EV_CATALOG" | jq -e --arg i "$id" '(.checks[$i].fix // {}) | to_entries | all(.value | type == "string" and (gsub("[[:space:]]"; "") | length > 0))' >/dev/null ||
      gate_violation "$EV_CATALOG" "the check '$id' has a Fix that is empty or not a string"
    gate_json "$EV_CATALOG" | jq -e --arg i "$id" '.checks[$i].title | type == "string" and length > 0' >/dev/null ||
      gate_violation "$EV_CATALOG" "the check '$id' has no title"
  done < <(gate_json "$EV_CATALOG" | jq -r '.checks | keys[]')
  gate_json "$EV_CATALOG" | jq -e '.groups | has("optin") and has("packages") and has("pipeline")' >/dev/null ||
    gate_violation "$EV_CATALOG" "the groups optin, packages and pipeline must be defined"
  gate_finish EV-FIX
}

@test "EV-NOLITERAL: no script writes a pass status of its own: the status of a row is derived in scripts/lib/evidence.sh" {
  gate_require_tools yq jq
  gate_discover EV-NOLITERAL scripts -type f -name '*.sh'
  local scripts=("${GATE_SUBJECTS[@]}") s lines line
  GATE_VIOLATIONS=()
  for s in "${scripts[@]}"; do
    [[ $s != scripts/lib/evidence.sh ]] || continue
    lines="$(code_lines "$s" | grep -nE '(^|[^A-Za-z_])(status|vstatus|pk_status|gstatus)[\"'"'"']?[[:space:]]*[:=][[:space:]]*[\"'"'"']?pass|ev_(add|push)[[:space:]]+[A-Z]+[^|]*[[:space:]]pass[[:space:]]' || true)"
    while IFS= read -r line; do
      [[ -n $line ]] && gate_violation "$s" "line ${line%%:*} writes a pass status literal: the status of a row comes from the ev_status_* functions of scripts/lib/evidence.sh"
    done <<<"$lines"
  done
  [[ -f $GATES_ROOT/scripts/lib/evidence.sh ]] || gate_violation "scripts/lib/evidence.sh" "the file that derives the status does not exist"
  gate_finish EV-NOLITERAL
}

@test "EV-WIRING: in every composing workflow the begin step is first after the checkout, the summary step is always() and sits after every writer and before the end stamp" {
  gate_require_tools yq jq
  gate_discover EV-WIRING "$EV_SURFACE" -type f
  GATE_VIOLATIONS=()
  local name wf json job begin summary checkout stamp c idx cond n found=0 wc
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    found=$((found + 1))
    wf=".github/workflows/$name.yml"
    [[ -f $GATES_ROOT/$wf ]] || { gate_violation "$wf" "is declared compose in $EV_SURFACE but does not exist"; continue; }
    json="$(gate_json "$wf")"
    job=quality-and-security-gate
    begin="$(step_index "$json" "$job" "$EV_BEGIN")"
    summary="$(step_index "$json" "$job" "$EV_SUMMARY")"
    checkout="$(jq -r --arg j "$job" '(.jobs[$j].steps // []) | map(.uses // "" | test("^actions/checkout@")) | index(true) // -1' <<<"$json")"
    stamp="$(jq -r --arg j "$job" '(.jobs[$j].steps // []) | map(.id // "") | index("stamp-end") // -1' <<<"$json")"
    ((begin >= 0)) || gate_violation "$wf" "job '$job' has no step that uses the $EV_BEGIN composite"
    ((summary >= 0)) || gate_violation "$wf" "job '$job' has no step that uses the $EV_SUMMARY composite"
    ((checkout >= 0)) || gate_violation "$wf" "job '$job' has no checkout step"
    if ((begin >= 0 && checkout >= 0)); then
      ((begin == checkout + 1)) || gate_violation "$wf" "the $EV_BEGIN step must be the first step after the checkout (it is at $begin, the checkout at $checkout): a writer before it would write to the real summary"
    fi
    if ((summary >= 0)); then
      cond="$(jq -r --arg j "$job" --argjson i "$summary" '.jobs[$j].steps[$i].if // ""' <<<"$json")"
      [[ $cond == *"always()"* ]] || gate_violation "$wf" "the $EV_SUMMARY step has no always() in its 'if:' (found '${cond:-none}'): it would not be written when the validation failed"
      [[ $cond == *"inputs.packages-evidence"* ]] || gate_violation "$wf" "the $EV_SUMMARY step is not conditioned on inputs.packages-evidence"
      jq -e --arg j "$job" --argjson i "$summary" '.jobs[$j].steps[$i]["continue-on-error"] != true' <<<"$json" >/dev/null ||
        gate_violation "$wf" "the $EV_SUMMARY step sets continue-on-error: the script itself never fails the job, and the gate G-COE forbids it"
      ((stamp < 0 || summary < stamp)) || gate_violation "$wf" "the $EV_SUMMARY step must come BEFORE the 'Stamp the end' step (gate T9 keeps that stamp last)"
      for c in "${EV_WRITER_COMPOSITES[@]}"; do
        idx="$(step_index "$json" "$job" "$c")"
        ((idx < 0 || idx < summary)) || gate_violation "$wf" "the step that uses $c (at $idx) comes AFTER the $EV_SUMMARY step ($summary): a writer after the compositor would write to the real summary"
      done
      # every step of the job that comes after the compositor and before the stamp could write: there must be none
      n="$(jq -r --arg j "$job" --argjson i "$summary" --argjson s "$stamp" '(.jobs[$j].steps // []) | to_entries | map(select(.key > $i and (($s < 0) or .key < $s))) | length' <<<"$json")"
      ((n == 0)) || gate_violation "$wf" "$n step(s) sit between the $EV_SUMMARY step and the end stamp: nothing may run after the compositor"
    fi
    if ((begin >= 0)); then
      cond="$(jq -r --arg j "$job" --argjson i "$begin" '.jobs[$j].steps[$i].if // ""' <<<"$json")"
      [[ $cond == *"inputs.packages-evidence"* ]] || gate_violation "$wf" "the $EV_BEGIN step is not conditioned on inputs.packages-evidence (with it off, no buffer is created and every writer appends to the summary)"
    fi
    # the input stays a boolean that defaults to true, in the workflow and in its contract (I1: the name and meaning are a contract)
    jq -e '.on.workflow_call.inputs["packages-evidence"] | (.type == "boolean" and .default == true and ((.required // false) == false))' <<<"$json" >/dev/null ||
      gate_violation "$wf" "input 'packages-evidence' must be a boolean, not required, with default true"
    wc="contracts/$name.contract.yml"
    gate_json "$wc" | jq -e '.inputs["packages-evidence"] | (.type == "boolean" and .default == true)' >/dev/null ||
      gate_violation "$wc" "input 'packages-evidence' must be a boolean with default true (as in the workflow)"
    # the composite hands the script every variable it reads and nothing else
    while IFS= read -r c; do
      [[ -n $c ]] || continue
      jq -e --arg j "$job" --argjson i "$summary" --arg k "$c" '.jobs[$j].steps[$i].with[$k] != null' <<<"$json" >/dev/null 2>&1 ||
        gate_violation "$wf" "the $EV_SUMMARY step does not pass '$c' (the evidence would be derived from nothing)"
    done < <(printf '%s\n' install-dirs package-manager environment root-kinds guardrails-result guardrails-command validations)
  done < <(compose_workflows)
  ((found > 0)) || gate_violation "$EV_SURFACE" "no workflow is declared compose (a gate that finds nothing proves nothing)"
  # the composite itself: every step is always()
  if [[ -f $GATES_ROOT/.github/actions/$EV_SUMMARY/action.yml ]]; then
    gate_json ".github/actions/$EV_SUMMARY/action.yml" | jq -e '[.runs.steps[] | select((.if // "") | contains("always()") | not)] | length == 0' >/dev/null ||
      gate_violation ".github/actions/$EV_SUMMARY/action.yml" "a step of the composite has no 'if: always()': with a failed validation before it, it would be skipped"
  else
    gate_violation ".github/actions/$EV_SUMMARY/action.yml" "the composite does not exist"
  fi
  [[ -f $GATES_ROOT/.github/actions/$EV_BEGIN/action.yml ]] || gate_violation ".github/actions/$EV_BEGIN/action.yml" "the composite does not exist"
  gate_finish EV-WIRING
}

@test "EV-OUTCOME: the validations of the summary step are steps.<id>.outcome of validation steps that run before it; none is left out, none is a fixed text; the guard result is an output" {
  gate_require_tools yq jq
  gate_discover EV-OUTCOME "$EV_SURFACE" -type f
  GATE_VIOLATIONS=()
  local name wf json job summary vals line id at i n c step_id uses lines=0 found=0 gres sname old oldvals
  local outcome_re='^[^=]+=\$\{\{ steps\.([A-Za-z0-9_-]+)\.outcome \}\}$'
  local result_re='^\$\{\{ steps\.([A-Za-z0-9_-]+)\.outputs\.result \}\}$'
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    wf=".github/workflows/$name.yml"
    [[ -f $GATES_ROOT/$wf ]] || continue
    found=$((found + 1))
    json="$(gate_json "$wf")"
    job=quality-and-security-gate
    summary="$(step_index "$json" "$job" "$EV_SUMMARY")"
    ((summary >= 0)) || continue
    vals="$(jq -r --arg j "$job" --argjson i "$summary" '.jobs[$j].steps[$i].with.validations // ""' <<<"$json")"
    declare -A referenced=()
    lines=0
    while IFS= read -r line; do
      [[ -n ${line//[[:space:]]/} ]] || continue
      lines=$((lines + 1))
      if [[ $line =~ $outcome_re ]]; then
        id="${BASH_REMATCH[1]}"
        at="$(jq -r --arg j "$job" --arg id "$id" '(.jobs[$j].steps // []) | map(.id // "") | index($id) // -1' <<<"$json")"
        if ((at < 0)); then
          gate_violation "$wf" "the validation '${line%%=*}' reads steps.$id.outcome but no step of the job has that id"
        elif ((at >= summary)); then
          gate_violation "$wf" "the validation '${line%%=*}' reads steps.$id.outcome of a step that does not run BEFORE the summary step"
        else
          referenced[$id]=1
          uses="$(jq -r --argjson a "$at" --arg j "$job" '.jobs[$j].steps[$a].uses // ""' <<<"$json")"
          c="$(composite_of "$uses")"
          [[ -n $c && " ${EV_VALIDATION_COMPOSITES[*]} " == *" $c "* ]] ||
            gate_violation "$wf" "the validation '${line%%=*}' reads steps.$id.outcome, which is not a validation step (it must use one of: ${EV_VALIDATION_COMPOSITES[*]})"
        fi
      else
        gate_violation "$wf" "the validation line '$line' is not '<label>=\${{ steps.<id>.outcome }}': a fixed value is exactly what the checklist must never carry"
      fi
    done <<<"$vals"
    ((lines > 0)) || gate_violation "$wf" "the summary step reports no validation"
    n="$(jq -r --arg j "$job" '(.jobs[$j].steps // []) | length' <<<"$json")"
    for ((i = 0; i < n; i++)); do
      uses="$(jq -r --argjson a "$i" --arg j "$job" '.jobs[$j].steps[$a].uses // ""' <<<"$json")"
      c="$(composite_of "$uses")"
      [[ -n $c && " ${EV_VALIDATION_COMPOSITES[*]} " == *" $c "* ]] || continue
      step_id="$(jq -r --argjson a "$i" --arg j "$job" '.jobs[$j].steps[$a].id // ""' <<<"$json")"
      if [[ -z $step_id ]]; then
        gate_violation "$wf" "the step '$(jq -r --argjson a "$i" --arg j "$job" '.jobs[$j].steps[$a].name // "(unnamed)"' <<<"$json")' uses the $c validation composite and has no id, so its outcome cannot be reported"
      elif [[ -z ${referenced[$step_id]:-} ]]; then
        gate_violation "$wf" "the validation step '$step_id' ($c) is not reported by the summary step"
      fi
    done
    unset referenced
    # the guard: its REAL result (an output), never the outcome of its step, which succeeds when it only warns
    gres="$(jq -r --arg j "$job" --argjson i "$summary" '.jobs[$j].steps[$i].with["guardrails-result"] // ""' <<<"$json")"
    if [[ $gres =~ $result_re ]]; then
      id="${BASH_REMATCH[1]}"
      at="$(jq -r --arg j "$job" --arg id "$id" '(.jobs[$j].steps // []) | map(.id // "") | index($id) // -1' <<<"$json")"
      uses="$(jq -r --argjson a "$at" --arg j "$job" '(.jobs[$j].steps[$a].uses // "")' <<<"$json" 2>/dev/null || true)"
      c="$(composite_of "$uses")"
      { ((at >= 0 && at < summary)) && [[ " ${EV_RESULT_COMPOSITES[*]} " == *" $c "* ]]; } ||
        gate_violation "$wf" "guardrails-result must be steps.<id>.outputs.result of a package-guardrails step that runs before the summary step (found '$gres')"
    else
      gate_violation "$wf" "guardrails-result must be \${{ steps.<id>.outputs.result }} (the real result of the guard), found '${gres:-nothing}'"
    fi
    # the old evidence step (it keeps writing the Packages part) reports the same validations: the two cannot drift apart
    old="$(step_index "$json" "$job" nextep-packages-evidence)"
    if ((old >= 0)); then
      oldvals="$(jq -r --arg j "$job" --argjson i "$old" '.jobs[$j].steps[$i].with.validations // ""' <<<"$json" | grep -F 'steps.' | grep -v 'outputs.result' | sort || true)"
      sname="$(grep -F 'steps.' <<<"$vals" | sort || true)"
      [[ $oldvals == "$sname" ]] || gate_violation "$wf" "the validations of the summary step differ from those of the packages evidence step (the guard line aside): the two must report the same outcomes"
    fi
  done < <(compose_workflows)
  ((found > 0)) || gate_violation "$EV_SURFACE" "no workflow is declared compose (a gate that finds nothing proves nothing)"
  gate_finish EV-OUTCOME
}

@test "EV-SINGLE-WRITER: nobody but the engine names the real summary in code, unless docs/evidence-surface.yml declares it (and an entry that no longer applies fails as stale)" {
  gate_require_tools yq jq
  gate_discover EV-SINGLE-WRITER scripts .github/actions -type f \( -name '*.sh' -o -name '*.yml' \)
  local files=("${GATE_SUBJECTS[@]}") f entry declared="" e wf kind adopts
  GATE_VIOLATIONS=()
  for f in "${files[@]}"; do
    code_lines "$f" | grep -q 'GITHUB_STEP_SUMMARY' || continue
    [[ " ${EV_ENGINE_FILES[*]} " != *" $f "* ]] || continue
    entry="$(gate_json "$EV_SURFACE" | jq -c --arg f "$f" '.writers[]? | select(.file == $f)')"
    if [[ -z $entry ]]; then
      gate_violation "$f" "names GITHUB_STEP_SUMMARY in code and is neither the engine nor declared under 'writers' in $EV_SURFACE: with the evidence buffer a writer appends through summary_target, never to the real summary"
    fi
  done
  # the entries: the file must exist and still name the summary; a writer of a workflow must belong to a workflow that is still exempt
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    e="$(jq -r '.file' <<<"$entry")"
    declared+=" $e"
    if [[ ! -f $GATES_ROOT/$e ]]; then
      gate_violation "$EV_SURFACE" "the writer '$e' does not exist (stale entry)"
      continue
    fi
    code_lines "$e" | grep -q 'GITHUB_STEP_SUMMARY' || gate_violation "$EV_SURFACE" "the writer '$e' no longer names GITHUB_STEP_SUMMARY in code (stale entry)"
    wf="$(jq -r '.workflow // ""' <<<"$entry")"
    if [[ -n $wf ]]; then
      adopts="$(gate_json "$EV_SURFACE" | jq -r --arg w "$wf" '.workflows[$w].adopts // "undeclared"')"
      [[ $adopts == exempt ]] || gate_violation "$EV_SURFACE" "the writer '$e' belongs to '$wf', which is '$adopts' and not exempt: the entry must go when the workflow adopts the checklist"
    elif [[ -z "$(jq -r '.job // ""' <<<"$entry")" && "$(jq -r '.internal // false' <<<"$entry")" != true ]]; then
      gate_violation "$EV_SURFACE" "the writer '$e' declares neither a workflow, a job nor internal: true"
    fi
  done < <(gate_json "$EV_SURFACE" | jq -c '.writers[]?')
  # the engine files must exist (a renamed engine file would otherwise leave the exemption pointing at nothing)
  for e in "${EV_ENGINE_FILES[@]}"; do
    [[ -f $GATES_ROOT/$e ]] || gate_violation "$e" "is in the engine list of the gate EV-SINGLE-WRITER but does not exist (stale entry)"
  done
  gate_finish EV-SINGLE-WRITER
}

@test "EV-SURFACE: every lego-*.yml is declared with a valid adoption and a reason when exempt; entries of workflows that no longer exist fail as stale" {
  gate_require_tools yq jq
  gate_discover_lego_workflows EV-SURFACE
  local workflows=("${GATE_SUBJECTS[@]}") wf name adopts reason json carries entry
  GATE_VIOLATIONS=()
  [[ -f $GATES_ROOT/$EV_SURFACE ]] || gate_violation "$EV_SURFACE" "the coverage file does not exist"
  for wf in "${workflows[@]}"; do
    name="$(basename "$wf" .yml)"
    adopts="$(gate_json "$EV_SURFACE" | jq -r --arg n "$name" '.workflows[$n].adopts // ""')"
    reason="$(gate_json "$EV_SURFACE" | jq -r --arg n "$name" '.workflows[$n].reason // ""')"
    case "$adopts" in
      compose | summary-format) ;;
      exempt) [[ -n ${reason//[[:space:]]/} ]] || gate_violation "$EV_SURFACE" "'$name' is exempt without a reason" ;;
      "") gate_violation "$wf" "is not declared in $EV_SURFACE (every lego-*.yml says what it does with the evidence checklist)" ;;
      *) gate_violation "$EV_SURFACE" "'$name' has the unknown adoption '$adopts' (compose | summary-format | exempt)" ;;
    esac
    # the declaration matches the disk: a workflow that carries the composite must be compose, and a compose one must carry it
    json="$(gate_json "$wf")"
    carries="$(jq -r --arg c "/.github/actions/$EV_SUMMARY@" '[.jobs[]?.steps[]? | select((.uses // "") | contains($c))] | length' <<<"$json")"
    if ((carries > 0)) && [[ $adopts != compose ]]; then
      gate_violation "$wf" "carries the $EV_SUMMARY composite but $EV_SURFACE declares it '${adopts:-undeclared}' (declare compose)"
    elif ((carries == 0)) && [[ $adopts == compose ]]; then
      gate_violation "$wf" "is declared compose in $EV_SURFACE but does not carry the $EV_SUMMARY composite"
    fi
  done
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    [[ -f $GATES_ROOT/.github/workflows/$entry.yml ]] || gate_violation "$EV_SURFACE" "declares '$entry', whose workflow no longer exists (stale entry)"
  done < <(gate_json "$EV_SURFACE" | jq -r '.workflows | keys[]')
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    [[ -f $GATES_ROOT/.github/workflows/$entry ]] || gate_violation "$EV_SURFACE" "declares '$entry' as not invocable, but the file no longer exists (stale entry)"
  done < <(gate_json "$EV_SURFACE" | jq -r '."not-invocable" | keys[]')
  gate_finish EV-SURFACE
}

@test "EV-SAFE: the engine and its composites use no network, no install, no secret, no environment dump; the buffer is private; the Platform comes from the action context" {
  gate_require_tools yq jq
  gate_discover EV-SAFE scripts/evidence.sh scripts/lib/evidence.sh ".github/actions/$EV_BEGIN" ".github/actions/$EV_SUMMARY" -type f
  local subjects=("${GATE_SUBJECTS[@]}") s key line lines
  GATE_VIOLATIONS=()
  for s in "${subjects[@]}"; do
    lines="$(code_lines "$s" | grep -nE '(^|[^A-Za-z0-9_.-])(curl|wget|gh|aws|az|npx|yarn|docker|ssh|nc|ncat)([^A-Za-z0-9_-]|$)|(npm|pnpm)[[:space:]]+(i|install|ci|add|dlx|exec|run|x|update|publish)([^A-Za-z]|$)' || true)"
    while IFS= read -r line; do
      [[ -n $line ]] && gate_violation "$s" "line ${line%%:*} runs a network, install or package-manager command: the engine reads files and nothing else"
    done <<<"$lines"
    lines="$(code_lines "$s" | grep -nE 'INTERNAL_DENYLIST|CODEARTIFACT|GITHUB_TOKEN|GH_TOKEN|secrets\.|github\.token|id-token|printenv|declare -p|export -p|(^|[;&|[:space:]])env([[:space:]]*($|[|;>&]))|set -[a-z]*x|BASH_XTRACEFD|continue-on-error|permissions:' || true)"
    while IFS= read -r line; do
      [[ -n $line ]] && gate_violation "$s" "line ${line%%:*} reads a secret, dumps the environment, traces the shell, sets permissions or uses continue-on-error"
    done <<<"$lines"
    lines="$(code_lines "$s" | grep -niE 'job_workflow_ref' || true)"
    while IFS= read -r line; do
      [[ -n $line ]] && gate_violation "$s" "line ${line%%:*} references job_workflow_ref: an OIDC claim the github context lacks; use github.action_repository and github.action_ref"
    done <<<"$lines"
  done
  # the composites: no other action inside (G11), the env of each step is the declared one, and the script they run is the engine's
  for s in ".github/actions/$EV_BEGIN/action.yml" ".github/actions/$EV_SUMMARY/action.yml"; do
    [[ -f $GATES_ROOT/$s ]] || { gate_violation "$s" "the composite does not exist"; continue; }
    gate_json "$s" | jq -e '[.runs.steps[] | select(has("uses"))] | length == 0' >/dev/null || gate_violation "$s" "uses another action (gate G11 forbids a composite inside a composite)"
    gate_json "$s" | jq -e '[.runs.steps[].run // ""] | all(contains("evidence.sh"))' >/dev/null || gate_violation "$s" "a step runs something other than scripts/evidence.sh"
  done
  if [[ -f $GATES_ROOT/.github/actions/$EV_SUMMARY/action.yml ]]; then
    while IFS= read -r key; do
      [[ " ${EV_SUMMARY_ENV[*]} " == *" $key "* ]] || gate_violation ".github/actions/$EV_SUMMARY/action.yml" "hands the variable '$key' to the script: only ${EV_SUMMARY_ENV[*]} are allowed (no secret, no token)"
    done < <(gate_json ".github/actions/$EV_SUMMARY/action.yml" | jq -r '[.runs.steps[].env // {} | keys[]] | unique | .[]')
    gate_json ".github/actions/$EV_SUMMARY/action.yml" | jq -e '[.runs.steps[].env.ACTION_REPOSITORY // empty] | any(. == "${{ github.action_repository }}")' >/dev/null ||
      gate_violation ".github/actions/$EV_SUMMARY/action.yml" "must hand ACTION_REPOSITORY: \${{ github.action_repository }} to the script (the platform that ran)"
    gate_json ".github/actions/$EV_SUMMARY/action.yml" | jq -e '[.runs.steps[].env.ACTION_REF // empty] | any(. == "${{ github.action_ref }}")' >/dev/null ||
      gate_violation ".github/actions/$EV_SUMMARY/action.yml" "must hand ACTION_REF: \${{ github.action_ref }} to the script (the commit or tag of the platform that ran)"
  fi
  # the buffer: created private, inside RUNNER_TEMP
  code_lines scripts/evidence.sh | grep -q 'umask 077' || gate_violation "scripts/evidence.sh" "must create the buffer with 'umask 077'"
  code_lines scripts/evidence.sh | grep -qE 'chmod 700' || gate_violation "scripts/evidence.sh" "must chmod the buffer 700"
  code_lines scripts/evidence.sh | grep -q 'RUNNER_TEMP' || gate_violation "scripts/evidence.sh" "must create the buffer inside RUNNER_TEMP"
  code_lines scripts/evidence.sh | grep -qE '^set -euo pipefail$' || gate_violation "scripts/evidence.sh" "must start with 'set -euo pipefail'"
  gate_finish EV-SAFE
}
