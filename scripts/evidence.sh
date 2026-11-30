#!/usr/bin/env bash
# The evidence engine of a gate job (docs/runbook.md section 14). The summary of a job is only ever APPENDED to, and the checklist needs the result of
# steps that run after the ones that write: the only way to put it first is that nobody writes before it. So the steps of the job write to a BUFFER
# and one step at the end composes the real summary: the checklist on top (derived from data), the detail of every writer collapsed below.
#   evidence.sh begin     creates the buffer ($RUNNER_TEMP/nextep-evidence/parts, mode 0700) and exports NEXTEP_EVIDENCE_DIR through GITHUB_ENV.
#                         It is the first step after the checkout, so every writer that follows finds it.
#   evidence.sh part <n>  appends stdin to the part <n> of the buffer (or to the summary when the job has no buffer).
#   evidence.sh compose   composes the summary in a CHILD process and appends only a COMPLETE block. It NEVER fails the job: if the child breaks, the
#                         summary gets a red block "evidence could NOT be generated" and the raw parts (the information is not lost), plus a ::warning::.
#   evidence.sh render    (what `compose` runs; used by the tests) prints the composed Markdown to stdout, non-zero on an internal error.
# The checklist is DERIVED, never written: the rows come from `packages-evidence.sh findings` (the same reading of the disk the policy uses, so the two
# cannot disagree), from the profile (contracts/package-profiles.yml), from the result of the package guard and from the outcomes of the validation
# steps. The status of a row is derived by lib/evidence.sh (EV1). The words of every row, and the Fix of every row that is not green, live in
# contracts/evidence-checks.yml. The mode (a failure is a blocker or a warning) is the answer of enforcement_mode for ENVIRONMENT: this script never
# compares an environment name.
# Env (compose): NEXTEP_EVIDENCE_DIR (the buffer) ENVIRONMENT ROOT_KINDS INSTALL_DIRS PACKAGE_MANAGER (as for packages-evidence.sh)
#      VALIDATIONS      one `<label>=<outcome>` per line, outcome = steps.<id>.outcome of a validation step (never a fixed value)
#      GUARDRAILS_RESULT  pass | fail | warn | missing | skipped: steps.<id>.outputs.result of the package-guardrails step
#      GUARDRAILS_COMMAND the command of the guard, only to name it in its row
#      ACTION_REPOSITORY ACTION_REF  github.action_repository and github.action_ref of the composite: the platform code that ran
#      GITHUB_REPOSITORY GITHUB_SHA GITHUB_REF GITHUB_SERVER_URL GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_STEP_SUMMARY (set by the runner)
# What it never does: network, secrets, a command of the caller, an environment dump. It reads the buffer, the files `findings` reads and two YAML files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$here/lib/common.sh"
# shellcheck source=lib/enforcement.sh
source "$here/lib/enforcement.sh"
# shellcheck source=lib/root-kinds.sh
source "$here/lib/root-kinds.sh"
# shellcheck source=lib/safe-text.sh
source "$here/lib/safe-text.sh"
# shellcheck source=lib/guardrails.sh
source "$here/lib/guardrails.sh"
# shellcheck source=lib/evidence.sh
source "$here/lib/evidence.sh"
# a '&' in a replacement is text, never "the matched string" (bash 5.2 patsub_replacement)
shopt -u patsub_replacement 2>/dev/null || true
PROFILES_FILE="$here/../contracts/package-profiles.yml"
CATALOG_FILE="$here/../contracts/evidence-checks.yml"
PART_MAX=204800   # 200 KiB per part
TOTAL_MAX=921600  # 900 KiB for the whole block (GitHub's limit is 1 MiB per step)
TICK=$'\x60'
US=$'\x1f'
CAUSE_SEP=' · '

# --- begin / part -------------------------------------------------------------------------------------------------------------------------
begin() {
  require_env RUNNER_TEMP GITHUB_ENV
  local dir="${RUNNER_TEMP%/}/nextep-evidence"
  (
    umask 077
    mkdir -p "$dir/parts"
    rm -f "$dir"/parts/*.md
  )
  chmod 700 "$dir" "$dir/parts"
  printf 'NEXTEP_EVIDENCE_DIR=%s\n' "$dir" >>"$GITHUB_ENV"
  log "evidence buffer ready"
}

part() {
  local name=${1:?usage: evidence.sh part <name>}
  cat >>"$(summary_target "$name")"
}

# --- text helpers -------------------------------------------------------------------------------------------------------------------------
code() { printf '%s%s%s' "$TICK" "$1" "$TICK"; }

# part_body <file>: the content of a part, ready for a <details>: no CR or NUL, cut at PART_MAX with a note, every '<' escaped (nothing a command wrote
# can open or close a tag), leading and trailing blank lines trimmed.
part_body() {
  local f=$1 size
  size="$(wc -c <"$f" | tr -d '[:space:]')"
  {
    LC_ALL=C head -c "$PART_MAX" "$f" | tr -d '\r\000' | if command -v iconv >/dev/null 2>&1; then iconv -f UTF-8 -t UTF-8 -c 2>/dev/null || cat; else cat; fi |
      sed 's/</\&lt;/g'
    ((size <= PART_MAX)) || printf '\n_(truncated: this part exceeded 200 KiB)_\n'
  } | awk 'NF { started = 1 } started { buf[++n] = $0; if (NF) last = n } END { for (i = 1; i <= last; i++) print buf[i] }'
}

# --- the catalog --------------------------------------------------------------------------------------------------------------------------
# ev_fix <id> <cause> [name=value ...]: the Fix text of the catalog with its placeholders resolved. An empty text or a placeholder left unresolved
# is a defect of the engine and stops the composition (EV15: never a row without its Fix, never a `<package>` printed).
ev_fix() {
  local id=$1 key=$2 text pair k
  shift 2
  text="$(jq -r --arg id "$id" --arg k "$key" '.checks[$id].fix[$k] // ""' "$work/catalog.json")"
  [[ -n $text ]] || die "evidence: the catalog has no Fix for $id/$key"
  for pair in "$@"; do
    k="${pair%%=*}"
    text="${text//"<$k>"/${pair#*=}}"
  done
  if [[ $text =~ [\<][a-z][a-z-]*[\>] ]]; then die "evidence: the Fix of $id/$key has an unresolved placeholder ${BASH_REMATCH[0]}"; fi
  printf '%s' "$text"
}

# the catalog title of a check with its placeholders resolved
ev_title() {
  local id=$1 text pair k
  shift
  text="$(jq -r --arg id "$id" '.checks[$id].title // ""' "$work/catalog.json")"
  [[ -n $text ]] || die "evidence: the catalog has no title for $id"
  for pair in "$@"; do
    k="${pair%%=*}"
    text="${text//"<$k>"/${pair#*=}}"
  done
  printf '%s' "$text"
}

ROWS=()
COUNT_BLOCK=0 COUNT_WARN=0 COUNT_NA=0 COUNT_SKIP=0 PKG_PASS=0 PKG_ROWS=0
FIRST_BAD=""

# ev_push <mark> <group cell> <title cell> <result>: the one place that records a row and counts it
ev_push() {
  case "$1" in
    '❌') COUNT_BLOCK=$((COUNT_BLOCK + 1)) ;;
    '⚠️') COUNT_WARN=$((COUNT_WARN + 1)) ;;
    '➖') COUNT_NA=$((COUNT_NA + 1)) ;;
    '⏭️') COUNT_SKIP=$((COUNT_SKIP + 1)) ;;
    *) ;;
  esac
  case "$1" in
    '✅' | '➖') ;;
    *)
      # what a later skipped row names as its blocker: plain text, nothing that could close a code span
      [[ -n $FIRST_BAD ]] || FIRST_BAD="$(ev_clip "$(printf '%s %s' "$2" "$3" | tr -d '*\140')" 70)"
      ;;
  esac
  ROWS+=("| $1 | $2 · $3 | $4 |")
}

# ev_add <ID> <group cell> <title cell> <status> <hard> <text> <fix key> [name=value ...]
#   status   derived by lib/evidence.sh (never written here); hard = true for a validation (a failure blocks in every mode)
#   text     the result of a green or not applicable row; for any other row, the CAUSE (the Fix is appended from the catalog)
ev_add() {
  local id=$1 group=$2 title=$3 status=$4 hard=$5 text=$6 key=$7 mark result fix
  shift 7
  mark="$(ev_mark "$status" "$hard" "$MODE")"
  result=$text
  case "$mark" in
    '✅' | '➖') ;;
    *)
      [[ -n $key ]] || die "evidence: the row $id has no Fix (EV15)"
      fix="$(ev_fix "$id" "$key" "$@")"
      result="$text. **Fix:** $fix"
      ;;
  esac
  if [[ $id == PKG && $status == pass ]]; then PKG_PASS=$((PKG_PASS + 1)); fi
  ev_push "$mark" "$group" "$title" "$result"
}

# ev_add_skip <ID> <group cell> <title cell> <hard> <cause when the opt-in failed> <cause otherwise>: a row that could not run. It names what stopped it:
# the opt-in when that failed, else the first row above that is not green, else the Fix says to open the log (never a skip without its Fix, EV15).
ev_add_skip() {
  local id=$1
  if ((OPTIN_FAILED)); then
    ev_add "$id" "$2" "$3" skip "$4" "$5" SKIP "blocker=the opt-in" "detail=root-kinds"
  elif [[ -n $FIRST_BAD ]]; then
    ev_add "$id" "$2" "$3" skip "$4" "$6" SKIP "blocker=the first failing row above" "detail=$FIRST_BAD"
  else
    ev_add "$id" "$2" "$3" skip "$4" "$6" SKIP_UNKNOWN
  fi
}

# --- the composition ----------------------------------------------------------------------------------------------------------------------
# findings of a concern: f_list <ids as a JSON array> <root> <package>  -> one compact JSON object per line
f_list() {
  jq -c --argjson ids "$1" --arg r "$2" --arg p "$3" '.[] | select((.id | IN($ids[])) and .root == $r and ((.package // "") == $p))' <<<"$FINDINGS_JSON"
}

pf3_cause() { # the short cause of a PF-3 from its detail
  case "$1" in
    "it is declared but with a problem"*) printf 'declared with a problem (see *Packages* below)' ;;
    "it is only declared as an in-repo package"*) printf 'only an in-repo package, not a Release' ;;
    *) printf 'not declared' ;;
  esac
}

render() {
  command -v jq >/dev/null || die "evidence: jq is required"
  command -v yq >/dev/null || die "evidence: yq is required"
  local dir="${NEXTEP_EVIDENCE_DIR-}"
  [[ -n $dir && -d $dir/parts ]] || die "evidence: the evidence buffer does not exist (evidence-begin did not run, or NEXTEP_EVIDENCE_DIR is not visible to this step)"
  [[ -f $PROFILES_FILE ]] || die "evidence: the profile file contracts/package-profiles.yml does not exist"
  [[ -f $CATALOG_FILE ]] || die "evidence: the catalog contracts/evidence-checks.yml does not exist"
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  yq -o=json '.' "$PROFILES_FILE" >"$work/profiles.json" 2>/dev/null || die "evidence: contracts/package-profiles.yml is not valid YAML"
  yq -o=json '.' "$CATALOG_FILE" >"$work/catalog.json" 2>/dev/null || die "evidence: contracts/evidence-checks.yml is not valid YAML"
  jq -e '.version == 1 and (.checks | type == "object")' "$work/catalog.json" >/dev/null || die "evidence: contracts/evidence-checks.yml has an unknown version or shape"

  MODE="$(enforcement_mode "${ENVIRONMENT-}")"
  local env_shown
  env_shown="$(safe_path "${ENVIRONMENT-}")"

  # the verdict of the policy: the SAME reading of the disk as the policy and the packages block (a function, several outputs)
  FINDINGS_JSON="$("$here/packages-evidence.sh" findings 2>"$work/err")" || die "evidence: packages-evidence findings failed: $(tail -n 1 "$work/err" | tr -d '\r' | cut -c1-200)"
  jq -e 'type == "array"' <<<"$FINDINGS_JSON" >/dev/null 2>&1 || die "evidence: packages-evidence findings did not print a JSON array"
  local iac_detected
  iac_detected="$("$here/packages-evidence.sh" iac-roots 2>"$work/err")" || die "evidence: packages-evidence iac-roots failed: $(tail -n 1 "$work/err" | tr -d '\r' | cut -c1-200)"

  # facts of the Packages part (versions and the number of rules): the part is written by packages-evidence.sh, with a fixed shape
  local facts="$work/facts.tsv"
  : >"$facts"
  local pkg_part
  for pkg_part in "$dir"/parts/40-*.md; do
    [[ -f $pkg_part ]] || continue
    awk '
      /^### / { root = ""; if (match($0, /`[^`]*`$/)) root = substr($0, RSTART + 1, RLENGTH - 2); next }
      /^\| `@/ {
        n = split($0, a, / \| /)
        name = a[1]; sub(/^\| `/, "", name); sub(/`$/, "", name)
        if (n == 7 && a[7] ~ /^✅/) { v = a[3]; gsub(/`/, "", v); print "V\t" root "\t" name "\t" v }
        else if (n == 4 && a[3] ~ /^[0-9]+$/ && a[3] + 0 > 0) { print "R\t" root "\t" name "\t" a[3] }
      }' "$pkg_part" >>"$facts"
  done
  fact() { awk -F'\t' -v t="$1" -v r="$2" -v n="$3" '$1 == t && $2 == r && $3 == n { print $4; exit }' "$facts"; }

  # --- the rows ------------------------------------------------------------------------------------------------------------------------------
  local kinds_vocab
  kinds_vocab="$(printf '%s, ' "${ROOT_KINDS_VOCAB[@]}")"
  kinds_vocab="${kinds_vocab%, }"
  local has_kinds=0
  [[ -z ${ROOT_KINDS-} ]] || has_kinds=1

  # 1. the opt-in: PF-1, PF-2 and PF-4 are one concern
  local optin_findings f fid root cause_list="" fix text detected optin_n=0 optin_group
  optin_group="**$(jq -r '.groups.optin' "$work/catalog.json")**"
  optin_findings="$(jq -c '.[] | select(.id | IN("PF-1", "PF-2", "PF-4"))' <<<"$FINDINGS_JSON")"
  OPTIN_FAILED=0
  if [[ -z $optin_findings ]]; then
    local shown_roots
    shown_roots="$(jq -r 'to_entries | sort_by(.key)[] | "`" + .key + "` → " + .value' <<<"$ROOT_KINDS" | paste -sd, - | sed 's/,/, /g')"
    ev_add OPTIN "$optin_group" "$(ev_title OPTIN)" "$(ev_status_from_findings 0 0)" false "${shown_roots:-declared}" ""
  else
    OPTIN_FAILED=1
    local iac_n
    iac_n="$(grep -c . <<<"$iac_detected" || true)"
    while IFS= read -r f; do
      [[ -n $f ]] || continue
      optin_n=$((optin_n + 1))
      fid="$(jq -r '.id' <<<"$f")"
      root="$(safe_path "$(jq -r '.root' <<<"$f")")"
      case "$fid" in
        PF-1)
          detected=""
          if ((iac_n == 1)); then
            detected=" Detected: root $(code "$(safe_path "$iac_detected")") has CDK files."
          elif ((iac_n > 1)); then
            detected=" Detected: roots $(while IFS= read -r r; do [[ -n $r ]] && printf '%s, ' "$(code "$(safe_path "$r")")"; done <<<"$iac_detected" | sed 's/, $//') have CDK files."
          fi
          text="$(code PF-1) not declared.$detected"
          fix="$(ev_fix OPTIN PF-1 "kinds=$kinds_vocab")"
          ;;
        PF-2)
          text="$(code PF-2) install root $(code "$root") has no declared kind."
          fix="$(ev_fix OPTIN PF-2 "root=$root")"
          ;;
        *)
          text="$(code PF-4) $(code "$root") has CDK files but is not declared iac."
          fix="$(ev_fix OPTIN PF-4 "root=$root")"
          ;;
      esac
      cause_list+="${cause_list:+$CAUSE_SEP}${text%.}. **Fix:** $fix"
    done <<<"$optin_findings"
    ev_push "$(ev_mark "$(ev_status_from_findings "$optin_n" 0)" false "$MODE")" "$optin_group" "$(ev_title OPTIN)" "$cause_list"
  fi

  # 2. per root (only with a declared opt-in); without it nothing can be evaluated per root
  local guard_result="${GUARDRAILS_RESULT-}" guard_cmd group_cell
  guard_cmd="$(ev_clip "${GUARDRAILS_COMMAND-}" 60)"
  if ((!has_kinds)); then
    ev_add_skip ROOTS "**$(jq -r '.groups.packages' "$work/catalog.json")**" "$(ev_title ROOTS)" false "not evaluated" "not evaluated"
  else
    local kind kroot req pkg manifest minv recv pk_blocking pk_advice pk_status pk_text pkf pfid ver_fact fmin frec fver
    for kind in "${ROOT_KINDS_VOCAB[@]}"; do
      while IFS= read -r kroot; do
        [[ -n $kroot ]] || continue
        kroot="$(safe_path "$kroot")"
        group_cell="**$kind · $(code "$kroot")**"
        req="$(jq -r --arg k "$kind" '(.kinds[$k].required // []) | .[]' "$work/profiles.json")"
        if [[ -z $req ]]; then
          ev_add NOPKG "$group_cell" "$(ev_title NOPKG)" na false "none defined for this kind yet" ""
          continue
        fi
        if [[ $kroot == . ]]; then manifest="package.json"; else manifest="$kroot/package.json"; fi
        while IFS= read -r pkg; do
          [[ -n $pkg ]] || continue
          pkg="$(safe_name "$pkg")"
          minv="$(jq -r --arg p "$pkg" '.packages[$p].min_version // ""' "$work/profiles.json")"
          recv="$(jq -r --arg p "$pkg" '.packages[$p].recommended_version // ""' "$work/profiles.json")"
          pk_blocking="$(f_list '["PF-3","PF-6","PF-8"]' "$kroot" "$pkg" | grep -c . || true)"
          pk_advice="$(f_list '["PF-9"]' "$kroot" "$pkg" | grep -c . || true)"
          pk_status="$(ev_status_from_findings "$pk_blocking" "$pk_advice")"
          PKG_ROWS=$((PKG_ROWS + 1))
          if [[ $pk_status == pass ]]; then
            ver_fact="$(fact V "$kroot" "$pkg")"
            if [[ -n $ver_fact && -n $minv ]]; then
              pk_text="$(code "$(safe_version "$ver_fact")") (min $(code "$minv"))"
            elif [[ -n $ver_fact ]]; then
              pk_text="$(code "$(safe_version "$ver_fact")")"
            else
              pk_text="declared and resolved in the lockfile"
            fi
            ev_add PKG "$group_cell" "$(ev_title PKG "package=$pkg")" "$pk_status" false "$pk_text" ""
          else
            cause_list=""
            while IFS= read -r pkf; do
              [[ -n $pkf ]] || continue
              pfid="$(jq -r '.id' <<<"$pkf")"
              fmin="$(safe_version "$(jq -r '.min // ""' <<<"$pkf")")"
              frec="$(safe_version "$(jq -r '.recommended // ""' <<<"$pkf")")"
              fver="$(safe_version "$(jq -r '.version // ""' <<<"$pkf")")"
              [[ -n $fmin ]] || fmin=$minv
              [[ -n $frec ]] || frec=$recv
              case "$pfid" in
                PF-3) text="$(code PF-3) $(pf3_cause "$(jq -r '.detail' <<<"$pkf")")" ;;
                PF-6) text="$(code PF-6) not installed" ;;
                PF-8) text="$(code PF-8) $(code "$fver") is below the minimum $(code "$fmin")" ;;
                *) text="$(code PF-9) $(code "$fver") is below the recommended $(code "$frec")" ;;
              esac
              fix="$(ev_fix PKG "$pfid" "package=$pkg" "manifest=$manifest" "root=$kroot" "min=$fmin" "rec=$frec")"
              cause_list+="${cause_list:+$CAUSE_SEP}$text. **Fix:** $fix"
            done < <(f_list '["PF-3","PF-6","PF-8","PF-9"]' "$kroot" "$pkg")
            ev_push "$(ev_mark "$pk_status" false "$MODE")" "$group_cell" "$(ev_title PKG "package=$pkg")" "$cause_list"
          fi
          # the rules of the guard package: one row per root whose kind requires it
          if [[ $pkg == "$GUARDRAILS_PACKAGE" ]]; then
            local rl_n rl_count
            rl_n="$(f_list '["PF-5"]' "$kroot" "$pkg" | grep -c . || true)"
            rl_count="$(fact R "$kroot" "$pkg")"
            if [[ $pk_status == fail ]]; then
              ev_add RULES "$group_cell" "$(ev_title RULES)" skip false "not evaluated" SKIP "blocker=the row above" "detail=$pkg"
            elif ((rl_n > 0)); then
              ev_add RULES "$group_cell" "$(ev_title RULES)" "$(ev_status_from_findings "$rl_n" 0)" false "$(code PF-5) the installed package cannot list its rules" PF-5 "root=$kroot" "package=$pkg"
            elif [[ -n $rl_count ]]; then
              ev_add RULES "$group_cell" "$(ev_title RULES)" "$(ev_status_from_findings 0 0)" false "$rl_count rules" ""
            else
              ev_add RULES "$group_cell" "$(ev_title RULES)" skip false "not evaluated" NOLIST "package=$pkg"
            fi
          fi
        done <<<"$req"
        if [[ $kind == iac ]]; then
          local gstatus gtitle
          gstatus="$(ev_status_from_guard "$guard_result")"
          gtitle="$(ev_title GUARD)"
          [[ -z $guard_cmd || -z $guard_result || $guard_result == skipped ]] || gtitle+=" ($(code "$guard_cmd"))"
          case "$gstatus:$guard_result" in
            pass:*) ev_add GUARD "$group_cell" "$gtitle" "$gstatus" false "passed" "" ;;
            skip:*) ev_add_skip GUARD "$group_cell" "$gtitle" false "did not run (the job stopped at the opt-in)" "did not run" ;;
            fail:missing) ev_add GUARD "$group_cell" "$gtitle" "$gstatus" false "$(code PF-7) the guardrails command is missing" PF-7 ;;
            *)
              text="FAILED"
              [[ $(ev_mark "$gstatus" false "$MODE") != '⚠️' ]] || text="FAILED (not blocking in ${env_shown:-this environment})"
              ev_add GUARD "$group_cell" "$gtitle" "$gstatus" false "$text" FAIL
              ;;
          esac
        fi
      done < <(jq -r --arg k "$kind" 'to_entries | map(select(.value == $k)) | sort_by(.key)[] | .key' <<<"$ROOT_KINDS")
    done
  fi

  # 3. the pipeline: the REAL outcome of every validation step
  local line label outcome vstatus vcause vgroup vstep nval=0
  vgroup="**$(jq -r '.groups.pipeline' "$work/catalog.json")**"
  if [[ -n ${VALIDATIONS-} ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ -n ${line//[[:space:]]/} ]] || continue
      nval=$((nval + 1))
      label="$(ev_clip "${line%%=*}" 80)"
      outcome=""
      [[ $line != *=* ]] || outcome="${line#*=}"
      outcome="${outcome//[[:space:]]/}"
      vstep="$(ev_clip "${label%% (*}" 60)"
      vstatus="$(ev_status_from_outcome "$outcome")"
      # with no required package to evidence at all, a pass is a plain fact, never a tick
      vstatus="$(ev_status_unproven "$vstatus" "$PKG_ROWS")"
      case "$vstatus" in
        pass) ev_add VAL "$vgroup" "$label" "$vstatus" true "passed" "" ;;
        na) ev_add VAL "$vgroup" "$label" na true "passed (no packages to evidence)" "" ;;
        skip) ev_add_skip VAL "$vgroup" "$label" true "did not run (the job stopped at the opt-in)" "did not run" ;;
        *)
          case "$outcome" in
            failure) vcause="FAILED" ;;
            cancelled) vcause="cancelled" ;;
            *) vcause="unknown outcome $(code "$(ev_clip "$outcome" 30)")" ;;
          esac
          ev_add VAL "$vgroup" "$label" "$vstatus" true "$vcause" FAIL "step=$vstep"
          ;;
      esac
    done <<<"$VALIDATIONS"
  fi
  if ((nval == 0)); then
    ev_add VAL "$vgroup" "validations" fail true "no validation outcome was reported to the evidence" NONE
  fi

  # --- the verdict (precedence of the spec) ---------------------------------------------------------------------------------------------
  local verdict
  if ((COUNT_BLOCK > 0)); then
    verdict="❌ FAILED"
  elif ((COUNT_WARN > 0)); then
    verdict="⚠️ NOT GREEN (not blocking${env_shown:+ in $env_shown})"
  elif ((PKG_PASS == 0)); then
    verdict="n/a"
  elif ((COUNT_SKIP > 0)); then
    verdict="⏭️ INCOMPLETE (a check did not run)"
  else
    verdict="✅ VERIFIED"
  fi

  # --- the header ---------------------------------------------------------------------------------------------------------------------
  local sha="${GITHUB_SHA:-unknown}" attempt="${GITHUB_RUN_ATTEMPT:-1}" run_url run_cell head mode_text platform
  run_url="${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
  if [[ $run_url =~ ^https://[A-Za-z0-9./_-]+$ && $attempt =~ ^[0-9]+$ ]]; then
    run_cell="[run ${GITHUB_RUN_ID} (attempt ${attempt})](${run_url}/attempts/${attempt})"
  else
    run_cell="run $(code "$(safe_name "${GITHUB_RUN_ID:-unknown}")")"
  fi
  head="$(code "$(safe_path "${GITHUB_REPOSITORY:-unknown}")") · $(code "$(safe_version "${sha:0:7}")") on $(code "$(safe_path "${GITHUB_REF:-unknown}")")"
  if [[ -n $env_shown ]]; then
    if [[ $MODE == warn ]]; then mode_text="reports, never blocks"; else mode_text="the policy blocks the job"; fi
    head+=" · **$env_shown** (mode $(code "$MODE"): $mode_text)"
  fi
  head+=" · $run_cell"
  if [[ -n ${ACTION_REPOSITORY-} && -n ${ACTION_REF-} ]]; then
    platform="platform $(code "$(safe_path "$ACTION_REPOSITORY")@$(safe_name "$ACTION_REF")")"
  else
    platform="platform not available"
  fi
  head+=" · $platform"

  local out="$work/out.md"
  {
    printf '## NEXTEP delivery evidence: %s\n\n%s\n\n' "$verdict" "$head"
    printf '| | Check | Result |\n|---|---|---|\n'
    printf '%s\n' "${ROWS[@]}"
    printf '\n**%s blocking · %s warnings · %s not applicable** · full detail below\n' "$COUNT_BLOCK" "$COUNT_WARN" "$COUNT_NA"
  } >"$out"

  # --- the detail: every part, collapsed, in a fixed order -------------------------------------------------------------------------------
  local total body pf name base label_cap title section_policy="" section_pkgs="" shown_parts=() omitted=0
  total="$(wc -c <"$out" | tr -d '[:space:]')"
  for pf in "$dir"/parts/*.md; do
    [[ -f $pf ]] || continue
    base="$(basename "$pf" .md)"
    body="$(part_body "$pf")"
    [[ -n $body ]] || continue
    case "$base" in
      10-* | 30-*) section_policy+="${section_policy:+$'\n\n'}$body" ;;
      40-*) section_pkgs+="${section_pkgs:+$'\n\n'}$body" ;;
      20-*)
        name="${base#20-}"
        name="${name//_/ }"
        label_cap="${name^}"
        shown_parts+=("$label_cap output (written by the repository's command, not verified by the platform)${US}$body")
        ;;
      *) shown_parts+=("Additional part $(ev_clip "$base" 60) (not verified by the platform)${US}$body") ;;
    esac
  done
  emit_details() { # emit_details <title> <body>
    local LC_ALL=C # the length of the text in bytes, which is what the limit of the summary counts
    local size=$((${#2} + ${#1} + 40))
    if ((total + size > TOTAL_MAX)); then
      omitted=$((omitted + 1))
      return 0
    fi
    total=$((total + size))
    printf '\n<details>\n<summary>%s</summary>\n\n%s\n\n</details>\n' "$1" "$2" >>"$out"
  }
  [[ -z $section_policy ]] || emit_details "Opt-in and policy" "$section_policy"
  [[ -z $section_pkgs ]] || emit_details "Packages (versions, origin, integrity)" "$section_pkgs"
  for title in "${shown_parts[@]}"; do emit_details "${title%%"$US"*}" "${title#*"$US"}"; done
  if ((omitted > 0)); then printf '\n_%s detail section(s) omitted: the summary reached its size limit._\n' "$omitted" >>"$out"; fi
  cat "$out"
}

# --- compose: the child process, the red block, never a failed job ----------------------------------------------------------------------------
compose() {
  local summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}" tmp err rc=0 why
  tmp="$(mktemp)"
  err="$(mktemp)"
  bash "${BASH_SOURCE[0]}" render >"$tmp" 2>"$err" || rc=$?
  if ((rc == 0)) && [[ -s $tmp ]]; then
    if grep -qE '^## NEXTEP delivery evidence: (❌|⚠️)' "$tmp"; then
      printf '::warning::evidence: at least one check is not green; see the summary of the run\n' >&2
    fi
    cat "$tmp" >>"$summary"
  else
    why="$(tail -n 1 "$err" | tr -d '\r' | sed 's/^::[a-z]*[^:]*:://' | cut -c1-200)"
    printf '::warning::evidence: the checklist could not be generated (exit %s): %s\n' "$rc" "$why" >&2
    {
      printf '## NEXTEP delivery evidence: ❌ evidence could NOT be generated\n\n'
      printf 'The checklist failed before it could be composed (exit code %s). **Treat this run as having NO verified checklist.** The steps of the job are not affected by this. The parts that the steps wrote are below, unverified.\n' "$rc"
      local dir="${NEXTEP_EVIDENCE_DIR-}" pf
      for pf in "$dir"/parts/*.md; do
        [[ -f $pf ]] || continue
        printf '\n<details>\n<summary>Raw part %s (not verified by the platform)</summary>\n\n' "$(ev_clip "$(basename "$pf" .md)" 60)"
        part_body "$pf" || true
        printf '\n\n</details>\n'
      done
    } >>"$summary" 2>/dev/null || true
  fi
  rm -f "$tmp" "$err"
}

cmd="${1:-compose}"
case "$cmd" in
  begin) begin ;;
  part) part "${2-}" ;;
  compose) compose ;;
  render) render ;;
  *) die "evidence: unknown subcommand '$cmd'" ;;
esac
