# shellcheck shell=bash
# The evidence engine, shared part (docs/runbook.md section 14). Two things live here and nowhere else:
#   1. WHERE a writer appends: `summary_target <part>`. Inside a job with the evidence buffer (evidence-begin exported NEXTEP_EVIDENCE_DIR) a writer
#      appends to a part of the buffer and the compositor writes the one real summary; without the buffer it appends to GITHUB_STEP_SUMMARY, exactly
#      as before (gate EV-SINGLE-WRITER lets only this file and the compositor name the summary).
#   2. HOW a row gets its status: the `ev_status_*` functions derive it from findings, from the result of the guard and from the outcome of a step.
#      No producer writes a status of its own (gate EV-NOLITERAL scans the scripts for it).

# evidence_buffered: succeeds when this job has the evidence buffer
evidence_buffered() {
  [[ -n ${NEXTEP_EVIDENCE_DIR-} && -d ${NEXTEP_EVIDENCE_DIR}/parts ]]
}

# summary_target <part>: the file a writer appends to. A part is `<order>-<name>` (10-optin, 20-<label>, 30-policy, 40-packages); anything outside
# [A-Za-z0-9._-] becomes '_', so a label of the caller can never climb out of the buffer.
summary_target() {
  local part=${1:?usage: summary_target <part>}
  if evidence_buffered; then
    part=${part//[^A-Za-z0-9._-]/_}
    printf '%s/parts/%s.md' "${NEXTEP_EVIDENCE_DIR%/}" "$part"
  else
    printf '%s' "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
  fi
}

# --- the derivation of a status (the vocabulary of the spec: pass | fail | advice | skip | na) -------------------------------------------------
# ev_status_from_findings <blocking findings> <advice findings>: how many findings of the row's concern are blocking-class and how many are advice.
ev_status_from_findings() {
  if (($1 > 0)); then
    printf 'fail'
  elif (($2 > 0)); then
    printf 'advice'
  else
    printf 'pass'
  fi
}

# ev_status_from_guard <result> <present>: the result of the package-guardrails step (pass | fail | warn | missing | skipped).
#   `warn` is the guard that failed in a mode that only warns: the row is a failure whose MARK (ev_mark) decides whether it blocks.
ev_status_from_guard() {
  case "${1-}" in
    pass) printf 'pass' ;;
    fail | warn | missing) printf 'fail' ;;
    skipped | "") printf 'skip' ;;
    *) printf 'fail' ;; # an unknown result is never green
  esac
}

# ev_status_from_outcome <outcome>: steps.<id>.outcome of a validation step. Only the outcome `success` is a pass.
ev_status_from_outcome() {
  case "${1-}" in
    success) printf 'pass' ;;
    skipped) printf 'skip' ;;
    *) printf 'fail' ;; # failure, cancelled or anything unknown
  esac
}

# ev_status_unproven <status> <required package rows>: a pass with nothing to evidence (no kind of the repository requires a package) is a plain fact, never a tick: `na`.
ev_status_unproven() {
  if [[ $1 == pass && ${2-0} == 0 ]]; then printf 'na'; else printf '%s' "$1"; fi
}

# ev_mark <status> <hard> <mode>: what a reader sees. `fail` blocks (❌) in enforce mode or when the check is hard; in warn mode it is a warning (⚠️).
ev_mark() {
  case "$1" in
    pass) printf '✅' ;;
    na) printf '➖' ;;
    skip) printf '⏭️' ;;
    advice) printf '⚠️' ;;
    fail)
      if [[ $2 == true || $3 == enforce ]]; then printf '❌'; else printf '⚠️'; fi
      ;;
    *) printf '❌' ;;
  esac
}

# ev_clip <text> <max>: a text of the caller reduced to something that cannot break a Markdown row (one line, no backtick, no pipe, no angle bracket)
ev_clip() {
  local s=${1-}
  s=${s//[$'\n\r\t']/ }
  s=${s//[\`|<>]/?}
  if ((${#s} > $2)); then s="${s:0:$2}…"; fi
  printf '%s' "$s"
}
