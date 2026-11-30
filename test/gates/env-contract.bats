#!/usr/bin/env bats
# G4 (wiring) — nothing writes to $GITHUB_ENV (credentials would be visible to every later step). The ONE exception is the evidence engine
# (docs/runbook.md section 14): scripts/evidence.sh exports NEXTEP_EVIDENCE_DIR, the path of the evidence buffer, which is a directory name and no
# credential. The gate lets that file name GITHUB_ENV only on the lines that export that one variable; anything else it writes is a violation.
# G25 (wiring) — DATABASE_URL only appears inside the migrate composite; the behavioural half of G25
# (the commands see the contract variables and nothing else) is test/bats/run-migration.bats.

load 'lib/gates'

@test "G4: no workflow, composite or script writes to GITHUB_ENV" {
  gate_discover G4 .github scripts -type f
  local f
  local other
  for f in "${GATE_SUBJECTS[@]}"; do
    grep -qE 'GITHUB_ENV' "$GATES_ROOT/$f" || continue
    if [[ $f == scripts/evidence.sh ]]; then
      other="$(grep -vE '^[[:space:]]*#' "$GATES_ROOT/$f" | grep 'GITHUB_ENV' | grep -vE 'NEXTEP_EVIDENCE_DIR=%s|require_env RUNNER_TEMP GITHUB_ENV' || true)"
      [[ -z $other ]] || gate_violation "$f" "writes to GITHUB_ENV something other than NEXTEP_EVIDENCE_DIR (the only variable the evidence engine may export)"
      continue
    fi
    gate_violation "$f" "references GITHUB_ENV (credentials and URLs must live only in the env: of the step that uses them)"
  done
  gate_finish G4
}

@test "G25: DATABASE_URL is referenced only by the migrate composite under .github/" {
  gate_discover G25 .github -type f
  local f
  for f in "${GATE_SUBJECTS[@]}"; do
    [[ $f == .github/actions/migrate/* ]] && continue
    grep -qE '(^|[^A-Za-z_])DATABASE_URL' "$GATES_ROOT/$f" && gate_violation "$f" "references DATABASE_URL outside the migrate composite"
  done
  gate_finish G25
}
